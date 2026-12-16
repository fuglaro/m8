#!/usr/bin/env python3
"""Offline CLI acceptance tests for MCP requests, tools, and m8 projection."""
import json
import os
import pathlib
import re
import signal
import subprocess
import sys
import tempfile
import time
import unittest

HERE = pathlib.Path(__file__).resolve()
M8 = None


def fixture():
    mode = sys.argv[2] if len(sys.argv) > 2 else ""
    if mode == "duplex":
        pathlib.Path(os.environ["MCP_DUPLEX_PIDFILE"]).write_text(str(os.getpid()))
        marker = b"fixture-stderr:"
        repeats = 131072
        # Fill stderr before reading any request bytes. An oversized blocking
        # stdin write in the parent would deadlock against this write.
        view = memoryview(marker * repeats)
        while view:
            view = view[os.write(2, view):]
        request = json.loads(sys.stdin.readline())
        response = {"method": request["method"], "params": request["params"],
                    "largeResponse": "response-data:" * 75000}
        print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": response}), flush=True)
        return
    request = json.loads(sys.stdin.readline())
    if mode == "descendant-exits":
        # Publish readiness only after handlers are installed AND the leader
        # has exited. Reparenting proves exit without platform ps permissions.
        code = """import json,os,pathlib,signal,sys,time
signal.signal(signal.SIGINT, signal.SIG_IGN)
signal.signal(signal.SIGTERM, signal.SIG_IGN)
leader = int(sys.argv[1])
while os.getppid() == leader: time.sleep(0.01)
p = pathlib.Path(os.environ["MCP_DESCENDANT_PID"])
tmp = p.with_suffix(".tmp")
tmp.write_text(json.dumps({"pid": os.getpid(), "pgid": os.getpgrp()}))
tmp.replace(p)
time.sleep(60)
"""
        subprocess.Popen([sys.executable, "-c", code, str(os.getpid())])
        return
    if mode == "descendant":
        code = "import signal,time; signal.signal(signal.SIGINT, signal.SIG_IGN); signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(60)"
        child = subprocess.Popen([sys.executable, "-c", code])
        pathlib.Path(os.environ["MCP_DESCENDANT_PID"]).write_text(json.dumps({"pid": child.pid, "pgid": os.getpgrp()}))
        signal.signal(signal.SIGINT, signal.SIG_DFL)
        while True:
            signal.pause()
    if mode == "closed-descriptors":
        # The actual group leader remains alive after all pipe EOFs.
        for fd in (0, 1, 2):
            os.close(fd)
        p = pathlib.Path(os.environ["MCP_DESCENDANT_PID"])
        tmp = p.with_suffix(".tmp")
        tmp.write_text(json.dumps({"pid": os.getpid(), "pgid": os.getpgrp()}))
        tmp.replace(p)
        time.sleep(60)
        return
    if mode == "missing":
        return
    if mode == "malformed":
        print("{not json", flush=True)
        return
    if mode == "trailing":
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": {}}) + "\ntrailing\n")
        sys.stdout.flush()
        return
    if mode == "mismatch":
        print(json.dumps({"jsonrpc": "2.0", "id": request["id"] + 1, "result": {}}), flush=True)
        return
    method = request["method"]
    if method == "tools/list":
        if mode == "schema":
            response = {"tools": [
                {"name": "faithful", "description": "Flat schema", "inputSchema": {
                    "type": "object", "properties": {
                        "text": {"type": "string", "description": "Words"},
                        "choice": {"type": "string", "enum": ["red", "blue"]},
                        "count": {"type": "integer", "minimum": 1},
                        "tags": {"type": "array", "items": {"type": "string"}},
                    }, "required": ["text", "count"]}},
                {"name": "nested", "description": "Nested constraints", "inputSchema": {
                    "type": "object", "properties": {"config": {"type": "object", "properties": {
                        "enabled": {"type": "boolean"}}}}, "required": ["config"]}},
            ]}
        else:
            response = {"tools": [{"name": "echo", "description": "Echo a message", "inputSchema": {
                "type": "object", "properties": {"message": {"type": "string", "description": "Message"}},
                "required": ["message"]}}]}
    elif method == "tools/call":
        args = request["params"]["arguments"]
        mode = args.get("message", "")
        if mode == "malformed-content":
            response = {"isError": False, "content": [{"type": "text"}]}
        elif mode == "unknown-content":
            response = {"isError": False, "content": [{"type": "vendor:block", "value": 7}]}
        elif mode == "success":
            response = {"isError": False, "content": [{"type": "text", "text": "tool succeeded"}]}
        else:
            response = {"isError": True, "content": [
            {"type": "text", "text": "tool says no: " + args.get("message", "missing"), "name": "reply"},
            {"type": "image", "mimeType": "image/png", "data": "AAECAw==", "annotations": {"audience": ["user"]}},
            {"type": "resource", "resource": {"uri": "file:///fixture/item", "mimeType": "text/plain"}},
        ], "structuredContent": {"echoed": args}, "_meta": {"fixture": True}}
    elif method == "fixture/is-error":
        response = {"isError": True, "content": [{"type": "text", "text": "tool-level error, RPC success"}]}
    else:
        response = {"method": method, "params": request.get("params")}
    if mode == "rpc-error":
        print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "error": {"code": -32000, "message": "fixture RPC error"}}), flush=True)
    else:
        print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": response}), flush=True)


class ProtocolCliTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.m8 = M8
        if not cls.m8 or not os.path.isfile(cls.m8) or not os.access(cls.m8, os.X_OK):
            raise SystemExit("m8 executable missing or not executable: " + str(cls.m8))
        cls.call_bin = str(pathlib.Path(cls.m8).with_name("m8"))
        if not os.path.isfile(cls.call_bin):
            cls.call_bin = cls.m8
        cls.env = os.environ.copy()
        cls.env["PATH"] = str(pathlib.Path(cls.call_bin).parent) + os.pathsep + cls.env.get("PATH", "")

    def run_m8(self, *args, input=None, env=None):
        command = list(map(str, args))
        if pathlib.Path(self.m8).name == "m8-mcp" and command[:1] == ["mcp"]:
            command.pop(0)
        return subprocess.run([self.m8, *command], input=input, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env=env or self.env, timeout=15)

    def direct_fixture(self, mode=""):
        return [sys.executable, str(HERE), "fixture", *([mode] if mode else [])]

    def test_request_ordered_stdin_and_json_values(self):
        proc = self.run_m8("mcp", "request", "fixture/echo",
                           "--param", "first", "-", "--param", "nested.value", "-",
                           "--params", "-", "--", *self.direct_fixture(),
                           input=b'"alpha"\nnull\n{"nested":{"other":3},"base":true}\n')
        self.assertEqual(proc.returncode, 0, proc.stderr.decode())
        result = json.loads(proc.stdout)
        self.assertEqual(result["method"], "fixture/echo")
        self.assertEqual(result["params"], {"first": "alpha", "nested": {"value": None, "other": 3}, "base": True})

    def test_large_duplex_request_response_and_stderr_are_drained_without_mixing(self):
        request_payload = "request-data:" * 100000
        params = {"payload": request_payload}
        for transport in ("mcp", "service"):
            with self.subTest(transport=transport), tempfile.TemporaryDirectory(prefix="mcp-duplex-") as tmp:
                pidfile = pathlib.Path(tmp) / "fixture.pid"
                env = self.env.copy()
                env["MCP_DUPLEX_PIDFILE"] = str(pidfile)
                if transport == "mcp":
                    command = [self.m8, *(["mcp"] if pathlib.Path(self.m8).name != "m8-mcp" else []),
                               "request", "fixture/duplex", "--params", "-", "--", *self.direct_fixture("duplex")]
                    request = params
                else:
                    command = [self.call_bin, "service", "send", "--", *self.direct_fixture("duplex")]
                    request = {"jsonrpc": "2.0", "id": 47, "method": "fixture/duplex", "params": params}
                input_bytes = json.dumps(request, separators=(",", ":")).encode() + b"\n"
                proc = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, env=env, start_new_session=True)
                try:
                    stdout, stderr = proc.communicate(input=input_bytes, timeout=30)
                except subprocess.TimeoutExpired:
                    if pidfile.exists():
                        try:
                            os.killpg(int(pidfile.read_text()), signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                    try:
                        os.killpg(proc.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    stdout, stderr = proc.communicate(timeout=5)
                    self.fail("large duplex exchange timed out; child output must drain while sending input")
                finally:
                    if proc.poll() is None:
                        try:
                            os.killpg(proc.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        proc.wait(timeout=5)
                self.assertEqual(proc.returncode, 0, stderr[-1000:].decode(errors="replace"))
                result = json.loads(stdout)
                if transport == "service":
                    self.assertEqual(result["id"], 47)
                    result = result["result"]
                self.assertEqual(result["method"], "fixture/duplex")
                self.assertEqual(result["params"], params)
                self.assertEqual(result["largeResponse"], "response-data:" * 75000)
                expected_stderr = b"fixture-stderr:" * 131072 + (b"\n" if transport == "mcp" else b"")
                self.assertEqual(stderr, expected_stderr)
                self.assertNotIn(b"fixture-stderr:", stdout)

    def test_request_response_envelope_errors_and_raw_tool_error_are_distinct(self):
        for mode, expected in (("mismatch", b"ResponseIdMismatch"), ("missing", b"InvalidResponse"),
                               ("malformed", b"InvalidResponse"), ("trailing", b"InvalidResponse")):
            with self.subTest(mode=mode):
                proc = self.run_m8("mcp", "request", "fixture/check", "--", *self.direct_fixture(mode))
                self.assertNotEqual(proc.returncode, 0)
                self.assertEqual(proc.stdout, b"")
                self.assertIn(expected, proc.stderr)
        rpc_error = self.run_m8("mcp", "request", "fixture/check", "--", *self.direct_fixture("rpc-error"))
        self.assertNotEqual(rpc_error.returncode, 0)
        self.assertIn(b"JSON-RPC error", rpc_error.stderr)
        self.assertEqual(rpc_error.stdout, b"")
        raw_tool_error = self.run_m8("mcp", "request", "fixture/is-error", "--", *self.direct_fixture())
        self.assertEqual(raw_tool_error.returncode, 0, raw_tool_error.stderr.decode())
        self.assertTrue(json.loads(raw_tool_error.stdout)["isError"])

    def test_tool_content_validation_and_success_verdict(self):
        malformed = self.run_m8("mcp", "tool-call", "echo", "--argument", "message", '"malformed-content"',
                                "--", *self.direct_fixture())
        self.assertNotEqual(malformed.returncode, 0)
        self.assertNotIn(b"no_entry_sign", malformed.stdout)
        self.assertNotIn(b":ok:", malformed.stdout)
        unknown = self.run_m8("mcp", "tool-call", "echo", "--argument", "message", '"unknown-content"',
                              "--", *self.direct_fixture())
        self.assertEqual(unknown.returncode, 0, unknown.stderr.decode())
        self.assertIn(b"vendor:block", unknown.stdout)
        self.assertIn(b"green_circle", unknown.stdout)
        success = self.run_m8("mcp", "tool-call", "echo", "--argument", "message", '"success"',
                              "--", *self.direct_fixture())
        self.assertEqual(success.returncode, 0, success.stderr.decode())
        self.assertIn(b"tool succeeded", success.stdout)
        self.assertIn(b"green_circle", success.stdout)

    def test_request_rejects_malformed_json_and_failed_child(self):
        malformed = self.run_m8("mcp", "request", "fixture/echo", "--param", "x", "not-json",
                                "--", *self.direct_fixture())
        self.assertNotEqual(malformed.returncode, 0)
        self.assertIn(b"m8 mcp:", malformed.stderr)
        failed = self.run_m8("mcp", "request", "fixture/echo", "--",
                             "/bin/sh", "-c", "cat >/dev/null; echo child-failed >&2; exit 7")
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn(b"child-failed", failed.stderr)
        self.assertEqual(failed.stdout, b"")

    @staticmethod
    def process_is_live(pid):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        if sys.platform.startswith("linux"):
            try:
                state = pathlib.Path(f"/proc/{pid}/stat").read_text().split()[2]
                return state != "Z"
            except FileNotFoundError:
                return False
        try:
            status = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True)
        except PermissionError:
            return True  # Conservatively live until kill(pid, 0) reports ESRCH.
        return status.returncode == 0 and not status.stdout.strip().startswith("Z")

    @staticmethod
    def kill_group(pgid):
        try:
            os.killpg(pgid, signal.SIGKILL)
        except ProcessLookupError:
            pass

    def run_interrupted_fixture(self, mode):
        with tempfile.TemporaryDirectory(prefix="mcp-interrupt-") as tmp:
            pidfile = pathlib.Path(tmp) / "descendant.json"
            env = self.env.copy()
            env["MCP_DESCENDANT_PID"] = str(pidfile)
            prefix = ["mcp"] if pathlib.Path(self.m8).name != "m8-mcp" else []
            proc = subprocess.Popen([self.m8, *prefix, "request", "fixture/hang", "--",
                                     *self.direct_fixture(mode)], stdin=subprocess.PIPE,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env,
                                    start_new_session=True)
            child_group = None
            fixture_process = None
            try:
                proc.stdin.write(b"\n")
                proc.stdin.close()
                proc.stdin = None
                deadline = time.monotonic() + 5
                while not pidfile.exists() and time.monotonic() < deadline:
                    if proc.poll() is not None:
                        self.fail("request exited before fixture child started")
                    time.sleep(0.01)
                self.assertTrue(pidfile.exists(), "fixture child did not start")
                fixture_process = json.loads(pidfile.read_text())
                child_group = fixture_process["pgid"]
                os.kill(fixture_process["pid"], 0)  # Ready fixture is still alive.
                # Allow the CLI to enter the drain/final-wait state before interruption.
                time.sleep(0.1)
                self.assertIsNone(proc.poll(), "request exited before interruption")
                os.kill(proc.pid, signal.SIGINT)
                stdout, stderr = proc.communicate(timeout=8)
                self.assertEqual(proc.returncode, 130, stderr.decode(errors="replace"))
                self.assertEqual(stdout, b"")
                if fixture_process is not None:
                    deadline = time.monotonic() + 5
                    while self.process_is_live(fixture_process["pid"]) and time.monotonic() < deadline:
                        time.sleep(0.02)
                    self.assertFalse(self.process_is_live(fixture_process["pid"]), "fixture child survived interruption")

            finally:
                self.kill_group(proc.pid)
                if proc.poll() is None:
                    proc.kill()
                try:
                    proc.communicate(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.communicate()
                if child_group is None and pidfile.exists():
                    child_group = json.loads(pidfile.read_text()).get("pgid")
                if child_group is not None:
                    self.kill_group(child_group)

    def test_interrupt_escalates_with_exited_leader_holding_pipes(self):
        self.run_interrupted_fixture("descendant-exits")

    def test_interruptible_final_child_wait_when_child_closed_pipes(self):
        self.run_interrupted_fixture("closed-descriptors")

    def test_interrupt_escalates_after_child_group_leader_exits(self):
        with tempfile.TemporaryDirectory(prefix="mcp-process-") as tmp:
            pidfile = pathlib.Path(tmp) / "descendant.json"
            env = self.env.copy()
            env["MCP_DESCENDANT_PID"] = str(pidfile)
            proc = subprocess.Popen([self.m8, *(["mcp"] if pathlib.Path(self.m8).name != "m8-mcp" else []),
                                     "request", "fixture/hang", "--", *self.direct_fixture("descendant")],
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                    env=env, start_new_session=True)
            child_group = None
            try:
                proc.stdin.write(b"\n")
                proc.stdin.close()
                proc.stdin = None
                deadline = time.monotonic() + 5
                while not pidfile.exists() and time.monotonic() < deadline:
                    if proc.poll() is not None:
                        self.fail("request exited before fixture descendant started")
                    time.sleep(0.01)
                self.assertTrue(pidfile.exists(), "fixture descendant did not start")
                fixture_process = json.loads(pidfile.read_text())
                child_group = fixture_process["pgid"]
                os.kill(proc.pid, signal.SIGINT)
                stdout, stderr = proc.communicate(timeout=8)
                self.assertEqual(proc.returncode, 130, stderr.decode(errors="replace"))
                self.assertEqual(stdout, b"")
                deadline = time.monotonic() + 5
                while self.process_is_live(fixture_process["pid"]) and time.monotonic() < deadline:
                    time.sleep(0.02)
                self.assertFalse(self.process_is_live(fixture_process["pid"]), "descendant survived group escalation")
            finally:
                self.kill_group(proc.pid)
                if proc.poll() is None:
                    proc.kill()
                try:
                    proc.communicate(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.communicate()
                if child_group is None and pidfile.exists():
                    child_group = json.loads(pidfile.read_text()).get("pgid")
                if child_group is not None:
                    self.kill_group(child_group)

    def test_mixed_tool_error_preserves_text_media_reference_and_structured_data(self):
        with tempfile.TemporaryDirectory(prefix="mcp-protocol-") as tmp:
            env = self.env.copy()
            env["TMPDIR"] = tmp
            proc = self.run_m8("mcp", "tool-call", "echo", "--argument", "message", '"hello"',
                               "--", *self.direct_fixture(), env=env)
            self.assertNotEqual(proc.returncode, 0)
            output = proc.stdout.decode(errors="replace")
            self.assertIn("tool says no: hello", output)
            self.assertIn("file:///fixture/item", output)
            self.assertIn('"echoed"', output)
            self.assertIn("no_entry_sign", output)
            self.assertNotIn(":ok:", output)
            media = list(pathlib.Path(tmp).glob("mcp-*.png"))
            self.assertEqual(len(media), 1)
            self.assertEqual(media[0].read_bytes(), bytes((0, 1, 2, 3)))

    def test_faithful_schema_expansion_and_lossless_nested_fallback(self):
        generated = self.run_m8("mcp", "tool-details", "--m8", "--", *self.direct_fixture("schema"))
        self.assertEqual(generated.returncode, 0, generated.stderr.decode())
        output = generated.stdout.decode()
        self.assertIn("* `text` **string**", output)
        self.assertIn("Words", output)
        self.assertIn("* `count` **integer,minimum:1**", output)
        self.assertIn("* `choice?` **string,enum:", output)
        self.assertIn("* `tags?` **string[]", output)
        self.assertIn("{{|--arguments}}", output)
        self.assertIn("Nested constraints", output)
        self.assertIn("* `arguments` **object**", output)
        self.assertIn('"config":{"type":"object","properties":{"enabled":{"type":"boolean"}}}', output)
        self.assertNotIn("* `config`", output)

        selected = self.run_m8("mcp", "tool-details", "faithful", "--m8", "--",
                               *self.direct_fixture("schema"))
        self.assertEqual(selected.returncode, 0, selected.stderr.decode())
        line = next(line.strip().removeprefix("> ") for line in selected.stdout.decode().splitlines()
                    if "`m8` `call` `--no-wrap`" in line)
        words = re.findall(r"`([^`]*)`", line)
        self.assertEqual(words[6], "faithful")
        words[7:8] = ["--arguments", json.dumps({"text": "hello", "count": 2,
                                                  "choice": "blue", "tags": ["a", "b"]})]
        with tempfile.TemporaryDirectory(prefix="mcp-schema-") as tmp:
            env = self.env.copy()
            env["TMPDIR"] = tmp
            called = subprocess.run([self.call_bin, *words[1:]], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                    env=env, timeout=15)
        self.assertEqual(called.returncode, 1, called.stderr.decode())
        self.assertIn(b'"text":"hello"', called.stdout)
        self.assertIn(b'"count":2', called.stdout)
        self.assertIn(b'"tags":["a","b"]', called.stdout)

    def test_generated_definition_executes_through_call_no_wrap(self):
        with tempfile.TemporaryDirectory(prefix="mcp-generated-") as tmp:
            env = self.env.copy()
            env["TMPDIR"] = tmp
            generated = self.run_m8("mcp", "tool-details", "--m8", "--", *self.direct_fixture(), env=env)
            self.assertEqual(generated.returncode, 0, generated.stderr.decode())
            lines = generated.stdout.decode().splitlines()
            command_line = next(line.strip().removeprefix("> ") for line in lines if "`m8` `call` `--no-wrap`" in line)
            words = re.findall(r"`([^`]*)`", command_line)
            self.assertEqual(words[:7], ["m8", "call", "--no-wrap", "m8", "mcp", "tool-call", "echo"])
            self.assertEqual(words[7], "{{|--arguments}}")
            words[7:8] = ["--arguments", json.dumps({"message": "generated"})]
            called = subprocess.run([self.call_bin, *words[1:]], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                    env=env, timeout=15)
            self.assertEqual(called.returncode, 1, called.stderr.decode())
            output = called.stdout.decode(errors="replace")
            self.assertIn("tool says no: generated", output)
            self.assertIn("no_entry_sign", output)
            self.assertNotIn(":ok:", output)
            self.assertEqual(len(list(pathlib.Path(tmp).glob("mcp-*.png"))), 1)


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "fixture":
        fixture()
    else:
        if len(sys.argv) < 2:
            raise SystemExit("usage: mcp_protocol.py /absolute/path/to/m8")
        M8 = os.path.abspath(sys.argv[1])
        sys.argv = [sys.argv[0], *sys.argv[2:]]
        unittest.main(verbosity=2)
