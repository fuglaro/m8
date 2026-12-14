#!/usr/bin/env bash
# Optional offline integration test. Requires jq, Python 3, and a built m8.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
M8_BIN=${M8_BIN:-$root/zig-out/bin/m8}
if ! command -v jq >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
    echo 'skip: mcp resource test requires jq and python3'
    exit 0
fi
if [[ ! -x $M8_BIN ]]; then
    echo "skip: m8 executable not found: $M8_BIN"
    exit 0
fi

fail() { echo "FAIL: $*" >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

# Pull the script from the actual terminal toolbox definition, not a test copy.
python3 - "$root/docs/examples/mcp-resource.md" "$tmp/tool.sh" <<'PY'
import sys
from pathlib import Path
lines = Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()
start = next(i for i, line in enumerate(lines) if line == "▐ 🧰:read-repo-file")
for i in range(start, len(lines)):
    if lines[i] == "│ ```bash":
        body = []
        for line in lines[i + 1:]:
            if line == "│ ```":
                Path(sys.argv[2]).write_text("\n".join(body) + "\n", encoding="utf-8")
                raise SystemExit(0)
            if not line.startswith("│ "):
                raise SystemExit("malformed terminal toolbox block")
            body.append(line[2:])
        break
raise SystemExit("terminal toolbox Bash block not found")
PY

mkdir "$tmp/bin"
cat >"$tmp/bin/m8" <<'SHIM'
#!/usr/bin/env bash
set -e
if [[ ${1-} == service && ${2-} == connect && ${3-} == myRepo && ${4-} == 0 ]]; then
    exec python3 "$MCP_FIXTURE"
fi
exec "$M8_BIN" "$@"
SHIM
chmod +x "$tmp/bin/m8"
export M8_BIN MCP_FIXTURE="$root/tests/fixtures/mcp_fixture.py"
export PATH="$tmp/bin:$PATH"

# Only the byte connection is substituted: all m8 invocations, jq expansion,
# JSON-RPC framing, and the extracted wrapper are the real code paths.
check_path() {
    local path=$1 expected=$2 output
    output=$(env "__path__=$path" bash "$tmp/tool.sh") || fail "wrapper failed for path: $path"
    [[ $output == "$expected" ]] || fail "unexpected wrapper output for: $path"
}
check_path 'space dir/a?#%雪.txt' 'fixture file: space dir/a?#%雪.txt'
check_path 'reserved !*()[];:@&=+$,?/雪' 'fixture file: reserved !*()[];:@&=+$,?/雪'
if env '__path__=__binary__' bash "$tmp/tool.sh" >"$tmp/out" 2>"$tmp/err"; then
    fail 'wrapper accepted non-text content'
fi
if env '__path__=__error__' bash "$tmp/tool.sh" >"$tmp/out" 2>"$tmp/err"; then
    fail 'wrapper accepted upstream JSON-RPC error'
fi
echo 'ok: extracted resource wrapper, encoded paths, non-text rejection, and upstream error'
