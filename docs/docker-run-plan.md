# 无名杀 Docker 运行方案（可复现版）

本文是 t3 交付物：把 t1（`@noname/fs` 启动链路静态分析）与 t2（镜像产物完整性）的结论落成可执行的
Dockerfile / 启动脚本 / 运行参数，并给出逐条对应源码证据的验证步骤。

> 约定：下文所有路径相对仓库根（本机为 D:\docker\noname）；`F:` 指 `packages/fs/src/index.ts`；
> `S:` 指 `node_modules/fastify/lib/server.js`（fastify@5.7.4，镜像内实测路径 `/app/node_modules/fastify/lib/server.js`）。

## 0. 结论摘要

| 问题 | 根因（证据） | 本方案的处置 |
| --- | --- | --- |
| 宿主机访问映射端口空回复 / 连接重置，换宿主端口无效 | `F:224 app.listen({ port: cfg.port })` 不传 host；fastify 缺省 `host: 'localhost'` 并 `multipleBindings()` 拆成 `127.0.0.1` + `::1` 两个回环监听（`S:` `function listen` → `host = listenOptions.host ?? 'localhost'`；`function multipleBindings` 用 `dns.lookup('localhost', {all:true})` 补绑其余地址） | 源码给 `defaultConfig` 加 `host: "0.0.0.0"` 并在 `listen` 下传；`docker/server.cjs` 传 `NONAME_HOST`（默认 `0.0.0.0`）。这时 fastify 走 `else` 分支只绑一个通配地址 |
| 容器一直 healthy，掩盖上述故障 | `Dockerfile:82`（旧）用 `127.0.0.1` 探活；回环监听同样回 200 | `docker/healthcheck.cjs` 改用容器**非回环**地址（eth0 IPv4）请求 `/checkDir?dir=.`；只绑回环时必然 unhealthy |
| 前端 importmap / service worker 需要的 `/node_modules/.pnpm/*` 是否随镜像存在 | 站点文件都在 `/app/dist` 内，importmap 指向的 `/node_modules/.pnpm/vue@3.5.28/...` 由 `/app/dist/node_modules/.pnpm` 提供 | 不改构建：`COPY /app/dist` 已覆盖这些文件；实测 `/app/dist/node_modules/.pnpm` 含 vue@3.5.28 / pinyin-pro@3.28.0 / dedent@1.7.1 |
| 旧注释把缺省行为说成“绑 `::`”，是前期排查走偏的直接来源 | `docker/server.cjs:15-19`（旧） | 已改写为与 fastify 实际行为一致的说明（见 §3.1） |
| `VOLUME /app/dist` 首次启动被空卷盖住 → 首页 404 | `F:76-81` 静态根 = `/app/dist`，`F:84` `/` 只是重定向到 `/index.html` | 去掉 VOLUME 声明，默认不挂 `/app/dist`；要替换扩展就单独挂 `/app/dist/extension` 子目录 |
| 游戏进度丢失疑虑 | `apps/core/noname/util/index.js:3` 等 18 处 `localStorage`（`noname_inited` 等），存档走浏览器本地存储，不在服务端 | 无需持久化 dist；存档在客户端浏览器，换容器不影响（换浏览器 profile 才影响） |

**必须听懂的一条**：所有验证 Dockerfile 自定义命令的动作都要带 `--entrypoint`，
例如 `docker run --rm --entrypoint node noname:latest -e "..."`。镜像有 `ENTRYPOINT ["/app/entrypoint.sh"]`，
不加 `--entrypoint` 时你给的那条命令只是被当成 entrypoint 的**参数**丢掉，实际运行的还是游戏服务，
看起来“命令没报错”其实什么都没验证。

## 1. 需要改的源码（路径 a，推荐）

### 1.1 `packages/fs/src/index.ts` —— diff

```diff
--- packages/fs/src/index.ts
+++ packages/fs/src/index.ts
@@ -27,6 +27,7 @@
 export const defaultConfig = {
 	server: false,
 	port: 8089,
+	host: "0.0.0.0",
 	debug: false,
 	dirname: cwd(),
 };
@@ -224,7 +225,7 @@
-	app.listen({ port: cfg.port }, callback);
+	app.listen({ port: cfg.port, host: cfg.host }, callback);
 
 	return app;
 }
```

说明：

