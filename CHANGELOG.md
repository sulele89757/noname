## [未发布]
### 新增
- 新增 `.github/workflows/upstream-sync.yml`：每天两次定时检查上游 `libnoname/noname`，自动合并上游 `main` 并在上游发布新 release 时同步 fork 版本 tag，触发 `docker-publish.yml` 构建 `latest`、`edge` 与版本号镜像；影响 CI/CD 流程，无需迁移。
