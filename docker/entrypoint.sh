#!/bin/sh
# 以服务器模式启动无名杀容器内的两个进程：
#   1) @noname/fs      Web 客户端静态托管 + 本地文件接口，默认 8089
#   2) @noname/server  联机房间服务（WebSocket），默认 8082
#
# 不能用 @noname/fs 自带的 CLI（dist/entry.js）：那里用 minimist({ boolean: true })
# 解析参数（packages/fs/src/entry.ts:8-12），所有选项值都会被解析成 boolean，
# `--port 8089` / `--dirname /app/dist` 都会变成 true，最终 Fastify 监听失败。
# 所以改用 docker/server.cjs，从环境变量读配置后直接调用 createApp()。
#
#   NONAME_HOST           Web 监听地址，默认 0.0.0.0（必须是容器内的通配地址；
#                         回环地址会让宿主机的端口映射连不进来，见 docs/docker-run-plan.md）
#   NONAME_PORT           Web 监听端口，默认 8089
#   NONAME_DIRNAME        托管目录，默认 /app/dist（文件读写接口只允许访问该目录内）
#   NONAME_DEBUG          设为 1 时开启 fastify 请求日志
#   NONAME_SERVER_PORT    联机服务端口，默认 8082
#   NONAME_DISABLE_SERVER 设为 1 时只跑 Web 服务，不启动联机服务
set -e

export NONAME_HOST="${NONAME_HOST:-0.0.0.0}"
export NONAME_PORT="${NONAME_PORT:-8089}"
export NONAME_DIRNAME="${NONAME_DIRNAME:-/app/dist}"
export NONAME_SERVER_PORT="${NONAME_SERVER_PORT:-8082}"

# 仓库约定 NONAME_HOST 一律写非回环地址：写成 127.0.0.1/回环地址时 Docker 端口映射必然
# 连不进来，而容器内用同地址探活又会显示 healthy，问题会被完全掩盖。这里直接拒绝启动。
case "$NONAME_HOST" in
	127.* | localhost | *::1*)
		echo "[noname] NONAME_HOST=$NONAME_HOST 是回环地址，容器内绑定回环会让宿主机端口映射收到 ECONNREFUSED，请改用 0.0.0.0" >&2
		exit 1
		;;
esac

# 挂载自检：/app/dist 是静态站点根（packages/fs/src/index.ts:76-81），被挂成空目录/错目录时
# 站点首页会 404，而服务本身仍然“健康”。直接用产物自己的 index.html 判定：它必然存在于
# 完整产物中（vite 输出），用源码模板 apps/core/index.html 比对反而会误判。
if [ ! -f "$NONAME_DIRNAME/index.html" ]; then
	echo "[noname] $NONAME_DIRNAME 下找不到 index.html，托管根不是完整的游戏产物（通常是挂载了空的或错误的目录），拒绝启动" >&2
	exit 1
fi

# 构建信息自检只针对镜像默认产物 /app/dist：只有这里能保证构建脚本一定写了
# game/build-info.json。换成自定义托管根时这条没有意义，跳过。
if [ "$NONAME_DIRNAME" = "/app/dist" ] && [ ! -f "/app/dist/game/build-info.json" ]; then
	echo "[noname] /app/dist/game/build-info.json 缺失，构建产物不完整，拒绝启动（请重新构建镜像）" >&2
	exit 1
fi

# 兼容性检查：确认适配补丁能加载，避免又一次“容器健康但外部连不上”的假象。
# 补丁在 docker/fastify-bind-all.cjs，由下面的 NODE_OPTIONS --require 注入。
node --require /app/docker/fastify-bind-all.cjs -e '
const fastify = require("fastify");
const app = fastify();
// 探针：构造后实例的 listen 应已被包装（函数名不是原生 listen）
const name = app.listen.name;
if (name !== "patchedListen") {
	console.error("[noname] fastify 绑定补丁未生效（docker/fastify-bind-all.cjs），listen 未被包装");
	process.exit(1);
}
' || exit 1