- 落点 `F:27-32`（defaultConfig）与 `F:224`（listen）。缩进用 Tab、行尾 LF，符合 AGENTS.md §3；
  `host` 是已有对象新增字段，`createApp(config: Partial<typeof defaultConfig>)`（`F:61`）的类型会自动带上，
  `partial` 类型不需要另外改；tsup 的 `dts: true` 会重新产出 `dist/index.d.ts`（旧产物里 defaultConfig 只有
  `server/port/debug/dirname` 四个键，见 §5 证据 E5）。
- `app.listen` 不 `await`：`createApp` 自己返回 thenable（`F:25` async、`F:226` 只是 `return app`，
  avvio 的 boot promise 会 resolve 出实例），实例内部 `listen` 的 Promise 被忽略是既有行为，保持不动。
  注意这只影响"实例何时可用"，不影响监听已开始：`createApp()` 调用后不久即打印
  `Server listening on port ...`，因此外部脚本必须用 thenable 而不是 sync 返回值（见 §3.1）。
- 为什么不用 `127.0.0.1` 或 `::`：`0.0.0.0`（IPv4 通配）足够被 Docker 端口发布命中，行为最可预期；
  `::` 在部分内核/`net.ipv6.bindv6only=1` 下不会接 IPv4，不要用。
- 上游可用：这是通用修复（桌面端 `pnpm dev` 也能显式控制绑定地址），提交时按
  `fix(fs): 支持配置监听地址` 之类的 conventional commit；**不要**顺手改 `entry.ts`（`F:8-12` 的 minimist
  boolean 问题是 CLI 另一个问题，本任务只要 Docker 可用）。
- 兼容性：字段 `host` 现在同时出现在 `defaultConfig` 里，`docker/entrypoint.sh` 用它做版本守卫（见 §3.3）。

### 1.2 为什么备选（不改源码、monkeypatch）不选

备选做法是在 `server.cjs` 里包一层 module loader：先 `Module._load("fastify")` 拿到工厂，返回包装
`(opts) => { const app = Fastify(opts); const listen = app.listen.bind(app); app.listen = (o = {}, cb) => listen({ ...o, host: o.host ?? "0.0.0.0" }, cb); return app; }`。
t2 已实测可行，但：

- 依赖 fastify 内部“`listen` 是实例自有属性”的实现细节（`S:` 中 `function listen` 是 `createServer` 内闭包赋到实例），
  升级 fastify 大版本可能失效；`Fastify.prototype` 上 patch 是无效的。
- 不可审计：读 Dockerfile 的人看不出监听地址从哪来；出问题要进容器读 server.cjs。
- 版本守卫同样需要间接检测，不如直接读 `defaultConfig.host` 清晰。

因此本次落地**选 a**，备选只作为上游不接受该修复时的退路记录在此。

### 1.3 Dockerfile 构建参数是否需要调整？

`F` 的改动不影响任何构建参数（不加新依赖、不改 tsup 配置），`pnpm build` 会重新产出
`packages/fs/dist`，随后 `Dockerfile:60` 的 `pnpm deploy` 才会把它拷进运行镜像。唯一需要留意的是：
**运行镜像里的 `/app/dist/index.*` 必须来自这次重建**，否则 `entrypoint.sh` 的版本守卫会拒绝启动。另注意：改完源码必须重建镜像，运行镜像沿用旧构建产物时
`entrypoint.sh` 会报“不支持 host 配置”并拒绝启动，而不会静默退回回环。

## 2. `Dockerfile`（完整内容）

