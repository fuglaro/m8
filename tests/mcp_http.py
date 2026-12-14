#!/usr/bin/env python3
"""Offline end-to-end test of mcp request -> service connect -> mcp stream."""
import concurrent.futures
import importlib.util
import json
import os
import pathlib
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time

HERE = pathlib.Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("mcp_http_fixture", HERE / "fixtures" / "mcp_http.py")
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)
TOKEN = fixture.TOKEN


def probe_binds(directory):
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
            sock.bind(("127.0.0.1", 0))
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.bind(str(pathlib.Path(directory) / "probe.sock"))
    except PermissionError as exc:
        print("SKIP: sandbox denied required socket bind (%s)" % exc)
        return False
    return True


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: mcp_http.py /absolute/path/m8-cli /absolute/path/m8-service")
    cli, service = map(os.path.abspath, sys.argv[1:])
    for binary in (cli, service):
        if not os.path.isfile(binary) or not os.access(binary, os.X_OK):
            raise SystemExit("required executable missing or not executable: " + binary)

    with tempfile.TemporaryDirectory(prefix="m8-http-", dir=os.environ.get("TMPDIR")) as base:
        if not probe_binds(base):
            return 0
        base = pathlib.Path(base)
        mob = base / "mob"
        mob.mkdir()
        state = str(base / "fixture")
        server = fixture.start_server(state)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        env = os.environ.copy()
        env.update({
            "M8_MOB_DIR": str(mob),
            "M8_MCP_url": json.dumps(["/bin/echo", "http://127.0.0.1:%d/mcp" % server.server_port]),
            "M8_MCP_token": json.dumps(["/bin/echo", TOKEN]),
            "M8_MCP_timeout": json.dumps(["/bin/echo", "1"]),
        })
        started = []

        def call(method, timeout=12):
            argv = [cli, "mcp", "request", method, "--", service, "service", "connect", "remote", "http-test", "--", service, "mcp", "stream"]
            proc = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env,
                                    start_new_session=True)
            started.append(proc)
            try:
                out, err = proc.communicate(timeout=timeout)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGTERM)
                out, err = proc.communicate(timeout=3)
                raise AssertionError("request timed out: " + method)
            return proc.returncode, out.decode(errors="replace"), err.decode(errors="replace")

        def good(method):
            code, out, err = call(method)
            assert code == 0, "request failed (%s): %s" % (method, err)
            assert json.loads(out)["content"][0]["text"] == "http-ok", out

        try:
            good("fixture/json")
            good("fixture/sse")
            good("fixture/ping")
            code, _, _ = call("fixture/http-error")
            assert code != 0, "HTTP error unexpectedly succeeded"
            code, _, _ = call("fixture/malformed-sse")
            assert code != 0, "malformed SSE unexpectedly succeeded"
            code, _, _ = call("fixture/timeout", timeout=8)
            assert code != 0, "timeout unexpectedly succeeded"

            # Independent mcp request processes both use their local JSON-RPC id 1.
            # Delayed reverse-order HTTP replies prove forked server concurrency and
            # correctly isolated session routing, not thread-shared fixture state.
            with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                futures = [pool.submit(call, "fixture/delay-0.35"), pool.submit(call, "fixture/delay-0.05")]
                results = [f.result(timeout=15) for f in futures]
            for code, out, err in results:
                assert code == 0, err
                assert json.loads(out)["content"][0]["text"] == "http-ok"

            code, _, _ = call("fixture/drop")
            assert code != 0, "dropped response unexpectedly succeeded"
            # The POST counter is in a file because ForkingMixIn handlers do not
            # share Python process memory. Exactly one attempt proves no replay.
            deadline = time.monotonic() + 3
            counter = pathlib.Path(state + ".drops")
            while not counter.exists() and time.monotonic() < deadline:
                time.sleep(.02)
            assert counter.exists() and counter.read_text() == "1", "dropped request replayed"
        finally:
            # Stop each named service through the supported SIGINT path, then
            # reap any failed CLI process groups. Never expose captured headers.
            subprocess.run([service, "service", "stop", "remote", "http-test"], env=env,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
            for proc in started:
                if proc.poll() is None:
                    os.killpg(proc.pid, signal.SIGTERM)
                    try:
                        proc.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        os.killpg(proc.pid, signal.SIGKILL)
                        proc.wait()
            server.shutdown()
            server.server_close()
            thread.join(timeout=3)
    print("ok: offline MCP Streamable HTTP end-to-end")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
