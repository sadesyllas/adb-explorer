"""Run the production socket check in a macOS app sandbox on disposable TCP peers."""

import plistlib
import socketserver
import subprocess
import tempfile
import threading
from pathlib import Path


class Peer(socketserver.StreamRequestHandler):
    def handle(self):
        size = self.rfile.read(4)
        if not size:
            return
        command = self.rfile.read(int(size, 16))
        self.server.commands.append(command)
        self.wfile.write({
            b"host:version": b"OKAY00040029",
            b"host:list-forward": b"OKAY0000",
            b"host:devices": b"OKAY0000",
        }[command])


class Server(socketserver.TCPServer):
    allow_reuse_address = True

    def serve(self):
        self.commands = []
        threading.Thread(target=self.serve_forever, daemon=True).start()


def check(folder):
    project = Path(__file__).resolve().parents[2]
    build = ["swift", "build", "--package-path", project, "--scratch-path", folder / "build"]
    subprocess.run(build, check=True)
    products = Path(subprocess.check_output([*build, "--show-bin-path"], text=True).strip())
    # Xcode-backed and standalone SwiftPM use different debug product layouts.
    modules = products if (products / "ADBKit.swiftmodule").exists() else products / "Modules"
    package = products / "ADBKit.o"
    objects = [package] if package.exists() else sorted((products / "ADBKit.build").glob("*.swift.o"))
    info = folder / "Info.plist"
    info.write_bytes(plistlib.dumps({"CFBundleIdentifier": "org.adbexplorer.M8ReadOnlyProbe"}))
    entitlements = folder / "sandbox.plist"
    entitlements.write_bytes(plistlib.dumps({"com.apple.security.app-sandbox": True,
                                            "com.apple.security.network.client": True}))
    host = folder / "publisher"
    consumer = folder / "consumer"
    subprocess.run(["swiftc", "-parse-as-library", Path(__file__).with_name("ProviderListenerProbe.swift"),
                    "-I", modules, *objects, "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist", "-Xlinker", info, "-o", host], check=True)
    consumer.write_bytes(host.read_bytes())
    consumer.chmod(0o700)
    subprocess.run(["codesign", "--force", "--sign", "-", "--entitlements", entitlements, consumer], check=True)

    with Server(("127.0.0.1", 0), Peer) as original:
        port = original.server_address[1]
        original.serve()
        try:
            proof = subprocess.check_output([host, "publish", str(port)], text=True).strip()
            subprocess.run([consumer, "original", proof], check=True)
        finally:
            original.shutdown()
        assert original.commands == [b"host:version", b"host:list-forward", b"host:devices"], original.commands

    with Server(("127.0.0.1", port), Peer) as replacement:
        replacement.serve()
        try:
            subprocess.run([consumer, "replacement", proof], check=True)
        finally:
            replacement.shutdown()
        assert not replacement.commands, replacement.commands
    print(f"Verified the original socket on {port}. Replacement received zero ADB commands.")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as temp:
        check(Path(temp))