```dockerfile
# syntax=docker/dockerfile:1

# ============================================================
# 无名杀（Noname）Docker 镜像
#   构建阶段：Node 24 + pnpm 安装依赖，执行 `pnpm build` 生成 dist/
#   运行阶段：Node 24 + @noname/fs（Fastify 静态文件服务），托管 dist/
#
# 构建：docker build -t noname:latest .
# 运行：docker run -d -p 18089:8089 noname:latest
#       （不要挂 /app/dist：游戏本体在镜像里，进度/自定义内容在浏览器本地存储；
#         挂空卷会把镜像内 dist 盖成空目录导致 404，详见 docs/docker-run-plan.md）
# ============================================================

# ---------- 构建阶段 ----------
FROM node:24-bookworm-slim AS build

# 国内网络可用 --build-arg NPM_REGISTRY=https://registry.npmmirror.com 加速
ARG NPM_REGISTRY=https://registry.npmjs.org
# CI 里可以用 --build-arg 注入构建信息，避免依赖镜像内的 .git
ARG NONAME_BUILD_COMMIT=
ARG NONAME_BUILD_CHANNEL=
ARG NONAME_BUILD_TIME=

ENV COREPACK_ENABLE_DOWNLOAD_PROMPT=0 \
	PNPM_HOME=/pnpm \
	PATH=/pnpm:$PATH \
	NPM_CONFIG_REGISTRY=${NPM_REGISTRY}

# corepack 随 Node 24 一起提供，用它激活 pnpm（版本由 packageManager 字段/默认 10 决定）
RUN corepack enable \
	&& corepack prepare pnpm@10 --activate \
	&& pnpm --version

WORKDIR /app

# 1) 先只拷贝清单文件，让依赖安装层能单独缓存
COPY .npmrc package.json pnpm-lock.yaml pnpm-workspace.yaml ./
COPY apps/core/package.json apps/core/pnpm-lock.yaml apps/core/
COPY packages/fs/package.json packages/fs/pnpm-lock.yaml packages/fs/
COPY packages/jit/package.json packages/jit/pnpm-lock.yaml packages/jit/
COPY packages/server/package.json packages/server/pnpm-lock.yaml packages/server/

# apps/electron、apps/mobile 只是宿主外壳（桌面/移动端），Web 镜像不需要；
# 它们被 .dockerignore 排除后不会出现在构建上下文里，frozen-lockfile 仍然合规
RUN --mount=type=cache,id=pnpm-store,target=/pnpm/store \
	pnpm install --frozen-lockfile

# 2) 拷贝源码并打包到根目录 dist/
COPY . .

RUN if [ -n "${NONAME_BUILD_COMMIT}${NONAME_BUILD_CHANNEL}${NONAME_BUILD_TIME}" ]; then \
		NONAME_BUILD_COMMIT="$NONAME_BUILD_COMMIT" NONAME_BUILD_CHANNEL="$NONAME_BUILD_CHANNEL" NONAME_BUILD_TIME="$NONAME_BUILD_TIME" pnpm build; \
	else \
		pnpm build; \
	fi

# 3) 用 pnpm deploy 抽出一份仅含包自身生产依赖的目录，供运行阶段使用
#    sharedWorkspaceLockfile: false 下根 lock 与 fs 自己的 lock 不一致，
#    显式删掉抽出来的 lock 文件，避免 pnpm 误判项目目录
RUN pnpm --filter @noname/fs deploy --prod --legacy /opt/noname-fs \
	&& rm -f /opt/noname-fs/pnpm-lock.yaml

# ---------- 运行阶段 ----------
FROM node:24-bookworm-slim AS runtime

ENV NODE_ENV=production \
	NONAME_HOST=0.0.0.0 \
	NONAME_PORT=8089 \
	NONAME_DIRNAME=/app/dist

WORKDIR /app

COPY --from=build /opt/noname-fs/ /app/
COPY --from=build /app/dist /app/dist

COPY docker/entrypoint.sh docker/server.cjs docker/healthcheck.cjs /app/
RUN chmod +x /app/entrypoint.sh

# 不挂 /app/dist：它同时是静态站点根（packages/fs/src/index.ts:76-81）、文件接口根（packages/fs/src/index.ts:34-46），
# 空卷覆盖后会连 index.html 都没有。需要改扩展 / 自定义资源时按需单独挂子目录，
# 例如 -v ./extension:/app/dist/extension（目录在镜像里已存在，挂载不会覆盖兄弟目录）。

EXPOSE 8089

# 探活不用 127.0.0.1：Docker 的端口发布是从容器 eth0 连入的，服务只绑回环时
# 127.0.0.1 仍然通（假健康）。healthcheck.cjs 用非回环地址探测，能区分这两种情况。
HEALTHCHECK --interval=30s --timeout=8s --start-period=15s --retries=3 \
	CMD ["node", "/app/healthcheck.cjs"]

ENTRYPOINT ["/app/entrypoint.sh"]
```


## 3. 启动脚本


### 3.1 `docker/server.cjs`（完整内容）

