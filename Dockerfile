# tinyproxy + Prometheus exporter in a single container.
#
# Why one container: the exporter talks to the proxy over loopback
# (http://127.0.0.1:8888) and reads the proxy log from the same filesystem, so
# a site/client allow list only ever needs `Allow 127.0.0.1` -- the exporter no
# longer shows up as a client with a random container IP. It also means one
# restart unit instead of two containers racing each other on startup.
#
# Build (from the repository root):
#   docker build -t tinyproxy-exporter:local .
#
# Locked down networks may block dl-cdn.alpinelinux.org and proxy.golang.org.
# Both are overridable:
#   docker build \
#     --build-arg APK_MIRROR=https://mirrors.aliyun.com/alpine \
#     --build-arg GOPROXY=https://goproxy.cn,direct \
#     -t tinyproxy-exporter:local .
# See Dockerfile.slim for an offline fallback that packages a locally built
# binary.

# ---------------------------------------------------------------------------
# Stage 1: static Go binary.
# ---------------------------------------------------------------------------
FROM golang:1.27-alpine AS builder

# Module proxy used by `go mod download`.
ARG GOPROXY="https://proxy.golang.org,direct"
ENV GOPROXY=${GOPROXY}

WORKDIR /src

# Dependencies first: this layer is cached as long as go.mod/go.sum are stable.
COPY exporter/go.mod exporter/go.sum ./
RUN go mod download

COPY exporter/ ./

ARG VERSION=dev
ARG REVISION=unknown

# Commit date, not build time: it is stable for a given commit, so rebuilding the
# same source yields the same binary and the build-arg only invalidates Docker's
# cache when the commit actually changes.
ARG BUILD_DATE=unknown

# CGO off => a fully static binary, so the runtime stage needs no libc.
RUN CGO_ENABLED=0 GOOS=linux go build \
        -trimpath \
        -ldflags "-s -w -X main.version=${VERSION} -X main.revision=${REVISION} -X main.buildDate=${BUILD_DATE}" \
        -o /out/tinyproxy-exporter .

# ---------------------------------------------------------------------------
# Stage 2: runtime. tinyproxy stays on a root PID 1: it binds the configured
# port and then drops privileges itself through the `User`/`Group` directives.
# The entrypoint uses su-exec to start the exporter as an unprivileged user.
# ---------------------------------------------------------------------------
FROM alpine:3.24

# Alpine's CDN is unreachable from some locked down networks; see above.
ARG APK_MIRROR=""

# Upstream tinyproxy version, e.g. "1.11.2". tinyproxy is installed with `apk
# add`, so its version is whatever the base image's repository carries. CI
# resolves that version first, passes it in here, and uses it as the image tag.
# The RUN below fails the build when the installed version does not match, so a
# published tag is always a promise about the image contents.
# Leave it empty (local `make images`) to skip both the label and the check.
ARG TINYPROXY_VERSION=""

# Version of the bundled exporter binary (the repository tag).
ARG VERSION=dev

LABEL org.opencontainers.image.title="tinyproxy-exporter" \
      org.opencontainers.image.description="tinyproxy HTTP proxy and Prometheus exporter in a single container" \
      org.opencontainers.image.source="https://github.com/zzhkhyl/tinyproxy-exporter" \
      org.opencontainers.image.version="${VERSION}" \
      io.github.zzhkhyl.tinyproxy.version="${TINYPROXY_VERSION}"

# tini reaps orphans and forwards signals as PID 1; su-exec drops the exporter
# to the unprivileged `exporter` user. curl is only used by the health check.
RUN set -eu; \
    : "${APK_MIRROR:=}"; \
    : "${TINYPROXY_VERSION:=}"; \
    if [ -n "${APK_MIRROR}" ]; then \
        sed -i "s|https://dl-cdn.alpinelinux.org/alpine|${APK_MIRROR}|g" /etc/apk/repositories; \
    fi; \
    apk add --no-cache tinyproxy curl tini su-exec ca-certificates; \
    installed="$(apk list --installed tinyproxy | head -n1 | cut -d' ' -f1)"; \
    installed="${installed#tinyproxy-}"; \
    installed="${installed%-r*}"; \
    if [ -n "${TINYPROXY_VERSION}" ] && [ "${TINYPROXY_VERSION%-r*}" != "${installed}" ]; then \
        echo "TINYPROXY_VERSION=${TINYPROXY_VERSION} but the base image installed tinyproxy ${installed}" >&2; \
        echo "the published tag would misdescribe the image; bump the expected version" >&2; \
        exit 1; \
    fi; \
    printf '%s\n' "${installed}" > /etc/tinyproxy/VERSION; \
    grep -q '^tinyproxy:' /etc/group  || addgroup -S tinyproxy; \
    grep -q '^tinyproxy:' /etc/passwd || adduser -S -D -H -s /sbin/nologin -G tinyproxy tinyproxy; \
    grep -q '^exporter:'  /etc/group  || addgroup -S -g 10001 exporter; \
    grep -q '^exporter:'  /etc/passwd || adduser -D -H -u 10001 -G exporter -s /sbin/nologin exporter; \
    mkdir -p /var/log/tinyproxy; \
    chown -R tinyproxy:tinyproxy /var/log/tinyproxy; \
    chmod 0755 /var/log/tinyproxy

COPY --from=builder /out/tinyproxy-exporter /usr/local/bin/tinyproxy-exporter

COPY tinyproxy/tinyproxy.conf /etc/tinyproxy/tinyproxy.conf
COPY tinyproxy/statpage.txt   /etc/tinyproxy/statpage.txt
COPY tinyproxy/filter         /etc/tinyproxy/filter
COPY entrypoint.sh            /usr/local/bin/entrypoint.sh

RUN chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/tinyproxy-exporter \
 && chmod 0644 /etc/tinyproxy/tinyproxy.conf /etc/tinyproxy/statpage.txt /etc/tinyproxy/filter

# Defaults that match the single-container layout. Every one of them can be
# overridden from the environment (compose, Kubernetes, docker run -e).
ENV EXPORTER_LISTEN_ADDRESS=":9119" \
    EXPORTER_METRICS_PATH="/metrics" \
    LOG_LEVEL="info" \
    TINYPROXY_PROXY_URL="http://127.0.0.1:8888" \
    TINYPROXY_STATS_ENABLED="true" \
    TINYPROXY_STATS_HOST="tinyproxy.stats" \
    TINYPROXY_STATS_INTERVAL="15s" \
    TINYPROXY_STATS_TIMEOUT="5s" \
    TINYPROXY_LOG_ENABLED="true" \
    TINYPROXY_LOG_PATH="/var/log/tinyproxy/tinyproxy.log" \
    TINYPROXY_LOG_POLL_INTERVAL="1s" \
    TINYPROXY_LOG_FROM_START="false" \
    TINYPROXY_LOG_MAX_HOSTS="500"

# Proxy port (tinyproxy.conf) and metrics port (exporter).
EXPOSE 8888 9119

# The check targets the exporter, not the proxy: a dead proxy already takes the
# container down through the supervisor, and /healthz would return 503 whenever
# tinyproxy is unreachable -- which is exactly the signal Prometheus should see,
# not a reason to kill the container that reports it.
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD /bin/sh -c 'curl -fsS --max-time 3 http://127.0.0.1:9119/metrics -o /dev/null || exit 1'

ENTRYPOINT ["/sbin/tini", "--", "/usr/local/bin/entrypoint.sh"]