#!/bin/sh
#
# Single-container supervisor for tinyproxy + the Prometheus exporter.
#
# Layout:
#   tini (PID 1) -> this script -> tinyproxy (root, then drops to `tinyproxy`)
#                               -> exporter   (su-exec, uid 10001)
#
# Why this file exists:
#   * tinyproxy opens its log file *after* dropping privileges, using
#     create_file_safely() which creates it with mode 0600 owned by the
#     unprivileged user (src/utils.c, src/main.c). We pre-create it with 0644 so
#     the exporter (a different UID) can read it. It is the same container now,
#     but the file mode still matters.
#   * Two processes in one container need a supervisor: when either one exits,
#     stop the other and exit with the first one's status, so the container
#     restart policy takes over instead of leaving a half-dead container.
#
# Signal flow: tini forwards SIGTERM/SIGINT to this shell; the trap below
# forwards them to both children and then reaps them.
#
set -eu

log_dir="${TINYPROXY_LOG_DIR:-/var/log/tinyproxy}"
log_file="${TINYPROXY_LOG_FILE:-${TINYPROXY_LOG_PATH:-${log_dir}/tinyproxy.log}}"
run_user="${TINYPROXY_RUN_USER:-tinyproxy}"
run_group="${TINYPROXY_RUN_GROUP:-tinyproxy}"
config="${TINYPROXY_CONF_PATH:-/etc/tinyproxy/tinyproxy.conf}"
exporter_bin="${EXPORTER_BIN:-/usr/local/bin/tinyproxy-exporter}"
exporter_user="${EXPORTER_USER:-exporter}"

say() {
    printf '%s [entrypoint] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"
}

# `docker run <image> <command>` runs that command instead of the services.
# Useful for debugging and for reading build metadata, e.g.
#   docker run --rm <image> cat /etc/tinyproxy/VERSION
if [ "$#" -gt 0 ]; then
    exec "$@"
fi

# `wait -n` is the only portable way in POSIX sh to wake up on whichever child
# exits first (a zombie still answers `kill -0`, so polling does not work).
# Alpine's BusyBox supports it; fail loudly rather than silently losing
# supervision on an unusual base image.
if ! ( true & wait -n ) 2>/dev/null; then
    say "error: this shell does not support 'wait -n'; cannot supervise two processes"
    exit 1
fi

# ---------------------------------------------------------------------------
# Prepare the log directory (same contract as the old tinyproxy image).
# ---------------------------------------------------------------------------
mkdir -p "$log_dir"

if [ ! -e "$log_file" ]; then
    : > "$log_file"
fi

if [ "$(id -u)" = "0" ]; then
    if chown -R "$run_user:$run_group" "$log_dir" 2>/dev/null; then
        chmod 0755 "$log_dir"
        chmod 0644 "$log_file"
    else
        say "warning: unable to chown ${log_dir} to ${run_user}:${run_group}"
        chmod 0755 "$log_dir" 2>/dev/null || true
        chmod 0644 "$log_file" 2>/dev/null || true
    fi
else
    say "running unprivileged (uid $(id -u)); skipping ownership fixes"
    chmod 0644 "$log_file" 2>/dev/null || true
fi

say "log file ready: ${log_file} ($(ls -l "$log_file" 2>/dev/null || echo 'missing'))"

# ---------------------------------------------------------------------------
# Start both processes.
# ---------------------------------------------------------------------------
say "starting: tinyproxy -d -c ${config}"
tinyproxy -d -c "$config" &
proxy_pid=$!

if [ "$(id -u)" = "0" ]; then
    say "starting: ${exporter_bin} as ${exporter_user}"
    su-exec "${exporter_user}:${exporter_user}" "$exporter_bin" &
else
    say "starting: ${exporter_bin} (already unprivileged)"
    "$exporter_bin" &
fi
exporter_pid=$!

stop_requested=0
on_stop() {
    stop_requested=1
    kill -TERM "$proxy_pid" "$exporter_pid" 2>/dev/null || true
}
trap on_stop TERM INT

# Wait for whichever process exits first. Disable errexit around `wait -n`
# because a non-zero child status is data we want to propagate, not an error
# that should abort the script before the cleanup below.
set +e
wait -n
first_status=$?
set -e

if [ "$stop_requested" = "1" ]; then
    status=0
else
    status=$first_status
    say "a child exited (status ${status}); stopping the other"
fi

kill -TERM "$proxy_pid" "$exporter_pid" 2>/dev/null || true
wait || true

say "stopped (status ${status})"
exit "$status"