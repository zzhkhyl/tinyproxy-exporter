# 已验证内容与已知限制

单元测试（CI 的 `go` job）覆盖：

- `gofmt` / `go vet` / `go test -race ./...` 全部通过；用例覆盖三种统计页形态、真实日志行分类（含日志轮转、截断、半行、主机基数上限）、`/proc/net/dev` 解析与配置校验。
- 端到端产生代理流量后，`tinyproxy_log_requests_total{method}`、`tinyproxy_log_requests_by_host_total{host}`、`established`/`closed` 计数与日志内容一致，`parse_errors` 为 0。

合并镜像（CI 的 `image` job 会构建并冒烟）：

- 由根目录 `Dockerfile` 构建（Go builder → alpine + tinyproxy），`tini` + `entrypoint.sh` 监督两个进程；exporter 通过 `127.0.0.1:8888` 访问代理，并读取同一文件系统的日志。
- 日志文件由 entrypoint 预先创建为 `0644`，因此 uid 10001 的 exporter 可以读取降权后的 tinyproxy 写入的日志。

已知限制：

- **两个进程共用一个重启单元**：tinyproxy 或 exporter 任一退出，容器都会退出。tinyproxy 崩溃期间没有 exporter 指标可看，告警需要同时依赖 Prometheus 的 `up`。
- **镜像以 root 启动**：tinyproxy 需要 root 才能按 `User`/`Group` 降权；exporter 本身由 `su-exec` 切到 uid 10001。Kubernetes 的 `restricted` Pod Security Standard 不会接受这份清单。
- **无原生流量字节指标**，原因与替代方案见[流量统计](traffic.md)。
- `tinyproxy_requests_total` 来自统计页，含义是「已接受连接数」且含 Exporter 自身的抓取；需要纯粹的请求数请使用 `tinyproxy_log_requests_total`。
- `TINYPROXY_LOG_MAX_HOSTS` 之外的 host 会归并到 `__other__`，会丢失长尾分布细节。
- 统计页计数器依赖「数值回退 = 进程重启」的推断；若 Exporter 自身重启，偏移量会丢失并导致这几个 counter 回退一次（Prometheus 会按 counter reset 处理）。