# MIME 修正补丁自检：.ts 必须被改写成 JavaScript 系类型，否则浏览器会拒绝以
# module script 方式加载 /jit-test.ts（详见 docker/fix-mime.cjs 注释）。
# @fastify/send 是 @fastify/static 的嵌套依赖，必须借 static 的解析路径加载。
node --require /app/docker/fix-mime.cjs -e '
const { createRequire } = require("node:module");
const r = createRequire(require.resolve("@fastify/static", { paths: ["/app"] }));
const type = r("@fastify/send").mime.getType("a.ts");
if (!/^(text|application)\/(javascript|x-javascript|ecmascript)/i.test(type)) {
	console.error(`[noname] mime 修正补丁未生效（docker/fix-mime.cjs），.ts 仍解析为 ${type}`);
	process.exit(1);
}
' || exit 1

# --require 预载补丁：
#   fastify-bind-all.cjs  packages/fs/src/index.ts 调 app.listen 时不传 host，而 fastify
#                         缺省 host 是 localhost（双回环绑定），容器外必然连不上
#   fix-mime.cjs          mime@3 把 .ts 当作 video/mp2t，浏览器会拒绝加载 /jit-test.ts
# 源码保持与上游一致，只在这里套补丁。
export NODE_OPTIONS="--require /app/docker/fastify-bind-all.cjs --require /app/docker/fix-mime.cjs ${NODE_OPTIONS:-}"

# ---------- 双进程管理 ----------
# alpine 里没有 tini/bash，用 sh 的 wait + trap 手写一个最小监督：
#   - 任一进程退出 → 结束另一个 → 自身以非零退出，交给 --restart 策略整体重启
#   - 收到 SIGTERM/SIGINT → 转发给两个子进程，优雅退出
# 只监控 Web 进程会让容器健康状态失真（联机服务死了容器还 healthy），故采用整体退出。
WEB_PID=
SERVER_PID=
SHUTTING_DOWN=0

shutdown() {
	SHUTTING_DOWN=1
	echo "[noname] 收到退出信号，停止全部服务" >&2
	kill -TERM "$WEB_PID" "$SERVER_PID" 2>/dev/null || true
}

trap 'shutdown' TERM INT

if [ "${NONAME_DISABLE_SERVER:-0}" = "1" ]; then
	echo "[noname] NONAME_DISABLE_SERVER=1，只启动 Web 服务" >&2
	# exec 让 node 接管 PID 1，省掉一层 shell，信号直达
	exec node /app/docker/server.cjs
fi

node /app/docker/server.cjs &
WEB_PID=$!
echo "[noname] Web 服务 pid=$WEB_PID，端口 $NONAME_PORT"

node /app/docker/run-server.cjs &
SERVER_PID=$!
echo "[noname] 联机服务 pid=$SERVER_PID，端口 $NONAME_SERVER_PORT"

# 轮询两个子进程：哪个先死就收尾。alpine 的 sh 没有 wait -n，用 kill -0 探测。
# 注意两类退出必须区分：
#   - shutdown=1：我们的 trap 先杀了子进程，退出码是“被 TERM”的 143/143，应上报 0
#   - shutdown=0：子进程自己崩了，退出码要如实上报，让 --restart 知道出了问题
while true; do
	if [ $SHUTTING_DOWN -eq 1 ]; then
		wait 2>/dev/null || true
		exit 0
	fi
	for pair in "WEB:$WEB_PID" "SERVER:$SERVER_PID"; do
		name=${pair%%:*}
		pid=${pair#*:}
		if ! kill -0 "$pid" 2>/dev/null; then
			wait "$pid"
			code=$?
			[ $SHUTTING_DOWN -eq 1 ] && code=0
			echo "[noname] ${name} 进程已退出（code=$code），停止容器" >&2
			kill -TERM "$WEB_PID" "$SERVER_PID" 2>/dev/null || true
			wait 2>/dev/null || true
			exit "$code"
		fi
	done
	# 1 秒一轮：退出延迟最多 1s，开销可以忽略
	sleep 1
done
