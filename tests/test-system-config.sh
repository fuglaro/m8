#!/bin/sh
# Build against an isolated system config and test native process boundaries.
# Run from the repository root as an unprivileged user.
set -eu
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -ne 0 ] || fail 'run unprivileged so permission failures are real'
BASE=$(mktemp -d "${TMPDIR:?}/m8-system-config.XXXXXXXX")
cleanup() { chmod -R u+rwX "$BASE"; rm -rf "$BASE"; }
trap cleanup EXIT HUP INT TERM
SYSTEM=$BASE/system
zig build -Dsystem-config-dir="$SYSTEM" -Dsplit=encode --prefix "$BASE/install"
M8=$BASE/install/bin/m8
ENCODE=$BASE/install/bin/m8-encode
mkdir -p "$BASE/home" "$BASE/work"
export HOME=$BASE/home XDG_CONFIG_HOME=$BASE/home/config XDG_DATA_HOME=$BASE/home/data
export M8_ST8_DIRS= M8_ST8_USER_ROOT= M8_ST8_DATA_ROOT=
unset M8_CALL_ID
cd "$BASE/work"
# All runs deliberately omit the system layer from the inherited roots.
run() { "$@" </dev/null >"$BASE/out" 2>"$BASE/err"; }
ok() { run "$@" || fail "expected success: $*"; }
denied() {
    if run "$@"; then fail "unexpected success: $*"; fi
    [ ! -s "$BASE/out" ] || fail "output before failure: $*"
}
ok "$M8" --version
ok "$ENCODE" m8
mkdir -p "$SYSTEM/core"
ok "$ENCODE" m8
printf '* :compass::\n  > system-init-marker\n' >"$SYSTEM/core/init.md"
ok "$ENCODE" m8
grep -q system-init-marker "$BASE/out" || fail 'system init bypassed by empty roots'
# Initialization remains a prefix on re-encoding, not a repeated insertion.
cp "$BASE/out" "$BASE/ledger"
"$ENCODE" m8 <"$BASE/ledger" >"$BASE/out"
[ "$(grep -c system-init-marker "$BASE/out")" -eq 1 ] || fail 'init duplicated'
chmod 000 "$SYSTEM/core/init.md"
denied "$M8" --version
denied "$M8" encode m8
denied "$ENCODE" m8
export M8_CALL_ID=test-child
denied "$M8" --version
denied "$ENCODE" m8
unset M8_CALL_ID
chmod 600 "$SYSTEM/core/init.md"
chmod 000 "$SYSTEM"
denied "$M8" --version
denied "$ENCODE" m8
export M8_CALL_ID=test-child
denied "$ENCODE" m8
unset M8_CALL_ID
chmod 700 "$SYSTEM"
# Readable but broken initialization cannot produce a request.
printf '* :brain::missing/agent\n' >"$SYSTEM/core/init.md"
denied "$ENCODE" m8
rm -rf "$SYSTEM/core"
printf 'not a directory\n' >"$SYSTEM/core"
denied "$M8" --version
denied "$ENCODE" m8
rm "$SYSTEM/core"
rmdir "$SYSTEM"
printf 'not a directory\n' >"$SYSTEM"
denied "$M8" --version
denied "$ENCODE" m8
printf 'ok: system configuration fails closed at process boundaries\n'
