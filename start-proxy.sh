#!/usr/bin/env bash
#
# start-proxy.sh -- launch the AgentRouter compatibility proxy (Linux).
#
# Every path is derived from this script's own location, so the repository
# can be cloned anywhere by any user.
#
# Does five things, in order:
#   0. Refuses to start a second instance on an already-healthy port.
#   1. Loads .env if one is present (values are never printed).
#   2. Activates .venv if one is present, else falls back to system Python.
#   3. Verifies fastapi / uvicorn / httpx are importable.
#   4. Verifies a credential exists WITHOUT printing it.
#   5. Starts uvicorn bound to 127.0.0.1 (loopback only).
#
# Usage:
#   ./start-proxy.sh                  # interactive, Ctrl+C to stop
#   ./start-proxy.sh --port 8790      # different port
#   ./start-proxy.sh --verbose        # extra diagnostics
#   ./start-proxy.sh --service        # supervised, logs to logs/proxy.log
#

set -euo pipefail

# ---------------------------------------------------------------------------
# Defaults and argument parsing
# ---------------------------------------------------------------------------
PORT=8787
VERBOSE=0
SERVICE=0
MAX_LOG_KB=1024

usage() {
    sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    echo
    echo "Options:"
    echo "  --port N          local listen port (default 8787; host is always 127.0.0.1)"
    echo "  --verbose         extra structural diagnostics"
    echo "  --service         supervised mode, logs to logs/proxy.log (rotating)"
    echo "  --max-log-kb N    per-file log ceiling in KB under --service (default 1024)"
    echo "  -h, --help        show this help"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --port)          PORT="${2:?--port needs a value}"; shift 2 ;;
        --port=*)        PORT="${1#*=}"; shift ;;
        --verbose)       VERBOSE=1; shift ;;
        --service)       SERVICE=1; shift ;;
        --max-log-kb)    MAX_LOG_KB="${2:?--max-log-kb needs a value}"; shift 2 ;;
        --max-log-kb=*)  MAX_LOG_KB="${1#*=}"; shift ;;
        -h|--help)       usage; exit 0 ;;
        *)               echo "start-proxy.sh: unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

# Script-directory anchored. Works from any clone location and any username.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

# ---------------------------------------------------------------------------
# Logging. Console when run interactively, rotating file under --service.
#
# Nothing written here can contain credentials, prompts, or model output: the
# credential check below prints a length only, and the proxy's own log() emits
# structural diagnostics (event types, frame counts, drop reasons) exclusively.
# ---------------------------------------------------------------------------
LOG_PATH=""
MAX_BYTES=$((MAX_LOG_KB * 1024))
LINE_COUNT=0

rotate_log() {
    [ -n "$LOG_PATH" ] || return 0
    [ -f "$LOG_PATH" ] || return 0
    if [ "$(wc -c < "$LOG_PATH" 2>/dev/null || echo 0)" -le "$MAX_BYTES" ]; then
        return 0
    fi
    rm -f "$LOG_PATH.1" 2>/dev/null || true
    mv "$LOG_PATH" "$LOG_PATH.1" 2>/dev/null || true
}

log_line() {
    # $1 = text to write. Written to the console when interactive, else to the
    # rotating file. Prefix color used only on a terminal.
    local text="$1"
    if [ -z "$LOG_PATH" ]; then
        if [ -t 1 ]; then
            local prefix
            prefix="${text%%]*}]"
            case "$prefix" in
                "[ ok  "*) printf '\033[32m%s\033[0m\n' "$text" ;;
                "[warn ]"*) printf '\033[33m%s\033[0m\n' "$text" ;;
                "[fail ]"*) printf '\033[31m%s\033[0m\n' "$text" ;;
                "[start]"*) printf '\033[36m%s\033[0m\n' "$text" ;;
                *)          printf '%s\n' "$text" ;;
            esac
        else
            printf '%s\n' "$text"
        fi
        return 0
    fi
    # Size is checked every 50 lines rather than every line so a busy proxy
    # does not pay a stat() syscall per log record.
    if [ $((LINE_COUNT % 50)) -eq 0 ]; then rotate_log; fi
    LINE_COUNT=$((LINE_COUNT + 1))
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$text" >> "$LOG_PATH" 2>/dev/null || true
}

