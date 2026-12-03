#!/bin/sh
set -eu

cd "$(dirname "$0")/../.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

cp Package.swift "$scratch/"
cp -R Sources Tests "$scratch/"
cp App/ADBConnectionController.swift Verification/M8/ControllerTests.swift "$scratch/Tests/ADBKitTests/"
python3 Verification/M8/forward-control-fixture.py "$scratch" "$@"
