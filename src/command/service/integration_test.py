#!/usr/bin/env python3
"""End-to-end tests for the registered `m8 service` command.

Run `zig build` first, then `python3 src/command/service/integration_test.py`.
The fixture is itself an ordinary service command and follows the stdin-path
contract, so these tests exercise the real launcher, socket, relay, and CLI.
"""
import json
import os
import pathlib
import socket
import stat
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[3]
M8 = pathlib.Path(os.environ.get("M8_SERVICE_TEST_BINARY", ROOT / "zig-out/bin/m8"))
RESPONSE = b"Z" * (2 * 1024 * 1024)
TRAILER = b"response-after-write-eof"


def fixture_main():
    path = sys.stdin.buffer.readline().rstrip(b"\r\n").decode()
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    listener.bind(path)
    os.chmod(path, 0o600)
    listener.listen(16)
    try:
        while True:
            client, _ = listener.accept()
            with client:
                try:
                    # Deliberately produce more than a socket buffer before
                    # consuming the request. The connector must keep both
                    # directions moving instead of write-then-read deadlock.
                    for at in range(0, len(RESPONSE), 65536):
                        client.sendall(RESPONSE[at:at + 65536])
                    while client.recv(65536):
                        pass
                    # A response after request EOF proves the connector only
                    # half-closes and keeps reading the service response.
                    client.sendall(TRAILER)
                except (BrokenPipeError, ConnectionResetError):
                    # Peer-identity probes connect and close without a request.
                    pass
    except KeyboardInterrupt:
        pass
    finally:
        listener.close()
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass


class ServiceCliIntegration(unittest.TestCase):
    def setUp(self):
        if not M8.is_file():
            self.fail(f"m8 executable not found: {M8}; run `zig build` first")
        self.temp = tempfile.TemporaryDirectory(prefix="svc-", dir=os.environ.get("TMPDIR"))
        self.root = pathlib.Path(self.temp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.config = self.home / ".config/m8st8/core"
        self.config.mkdir(parents=True)
        self.mob = self.root / "data/m8st8/user/mobs/demo/.chats"
        self.mob.mkdir(parents=True, mode=0o700)
        (self.home / ".config/m8st8/mobs/demo").mkdir(parents=True)
        (self.config / "services.json").write_text(json.dumps({
            "fixture": {
                "command": [sys.executable, str(pathlib.Path(__file__).resolve()), "--serve"],
                "environment": {"M8_SERVICE_FIXTURE": "configured"},
            }
        }))
        self.env = os.environ.copy()
        # The harness' own M8_ST8_DIRS/M8_CALL_ID context must not leak into
        # this independent CLI process or mask the temporary config layer.
        for key in ("M8_ST8_DIRS", "M8_ST8_USER_ROOT", "M8_ST8_DATA_ROOT",
                    "M8_CALL_ID", "M8_CHAT", "M8_MOB_ST8_DIR"):
            self.env.pop(key, None)
        self.env.update({
            "HOME": str(self.home),
            "XDG_CONFIG_HOME": str(self.home / ".config"),
            "XDG_DATA_HOME": str(self.root / "data"),
            "M8_MOB_DIR": str(self.mob),
        })
        self.endpoint = self.mob / ".services/fixture/0"

    def tearDown(self):
        # Ensure a failing assertion cannot leave a fixture process behind.
        if self.endpoint.exists():
            self.call("service", "stop", "fixture", "0", check=False)
            for _ in range(100):
                if not self.endpoint.exists():
                    break
                time.sleep(0.02)
        self.temp.cleanup()

    def call(self, *args, input_bytes=b"", check=True):
        result = subprocess.run([str(M8), *args], input=input_bytes,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                env=self.env, timeout=30, check=False)
        if check and result.returncode != 0:
            self.fail(f"{args!r} failed ({result.returncode}): {result.stderr!r}")
        return result

    def test_configured_launch_duplex_and_lifecycle(self):
        # Some CI/sandbox profiles prohibit bind(AF_UNIX) entirely. Do not
        # report a product failure when the OS refuses the fixture itself.
        probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        probe_path = str(self.root / "probe")
        path_limit = 104 if sys.platform == "darwin" else 108
        if len(str(self.endpoint)) >= path_limit:
            self.skipTest("temporary directory makes the Unix socket path too long")
        try:
            probe.bind(probe_path)
        except PermissionError as exc:
            self.skipTest(f"runner disallows Unix socket bind: {exc}")
        finally:
            probe.close()
            try:
                os.unlink(probe_path)
            except FileNotFoundError:
                pass

        configured = self.call("service", "list")
        self.assertEqual(configured.stdout, b"fixture\n")

        request = bytes(range(256)) * 8192  # binary, large enough to backpressure
        first = self.call("service", "connect", "fixture", "0", input_bytes=request)
        self.assertEqual(first.stdout, RESPONSE + TRAILER)
        self.assertTrue(self.endpoint.exists())
        self.assertEqual(stat.S_IMODE(self.endpoint.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(self.endpoint.parent.stat().st_mode), 0o700)

        # No command override: the configured process stays alive for callers.
        second = self.call("service", "connect", "fixture", "0", input_bytes=b"later")
        self.assertEqual(second.stdout, RESPONSE + TRAILER)

        active = self.call("service", "list", "--active")
        self.assertEqual(active.stdout, b"fixture 0\n")

        stopped = self.call("service", "stop", "--mob", "demo", "fixture", "0")
        self.assertEqual(stopped.returncode, 0, stopped.stderr)
        for _ in range(150):
            if not self.endpoint.exists():
                break
            time.sleep(0.02)
        self.assertFalse(self.endpoint.exists(), "service did not clean up its socket after SIGINT")

    def test_send_omitted_request_streams_stdin_and_drains_output(self):
        request = b"streamed request\x00" * 131072
        code = ("import sys; out=sys.stdout.buffer; inp=sys.stdin.buffer; "
                "out.write(b'Z' * (2*1024*1024)); out.flush(); "
                "data=inp.read(); out.write(str(len(data)).encode())")
        result = self.call("service", "send", "--", sys.executable, "-c", code,
                           input_bytes=request)
        self.assertEqual(result.stdout, b"Z" * (2 * 1024 * 1024) + str(len(request)).encode())

    def test_send_explicit_request_drains_before_child_reads(self):
        request = b"binary request\n" * 5000
        code = ("import sys; out=sys.stdout.buffer; inp=sys.stdin.buffer; "
                "out.write(b'Y' * (2*1024*1024)); out.flush(); "
                "data=inp.read(); out.write(data)")
        result = self.call("service", "send", request.decode("latin1"), "--",
                           sys.executable, "-c", code)
        self.assertEqual(result.stdout, b"Y" * (2 * 1024 * 1024) + request)

    def test_empty_argv_request_is_not_treated_as_missing(self):
        code = "import sys; sys.stdout.buffer.write(b'received:' + sys.stdin.buffer.read())"
        result = self.call("service", "send", "", "--", sys.executable, "-c", code)
        self.assertEqual(result.stdout, b"received:")

    def test_invalid_components_are_rejected_without_touching_filesystem(self):
        result = self.call("service", "connect", "../escape", "0", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "escape").exists())


if __name__ == "__main__" and len(sys.argv) > 1 and sys.argv[1] == "--serve":
    fixture_main()
elif __name__ == "__main__":
    unittest.main()
