/**
 * @noname/fs 的容器适配补丁：修正 .ts 的 Content-Type。
 *
 * 为什么需要：
 *   @fastify/static 用 @fastify/send 决定 Content-Type，后者在
 *   @fastify/send/lib/send.js:508 直接调用 `mime.getType(path)`。
 *   依赖树里的 mime@3.0.0 把 `.ts` 映射成 `video/mp2t`（MPEG-2 传输流），
 *   于是 /jit-test.ts 返回 `Content-Type: video/mp2t`。
 *
 *   游戏页面（apps/core/scripts/vite-plugin-importmap.ts）把 service-worker.js
 *   注册为 type:"module"，SW 里用 `import("/jit-test.ts")` 探活；浏览器对 module
 *   script 强制校验 MIME，必须是 JavaScript 系类型，否则报
 *   "Failed to load module script: Expected a JavaScript-or-Wasm module script
 *    but the server responded with a MIME type of 'video/mp2t'"，
 *   最终 Service Worker 注册失败 → 即时编译（JIT）能力不可用。
 *
 *   本地用 127.0.0.1 访问时这个错误同样存在，只是常被忽略；经 Cloudflare 隧道
 *   访问后浏览器对 MIME 更严格，问题才暴露出来。
 *
 * 为什么改 mime 实例而不是包住响应：
 *   mime@3 的 Mime.prototype.define(typeMap, force) 支持强制覆盖已有扩展名映射
 *   （force=true 才允许覆盖已存在的 .ts），而 @fastify/send 与 @fastify/static
 *   共用同一个 mime 实例（send 的默认导出上挂着 `mime` 属性），改一次即可全局生效。
 *
 * 为什么用 createRequire 从 @fastify/static 里解析：
 *   @fastify/send 是 @fastify/static 的依赖，位于 /app/node_modules/.pnpm 的嵌套
 *   目录下，不是 /app 的直接依赖，从 /app/docker/ 里写 require("@fastify/send")
 *   会报 Cannot find module。必须借 static 自己的解析路径拿到同一个实例。
 *
 * 用法：由 docker/entrypoint.sh 通过 NODE_OPTIONS --require 预载。
 */

"use strict";

const Module = require("node:module");
const { createRequire } = require("node:module");

// 只覆盖 Web 场景下有歧义的扩展名：
//   ts → 默认 video/mp2t（MPEG-2 传输流），实际是 TypeScript 源码（JIT 探活用）。
//   不能改成 text/typescript —— 浏览器对 module script 只接受 JavaScript 系 MIME
//   （text/javascript、application/javascript 等），text/typescript 仍会被拒绝，
//   报 "MIME type of 'text/typescript'"。
const OVERRIDES = {
	"application/javascript": ["ts"],
};

const STATIC_PKG = "@fastify/static";

const originalLoad = Module._load;
let patched = false;
let staticRequire = null;

function resolveSend() {
	if (staticRequire) return staticRequire.resolve("@fastify/send");
	// 从 @fastify/static 所在目录创建 require，走依赖树默认解析
	const staticEntry = require.resolve(STATIC_PKG, { paths: ["/app"] });
	staticRequire = createRequire(staticEntry);
	return staticRequire.resolve("@fastify/send");
}

function installMimeOverrides() {
	if (patched) return true;
	let send;
	try {
		send = staticRequire ? staticRequire("@fastify/send") : require(resolveSend());
	} catch (err) {
		// @fastify/static 未安装时不致命：只是失去 JIT 探活能力，站点照常可玩
		console.warn(`[noname] 跳过 mime 修正：${err && err.message ? err.message : err}`);
		return false;
	}
	const mime = send && send.mime;
	if (!mime || typeof mime.define !== "function") {
		console.warn("[noname] 跳过 mime 修正：@fastify/send 上没有可用的 mime 实例");
		return false;
	}
	// force=true：.ts 已被 mime 库登记为 video/mp2t，不 force 会抛错
	mime.define(OVERRIDES, true);
	patched = true;
	return true;
}

// 拦截 @fastify/static 的加载：它 require 了 @fastify/send，此时 mime 已就绪。
// 必须在返回给调用方之前改好映射，否则首次请求就可能拿到旧类型。
Module._load = function patchedLoad(request) {
	if (request === STATIC_PKG) {
		try {
			staticRequire = createRequire(require.resolve(STATIC_PKG, { paths: ["/app"] }));
		} catch {
			/* 交给下面统一报错 */
		}
		installMimeOverrides();
	}
	return originalLoad.apply(this, arguments);
};

// 直接预载本文件（--require）时也装一次，覆盖调用方自行加载 send 的场景
installMimeOverrides();

module.exports = { installMimeOverrides, OVERRIDES };
