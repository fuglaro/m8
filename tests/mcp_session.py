#!/usr/bin/env python3
"""Live acceptance test for the named-socket MCP stdio broker."""
import errno
import json
import os
import pathlib
import signal
import socket
import subprocess
import sys
import tempfile
import time


def encoded(message):
    return json.dumps(message, separators=(",", ":")).encode() + b"\n"


def receive(sock):
    data = bytearray()
    while True:
        chunk = sock.recv(65536)
        if not chunk:
            break
        data.extend(chunk)
    if not data:
        return None
    lines = data.splitlines()
    assert len(lines) == 1, "broker must send one response and close the connection"
    return json.loads(lines[0])


def wait_for(predicate, description, timeout=5):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(.02)
    raise AssertionError("timed out waiting for " + description)


def read_log(path):
    if not path.exists():
        return []
    # A concurrent append may leave a final partial record visible to the reader.
    return [json.loads(line) for line in path.read_text().splitlines(keepends=True)
            if line.endswith("\n")]


def open_client(path):
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(10)
    sock.connect(str(path))
    return sock


def pair_roundtrip(path, ids, tags):
    sockets = []
    try:
        for ident, tag in zip(ids, tags):
            sock = open_client(path)
            sock.sendall(encoded({"jsonrpc":"2.0", "id":ident, "method":"fixture/pair", "params":{"tag":tag}}))
            sock.shutdown(socket.SHUT_WR)
            sockets.append(sock)
        replies = [receive(sock) for sock in sockets]
        for reply, ident, tag in zip(replies, ids, tags):
            assert reply["id"] == ident, (reply, ident)
            assert reply["result"]["params"]["tag"] == tag, (reply, tag)
    finally:
        for sock in sockets:
            sock.close()


def raw_roundtrip(path, message):
    sock = open_client(path)
    try:
        sock.sendall(encoded(message))
        sock.shutdown(socket.SHUT_WR)
        return receive(sock)
    finally:
        sock.close()


def launch_connector(m8, env, fixture, instance, message, timeout=12, helper=False):
    cmd = [m8, "service", "connect", "remote", instance, "--",
           m8, "mcp", "stdio", "--", sys.executable, str(fixture)]
    if helper:
        cmd = [m8, "mcp", "request", message["method"], "--", *cmd]
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, env=env, start_new_session=True)
    try:
        out, err = proc.communicate(b"" if helper else encoded(message), timeout=timeout)
    except subprocess.TimeoutExpired:
        try: os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError: pass
        proc.communicate(timeout=3)
        raise AssertionError("service connector timed out")
    return proc.returncode, out, err


def stop_service(m8, env, instance):
    subprocess.run([m8, "service", "stop", "remote", instance], env=env,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)


HERE = pathlib.Path(__file__).resolve().parent


