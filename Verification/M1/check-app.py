"""Exercise the menu lifecycle in a temporary Swift package with scoped preferences and ports."""
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import uuid


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]


def main():
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        port = str(reservation.getsockname()[1])
    with tempfile.TemporaryDirectory(prefix="adb-sleep-m1-") as temporary:
        work = Path(temporary)
        for directory in ("Sources", "Tests"):
            shutil.copytree(ROOT / directory, work / directory)
        shutil.copy2(ROOT / "Package.swift", work)
        tests = work / "Tests/ADBKitTests"
        for name in ("AppActivity.swift", "ADBConnectionController.swift"):
            shutil.copy2(ROOT / "App" / name, tests)
        shutil.copy2(HERE / "AppSleepTests.swift", tests)
        kit = work / "Sources/ADBKit"
        shutil.copy2(HERE / "DiscoveryInspectionProbe.swift", kit)
        listener = kit / "ADBLocalListener.swift"
        source = listener.read_text()
        for line, boundary in (("var info = proc_bsdinfo()", "process"), ("var info = socket_fdinfo()", "descriptor")):
            anchor = f"        {line}"
            assert source.count(anchor) == 1, (listener, anchor)
            source = source.replace(anchor, f"        DiscoveryInspectionProbe.shared.inspect(.{boundary})\n{anchor}")
        listener.write_text(source)
        environment = dict(os.environ, ADB_EXPLORER_TEST_PORTS=port,
                           ADB_EXPLORER_TEST_PREFERENCES=f"org.adbexplorer.M1Sleep.{uuid.uuid4()}")
        environment.pop("ADB_EXPLORER_TEST_PORT", None)
        return subprocess.run(
            ["swift", "test", "--package-path", work, "--disable-sandbox", "--no-parallel", "--filter", "AppSleepTests"],
            env=environment, timeout=100, check=False,
        ).returncode


if __name__ == "__main__":
    raise SystemExit(main())