write_step() { log_line "[start] $1"; }
write_ok()   { log_line "[ ok  ] $1"; }
write_warn() { log_line "[warn ] $1"; }
write_err()  { log_line "[fail ] $1"; }

if [ "$SERVICE" = 1 ]; then
    LOG_DIR="$ROOT/logs"
    mkdir -p "$LOG_DIR"
    LOG_PATH="$LOG_DIR/proxy.log"
fi

# ---------------------------------------------------------------------------
# 0. Fast single-instance guard.
#
# Runs before any Python is spawned so that re-invocation against a healthy
# proxy costs one loopback GET and nothing else. Exits 0 so a service manager
# records success and its restart-on-failure policy stays out of the way.
# ---------------------------------------------------------------------------
test_our_proxy() {
    # 0 = a healthy instance of THIS proxy answers on $1, 1 = otherwise.
    local port="$1" body
    body="$(curl -sf --max-time 5 "http://127.0.0.1:$port/_health" 2>/dev/null)" || return 1
    printf '%s' "$body" | grep -q '"status"[[:space:]]*:[[:space:]]*"ok"' || return 1
    printf '%s' "$body" | grep -q "\"listen\"[[:space:]]*:[[:space:]]*\"127.0.0.1:$port\"" || return 1
    return 0
}

get_port_owners() {
    # Newline-separated PIDs listening on $1 (best effort).
    local port="$1"
    if command -v lsof >/dev/null 2>&1; then
        lsof -tiTCP:"$port" -sTCP:LISTEN 2>/dev/null || true
    else
        ss -ltnpH "sport = :$port" 2>/dev/null | sed -n 's/.*pid=\([0-9]*\).*/\1/p' | sort -u || true
    fi
}

owner_names() {
    # Human-readable "name (PID)" for a newline-separated PID list.
    local pid name
    for pid in $1; do
        name="$(ps -p "$pid" -o comm= 2>/dev/null || true)"
        if [ -n "$name" ]; then
            printf '%s (PID %s)' "$name" "$pid"
        else
            printf 'PID %s' "$pid"
        fi
        printf '\n'
    done
}

# 0a. Is an instance of THIS proxy already healthy here? Probe first: the
# health check identifies it precisely (status + listen address), so the guard
# works even when no port-owner tool (lsof/ss) is available or allowed.
if test_our_proxy "$PORT"; then
    write_ok "proxy already healthy on 127.0.0.1:$PORT -- nothing to do"
    exit 0
fi

# 0b. The port is occupied by something that did not answer /_health as this
# proxy. Report it precisely and leave it alone; killing an unidentified
# process on the user's machine is never this script's call.
owners="$(get_port_owners "$PORT")"
if [ -n "$owners" ]; then
    write_err "Port $PORT is occupied by an unrelated process: $(owner_names "$owners" | paste -sd ', ' -)"
    write_err 'It did not answer /_health as this proxy. Leaving it running and untouched.'
    write_err "Free the port yourself, or start the proxy elsewhere with --port <number>."
    exit 2
fi

# ---------------------------------------------------------------------------
# 1. Optional .env (never required, never printed)
#
# Only KEY=VALUE lines are read, and only into this process. Nothing is echoed,
# so a credential placed here cannot reach the console or the log file.
# ---------------------------------------------------------------------------
if [ -f "$ROOT/.env" ]; then
    loaded=0
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            ''|\#*) continue ;;
        esac
        case "$line" in
            *=*)
                name="${line%%=*}"
                value="${line#*=}"
                name="$(printf '%s' "$name" | xargs)"
                value="$(printf '%s' "$value" | xargs)"
                value="${value%\"}"; value="${value#\"}"
                value="${value%\'}"; value="${value#\'}"
                [ -n "$name" ] && [ -n "$value" ] || continue
                export "$name=$value"
                loaded=$((loaded + 1))
                ;;
        esac
    done < "$ROOT/.env"
    write_ok ".env loaded ($loaded variable(s), values not displayed)"
