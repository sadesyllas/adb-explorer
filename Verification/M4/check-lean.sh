#!/bin/sh
set -eu

cd "$(dirname "$0")"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

lean --version
python3 extract-swift.py > "$scratch/SwiftReceiveLength.lean"
lean --root="$scratch" -o "$scratch/SwiftReceiveLength.olean" "$scratch/SwiftReceiveLength.lean"
LEAN_PATH="$scratch" lean --root="$PWD" -o "$scratch/ReceiveLengthProof.olean" ReceiveLengthProof.lean
