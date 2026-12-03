"""Translate the reviewed receive-length decision from a restricted Swift grammar."""

import hashlib
import re
import sys
from pathlib import Path


REVIEWED_M4 = "f379ea9533dd10ad4ba60ae8f16731c8dce73fc0"
METADATA_PATH = "Sources/ADBKit/ADBFileMetadata.swift"
RECEIVE_PATH = "Sources/ADBKit/ADBFileSystem.swift"
UINT_WIDTH = {"UInt32": 32, "UInt64": 64}


def require(match, message):
    if not match:
        raise ValueError(message)
    return match


REVIEWED_DIGESTS = {
    METADATA_PATH: "2e52411e1a04668281ef0c4b721fafc15b4794ee8a6e05e78029068169d8f896",
    RECEIVE_PATH: "3aed3002ae66e4c04b755ee31b0a4161d3e7ad7c18872b6be83eb1115c12d82b",
}


def reviewed_source(path):
    reviewed = (Path(__file__).with_name("reviewed") / Path(path).name).read_bytes()
    require(hashlib.sha256(reviewed).hexdigest() == REVIEWED_DIGESTS[path],
            f"{path} differs from reviewed M4")
    return reviewed.decode("utf-8")


def translate_decision(swift):
    enum = require(re.search(r"^enum ADBReceiveLength: Sendable \{\n(.*?)^\}", swift, re.M | re.S),
                   "ADBReceiveLength declaration not found")[1]
    cases = require(re.match(r"\s*case exact\((UInt64)\)\s*case lowWord\((UInt32)\)\s*case unknown\s+var\b", enum),
                    "Unsupported ADBReceiveLength cases")
    method = require(re.search(r"^    func matches\(_ count: UInt64\) -> Bool \{\n(.*?)^    \}", enum, re.M | re.S),
                     "Unsupported matches signature")[1]
    branches = require(re.fullmatch(r"\s*switch self \{\s*(.*?)\s*\}\s*", method, re.S),
                       "matches must be a single switch on self")[1].splitlines()

    lines = []
    seen = set()
    widths = {"exact": UINT_WIDTH[cases[1]], "lowWord": UINT_WIDTH[cases[2]], "unknown": None}
    for branch in branches:
        case, bind, expression = require(
            re.fullmatch(r"\s*case \.(\w+)(?:\(let (size)\))?: return (.+)", branch),
            f"Unsupported switch branch {branch.strip()}",
        ).groups()
        require(case in widths and case not in seen, f"Unexpected or duplicate branch {case}")
        width = widths[case]
        require(bool(bind) == (width is not None), f"Wrong pattern for {case}")
        if expression in {"true", "false"}:
            term = expression
        elif expression == "count == size" and width == 64:
            term = "count == size"
        else:
            truncation = require(re.fullmatch(r"(UInt32|UInt64)\(truncatingIfNeeded: count\) == size", expression),
                                 f"Unsupported return expression {expression}")
            require(UINT_WIDTH[truncation[1]] == width, f"Width mismatch for {case}")
            term = f"(count.setWidth {width}) == size"
        pattern = f".{case} {bind}" if bind else f".{case}"
        lines.append(f"  | {pattern} => {term}")
        seen.add(case)
    require(seen == set(widths), "The switch is not exhaustive")
    return "\n".join(lines)


def main():
    decision = translate_decision(reviewed_source(METADATA_PATH))
    receiver = reviewed_source(RECEIVE_PATH)
    require(re.search(r'if id == "DONE", packetSize == 0 \{\s*'
                      r'guard length\.matches\(received\) else \{ throw ADBFileError\.contentsChanged \}\s*return',
                      receiver), "The reviewed receiver no longer calls matches on DONE")
    sys.stdout.write(f"""-- Generated from {METADATA_PATH} at {REVIEWED_M4}.
import Std

namespace M4

inductive ReceiveLength where
  | exact (size : BitVec 64)
  | lowWord (size : BitVec 32)
  | unknown

def swiftMatches (length : ReceiveLength) (count : BitVec 64) : Bool :=
  match length with
{decision}

end M4
""")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError) as error:
        sys.exit(str(error))
