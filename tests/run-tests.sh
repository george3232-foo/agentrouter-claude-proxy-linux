#!/usr/bin/env bash
#
# run-tests.sh -- run the full compatibility suite against a mock upstream.
#
# Nothing here touches the real AgentRouter service, a real credential, or a
# proxy you may already have running on 8787. A mock upstream and a throwaway
# proxy instance are started on isolated ports and torn down afterwards.
#
# Usage:
#   ./tests/run-tests.sh
#   ./tests/run-tests.sh --mock-port 9788 --proxy-port 9789
#

set -euo pipefail

MOCK_PORT=8788
PROXY_PORT=8789

while [ $# -gt 0 ]; do
    case "$1" in
        --mock-port)   MOCK_PORT="${2:?--mock-port needs a value}"; shift 2 ;;
        --mock-port=*) MOCK_PORT="${1#*=}"; shift ;;
        --proxy-port)  PROXY_PORT="${2:?--proxy-port needs a value}"; shift 2 ;;
        --proxy-port=*) PROXY_PORT="${1#*=}"; shift ;;
        -h|--help)     sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)             echo "run-tests.sh: unknown option: $1" >&2; exit 2 ;;
    esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HERE="$ROOT/tests"

port_free() {
    local p="$1"
    if command -v lsof >/dev/null 2>&1; then
        ! lsof -tiTCP:"$p" -sTCP:LISTEN >/dev/null 2>&1
    else
        ! ss -ltnH "sport = :$p" 2>/dev/null | grep -q .
    fi
}

for p in "$MOCK_PORT" "$PROXY_PORT"; do
    if ! port_free "$p"; then
        echo "[fail ] port $p is already in use. Pick another with --mock-port / --proxy-port." >&2
        exit 2
    fi
done

VENV_PY="$ROOT/.venv/bin/python"
if [ -x "$VENV_PY" ]; then
    PYTHON="$VENV_PY"
elif command -v python3 >/dev/null 2>&1; then
    PYTHON="$(command -v python3)"
elif command -v python >/dev/null 2>&1; then
    PYTHON="$(command -v python)"
else
    echo '[fail ] No Python interpreter found. Install Python 3.10+ and re-run.' >&2
    exit 1
fi

echo "[test ] interpreter : $("$PYTHON" --version 2>&1)"
echo "[test ] mock  upstream on 127.0.0.1:$MOCK_PORT"
echo "[test ] proxy under test on 127.0.0.1:$PROXY_PORT"

MOCK_PID=""
PROXY_PID=""
EXIT_CODE=1

cleanup() {
    # Only ever stops the two processes this script started itself.
    for pid in "$PROXY_PID" "$MOCK_PID"; do
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            for _ in 1 2 3 4 5; do
                kill -0 "$pid" 2>/dev/null || break
                sleep 0.2
            done
            kill -9 "$pid" 2>/dev/null || true
        fi
    done
}
trap cleanup EXIT

# ---- 1. syntax check -------------------------------------------------------
echo
echo '[test ] compiling sources'
"$PYTHON" -m py_compile "$ROOT/proxy.py" \
    "$HERE/mock_upstream.py" \
    "$HERE/scenario_tests.py" \
    "$HERE/disconnect_test.py"
echo '[ ok  ] all sources compile'

# ---- 2. start the mock upstream -------------------------------------------
(
    cd "$HERE"
    exec "$PYTHON" -m uvicorn mock_upstream:app --host 127.0.0.1 --port "$MOCK_PORT" \
        --log-level warning --no-access-log
) &
MOCK_PID=$!

# ---- 3. start the proxy pointed at the mock --------------------------------
# Keep the suite quick: the timeout scenarios do not need 120s to prove.
AGENTROUTER_UPSTREAM="http://127.0.0.1:$MOCK_PORT" \
PROXY_PORT="$PROXY_PORT" \
PROXY_PRIME_TIMEOUT_S=10 \
    "$PYTHON" -m uvicorn proxy:app --host 127.0.0.1 --port "$PROXY_PORT" \
        --log-level warning --no-access-log &
PROXY_PID=$!

# ---- 4. wait for both to answer -------------------------------------------
ready=0
for _ in $(seq 1 40); do
    sleep 0.5
    if curl -sf --max-time 3 "http://127.0.0.1:$PROXY_PORT/_health" >/dev/null 2>&1 \
       && curl -sf --max-time 3 "http://127.0.0.1:$MOCK_PORT/_mock_stats" >/dev/null 2>&1; then
        ready=1
        break
    fi
done
if [ "$ready" != 1 ]; then
    echo "[fail ] proxy or mock did not become ready on 127.0.0.1:$PROXY_PORT / :$MOCK_PORT" >&2
    exit 1
fi

health="$(curl -sf --max-time 5 "http://127.0.0.1:$PROXY_PORT/_health")"
echo "[ ok  ] /_health -> $(echo "$health" | tr -d '\n')"

if ! printf '%s' "$health" | grep -q "\"listen\"[[:space:]]*:[[:space:]]*\"127.0.0.1:$PROXY_PORT\""; then
    echo "[fail ] proxy reports listen not equal to loopback 127.0.0.1:$PROXY_PORT" >&2
    exit 1
fi

# ---- 5. confirm the listener is loopback-only -----------------------------
bound="$(lsof -tiTCP:"$PROXY_PORT" -sTCP:LISTEN >/dev/null 2>&1 && \
         ss -ltnH "sport = :$PROXY_PORT" 2>/dev/null | awk '{print $4}' | sed 's/:[0-9]*$//' | sort -u || true)"
if printf '%s' "$bound" | grep -Eq '0\.0\.0\.0|::'; then
    echo "[fail ] proxy is bound to $(echo "$bound" | tr '\n' ' ') -- expected 127.0.0.1 only" >&2
    exit 1
fi
echo "[ ok  ] bound to $(echo "$bound" | tr '\n' ' ') only (not 0.0.0.0)"

export TEST_PROXY_URL="http://127.0.0.1:$PROXY_PORT"
export TEST_MOCK_URL="http://127.0.0.1:$MOCK_PORT"

# ---- 6. scenario suite -----------------------------------------------------
echo
echo '[test ] scenario suite'
"$PYTHON" "$HERE/scenario_tests.py"
scenario_exit=$?

# ---- 7. client disconnect --------------------------------------------------
echo
echo '[test ] client disconnect handling'
"$PYTHON" "$HERE/disconnect_test.py"
disconnect_exit=$?

# ---- 8. counters -----------------------------------------------------------
echo
echo '[test ] /_stats'
curl -sf --max-time 10 "http://127.0.0.1:$PROXY_PORT/_stats" || echo '(stats unavailable)'

echo
if [ "$scenario_exit" -eq 0 ] && [ "$disconnect_exit" -eq 0 ]; then
    echo '[ ok  ] ALL TESTS PASSED'
    EXIT_CODE=0
else
    echo "[fail ] scenario=$scenario_exit disconnect=$disconnect_exit"
    EXIT_CODE=1
fi

exit "$EXIT_CODE"
