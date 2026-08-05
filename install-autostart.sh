#!/usr/bin/env bash
#
# install-autostart.sh -- register the proxy to start at login on Linux.
#
# Everything is derived at runtime: the repository path comes from this
# script's own location and the account from the current session, so nothing
# is hardcoded.
#
# Two mechanisms, in preference order:
#   1. A systemd USER service (~/.config/systemd/user/...) -- the Task
#      Scheduler equivalent. Starts at login, restarts on failure, runs as the
#      logged-in user with no elevation.
#   2. An XDG autostart entry (~/.config/autostart/...desktop) -- used when the
#      user systemd manager is not reachable (some desktops / containers).
#      There is no automatic restart-on-crash there; the proxy's own
#      --service supervisor loop covers that.
#
# No credential is stored anywhere. None is needed -- Claude Code sends its own
# token with every request and the proxy forwards it untouched.
#
# Usage:
#   ./install-autostart.sh
#   ./install-autostart.sh --task-name myproxy --port 8790
#   ./install-autostart.sh --dry-run        # show the plan, change nothing
#
# Remove it again with ./uninstall-autostart.sh
#

set -euo pipefail

TASK_NAME="agentrouter-proxy"
PORT=8787
DELAY_SECONDS=8
MAX_LOG_KB=1024
DRY_RUN=0

usage() {
    sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    echo
    echo "Options:"
    echo "  --task-name NAME    service/desktop entry name (default agentrouter-proxy)"
    echo "  --port N            local listen port (default 8787)"
    echo "  --delay-seconds N   restart/start delay in seconds (default 8)"
    echo "  --max-log-kb N      per-file log ceiling in KB (default 1024)"
    echo "  --dry-run           show the plan, change nothing"
    echo "  -h, --help          show this help"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --task-name)      TASK_NAME="${2:?--task-name needs a value}"; shift 2 ;;
        --task-name=*)    TASK_NAME="${1#*=}"; shift ;;
        --port)           PORT="${2:?--port needs a value}"; shift 2 ;;
        --port=*)         PORT="${1#*=}"; shift ;;
        --delay-seconds)  DELAY_SECONDS="${2:?--delay-seconds needs a value}"; shift 2 ;;
        --delay-seconds=*) DELAY_SECONDS="${1#*=}"; shift ;;
        --max-log-kb)     MAX_LOG_KB="${2:?--max-log-kb needs a value}"; shift 2 ;;
        --max-log-kb=*)   MAX_LOG_KB="${1#*=}"; shift ;;
        --dry-run)        DRY_RUN=1; shift ;;
        -h|--help)        usage; exit 0 ;;
        *)                echo "install-autostart.sh: unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
START_SCRIPT="$ROOT/start-proxy.sh"

if [ ! -f "$START_SCRIPT" ]; then
    echo "[fail ] start-proxy.sh not found next to this script ($ROOT)" >&2
    exit 1
fi
chmod +x "$START_SCRIPT" 2>/dev/null || true

XDG_CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}"
USER_UNIT_DIR="$XDG_CONFIG/systemd/user"
UNIT_FILE="$USER_UNIT_DIR/$TASK_NAME.service"
AUTOSTART_DIR="$XDG_CONFIG/autostart"
DESKTOP_FILE="$AUTOSTART_DIR/$TASK_NAME.desktop"

SYSTEMD_OK=0
if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
    SYSTEMD_OK=1
fi

echo
echo '  Autostart registration to be applied' 
echo "  name      : $TASK_NAME"
echo "  mechanism : $([ "$SYSTEMD_OK" = 1 ] && echo 'systemd user service' || echo 'XDG autostart (.desktop)')"
echo "  action    : $START_SCRIPT --service --port $PORT --max-log-kb $MAX_LOG_KB"
echo "  workdir   : $ROOT"
echo "  listen    : 127.0.0.1:$PORT (loopback only)"
echo '  credential: none stored'
echo

if [ "$DRY_RUN" = 1 ]; then
    echo '[ ok  ] --dry-run given: nothing was changed.'
    exit 0
