#!/usr/bin/env python3
"""User-run socket composition checks; the probe is not a production backend."""
import os
import pathlib
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: socket_io_probe.py /absolute/path/socket-io-probe")
    binary = os.path.abspath(sys.argv[1])
    with tempfile.TemporaryDirectory(prefix="si-") as directory:
        path = str(pathlib.Path(directory) / "socket")
        proc = subprocess.Popen([binary, path], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        events = []
        pending = b""

        def wait_event(name, timeout=4):
            nonlocal pending
            deadline = time.monotonic() + timeout
            while name not in events:
                remaining = deadline - time.monotonic()
                assert remaining > 0, (name, events)
                assert select.select([proc.stdout], [], [], remaining)[0], (name, events)
                chunk = os.read(proc.stdout.fileno(), 4096)
                assert chunk, (name, events, proc.poll())
                pending += chunk
                while b"\n" in pending:
                    line, pending = pending.split(b"\n", 1)
                    events.append(line.decode())

        def connect(kind):
            peer = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            peer.settimeout(4)
            peer.connect(path)
            peer.sendall(kind)
            peer.shutdown(socket.SHUT_WR)
            return peer

        def receive(peer):
            chunks = []
            while True:
                chunk = peer.recv(65536)
                if not chunk:
                    return b"".join(chunks)
                chunks.append(chunk)

        try:
            wait_event("ready")
            with connect(b"s") as slow:
                # Fill the slow response's socket while a separate client finishes.
                time.sleep(0.1)
                with connect(b"f") as fast:
                    assert receive(fast) == b"ok\n"
                wait_event("fast-complete")
                assert "slow-complete" not in events, events
                assert receive(slow) == b"s" * (4 * 1024 * 1024)
            wait_event("slow-complete")

            abandoned = connect(b"c")
            try:
                # Write-half EOF must not itself end or cancel this pending call.
                assert not select.select([abandoned], [], [], 0.1)[0]
            finally:
                abandoned.close()
            wait_event("cancelled")

            reset = connect(b"r")
            wait_event("reset-armed")
            reset.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            reset.close()
            wait_event("reset-closed")
            # The listener and remaining client slots must survive a reset peer.
            for _ in range(8):
                with connect(b"f") as fast:
                    assert receive(fast) == b"ok\n"

            with connect(b"c") as stalled:
                wait_event("timeout")
                assert stalled.recv(1) == b""

            started = time.monotonic()
            proc.send_signal(signal.SIGTERM)
            wait_event("interrupted", timeout=1)
            assert proc.wait(timeout=1) == 0
            assert time.monotonic() - started < 1
            print("ok: partial writes/backpressure, independent clients, half-close, full-close cancellation, reset, deadline and signal wake")
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.communicate(timeout=2)


if __name__ == "__main__":
    main()
