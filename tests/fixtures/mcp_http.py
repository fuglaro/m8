#!/usr/bin/env python3
"""Forked HTTP workers for the offline Streamable HTTP integration test."""
import json
import os
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from socketserver import ForkingMixIn

TOKEN = "offline-fixture-token"
SESSION = "offline-session"
PROTOCOL = "2025-03-26"


class ForkingHTTPServer(ForkingMixIn, HTTPServer):
    # Avoid waiting indefinitely for a hung test worker during shutdown.
    block_on_close = True
    max_children = 32


def handler_class(state):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *_args):
            # Never persist request headers (which include the bearer token).
            pass

        def do_POST(self):
            if self.path != "/mcp":
                self.send_error(404)
                return
            length = int(self.headers.get("Content-Length", "0"))
            request = json.loads(self.rfile.read(length))
            method = request.get("method", "")
            ident = request.get("id")
            if self.headers.get("Authorization") != "Bearer " + TOKEN:
                self.send_error(401)
                return
            if not method and ident == "fixture-ping":
                self.assert_headers(initial=False)
                self.bump("ping-responses")
                self.send_response(202)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            if self.headers.get("Content-Type", "").split(";", 1)[0] != "application/json":
                self.send_error(415)
                return
            accept = self.headers.get("Accept", "")
            if "application/json" not in accept or "text/event-stream" not in accept:
                self.send_error(406)
                return
            if method == "initialize":
                self.assert_headers(initial=True)
                self.reply_json({"jsonrpc": "2.0", "id": ident, "result": {
                    "protocolVersion": PROTOCOL, "capabilities": {},
                    "serverInfo": {"name": "offline", "version": "1"}}}, session=True)
                return
            self.assert_headers(initial=False)
            if method == "notifications/initialized":
                self.send_response(202)
                self.send_header("MCP-Session-Id", SESSION)
                self.send_header("MCP-Protocol-Version", PROTOCOL)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            if not self.headers.get("MCP-Session-Id") == SESSION:
                self.send_error(400)
                return
            if not self.headers.get("MCP-Protocol-Version") == PROTOCOL:
                self.send_error(400)
                return
            mode = method.partition("/")[2]
            if mode == "http-error":
                self.send_error(503)
                return
            if mode == "drop":
                self.bump("drops")
                self.close_connection = True
                return
            if mode == "timeout":
                time.sleep(2)
                self.reply_json(self.result(ident))
                return
            if mode == "malformed-sse":
                self.reply_sse(b"data: {not-json}\r\n\r\n")
                return
            if mode == "ping":
                # A server-initiated request must be answered by a second POST
                # before this original request is allowed to finish.
                ping_id = "fixture-ping"
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("MCP-Session-Id", SESSION)
                self.send_header("MCP-Protocol-Version", PROTOCOL)
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                def chunk(data):
                    self.wfile.write(("%X\r\n" % len(data)).encode() + data + b"\r\n")
                    self.wfile.flush()
                ping = json.dumps({"jsonrpc": "2.0", "id": ping_id, "method": "ping"})
                chunk(("event: message\r\ndata: " + ping + "\r\n\r\n").encode())
                # The second POST uses a marker file because forked handlers
                # cannot communicate through process-local Python state.
                marker = state + ".ping"
                deadline = time.monotonic() + 8
                while not os.path.exists(marker) and time.monotonic() < deadline:
                    time.sleep(.01)
                chunk(("event: message\r\ndata: " + json.dumps(self.result(ident), separators=(",", ":")) + "\r\n\r\n").encode())
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
                return
            if mode.startswith("delay-"):
                time.sleep(float(mode[6:]))
            if mode == "json":
                self.reply_json(self.result(ident))
            else:
                wrong = b'{"jsonrpc":"2.0","id":999,"result":{}}'
                body = self.result(ident)
                payload = json.dumps(body, separators=(",", ":")).encode()
                # Deliberately fragment CRLF lines and include multiple SSE events.
                self.reply_sse(b"event: message\r\ndata: " + wrong + b"\r\n\r\nevent: ping\r\ndata: keepalive\r\n\r\nevent: message\r\ndata: " + payload + b"\r\n\r\n", chunks=True)

        def assert_headers(self, initial):
            assert self.headers.get("Content-Type", "").startswith("application/json")
            assert "application/json" in self.headers.get("Accept", "")
            assert "text/event-stream" in self.headers.get("Accept", "")
            assert self.headers.get("Authorization") == "Bearer " + TOKEN
            assert self.headers.get("MCP-Protocol-Version") in (None, PROTOCOL)
            assert (self.headers.get("MCP-Session-Id") is None) == initial

        def result(self, ident):
            return {"jsonrpc": "2.0", "id": ident, "result": {
                "content": [{"type": "text", "text": "http-ok"}]}}

        def reply_json(self, value, session=False):
            data = json.dumps(value, separators=(",", ":")).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.headers_out(session)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def reply_sse(self, data, chunks=False):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.headers_out(True)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            if chunks:
                for i in range(0, len(data), 7):
                    self.wfile.write(data[i:i + 7]); self.wfile.flush(); time.sleep(.002)
            else:
                self.wfile.write(data)

        def headers_out(self, session):
            if session:
                self.send_header("MCP-Session-Id", SESSION)
            self.send_header("MCP-Protocol-Version", PROTOCOL)

        def bump(self, key):
            path = state + "." + key
            try:
                with open(path, "r+") as f:
                    value = int(f.read() or "0") + 1
                    f.seek(0); f.write(str(value)); f.truncate()
            except FileNotFoundError:
                with open(path, "w") as f:
                    f.write("1")
            if key == "ping-responses":
                open(state + ".ping", "w").close()

    return Handler


def start_server(state, host="127.0.0.1", port=0):
    server = ForkingHTTPServer((host, port), handler_class(state))
    return server
