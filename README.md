# tinyproxy-exporter

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![Go](https://img.shields.io/badge/Go-1.26-00ADD8?logo=go)](exporter/go.mod)
[![CI](https://github.com/zzhkhyl/tinyproxy-exporter/actions/workflows/ci.yml/badge.svg)](https://github.com/zzhkhyl/tinyproxy-exporter/actions/workflows/ci.yml)
[![Release](https://github.com/zzhkhyl/tinyproxy-exporter/actions/workflows/release.yml/badge.svg)](https://github.com/zzhkhyl/tinyproxy-exporter/actions/workflows/release.yml)

English | [简体中文](README.zh-CN.md)

A deployable way to expose Tinyproxy runtime data as Prometheus metrics. **Tinyproxy and the exporter run in the same container**: the exporter reaches the proxy over `127.0.0.1:8888` and reads the proxy log from the same filesystem. With a source allowlist (`Allow`) enabled, there is no longer a random container IP to whitelist for the exporter.

- `Dockerfile` — combined image: a statically built Go exporter plus `apk add tinyproxy` on Alpine, supervised by `tini` and `entrypoint.sh`.
- `tinyproxy/` — `tinyproxy.conf`, the machine-readable `StatFile` template and the filter rules used inside the image.
- `exporter/` — the Go Prometheus exporter. It collects metrics through two independent channels (**StatHost scraping** and **incremental log parsing**) and serves them on `/metrics`.
- `docker-compose.yml` / `docker-compose.dev.yml` — production and development compose files for the single container.
- `k8s/`, `prometheus/`, `grafana/` — a single-file Kubernetes manifest, scrape example and an importable Grafana dashboard.

> `tinyproxy-master/` (a local copy of the upstream sources, GPL-2.0) is only a parsing reference. It is not part of the build and is not checked in, see [`.gitignore`](.gitignore).

---

## Highlights

- **Two independent channels**: statistics-page scraping and log parsing do not depend on each other. A failure only appears in `tinyproxy_exporter_source_up{source}`; the exporter stays up.
- **Three statistics-page formats**: the custom `StatFile` template, Alpine's built-in HTML table, and the hard-coded page used when no `StatFile` is configured.
- **Robust log tailing**: handles both `copytruncate` and `create` rotation, truncation, partial lines and the "exporter starts before the proxy" race.
- **Self-scrape isolation**: the exporter's own StatHost requests are counted separately in `tinyproxy_log_stathost_requests_total` and never pollute business request metrics.
- **Site filtering (off by default)**: an optional `Filter` allowlist with documentation; disabled by default so a proxy image does not hard-code a domain list. Filtered requests are exported as `tinyproxy_log_denied_total{reason="filter"}`.
- **Per-host denials**: `tinyproxy_log_denied_by_host_total{host,reason}` records filter denials per target host.
- **Optional interface traffic**: reading `/proc/net/dev` gives container-level byte rates when the exporter shares tinyproxy's network namespace (which the combined image does).
- **Observability out of the box**: ServiceMonitor, PrometheusRule alerts and a 19-panel Grafana dashboard.

---

## Architecture

```mermaid
flowchart LR
  subgraph C["tinyproxy-exporter container (same network namespace)"]
    TPX["tinyproxy -d :8888"]
    LOGF[("tinyproxy.log 0644")]
    STATF["statpage.txt template"]
    ST["statistics scraper"]
    LP["log tail parser"]
    TF["interface traffic (optional)"]
    SN["metrics snapshot"]
    CO["Prometheus collector"]
    STATF --> TPX
    TPX --> LOGF
    ST -->|"loopback GET http://tinyproxy.stats/"| TPX
    LP -->|"same filesystem"| LOGF
    ST --> SN
    LP --> SN
    TF --> SN
    SN --> CO
  end
  CO -->|"GET /metrics"| PROM["Prometheus"]
  PROM --> GRAF["Grafana"]
```

The two channels are independent. A failure in one is reflected in `tinyproxy_exporter_source_up{source}` without affecting the other, and never exits the exporter.

---

## Quick start

There are two compose configurations: `docker-compose.yml` for production (pulls the `latest` image from GHCR) and `docker-compose.dev.yml` for local development (builds the image locally).

You can also pull the image directly (`<owner>` is the repository owner), or build the binary from `exporter/` with `make build`:

```bash
docker pull ghcr.io/<owner>/tinyproxy-exporter:latest
```

Shortest compose path:

```bash
# Production: pull and start
docker compose up -d

# Development: build and start locally
docker compose -f docker-compose.dev.yml up -d --build

# Use the proxy
curl -x http://127.0.0.1:8888 http://example.com/

# Open the tinyproxy StatHost page (must go through the proxy)
curl -s -x http://127.0.0.1:8888 http://tinyproxy.stats/

# Inspect metrics and health
curl -s http://127.0.0.1:9119/metrics | grep '^tinyproxy'
curl -s http://127.0.0.1:9119/healthz
```

If the build host cannot reach `dl-cdn.alpinelinux.org` or `proxy.golang.org` (for example an IPv6-only or offline network), point the build at a working mirror. This only affects local development builds:

```bash
cp .env.example .env
# Edit .env:
#   APK_MIRROR=https://mirrors.aliyun.com/alpine
#   GOPROXY=https://mirrors.aliyun.com/goproxy,direct
docker compose -f docker-compose.dev.yml up -d --build
```

The same arguments work with the Makefile: `make images APK_MIRROR=... GOPROXY=...`.

---

## Development vs production deployment

All three deployment options use the same combined image, `ghcr.io/<owner>/tinyproxy-exporter` (`<owner>` is the repository owner):

| File | Purpose | Image |
| --- | --- | --- |
| `docker-compose.yml` | Production | GHCR `latest`, `pull_policy: always` |
| `docker-compose.dev.yml` | Development | Local `build:` (`up --build` picks up changes) |
| `k8s/tinyproxy.yaml` | Kubernetes | GHCR `latest`, `imagePullPolicy: Always` |

`latest` is published by [`.github/workflows/release.yml`](.github/workflows/release.yml) when a tag is pushed; see [Publishing to GHCR](#publishing-to-ghcr).

Differences between the compose files:

| Aspect | Production `docker-compose.yml` | Development `docker-compose.dev.yml` |
| --- | --- | --- |
| Service definition | `image: …:latest` + `pull_policy: always`; `restart: unless-stopped`, `mem_limit`/`cpus` and log rotation limits | `build:` points at the local Dockerfile (`up --build`); no resource or log limits |
| Networking | Host ports bind loopback only (`TINYPROXY_BIND` / `EXPORTER_BIND` default to `127.0.0.1`) | Host ports bind `0.0.0.0` for LAN/debugging |
| Volumes | Named volume `tinyproxy-logs`; `${TINYPROXY_CONF}` is mounted read-only to override the built-in config | Bind mounts `./data/logs` (easy `tail -f` on the host) and `./tinyproxy/tinyproxy.conf` |
| Environment | `LOG_LEVEL=info`, `TINYPROXY_LOG_FROM_START=false` (only count requests after startup) | `LOG_LEVEL=debug`, `TINYPROXY_LOG_FROM_START=true` (parse existing logs while testing the classifier) |
| Compose project | `name: tinyproxy` | `name: tinyproxy-dev` (isolated networks and volumes) |

Both bind host ports `8888` and `9119` by default. To run them side by side, change the ports for one of them:

```bash
TINYPROXY_PORT=8889 EXPORTER_PORT=9120 \
  docker compose -f docker-compose.dev.yml up -d --build
```

The Makefile equivalents are `make up` / `make up-dev` (and `down` / `down-dev`, `logs` / `logs-dev`).

---

## Endpoints

| Port / path | Description |
| --- | --- |
| `8888` (tinyproxy) | HTTP proxy port; a request with `Host: tinyproxy.stats` returns the statistics page |
| `9119/metrics` | Prometheus text metrics, including `go_*` and `process_*` runtime metrics |
| `9119/healthz` | Per-source health JSON; returns `200` when at least one source is healthy and `503` when every source is down |
| `9119/` | Small landing page |

---

## Metrics

There are four groups: StatHost statistics, log parsing, exporter self-metrics and optional interface traffic.

The full list (names, types, labels and important semantic notes) is in [`docs/metrics.md`](docs/metrics.md).

Two useful distinctions:

- `tinyproxy_log_requests_by_host_total{host}` counts every request line parsed from the log, including requests that the `Filter` later rejects.
- `tinyproxy_log_denied_by_host_total{host,reason}` is the per-host subset of filter refusals (`reason="filter"` in the current version).

---

## Configuration

Everything is configured through environment variables (12-factor). The complete list with defaults is in [`.env.example`](.env.example).

| Variable | Default | Description |
| --- | --- | --- |
| `EXPORTER_LISTEN_ADDRESS` | `:9119` | Exporter listen address |
| `EXPORTER_METRICS_PATH` | `/metrics` | Metrics path |
| `LOG_LEVEL` | `info` | `debug` / `info` / `warn` / `error` |
| `TINYPROXY_STATS_ENABLED` | `true` | Enable the statistics-page channel |
| `TINYPROXY_PROXY_URL` | `http://127.0.0.1:8888` | Proxy address used for statistics-page requests (loopback inside the combined image) |
| `TINYPROXY_STATS_HOST` | `tinyproxy.stats` | Must match `StatHost` in `tinyproxy.conf` |
| `TINYPROXY_STATS_INTERVAL` | `15s` | Statistics-page scrape interval |
| `TINYPROXY_STATS_TIMEOUT` | `5s` | Statistics-page scrape timeout |
| `TINYPROXY_LOG_ENABLED` | `true` | Enable the log channel |
| `TINYPROXY_LOG_PATH` | `/var/log/tinyproxy/tinyproxy.log` | Log file path |
| `TINYPROXY_LOG_POLL_INTERVAL` | `1s` | Log polling interval |
| `TINYPROXY_LOG_FROM_START` | `false` | `true` reads from the start of the file (may include historical requests) |
| `TINYPROXY_LOG_MAX_HOSTS` | `500` | Host label cardinality bound for both `requests_by_host` and `denied_by_host`; overflow goes to `host="__other__"` |
| `TINYPROXY_TRAFFIC_INTERFACE` | empty | Interface name to poll for traffic; empty disables it |
| `TINYPROXY_TRAFFIC_INTERVAL` | `15s` | Interface traffic polling interval |

> These are exporter settings. tinyproxy settings (`Allow`, `Filter`, etc.) live in `tinyproxy/tinyproxy.conf`; see [`docs/filter.md`](docs/filter.md) for site filtering. The container entrypoint also understands `TINYPROXY_LOG_DIR`, `TINYPROXY_LOG_FILE`, `TINYPROXY_RUN_USER` and `TINYPROXY_RUN_GROUP`.

---

## Prometheus

Example scrape config: [`prometheus/prometheus.yml`](prometheus/prometheus.yml):

```yaml
scrape_configs:
  - job_name: tinyproxy-exporter
    static_configs:
      - targets: ["tinyproxy-exporter:9119"]
```

Recommended alerts:

```yaml
- alert: TinyproxyUnobservable
  expr: tinyproxy_up == 0
  for: 5m
- alert: TinyproxyLogFormatChanged
  expr: rate(tinyproxy_log_unrecognized_lines_total[10m]) > 1
  for: 15m
- alert: TinyproxyHighLoadRefusals
  expr: rate(tinyproxy_log_denied_total{reason="max_clients"}[5m]) > 0
  for: 10m
```

**Note**: the container health check probes the exporter itself (`/metrics`), not tinyproxy. Use `tinyproxy_up` / `tinyproxy_exporter_source_up` for tinyproxy health. If the tinyproxy process exits, the whole container exits (see [Operations](docs/operations.md)); its metrics disappear and a Prometheus `up` alert should cover that case. `/healthz` returns `503` when every source is unavailable.

---

## Kubernetes

[`k8s/tinyproxy.yaml`](k8s/tinyproxy.yaml) is a self-contained single-file manifest:

```bash
kubectl apply -f k8s/tinyproxy.yaml
```

It contains a Namespace, ConfigMap (`tinyproxy.conf`), a single-container Deployment running both tinyproxy and the exporter, two Services (`tinyproxy:8888`, `tinyproxy-exporter:9119`), plus a ServiceMonitor and PrometheusRule that require Prometheus Operator CRDs.

**Notes**:

- The image is `ghcr.io/<owner>/tinyproxy-exporter:latest` (`<owner>` is the repository owner) with `imagePullPolicy: Always`. Make the package public or configure `imagePullSecrets`; point the image at an internal registry if needed. For local testing, use `tinyproxy-exporter:local` after `kind load docker-image` / `minikube image load`.
- The ServiceMonitor and PrometheusRule at the end of the file need Prometheus Operator CRDs (e.g. kube-prometheus-stack). Without them, remove those two documents; Prometheus can discover the Pod through its `prometheus.io/scrape` annotations.
- If the Prometheus CR restricts `serviceMonitorSelector` / `ruleSelector`, add matching labels (for example `release: kube-prometheus-stack`) to both monitoring objects. If Prometheus and the ServiceMonitor are in different namespaces, also configure `serviceMonitorNamespaceSelector` for `tinyproxy`.
- The ConfigMap is mounted with `subPath`, so edits do not reach a running Pod automatically: `kubectl rollout restart deployment/tinyproxy -n tinyproxy`.
- The log volume is an `emptyDir`. It is cleared when the Pod is recreated and log-derived counters restart from zero (Prometheus treats this as a counter reset). Use a PVC if logs must be retained.
- Changes to `StatHost` / `StatFile` / `LogFile` / `LogLevel` must stay in sync with `TINYPROXY_STATS_HOST` / `TINYPROXY_LOG_PATH` in the same container; otherwise the statistics or log metrics fail silently.
- In the ConfigMap, `Allow 127.0.0.1` is sufficient for the exporter and probes because they run inside the same container; add the cluster client subnets you need.

---

## Grafana

Import [`grafana/dashboard.json`](grafana/dashboard.json): Grafana → Dashboards → New → Import → upload the JSON and select the Prometheus data source when prompted (the panels use the `DS_PROMETHEUS` variable).

The dashboard has 19 panels grouped into four sections:

- **Overview**: availability, KPI cards, connection trend and requests by HTTP method
- **Hosts & allowlist**: top request hosts, top denied hosts, allowed requests per host and denials by reason
- **Errors & ingestion health**: proxy errors, connection lifecycle, error rates, log parsing health and exporter source status
- **Raw & optional data**: raw statistics page fields and optional interface traffic

All timeseries legends are placed on the right; single-series panels hide their legend. The Top 10 host panels use compact right-side legends and a `lastNotNull` calculation so long hostnames do not squeeze the plot.

---

## Data sources

- **Statistics page**: request `http://tinyproxy.stats/` through the proxy (`StatHost`) to obtain the five in-process counters.
- **Log**: tail `tinyproxy.log` and classify requests, refusals and errors.
- **Interface traffic (optional)**: read `/proc/net/dev`. In the combined image the exporter shares tinyproxy's network namespace, so the interface counters describe the container's traffic (including Prometheus scraping `/metrics`).

tinyproxy itself does not track or log byte counts. What is available, what is not, and the integration details (log level, file permissions, self-scrape isolation) are documented in:

| Document | Contents |
| --- | --- |
| [`docs/integration.md`](docs/integration.md) | How the exporter integrates with tinyproxy |
| [`docs/traffic.md`](docs/traffic.md) | Traffic statistics: what is and is not possible |

---

## FAQ

**Why are byte counts unavailable?**
tinyproxy does not count or log any bytes, and the statistics-page template has no byte field. See [docs/traffic.md](docs/traffic.md) for the two alternatives.

**Why are tinyproxy and the exporter merged into one container?**
Two reasons. First, the exporter must read the proxy log from the same filesystem. Second, with separate containers and an `Allow` allowlist, the exporter appears as a container IP that changes on every recreate. In the combined container the exporter uses `127.0.0.1:8888`, so `Allow 127.0.0.1` is permanently valid. The trade-off is a shared restart unit: if either process exits, the container exits and is restarted by the orchestrator.

**Why does the health check probe `/metrics` instead of `/healthz`?**
`/healthz` returns `503` when data sources are unavailable. Using it as a liveness probe would remove the Pod from Endpoints and lose the "tinyproxy is unobservable" signal. `/metrics` always returns `200`.

**What is the difference between `tinyproxy_requests_total` and `tinyproxy_log_requests_total`?**
`tinyproxy_requests_total` comes from the statistics page and counts accepted connections, including the exporter's own scrapes. `tinyproxy_log_requests_total` comes from the log and counts business requests (it includes requests later refused by the filter).

**How do I restrict which sites can be reached?**
Filtering is disabled by default. Enable the `Filter` allowlist by uncommenting the three `Filter` / `FilterType` / `FilterDefaultDeny` lines in `tinyproxy.conf`; this is separate from `Allow`, which controls client source addresses. **Before enabling it, read the StatHost note in [docs/filter.md](docs/filter.md)** — a filter allowlist that omits StatHost breaks both the health check and the exporter.

**How do I restrict which clients may use the proxy (`Allow`)?**
`Allow` controls client source addresses and is independent of `Filter`. In the combined image the exporter and health check come from `127.0.0.1`, so `Allow 127.0.0.1` covers monitoring itself. Add the real client subnets as needed (clients reaching a published port from the host usually appear as the Docker gateway address). See [docs/operations.md](docs/operations.md) for defaults and tightening guidance.

**How do I enable interface traffic?**
Set `TINYPROXY_TRAFFIC_INTERFACE=eth0` (or the interface shown by `cat /proc/net/dev`). The merged image already shares the network namespace; no extra volume or network mode is needed. The dashboard's **Interface traffic (optional)** panel shows `tinyproxy_traffic_received_bytes_total` and `tinyproxy_traffic_sent_bytes_total`.

---

## Operations

Log rotation, proxy exposure, site filtering and image upgrades are covered in [`docs/operations.md`](docs/operations.md).

---

## Development

```bash
make help          # list targets
make test          # go test -race -count=1 ./...
make vet           # go vet ./...
make build         # compile all packages
make binary-linux  # cross-compile the static binary used by Dockerfile.slim
make images        # build the combined image
make up / down         # production compose (GHCR latest image)
make up-dev / down-dev # development compose (local build)
```

The exporter depends on `github.com/prometheus/client_golang` and otherwise uses the standard library (`net/http`, `bufio`, `regexp`, `log/slog`, etc.). It is statically built with `CGO_ENABLED=0`.

If the build host cannot pull the `golang` image, use the offline path:

```bash
make binary-linux      # compile on the host
make images-offline    # package with root Dockerfile.slim (only needs the alpine base image)
```

---

## Publishing to GHCR

Pushing a `v*` tag triggers [`.github/workflows/release.yml`](.github/workflows/release.yml), which builds **one combined image** and pushes it to GitHub Container Registry:

```bash
git tag v0.4.0
git push origin v0.4.0
```

The image tag follows your git tag. The upstream tinyproxy version bundled in the image is determined by the Alpine repository; it cannot be expressed by the repository tag, so it is written to an OCI label (`io.github.zzhkhyl.tinyproxy.version`) and `/etc/tinyproxy/VERSION`, and is visible at runtime in `tinyproxy_stathost_info{version=...}`:

| Item | Source | Example |
| --- | --- | --- |
| Image tag | Your git tag | `:0.4.0`, `:latest` |
| Bundled tinyproxy | Upstream package version from the base image | `1.11.3` |

Only exact versions and `:latest` are published; there are no floating tags such as `:0.4` or `:0`. Pin a full version if you do not want `latest`.

tinyproxy is installed with `apk add tinyproxy`, so its version comes from the base image's repository. Before building, the workflow resolves that version and passes it to the root `Dockerfile` as `TINYPROXY_VERSION`: it is used both for the label and for verification — if the version actually installed differs, the build fails rather than publishing a mislabelled image.

To check which tinyproxy version will be installed locally:

```bash
make upstream-version     # e.g. tinyproxy-1.11.3-r0; 1.11.3 is the upstream version
```

**No secrets are required**: the workflow uses the repository's `GITHUB_TOKEN` to log in to GHCR, and the namespace is the repository owner. Only if the build host cannot reach the Alpine CDN, add an optional `APK_MIRROR` repository variable under **Settings → Variables → Actions**.

The build targets `linux/amd64` + `linux/arm64` (remove `setup-qemu-action` and `platforms` if only amd64 is needed).

Notes:

- **After the first release**, set the `tinyproxy-exporter` package visibility to **Public** on the repository's **Packages** page; otherwise anonymous pulls (and Kubernetes node pulls) fail.
- Tags must start with `v` and be complete three-part semver (e.g. `v1.0.0`): without `v` the workflow is not triggered, and tags such as `v1.0` are silently skipped by metadata-action, publishing only `:latest`.
- Pre-release tags (e.g. `v1.0.0-rc.1`) do not overwrite `latest`.
- After the merge, a separate `tinyproxy` image is no longer published. The old `ghcr.io/<owner>/tinyproxy` package stops updating, but existing tags remain available for rollback.
- `workflow_dispatch` is only meaningful on a tag (the version comes from the tag). Selecting `main` skips both upstream resolution and image build — the combined image cannot refresh tinyproxy without an exporter release.

---

## Documentation

The detailed documents live under `docs/` (currently written in Chinese):

| Document | Contents |
| --- | --- |
| [`docs/metrics.md`](docs/metrics.md) | Complete metric reference: StatHost / log / exporter / interface traffic, including semantics |
| [`docs/integration.md`](docs/integration.md) | How the exporter integrates with tinyproxy: statistics-page trigger, log level, file permissions, self-scrape isolation |
| [`docs/traffic.md`](docs/traffic.md) | Traffic statistics: why byte counts are unavailable and the two alternatives |
| [`docs/filter.md`](docs/filter.md) | Site filtering: why it is off by default, how to enable an allowlist, rule syntax and fnmatch behavior, mounting and common pitfalls |
| [`docs/operations.md`](docs/operations.md) | Operations notes: log rotation, proxy exposure, upgrades |
| [`docs/limitations.md`](docs/limitations.md) | Tested behavior and known limitations |

---

## Repository layout

```
.
├── .github/
│   ├── workflows/ci.yml        # push/PR: gofmt, vet, tests, image smoke test and manifest validation
│   ├── workflows/release.yml   # build the combined image and push to GHCR on tags
│   ├── ISSUE_TEMPLATE/         # bug / feature forms
│   └── PULL_REQUEST_TEMPLATE.md
├── .gitignore
├── .golangci.yml               # optional local lint config
├── CHANGELOG.md
├── CODE_OF_CONDUCT.md
├── CONTRIBUTING.md
├── LICENSE                     # MIT
├── Makefile
├── README.md                   # English (this file)
├── README.zh-CN.md             # Chinese
├── SECURITY.md
├── .env.example                # all environment variables and defaults
├── .dockerignore               # combined image builds from the repository root
├── Dockerfile                  # combined image: Go builder → alpine + tinyproxy
├── Dockerfile.slim             # offline fallback packaging a local binary
├── entrypoint.sh               # single-container supervisor (tini → tinyproxy + exporter)
├── docker-compose.yml          # production: GHCR latest image
├── docker-compose.dev.yml      # development: local build + bind-mounted config/logs
├── docs/
│   ├── metrics.md              # metric reference
│   ├── integration.md          # how the exporter integrates with tinyproxy
│   ├── traffic.md              # traffic limits
│   ├── filter.md               # site filtering (default off, enablement and pitfalls)
│   ├── operations.md           # operations notes
│   └── limitations.md          # known limitations
├── tinyproxy/
│   ├── tinyproxy.conf          # User/Port/Listen/StatHost/StatFile/LogFile/LogLevel/Allow (Filter commented out)
│   ├── filter                  # filter rules (allowlist), inactive by default
│   └── statpage.txt            # machine-readable StatFile template
├── exporter/
│   ├── go.mod / go.sum
│   ├── main.go                 # wiring, HTTP routes, graceful shutdown
│   ├── config/                 # environment parsing and validation
│   ├── collector/              # prometheus.Collector and all metric definitions
│   └── source/                 # stats scraper/parser, log tailer/parser, interface traffic
├── prometheus/prometheus.yml   # scrape example
├── grafana/dashboard.json      # Grafana dashboard
└── k8s/tinyproxy.yaml          # single-file manifest (Namespace/ConfigMap/Deployment/Services + monitoring objects)
```

> `tinyproxy-master/` (local upstream source copy, GPL-2.0) is only a local reference and is not checked in.

---

## Tested behavior and known limitations

See [`docs/limitations.md`](docs/limitations.md).

---

## License

This project (exporter source, manifests and documentation) is licensed under the [MIT License](LICENSE).

Note: tinyproxy itself is [GPL-2.0](https://www.gnu.org/licenses/old-licenses/gpl-2.0.html). The image built by the root `Dockerfile` installs the tinyproxy package on Alpine; distributing that image is subject to GPL-2.0. This repository does not include tinyproxy's source.
