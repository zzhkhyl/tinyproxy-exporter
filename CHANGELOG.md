# 更新日志

本文件记录所有值得注意的改动。格式参考 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，
版本号遵循[语义化版本](https://semver.org/lang/zh-CN/)。

## [Unreleased]

### 新增

- 新增 `tinyproxy_log_denied_by_host_total{host,reason}` 指标与 Grafana “Top denied hosts” 面板；目前只有 `reason="filter"` 能从日志归属到 host
- 站点过滤（白名单）：`Filter` / `FilterType` / `FilterDefaultDeny`，**默认关闭**，按需启用，详见 [docs/filter.md](docs/filter.md)
- 单文件 Kubernetes 清单 `k8s/tinyproxy.yaml`：Namespace / ConfigMap / Deployment / Service / ServiceMonitor / PrometheusRule
- 开发测试（`docker-compose.dev.yml`）与生产（`docker-compose.yml`）两套独立 compose 配置
- 打 tag 自动构建并推送镜像到 GHCR 的 workflow（`.github/workflows/release.yml`）
- push / PR 的 CI 门禁（gofmt / go vet / go test / 清单校验，`.github/workflows/ci.yml`）
- `docs/` 主题文档：指标、接入方式、流量统计、过滤、运维、限制

### 修复

- **默认清单部署后代理不可用**：白名单里没有放行 StatHost，而容器探针（Dockerfile `HEALTHCHECK`、compose healthcheck、K8s liveness/readiness）请求的正是 `http://tinyproxy.stats/`，该请求同样经过过滤器，于是探针持续 403 失败——K8s 下 Pod 永不 Ready、Service 没有 Endpoints，exporter 统计通道同时失联。规则文件现在放行 `tinyproxy.stats`，并把过滤默认关闭
- [docs/filter.md](docs/filter.md) 中"StatHost 不必放行，tinyproxy 在过滤检查之前就应答"的结论与实际行为相反，已改正
- [docs/filter.md](docs/filter.md) 补充 fnmatch 通配语义：`*.example.com` 不匹配裸域名 `example.com`，示例中的裸域名已补齐

### 变更

- **破坏性变更：tinyproxy 与 exporter 合并为一个镜像、一个容器**
  - exporter 与代理共享网络命名空间，通过 `http://127.0.0.1:8888` 访问统计页；启用 `Allow` 来源白名单时不再需要为 exporter 放行一个随容器重建变化的 IP，`Allow 127.0.0.1` 即可
  - 镜像从 `tinyproxy` + `tinyproxy-exporter` 两个变为一个 `tinyproxy-exporter`；根目录新增 `Dockerfile`、`Dockerfile.slim`、`entrypoint.sh`，删除 `tinyproxy/Dockerfile`、`tinyproxy/entrypoint.sh` 与 `exporter/Dockerfile*`
  - 新镜像由 `tini` + `entrypoint.sh` 监督两个进程：任一进程退出，容器随之退出并由 restart 策略 / Deployment 重启。因此 tinyproxy 崩溃期间不再有 exporter 指标，告警应同时依赖 `up`
  - `docker-compose.yml` / `docker-compose.dev.yml` / `k8s/tinyproxy.yaml` 均改为单容器、同时暴露 `8888` 与 `9119`
  - compose 内代理的 DNS 名从 `tinyproxy:8888` 变为 `tinyproxy-exporter:8888`（同一个服务同时提供代理与指标端口）；K8s 的两个 Service 名称保持不变
  - `TINYPROXY_PROXY_URL` 默认值从 `http://tinyproxy:8888` 改为 `http://127.0.0.1:8888`
  - `tinyproxy/tinyproxy.conf` 的默认 `Allow` 从 `0.0.0.0/0` 收紧为 `127.0.0.1` 加三个私有网段（覆盖 Docker 网关 / Docker Desktop VM 地址）；K8s ConfigMap 仍保留 `0.0.0.0/0` 以便开箱可用，并注明按集群网段收紧
  - 接口流量统计不再需要 `network_mode: "service:tinyproxy"`，`eth0` 天然就是本容器的网卡
  - release workflow 只构建、发布一个镜像；镜像 tag 仍跟随仓库 `v*` tag，内置的上游 tinyproxy 版本写入 OCI label 与 `/etc/tinyproxy/VERSION`。旧的 `ghcr.io/<owner>/tinyproxy` 停止更新，已发布的 tag 保留
- 明确 `tinyproxy_log_requests_by_host_total` 包含被 `Filter` 拒绝的请求尝试（请求行先于过滤判定写入日志），Grafana “Top request hosts” 面板文案同步
- 站点过滤默认关闭（`Filter` / `FilterType` / `FilterDefaultDeny` 在 `tinyproxy.conf` 与 K8s ConfigMap 里均为注释状态）：一个代理镜像的开箱行为不应被硬编码域名清单限制
- 镜像 tag 跟随手动打的 `v*` git tag，只保留精确版本（如 `:0.3.0`）与 `:latest`，不推 `{{major}}.{{minor}}` / `{{major}}` 浮动 tag
- 内置的 tinyproxy 版本跟随基础镜像的 Alpine 仓库：构建前解析并校验，写入 OCI label 与 `/etc/tinyproxy/VERSION`，也出现在 `tinyproxy_stathost_info{version=...}` 指标里
- 新增 `make upstream-version`，用于查看基础镜像里 tinyproxy 的上游版本
- 生产镜像来源统一为 `ghcr.io/<owner>/tinyproxy-exporter:latest`
- 文档从 README 拆分到 `docs/`，README 只保留总览与索引
- Go module 路径改为 `github.com/zzhkhyl/tinyproxy-exporter`

[Unreleased]: https://github.com/zzhkhyl/tinyproxy-exporter/commits/main
