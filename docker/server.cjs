// @noname/fs 的 CLI 入口（dist/entry.js）用 minimist({ boolean: true }) 解析参数
// （packages/fs/src/entry.ts:8-12），所有选项值都会被解析成布尔值，无法通过命令行
// 指定端口和托管目录。容器里改用这个脚本，从环境变量读取配置后直接调用 createApp()。
// tsup 的 CJS 产物把默认导出挂在 module.exports.default 上（packages/fs/tsup.config.ts:4 产出 cjs）
const { default: createApp } = require("/app/dist/index.cjs");

const port = Number(process.env.NONAME_PORT || 8089);
const dirname = process.env.NONAME_DIRNAME || "/app/dist";

if (!Number.isInteger(port) || port <= 0 || port > 65535) {
	console.error(`非法的 NONAME_PORT: ${process.env.NONAME_PORT}`);
	process.exit(1);
}

// 监听地址不在这里传：packages/fs/src/index.ts 的 createApp 只认 server/port/debug/dirname
// 四项配置，且 index.ts 调 app.listen 时不带 host，fastify 会把缺省值当成 localhost 拆成
// 127.0.0.1 + ::1 两个回环监听（容器外必然连不上）。
// 该问题由 docker/fastify-bind-all.cjs 在镜像层修补（entrypoint.sh 用 NODE_OPTIONS --require
// 预载），源码保持与上游一致，同步 fork 不会冲突。NONAME_HOST 也由那个补丁读取。
// server: true 表示服务器模式：启动后不再执行 `start <url>` 拉浏览器（index.ts:208）
// 注意返回值：createApp 返回的是 avvio 的 thenable（Promise），await 之后拿到的才是
// Fastify 实例，实例上也才挂得上 "error" 事件。
const app = createApp({ port, dirname, server: true, debug: process.env.NONAME_DEBUG === "1" });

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
