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