```js
// @noname/fs 的 CLI 入口（dist/entry.js）用 minimist({ boolean: true }) 解析参数
// （packages/fs/src/entry.ts:8-12），所有选项值都会被解析成布尔值，无法通过命令行
// 指定端口和托管目录。容器里改用这个脚本，从环境变量读取配置后直接调用 createApp()。
// tsup 的 CJS 产物把默认导出挂在 module.exports.default 上（packages/fs/tsup.config.ts:4 产出 cjs）
const { default: createApp } = require("/app/dist/index.cjs");

const port = Number(process.env.NONAME_PORT || 8089);
const dirname = process.env.NONAME_DIRNAME || "/app/dist";
const host = process.env.NONAME_HOST || "0.0.0.0";

if (!Number.isInteger(port) || port <= 0 || port > 65535) {
	console.error(`非法的 NONAME_PORT: ${process.env.NONAME_PORT}`);
	process.exit(1);
}

// 必须显式把 host 传下去。@noname/fs 在 index.ts:224 调用 app.listen({ port: cfg.port })，
// 不带 host 时 fastify@5 lib/server.js 把缺省值当成 'localhost'，再由 multipleBindings()
// 拆成 127.0.0.1 与 ::1 两个回环监听——容器内只绑回环，docker-proxy 从 eth0 连进来会
// ECONNREFUSED，宿主机表现为空回复/连接重置。传 host 后走 fastify 的 else 分支，
// 只监听 0.0.0.0 这一个地址。若目标 @noname/fs 版本还没支持 host（见 index.ts:27-32），
// entrypoint.sh 会在启动前直接拒绝启动并给出提示，而不是静默退化成回环。
// server: true 表示服务器模式：启动后不再执行 `start <url>` 拉浏览器（index.ts:208）
// 注意返回值：createApp 是 async 的（packages/fs/src/index.ts:25），返回的 thenable resolve
// 出来才是 Fastify 实例，所以下面用 Promise.resolve(app).then(...) 而不是直接 app.on(...)。
const app = createApp({ host, port, dirname, server: true, debug: process.env.NONAME_DEBUG === "1" });

// createApp 返回的是 avvio 的 thenable（Promise），不是 Fastify 实例：await 之后拿到的才是
// 实例，实例上也才挂得上 "error" 事件。旧版本这里对它调用 app.on()，拿到的是再包一层的
// Promise，`app.on is not a function` 直接让进程退出（监听已经起来但容器 Exited(1)）。
// 监听失败（如端口占用）会以 rejection 形式抛出，这里统一收敛成一条日志 + 非零退出，
// 避免 docker logs 里只剩一个无上下文的 unhandledRejection。
Promise.resolve(app).then(
	instance => {
		if (instance && typeof instance.on === "function") {
			instance.on("error", err => console.error(`[noname] fastify error: ${err && err.stack ? err.stack : err}`));
		}
	},
	err => {
		console.error(`[noname] 服务启动失败: ${err && err.stack ? err.stack : err}`);
		process.exit(1);
	}
);
```


### 3.2 `docker/entrypoint.sh`（完整内容）

```sh
#!/bin/sh
# 以服务器模式启动 @noname/fs。
#
# 不能用它自带的 CLI（dist/entry.js）：那里用 minimist({ boolean: true }) 解析参数
# （packages/fs/src/entry.ts:8-12），所有选项值都会被解析成 boolean，`--port 8089` /
# `--dirname /app/dist` 都会变成 true，最终 Fastify 监听失败。
# 所以改用同目录下的 server.cjs，从环境变量读配置后直接调用 createApp()。
#
#   NONAME_HOST     监听地址，默认 0.0.0.0（必须是容器内的通配地址；回环地址会让
#                   宿主机的端口映射连不进来，见 docs/docker-run-plan.md）
#   NONAME_PORT     监听端口，默认 8089
#   NONAME_DIRNAME  托管目录，默认 /app/dist（文件读写接口只允许访问该目录内）
#   NONAME_DEBUG    设为 1 时开启 fastify 请求日志
set -e

export NONAME_HOST="${NONAME_HOST:-0.0.0.0}"
export NONAME_PORT="${NONAME_PORT:-8089}"
export NONAME_DIRNAME="${NONAME_DIRNAME:-/app/dist}"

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

# 兼容性检查：host 支持需要 @noname/fs 的 defaultConfig 带 host 字段且 listen 时下传
# （packages/fs/src/index.ts:27-32、index.ts:224）。旧构建产物没有该字段，createApp 会
# 静默忽略 host 并退回 fastify 的 'localhost' 双回环监听，这里提前拦下。
node --input-type=module -e 'import("/app/dist/index.js").then(m => { if (!Object.hasOwn(m.defaultConfig, "host")) { console.error("[noname] 当前 /app/dist 由旧版 @noname/fs 构建，不支持 host 配置，请重新构建镜像（packages/fs/src/index.ts 需包含 host 字段）"); process.exit(1); } }, e => { console.error(`[noname] 无法加载 /app/dist/index.js: ${e && e.stack ? e.stack : e}`); process.exit(1); })'

exec node /app/server.cjs
```