fi

# ---------------------------------------------------------------------------
# 2. Locate Python
# ---------------------------------------------------------------------------
write_step 'Locating Python interpreter'

VENV_PY="$ROOT/.venv/bin/python"
if [ -x "$VENV_PY" ]; then
    PYTHON="$VENV_PY"
    write_ok 'venv detected at .venv/bin/python'
else
    write_warn 'no .venv found -- falling back to system Python'
    if command -v python3 >/dev/null 2>&1; then
        PYTHON="$(command -v python3)"
    elif command -v python >/dev/null 2>&1; then
        PYTHON="$(command -v python)"
    else
        write_err 'No Python interpreter found on PATH. Install Python 3.10+ and re-run.'
        exit 1
    fi
fi

write_ok "interpreter: $("$PYTHON" --version 2>&1)"

# ---------------------------------------------------------------------------
# 3. Verify dependencies
# ---------------------------------------------------------------------------
write_step 'Verifying dependencies (fastapi, uvicorn, httpx)'

read -r -d '' DEP_CHECK <<'PY' || true
import importlib, sys
missing = []
for mod in ("fastapi", "uvicorn", "httpx"):
    try:
        m = importlib.import_module(mod)
        print(f"  {mod:<8} {getattr(m, '__version__', 'unknown')}")
    except ImportError:
        missing.append(mod)
if missing:
    print("MISSING:" + ",".join(missing))
    sys.exit(3)
PY

check_deps() {
    local out exitcode
    out="$(printf '%s\n' "$DEP_CHECK" | "$PYTHON" - 2>&1)"
    exitcode=$?
    while IFS= read -r line; do
        [ -n "$line" ] && log_line "$line"
    done <<< "$out"
    return "$exitcode"
}

if ! check_deps; then
    write_warn 'Dependencies missing -- installing from requirements.txt'
    if ! "$PYTHON" -m pip install -r "$ROOT/requirements.txt" 2>&1 | while IFS= read -r line; do log_line "$line"; done; then
        write_err 'pip install failed. Install manually: python3 -m pip install -r requirements.txt'
        exit 1
    fi
    if ! check_deps; then
        write_err 'Dependencies still unavailable after install.'
        exit 1
    fi
fi
write_ok 'all dependencies present'

# ---------------------------------------------------------------------------
# 4. Check for a credential -- never print its value
#
# A credential here is entirely optional. Claude Code sends its own token on
# every request and the proxy forwards it untouched; the environment is only a
# fallback for clients that send nothing.
# ---------------------------------------------------------------------------
write_step 'Checking for a credential in the environment'

KEY_VAR=""
KEY_LEN=0
for name in ANTHROPIC_AUTH_TOKEN AGENTROUTER_API_KEY ANTHROPIC_API_KEY; do
    val="${!name:-}"
    if [ -n "$val" ]; then
        KEY_VAR="$name"
        KEY_LEN="${#val}"
        break
    fi
done

if [ -n "$KEY_VAR" ]; then
    # Length only. The key itself is never written to the console or to a log.
    write_ok "credential found in \$$KEY_VAR (length $KEY_LEN, value not displayed)"
else
    write_warn 'No ANTHROPIC_AUTH_TOKEN / AGENTROUTER_API_KEY / ANTHROPIC_API_KEY set.'
    write_warn 'That is fine if Claude Code sends its own credential per request'
    write_warn '(it does when ANTHROPIC_AUTH_TOKEN is set in ~/.claude/settings.json).'
    write_warn 'The proxy forwards whatever credential the client presents.'
fi

