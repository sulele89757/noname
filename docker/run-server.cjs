// @noname/server 的容器启动包装，替代它自带的 CLI（/app/server/dist/cli.js）。
//
// 为什么不直接用 cli.js：
//   cli.ts 只从 --port/-p 或环境变量 PORT 取端口。容器里同时跑 Web 服务（@noname/fs）
//   和联机服务，若两者都读 PORT 会互相串味；这里改用 NONAME_SERVER_* 命名空间。
const path = require("node:path");

const { createServer } = require(path.join("/app/server", "dist", "index.cjs"));

const port = Number(process.env.NONAME_SERVER_PORT || 8082);

if (!Number.isInteger(port) || port <= 0 || port > 65535) {
	console.error(`[noname-server] 非法的 NONAME_SERVER_PORT: ${process.env.NONAME_SERVER_PORT}`);
	process.exit(1);
}

// 监听地址不需要传：packages/server/src/types.ts 的 ServerOptions 只有 port，
// createServer 内部 `new WebSocketServer({ port })` 未指定 host，ws 会监听所有接口，
// 容器外经端口映射即可连入。
const server = createServer({ port });

const stop = async signal => {
	console.log(`[noname-server] 收到 ${signal}，停止联机服务`);
	try {
		await server.stop();
	} catch (err) {
		console.error(`[noname-server] 停止时出错: ${err && err.stack ? err.stack : err}`);
	}
	process.exit(0);
};

process.on("SIGINT", () => stop("SIGINT"));
process.on("SIGTERM", () => stop("SIGTERM"));

server.start().then(
	() => console.log(`[noname-server] 联机服务已启动，监听端口 ${port}`),
	err => {
		console.error(`[noname-server] 启动失败: ${err && err.stack ? err.stack : err}`);
		process.exit(1);
	}
);
