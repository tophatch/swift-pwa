#!/usr/bin/env bash
#
# Check, on an Android device, that Swift can call into the app's Kotlin bridge
# while the Activity is replacing it.
#
# Every `onResume` hands the native side a new reference to the bridge and drops
# the old one, the one right after a cold launch included. A call that had read
# the old one and not used it yet aborted the process ("jobject is an invalid
# global reference … (deleted reference)", or "can't call void … on null
# object").
#
# Builds a fresh `swift-pwa init` app against this checkout that calls the
# bridge from several tasks without pause, then sends it to the background and
# back, and cold-launches it. The race is a matter of luck, so the pass only
# means something beside a run that fails: `--released` builds the same app
# with the last release.
#
# Usage:
#   Scripts/verify-android-bridge-race.sh -s <adb-serial> [--rounds 25] [--released] [-k]
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERIAL="${ANDROID_SERIAL:-}"; ROUNDS=25; RELEASED=0; KEEP=0
while [ $# -gt 0 ]; do
    case "$1" in
        -s) SERIAL="$2"; shift 2 ;;
        --rounds) ROUNDS="$2"; shift 2 ;;
        --released) RELEASED=1; shift ;;
        -k) KEEP=1; shift ;;
        *) echo "usage: $0 -s serial [--rounds n] [--released] [-k]" >&2; exit 2 ;;
    esac
done
[ -n "$SERIAL" ] || { echo "pass a device with -s (see adb devices)" >&2; exit 2; }
export ANDROID_SERIAL="$SERIAL"
APP=BridgeRace; PKG=com.example.bridgerace
WORK="${TMPDIR:-/tmp}/swift-pwa-android-bridge-race-$SERIAL"
cleanup() { [ "$KEEP" -eq 1 ] || { adb uninstall "$PKG" >/dev/null 2>&1 || true; rm -rf "$WORK"; }; }
trap cleanup EXIT

rm -rf "$WORK"; mkdir -p "$WORK"
if [ "$RELEASED" -eq 1 ]; then
    gh release download --repo tophatch/swift-pwa --pattern "swift-pwa-macos-$(uname -m)" --dir "$WORK"
    CLI="$WORK/swift-pwa-macos-$(uname -m)"; chmod +x "$CLI"
else
    (cd "$REPO" && swift build --product swift-pwa >/dev/null)
    CLI="$REPO/.build/debug/swift-pwa"
fi
(cd "$WORK" && "$CLI" init "$APP" >/dev/null)
python3 - "$WORK/$APP" "$REPO" "$RELEASED" <<'PY'
import pathlib, re, sys
app, repo, released = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3] == "1"
if not released:
    manifest = app / "Package.swift"
    text, count = re.subn(r'\.package\(url: "https://github\.com/tophatch/swift-pwa", from: "[^"]+"\)',
                          f'.package(path: "{repo}")', manifest.read_text())
    assert count == 1, "the scaffold's package pin moved; this would test the released package"
    manifest.write_text(text.replace('package: "swift-pwa"', f'package: "{pathlib.Path(repo).name}"'))
source = app / "Sources" / app.name / "App.swift"
text, count = re.subn(r"(func configure\(_ ctx: any AppContext\) throws \{\n)", r"\1    startCalling()\n", source.read_text())
assert count == 1, "the scaffold's configure moved"
source.write_text("import Foundation\n" + text + '''
struct RaceArgs: Encodable, Sendable {}
struct RaceReply: Decodable, Sendable {}

/// Counts the calls Kotlin answered, and says so in the log: at the first, so a
/// launch can be seen to have got that far, and then at every 500th.
final class RaceReplies: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() {
        lock.lock()
        count += 1
        let now = count
        lock.unlock()
        if now == 1 { swiftPWALog("BRIDGERACE first") }
        if now % 500 == 0 { swiftPWALog("BRIDGERACE 500") }
    }
}

/// Calls the bridge without pause. No plugin answers to the name, so Kotlin
/// replies with an error that names it, which a call that never got there
/// doesn't. The replies come from the UI thread, so a loop that waited for them
/// would never be mid-call while that thread is in `onResume`.
func startCalling() {
    #if os(Android)
        let replies = RaceReplies()
        for _ in 0 ..< 4 {
            Thread {
                while true {
                    Task.detached {
                        do {
                            _ = try await AndroidRPC.call("race.none", RaceArgs(), as: RaceReply.self)
                        } catch {
                            if "\\\\(error)".contains("race.none") { replies.add() }
                        }
                    }
                    Thread.sleep(forTimeInterval: 0.0003)
                }
            }.start()
        }
    #endif
}
'''.replace("\\\\", "\\"))
PY
(cd "$WORK/$APP" && "$CLI" deploy --target android --android-abis arm64-v8a > "$WORK/deploy.log" 2>&1) || true
grep -q "Installed on\|Deployed to" "$WORK/deploy.log" || { tail -30 "$WORK/deploy.log" >&2; exit 1; }

adb shell input keyevent KEYCODE_WAKEUP
# From the events log, where a crash reads the same whatever ART called it.
crashes() { adb logcat -d -b events 2>/dev/null | grep -c "am_crash.*$PKG.*Native crash" || true; }
clear_logs() { adb logcat -b main,events,crash -c 2>/dev/null || true; }
clear_logs
# On the device, so a round costs one resume and not four trips over adb.
adb shell "for i in \$(seq $ROUNDS); do am start -n $PKG/.MainActivity >/dev/null 2>&1; sleep 0.6; input keyevent KEYCODE_HOME; sleep 0.3; done"
warm=$(crashes)
calls=$(adb logcat -d -b main 2>/dev/null | grep -c "BRIDGERACE 500" || true)
clear_logs
# Each launch is left running until Kotlin has answered it once, so a launch that
# failed or was stopped too soon can't pass for one that survived.
answered=$(adb shell "n=0; for i in \$(seq $ROUNDS); do
    am force-stop $PKG; am start -W -n $PKG/.MainActivity >/dev/null 2>&1
    pid=\$(pidof $PKG); t=0
    while [ -n \"\$pid\" ] && [ \$t -lt 40 ]; do
        if logcat -d -b main --pid=\$pid -s swift-pwa:I | grep -q 'BRIDGERACE first'; then n=\$((n+1)); break; fi
        sleep 0.1; t=\$((t+1))
    done
    sleep 0.3
done; echo \$n" | tr -d '\r')
cold=$(crashes)

status=0
check() { if [ "$2" -eq 1 ]; then echo "PASS  $1 - $3"; else echo "FAIL  $1 - $3"; status=1; fi; }
check "Kotlin was answering calls (control)" "$([ "$calls" -gt 0 ] && echo 1 || echo 0)" "at least $((calls * 500)) calls"
check "back to the front" "$([ "$warm" -eq 0 ] && echo 1 || echo 0)" "$warm crashes in $ROUNDS resumes"
check "every cold launch was calling the bridge (control)" "$([ "$answered" -eq "$ROUNDS" ] && echo 1 || echo 0)" "$answered of $ROUNDS"
check "cold launch" "$([ "$cold" -eq 0 ] && echo 1 || echo 0)" "$cold crashes in $ROUNDS launches"
exit $status
