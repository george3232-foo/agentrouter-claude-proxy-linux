#!/usr/bin/env bash
#
# uninstall-autostart.sh -- stop and remove the autostart registration created
# by install-autostart.sh.
#
# Only ever touches the named service/desktop entry and, optionally, the
# uvicorn process that registration started. Nothing else on the machine is
# stopped or deleted.
#
# Usage:
#   ./uninstall-autostart.sh
#   ./uninstall-autostart.sh --task-name myproxy --port 8790
#   ./uninstall-autostart.sh --keep-running     # unregister but leave it up
#

set -euo pipefail

TASK_NAME="agentrouter-proxy"
PORT=8787
KEEP_RUNNING=0

while [ $# -gt 0 ]; do
    case "$1" in
        --task-name)     TASK_NAME="${2:?--task-name needs a value}"; shift 2 ;;
        --task-name=*)   TASK_NAME="${1#*=}"; shift ;;
        --port)          PORT="${2:?--port needs a value}"; shift 2 ;;
        --port=*)        PORT="${1#*=}"; shift ;;
        --keep-running)  KEEP_RUNNING=1; shift ;;
        -h|--help)       sed -n '2,14p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)               echo "uninstall-autostart.sh: unknown option: $1" >&2; exit 2 ;;
    esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
XDG_CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}"
UNIT_FILE="$XDG_CONFIG/systemd/user/$TASK_NAME.service"
DESKTOP_FILE="$XDG_CONFIG/autostart/$TASK_NAME.desktop"

removed=0

# --- 1. Remove the registration(s) -----------------------------------------
if [ -f "$UNIT_FILE" ]; then
    if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
        systemctl --user disable --now "$TASK_NAME.service" >/dev/null 2>&1 || \
            systemctl --user stop "$TASK_NAME.service" >/dev/null 2>&1 || true
        systemctl --user daemon-reload >/dev/null 2>&1 || true
    fi
    rm -f "$UNIT_FILE"
    echo "[ ok  ] removed systemd user service '$TASK_NAME.service'"
    removed=1
fi

if [ -f "$DESKTOP_FILE" ]; then
    rm -f "$DESKTOP_FILE"
    echo "[ ok  ] removed XDG autostart entry '$TASK_NAME.desktop'"
    removed=1
fi

if [ "$removed" = 0 ]; then
    echo "[ ok  ] no autostart registration named '$TASK_NAME' -- nothing to remove."
fi

if [ "$KEEP_RUNNING" = 1 ]; then
    echo '[ ok  ] --keep-running given: the running proxy was left alone.'
    exit 0
fi

# --- 2. Stop the listener only after confirming it is this proxy -----------
# An unrelated process on the same port is reported and left untouched.
is_ours=0
if curl -sf --max-time 5 "http://127.0.0.1:$PORT/_health" >/dev/null 2>&1; then
    body="$(curl -sf --max-time 5 "http://127.0.0.1:$PORT/_health" 2>/dev/null || true)"
    if printf '%s' "$body" | grep -q '"status"[[:space:]]*:[[:space:]]*"ok"' \
       && printf '%s' "$body" | grep -q "\"listen\"[[:space:]]*:[[:space:]]*\"127.0.0.1:$PORT\""; then
        is_ours=1
    fi
fi

if [ "$is_ours" = 0 ]; then
    if curl -sf --max-time 3 "http://127.0.0.1:$PORT/_health" >/dev/null 2>&1; then
        echo "[warn ] port $PORT is held by a process that did not answer /_health as this proxy."
        echo '[warn ] leaving it running and untouched.'
    else
        echo "[ ok  ] nothing listening on 127.0.0.1:$PORT"
    fi
    exit 0
fi

pids="$(lsof -tiTCP:"$PORT" -sTCP:LISTEN 2>/dev/null || ss -ltnpH "sport = :$PORT" 2>/dev/null | sed -n 's/.*pid=\([0-9]*\).*/\1/p' | sort -u || true)"

stopped=0
for pid in $pids; do
    if kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null || true
        # Give it a moment to shut down gracefully, then force it.
        for _ in 1 2 3 4 5; do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.2
        done
        if kill -0 "$pid" 2>/dev/null; then
            kill -9 "$pid" 2>/dev/null || true
        fi
        echo "[ ok  ] stopped proxy process PID $pid"
        stopped=1
    fi
done

if [ "$stopped" = 0 ]; then
    echo "[ ok  ] nothing left to stop on 127.0.0.1:$PORT"
fi

exit 0
