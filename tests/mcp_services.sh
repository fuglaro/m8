#!/bin/sh
# Live service lifecycle integration test (macOS/Linux).
set -eu
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
[ "$#" -eq 1 ] || fail "usage: $0 /absolute/path/to/m8"
case $1 in /*) ;; *) fail 'binary path must be absolute' ;; esac
[ -x "$1" ] || fail "not an executable binary: $1"
command -v python3 >/dev/null 2>&1 || fail 'python3 is required'
M8=$1
BASE=$(mktemp -d "${TMPDIR:-/tmp}/m8-services.XXXXXXXX") || fail 'mktemp failed'
cleanup() { M8_MOB_DIR="$BASE/mob" "$M8" service stop echo one >/dev/null 2>&1 || :; rm -rf "$BASE"; }
trap cleanup EXIT HUP INT TERM
mkdir -p "$BASE/mob"
cat >"$BASE/echo.py" <<'PY'
import os, socket, sys
path = sys.stdin.readline().rstrip('\r\n')
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(path)
os.chmod(path, 0o600)
s.listen()
while True:
    c, _ = s.accept()
    with c:
        while True:
            data = c.recv(65536)
            if not data: break
            c.sendall(data)
PY
export M8_MOB_DIR="$BASE/mob"
# First connection launches the server and relays bytes; EOF half-closes the
# client write side, letting the echo server return all bytes before exiting.
result=$(printf 'connect-live\n' | "$M8" service connect echo one -- python3 "$BASE/echo.py") || fail 'connect/startup failed'
[ "$result" = 'connect-live' ] || fail "connect returned <$result>"
printf 'ok: startup, connect, byte relay and half-close\n'
active=$("$M8" service list --active) || fail 'active list failed'
[ "$active" = 'echo one' ] || fail "unexpected active list <$active>"
printf 'ok: active list\n'
# service send starts a client command and streams its output.
result=$(printf 'send-live\n' | "$M8" service send -- "$M8" service connect echo one) || fail 'send failed'
[ "$result" = 'send-live' ] || fail "send returned <$result>"
printf 'ok: send\n'
"$M8" service stop echo one || fail 'stop failed'
# Stop is signal delivery to the socket peer. The stale socket pathname is
# deliberately retained; active listing must stop recognizing its peer.
i=0
while [ "$i" -lt 50 ]; do
    active=$("$M8" service list --active) || fail 'active list after stop failed'
    [ -z "$active" ] && break
    sleep 0.1
    i=$((i + 1))
done
[ -z "$active" ] || fail 'service peer remained active after stop'
printf 'ok: stop peer PID\n'
printf 'All service integration tests passed.\n'
