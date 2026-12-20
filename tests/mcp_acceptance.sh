#!/bin/sh
# Final Zig-owned MCP acceptance. Compile every configuration before running
# any tests; every executed filtered root uses the existing 15-second runner.
set -eu
cd "$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
[ "$#" -eq 0 ] || { echo 'usage: sh tests/mcp_acceptance.sh' >&2; exit 2; }
ZIG=${ZIG:-zig}
command -v "$ZIG" >/dev/null
command -v curl >/dev/null
if [ -n "${M8_TEST_OPENSSL:-}" ]; then
    OPENSSL=$M8_TEST_OPENSSL
elif [ -x /opt/homebrew/opt/openssl@3/bin/openssl ]; then
    OPENSSL=/opt/homebrew/opt/openssl@3/bin/openssl
else
    OPENSSL=$(command -v openssl)
fi
[ -x "$OPENSSL" ] || { echo "OpenSSL executable not found: $OPENSSL" >&2; exit 1; }

uname -srm
"$ZIG" version
"$OPENSSL" version
BASE=$(mktemp -d "${TMPDIR:-/tmp}/m8-mcp-accept.XXXXXX")
trap 'rm -rf "$BASE"' EXIT
trap 'exit 130' HUP INT TERM

# Phase one is compile/install only. These installed product paths are passed
# into the test roots so split tests exercise the actual matching artifact,
# rather than a private mono launcher built just for tests.
for optimize in Debug ReleaseFast; do
    for topology in mono split; do
        case "$topology" in
            mono) split= ;;
            split) split=all ;;
        esac
        for transport in curl stdlib; do
            case "$transport" in
                curl) no_curl=false ;;
                stdlib) no_curl=true ;;
            esac
            variant="$topology-$transport-$optimize"
            prefix="$BASE/$variant"
            mkdir -p "$prefix"
            echo "=== compile MCP acceptance: $variant ==="
            set -- -Doptimize="$optimize" -Dsplit="$split" -Dno-curl-dep="$no_curl"
            "$ZIG" build "$@" --prefix "$prefix" --summary all
            cli="$prefix/bin/m8"
            [ -x "$cli" ] || { echo "missing installed launcher: $cli" >&2; exit 1; }
            "$ZIG" build "$@" -Dtest-launcher="$cli" -Dtest-openssl="$OPENSSL" \
                test-compile test-mcp-suite-bounded-compile \
                test-mcp-suite-service-inline-compile test-mcp-suite-service-cli-compile \
                test-mcp-suite-service-cli-lifecycle-compile \
                test-mcp-suite-mcp-inline-compile test-mcp-suite-stdio-cli-compile \
                test-mcp-suite-protocol-cli-compile test-mcp-suite-http-owner-compile \
                test-mcp-suite-resource-compile test-mcp-io-compile test-mcp-io-bounded-compile \
                test-mcp-live-compile --summary all
        done
    done
done

# Phase two executes every selected filtered root in an independent 15-second
# process runner. Keep roots sequential: fixtures may use shared resources.
for optimize in Debug ReleaseFast; do
    for topology in mono split; do
        case "$topology" in
            mono) split= ;;
            split) split=all ;;
        esac
        for transport in curl stdlib; do
            case "$transport" in
                curl) no_curl=false ;;
                stdlib) no_curl=true ;;
            esac
            variant="$topology-$transport-$optimize"
            cli="$BASE/$variant/bin/m8"
            set -- -Doptimize="$optimize" -Dsplit="$split" -Dno-curl-dep="$no_curl" \
                -Dtest-launcher="$cli" -Dtest-openssl="$OPENSSL"
            echo "=== bounded MCP acceptance: $variant (5 repetitions per root) ==="
            repeat=1
            while [ "$repeat" -le 5 ]; do
                for suite in service-inline service-cli service-cli-lifecycle mcp-inline stdio-cli protocol-cli http-owner resource; do
                    echo "--- $variant repetition $repeat/5: $suite ---"
                    "$ZIG" build "$@" "test-mcp-suite-$suite" --summary all
                done
                echo "--- $variant repetition $repeat/5: child/stream I/O ---"
                "$ZIG" build "$@" test-mcp-io-bounded --summary all
                echo "--- $variant repetition $repeat/5: live HTTP/socket/TLS ---"
                "$ZIG" build "$@" test-mcp-live --summary all
                repeat=$((repeat + 1))
            done
        done
    done
done

echo 'MCP acceptance matrix passed: mono/split × curl/stdlib × Debug/ReleaseFast; 5 bounded runs per test root.'
