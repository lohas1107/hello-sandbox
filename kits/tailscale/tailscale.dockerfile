ARG TAILSCALE_VERSION=v1.106.3
FROM docker.io/tailscale/tailscale:${TAILSCALE_VERSION} AS tailscale

FROM debian:bookworm-slim AS build

COPY --from=tailscale /usr/local/bin/tailscale /out/usr/local/bin/tailscale
COPY --from=tailscale /usr/local/bin/tailscaled /out/usr/local/bin/tailscaled

RUN cat <<'EOF' > /out/usr/local/bin/ts-up
#!/bin/sh
set -eu

IS_ROOT=0
HAS_SUDO=0
if [ "$(id -u)" -eq 0 ]; then
    IS_ROOT=1
elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    HAS_SUDO=1
fi

run_priv() {
    if [ "$IS_ROOT" -eq 1 ]; then
        "$@"
    else
        sudo -n "$@"
    fi
}

scrub_self_proxy() {
    for var in HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy; do
        eval "val=\${$var:-}"
        case "$val" in
            *127.0.0.1:1080*|*127.0.0.1:1081*|*localhost:1080*|*localhost:1081*|*\[::1\]:1080*|*\[::1\]:1081*|*0.0.0.0:1080*|*0.0.0.0:1081*)
                unset "$var"
                ;;
        esac
    done
}

has_cap_net_admin() {
    cap_hex="$(run_priv awk '/^CapEff:/ {print $2}' /proc/self/status 2>/dev/null || true)"
    [ -n "$cap_hex" ] || return 1
    cap_tail="${cap_hex#"${cap_hex%????}"}"
    # Bit 12 (0x1000) is CAP_NET_ADMIN
    [ $(( 0x${cap_tail} & 0x1000 )) -ne 0 ] 2>/dev/null
}

PROXY_ENV="HTTP_PROXY,HTTPS_PROXY,NO_PROXY,ALL_PROXY,http_proxy,https_proxy,no_proxy,all_proxy"

launch_detached() {
    (
        scrub_self_proxy
        if command -v setsid >/dev/null 2>&1; then
            exec setsid "$@"
        elif command -v nohup >/dev/null 2>&1; then
            exec nohup "$@"
        else
            exec "$@"
        fi
    ) </dev/null >"$LOG_FILE" 2>&1 &
    DAEMON_PID=$!
}

# 1. Networking mode (default: userspace; opt-in Kernel TUN via TS_MODE=tun)
MODE="userspace"
if [ "${TS_MODE:-userspace}" = "tun" ]; then
    if [ -c /dev/net/tun ] && { [ "$IS_ROOT" -eq 1 ] || [ "$HAS_SUDO" -eq 1 ]; }; then
        if run_priv test -r /dev/net/tun && run_priv test -w /dev/net/tun && has_cap_net_admin; then
            MODE="tun"
        else
            echo "Note: TS_MODE=tun requested but /dev/net/tun or CAP_NET_ADMIN is unavailable; using userspace networking." >&2
        fi
    else
        echo "Note: TS_MODE=tun requested but /dev/net/tun or root/sudo is unavailable; using userspace networking." >&2
    fi
fi

# Determine socket path (prefer default so native `tailscale` CLI works directly)
DEFAULT_SOCKET="/var/run/tailscale/tailscaled.sock"
configure_socket() {
    if [ "$MODE" = "tun" ]; then
        run_priv mkdir -p /var/run/tailscale
        SOCKET="$DEFAULT_SOCKET"
    else
        if mkdir -p /var/run/tailscale 2>/dev/null && [ -w /var/run/tailscale ]; then
            SOCKET="$DEFAULT_SOCKET"
        elif [ "$HAS_SUDO" -eq 1 ]; then
            run_priv mkdir -p /var/run/tailscale
            run_priv chown "$(id -u):$(id -g)" /var/run/tailscale
            SOCKET="$DEFAULT_SOCKET"
        else
            SOCKET="/tmp/tailscaled.sock"
        fi
    fi
}
configure_socket

# 2. State & Auth
STATE_DIR="${HOME:-/tmp}/.local/state/tailscale"
mkdir -p "$STATE_DIR"
LOG_FILE="$STATE_DIR/tailscaled.log"

if [ "${TS_EPHEMERAL_STATE:-0}" = "1" ]; then
    STATE_ARG="--state=mem:"
else
    STATE_ARG="--statedir=$STATE_DIR"
fi

# Start tailscaled if not already running on SOCKET
daemon_ready() {
    if [ "$MODE" = "tun" ] && [ "$IS_ROOT" -eq 0 ] && [ -S "$SOCKET" ]; then
        run_priv chown "$(id -u):$(id -g)" "$SOCKET" 2>/dev/null || true
        run_priv chmod 0600 "$SOCKET" 2>/dev/null || true
    fi
    [ -S "$SOCKET" ] && /usr/local/bin/tailscale --socket="$SOCKET" status --json 2>/dev/null | grep -q '"BackendState"'
}

wait_for_daemon() {
    i=0
    while [ "$i" -lt 50 ]; do
        if daemon_ready; then
            return 0
        fi
        sleep 0.2
        i=$((i + 1))
    done
    return 1
}

