#!/bin/sh
set -eu

cd "$(dirname "$0")/../.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
python3 - "$scratch" <<'PY'
from pathlib import Path
import sys

source = Path("App/DomainController.swift").read_text()
start = source.index("    func refreshAndroidDevices()")
end = source.index("    func requestAndroidDevicesRefresh()", start)
fixture = Path("Verification/TLA/FinderRefreshFixture.swift").read_text()
Path(sys.argv[1], "FinderRefresh.swift").write_text(
    fixture.replace("    // PRODUCTION_REFRESH", source[start:end].rstrip())
)
PY
swiftc -parse-as-library "$scratch/FinderRefresh.swift" -o "$scratch/check-refresh"
"$scratch/check-refresh"
