# Docker Hub 自动发布（CI 配置说明）

`.github/workflows/docker-publish.yml` 会在代码更新时自动构建镜像并推送到 Docker Hub。
本文说明它**需要你提供哪些信息**、怎么配、以及触发与打标签的规则。

> 这个文件是给你自己的 fork 用的，**不要提给上游 PR**：上游（libnoname/noname）
> 有自己的发布节奏，Docker 镜像是你 fork 里的额外能力。

## 1. 你需要提供的信息（只有 2 个必填）

| 名称 | 类型 | 用途 | 注意 |
| --- | --- | --- | --- |
| `DOCKERHUB_USERNAME` | Repository **Secret** | Docker Hub 账号名（登录用、默认镜像名第一段） | — |
| `DOCKERHUB_TOKEN` | Repository **Secret** | Docker Hub **Access Token**（Read & Write） | 不要用账号密码 |

> 用 Access Token 而不是密码：可随时吊销、可限定 Read/Write 范围。
> Docker Hub → 右上角头像 → Account settings → Personal access tokens → Generate new token。

可选（不填就走默认）：仓库 **Variables** → `DOCKERHUB_REPOSITORY`
想推送到 `<用户名>/<别的名字>` 或组织仓库时使用；默认镜像是 `<DOCKERHUB_USERNAME>/noname`。
设了它就连用户名那段也不用改 YAML。

不需要：`GITHUB_TOKEN`（工作流只用 `permissions: contents: read`，检出代码用内置 token 即可）。

## 2. 配置步骤（在你自己的 fork 上）

1. 在 Docker Hub 建好仓库 `<你的用户名>/noname`（首次 push 也会自动创建，前提是该命名空间允许自动创建）。
2. 你 fork 的仓库 → **Settings → Secrets and variables → Actions**：
   - **New repository secret** → `DOCKERHUB_USERNAME` = 你的 Docker Hub 用户名；
   - **New repository secret** → `DOCKERHUB_TOKEN` = 刚才生成的 Access Token。
3. 推送提交到 fork 的 `main`（或 **Actions → Publish Docker image → Run workflow**）验证一次。
4. 若想推 tag 版本：在 fork 里打 `v1.11.7` 之类的标签并推送。

## 3. 触发与镜像标签

| 触发 | 产出的标签 | 例子 |
| --- | --- | --- |
| push 到 `main` | `latest`、`edge` | `xxx/noname:latest` |
| 推送 tag `v*` | `<package.json 版本号>` | `xxx/noname:1.11.7` |
| 手动 workflow_dispatch | 取决于当前 ref | — |

### 上游自动同步（`.github/workflows/upstream-sync.yml`）

`upstream-sync.yml` 每天定时检查上游 `libnoname/noname` 两次（UTC 02:00 / 14:00，即北京时间 10:00 / 22:00），也可在 Actions 页面手动运行：

- 上游 `main` 有本 fork 尚未包含的提交时，自动合并进本仓库 `main` 并推送，然后触发 `docker-publish.yml`（`main`）更新 `latest`、`edge`。
- 上游发布新的正式 release（跳过 draft / prerelease）且本仓库尚无同名 `v*` tag 时，以该 release 源码叠加本仓库独有的 Docker 文件生成发布提交、打 `v*<版本号>` tag，并触发 `docker-publish.yml` 构建固定版本号镜像；同时触发 `main` 构建更新 `latest`、`edge`。
- 判断是否需要同步只依赖 `git merge-base` 与本仓库 tag，不需要额外配置；仓库内置 `GITHUB_TOKEN` 已授予 `contents: write` 与 `actions: write`，无需新增 Secret。
- 上游合并与 fork 的 Docker 文件发生冲突时工作流直接失败，需要人工解决冲突后再运行。

- **版本号标签只在推 tag 时出现**。主干上的 `apps/core/package.json` 写着「下一个待发布版本」
  （上游刚发 `v1.11.6.1` 时 main 已经是 `1.11.7`），若 main 也打这个号，标签会被后续提交反复覆盖，
  等正式发布时内容早已不是那个版本。当前已有 `v1.11.7` tag，对应镜像 `xxx/noname:1.11.7` 已发布。
- **早于 Docker 支持的版本没有镜像**。`Dockerfile`、`docker/` 与 `docker-publish.yml` 是合入
  `v1.11.6.1` **之后**才加的，所以给 `v1.11.6.1` 这个 tag 推上去也构建不出来——那一版源码里没有这些文件。
  同理不能拿旧 tag 起分支再 cherry-pick Docker 提交来「补历史版本」，那是自维护陈旧的游戏代码。
- `latest` 只在默认分支上打，**打 tag 不会覆盖 `latest`**，避免发版把最新镜像回退。
- 标签名取自 `apps/core/package.json` 的 `version`，不从 tag 名解析：本仓库历史 tag 里
  有 `v1.11.6.1` 这类四段版本，semver 解析会失败。
- **不生成 `sha-*` 标签**：每次提交都新增一个，会在 Hub 上不断堆积。要锁定历史构建请用镜像 digest。
- 只改 `**.md` 或 `LICENSE` 不触发（`paths-ignore`）；改 Dockerfile / 源码 / 构建脚本都会触发。
- `GITHUB_TOKEN` 推的提交不会触发别的 workflow，所以 `upstream-sync.yml` 合并或打 tag 后通过 `workflow_dispatch` 显式启动 `docker-publish.yml`；`docker-publish.yml` 不会再触发其他构建，不存在死循环。
- 每次运行都用 `cache-from/to type=gha` 的层缓存，改一个小文件时重建一般 1–2 分钟。
- 构建完会起一个临时容器冒烟测试：`/checkDir?dir=.` 与 `/index.html` 必须 200，否则本次运行为红。
  探针在容器内部执行（`docker exec ... node -e fetch`），不走宿主端口映射——走到映射层会因为
  fastify 只绑回环而误报（见 `docs/docker-run-plan.md` 的根因分析）。

## 4. 使用方怎么拉

```bash
docker pull xxx/noname:latest
docker run -d --name noname --restart unless-stopped -p 18089:8089 xxx/noname:latest
```

固定版本更稳：`docker pull xxx/noname:1.11.7`。换机器不需要源码。

## 5. 注意

- 平台固定 `linux/amd64`。要加 ARM 时把 `platforms:` 改成 `linux/amd64,linux/arm64` 并加
  `docker/setup-qemu-action`；本机是 x86_64，跨架构构建要额外时间（QEMU 模拟很慢）。
- 镜像 1.51GB（audio 641M + image 542M），`docker push` 实际传输约 1.16GB（素材已是压缩格式，gzip 无效）。
  首次推送慢，之后靠层缓存增量很小。
- 仓库里 `build.yml` 只负责把 `dist` 推到 `build-output` 分支，与本工作流互不依赖。