stop_failed_tun_daemon() {
    if [ -n "${DAEMON_PID:-}" ]; then
        run_priv kill "$DAEMON_PID" 2>/dev/null || true
    fi
    run_priv pkill -f "tailscaled.*--socket=$SOCKET" 2>/dev/null || true
    run_priv rm -f "$SOCKET" 2>/dev/null || true
    if [ "$IS_ROOT" -eq 0 ] && [ "$HAS_SUDO" -eq 1 ] && [ -d "$STATE_DIR" ]; then
        run_priv chown -R "$(id -u):$(id -g)" "$STATE_DIR" 2>/dev/null || true
    fi
}

start_tun_daemon() {
    run_priv rm -f "$SOCKET"
    if [ "$IS_ROOT" -eq 1 ]; then
        launch_detached /usr/local/bin/tailscaled \
            --tun=tailscale0 \
            --netfilter-mode=off \
            --no-logs-no-support \
            --socket="$SOCKET" \
            "$STATE_ARG"
    else
        launch_detached sudo -n --preserve-env="$PROXY_ENV" /usr/local/bin/tailscaled \
            --tun=tailscale0 \
            --netfilter-mode=off \
            --no-logs-no-support \
            --socket="$SOCKET" \
            "$STATE_ARG"
    fi
}

start_userspace_daemon() {
    rm -f "$SOCKET" 2>/dev/null || run_priv rm -f "$SOCKET" 2>/dev/null || true
    launch_detached /usr/local/bin/tailscaled \
        --tun=userspace-networking \
        --no-logs-no-support \
        --socks5-server=127.0.0.1:1080 \
        --outbound-http-proxy-listen=127.0.0.1:1081 \
        --socket="$SOCKET" \
        "$STATE_ARG"
}

if ! daemon_ready; then
    if [ "$MODE" = "tun" ]; then
        start_tun_daemon
        if ! wait_for_daemon; then
            echo "Note: Kernel TUN mode failed to start; falling back to userspace networking." >&2
            stop_failed_tun_daemon
            MODE="userspace"
            configure_socket
            start_userspace_daemon
            if ! wait_for_daemon; then
                echo "Error: tailscaled failed to start. Check $LOG_FILE" >&2
                exit 1
            fi
        fi
    else
        start_userspace_daemon
        if ! wait_for_daemon; then
            echo "Error: tailscaled failed to start. Check $LOG_FILE" >&2
            exit 1
        fi
    fi
fi

# 3. Bring Tailscale up with Tailscale SSH (--ssh)
KEYFILE=""
cleanup_keyfile() {
    if [ -n "${KEYFILE:-}" ] && [ -f "$KEYFILE" ]; then
        rm -f "$KEYFILE"
    fi
}
trap cleanup_keyfile EXIT INT TERM

if [ -n "${TS_AUTHKEY:-}" ]; then
    KEYFILE="$(mktemp "${TMPDIR:-/tmp}/ts-authkey.XXXXXX")"
    chmod 0600 "$KEYFILE"
    printf '%s\n' "$TS_AUTHKEY" > "$KEYFILE"
fi

if [ "$MODE" = "tun" ] && [ "$IS_ROOT" -eq 0 ]; then
    if [ -n "$KEYFILE" ]; then
        run_priv /usr/local/bin/tailscale --socket="$SOCKET" up --ssh --operator="$(id -un)" --auth-key="file:$KEYFILE" "$@"
    else
        run_priv /usr/local/bin/tailscale --socket="$SOCKET" up --ssh --operator="$(id -un)" "$@"
    fi
else
    if [ -n "$KEYFILE" ]; then
        /usr/local/bin/tailscale --socket="$SOCKET" up --ssh --auth-key="file:$KEYFILE" "$@"
    else
        /usr/local/bin/tailscale --socket="$SOCKET" up --ssh "$@"
    fi
fi

# 4. Print connection summary
TS_IP="$(/usr/local/bin/tailscale --socket="$SOCKET" ip -4 2>/dev/null | head -n 1 || true)"
CURRENT_USER="$(id -un)"

echo "Tailscale is up."
if [ "$MODE" = "tun" ]; then
    echo "  Mode:         Kernel TUN (tailscale0)"
else
    echo "  Mode:         Userspace Networking"
fi
echo "  Tailscale IP: ${TS_IP:-unavailable}"
echo "  SSH:          ssh ${CURRENT_USER}@${TS_IP:-<tailscale-ip>} (Tailscale SSH; ensure SSH is allowed in your tailnet ACLs)"
if [ "$MODE" = "userspace" ]; then
    echo "  Proxy:        ALL_PROXY=socks5h://127.0.0.1:1080 (HTTP proxy: http://127.0.0.1:1081)"
fi
if [ "$SOCKET" != "$DEFAULT_SOCKET" ]; then
    echo "  Socket:       $SOCKET (pass --socket=$SOCKET to tailscale commands)"
fi
EOF
RUN chmod +x /out/usr/local/bin/ts-up

FROM scratch
COPY --from=build /out/ /
