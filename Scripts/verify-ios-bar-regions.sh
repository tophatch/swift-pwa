#!/usr/bin/env bash
#
# Check the bar-region properties (#359) on a physical iOS device: that the
# page gets UIKit's bar regions, and that a bar placed by them lands where
# UIKit would put it.
#
# Scaffolds a fresh app against this checkout, replaces its page with the probe
# (bar-regions-probe/), and drives it over USB. The probe places a 44px top and
# bottom bar with the documented recipe —
#
#   top: calc(var(--swiftpwa-bar-top-offset)
#             + max(0px, (var(--swiftpwa-bar-top-height) - 44px) / 2))
#
# — and reports the properties, where each bar landed, the safe-area insets
# and the corner radii. On iOS 27.2 and later the properties must be lengths
# from UIKit and the bars must sit exactly where they say; before 27.2 they
# must equal the safe-area insets. A screenshot of the active display is saved beside the log
# for looking at.
#
# The control is the safe-area inset: a device or orientation with none has
# no system UI for a bar region to beat, so a pass there means nothing. Run it
# once per posture worth checking — rotate or fold the device and pass
# --no-build to read it again without reinstalling.
#
# Usage:
#   Scripts/verify-ios-bar-regions.sh --team <apple-team-id> [--device <name|udid>]
#                                     [--out <dir>] [--no-build] [--fullscreen]
#
# --fullscreen measures `window.setFullscreen` (#370) instead: the insets and
# bar regions before, during and after it. It holds fullscreen for a few
# seconds, so look at the device — only that shows the status bar going. It says
# nothing about the home indicator, which iOS can hide whatever the app asks for.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEAM="${SWIFT_PWA_IOS_TEAM:-}"
DEVICE=""
OUT_DIR=""
BUILD=1
FULLSCREEN=0
while [ $# -gt 0 ]; do
    case "$1" in
        --team) TEAM="$2"; shift 2 ;;
        --device) DEVICE="$2"; shift 2 ;;
        --out) OUT_DIR="$2"; shift 2 ;;
        --no-build) BUILD=0; shift ;;
        --fullscreen) FULLSCREEN=1; shift ;;
        *) echo "usage: $0 --team <id> [--device <name|udid>] [--out <dir>] [--no-build] [--fullscreen]" >&2; exit 2 ;;
    esac
done
[ -n "$TEAM" ] || { echo "--team (or \$SWIFT_PWA_IOS_TEAM) is required — a free personal team is fine" >&2; exit 2; }

WORK="${TMPDIR:-/tmp}/swift-pwa-ios-bar-regions-check"
APP="BarRegionsCheck"
APP_DIR="$WORK/$APP"
BUNDLE_ID="com.example.barregionscheck"
OUT_DIR="${OUT_DIR:-$WORK/out}"
CLI="$REPO/.build/debug/swift-pwa"
DEV=(${DEVICE:+--device "$DEVICE"})

if [ "$BUILD" -eq 1 ]; then
    rm -rf "$WORK"; mkdir -p "$WORK"
    echo "== building the CLI =="
    (cd "$REPO" && swift build --product swift-pwa >/dev/null)

    echo "== scaffolding $APP =="
    (cd "$WORK" && "$CLI" init "$APP" >/dev/null)
    # The scaffold depends on the released package; point it at this checkout.
    python3 - "$APP_DIR" "$REPO" <<'PY'
import pathlib, re, sys
app_dir, repo = pathlib.Path(sys.argv[1]), sys.argv[2]
manifest = app_dir / "Package.swift"
text = manifest.read_text()
patched = re.sub(r'\.package\(url: "https://github\.com/tophatch/swift-pwa", from: "[^"]+"\)',
                 f'.package(path: "{repo}")', text)
assert patched != text, "the scaffold's package dependency moved; this patch needs updating"
manifest.write_text(patched.replace('package: "swift-pwa"', f'package: "{pathlib.Path(repo).name}"'))
PY
    cp "$REPO/Scripts/bar-regions-probe/"* "$APP_DIR/web/"
    cp "$REPO/Package.resolved" "$APP_DIR/Package.resolved"
fi

mkdir -p "$OUT_DIR"
REPORT="$OUT_DIR/bar-regions.json"
echo "== driving the probe =="
# `drive` builds, signs, installs and launches the debug app, then reads the
# page over USB.
DRIVE_ARGS=(--target ios "${DEV[@]}" --team "$TEAM" --allow-provisioning-registration)

if [ "$FULLSCREEN" -eq 1 ]; then
    REPORT="$OUT_DIR/fullscreen.json"
    (cd "$APP_DIR" && "$CLI" drive eval "${DRIVE_ARGS[@]}" "window.fullscreenProbe()") | tail -1 > "$REPORT"
    python3 "$REPO/Scripts/report-ios-fullscreen.py" "$REPORT"
    exit
fi

(cd "$APP_DIR" && "$CLI" drive eval "${DRIVE_ARGS[@]}" "JSON.stringify(window.barProbe())") | tail -1 > "$REPORT"

echo "== capturing the active display =="
DEVICE_ID="${DEVICE:-$(xcrun devicectl list devices --json-output - 2>/dev/null | python3 -c '
import json, sys
devices = [d for d in json.load(sys.stdin)["result"]["devices"]
           if d.get("hardwareProperties", {}).get("reality") == "physical"
           and d.get("connectionProperties", {}).get("transportType") == "wired"]
