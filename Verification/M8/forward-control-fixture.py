"""Read-only ADB forwarding fixtures for the real menu controller replay."""

import importlib.util
import os
import socketserver
import subprocess
import sys
import tempfile
import threading
import uuid
from pathlib import Path


sys.dont_write_bytecode = True
peer_path = Path(__file__).with_name("disposable-peer.py")
spec = importlib.util.spec_from_file_location("m8_test_peer", peer_path)
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


class Peer(fixture.Peer):
    def dispatch(self, service):
        if service == b"host:list-forward" and not self.server.forwards:
            # This table belongs to the backend host. Its port numbers can
            # coincide with both our origin and an independent Mac server.
            self.reply(self.server.remote_table if (self.server.owner.parent / "failed-table").exists() else b"")
        elif service == b"host:list-forward":
            if (self.server.owner.parent / "failed-table").exists():
                self.wfile.write(b"FAIL" + fixture.frame(b"Forward table temporarily unavailable"))
            else:
                self.reply(self.server.forwards)
        else:
            if service == b"host:track-devices-l" and self.port == int(self.server.owner.read_text()):
                (self.server.owner.parent / "forward-was-tracked").touch()
            super().dispatch(service)


def run(scratch, arguments):
    with tempfile.TemporaryDirectory() as temporary, \
            socketserver.ThreadingTCPServer(("127.0.0.1", 0), Peer) as origin, \
            socketserver.ThreadingTCPServer(("127.0.0.1", 0), Peer) as forwarded:
        folder = Path(temporary)
        owner = folder / "owner"
        origin_port, forwarded_port = origin.server_address[1], forwarded.server_address[1]
        owner.write_text(str(forwarded_port))
        origin.forwards = f"fixture tcp:{forwarded_port} tcp:5555\n".encode()
        forwarded.forwards = b""
        for server in (origin, forwarded):
            server.owner = owner
            server.daemon_threads = True
            server.stopping = threading.Event()
            threading.Thread(target=server.serve_forever, daemon=True).start()

        independent = subprocess.Popen([sys.executable, str(peer_path), "0", str(owner)],
                                       stdout=subprocess.PIPE, text=True)
        try:
            independent_port = int(independent.stdout.readline().split()[0])
            forwarded.remote_table = (f"remote tcp:{origin_port} tcp:5555\n"
                                      f"remote tcp:{independent_port} tcp:5556\n").encode()
            environment = dict(os.environ, M8_ORIGIN_PORT=str(origin_port), M8_INDEPENDENT_PORT=str(independent_port),
                               M8_FORWARD_FIXTURE_DIRECTORY=str(folder), ADB_EXPLORER_TEST_PORT=str(forwarded_port),
                               ADB_EXPLORER_TEST_PORTS=f"{origin_port},{forwarded_port},{independent_port}",
                               ADB_EXPLORER_TEST_PREFERENCES=f"org.adbexplorer.M8Controller.{uuid.uuid4()}")
            return subprocess.run(["swift", "test", "--package-path", scratch, "--filter", "M8ControllerTests", *arguments],
                                  env=environment).returncode
        finally:
            independent.terminate()
            independent.wait(timeout=5)
            for server in (origin, forwarded):
                server.stopping.set()
                server.shutdown()


if __name__ == "__main__":
    raise SystemExit(run(sys.argv[1], sys.argv[2:]))
