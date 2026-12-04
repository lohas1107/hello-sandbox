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
            *127.0.0.1:1080*|*127.0.0.1:1081*|*localhost:1080*|*localhost:1081*)
                unset "$var"
                ;;
        esac
    done
}

# 1. Auto-detect Kernel TUN vs Userspace Networking
MODE="userspace"
if [ -c /dev/net/tun ] && { [ "$IS_ROOT" -eq 1 ] || [ "$HAS_SUDO" -eq 1 ]; }; then
    if run_priv test -r /dev/net/tun && run_priv test -w /dev/net/tun; then
        MODE="tun"
    fi
fi

# Determine socket path (prefer default so native `tailscale` CLI works directly)
DEFAULT_SOCKET="/var/run/tailscale/tailscaled.sock"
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

# 2. State & Auth
STATE_DIR="${HOME:-/tmp}/.local/state/tailscale"
mkdir -p "$STATE_DIR"
LOG_FILE="$STATE_DIR/tailscaled.log"

if [ -n "${TS_AUTHKEY:-}" ]; then
    STATE_ARG="--state=mem:"
else
    STATE_ARG="--statedir=$STATE_DIR"
fi

# Start tailscaled if not already running on SOCKET
daemon_ready() {
    [ -S "$SOCKET" ] && /usr/local/bin/tailscale --socket="$SOCKET" status --json 2>/dev/null | grep -q '"BackendState"'
}

if ! daemon_ready; then
    if [ "$MODE" = "tun" ]; then
        run_priv rm -f "$SOCKET"
        (
            scrub_self_proxy
            if [ "$IS_ROOT" -eq 1 ]; then
                exec /usr/local/bin/tailscaled \
                    --tun=tailscale0 \
                    --socket="$SOCKET" \
                    "$STATE_ARG"
            else
                exec sudo -n /usr/local/bin/tailscaled \
                    --tun=tailscale0 \
                    --socket="$SOCKET" \
                    "$STATE_ARG"
            fi
        ) >"$LOG_FILE" 2>&1 &
    else
        rm -f "$SOCKET"
        (
            scrub_self_proxy
            exec /usr/local/bin/tailscaled \
                --tun=userspace-networking \
                --socks5-server=127.0.0.1:1080 \
                --outbound-http-proxy-listen=127.0.0.1:1081 \
                --socket="$SOCKET" \
                "$STATE_ARG"
        ) >"$LOG_FILE" 2>&1 &
    fi

    i=0
    while [ "$i" -lt 50 ]; do
        if daemon_ready; then
            break
        fi
        sleep 0.2
        i=$((i + 1))
    done

    if ! daemon_ready; then
        echo "Error: tailscaled failed to start. Check $LOG_FILE" >&2
        exit 1
    fi

    if [ "$MODE" = "tun" ] && [ "$IS_ROOT" -eq 0 ]; then
        run_priv chmod 0666 "$SOCKET" 2>/dev/null || true
    fi
fi

# Bring Tailscale up (never pass --ssh)
if [ "$MODE" = "tun" ] && [ "$IS_ROOT" -eq 0 ]; then
    if [ -n "${TS_AUTHKEY:-}" ]; then
        run_priv /usr/local/bin/tailscale --socket="$SOCKET" up --operator="$(id -un)" --authkey="$TS_AUTHKEY" "$@"
    else
        run_priv /usr/local/bin/tailscale --socket="$SOCKET" up --operator="$(id -un)" "$@"
    fi
else
    if [ -n "${TS_AUTHKEY:-}" ]; then
        /usr/local/bin/tailscale --socket="$SOCKET" up --authkey="$TS_AUTHKEY" "$@"
    else
        /usr/local/bin/tailscale --socket="$SOCKET" up "$@"
    fi
fi

# 3. OpenSSH sshd
if command -v sshd >/dev/null 2>&1; then
    SSHD_BIN="$(command -v sshd)"
    SSHD_DIR="${HOME:-/tmp}/.local/state/tailscale-sshd"
    mkdir -p "$SSHD_DIR"
    HOST_KEY="$SSHD_DIR/ssh_host_ed25519_key"
    SSHD_PID="$SSHD_DIR/sshd.pid"
    SSHD_CONF="$SSHD_DIR/sshd_config"

    if [ ! -f "$HOST_KEY" ]; then
        ssh-keygen -q -t ed25519 -N "" -f "$HOST_KEY"
    fi

    if [ "$MODE" = "tun" ]; then
        SSHD_PORT="22"
        SSHD_LISTEN="0.0.0.0"
    else
        SSHD_PORT="2222"
        SSHD_LISTEN="127.0.0.1"
    fi

    cat > "$SSHD_CONF" <<SSHD_EOF
Port $SSHD_PORT
ListenAddress $SSHD_LISTEN
HostKey $HOST_KEY
PubkeyAuthentication yes
PasswordAuthentication no
AuthorizedKeysFile .ssh/authorized_keys
PidFile $SSHD_PID
SSHD_EOF

    SSHD_RUNNING=0
    if [ -f "$SSHD_PID" ] && kill -0 "$(cat "$SSHD_PID" 2>/dev/null)" 2>/dev/null; then
        SSHD_RUNNING=1
    fi

    if [ "$SSHD_RUNNING" -eq 0 ]; then
        if [ "$MODE" = "tun" ]; then
            run_priv mkdir -p /run/sshd
            run_priv "$SSHD_BIN" -f "$SSHD_CONF"
        else
            "$SSHD_BIN" -f "$SSHD_CONF"
        fi
    fi

    if [ "$MODE" = "userspace" ]; then
        /usr/local/bin/tailscale --socket="$SOCKET" serve --bg --tcp=22 tcp://127.0.0.1:2222 >/dev/null 2>&1 \
            || echo "Note: could not configure 'tailscale serve --bg --tcp=22 tcp://127.0.0.1:2222' (ensure Serve is enabled for your tailnet)."
    fi
else
    echo "Note: sshd not found; skipping OpenSSH server setup. Install openssh-server if you need SSH access."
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
echo "  SSH:          ssh ${CURRENT_USER}@${TS_IP:-<tailscale-ip>}"
if [ ! -s "${HOME:-/tmp}/.ssh/authorized_keys" ]; then
    echo "  SSH keys:     Add your public key to ~/.ssh/authorized_keys"
fi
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
