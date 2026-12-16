#!/usr/bin/env python3
"""Offline end-to-end test of mcp request -> service connect -> mcp stream."""
import concurrent.futures
import hashlib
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

    with tempfile.TemporaryDirectory(prefix="mh-", dir=os.environ.get("TMPDIR")) as base:
        if not probe_binds(base):
            return 0
        base = pathlib.Path(base)
        mob = base
        state = str(base / "fixture")
        server = fixture.start_server(state)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        env = os.environ.copy()
        for key in ("M8_ST8_DIRS", "M8_ST8_USER_ROOT", "M8_ST8_DATA_ROOT",
                    "M8_CALL_ID", "M8_CHAT", "M8_MOB_ST8_DIR"):
            env.pop(key, None)
        home = base / "home"
        home.mkdir()
        env.update(HOME=str(home), XDG_CONFIG_HOME=str(home / ".config"),
                   XDG_DATA_HOME=str(base / "data"))
        env.update({
            "M8_MOB_DIR": str(mob),
            "M8_MCP_url": json.dumps(["/bin/echo", "http://127.0.0.1:%d/mcp" % server.server_port]),
            "M8_MCP_token": json.dumps(["/bin/echo", TOKEN]),
            "M8_MCP_timeout": json.dumps(["/bin/echo", "1"]),
        })
        started = []
        launch_log = base / "stream.stderr"

        def call(method, timeout=12, params=None):
            # The service intentionally detaches launch diagnostics. Capture only
            # this fixture's stderr so startup failures retain their real cause.
            argv = [cli, "mcp", "request", method]
            request_input = None
            if params is not None:
                argv.extend(("--params", "-"))
                request_input = json.dumps(params, ensure_ascii=False).encode("utf-8")
            argv.extend(("--", service, "service", "connect", "remote", "h", "--",
                         "/bin/sh", "-c", 'log=$1; shift; exec "$@" 2>>"$log"',
                         "mcp-http-fixture", str(launch_log), service, "mcp", "stream"))
            proc = subprocess.Popen(argv, stdin=subprocess.PIPE if request_input is not None else subprocess.DEVNULL,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env,
                                    start_new_session=True)
            started.append(proc)
            try:
                out, err = proc.communicate(input=request_input, timeout=timeout)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGTERM)
                out, err = proc.communicate(timeout=3)
                raise AssertionError("request timed out: " + method)
            diagnostics = err.decode(errors="replace")
            if proc.returncode != 0:
                launch_diagnostics = (launch_log.read_text(errors="replace")
                                      if launch_log.exists() else "(no stream stderr captured)")
                diagnostics += "\nHTTP stream stderr:\n" + launch_diagnostics.replace(TOKEN, "[redacted]")
            return proc.returncode, out.decode(errors="replace"), diagnostics

        def good(method):
            code, out, err = call(method)
            assert code == 0, "request failed (%s): %s" % (method, err)
            result = json.loads(out)
            assert result["content"][0]["text"] == "http-ok", out
            assert result["fixtureMethod"] == method, out

        try:
            good("fixture/json")
            # Keep the request body off argv: exercise --params - with a payload
            # larger than a typical command-line argument limit, including JSON
            # escaping and multi-byte UTF-8 characters.
            unit = 'line one\nquote: "snowman ☃ and emoji 😀"\n'
            payload = unit * (262144 // len(unit.encode("utf-8")) + 1)
            payload_bytes = payload.encode("utf-8")
            assert len(payload_bytes) >= 256 * 1024
            code, out, err = call("fixture/large", params={"payload": payload})
            assert code == 0, "large request failed: %s" % err
            large_result = json.loads(out)
            assert large_result["fixtureMethod"] == "fixture/large", out
            assert large_result["payloadBytes"] == len(payload_bytes), out
            assert large_result["payloadSha256"] == hashlib.sha256(payload_bytes).hexdigest(), out
            good("fixture/sse")
            good("fixture/ping")
            for key in ("initializes", "initialized-notifications"):
                count = pathlib.Path(state + "." + key)
                assert count.exists() and count.read_text() == "1", (
                    "%s should be sent exactly once per HTTP session" % key)
            for method, status in (("fixture/unauthorized", "unauthorized"),
                                   ("fixture/forbidden", "forbidden"),
                                   ("fixture/expired", "expired")):
                code, _, _ = call(method)
                assert code != 0, "%s unexpectedly succeeded" % method
                observed = pathlib.Path(state + "." + status)
                assert observed.exists() and observed.read_text() == "1", (
                    "%s response was not exercised exactly once" % status)
            # The expired call itself fails, but recovery establishes a fresh
            # session. A subsequent call waits for the hidden initialized barrier.
            good("fixture/json")
            assert pathlib.Path(state + ".initializes").read_text() == "2"
            assert pathlib.Path(state + ".initialized-notifications").read_text() == "2"
            assert pathlib.Path(state + ".initializes").read_text() == "2", "recovery call was replayed"
            code, _, _ = call("fixture/http-error")
            assert code != 0, "HTTP error unexpectedly succeeded"
            code, _, _ = call("fixture/malformed-sse")
            assert code != 0, "malformed SSE unexpectedly succeeded"
            code, _, _ = call("fixture/wrong-id")
            assert code != 0, "response with an unrelated JSON-RPC id was accepted"
            code, _, _ = call("fixture/timeout", timeout=8)
            assert code != 0, "timeout unexpectedly succeeded"

            # Independent mcp request processes both use their local JSON-RPC id 1.
            # Delayed reverse-order HTTP replies prove forked server concurrency and
            # correctly isolated session routing, not thread-shared fixture state.
            with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                futures = [pool.submit(call, "fixture/delay-0.35"), pool.submit(call, "fixture/delay-0.05")]
                results = [f.result(timeout=15) for f in futures]
            for method, (code, out, err) in zip(("fixture/delay-0.35", "fixture/delay-0.05"), results):
                assert code == 0, err
                result = json.loads(out)
                assert result["content"][0]["text"] == "http-ok"
                assert result["fixtureMethod"] == method, out

            code, _, _ = call("fixture/drop")
            assert code != 0, "dropped response unexpectedly succeeded"
            # The POST counter is in a file because ForkingMixIn handlers do not
            # share Python process memory. Exactly one attempt proves no replay.
            deadline = time.monotonic() + 3
            counter = pathlib.Path(state + ".drops")
            while not counter.exists() and time.monotonic() < deadline:
                time.sleep(.02)
            assert counter.exists() and counter.read_text() == "1", "dropped request replayed"
            # Stop gracefully before checking DELETE; the HTTP session belongs to
            # the long-lived service, not to each mcp request process.
            subprocess.run([service, "service", "stop", "remote", "h"], env=env,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
            deletes = pathlib.Path(state + ".deletes")
            deadline = time.monotonic() + 3
            while not deletes.exists() and time.monotonic() < deadline:
                time.sleep(.02)
            assert deletes.exists(), "session DELETE was not sent during service stop"
        finally:
            # Stop each named service through the supported SIGINT path, then
            # reap any failed CLI process groups. Never expose captured headers.
            subprocess.run([service, "service", "stop", "remote", "h"], env=env,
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
