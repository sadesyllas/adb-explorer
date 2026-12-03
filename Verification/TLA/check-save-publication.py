"""Replay the source's final two save commands in a disposable local directory."""

from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[2]
LAST_COMPARE = r'''[ "$(stat_value '\(ADBWriteTarget.statFormat)' "$target")" = "$prior" ] || exit 23'''
RENAME = 'mv -f -- "$source" . || exit 1'
FORMATTED_COMPARE = LAST_COMPARE.replace(r"\(ADBWriteTarget.statFormat)", "fixture-stat")

fixture = r'''
cd "$1"
target=report.txt
source=stage/report.txt
stat_value() { /usr/bin/stat -f '%z:%i:%p' "$2"; }
prior=$(stat_value fixture-stat "$target")
case "$2" in
    beforeCompare) printf 'distinguishable phone edit\n' > "$target" ;;
    beforeRename)
        mv() {
            printf 'distinguishable phone edit\n' > "$target"
            command mv "$@"
        } ;;
    unchanged) ;;
    *) exit 99 ;;
esac
'''

source = (ROOT / "Sources/ADBKit/ADBFileWrites.swift").read_text()
replacement = source.split("private func publicationScript(", 1)[1]
replacement = replacement.split("case .replace:", 1)[1].split("case .link:", 1)[0]
lines = [line.strip() for line in replacement.splitlines()]
rename = lines.index(RENAME)
assert lines[rename - 1] == LAST_COMPARE
commands = "\n".join([FORMATTED_COMPARE, lines[rename], "exit 0"])

cases = [
    ("unchanged", 0, "mac replacement\n"),
    ("beforeCompare", 23, "distinguishable phone edit\n"),
    ("beforeRename", 0, "mac replacement\n"),
]
for order, status, expected in cases:
    with TemporaryDirectory() as scratch:
        root = Path(scratch)
        (root / "stage").mkdir()
        (root / "stage/report.txt").write_text("mac replacement\n")
        target = root / "report.txt"
        target.write_text("base\n")
        result = subprocess.run(
            ["/bin/sh", "-c", fixture + commands, "publication-replay", scratch, order],
            check=False,
        )
        assert (result.returncode, target.read_text()) == (status, expected), order
        print(f"{order}: exit {status}, destination contains {expected.strip()!r}")
