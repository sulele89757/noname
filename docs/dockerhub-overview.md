<!--
  无名杀（Noname）Docker 镜像 —— Docker Hub 仓库简介

  本文件是 Docker Hub 仓库页 Overview 的唯一来源：
  .github/workflows/docker-publish.yml 的「Sync Docker Hub overview」步骤会在
  每次镜像构建成功后，把这里的内容 PATCH 到仓库的 full_description。
  改完提交即可，不要再手动去 Hub 网页上编辑（会被下一次构建覆盖）。
-->

# 无名杀（Noname）—— 开箱即用的 Docker 镜像

> **本项目的一切荣誉属于无名杀原作者与全体贡献者。**
>
> 无名杀是一款基于 HTML5 / JavaScript / TypeScript 的开源卡牌策略游戏，支持全端跨平台游玩与模块化扩展。
> 上游仓库：**[libnoname/noname](https://github.com/libnoname/noname)** —— 请先给原项目点 Star。
>
> **本镜像并非官方镜像**，是按上游源码打包的第三方部署方式，由社区成员自行维护。
> 游戏内容、规则、武将、卡牌版权与维护归上游项目及各位贡献者所有，本镜像只做容器化封装。
>
> 若此镜像让您产生了任何收益，请优先回馈上游项目。

## 这是什么

把无名杀的 Web 端产物 + 官方本地文件服务（`@noname/fs`，基于 Fastify）+ 官方联机服务（`@noname/server`，基于 ws）打包成单容器镜像。
镜像**自包含**：不需要 clone 源码、不需要 Node 环境，`docker run` 一条命令就能玩，还能开房间联机。

- 上游代码：https://github.com/libnoname/noname （GPL-3.0-only）
- 架构：`linux/amd64`
- 镜像内监听端口：**8089**（Web）/ **8082**（联机 WS）

## 快速开始

```bash
docker run -d \
  --name noname \
  --restart unless-stopped \
  -p 18089:8089 \
  -p 18080:8082 \
  sulele89757/noname:latest
```

然后浏览器打开 **http://localhost:18089** 即可。

局域网内其他设备访问：`http://<宿主机内网 IP>:18089`。

### 联机

服务端已经在容器里跑起来了。玩家在游戏内「联机」界面填写联机地址即可：

| 场景 | 填什么 |
| --- | --- |
| 同一局域网 | `<宿主机内网 IP>:18080` |
| 已配 Cloudflare Tunnel | `https://你的域名/ws` |

只想单机玩、不需要联机时，加 `-e NONAME_DISABLE_SERVER=1`，容器内就只跑 Web 服务。

### 固定版本

```bash
docker pull sulele89757/noname:1.11.7     # 当前已发布的版本
docker pull sulele89757/noname:latest     # 跟随主干
```

标签规则：

| 标签 | 何时出现 | 含义 |
| --- | --- | --- |
| `latest` | 默认分支每次构建 | 主干最新构建，内容会滚动更新 |
| `edge` | 默认分支每次构建 | 同 `latest` |
| `<版本号>` | 上游发布新 release 时自动同步，或本仓库手动打版本 tag | 对应 `apps/core/package.json` 的正式发布版本，不会被后续提交覆盖 |

> **关于版本号标签**
>
> 版本号取自 `apps/core/package.json`，由定时任务在上游发布新 release 时自动在本仓库打 `v*` tag 生成，
> 也可手动打 tag 生成；主干提交不会打版本号标签，所以 `latest` 滚动前进时不会把已发布的版本号指向新内容。
>
> 目前可用：**`1.11.7`**。
>
> 需要说明的是，`1.11.6.1` 及更早的版本**没有对应镜像**——Docker 构建脚本
> （`Dockerfile`、`docker/`、`.github/workflows/docker-publish.yml`）是在 `v1.11.6.1` 之后才加入的，
> 那一版源码里没有这些文件，无法构建。想锁定某个具体构建也可以用镜像 digest
> （`docker pull` 后看 `docker images --digests`，或 Hub 的 tag 详情页）。

## 可选配置

全部通过环境变量传入（`-e KEY=VALUE`）：

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `NONAME_PORT` | `8089` | Web 服务监听端口，改这里时映射也要同步改 |
| `NONAME_DIRNAME` | `/app/dist` | 托管的站点目录，文件读写接口只允许访问该目录内 |
| `NONAME_HOST` | `0.0.0.0` | Web 监听地址。**必须是 `0.0.0.0`**，填回环地址会直接拒绝启动（见下方说明） |
| `NONAME_DEBUG` | 未设置 | 设为 `1` 打开请求日志 |
| `NONAME_SERVER_PORT` | `8082` | 联机服务端口 |
| `NONAME_DISABLE_SERVER` | 未设置 | 设为 `1` 只启动 Web 服务，不跑联机服务 |

例：换端口并开日志

```bash
docker run -d --name noname -p 9000:9100 \
  -e NONAME_PORT=9100 -e NONAME_DEBUG=1 \
  sulele89757/noname:latest
```

## 注意事项

**存档在哪里**
游戏进度与自定义内容保存在**浏览器的 localStorage** 里，不在容器里。
换浏览器、清缓存、换设备都会看不到原来的存档 —— 请自行使用游戏内的导出功能备份。

**不要挂载 `/app/dist`**
它是静态站点根（同时也是文件接口的根）。
给它挂一个空卷或空目录，镜像里的游戏本体就会被覆盖成空目录，页面直接打不开；容器会自检并拒绝启动。

确实要替换某些资源时，请**只挂子目录**，例如：

```bash
-v ./my-extension:/app/dist/extension
```

**惠及公网前请加防护**
容器内置的文件接口（`/writeFile` 等）**没有鉴权**，且允许 10GB 级别的上传请求体。
联机服务同样没有鉴权限制，任何人都能连接并开房。
默认只适合**本机或可信内网**使用。要暴露到公网，请自己在前面加一层反向代理与访问控制。

**公网暴露建议（Cloudflare Tunnel）**
联机服务支持任意路径的 WebSocket 握手，因此可以用**一个域名 + 路径前缀**同时挂 Web 与联机服务。`cloudflared` 配置示例：

```yaml
tunnel: <你的 tunnel id>
credentials-file: /path/to/<tunnel id>.json

ingress:
  # 联机 WS：路径前缀 /ws 转发到 8082
  - hostname: noname.example.com
    path: /ws
    service: http://localhost:18080
  # Web 页面：其余路径转发到 8089
  - hostname: noname.example.com
    service: http://localhost:18089
  - service: http_status:404
```

玩家在游戏内填 `https://noname.example.com/ws` 即可联机；页面访问 `https://noname.example.com`，SW 也能正常注册。

> 注意：`path` 只做前缀匹配，Cloudflare 默认**不剥离**路径，游戏客户端填写的地址本身带 `/ws`，两边一致即可；服务端不校验路径。

**资源占用**
镜像约 1.5GB，其中绝大部分是游戏素材（音频 641MB + 图片 542MB），这是游戏本身的体积，不是镜像冗余。
常驻内存很小：容器内跑两个 Node 进程（Web + 联机），都只占几十 MB。

**关于 Service Worker**
游戏用 Service Worker 提供「即时编译（JIT）」能力，而浏览器只在 **secure context** 下允许注册它：

| 访问方式 | SW 可用 |
| --- | --- |
| `http://localhost:18089` | ✅ |
| `http://127.0.0.1:18089` | ✅ |
| `http://<内网 IP>:18089` | ❌（内网 IP 不算 secure context） |
| `https://任意域名` | ✅ |

用内网 IP 走 HTTP 访问时，SW 注册失败，游戏**仍可正常游玩**，只是没有 JIT 扩展能力。
要完整功能，请在前面加一层 HTTPS（反向代理 + 自签证书，或 Cloudflare Tunnel 之类的隧道服务，后者会自动签发证书）。

## 相关链接

- 上游源码与更新日志：https://github.com/libnoname/noname
- 上游提交 Issue / PR：https://github.com/libnoname/noname/issues
- 许可证：GPL-3.0-only（见上游仓库 `LICENSE`）

---

*本镜像与无名杀官方团队无隶属关系。遇到游戏内容、平衡性、武将技能问题，请到上游仓库反馈；只有容器/部署层面的问题才与本镜像有关。*