print(devices[0]["identifier"] if len(devices) == 1 else "")')}"
if [ -n "$DEVICE_ID" ]; then
    xcrun devicectl device process launch --device "$DEVICE_ID" "$BUNDLE_ID" >/dev/null 2>&1 || true
    sleep 2
    # A foldable lists both screens; the primary one may be the dark one.
    DISPLAY_ID="$(xcrun devicectl device info displays --device "$DEVICE_ID" --json-output - 2>/dev/null |
        python3 -c 'import json, sys; print(next((d["uniqueId"] for d in json.load(sys.stdin)["result"]["displays"] if d.get("active")), ""))')"
    xcrun devicectl device capture screenshot --device "$DEVICE_ID" ${DISPLAY_ID:+--display-unique-id "$DISPLAY_ID"} \
        --destination "$OUT_DIR/bar-regions.png" >/dev/null && echo "screenshot: $OUT_DIR/bar-regions.png"
else
    echo "no single wired device to screenshot; pass --device"
fi

python3 - "$REPORT" <<'PY'
import json, re, sys
raw = open(sys.argv[1]).read().strip()
report = json.loads(json.loads(raw))   # drive eval answers with JSON of the JSON string
props, safe = report["props"], report["safe"]
width, height = report["viewport"]
print(json.dumps(report, indent=1))

failures = []
def check(ok, message):
    print(("PASS  " if ok else "FAIL  ") + message)
    if not ok:
        failures.append(message)

def px(value):
    match = re.fullmatch(r"(-?[0-9.]+)px", value)
    return float(match.group(1)) if match else None

check(safe[0] > 0 or safe[2] > 0,
      f"control: the device has a safe-area inset to beat (insets {safe})")
values = {name: px(value) for name, value in props.items()}
gaps = {name: value for name, value in props.items() if "-gap-" in name}
check(all(values[name] is not None for name in props if name not in gaps),
      f"every offset, inset and extent resolves to a length: {props}")
# UIKit reports no cutouts, so every split bar is the whole bar with a
# zero-width gap at the middle.
check(all(value == "50%" for value in gaps.values()), f"every gap is the middle one: {gaps}")
corners = [px(value) for value in report["corners"]]
check(all(c is not None and c >= 0 for c in corners), f"every corner radius is a length: {report['corners']}")
if failures:
    sys.exit(1)

bar = 44
uikit = any(values[f"{edge}-{extent}"] > 0 for edge, extent in
            [("top", "height"), ("bottom", "height"), ("left", "width"), ("right", "width")])
safe_top, safe_right, safe_bottom, safe_left = safe
if uikit:
    print("UIKit bar regions are in use (iOS 27.2 or later)")
else:
    print("no bar regions on this iOS: the properties must be the safe-area insets")
    expected = {
        "top-offset": safe_top, "top-left": safe_left, "top-right": safe_right,
        "bottom-offset": safe_bottom, "bottom-left": safe_left, "bottom-right": safe_right,
        "left-offset": safe_left, "left-top": safe_top, "left-bottom": safe_bottom,
        "right-offset": safe_right, "right-top": safe_top, "right-bottom": safe_bottom,
    }
    check(all(values[name] == value for name, value in expected.items()), "the properties equal the safe-area insets")

def close(a, b):
    return abs(a - b) < 0.6

def centred(edge, extent):
    return values[f"{edge}-offset"] + max(0, (values[f"{edge}-{extent}"] - bar) / 2)

top_x, top_y, top_w, _ = report["top"]
check(close(top_y, centred("top", "height")), f"the top bar sits at y {top_y} (expected {centred('top', 'height')})")
check(close(top_x, values["top-left"]) and close(width - top_x - top_w, values["top-right"]),
      f"the top bar spans x {top_x}–{top_x + top_w} of {width} "
      f"(insets {values['top-left']} / {values['top-right']})")
bottom_x, bottom_y, bottom_w, bottom_h = report["bottom"]
check(close(height - bottom_y - bottom_h, centred("bottom", "height")),
      f"the bottom bar sits {height - bottom_y - bottom_h} from the bottom edge "
      f"(expected {centred('bottom', 'height')})")
check(close(bottom_x, values["bottom-left"]) and close(width - bottom_x - bottom_w, values["bottom-right"]),
      f"the bottom bar spans x {bottom_x}–{bottom_x + bottom_w} of {width}")
left_x, left_y, _, left_h = report["left"]
check(close(left_x, centred("left", "width")), f"the left bar sits at x {left_x} (expected {centred('left', 'width')})")
check(close(left_y, values["left-top"]) and close(height - left_y - left_h, values["left-bottom"]),
      f"the left bar spans y {left_y}–{left_y + left_h} of {height}")
right_x, right_y, right_w, right_h = report["right"]
check(close(width - right_x - right_w, centred("right", "width")),
      f"the right bar sits {width - right_x - right_w} from the right edge (expected {centred('right', 'width')})")
check(close(right_y, values["right-top"]) and close(height - right_y - right_h, values["right-bottom"]),
      f"the right bar spans y {right_y}–{right_y + right_h} of {height}")
first, second = report["split"]
check(close(first[1], centred("top", "height")) and close(second[1], first[1]),
      f"the split top bar's halves sit at y {first[1]} and {second[1]}")
check(close(first[0], values["top-left"]) and close(first[0] + first[2], width / 2)
      and close(second[0], width / 2) and close(width - second[0] - second[2], values["top-right"]),
      f"the halves span x {first[0]}–{first[0] + first[2]} and {second[0]}–{second[0] + second[2]}")
print(f"corner radii (top-left, top-right, bottom-right, bottom-left): {report['corners']}")
if uikit and values["top-offset"] < safe[0]:
    print(f"note: the top bar sits inside the {safe[0]}px safe-area band, beside the system UI")
sys.exit(1 if failures else 0)
PY
