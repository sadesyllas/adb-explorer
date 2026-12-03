"""Print the initial TLC state and every subsequent action and field change."""

import json
import sys
from pathlib import Path


def deltas(previous, current, prefix=""):
    for key, value in sorted(current.items()):
        path = f"{prefix}{key}"
        if isinstance(value, dict):
            yield from deltas(previous.get(key, {}), value, f"{path}.")
        elif key not in previous or previous[key] != value:
            yield f"{path}={json.dumps(value, separators=(',', ':'))}"


trace = json.loads(Path(sys.argv[1]).read_text())["counterexample"]
_, start = trace["state"][0]
print("  1 Initial: " + ", ".join(deltas({}, start)))
for (before, action, after) in trace["action"]:
    index, state = after
    print(f"  {index} {action['name']}: " + ", ".join(deltas(before[1], state)))
