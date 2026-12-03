#!/bin/sh
set -eu

cd "$(dirname "$0")/../.."
# Keep each original replay's App Group store shim and existing test inputs.
for milestone in M5 M6 M8 M11 M12; do
    sh "Verification/$milestone/check-extension.sh" "$@"
done
