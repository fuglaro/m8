#!/bin/sh
# Live service lifecycle integration test (macOS/Linux).
set -eu
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
[ "$#" -eq 1 ] || fail "usage: $0 /absolute/path/to/m8"
case $1 in /*) ;; *) fail 'binary path must be absolute' ;; esac
[ -x "$1" ] || fail "not an executable binary: $1"
command -v python3 >/dev/null 2>&1 || fail 'python3 is required'
M8=$1
BASE=$(mktemp -d "${TMPDIR:-/tmp}/m8s.XXXXXX") || fail 'mktemp failed'
cleanup() {
    M8_MOB_DIR="$BASE" "$M8" service stop >/dev/null 2>&1 || :
    rm -rf "$BASE"
}
on_signal() { cleanup; exit 130; }
trap cleanup EXIT
trap 'on_signal' HUP INT TERM
mkdir -p "$BASE"
python3 - "$BASE/probe" <<'PY' || { rc=$?; [ "$rc" -eq 77 ] && exit 0; fail "Unix socket probe failed ($rc)"; }
import errno, socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    s.bind(sys.argv[1])
except OSError as e:
    if e.errno in (errno.EPERM, errno.EACCES, errno.EAFNOSUPPORT,
                   errno.EPROTONOSUPPORT, errno.ENOSYS, errno.EOPNOTSUPP):
        print(f"SKIP: runner forbids Unix socket binding: {e}", file=sys.stderr)
        raise SystemExit(77)
    raise
finally:
    s.close()
    try: __import__('os').unlink(sys.argv[1])
    except FileNotFoundError: pass
PY
cat >"$BASE/echo.py" <<'PY'
import os, signal, socket, sys
path = sys.stdin.readline().rstrip('\r\n')
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
def stop(_signum, _frame):
    raise KeyboardInterrupt
signal.signal(signal.SIGINT, stop)
s.bind(path)
os.chmod(path, 0o600)
s.listen()
try:
    while True:
        c, _ = s.accept()
        with c:
            # Stop/list peer probes connect and close immediately; EOF is an
            # expected empty request, not a fixture failure.
            while True:
                data = c.recv(65536)
                if not data: break
                c.sendall(data)
except KeyboardInterrupt:
    pass
finally:
    s.close()
    try: os.unlink(path)
    except FileNotFoundError: pass
PY
unset M8_ST8_DIRS M8_ST8_USER_ROOT M8_ST8_DATA_ROOT M8_CALL_ID M8_CHAT M8_MOB_ST8_DIR
export HOME="$BASE/home" XDG_CONFIG_HOME="$BASE/home/.config" XDG_DATA_HOME="$BASE/data"
mkdir -p "$HOME"
export M8_MOB_DIR="$BASE"
cd "$BASE"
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
# Stop is signal delivery to the socket peer; the fixture removes its own
# endpoint on SIGINT, and active listing must no longer recognize the service.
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
