#!/bin/sh
# Offline MCP HTTP end-to-end test (macOS/Linux).
set -eu
[ "$#" -eq 2 ] || { echo "usage: $0 /absolute/path/to/m8-cli /absolute/path/to/m8-service" >&2; exit 2; }
for binary do
    case $binary in /*) ;; *) echo 'binary paths must be absolute' >&2; exit 2 ;; esac
    [ -x "$binary" ] || { echo "not an executable binary: $binary" >&2; exit 2; }
done
command -v python3 >/dev/null 2>&1 || { echo 'python3 required' >&2; exit 2; }
exec python3 "$(dirname "$0")/mcp_http.py" "$1" "$2"
