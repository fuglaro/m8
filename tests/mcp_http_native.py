#!/usr/bin/env python3
"""User-run acceptance for the production native MCP HTTP adapter.

Usage: mcp_http_native.py /absolute/path/mcp_http_native_probe
"""
import hashlib
import http.server
import json
import os
from pathlib import Path
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time

UNIT = "native MCP ☃ emoji 😀\n"
PAYLOAD = UNIT * 12000


class Peer(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def do_POST(self):
        try:
            self.post()
        except (BrokenPipeError, ConnectionResetError, ssl.SSLError) as exc:
            self.server.problem = "peer disconnected while sending %s: %s" % (self.path, exc)

    def post(self):
        time.sleep(.05)
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        try:
            request = json.loads(raw)
        except (ValueError, UnicodeDecodeError) as exc:
            self.server.problem = "invalid request JSON (%d bytes, sha256=%s): %s" % (len(raw), hashlib.sha256(raw).hexdigest(), exc)
            self.server.failed.set()
            self.send_error(400, "invalid JSON")
            return
        if (request.get("jsonrpc") != "2.0" or request.get("id") != 1 or
                request.get("method") != "native/probe" or
                request.get("params", {}).get("payload") != PAYLOAD):
            self.server.problem = "invalid JSON-RPC body or changed UTF-8 payload"
            self.server.failed.set()
            self.send_error(400, self.server.problem)
            return
        self.server.arrive(self.path)
        if not self.server.both.wait(4):
            self.send_error(500, "second exchange never arrived")
            return
        if self.path == "/stall":
            body = self.server.response
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body[:16])
            self.wfile.flush()
            self.server.stop_body.wait(6)
            return
        if self.path == "/slow":
            time.sleep(.35)
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            body = self.server.response
            for start in range(0, len(body), 7001):
                chunk = body[start:start + 7001]
                self.wfile.write(("%x\r\n" % len(chunk)).encode() + chunk + b"\r\n")
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
            return
        time.sleep(.25 if self.server.cancel_case else .05)
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(self.server.response)))
        self.end_headers()
        try:
            self.wfile.write(self.server.response)
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, ssl.SSLError):
            pass


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    block_on_close = False

    def __init__(self, cancel_case):
        super().__init__(("127.0.0.1", 0), Peer)
        self.cancel_case = cancel_case
        self.lock = threading.Lock()
        self.paths = set()
        self.both = threading.Event()
        self.failed = threading.Event()
        self.problem = None
        self.stop_body = threading.Event()
        self.response = json.dumps(
            {"jsonrpc": "2.0", "id": 1, "result": {"payload": PAYLOAD}},
            ensure_ascii=False, separators=(",", ":")).encode("utf-8")

    def arrive(self, path):
        with self.lock:
            self.paths.add(path)
            if len(self.paths) == 2:
                self.both.set()


def thread_count(pid):
    if sys.platform.startswith("linux"):
        return len(list(Path("/proc", str(pid), "task").iterdir()))
    if sys.platform == "darwin":
        rows = subprocess.run(["ps", "-M", "-p", str(pid)], text=True,
                              capture_output=True, timeout=2).stdout.strip().splitlines()
        return max(0, len(rows) - 1)
    raise AssertionError("thread-count check supports macOS and Linux only")


def run_case(binary, *, context=None, ca="-", cancel=False, host="localhost", reject=False):
    server = Server(cancel)
    if context:
        server.socket = context.wrap_socket(server.socket, server_side=True)
    runner = threading.Thread(target=server.serve_forever, daemon=True)
    runner.start()
    base = "%s://%s:%d" % ("https" if context else "http", host, server.server_port)
    command = [binary, base + ("/stall" if cancel else "/slow"), base + "/fast",
               "150" if cancel else "0", str(ca)]
    proc = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        if not reject:
            deadline = time.monotonic() + 5
            while not server.both.wait(.02):
                if server.failed.is_set() or proc.poll() is not None or time.monotonic() >= deadline:
                    break
            if not server.both.is_set():
                if proc.poll() is None:
                    proc.kill()
                out, err = proc.communicate(timeout=3)
                raise AssertionError("%s; requests did not overlap\nprobe exit=%s\nstdout:\n%s\nstderr:\n%s" %
                                     (server.problem or "barrier timeout", proc.returncode,
                                      out.decode(errors="replace"), err.decode(errors="replace")))
            assert proc.poll() is None, "probe exited before blocked-wait inspection"
            assert thread_count(proc.pid) == 1, "native adapter spawned an OS thread"
        out, err = proc.communicate(timeout=10)
        if reject:
            assert proc.returncode != 0, "TLS accepted a certificate for the wrong host"
            return
        if proc.returncode != 0:
            exit_info = str(proc.returncode)
            if proc.returncode < 0:
                exit_info += " (" + signal.Signals(-proc.returncode).name + ")"
            raise AssertionError(
                "%s %s: native probe exit=%s\nstdout:\n%s\nstderr:\n%s" %
                ("HTTPS" if context else "HTTP", "cancel" if cancel else "overlap/chunked",
                 exit_info, out.decode(errors="replace"), err.decode(errors="replace")) +
                ("\nfixture: " + server.problem if server.problem else ""))
        rows = [json.loads(line) for line in out.splitlines()]
        assert [row["index"] for row in rows] == [0, 1], out
        expected_hash = hashlib.sha256(server.response).hexdigest()
        for row in rows:
            if cancel and row["index"] == 0:
                assert row["result"] == "Canceled" and row["elapsed_ms"] < 1000, row
            else:
                assert row["result"] == "ok" and row["status"] == 200, row
                assert row["bytes"] == len(server.response), row
                assert row["sha256"] == expected_hash, row
        if not cancel:
            assert rows[1]["elapsed_ms"] < rows[0]["elapsed_ms"], rows
        assert server.paths == ({"/stall", "/fast"} if cancel else {"/slow", "/fast"})
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.communicate(timeout=3)
        server.stop_body.set()
        server.shutdown()
        server.server_close()
        runner.join(timeout=2)


def main():
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    binary = os.path.abspath(sys.argv[1])
    if not os.path.isfile(binary) or not os.access(binary, os.X_OK):
        raise SystemExit("probe binary missing or not executable: " + binary)
    with tempfile.TemporaryDirectory(prefix="m8-native-", dir=os.environ.get("TMPDIR")) as directory:
        directory = Path(directory)
        cert, key, config = directory / "cert.pem", directory / "key.pem", directory / "cert.conf"
        config.write_text("[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n"
                          "[dn]\nCN=localhost\n[ext]\nsubjectAltName=DNS:localhost\n"
                          "basicConstraints=critical,CA:TRUE\n"
                          "keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign\n")
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                        "-days", "1", "-config", str(config), "-keyout", str(key),
                        "-out", str(cert)], check=True, capture_output=True)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_cert_chain(cert, key)
        for tls, cancel in ((False, False), (False, True), (True, False), (True, True)):
            run_case(binary, context=context if tls else None, ca=cert if tls else "-", cancel=cancel)
            print("ok: %s %s; one OS thread" % ("HTTPS" if tls else "HTTP", "cancel" if cancel else "overlap/chunked"))
        run_case(binary, context=context, ca=cert, host="127.0.0.1", reject=True)
        print("ok: TLS hostname mismatch rejected")


if __name__ == "__main__":
    main()