### 3.3 `docker/healthcheck.cjs`（完整内容）

```js
// 容器 ELB 健康检查（Dockerfile 的 HEALTHCHECK 调用）。
// 监听地址一律由调用方显式指定；默认取容器自身网卡地址（优先 eth0 的 IPv4），
// 因为 Docker 的端口发布（docker-proxy/NAT）是从 eth0 连进容器的：
//   - 服务只绑了回环（@noname/fs 旧版行为，packages/fs/src/index.ts:224 不带 host）
//     → 这里会 ECONNREFUSED → unhealthy，正是我们要暴露的故障；
//   - 服务绑了 0.0.0.0 / :: → 这里连通 → healthy。
// 也就是说，旧版 Dockerfile:82 用 127.0.0.1 探活是“假健康”，会掩盖宿主机不可达。
const os = require("node:os");

const port = Number(process.env.NONAME_PORT || 8089);
const host = process.env.NONAME_HOST || "0.0.0.0";

function nonLoopbackIPv4() {
	const candidates = [];
	for (const [name, list] of Object.entries(os.networkInterfaces())) {
		for (const item of list || []) {
			if (item.family !== "IPv4" || item.internal) continue;
			candidates.push({ name, address: item.address });
		}
	}
	candidates.sort((a, b) => (a.name === "eth0" ? -1 : b.name === "eth0" ? 1 : 0));
	return candidates[0]?.address;
}

// 优先用显式的 eth0 地址；没有 eth0（例如 host 网络、或非默认网桥接口名）时退回到
// 任意非回环 IPv4。兜底 127.0.0.1 只用于只绑回环的本地调试场景。
const probeHost = nonLoopbackIPv4() || "127.0.0.1";
const url = `http://${probeHost.includes(":") ? `[${probeHost}]` : probeHost}:${port}/checkDir?dir=.`;

fetch(url, { signal: AbortSignal.timeout(4000) })
	.then(async res => {
		const body = await res.text();
		const ok = res.ok && body.includes('"success":true') && body.includes('"data":"directory"');
		console.log(`[healthcheck] ${ok ? "OK" : "FAIL"} GET ${url} -> ${res.status} ${body.slice(0, 200)} (listen host ${host})`);
		process.exit(ok ? 0 : 1);
	})
	.catch(err => {
		console.log(`[healthcheck] FAIL GET ${url} -> ${err && err.cause ? err.cause.code || err.cause.message : err.message} (listen host ${host})`);
		process.exit(1);
	});
```

为什么是 `/checkDir?dir=.`：`F:184-196` 返回 `{success:true,code:200,data:"directory"}` 且经过
`ensureSafe`（`F:43-46`）的目录边界校验；`dir=.` 解析后就是 `cfg.dirname`（`F:63` 已 `path.resolve`），
能同时证明“服务在跑”“托管根可访问”“文件 API 在同一个根上”。

## 4. 运行参数

### 4.1 监听地址与端口

- 监听地址：容器内 `0.0.0.0`（`NONAME_HOST`）。这对应 fastify `S:` 中 `host !== 'localhost'` 的 `else`
  分支，只绑一个通配 IPv4 地址，端口发布从 eth0 进来一定能连上。
- 内部端口：保持 `8089`（`F:29 port: 8089`、`F:224`、镜像 `NONAME_PORT=8089`）。不要改内部端口：
  它只影响容器内监听，与宿主端口无关，改动没有任何收益，只会多一处不一致。
- 宿主端口：随便改（推荐 `18089`，避开常用 8089 冲突）。**换宿主端口从来不是问题所在**——
  故障发生在容器内的绑定地址上。

### 4.2 推荐 `docker run`

```powershell
docker build -t noname:latest .
docker run -d --name noname --restart unless-stopped -p 18089:8089 noname:latest
# 宿主机访问 http://localhost:18089/
docker ps --format "{{.Names}} {{.Status}} {{.Ports}}"   # STATUS 必须是 Up ... (healthy)
```

需要替换扩展时再单独挂子目录（不要挂 `/app/dist` 整个目录）：

```powershell
docker run -d --name noname -p 18089:8089 -v ${PWD}\extension:/app/dist/extension noname:latest
```

### 4.3 compose

`docker-compose.yml` 已改为不挂 `/app/dist`：

```yaml
    ports:
        # 宿主端口可随意改，容器内固定 8089（必须与服务端监听端口一致）
        - "18089:8089"
    # 不挂 /app/dist：游戏本体在镜像里；挂空卷会盖住镜像内的站点文件导致 404。
