#!/usr/bin/env bash
#
# Check, on an Android device, how much of the window the page gets: all of it
# with `viewport-fit=cover`, and the part between the system bars without.
#
# Builds a fresh `swift-pwa init` app against this checkout with a page of each
# kind, deploys it, and reads the viewport and `env(safe-area-inset-*)` over the
# WebView's DevTools socket (Scripts/android-cdp-eval.py).
#
# Checks:
#   plain        a page without cover sits between the bars and reads zeros.
#   cover        one with it fills the window and reads the bars as insets. Also
#                the control: a device showing no status bar proves nothing.
#   back         leaving the covering page puts the plain one between the bars.
#   changed      a page that sets its viewport meta later is followed.
#   iframe       a covering document in an iframe doesn't count.
#   fullscreen   both read the same after window.setFullscreen on and off.
#   keyboard     the keyboard shrinks both, and closing it gives the space back.
#   icons        the status bar's icons follow a covering page's theme-color,
#                and the app's own colour for any other page. Read from the
#                window's appearance in `dumpsys window`.
#
# Usage:
#   Scripts/verify-android-viewport-fit.sh -s <adb-serial> [--abi arm64-v8a]
#       [--cli <swift-pwa>] [--work <dir>] [--no-build] [-k]
#   --no-build reuses the app a run with -k left installed.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERIAL="${ANDROID_SERIAL:-}"; ABI=arm64-v8a; CLI=""; KEEP=0; BUILD=1
WORK="${TMPDIR:-/tmp}/swift-pwa-viewport-fit"
while [ $# -gt 0 ]; do
    case "$1" in
        -s) SERIAL="$2"; shift 2 ;;
        --abi) ABI="$2"; shift 2 ;;
        --cli) CLI="$2"; shift 2 ;;
        --work) WORK="$2"; shift 2 ;;
        --no-build) BUILD=0; shift ;;
        -k) KEEP=1; shift ;;
        *) echo "usage: $0 -s serial [--abi abi] [--cli path] [--work dir] [--no-build] [-k]" >&2; exit 2 ;;
    esac
done
[ -n "$SERIAL" ] || { echo "pass a device with -s (see adb devices)" >&2; exit 2; }
export ANDROID_SERIAL="$SERIAL"
APP=ViewportFit; PKG=com.example.viewportfit
cleanup() { [ "$KEEP" -eq 1 ] || { adb uninstall "$PKG" >/dev/null 2>&1 || true; rm -rf "$WORK"; }; }
trap cleanup EXIT

