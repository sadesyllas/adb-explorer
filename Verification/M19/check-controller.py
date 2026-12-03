"""Replay the menu controller against scoped peers without using shared port 5037."""
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import uuid


ROOT = Path(__file__).resolve().parents[2]


def unused_ports(count):
    sockets = [socket.socket() for _ in range(count)]
    try:
        for connection in sockets:
            connection.bind(("127.0.0.1", 0))
        return [connection.getsockname()[1] for connection in sockets]
    finally:
        for connection in sockets:
            connection.close()


def main():
    adb = Path(os.environ.get("M19_ADB") or shutil.which("adb")
               or Path.home() / "Library/Android/sdk/platform-tools/adb").resolve()
    if not adb.is_file() or not os.access(adb, os.X_OK):
        raise SystemExit("Set M19_ADB to the executable from Android SDK Platform Tools.")
    default, alternate, missing = unused_ports(3)
    with tempfile.TemporaryDirectory(prefix="adb-m19-controller-") as work:
        scratch = Path(work)
        for directory in ("Sources", "Tests"):
            shutil.copytree(ROOT / directory, scratch / directory)
        shutil.copy2(ROOT / "Package.swift", scratch)
        tests = scratch / "Tests/ADBKitTests"
        shutil.copy2(ROOT / "App/ADBConnectionController.swift", tests)
        shutil.copy2(Path(__file__).with_name("ControllerTests.swift"), tests)
        # Rebind the suggested port in this test build because the user's
        # listener owns the real 5037. The controller and store are unchanged.
        client = scratch / "Sources/ADBKit/ADBHostClient.swift"
        source = client.read_text()
        literal = "public static let defaultPort: UInt16 = 5037"
        assert source.count(literal) == 1
        client.write_text(source.replace(literal, literal.replace("5037", str(default))))
        environment = dict(os.environ, M19_PYTHON=sys.executable, M19_ADB=str(adb),
                           M19_PEER=str(Path(__file__).with_name("peer.py").resolve()),
                           M19_ALTERNATE=str(alternate), M19_MISSING=str(missing),
                           ADB_EXPLORER_TEST_PORTS=f"{default},{alternate},{missing}",
                           ADB_EXPLORER_TEST_PREFERENCES=f"org.adbexplorer.M19Controller.{uuid.uuid4()}")
        environment.pop("ADB_EXPLORER_TEST_PORT", None)
        return subprocess.run(
            ["swift", "test", "--package-path", scratch, "--disable-sandbox", "--no-parallel",
             "--filter", "M19ControllerTests"], env=environment, timeout=100, check=False,
        ).returncode


if __name__ == "__main__":
    raise SystemExit(main())
