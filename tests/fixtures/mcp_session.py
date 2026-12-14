#!/usr/bin/env python3
"""Deterministic stdio MCP peer for the live Unix-socket broker test."""
import json
import os
import sys


def emit(value):
    print(json.dumps(value, separators=(",", ":")), flush=True)


def record(value):
    path = os.environ.get("MCP_SESSION_LOG")
    if path:
        with open(path, "a", encoding="utf-8") as stream:
            stream.write(json.dumps(value, separators=(",", ":")) + "\n")


def main():
    pair = []
    held = {}
    late = []
    for line in sys.stdin:
        try:
            message = json.loads(line)
        except Exception:
            continue
        record(message)
        method, ident = message.get("method"), message.get("id")
        if method == "initialize":
            emit({"jsonrpc":"2.0", "id":"boot-ping", "method":"ping"})
            emit({"jsonrpc":"2.0", "id":17, "method":"roots/list"})
            emit({"jsonrpc":"2.0", "id":18, "method":"fixture/unsupported"})
            emit({"jsonrpc":"2.0", "id":ident, "result":{"protocolVersion":"2025-03-26","capabilities":{},"serverInfo":{"name":"fixture","version":"1"}}})
        elif method in ("ping", "roots/list", "fixture/unsupported", "notifications/initialized"):
            continue
        elif method == "notifications/cancelled":
            request_id = (message.get("params") or {}).get("requestId")
            original = held.pop(request_id, None)
            if original is not None:
                late.append(request_id)
        elif method == "fixture/exit":
            return 9
        elif method == "fixture/invalid":
            sys.stdout.write("not-json-rpc\n"); sys.stdout.flush()
        elif ident is not None and method == "fixture/hold":
            held[ident] = message
        elif ident is not None and method == "fixture/pair":
            pair.append(message)
            if len(pair) == 2:
                for item in reversed(pair):
                    emit({"jsonrpc":"2.0", "id":item["id"], "result":{"method":item["method"],"params":item.get("params") or {}}})
                pair.clear()
        elif ident is not None and method is not None:
            for request_id in late:
                emit({"jsonrpc":"2.0", "id":request_id, "result":{"late":True}})
                record({"fixture":"late-response-emitted", "id":request_id})
            late.clear()
            params = message.get("params") or {}
            emit({"jsonrpc":"2.0", "id":ident, "result":{"method":method,"params":params}})


def self_check():
    import io
    source, target = sys.stdin, sys.stdout
    try:
        sys.stdin = io.StringIO(
            '{"jsonrpc":"2.0","id":0,"method":"initialize"}\n'
            '{"jsonrpc":"2.0","id":5,"method":"fixture/echo","params":{"check":true}}\n'
            '{"jsonrpc":"2.0","id":31,"method":"fixture/pair","params":{"tag":"first"}}\n'
            '{"jsonrpc":"2.0","id":32,"method":"fixture/pair","params":{"tag":"second"}}\n'
            '{"jsonrpc":"2.0","id":41,"method":"fixture/hold"}\n'
            '{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":41}}\n'
            '{"jsonrpc":"2.0","id":42,"method":"fixture/echo"}\n')
        sys.stdout = io.StringIO()
        main()
        replies = [json.loads(line) for line in sys.stdout.getvalue().splitlines()]
        initialized = next(reply for reply in replies if reply.get("id") == 0)
        echoed = next(reply for reply in replies if reply.get("id") == 5)
        pair = [reply for reply in replies if reply.get("id") in (31, 32)]
        late = next(reply for reply in replies if reply.get("result") == {"late": True})
        assert initialized["result"]["protocolVersion"] == "2025-03-26"
        assert echoed["result"]["params"]["check"] is True
        assert [reply["id"] for reply in pair] == [32, 31]
        assert late["id"] == 41
    finally:
        sys.stdin, sys.stdout = source, target


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-check"]:
        self_check()
        print("ok: offline MCP fixture self-check")
    else:
        try:
            raise SystemExit(main() or 0)
        except (BrokenPipeError, KeyboardInterrupt):
            pass
