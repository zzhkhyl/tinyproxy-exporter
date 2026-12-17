# 运维注意事项

- **日志轮转**：遵循日志文件的大小回退（`copytruncate`）与 inode 变化（`create`）两种轮转方式，也不会因日志缺失而退出（Exporter 可以先于 tinyproxy 启动）。
- **进程模型**：单个容器里由 `tini` + `entrypoint.sh` 监督两个进程。任一进程退出，另一个会被停止，容器随之退出，由 `restart` / Deployment 负责重启；因此 tinyproxy 崩溃期间不会再有 exporter 指标，告警应同时依赖 Prometheus 的 `up`。
- **来源白名单**：exporter 与探针都走 `127.0.0.1`，仓库自带的 `tinyproxy.conf` 默认放行 `127.0.0.1` 与三个私有网段（`10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`），用于覆盖从宿主机访问已发布端口时出现的 Docker 网关 / VM 地址。一旦出现任何 `Allow`/`Deny`，tinyproxy 的默认策略就变成拒绝；生产环境请按实际客户端网段收紧，并避免把 `8888` 暴露到公网。
- **站点过滤**：默认不启用。要限制能访问哪些站点需手动启用 `Filter`（与 `Allow` 是两回事）；启用时白名单必须放行 StatHost，否则健康检查与 exporter 会一起失效，详见 [过滤配置](filter.md)。
- **权限**：exporter 由 entrypoint 以非 root（uid 10001）运行；tinyproxy 按 `User`/`Group` 降权到 `tinyproxy`。两者读写同一个日志目录，entrypoint 负责把日志文件预创建为 `0644`。
- **不是 root**：容器以 root 启动，tinyproxy 绑定端口后自行降权，exporter 由 `su-exec` 切换用户。

## 升级镜像

生产 compose 与 Kubernetes 都用同一个合并镜像的 GHCR `latest`。它对应本仓库最近一次 `v*` 发布，并同时带上那次构建时的上游 tinyproxy 版本。

```bash
# 生产 compose
docker compose pull && docker compose up -d

# Kubernetes（Deployment 里已是 imagePullPolicy: Always）
kubectl rollout restart deployment/tinyproxy -n tinyproxy
```

想知道某个镜像里装的是哪个上游 tinyproxy 版本（构建时已校验过一致性，这里只是核对）：

```bash
docker run --rm ghcr.io/<owner>/tinyproxy-exporter:latest cat /etc/tinyproxy/VERSION
```

要固定版本而不是跟 `latest`，直接写本仓库的完整 tag，例如 `:0.3.0`。