if [ "$BUILD" -eq 1 ]; then
    [ -n "$CLI" ] || { (cd "$REPO" && swift build --product swift-pwa); CLI="$REPO/.build/debug/swift-pwa"; }
    rm -rf "$WORK"; mkdir -p "$WORK"
    (cd "$WORK" && "$CLI" init "$APP" >/dev/null)
    perl -pi -e 's|\.package\(url: "https://github\.com/tophatch/swift-pwa", from: "[^"]*"\)|.package(path: "'"$REPO"'")|;
        s|package: "swift-pwa"|package: "'"$(basename "$REPO")"'"|' "$WORK/$APP/Package.swift"
    grep -q 'package(path:' "$WORK/$APP/Package.swift" || { echo "the scaffold's Package.swift no longer matches" >&2; exit 1; }
    page() { # file, viewport-fit suffix
        cat > "$WORK/$APP/web/$1" <<HTML
<!doctype html><html><head><meta charset="utf-8">
<script>window.resizes = 0; addEventListener('resize', () => { window.resizes += 1; });</script>
<meta name="viewport" content="width=device-width, initial-scale=1$2">
<style>body{margin:0;background:#dbeafe;font:16px sans-serif}
#top{padding:calc(8px + env(safe-area-inset-top)) 8px 8px;background:#1e3a8a;color:#fff}
input{position:fixed;left:8px;right:8px;bottom:calc(8px + env(safe-area-inset-bottom));height:44px;font-size:16px}</style>
</head><body><div id="top">$1</div><input id="field" placeholder="tap"></body></html>
HTML
    }
    page index.html ""
    page cover.html ", viewport-fit=cover"
    (cd "$WORK/$APP" && "$CLI" deploy --target android --android-abis "$ABI" > "$WORK/deploy.log" 2>&1) \
        || { tail -30 "$WORK/deploy.log" >&2; exit 1; }
fi

adb shell input keyevent KEYCODE_WAKEUP
adb shell am force-stop "$PKG"
adb shell am start -W -n "$PKG/.MainActivity" >/dev/null
sleep 2

SERIAL="$SERIAL" PKG="$PKG" REPO="$REPO" python3 - <<'PY'
import json, os, re, subprocess, sys, time

serial, pkg, repo = os.environ["SERIAL"], os.environ["PKG"], os.environ["REPO"]
results = []

def js(expression):
    out = subprocess.run([sys.executable, f"{repo}/Scripts/android-cdp-eval.py", "-s", serial, pkg, expression],
                         capture_output=True, text=True)
    if out.returncode != 0:
        sys.exit(f"eval failed: {out.stderr or out.stdout}")
    value = json.loads(out.stdout.strip().splitlines()[-1])
    return json.loads(value) if isinstance(value, str) and value[:1] in "{[" else value

READ = """(() => { const d = document.createElement('div');
 d.style.cssText = 'position:fixed;padding:env(safe-area-inset-top) env(safe-area-inset-right) env(safe-area-inset-bottom) env(safe-area-inset-left)';
 document.body.append(d); const s = getComputedStyle(d);
 const v = { h: innerHeight, top: parseFloat(s.paddingTop), bottom: parseFloat(s.paddingBottom),
   left: parseFloat(s.paddingLeft), right: parseFloat(s.paddingRight), screen: screen.height, resizes: window.resizes };
 d.remove(); return JSON.stringify(v); })()"""

def read(settle=0.8):
    time.sleep(settle)
    return js(READ)

def show(v):
    return f"height {v['h']}/{v['screen']}, insets {v['top']:g} {v['right']:g} {v['bottom']:g} {v['left']:g}"

def check(name, ok, detail):
    results.append(ok)
    print(f"{'PASS' if ok else 'FAIL'}  {name} - {detail}")

def same(a, b):
    return all(abs(a[k] - b[k]) <= 1 for k in ("h", "top", "bottom", "left", "right"))

def between(v):
    return v["h"] < v["screen"] - 10 and v["top"] == v["bottom"] == v["left"] == v["right"] == 0

def fills(v):
    return v["h"] >= v["screen"] - 1 and v["top"] > 0

def go(page):
    js(f"location.href = '/{page}'; 1")
    return read(1.5)

plain = read()
check("plain", between(plain), show(plain))
cover = go("cover.html")
check("cover", fills(cover), f"{show(cover)}, {cover['resizes']} resize(s) while loading")
back = go("index.html")
check("back", same(plain, back), show(back))

META = "document.querySelector('meta[name=viewport]').content = 'width=device-width%s'; 1"
js(META % ", viewport-fit=cover"); on = read()
js(META % ""); off = read()
check("changed", same(on, cover) and same(off, plain), f"{show(on)} then {show(off)}")

js("new Promise(r => { const f = document.createElement('iframe'); f.id = 'f'; f.src = '/cover.html'; f.onload = () => r(1); document.body.append(f); })")
framed = read()
js("document.getElementById('f').remove(); 1")
check("iframe", same(framed, plain), show(framed))

def fullscreen(name, before):
    js("__SWIFT_PWA__.invoke('window.setFullscreen', { on: true }).then(() => 1)"); full = read(1.5)
    js("__SWIFT_PWA__.invoke('window.setFullscreen', { on: false }).then(() => 1)"); after = read(1.5)
    check(f"fullscreen, {name}", full["h"] >= full["screen"] - 1 and same(before, after), f"{show(full)}, then {show(after)}")

def field_at(before):
    x, y = js("(() => { const r = document.getElementById('field').getBoundingClientRect();"
              " return JSON.stringify([(r.left + r.width / 2) * devicePixelRatio, (r.top + r.height / 2) * devicePixelRatio]); })()")
    dy = 0 if before["top"] else js("(screen.height - innerHeight) * devicePixelRatio") * BAR_SHARE
    return int(x), int(y + dy)

def keyboard(name, before):
    # A real tap: a page can't open the keyboard by focusing a field itself.
    subprocess.run(["adb", "shell", "input", "tap", *map(str, field_at(before))], check=True)
    up = read(2)
    bottom = js("document.getElementById('field').getBoundingClientRect().bottom")
    subprocess.run(["adb", "shell", "input", "keyevent", "KEYCODE_BACK"], check=True)
    down = read(1.5)
    check(f"keyboard, {name}", up["h"] < before["h"] - 100 and bottom <= up["h"] and up["bottom"] == 0 and same(before, down),
          f"{show(up)}, field ends at {bottom:g}, then {show(down)}")
    return up["h"]

# How much of the space the bars take is above the page: where a tap lands.
BAR_SHARE = cover["top"] / (cover["top"] + cover["bottom"])
fullscreen("plain", plain)
keyboard("plain", plain)
cover = go("cover.html")
fullscreen("cover", cover)
covered = keyboard("cover", cover)

def dark_icons():
    # Our window's block, up to the next one's.
    dump = subprocess.run(["adb", "shell", "dumpsys", "window", "windows"], capture_output=True, text=True).stdout
    block = dump.split(f"{pkg}/{pkg}.MainActivity}}:", 1)
    if len(block) < 2:
        sys.exit("the app's window isn't in `dumpsys window`")
    appearance = re.search(r"apr=(.+)", block[1].split("Window #", 1)[0])
    if not appearance:
        return False  # printed only when something in it is set
    # Names on some builds, a hex mask on others: WindowInsetsController's
    # APPEARANCE_LIGHT_STATUS_BARS is 0x8.
    value = appearance.group(1).strip()
    return bool(int(value, 16) & 0x8) if re.fullmatch("[0-9a-f]+", value) else "LIGHT_STATUS_BARS" in value

def theme(*metas):
    tags = "".join(f'<meta name="theme-color" content="{c}"{m}>' for c, m in metas)
    js("document.querySelectorAll('meta[name=theme-color]').forEach(m => m.remove());"
       f" document.head.insertAdjacentHTML('beforeend', '{tags}'); 1")
    time.sleep(0.6)
    return dark_icons()

# The app sets no colour, so its own icons are dark.
icons = [
    ("none", theme(), True),
    ("dark", theme(("#1e3a8a", "")), False),
    ("light", theme(("#fde68a", "")), True),
    ("dark, as oklch", theme(("oklch(0.3 0.1 260)", "")), False),
    ("invalid, then dark", theme(("nonsense", ""), ("#1e3a8a", "")), False),
    ("dark for another scheme, then light", theme(("#1e3a8a", ' media="not all"'), ("#fde68a", "")), True),
    ("mid-tone green", theme(("#00b100", "")), True),
]
check("icons, cover", all(got == want for _, got, want in icons),
      "; ".join(f"{name}: {'dark' if got else 'light'}" for name, got, _ in icons))
# A query whose answer changes under the page: the keyboard makes it short.
# Halfway between the two heights, which no fixed number is on every device.
limit = round((cover["h"] + covered) / 2)
tall = theme(("#1e3a8a", f' media="(min-height: {limit}px)"'), ("#fde68a", ""))
subprocess.run(["adb", "shell", "input", "tap", *map(str, field_at(cover))], check=True)
time.sleep(2)
short = dark_icons()
subprocess.run(["adb", "shell", "input", "keyevent", "KEYCODE_BACK"], check=True)
time.sleep(1.5)
again = dark_icons()
check("icons, media", (tall, short, again) == (False, True, False),
      f"tall page: {'dark' if tall else 'light'}; short: {'dark' if short else 'light'}; tall: {'dark' if again else 'light'}")
theme(("#1e3a8a", ""))
go("index.html")
after = dark_icons()
themed = theme(("#1e3a8a", ""))
check("icons, plain", after and themed, f"after a dark covering page: {'dark' if after else 'light'};"
      f" with a dark theme-color of its own: {'dark' if themed else 'light'}")
sys.exit(0 if all(results) else 1)
PY
