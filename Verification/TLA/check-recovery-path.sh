#!/bin/sh
set -eu

cd "$(dirname "$0")/../.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

python3 - "$scratch" <<'PY'
from pathlib import Path
import sys
from textwrap import dedent

source = Path("App/DomainController.swift").read_text()
start = source.index("    private enum RecoveryDirectory")
end = source.index("    private func showRecoveryLocation", start)
Path(sys.argv[1], "RecoveryCheck.swift").write_text("import Foundation\n\n" + dedent(source[start:end]))
PY

cat >> "$scratch/RecoveryCheck.swift" <<'SWIFT'
@main
struct RecoveryCheck {
    static func main() throws {
        let files = FileManager.default
        let scratch = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let available = scratch.appendingPathComponent("Recovered edits", isDirectory: true)
        let absent = scratch.appendingPathComponent("No recovered edit", isDirectory: true)
        let inaccessible = scratch.appendingPathComponent("Inaccessible", isDirectory: true)
        try files.createDirectory(at: available, withIntermediateDirectories: false)
        try files.createDirectory(at: inaccessible, withIntermediateDirectories: false)
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: inaccessible.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: inaccessible.path) }
        let edited = available.appendingPathComponent("edit.txt")
        let expected = Data("Retained local edit\n".utf8)
        try expected.write(to: edited)

        precondition(RecoveryDirectory(at: available) == .available)
        let actual = try Data(contentsOf: edited)
        precondition(actual == expected)
        precondition(RecoveryDirectory(at: absent) == .absent)
        precondition(RecoveryDirectory(at: edited) == .unverified)
        precondition(RecoveryDirectory(at: inaccessible) == .unverified)
        print("Verified existing bytes, absent path, unexpected file, and unreadable recovery directory.")
    }
}
SWIFT
swiftc -parse-as-library "$scratch/RecoveryCheck.swift" -o "$scratch/check-recovery"
"$scratch/check-recovery" "$scratch"
