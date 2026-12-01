/**
 * @noname/fs 的容器适配补丁：让 Fastify 的 listen 显式绑到 0.0.0.0。
 *
 * 为什么需要：
 *   fastify@5 在 listen 不传 host 时，把缺省值当成 "localhost"（见
 *   fastify/lib/server.js 的 listenOptions.host ?? 'localhost'），随后走
 *   multipleBindings()，把 "localhost" 用 dns.lookup(..., { all: true }) 解析成
 *   127.0.0.1 和 ::1 两个回环地址分别监听。
 *   容器里 Docker 的端口发布是从容器 eth0 连入的，回环监听收不到 → 宿主侧表现为
 *   “连接被重置 / ERR_CONNECTION_RESET”，换任何宿主端口都无效；
 *   而此时容器内探 127.0.0.1 仍然通，健康检查会出现假阳性。
 *
 * 为什么补在实例的 listen 上，而不是构造参数上：
 *   构造阶段的 { logger, ... } 只是实例默认项，listen 自己会用
 *   `listenOptions.host ?? 'localhost'` 重新取值，构造参数里的 host 会被覆盖。
 *   真正决定绑定地址的是 listen()，所以必须在实例层包一层。
 *   也不能改 Fastify.prototype.listen——listen 是实例自有属性，原型上没有。
 *
 * 为什么放在镜像层而不是改源码：
 *   这是为容器化做的适配，不属于游戏逻辑。放在 docker/ 下由 Dockerfile 在构建阶段
 *   套用，源码保持与上游一致，同步 fork/上游时不会冲突。
 *
 * 用法：node --require /app/docker/fastify-bind-all.cjs /app/docker/server.cjs
 *   （由 docker/entrypoint.sh 通过 NODE_OPTIONS 注入）
 */

"use strict";

const Module = require("node:module");

const DEFAULT_HOST = process.env.NONAME_HOST || "0.0.0.0";

const wrappedFactories = new WeakMap();
const originalLoad = Module._load;

function wrapInstance(instance) {
	// 只包装 Fastify 实例：它的 listen 返回 this，并有 server 属性。
	if (!instance || typeof instance !== "object" || typeof instance.listen !== "function") return instance;
	if (wrappedInstances.has(instance)) return instance;

	const originalListen = instance.listen;
	instance.listen = function patchedListen(listenOptions, ...rest) {
		const opts = listenOptions && typeof listenOptions === "object" ? listenOptions : {};
		// 调用方显式指定了 host（非空字符串）就尊重它，只补缺省的情况
		if (typeof opts.host === "string" && opts.host !== "") {
			return originalListen.call(this, opts, ...rest);
		}
		return originalListen.call(this, { ...opts, host: DEFAULT_HOST }, ...rest);
	};
	wrappedInstances.add(instance);
	return instance;
}

const wrappedInstances = new WeakSet();

Module._load = function patchedLoad(request) {
	const exported = originalLoad.apply(this, arguments);
	if (request !== "fastify" || typeof exported !== "function") return exported;

	let wrapped = wrappedFactories.get(exported);
	if (!wrapped) {
		wrapped = new Proxy(exported, {
			apply(target, thisArg, args) {
				return wrapInstance(Reflect.apply(target, thisArg, args));
			},
		});
		wrappedFactories.set(exported, wrapped);
	}
	return wrapped;
};

module.exports = { DEFAULT_HOST };