def probe(path):
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.bind(str(path))
    except OSError as exc:
        denied = {errno.EPERM, errno.EACCES, errno.EAFNOSUPPORT,
                  errno.EPROTONOSUPPORT, errno.ENOSYS, getattr(errno, "EOPNOTSUPP", -1)}
        if exc.errno not in denied:
            raise
        print("SKIP: sandbox denied required Unix socket bind (%s)" % exc)
        return False
    path.unlink(missing_ok=True)
    return True


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: mcp_session.py /absolute/path/m8")
    m8 = os.path.abspath(sys.argv[1])
    if not os.path.isfile(m8) or not os.access(m8, os.X_OK):
        raise SystemExit("required executable missing: " + m8)
    with tempfile.TemporaryDirectory(prefix="ms-") as tmp:
        base = pathlib.Path(tmp)
        if not probe(base / "bind-probe.sock"):
            return 0
        mob = base
        fixture = HERE / "fixtures" / "mcp_session.py"
        log = base / "upstream.jsonl"
        env = os.environ.copy()
        for key in ("M8_ST8_DIRS", "M8_ST8_USER_ROOT", "M8_ST8_DATA_ROOT",
                    "M8_CALL_ID", "M8_CHAT", "M8_MOB_ST8_DIR"):
            env.pop(key, None)
        home = base / "home"
        home.mkdir()
        env.update(HOME=str(home), XDG_CONFIG_HOME=str(home / ".config"),
                   XDG_DATA_HOME=str(base / "data"))
        env.update(M8_MOB_DIR=str(mob), TMPDIR=tmp, MCP_SESSION_LOG=str(log))
        instance = "s"
        endpoint = mob / ".services" / "remote" / instance
        try:
            code, out, err = launch_connector(m8, env, fixture, instance,
                {"jsonrpc":"2.0", "id":7, "method":"fixture/echo", "params":{"value":"ok"}})
            assert code == 0, err.decode(errors="replace")
            first = json.loads(out)
            assert first["id"] == 7 and first["result"]["params"]["value"] == "ok", first
            wait_for(endpoint.exists, "named broker endpoint")

            # The fixture emits replies in reverse order once both requests arrive;
            # equal caller IDs prove routing uses broker-private IDs, not caller IDs.
            pair_roundtrip(endpoint, [3, 3], ["numeric-first", "numeric-second"])
            pair_roundtrip(endpoint, ["same", "same"], ["string-first", "string-second"])

            # A pending disconnected caller is cancelled. Fixture deliberately emits
            # the canceled request's late response; the following live response must survive it.
            abandoned = open_client(endpoint)
            try:
                abandoned.sendall(encoded({"jsonrpc":"2.0", "id":"caller-cancel", "method":"fixture/hold", "params":{"tag":"discard"}}))
                wait_for(lambda: any(x.get("method") == "fixture/hold" for x in read_log(log)), "held upstream request")
            finally:
                abandoned.close()
            wait_for(lambda: any(x.get("method") == "notifications/cancelled" for x in read_log(log)), "upstream cancellation")
            after = raw_roundtrip(endpoint, {"jsonrpc":"2.0", "id":"caller-cancel", "method":"fixture/echo", "params":{"tag":"after-cancel"}})
            assert after["id"] == "caller-cancel" and after["result"]["params"]["tag"] == "after-cancel", after

            wait_for(lambda: any(x.get("fixture") == "late-response-emitted" for x in read_log(log)), "late upstream response")
            records = read_log(log)
            held = next(x for x in records if x.get("method") == "fixture/hold")
            cancellations = [x for x in records if x.get("method") == "notifications/cancelled"]
            assert len(cancellations) == 1, records  # Half-close callers are never cancelled.
            assert cancellations[0]["params"]["requestId"] == held["id"], records
            assert sum(x.get("method") == "initialize" for x in records) == 1, records
            assert sum(x.get("method") == "notifications/initialized" for x in records) == 1, records
            assert any(x.get("id") == "boot-ping" and x.get("result") == {} for x in records), records
            roots = next((x for x in records if x.get("id") == 17), None)
            assert roots and isinstance(roots.get("result", {}).get("roots"), list), records
            unsupported = next((x for x in records if x.get("id") == 18), None)
            assert unsupported and unsupported.get("error", {}).get("code") == -32601, records
            print("ok: shared init, reverse duplicate-ID routing, cancellation/late discard, server requests")
        finally:
            stop_service(m8, env, instance)

        # Raw connectors preserve the JSON-RPC failure; request helpers reject it.
        for suffix, method in (("invalid", "fixture/invalid"), ("exit", "fixture/exit")):
            for helper in (False, True):
                instance = suffix[0] + ("h" if helper else "")
                try:
                    code, out, err = launch_connector(m8, env, fixture, instance,
                        {"jsonrpc":"2.0", "id":99, "method":method}, helper=helper)
                    if helper:
                        assert code != 0 and err, (code, out, err)
                    else:
                        reply = json.loads(out)
                        assert reply["id"] == 99 and reply["error"]["code"] == -32000, reply
                        assert "upstream" in reply["error"]["message"].lower(), reply
                finally:
                    stop_service(m8, env, instance)

        # Large request and response traverse service-connect and the actual stdio broker.
        instance = "l"
        large = "duplex-" * 220000
        try:
            code, out, err = launch_connector(m8, env, fixture, instance,
                {"jsonrpc":"2.0", "id":"large", "method":"fixture/echo", "params":{"payload":large}}, timeout=30)
            assert code == 0, err.decode(errors="replace")
            reply = json.loads(out)
            assert reply["id"] == "large" and reply["result"]["params"]["payload"] == large
        finally:
            stop_service(m8, env, instance)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
