"""Loopback legacy ADB test peer for an isolated Linux guest with AOSP applets."""

import os
import re
import socketserver
import struct
import subprocess
import sys
from pathlib import Path


ROOT = b"/storage/emulated/0"
SERIAL = b"M5LegacyFixture"
DEVICE_LIST = SERIAL + b"\tdevice usb:m5fixture model:Legacy_test transport_id:5\n"


class Peer(socketserver.StreamRequestHandler):
    def handle(self):
        try:
            request = self.service()
            if request == b"host:devices-l":
                self.reply(DEVICE_LIST)
            elif request == b"host-transport-id:5:features":
                self.reply(b"")
            elif request == b"host:transport-id:5":
                self.wfile.write(b"OKAY")
                request = self.service()
                if request == b"sync:":
                    self.wfile.write(b"OKAY")
                    self.sync()
                elif request.startswith(b"shell:"):
                    self.shell(request.removeprefix(b"shell:"))
                else:
                    raise ValueError(f"Unknown service {request!r}")
        except (EOFError, BrokenPipeError, ConnectionResetError):
            pass

    def read(self, length):
        data = self.rfile.read(length)
        if len(data) != length:
            raise EOFError
        return data

    def service(self):
        return self.read(int(self.read(4), 16))

    def reply(self, body):
        self.wfile.write(b"OKAY" + f"{len(body):04x}".encode() + body)

    def shell(self, script):
        if len(script) > 4096 or scope not in script:
            raise ValueError("Shell request left its scoped legacy fixture or exceeded the device limit.")
        if capability == "race" and b"/system/bin/toybox tar -xkmo" in script:
            needle = b"set -o pipefail"
            race = b"""(set -C; printf '%s' 'legacy competing file' > "$target") || exit 1\n"""
            script = script.replace(needle, race + needle, 1)
        self.wfile.write(b"OKAY")
        result = subprocess.run(
            [b"/bin/mksh", b"-c", script],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            env={**os.environ, "PATH": "/system/bin:/usr/bin:/bin", "M5_LEGACY_CAPABILITY": capability},
            timeout=20,
        )
        print(f"shell {len(script)} bytes, {result.stdout[-4:]!r}", flush=True)
        self.wfile.write(result.stdout)

    def sync(self):
        while True:
            verb, length = struct.unpack("<4sI", self.read(8))
            if verb == b"QUIT":
                return
            argument = self.read(length)
            if verb == b"STAT":
                if not (argument.startswith(scope + b"/") or argument == scope or scope.startswith(argument + b"/")):
                    raise ValueError("STAT left the scoped fixture.")
                try:
                    stat = os.lstat(argument)
                    values = (stat.st_mode, stat.st_size & 0xFFFFFFFF, int(stat.st_mtime))
                except FileNotFoundError:
                    values = (0, 0, 0)
                self.wfile.write(struct.pack("<4sIII", b"STAT", *values))
            elif verb == b"SEND":
                path, _ = argument.rsplit(b",", 1)
                if not path.startswith(scope + b"/.adb-explorer-upload-"):
                    raise ValueError("SEND left the scoped stage.")
                with open(path, "xb") as file:
                    while True:
                        chunk, size = struct.unpack("<4sI", self.read(8))
                        if chunk == b"DONE":
                            os.utime(path, (size, size))
                            break
                        if chunk != b"DATA" or size > 65536:
                            raise ValueError("Unexpected SEND frame.")
                        file.write(self.read(size))
                self.wfile.write(struct.pack("<4sI", b"OKAY", 0))
            else:
                raise ValueError(f"Unknown sync verb {verb!r}")


if __name__ == "__main__":
    scope = os.fsencode(sys.argv[1])
    capability = sys.argv[2]
    port = int(sys.argv[3])
    if not re.fullmatch(ROOT + rb"/Download/ADBExplorer-M5-[A-F0-9-]{36}/\.m5-controlled", scope):
        raise SystemExit("Pass a unique M5 controlled fixture inside the guest.")
    if not Path(os.fsdecode(scope)).is_dir() or capability not in {"link", "tar", "race", "unsupported"}:
        raise SystemExit("Create the dedicated guest fixture and select link, tar, race or unsupported.")
    with socketserver.ThreadingTCPServer(("127.0.0.1", port), Peer) as server:
        server.serve_forever()
