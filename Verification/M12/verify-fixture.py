"""Verify or remove only a uniquely named M12 folder of owned fixtures."""

import argparse
import hashlib
from pathlib import Path
import re
import shlex
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("action", choices=("verify", "retire", "absent"))
parser.add_argument("local", type=Path)
parser.add_argument("--adb", default="adb")
parser.add_argument("--port", type=int, default=5037)
parser.add_argument("--serial", required=True)
parser.add_argument("--replacement", type=Path)
args = parser.parse_args()
root = args.local
assert root.is_dir() and not root.is_symlink()
assert re.fullmatch(r"M12-mixed-media-[A-Za-z0-9]{8}", root.name)
remote = "/storage/emulated/0/" + root.name
quoted = shlex.quote(remote)
base = [args.adb, "-P", str(args.port)]
listing = subprocess.check_output(base + ["devices", "-l"], text=True).splitlines()
rows = [line.split() for line in listing if line.startswith(args.serial + " ")]
assert len(rows) == 1
row = rows[0]
assert row[1] == "device" and any(part.startswith("usb:") for part in row)
transport = next(part.split(":")[1] for part in row if part.startswith("transport_id:"))
assert transport.isdecimal()

if args.action == "absent":
    script = f"test ! -e {quoted} && test ! -L {quoted}\n"
else:
    files = sorted(root.iterdir(), key=lambda path: path.name)
    assert len(files) == 340
    for file in files:
        assert file.is_file() and not file.is_symlink()
        assert re.fullmatch(r"(\.nomedia|(?:00[0-9]{2}|IMG_3[0-9]{3}a?)\.[a-z0-9]+)", file.name)
    names = shlex.quote("\n".join(file.name for file in files))
    script = f"""set -eu
root={quoted}
test "$(realpath "$root")" = "$root"
test -d "$root" && test ! -L "$root"
cd "$root"
test "$(LC_ALL=C ls -1A)" = {names}
"""
    for file in files:
        source = args.replacement if file.name == "0001.png" and args.replacement else file
        with source.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        script += f"""test -f './{file.name}' && test ! -L './{file.name}'
actual=$(sha256sum './{file.name}')
test "${{actual%% *}}" = '{digest}'
"""
    if args.action == "retire":
        script += f'test "$(LC_ALL=C ls -1A)" = {names}\n'
        script += "".join(f"rm -- './{file.name}'\n" for file in files)
        script += f"cd /\nrmdir -- {quoted}\ntest ! -e {quoted} && test ! -L {quoted}\n"
subprocess.run(base + ["-t", transport, "shell", "-T", "sh"], input=script, text=True, check=True)
print(f"{args.action}: exact fixture {root.name} on the authorized USB transport")
