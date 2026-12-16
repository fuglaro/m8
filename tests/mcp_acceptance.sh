#!/bin/sh
# Full local acceptance matrix; denied binds are a failure, not an acceptance pass.
set -eu
cd "$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
[ "$#" -eq 0 ] || { echo 'usage: sh tests/mcp_acceptance.sh' >&2; exit 2; }
command -v zig >/dev/null
command -v python3 >/dev/null
command -v curl >/dev/null
command -v openssl >/dev/null
uname -srm
zig version
BASE=$(mktemp -d "${TMPDIR:-/tmp}/m8-accept.XXXXXX")
trap 'rm -rf "$BASE"' EXIT
trap 'exit 130' HUP INT TERM
# Fail before building when this runner cannot exercise the live boundary.
python3 - "$BASE" <<'PY'
import pathlib, socket, sys
try:
    for family, address in ((socket.AF_UNIX, str(pathlib.Path(sys.argv[1]) / 'probe')),
                            (socket.AF_INET, ('127.0.0.1', 0))):
        with socket.socket(family, socket.SOCK_STREAM) as sock:
            sock.bind(address)
except OSError as exc:
    raise SystemExit('MCP acceptance requires unrestricted local socket binds: ' + str(exc))
PY
zig build test --summary all
zig build test -Dno-curl-dep=true --summary all
python3 tests/fixtures/mcp_session.py --self-check
python3 tests/mcp_http_fixture_test.py -v
zig build mcp-http-native-probe -Dsmall=true --prefix "$BASE/native-probe" --summary all
python3 tests/mcp_http_native.py "$BASE/native-probe/bin/mcp-http-native-probe"
for variant in mono-curl mono-stdlib split-curl split-stdlib; do
    echo "=== MCP acceptance: $variant ==="
    set -- -Dsmall=true
    case "$variant" in
        split-*) set -- "$@" -Dsplit=all ;;
        mono-*) set -- "$@" -Dsplit= ;;
    esac
    case "$variant" in *-stdlib) set -- "$@" -Dno-curl-dep=true ;; esac
    zig build "$@" --prefix "$BASE/$variant" --summary all
    cli="$BASE/$variant/bin/m8"
    M8_SERVICE_TEST_BINARY="$cli" python3 src/command/service/integration_test.py -v
    sh tests/mcp_services.sh "$cli"
    python3 tests/mcp_protocol.py "$cli" -v
    python3 tests/mcp_session.py "$cli"
    sh tests/mcp_http.sh "$cli" "$cli"
    if command -v jq >/dev/null; then
        bash tests/mcp_resources.sh "$cli"
    else
        echo 'NOTE: optional resource composition check omitted (jq unavailable)'
    fi
    case "$variant" in split-*) python3 tests/mcp_protocol.py "$BASE/$variant/bin/m8-mcp" -v ;; esac
done
echo 'MCP acceptance matrix passed (optional resource omission, if any, noted above).'
