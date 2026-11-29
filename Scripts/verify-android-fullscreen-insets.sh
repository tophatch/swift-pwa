#!/usr/bin/env bash
#
# Check, on an Android device, that leaving fullscreen gives the page back the
# insets it had before: `env(safe-area-inset-top)` and
# `--swiftpwa-bar-top-offset` read the same after `window.setFullscreen(false)`
# as they did before `setFullscreen(true)`.
#
# Runs against an app already installed on the device: any debuggable app
# built by this checkout's CLI (`swift-pwa deploy --target android` from the
# app's directory). It is cold-started, taken fullscreen and back over the
# WebView's DevTools socket (Scripts/android-cdp-eval.py), and read at each
# step.
#
# The control is the fullscreen reading: the screen must have a cutout Android
# declares on the top edge, so that fullscreen gives the page a top inset to
# keep. A screen without one reads 0px throughout and proves nothing; the
# script says so and fails. On a Galaxy Z Fold that means the cover screen.
#
# Usage:
#   Scripts/verify-android-fullscreen-insets.sh [-s <adb-serial>] <package>
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERIAL_ARGS=()
if [[ "${1:-}" == "-s" ]]; then
    SERIAL_ARGS=(-s "$2")
    shift 2
fi
PACKAGE="${1:?usage: $0 [-s <adb-serial>] <package>}"

adb ${SERIAL_ARGS[@]+"${SERIAL_ARGS[@]}"} shell input keyevent KEYCODE_WAKEUP
adb ${SERIAL_ARGS[@]+"${SERIAL_ARGS[@]}"} shell am force-stop "$PACKAGE"
ACTIVITY="$(adb ${SERIAL_ARGS[@]+"${SERIAL_ARGS[@]}"} shell cmd package resolve-activity --brief \
    -a android.intent.action.MAIN -c android.intent.category.LAUNCHER "$PACKAGE" | tr -d '\r' | tail -1)"
adb ${SERIAL_ARGS[@]+"${SERIAL_ARGS[@]}"} shell am start -W -n "$ACTIVITY" >/dev/null
sleep 3

read -r -d '' ROUND_TRIP <<'JS' || true
(async () => {
  const inset = () => {
    const probe = document.createElement('div');
    probe.style.cssText = 'position:fixed;padding-top:env(safe-area-inset-top)';
    document.body.append(probe);
    const value = getComputedStyle(probe).paddingTop;
    probe.remove();
    return value;
  };
  const bar = () => getComputedStyle(document.documentElement)
    .getPropertyValue('--swiftpwa-bar-top-offset').trim();
  const read = () => [innerWidth + 'x' + innerHeight, inset(), bar()].join(' ');
  const settle = () => new Promise(resolve => setTimeout(resolve, 1500));
  const before = read();
  await __SWIFT_PWA__.invoke('window.setFullscreen', { on: true });
  await settle();
  const fullscreen = read();
  await __SWIFT_PWA__.invoke('window.setFullscreen', { on: false });
  await settle();
  return [before, fullscreen, read()].join('|');
})()
JS

RESULT="$(python3 -I "$REPO/Scripts/android-cdp-eval.py" ${SERIAL_ARGS[@]+"${SERIAL_ARGS[@]}"} "$PACKAGE" "$ROUND_TRIP" | tr -d '"')"
IFS='|' read -r BEFORE FULLSCREEN AFTER <<<"$RESULT"
echo "before:     $BEFORE   (viewport, env(safe-area-inset-top), --swiftpwa-bar-top-offset)"
echo "fullscreen: $FULLSCREEN"
echo "after:      $AFTER"

read -r _ FS_INSET FS_BAR <<<"$FULLSCREEN"
if [[ "$FS_INSET" == "0px" && "$FS_BAR" == "0px" ]]; then
    echo "INCONCLUSIVE: fullscreen gave the page no top inset — this screen declares no top cutout." >&2
    exit 2
fi
if [[ "$BEFORE" != "$AFTER" ]]; then
    echo "FAIL: the page reads differently after leaving fullscreen." >&2
    exit 1
fi
echo "PASS"
