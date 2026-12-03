"""One disposable, read-only phone on one private loopback listener."""
import socketserver
import sys
import threading
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "M8"))
import importlib

fixture = importlib.import_module("disposable-peer")


class Peer(fixture.Peer):
    def devices(self):
        return f"M19-{self.port} device usb:m19-fixture model:M19_{self.port} transport_id:9\n".encode()

    @property
    def file(self):
        return fixture.MOUNT + f"/M19-fixture-{self.port}.txt".encode()


if __name__ == "__main__":
    port = int(sys.argv[1])
    assert port != 5037, "the regular ADB port is never a fixture port"
    socketserver.ThreadingTCPServer.allow_reuse_address = True
    with socketserver.ThreadingTCPServer(("127.0.0.1", port), Peer) as server:
        server.daemon_threads = True
        server.stopping = threading.Event()
        print(f"{port} ready", flush=True)
        server.serve_forever()
