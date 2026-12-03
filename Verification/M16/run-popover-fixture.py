"""Exercise a separately signed M16 probe with private Platform Tools daemons."""
import argparse
import os
from pathlib import Path
import plistlib
import socket
import subprocess
import tempfile
import time


def wait(description, predicate, timeout=22):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if result := predicate():
            return result
        time.sleep(0.025)
    raise RuntimeError(f"Timed out: {description}")


def unused_ports(count):
    leases = []
    try:
        for _ in range(count):
            lease = socket.socket()
            lease.bind(("127.0.0.1", 0))
            leases.append(lease)
        return sorted(lease.getsockname()[1] for lease in leases)
    finally:
        for lease in leases:
            lease.close()


def listening(port):
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.25):
            return True
    except OSError:
        return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--adb", default=Path.home() / "Library/Android/sdk/platform-tools/adb", type=Path)
    parser.add_argument("--empty", action="store_true", help="restrict the trial to its disposable ports and start empty")
    parser.add_argument("--bulk", action="store_true", help="test per-row Stop and bulk Quit in the restricted fixture")
    parser.add_argument("--compatibility-keyboard", action="store_true", help="exercise the macOS 13 keyboard path in the signed probe")
    args = parser.parse_args()
    if args.bulk and not args.empty:
        parser.error("--bulk requires --empty to constrain all shutdown targets")
    if args.compatibility_keyboard and not args.empty:
        parser.error("--compatibility-keyboard requires --empty to exercise Tab and Space on a private row")
    with (args.app / "Contents/Info.plist").open("rb") as info:
        executable = plistlib.load(info)["CFBundleExecutable"]
    args.output.mkdir()
    with tempfile.TemporaryDirectory(prefix="adb-m16-daemons-") as work:
        scratch = Path(work)
        brew_bin = scratch / "bin"
        brew_bin.mkdir()
        (brew_bin / "adb").symlink_to(args.adb)
        control = socket.socket()
        control.bind(("127.0.0.1", 0))
        control.listen()
        control_port = control.getsockname()[1]
        ports = unused_ports(8)
        first, second, *extras = ports
        env = dict(os.environ, PATH="/usr/bin:/bin", ADB_USB="0", ADB_MDNS="0", ADB_LOCAL_TRANSPORT_MAX_PORT="5554",
                   ANDROID_USER_HOME=work, ANDROID_SDK_HOME=work, ADB_VENDOR_KEYS=work,
                   ADB_EXPLORER_TEST_PREFERENCES=f"org.adbexplorer.M16Probe.{scratch.name}",
                   ADB_EXPLORER_TEST_PRESERVE_FORWARDS="1", ADB_M16_PROBE_DIRECTORY=str(args.output),
                   ADB_M16_PROBE_PORTS=",".join(map(str, ports)))
        if args.empty:
            env["ADB_EXPLORER_TEST_PORTS"] = ",".join(map(str, [*ports, control_port]))
            env["ADB_M16_PROBE_EMPTY"] = "1"
        if args.bulk:
            env["ADB_M16_PROBE_BULK"] = "1"
        env.pop("ADB_M16_TEST_COMPATIBILITY", None)
        if args.compatibility_keyboard:
            env["ADB_M16_TEST_COMPATIBILITY"] = "1"
        daemons = []
        app = None

        def start(port, executable=args.adb):
            process = subprocess.Popen([executable, "-L", f"tcp:localhost:{port}", "nodaemon", "server"],
                                       env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            daemons.append(process)
            wait(f"owned daemon {port}", lambda: listening(port))
            if process.poll() is not None:
                raise RuntimeError(f"Owned process exited after binding port {port}")
            return process

        def reached(marker):
            log = args.output / "probe.log"
            if (args.output / marker).exists():
                return True
            if app.poll() is not None:
                raise RuntimeError(f"Probe exited before {marker}\n{log.read_text()}")
            return False

        try:
            if not args.empty:
                start(first)
            with (args.output / "probe.log").open("w") as log:
                # A separately signed bundle retains its bundle and entitlement
                # identity when its executable is run directly for logging.
                app = subprocess.Popen([args.app / "Contents/MacOS" / executable], env=env,
                                       stdout=log, stderr=subprocess.STDOUT)
                if args.empty:
                    wait("open empty menu", lambda: reached("empty"))
                    start(first)
                wait("open menu and passive idle measurement", lambda: reached("open"))
                other = start(second, brew_bin / "adb")
                (args.output / "started").touch()
                wait("second row", lambda: reached("new-row"))
                other.terminate()
                other.wait(timeout=5)
                (args.output / "stopped").touch()
                wait("closed menu", lambda: reached("closed"))
                start(second, brew_bin / "adb")
                wait("menu reopened", lambda: reached("reopened"))
                for port in extras:
                    start(port)
                (args.output / "extras-ready").touch()
                if args.bulk:
                    wait("per-row Stop", lambda: reached("first-stopped"))
                    assert not listening(first), "Per-row Stop left its daemon running"
                    assert listening(second), "Per-row Stop affected the other daemon"
                    start(first)
                wait("all constrained pages rendered", lambda: reached("done"))
                app.wait(timeout=10)
                assert listening(control_port), "Quitting affected an unrelated listener"
                if args.bulk:
                    assert not any(listening(port) for port in ports), "Bulk Quit left a listed daemon running"
                    print(f"Bulk Quit stopped every listed daemon and preserved the unrelated listener {control_port}.")
                else:
                    assert all(listening(port) for port in ports), "Ordinary Quit stopped an owned daemon"
                    print(f"Ordinary Quit preserved all {len(ports)} daemons and unrelated listener {control_port}.")
        finally:
            if app is not None and app.poll() is None:
                # Only this disposable harness may outlive a failed assertion.
                app.terminate()
                app.wait(timeout=10)
            for daemon in daemons:
                if daemon.poll() is None:
                    daemon.terminate()
                daemon.wait(timeout=10)
            control.close()


if __name__ == "__main__":
    main()
