#!/bin/sh
# Attach an awake XPC fixture in earlier callback replays that assumed live access.
set -eu

tests="$1"
cp Verification/M2/FixtureHost.swift "$tests/"
python3 - "$tests/FileProviderExtension.swift" <<'PY'
from pathlib import Path
import sys

provider = Path(sys.argv[1])
source = provider.read_text()
source = source.replace(
    "listenerVerification: FinderListenerVerification = FinderListenerVerification()",
    'listenerVerification: FinderListenerVerification = FinderListenerVerification(requirement: "true")',
    1,
)
source = source.replace("    let listenerVerification: FinderListenerVerification",
                        "    let listenerVerification: FinderListenerVerification\n"
                        "    private var awakeFixture: M2FixtureConnection?", 1)
source = source.replace("        super.init()", "        super.init()\n"
                        "        awakeFixture = M2FixtureConnection.attachAwakeHost(to: self)", 1)
provider.write_text(source)
PY