# ---------------------------------------------------------------------------
# 5. Start uvicorn on loopback only
# ---------------------------------------------------------------------------
if [ "$VERBOSE" = 1 ]; then export PROXY_VERBOSE=1; fi

# So /_health reports the address it is genuinely bound to, which is what the
# single-instance guard above compares against.
export PROXY_PORT="$PORT"

UPSTREAM="${AGENTROUTER_UPSTREAM:-https://agentrouter.org}"

log_line ''
log_line '  AgentRouter compatibility proxy'
log_line "  upstream : $UPSTREAM"
log_line "  listen   : http://127.0.0.1:$PORT (loopback only)"
log_line "  stats    : http://127.0.0.1:$PORT/_stats"
log_line "  health   : http://127.0.0.1:$PORT/_health"
if [ "$SERVICE" = 1 ]; then
    log_line "  log      : $LOG_PATH (rotates at $MAX_LOG_KB KB)"
else
    log_line '  stop     : Ctrl+C'
fi
log_line ''

# --host 127.0.0.1 is what keeps this loopback-only. Never change it to
# 0.0.0.0: the proxy forwards whatever credential the client presents, so a
# LAN-reachable listener lets any host on the network spend your API quota.
UVICORN_CMD=(proxy:app --host 127.0.0.1 --port "$PORT" --log-level warning --no-access-log)

run_uvicorn() {
    "$PYTHON" -m uvicorn "${UVICORN_CMD[@]}"
}

if [ "$SERVICE" = 1 ]; then
    # Supervisor loop. systemd's RestartOnFailure equivalent: a killed uvicorn
    # is restarted here in seconds. Backoff 5 -> 60s, giving up after 10 rapid
    # failures so a genuinely broken install does not loop forever.
    backoff=5
    max_backoff=60
    rapid_failures=0

    while :; do
        started="$(date +%s)"

        # Merge uvicorn's stderr into the rotating log. Its output is startup
        # banners and the proxy's own [proxy] structural diagnostics -- no
        # credentials, prompts, or model output are ever emitted there.
        set +e
        run_uvicorn 2>&1 | while IFS= read -r line; do
            [ -n "$line" ] && log_line "$line"
        done
        code=${PIPESTATUS[0]}
        set -e

        ran_for=$(( $(date +%s) - started ))
        write_warn "uvicorn exited with code $code after ${ran_for}s"

        # Did something else claim the port while we were down? If so this is
        # no longer our port to take -- report and stop rather than fight it.
        taken="$(get_port_owners "$PORT")"
        if [ -n "$taken" ]; then
            write_err "Port $PORT was claimed by another process (PID $(printf '%s' "$taken" | tr '\n' ' ' | sed 's/ $//')) while restarting. Stopping."
            exit 2
        fi

        # A run that lasted a while is evidence of health, so reset the backoff.
        # Runs that die immediately are counted; enough of them means something
        # is genuinely broken and looping cannot fix it.
        if [ "$ran_for" -ge 60 ]; then
            backoff=5
            rapid_failures=0
        else
            rapid_failures=$((rapid_failures + 1))
        fi

        if [ "$rapid_failures" -ge 10 ]; then
            write_err "uvicorn failed $rapid_failures times in rapid succession -- giving up."
            write_err 'Exiting non-zero so the service manager can retry later instead of looping here.'
            exit 1
        fi

        write_warn "restarting in ${backoff}s (consecutive rapid failures: $rapid_failures)"
        sleep "$backoff"
        backoff=$(( backoff * 2 > max_backoff ? max_backoff : backoff * 2 ))
        write_step "restarting uvicorn on 127.0.0.1:$PORT"
    done
fi

# Interactive run: replace this shell with uvicorn so that Ctrl+C, kill, or a
# service manager's stop signal reaches the server process directly instead of
# orphaning it behind a bash wrapper. (bash's exec resolves real commands, not
# functions, so the command is spelled out here -- the run_uvicorn function
# above stays for the supervisor loop.)
exec "$PYTHON" -m uvicorn "${UVICORN_CMD[@]}"