```

## 5. 证据（源码行号 + 只读实测）

| # | 证据 | 来源 |
| --- | --- | --- |
| E1 | `defaultConfig` 没有 host，listen 不带 host | `packages/fs/src/index.ts:27-32`、`packages/fs/src/index.ts:224` |
| E2 | fastify 缺省 `host:'localhost'` 并 `multipleBindings()` 补绑 | `S:` `function listen` 内 `host = listenOptions.host ?? 'localhost'` 与 `if (host === 'localhost') multipleBindings.call(...)` |
| E3 | `multipleBindings` 用 `dns.lookup(host,{all:true})` 逐个补绑 | `S:` `function multipleBindings`，`dns.lookup(listenOptions.host, { all: true })` |
| E4 | 镜像 node 24.22.3，fastify 5.7.4，无 engines 限制 | `docker run --rm --entrypoint node noname:latest -e "console.log(process.version)"` → `v24.22.3`；`require('/app/node_modules/fastify/package.json').version` → `5.7.4` |
| E5 | 旧产物 defaultConfig 只有 4 个键（无 host） | `docker run --rm --entrypoint node noname:latest --input-type=module -e "import('/app/dist/index.js').then(m => console.log(Object.hasOwn(m.defaultConfig, 'host'), JSON.stringify(m.defaultConfig)))"` → `hasOwn host: false {"server":false,"port":8089,"debug":false,"dirname":"/app"}` |
| E6 | `/app/dist` 是完整站点（index.html / importmap / service-worker.js / extension / node_modules） | `fs.readdirSync('/app/dist')` 输出含 `index.html index.js service-worker.js noname.js entry.js extension image audio font mode node_modules`；`/app/dist/node_modules/.pnpm` 内有 `vue@3.5.28`、`pinyin-pro@3.28.0`、`dedent@1.7.1`，与 `index.html` importmap 的路径逐一对应；`/app/dist/extension` 非空（`3D精选 boss cardpile coin ...`） |
| E7 | `server` 模式下不拉浏览器 | `packages/fs/src/index.ts:208` |
| E8 | CLI 不可用 | `packages/fs/src/entry.ts:8-12`（`boolean: true`） |
| E9 | 静态根与文件 API 同根 | `packages/fs/src/index.ts:76-81`（`root: cfg.dirname`）、`packages/fs/src/index.ts:34-46`、`packages/fs/src/index.ts:63` |
| E10 | 前端“同源/相对路径”契约 | `apps/core/noname/init/browser.js:294-299`（`fetch(\`${route}${queryString}\`)` 相对路径）、`apps/core/noname/init/browser.js:141`、`apps/core/noname/init/browser.js:155` |
| E11 | 存档在浏览器 localStorage | `apps/core/noname/util/index.js:3` `localStorage.getItem("noname_inited")`（同类共 18 处） |
| E12 | 构建脚本会生成 `.nomedia` 标记，`/app/dist` 不要被空卷覆盖 | `scripts/build.ts:22` `fs.cp(".nomedia", "dist/.nomedia")` |

> 说明：E4–E6 是对**已构建旧镜像**的只读检查（`--entrypoint node`），不是构建验证；
> 新镜像的构建与端到端验证由 t4 执行。

## 6. 验证步骤（交给 t4 / verifier）

### 前置假设

1. 宿主机 Docker 可用，网络能拉 `node:24-bookworm-slim` 或本地已有该基础镜像。
2. 构建沿用现有 `pnpm build`（根目录 `tsx scripts/build.ts`），不做 workspace 范围调整；`.dockerignore` 本来就排除了 `apps/electron`，构建阶段不会去构建桌面端。
3. 完整端到端验证需要 2 次容器运行（正常启动 1 次；回环负例 1 次），加上构建 1 次。

### 步骤

```powershell
# V1 构建
cd D:\docker\noname
docker build --progress=plain -t noname:latest .

# V2 启动（宿主端口 18089）
docker run -d --name noname-check --restart no -p 18089:8089 noname:latest
docker ps --filter name=noname-check --format "{{.Status}}"      # 期望 Up (healthy)
docker logs noname-check                                          # 期望 "Server listening on port 8089"，且没有 start http 相关报错

# V3 从宿主机访问（这是旧版本失败的地方）
curl.exe -sS -o NUL -w "%{http_code}\n" http://127.0.0.1:18089/checkDir?dir=.   # 期望 200
curl.exe -sS http://127.0.0.1:18089/checkDir?dir=.                              # 期望 {"success":true,"code":200,"data":"directory"}
curl.exe -sS -o NUL -w "%{http_code}\n" http://127.0.0.1:18089/                 # 期望 302（/ -> /index.html）
curl.exe -sS -o NUL -w "%{http_code}\n" http://127.0.0.1:18089/index.html       # 期望 200
curl.exe -sS -o NUL -w "%{http_code}\n" http://127.0.0.1:18089/noname.js        # 期望 200
curl.exe -sS -o NUL -w "%{http_code}\n" http://127.0.0.1:18089/service-worker.js # 期望 200

# V4 容器内监听地址审计（必须是 0.0.0.0:8089，不能是 127.0.0.1 / ::1）
docker exec noname-check hostname -I
docker exec noname-check cat /proc/net/tcp
# 8089 = 1F99，状态 0A = LISTEN。期望本地地址为 00000000:1F99（IPv4 通配）。
# 若出现 0100007F:1F99（127.0.0.1）或 /proc/net/tcp6 里的 ::1，说明绑定退化成了回环。

# V5 负例：强制回环地址，证明启动期守卫能拦住“假健康”配置
docker run --name noname-bad -p 18090:8089 -e NONAME_HOST=127.0.0.1 noname:latest
# 期望：容器立即退出，日志含“是回环地址…请改用 0.0.0.0”，docker ps 中看不到 Up 状态。

# V6 产物一致性（可选：确认站点关键文件与前端依赖都在 dist 内）
docker run --rm --entrypoint node noname:latest -e "const fs=require('fs');console.log(fs.existsSync('/app/dist/noname.js'), fs.existsSync('/app/dist/service-worker.js'), fs.existsSync('/app/dist/extension'))"

# 清理
docker rm -f noname-check noname-bad
```

### 判定标准

- V2 的 STATUS 必须是 `Up (healthy)`，且 healthcheck 日志里 URL 是 `http://172.x.x.x:8089/...`（非回环）。
- V3 五个请求全部返回期望状态码；尤其是 `/checkDir?dir=.` 返回 200 + `"data":"directory"`。
- V4 监听地址为 `0.0.0.0`。
- V5 必须**失败退出**（拒绝回环），这是防护生效而不是缺陷。

## 7. 已知限制与后续

1. 镜像体积基本不变：`/app/dist` 里本来就有 `dist/node_modules/.pnpm`（旧镜像实测存在 vue/pinyin-pro/dedent），
   本次没有额外拷贝根 `node_modules`（曾评估拷贝根 node_modules，实测 `dist/node_modules` 已足以满足 importmap，故放弃）。
2. 服务无鉴权、CORS `*`（`F:71-74`），只应在可信网络/反代后面暴露；如需公网需在 Nginx/NPM 层加认证。
   另外 `/writeFile` 的 bodyLimit 是 10GB（`F:126`），不要把端口直接暴露到公网。
3. 没有 HTTPS（`F:211-223` 已注释），部署 HTTPS 交给外层反代。
4. 若上游不接受 `host` 改动，退回 §1.2 的 monkeypatch，其余部分（Entrypoint、健康检查、不挂卷）不变。
5. 挂载自检依赖 `/app/dist/index.html`（构建产物入口，vite 输出）：若以后站点入口改名，
   只需同步改 `docker/entrypoint.sh` 的文件判断，`Dockerfile` 无需改动（不再拷任何标识文件）。
6. 若要“可写数据卷”，推荐挂 `/app/dist/extension` 这类子目录；挂 `/app/dist` 整体会触发 entrypoint 自检拒绝启动（这是有意的）。
