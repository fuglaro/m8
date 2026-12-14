#!/usr/bin/env python3
"""End-to-end tests for the registered `m8 service` command.

Run `zig build` first, then `python3 src/command/service/integration_test.py`.
The fixture is itself an ordinary service command and follows the stdin-path
contract, so these tests exercise the real launcher, socket, relay, and CLI.
"""
import errno
import contextlib
import json
import os
import pathlib
import socket
import stat
import signal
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
    marker = os.environ.get("M8_FIXTURE_START_MARKER")
    if marker:
        fd = os.open(marker, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        os.write(fd, b"start\n")
        os.close(fd)
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    listener.bind(path)
    os.chmod(path, 0o600)
    listener.listen(16)
    if marker:
        open(marker + ".ready", "w").close()
    def stop(_signum, _frame):
        raise KeyboardInterrupt
    import signal
    signal.signal(signal.SIGINT, stop)
    signal.signal(signal.SIGTERM, stop)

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
        # Keep ordinary service endpoints directly under the harness temp root:
        # nested mob layouts can exceed sockaddr_un limits when TMPDIR is long.
        self.mob = self.root
        self.mob.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.mob_chats = self.root / "data/m8st8/user/mobs/demo/.chats"
        self.mob_chats.mkdir(parents=True, mode=0o700)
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
        probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            probe.bind(str(self.root / "bind-probe"))
            self.socket_available = True
        except OSError as exc:
            unavailable = {errno.EPERM, errno.EACCES, errno.EAFNOSUPPORT,
                           errno.EPROTONOSUPPORT, errno.ENOSYS, errno.EOPNOTSUPP}
            if exc.errno not in unavailable:
                self.fail(f"short Unix socket bind failed unexpectedly: {exc}")
            self.socket_available = False
            self.socket_error = exc
        finally:
            probe.close()
            try:
                (self.root / "bind-probe").unlink()
            except FileNotFoundError:
                pass

    def require_socket_bind(self):
        if not self.socket_available:
            self.skipTest(f"runner forbids Unix socket binding: {self.socket_error}")

    def tearDown(self):
        # Ensure a failing assertion cannot leave a fixture process behind.
        if (self.mob / ".services").exists():
            self.call("service", "stop", check=False)
            for _ in range(150):
                live_endpoints = [path for path in (self.mob / ".services").glob("*/*")
                                  if stat.S_ISSOCK(path.lstat().st_mode)]
                if not live_endpoints:
                    break
                time.sleep(0.02)
        self.temp.cleanup()

    def call(self, *args, input_bytes=b"", check=True):
        result = subprocess.run([str(M8), *args], input=input_bytes,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                env=self.env, cwd=self.root, timeout=30, check=False)
        if check and result.returncode != 0:
            self.fail(f"{args!r} failed ({result.returncode}): {result.stderr!r}")
        return result

    def test_configured_launch_duplex_and_lifecycle(self):
        self.require_socket_bind()
        # Some CI/sandbox profiles prohibit bind(AF_UNIX) entirely. Do not
        # report a product failure when the OS refuses the fixture itself.
        probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        probe_path = str(self.root / "probe")
        try:
            probe.bind(probe_path)
        except OSError as exc:
            if exc.errno in (errno.EPERM, errno.EACCES, errno.EAFNOSUPPORT,
                             errno.EPROTONOSUPPORT, errno.ENOSYS):
                self.skipTest(f"runner forbids Unix socket binding: {exc}")
            self.fail(f"short Unix socket bind failed unexpectedly: {exc}")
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

        stopped = self.call("service", "stop", "fixture", "0")
        self.assertEqual(stopped.returncode, 0, stopped.stderr)
        for _ in range(150):
            if not self.endpoint.exists():
                break
            time.sleep(0.02)
        self.assertFalse(self.endpoint.exists(), "service did not clean up its socket after SIGINT")

    @staticmethod
    def pid_is_live(pid):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        except PermissionError:
            return True
        # kill(pid, 0) sees zombies as present on POSIX. Treat a zombie as dead
        # for leak assertions because it cannot execute or retain resources.
        try:
            state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)],
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                   timeout=5, check=False).stdout.strip()
            if state.startswith(b"Z"):
                return False
        except (OSError, subprocess.TimeoutExpired):
            pass
        return True

    def wait_pid_gone(self, pid, timeout=5):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if not self.pid_is_live(pid):
                return
            time.sleep(0.05)
        self.fail(f"process {pid} remained after cancellation")

    def test_interrupting_startup_cleans_service_process_group(self):
        marker = self.root / "processes.json"
        script = ("import json,os,subprocess,sys,time; "
                  "child=subprocess.Popen([sys.executable,'-c','import time; time.sleep(60)']); "
                  "open(os.environ['M8_MARKER'],'w').write(json.dumps([os.getpid(),child.pid])); "
                  "sys.stdin.readline(); time.sleep(60)")
        self.set_service_config([sys.executable, "-c", script],
                                {"M8_MARKER": str(marker)})
        connector = subprocess.Popen([str(M8), "service", "connect", "fixture", "0"],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=self.env, cwd=self.root,
                                     start_new_session=True)
        assert connector.stdin is not None
        connector.stdin.close()
        connector.stdin = None
        try:
            deadline = time.monotonic() + 10
            while not marker.exists() and time.monotonic() < deadline:
                if connector.poll() is not None:
                    break
                time.sleep(0.02)
            self.assertTrue(marker.exists(), "startup child did not launch")
            pids = json.loads(marker.read_text())
            os.kill(connector.pid, signal.SIGINT)
            connector.communicate(timeout=15)
            for pid in pids:
                self.wait_pid_gone(pid)
        finally:
            if connector.poll() is None:
                os.killpg(connector.pid, signal.SIGKILL)
                connector.communicate(timeout=10)

    def test_interrupting_send_forwards_to_separate_child_group(self):
        marker = self.root / "send-pid"
        code = ("import os,signal,sys,time; "
                "signal.signal(signal.SIGINT, lambda *_: sys.exit(42)); "
                "open(sys.argv[1],'w').write(str(os.getpid())); time.sleep(60)")
        sender = subprocess.Popen([str(M8), "service", "send", "--", sys.executable,
                                   "-c", code, str(marker)], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  env=self.env, cwd=self.root, start_new_session=True)
        assert sender.stdin is not None
        sender.stdin.close()
        sender.stdin = None
        try:
            deadline = time.monotonic() + 10
            while not marker.exists() and time.monotonic() < deadline:
                if sender.poll() is not None:
                    break
                time.sleep(0.02)
            self.assertTrue(marker.exists(), "send child did not launch")
            pid = int(marker.read_text())
            os.killpg(sender.pid, signal.SIGINT)
            sender.communicate(timeout=15)
            self.assertNotEqual(sender.returncode, 0)
            self.wait_pid_gone(pid)
        finally:
            if sender.poll() is None:
                os.killpg(sender.pid, signal.SIGKILL)
                sender.communicate(timeout=10)

    def set_service_config(self, command, environment=None):
        data = {"fixture": {"command": command,
                             "environment": environment or {}}}
        (self.config / "services.json").write_text(json.dumps(data))

    def test_config_layers_merge_named_services_and_preserve_empty_argv(self):
        project = self.root / ".m8st8"
        project_core = project / "core"
        project_core.mkdir(parents=True)
        marker = self.root / "layer-result.json"
        script = ("import json,os,sys; path=sys.stdin.readline().strip(); "
                  "open(os.environ['M8_LAYER_MARKER'],'w').write(json.dumps("
                  "{'value':os.environ.get('LAYER_VALUE'), 'path':path, "
                  "'arg':sys.argv[1]}))")
        (project_core / "services.json").write_text(json.dumps({
            "fixture": {"command": [sys.executable, "-c", script, ""],
                        "environment": {"LAYER_VALUE": "project", "M8_LAYER_MARKER": str(marker)}}
        }))
        (self.config / "services.json").write_text(json.dumps({
            "fixture": {"command": [sys.executable, "-c", "raise SystemExit(9)"]},
            "farther": {"command": [sys.executable, "-c", "pass"]}
        }))
        user_root = self.home / ".config/m8st8"
        self.env.update({
            "M8_ST8_DIRS": f"{project}:{user_root}",
            "M8_ST8_USER_ROOT": str(user_root),
            "M8_ST8_DATA_ROOT": str(self.root / "data"),
            "M8_CALL_ID": "integration-child",
        })
        listed = self.call("service", "list")
        self.assertEqual(listed.stdout, b"farther\nfixture\n")
        started = self.call("service", "connect", "fixture", "0", check=False)
        self.assertNotEqual(started.returncode, 0)
        self.assertEqual(started.stdout, b"")
        self.assertIn(b"service", started.stderr.lower())
        record = json.loads(marker.read_text())
        self.assertEqual(record["value"], "project")
        self.assertEqual(record["path"], str(self.endpoint))
        self.assertEqual(record["arg"], "")

    def test_config_environment_and_socket_path_reach_child_without_stdout_pollution(self):
        marker = self.root / "launch.json"
        code = ("import json,os,sys; path=sys.stdin.readline().strip(); "
                "open(os.environ['M8_MARKER'],'w').write(json.dumps("
                "{'value':os.environ.get('LAYER_VALUE'), 'socket':path, "
                "'socket_env':os.environ.get('M8_SERVICE_SOCKET')})); "
                "print('child-stdout'); print('child-stderr',file=sys.stderr)")
        self.set_service_config([sys.executable, "-c", code],
                                {"LAYER_VALUE": "from-config", "M8_MARKER": str(marker)})
        self.env["LAYER_VALUE"] = "from-caller"
        result = self.call("service", "connect", "fixture", "0", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"")
        self.assertIn(b"service", result.stderr.lower())
        record = json.loads(marker.read_text())
        self.assertEqual(record["value"], "from-config")
        self.assertEqual(record["socket"], str(self.endpoint))
        self.assertEqual(record["socket_env"], str(self.endpoint))
        self.assertNotIn(b"child-stdout", result.stderr)
        self.assertNotIn(b"child-stderr", result.stderr)

    def test_explicit_launch_override_retains_configured_environment(self):
        marker = self.root / "override.json"
        self.set_service_config([sys.executable, "-c", "raise SystemExit(1)"],
                                {"LAYER_VALUE": "configured", "M8_MARKER": str(marker)})
        override = ("import json,os,sys; path=sys.stdin.readline().strip(); "
                    "open(os.environ['M8_MARKER'],'w').write(json.dumps("
                    "{'value':os.environ.get('LAYER_VALUE'), 'socket':path}))")
        result = self.call("service", "connect", "fixture", "0", "--", sys.executable,
                           "-c", override, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"")
        record = json.loads(marker.read_text())
        self.assertEqual(record["value"], "configured")
        self.assertEqual(record["socket"], str(self.endpoint))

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

    def test_literal_separator_request_remains_a_value(self):
        code = "import sys; sys.stdout.buffer.write(sys.stdin.buffer.read())"
        result = self.call("service", "send", "--", "--", sys.executable, "-c", code)
        self.assertEqual(result.stdout, b"--")

    def test_send_propagates_nonzero_and_signalled_status(self):
        failed = self.call("service", "send", "payload" * 20000, "--", sys.executable,
                           "-c", "import sys; sys.exit(23)", check=False)
        self.assertEqual(failed.returncode, 23)
        signalled = self.call("service", "send", "--", sys.executable, "-c",
                              "import os,signal; os.kill(os.getpid(), signal.SIGTERM)",
                              check=False)
        self.assertEqual(signalled.returncode, 128 + signal.SIGTERM)

    def test_send_drains_large_stdout_and_stderr_concurrently(self):
        size = 1024 * 1024
        code = ("import os,threading; n=" + str(size) + "; "
                "a=threading.Thread(target=lambda: os.write(1,b'O'*n)); "
                "b=threading.Thread(target=lambda: os.write(2,b'E'*n)); "
                "a.start(); b.start(); a.join(); b.join()")
        result = self.call("service", "send", "--", sys.executable, "-c", code)
        self.assertEqual(result.stdout, b"O" * size)
        self.assertEqual(result.stderr, b"E" * size)

    def test_send_broken_output_pipe_does_not_leak_child(self):
        marker = self.root / "send-child.pid"
        code = ("import os,sys,time; open(sys.argv[1],'w').write(str(os.getpid())); "
                "sys.stdout.write('x'*(16*1024*1024)); sys.stdout.flush(); time.sleep(30)")
        child = subprocess.Popen([str(M8), "service", "send", "--", sys.executable,
                                  "-c", code, str(marker)], stdin=subprocess.PIPE,
                                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                 env=self.env, cwd=self.root, start_new_session=True)
        assert child.stdin is not None
        child.stdin.close()
        child.stdin = None
        try:
            deadline = time.monotonic() + 10
            while not marker.exists() and time.monotonic() < deadline:
                if child.poll() is not None:
                    break
                time.sleep(0.02)
            self.assertTrue(marker.exists(), "send child did not launch")
            pid = int(marker.read_text())
            self.assertIsNotNone(child.stdout)
            child.stdout.close()
            child.wait(timeout=15)
            self.assertNotEqual(child.returncode, 0)
            self.wait_pid_gone(pid)
        finally:
            if child.poll() is None:
                os.killpg(child.pid, 9)
                child.wait(timeout=10)
            if child.stdout and not child.stdout.closed:
                child.stdout.close()

    def test_send_keeps_writing_explicit_request_after_child_closes_stdout(self):
        marker = self.root / "received"
        request = b"explicit-full-request" * 8192
        code = ("import os,sys; os.close(1); data=sys.stdin.buffer.read(); "
                "open(sys.argv[1],'wb').write(data)")
        result = self.call("service", "send", request.decode("latin1"), "--",
                           sys.executable, "-c", code, str(marker))
        self.assertEqual(result.stdout, b"")
        self.assertEqual(marker.read_bytes(), request)

    def test_services_root_symlink_is_rejected_without_touching_target(self):
        target = self.root / "outside"
        target.mkdir(mode=0o755)
        os.chmod(target, 0o755)
        (self.root / ".services").symlink_to(target, target_is_directory=True)
        result = self.call("service", "connect", "fixture", "0", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(stat.S_IMODE(target.stat().st_mode), 0o755)
        self.assertEqual(list(target.iterdir()), [])

    def test_endpoint_symlink_is_rejected_without_connecting_to_target(self):
        self.require_socket_bind()
        target = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        target_path = self.root / "victim.sock"
        target.bind(str(target_path))
        target.listen(1)
        target.settimeout(0.1)
        endpoint_dir = self.endpoint.parent
        endpoint_dir.mkdir(parents=True, mode=0o700)
        self.endpoint.symlink_to(target_path)
        try:
            result = self.call("service", "connect", "fixture", "0", check=False)
            self.assertNotEqual(result.returncode, 0)
            with self.assertRaises(socket.timeout):
                target.accept()
            self.assertTrue(self.endpoint.is_symlink())
        finally:
            target.close()

    def test_starting_named_instance_can_coexist_with_zero(self):
        self.require_socket_bind()
        for instance in ("0", "0.starting"):
            result = self.call("service", "connect", "fixture", instance,
                               input_bytes=b"coexist")
            self.assertEqual(result.stdout, RESPONSE + TRAILER)
        self.assertTrue((self.mob / ".services/fixture/0").exists())
        self.assertTrue((self.mob / ".services/fixture/0.starting").exists())

    def test_symlink_service_directory_is_rejected_without_chmod_target(self):
        target = self.root / "target"
        target.mkdir(mode=0o755)
        os.chmod(target, 0o755)
        services = self.root / ".services"
        services.mkdir(mode=0o700)
        (services / "fixture").symlink_to(target, target_is_directory=True)
        result = self.call("service", "connect", "fixture", "0", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(stat.S_IMODE(target.stat().st_mode), 0o755)

    def test_invalid_components_are_rejected_without_touching_filesystem(self):
        result = self.call("service", "connect", "../escape", "0", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "escape").exists())
        for bad in ("", ".", "a/b", "a\\\\b", "-starting"):
            result = self.call("service", "connect", bad, "0", check=False)
            self.assertNotEqual(result.returncode, 0, bad)

    def test_overlong_socket_path_is_reported(self):
        # Deliberately use an absolute mob path whose final endpoint exceeds
        # sockaddr_un capacity, independent of the host temp path length.
        long_mob = self.root / ("x" * 140)
        env = self.env.copy()
        env["M8_MOB_DIR"] = str(long_mob)
        result = subprocess.run([str(M8), "service", "connect", "fixture", "0"],
                                input=b"", stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=env, cwd=self.root, timeout=30)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"socket", result.stderr.lower())

    def test_live_service_is_reused_instead_of_running_override(self):
        self.require_socket_bind()
        first = self.call("service", "connect", "fixture", "0", input_bytes=b"first")
        self.assertEqual(first.stdout, RESPONSE + TRAILER)
        marker = self.root / "override-ran"
        result = self.call("service", "connect", "fixture", "0", "--", sys.executable,
                           "-c", "import pathlib,sys; pathlib.Path(sys.argv[1]).write_text('ran')",
                           str(marker), input_bytes=b"reuse")
        self.assertEqual(result.stdout, RESPONSE + TRAILER)
        self.assertFalse(marker.exists(), "override launched despite a live endpoint")

    def test_stop_selects_name_and_instance_without_stopping_other_services(self):
        self.require_socket_bind()
        configured = json.loads((self.config / "services.json").read_text())
        configured["other"] = dict(configured["fixture"])
        (self.config / "services.json").write_text(json.dumps(configured))
        endpoints = [self.mob / ".services/fixture/0",
                     self.mob / ".services/fixture/1",
                     self.mob / ".services/other/0"]
        for name, instance in (("fixture", "0"), ("fixture", "1"), ("other", "0")):
            result = self.call("service", "connect", name, instance, input_bytes=b"launch")
            self.assertEqual(result.stdout, RESPONSE + TRAILER)
        stopped = self.call("service", "stop", "fixture", "0")
        self.assertEqual(stopped.returncode, 0, stopped.stderr)
        for _ in range(100):
            if not endpoints[0].exists():
                break
            time.sleep(0.03)
        self.assertFalse(endpoints[0].exists())
        for name, instance in (("fixture", "1"), ("other", "0")):
            result = self.call("service", "connect", name, instance, input_bytes=b"still-live")
            self.assertEqual(result.stdout, RESPONSE + TRAILER)
        self.call("service", "stop", "fixture", "1")
        self.call("service", "stop", "other", "0")

    def test_stop_mob_selection_targets_resolved_mob_not_current_mob(self):
        self.require_socket_bind()
        # Use a project layer so its state stays beside the short temp root,
        # rather than a long XDG/user path that can exceed sockaddr_un limits.
        project_core = self.root / "core"
        project_core.mkdir()
        entries = json.loads((self.config / "services.json").read_text())
        entries["f"] = dict(entries["fixture"])
        (project_core / "services.json").write_text(json.dumps(entries))
        self.env.update({"M8_ST8_DIRS": str(self.root),
                         "M8_CALL_ID": "service-integration"})
        mob_state = self.root / "mobs/d/.chats"
        mob_state.mkdir(parents=True, mode=0o700)
        current = self.call("service", "connect", "fixture", "0", input_bytes=b"current")
        self.assertEqual(current.stdout, RESPONSE + TRAILER)
        original = self.env["M8_MOB_DIR"]
        self.env["M8_MOB_DIR"] = str(mob_state)
        endpoint = mob_state / ".services/f/0"
        try:
            result = self.call("service", "connect", "f", "0", input_bytes=b"mob")
            self.assertEqual(result.stdout, RESPONSE + TRAILER)
            self.env["M8_MOB_DIR"] = original
            stopped = self.call("service", "stop", "--mob", "d", "f", "0")
            self.assertEqual(stopped.returncode, 0, stopped.stderr)
            for _ in range(150):
                if not endpoint.exists():
                    break
                time.sleep(0.02)
            self.assertFalse(endpoint.exists(), "--mob failed to stop resolved mob service")
            still_live = self.call("service", "connect", "fixture", "0", input_bytes=b"current")
            self.assertEqual(still_live.stdout, RESPONSE + TRAILER)
        finally:
            self.env["M8_MOB_DIR"] = original
            if endpoint.exists():
                stop_env = self.env.copy()
                stop_env["M8_MOB_DIR"] = str(mob_state)
                subprocess.run([str(M8), "service", "stop"], env=stop_env,
                               cwd=self.root, stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL, timeout=10, check=False)

    def test_stale_socket_can_be_recovered(self):
        self.require_socket_bind()
        service_dir = self.endpoint.parent
        service_dir.mkdir(parents=True, mode=0o700)
        stale = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        stale.bind(str(self.endpoint))
        stale.close()
        result = self.call("service", "connect", "fixture", "0", input_bytes=b"recover")
        self.assertEqual(result.stdout, RESPONSE + TRAILER)

    def test_concurrent_lock_creation_survives_failed_launches(self):
        # No listener is needed: concurrent first opens exercise startup lock
        # creation even where the sandbox forbids Unix socket binds.
        for round_number in range(4):
            children = [subprocess.Popen(
                [str(M8), "service", "connect", "lock-race", str(round_number), "--", "/bin/false"],
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                env=self.env, cwd=self.root) for _ in range(8)]
            try:
                for child in children:
                    _, err = child.communicate(timeout=20)
                    self.assertNotEqual(child.returncode, 0)
                    self.assertIn(b"launch failed or service exited", err)
                    self.assertNotIn(b"ServiceLockFailed", err)
            finally:
                for child in children:
                    if child.poll() is None:
                        child.kill()
                    child.communicate()

    def test_concurrent_first_connectors_have_one_startup_owner(self):
        self.require_socket_bind()
        marker = self.root / "starts"
        self.env["M8_FIXTURE_START_MARKER"] = str(marker)
        with contextlib.ExitStack() as files:
            # The fixture accepts sequentially. Drain every caller immediately
            # into a file, rather than blocking on one communicate() while the
            # fixture is backpressured by a different caller's unread stdout.
            outputs = [files.enter_context(open(self.root / f"reply-{i}", "w+b"))
                       for i in range(6)]
            children = [subprocess.Popen([str(M8), "service", "connect", "fixture", "0"],
                                         stdin=subprocess.PIPE, stdout=output,
                                         stderr=subprocess.PIPE, env=self.env, cwd=self.root)
                        for output in outputs]
            try:
                for child in children:
                    child.stdin.write(b"parallel")
                    child.stdin.close()
                    child.stdin = None
                for child, output in zip(children, outputs):
                    _, err = child.communicate(timeout=45)
                    self.assertEqual(child.returncode, 0, err)
                    output.seek(0)
                    self.assertEqual(output.read(), RESPONSE + TRAILER)
                self.assertEqual(marker.read_text().splitlines(), ["start"])
            finally:
                for child in children:
                    if child.poll() is None:
                        child.kill()
                    child.communicate()

    def test_startup_timeout_cleans_service_process_group(self):
        marker = self.root / "timeout-pids.json"
        script = ("import json,os,subprocess,sys,time; "
                  "child=subprocess.Popen([sys.executable,'-c','import time; time.sleep(60)']); "
                  "open(os.environ['M8_MARKER'],'w').write(json.dumps([os.getpid(),child.pid])); "
                  "time.sleep(60)")
        self.set_service_config([sys.executable, "-c", script], {"M8_MARKER": str(marker)})
        began = time.monotonic()
        result = self.call("service", "connect", "fixture", "0", check=False)
        elapsed = time.monotonic() - began
        self.assertNotEqual(result.returncode, 0)
        self.assertGreaterEqual(elapsed, 4.0)
        self.assertLess(elapsed, 9.0)
        for pid in json.loads(marker.read_text()):
            self.wait_pid_gone(pid)

    def test_connector_sigkill_closes_control_pipe_and_cleans_service_group(self):
        marker = self.root / "sigkill-pids.json"
        script = ("import json,os,subprocess,sys,time; "
                  "child=subprocess.Popen([sys.executable,'-c','import time; time.sleep(60)']); "
                  "open(os.environ['M8_MARKER'],'w').write(json.dumps([os.getpid(),child.pid])); "
                  "time.sleep(60)")
        self.set_service_config([sys.executable, "-c", script], {"M8_MARKER": str(marker)})
        connector = subprocess.Popen([str(M8), "service", "connect", "fixture", "0"],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=self.env, cwd=self.root,
                                     start_new_session=True)
        assert connector.stdin is not None
        connector.stdin.close()
        connector.stdin = None
        try:
            deadline = time.monotonic() + 10
            while not marker.exists() and time.monotonic() < deadline:
                if connector.poll() is not None:
                    break
                time.sleep(0.02)
            self.assertTrue(marker.exists(), "startup child did not launch")
            pids = json.loads(marker.read_text())
            os.kill(connector.pid, signal.SIGKILL)
            connector.communicate(timeout=10)
            for pid in pids:
                self.wait_pid_gone(pid, timeout=10)
        finally:
            if connector.poll() is None:
                os.killpg(connector.pid, signal.SIGKILL)
                connector.communicate(timeout=10)

    def test_failed_startup_can_be_retried(self):
        self.require_socket_bind()
        config = json.loads((self.config / "services.json").read_text())
        config["fixture"]["command"] = [sys.executable, "-c", "raise SystemExit(7)"]
        (self.config / "services.json").write_text(json.dumps(config))
        began = time.monotonic()
        failed = self.call("service", "connect", "fixture", "0", check=False)
        self.assertLess(time.monotonic() - began, 2.5, "exited launcher was not detected promptly")
        self.assertNotEqual(failed.returncode, 0)
        config["fixture"]["command"] = [sys.executable, str(pathlib.Path(__file__).resolve()), "--serve"]
        (self.config / "services.json").write_text(json.dumps(config))
        recovered = self.call("service", "connect", "fixture", "0", input_bytes=b"retry")
        self.assertEqual(recovered.stdout, RESPONSE + TRAILER)



if __name__ == "__main__" and len(sys.argv) > 1 and sys.argv[1] == "--serve":
    fixture_main()
elif __name__ == "__main__":
    unittest.main()