fi

# ---------------------------------------------------------------------------
# Path 1: systemd user service
# ---------------------------------------------------------------------------
if [ "$SYSTEMD_OK" = 1 ]; then
    mkdir -p "$USER_UNIT_DIR"

    cat > "$UNIT_FILE" <<EOF
[Unit]
Description=AgentRouter compatibility proxy (loopback only, no credentials stored)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart="$START_SCRIPT" --service --port $PORT --max-log-kb $MAX_LOG_KB
WorkingDirectory=$ROOT
Restart=on-failure
RestartSec=$DELAY_SECONDS
RestartPreventExitStatus=2

[Install]
WantedBy=default.target
EOF

    systemctl --user daemon-reload
    systemctl --user enable --now "$TASK_NAME.service"

    echo "[ ok  ] registered systemd user service '$TASK_NAME.service'"

    # Start it now so the proxy is up without waiting for the next login. The
    # launcher's own single-instance guard makes this safe if one is already
    # running.
    systemctl --user start "$TASK_NAME.service" 2>/dev/null || true

    up=0
    for _ in $(seq 1 30); do
        sleep 0.5
        if curl -sf --max-time 3 "http://127.0.0.1:$PORT/_health" >/dev/null 2>&1; then
            up=1
            break
        fi
    done

    echo
    if [ "$up" = 1 ]; then
        echo "[ ok  ] proxy is answering on http://127.0.0.1:$PORT/_health"
    else
        echo "[warn ] proxy is not answering /_health yet. Check 'journalctl --user -u $TASK_NAME.service' or logs/proxy.log."
    fi

    echo
    echo '  Manage it with:'
    echo "    systemctl --user status   $TASK_NAME.service   # status / logs"
    echo "    systemctl --user stop     $TASK_NAME.service   # stop this run"
    echo "    systemctl --user disable  $TASK_NAME.service   # keep it down"
    echo "    systemctl --user enable   $TASK_NAME.service   # re-enable"
    echo "    ./uninstall-autostart.sh                       # remove entirely"
    echo
    exit 0
fi

# ---------------------------------------------------------------------------
# Path 2: XDG autostart fallback
# ---------------------------------------------------------------------------
mkdir -p "$AUTOSTART_DIR"

cat > "$DESKTOP_FILE" <<EOF
[Desktop Entry]
Type=Application
Name=AgentRouter Proxy
Comment=Local Anthropic-compatible proxy for AgentRouter (loopback only, no credentials stored)
Exec="$START_SCRIPT" --service --port $PORT --max-log-kb $MAX_LOG_KB
Terminal=false
X-GNOME-Autostart-enabled=true
EOF

echo "[ ok  ] registered XDG autostart entry '$DESKTOP_FILE'"
echo '[ ok  ] it will start at your next login.'

# Start it now so the proxy is up without waiting for the next login. The
# --service supervisor loop keeps it alive and writes logs/proxy.log.
# The logs directory must exist before the redirect below is opened, or the
# shell aborts the backgrounded launch (it does not create parent directories).
mkdir -p "$ROOT/logs"
nohup "$START_SCRIPT" --service --port "$PORT" --max-log-kb "$MAX_LOG_KB" \
    >>"$ROOT/logs/autostart-launch.log" 2>&1 </dev/null &
disown 2>/dev/null || true

up=0
for _ in $(seq 1 30); do
    sleep 0.5
    if curl -sf --max-time 3 "http://127.0.0.1:$PORT/_health" >/dev/null 2>&1; then
        up=1
        break
    fi
done

echo
if [ "$up" = 1 ]; then
    echo "[ ok  ] proxy is answering on http://127.0.0.1:$PORT/_health"
else
    echo "[warn ] proxy is not answering /_health yet. Check $ROOT/logs/proxy.log."
fi

echo
echo '  Manage it with:'
echo "    ./start-proxy.sh --service        # foreground run with supervision"
echo "    ./uninstall-autostart.sh          # remove the autostart entry"
echo
exit 0
