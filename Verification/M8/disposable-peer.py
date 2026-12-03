"""Disposable localhost ADB fixture. It serves one modeled phone and file in memory."""

import argparse
import socketserver
import struct
import threading
from pathlib import Path


MOUNT = b"/storage/emulated/0"
INVENTORY = b"""0
Disks:
Volumes:
  VolumeInfo{emulated;0}:
    type=EMULATED diskId=null mountFlags=PRIMARY mountUserId=0 state=MOUNTED
    path=/storage/emulated
Records:
"""


def frame(payload):
    return f"{len(payload):04x}".encode() + payload


def packet(verb, payload):
    return struct.pack("<4sI", verb, len(payload)) + payload


class Peer(socketserver.StreamRequestHandler):
    def handle(self):
        try:
            self.dispatch(self.service())
        except (BrokenPipeError, ConnectionResetError, EOFError):
            pass

    @property
    def port(self):
        return self.server.server_address[1]

    @property
    def file(self):
        return MOUNT + f"/M8-trial-{self.port}.txt".encode()

    def devices(self):
        if self.server.owner.read_text().strip() != str(self.port):
            return b""
        return b"M8-fixture device usb:m8-fixture model:M8_Trial transport_id:9\n"

    def dispatch(self, service):
        if service == b"host:version":
            self.reply(b"0029")
        elif service == b"host:list-forward":
            self.reply(b"")
        elif service == b"host:devices-l":
            self.reply(self.devices())
        elif service == b"host:track-devices-l":
            rows = self.devices()
            print(f"{self.port} track {bool(rows)}", flush=True)
            self.reply(rows)
            while not self.server.stopping.wait(0.1):
                refreshed = self.devices()
                if refreshed != rows:
                    rows = refreshed
                    self.wfile.write(frame(rows))
        elif service == b"host-transport-id:9:features" and self.devices():
            self.reply(b"stat_v2,ls_v2,shell_v2")
        elif service == b"host:transport-id:9" and self.devices():
            self.wfile.write(b"OKAY")
            self.device_service(self.service())
        elif service == b"host:kill":
            self.wfile.write(b"OKAY")
            print(f"{self.port} stopped", flush=True)
            self.server.stopping.set()
        else:
            self.wfile.write(b"FAIL" + frame(b"Fixture does not implement that service"))

    def device_service(self, service):
        if service == b"sync:":
            self.wfile.write(b"OKAY")
            self.sync()
        elif service.startswith(b"shell,v2,raw:") and b"dumpsys mount" in service:
            print(f"{self.port} storage inventory", flush=True)
            self.wfile.write(b"OKAY" + struct.pack("<BI", 1, len(INVENTORY)) + INVENTORY + b"\x03\x01\0\0\0\0")
        else:
            self.wfile.write(b"FAIL" + frame(b"Fixture does not run device commands"))

    def sync(self):
        contents = f"M8 reads from port {self.port}\n".encode()
        while True:
            verb, length = struct.unpack("<4sI", self.read(8))
            if verb == b"QUIT":
                return
            path = self.read(length)
            if verb == b"LST2" and (path == self.file or MOUNT.startswith(path.rstrip(b"/") + b"/") or path == MOUNT):
                self.wfile.write(self.stat(verb, path, contents))
            elif verb == b"LIS2" and path == MOUNT:
                name = self.file.rsplit(b"/", 1)[1]
                self.wfile.write(self.stat(b"DNT2", self.file, contents) + struct.pack("<I", len(name)) + name
                                 + b"DONE" + bytes(72))
            elif verb == b"RECV" and path == self.file:
                print(f"{self.port} RECV {self.file.decode()}", flush=True)
                self.wfile.write(packet(b"DATA", contents) + packet(b"DONE", b""))
            else:
                self.wfile.write(packet(b"FAIL", b"Path or operation outside the fixture"))
                return

    def stat(self, verb, path, contents):
        mode, size = (0o100444, len(contents)) if path == self.file else (0o40555, 0)
        return struct.pack("<4sIQQIIIIQqqq", verb, 0, 27, 87, mode, 1, 0, 0, size, 100, 100, 100)

    def service(self):
        return self.read(int(self.read(4), 16))

    def read(self, length):
        data = self.rfile.read(length)
        if len(data) != length:
            raise EOFError
        return data

    def reply(self, body):
        self.wfile.write(b"OKAY" + frame(body))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("port", type=int)
    parser.add_argument("owner", type=Path, help="A file containing the port that currently owns the modeled phone")
    args = parser.parse_args()
    socketserver.ThreadingTCPServer.allow_reuse_address = True
    with socketserver.ThreadingTCPServer(("127.0.0.1", args.port), Peer) as server:
        server.daemon_threads = True
        server.timeout = 0.1
        server.owner = args.owner
        server.stopping = threading.Event()
        print(f"{server.server_address[1]} ready", flush=True)
        while not server.stopping.is_set():
            server.handle_request()
