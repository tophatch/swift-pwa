#!/usr/bin/env python3
"""Report what `window.setFullscreen` changed, for verify-ios-bar-regions.sh
--fullscreen: every inset and bar region that differs, and whether leaving
fullscreen put them back."""
import json
import sys

report = json.loads(json.loads(open(sys.argv[1]).read()))  # JSON of a JSON string
before, during, after = report["before"], report["during"], report["after"]


def flat(reading):
    insets = zip(("top", "right", "bottom", "left"), reading["safe"])
    return {**{f"safe-{edge}": f"{value:g}px" for edge, value in insets}, **reading["props"]}


rows = [(name, value, flat(during)[name], flat(after)[name]) for name, value in flat(before).items()]
shown = [row for row in rows if row[0].startswith("safe-") or len(set(row[1:])) > 1]
for row in [("", "before", "fullscreen", "after"), *shown]:
    print("{:<24}{:<14}{:<14}{}".format(*row))
print(f"{len(rows) - len(shown)} bar-region values never changed\n")

checks = [
    (during["isFullscreen"] is True, "window.isFullscreen is true in fullscreen"),
    (before["isFullscreen"] is False and after["isFullscreen"] is False, "and false before and after"),
    (all(row[1] == row[3] for row in rows), "leaving fullscreen puts every inset and region back"),
]
for ok, message in checks:
    print(("PASS  " if ok else "FAIL  ") + message)
print("Not checked here: that the status bar went. Only the device's screen shows that.")
sys.exit(0 if all(ok for ok, _ in checks) else 1)
