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

# 只做跨平台构建时用 --build-arg TARGETPLATFORM 覆盖成 amd64；默认跟随宿主架构
# （GitHub Actions 的 ubuntu-latest 本身就是 x86_64，CI 无需处理）。
ARG TARGETPLATFORM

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
		# 本地手动构建没有 CI 注入：构建时间取当前时刻，commit 由构建脚本自己读 git
		NONAME_BUILD_TIME="$(date -u +%Y-%m-%dT%H:%M:%SZ)" pnpm build; \
	fi

# 3) 用 pnpm deploy 抽出仅含包自身生产依赖的目录，供运行阶段使用
#    sharedWorkspaceLockfile: false 下根 lock 与包自己的 lock 不一致，
#    显式删掉抽出来的 lock 文件，避免 pnpm 误判项目目录
#    - @noname/fs     Web 客户端静态托管 + 本地文件接口（8089）
#    - @noname/server 联机房间服务（WebSocket，8082）。只需 ws 一个依赖，增量不到 1MB。
#      pnpm deploy 只搬 package.json 声明的东西（files: ["dist"]），不含 tsup 产物，
#      所以先单独 build 再把 dist 拷进 deploy 目录，否则运行阶段缺 /app/server/dist。
RUN pnpm --filter @noname/server build \
	&& pnpm --filter @noname/fs deploy --prod --legacy /opt/noname-fs \
	&& rm -f /opt/noname-fs/pnpm-lock.yaml \
	&& pnpm --filter @noname/server deploy --prod --legacy /opt/noname-server \
	&& rm -f /opt/noname-server/pnpm-lock.yaml \
	&& cp -a /app/packages/server/dist /opt/noname-server/dist

# 4) 给运行阶段准备站点目录（裁剪必须在 debian 里做：运行阶段是 alpine，没有 GNU find）
#    - src/：TS 源码副本（编译中间产物），运行只需要编译好的 js
#    - *.map / *.md / LICENSE：sourcemap、文档，运行时用不到
#    注意：不能动 image/audio/extension 里的任何真实资源。图片地址由代码按
#    `image/character/<name>.jpg` 等固定扩展名拼出（apps/core/noname/init/polyfill.ts:217），
#    换扩展名或转格式都会白屏；getFileList 还会枚举 emotion 目录（noname/library/index.js:202）。
#    用 cp -a 而不是 rsync：少装一个包，构建更快也更少一层
RUN cp -a /app/dist /opt/noname-dist \
	&& rm -rf /opt/noname-dist/src \
	&& find /opt/noname-dist \( -name '*.map' -o -name '*.md' -o -name 'LICENSE' \) -type f -delete

# 5) 把站点拆成若干体积相近的目录，供运行阶段分层 COPY。
#    素材本身已压缩（audio 压缩率 86%、image 97%），拆层不减少总字节，目的是：
#      - 单层变小，拉取可并行、断点重试只影响那一层（之前整块 1.33GB 卡住过一次）
#      - 改代码只让最后一层（约 40MB）失效，素材层命中缓存
#    目录不存在的用 `mkdir -p` 兜底，避免 COPY 因缺少源路径而失败。
RUN mkdir -p /opt/noname-dist-parts/audio \
	&& mv /opt/noname-dist/audio /opt/noname-dist-parts/audio/audio \
	&& mkdir -p /opt/noname-dist-parts/image \
	&& mv /opt/noname-dist/image /opt/noname-dist-parts/image/image \
	&& mkdir -p /opt/noname-dist-parts/misc \
	&& for d in extension font character theme mode card game layout image_raw; do \
		if [ -e "/opt/noname-dist/$d" ]; then mv "/opt/noname-dist/$d" /opt/noname-dist-parts/misc/; fi; \
	done

# ---------- 运行阶段 ----------
# 用 alpine 而不是 bookworm-slim：服务只要 sh + node + 十几 MB 的纯 JS 依赖，
# alpine 基础镜像 172MB 对 230MB，省约 60MB 的常驻层。
FROM node:24-alpine AS runtime

ENV NODE_ENV=production \
	NONAME_HOST=0.0.0.0 \
	NONAME_PORT=8089 \
	NONAME_DIRNAME=/app/dist \
	NONAME_SERVER_PORT=8082

WORKDIR /app

COPY --from=build /opt/noname-fs/ /app/
COPY --from=build /opt/noname-server/ /app/server/

# dist 按体积从大到小分层拷贝：靠前的层几乎不变，靠后的层（代码）随每次提交变化。
# 层顺序固定为 audio(641MB) → image(542MB) → misc(97MB) → 代码(约 40MB)，
# 这样改代码时前三个素材层仍命中缓存，拉取只需最后一块。
COPY --from=build /opt/noname-dist-parts/audio/ /app/dist/
COPY --from=build /opt/noname-dist-parts/image/ /app/dist/
COPY --from=build /opt/noname-dist-parts/misc/ /app/dist/
COPY --from=build /opt/noname-dist/ /app/dist/

COPY docker/entrypoint.sh docker/server.cjs docker/healthcheck.cjs docker/fastify-bind-all.cjs docker/fix-mime.cjs docker/run-server.cjs /app/docker/
RUN chmod +x /app/docker/entrypoint.sh

# 不挂 /app/dist：它同时是静态站点根（packages/fs/src/index.ts:76-81）、文件接口根（packages/fs/src/index.ts:34-46），
# 空卷覆盖后会连 index.html 都没有。需要改扩展 / 自定义资源时按需单独挂子目录，
# 例如 -v ./extension:/app/dist/extension（目录在镜像里已存在，挂载不会覆盖兄弟目录）。

# 8089 Web 客户端（页面 + 本地文件接口），8082 联机 WebSocket 服务
EXPOSE 8089 8082

# 探活不用 127.0.0.1：Docker 的端口发布是从容器 eth0 连入的，服务只绑回环时
# 127.0.0.1 仍然通（假健康）。healthcheck.cjs 用非回环地址探测，能区分这两种情况。
HEALTHCHECK --interval=30s --timeout=8s --start-period=15s --retries=3 \
	CMD ["node", "/app/docker/healthcheck.cjs"]

ENTRYPOINT ["/app/docker/entrypoint.sh"]
