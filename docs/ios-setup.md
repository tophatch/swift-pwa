# swift-pwa on iOS (WKWebView + UIScene)

Tested target: iOS 26 Simulator and iOS 18.0+ devices, Xcode 26.x on
macOS 15. JS↔Swift bridge round-trip verified end-to-end on the
iPhone 16 Simulator running iOS 26.4.

> iOS builds always go through `xcodebuild`, not `swift build --triple`.
> Apple doesn't ship a Swift SDK that SwiftPM can cross-compile against
> for iOS — the manifest needs to compile for the host (macOS) while
> targets compile for iOS, and only Xcode handles that split cleanly.

## 1. Toolchain + iOS Simulator runtime

You need the full Xcode (not just the command-line tools) **plus** the
matching iOS Simulator runtime. The runtime is what trips most people
up: `xcodebuild` will reject `-destination 'generic/platform=iOS
Simulator'` until it's installed.

```bash
xcodebuild -version                              # expect Xcode 26+
xcrun simctl list runtimes | grep iOS            # at least one row
```

If `simctl list runtimes` returns no iOS rows, install one via
**Xcode → Settings → Platforms → iOS** (or `xcodebuild -downloadPlatform iOS`).

## 2. Build for the simulator

Install the prebuilt CLI from the latest GitHub release if you haven't
already (Apple silicon shown — swap to `swift-pwa-macos-x86_64` on
Intel):

```bash
curl -L https://github.com/tophatch/swift-pwa/releases/latest/download/swift-pwa-macos-arm64 \
    -o /usr/local/bin/swift-pwa
chmod +x /usr/local/bin/swift-pwa
```

Then scaffold and build:

```bash
swift-pwa init MyApp
cd MyApp

# Replace the placeholder dependency with whatever you actually want
# (a path: dependency for local dev, or a github URL with a tag).
$EDITOR Package.swift

swift-pwa build --target ios --simulator
# → build/ios-simulator/MyApp.app  (universal arm64 + x86_64 simulator slices)
```

If you're working from a swift-pwa checkout (or pinning to an
unreleased commit) substitute `swift run --package-path
/path/to/swift-pwa swift-pwa …` for `swift-pwa …`.

Under the hood the bundler:

1. Runs `xcodebuild -scheme MyApp -workspace . -destination
   'generic/platform=iOS Simulator' -configuration Release` against
   the SwiftPM-generated workspace. `--configuration debug` switches
   that to `Debug`, which is what compiles the app driver in (below).
2. Wraps the resulting Mach-O + SwiftPM resource bundles + your
   `web/` directory into `MyApp.app` with a generated `Info.plist`.
3. Adhoc-codesigns the `.app` so the simulator will accept it.

## 3. Install + launch on the simulator

```bash
# Boot whichever device you want — list them with: xcrun simctl list devices
xcrun simctl boot "iPhone 16" 2>/dev/null || true
open -a Simulator                               # bring up the window
xcrun simctl install booted build/ios-simulator/MyApp.app
xcrun simctl launch --console-pty booted com.example.myapp
```

`--console-pty` pipes stdout/stderr from the app back to your terminal,
which is invaluable for debugging the bridge. Drop it once things work.

To watch the WebKit logs live:

```bash
xcrun simctl spawn booted log stream --predicate 'processImagePath CONTAINS "MyApp"'
```

To attach Safari Web Inspector for the page running inside your app:
**Safari → Develop → Simulator → MyApp → index.html**. (Enable Web
Inspector once via Safari → Settings → Advanced → Show features for web
developers.)

### Driving the simulator (`swift-pwa drive --simulator`)

The simulator shares the host's network stack, so the app's driver
socket is reachable from your terminal — everything `drive` does on
macOS works here, against a real iOS `WKWebView` with a real device
viewport and real safe areas:

```bash
swift-pwa drive eval --simulator "getComputedStyle(document.body).paddingTop"
swift-pwa drive shot --simulator --route "/reader.html?id=42" reader.png
swift-pwa drive info --simulator          # what this backend can and can't do
```

One command owns the whole loop: it builds **debug** (the control
socket is compiled into debug builds only), installs, launches with the
driver enabled, reads the port and per-launch token off the app's
console, runs the verb, and terminates the app. Add
`--device "iPad Pro 13-inch (M4)"` to pick a simulator; without it,
a booted one wins, else the first one of the newest installed iOS version.

What doesn't work: **synthetic input** (`click` / `type` / `scroll`).
iOS has no public API for injecting events into a `WKWebView`, and
`drive info` reports `input.pointer: false` rather than pretending.
Dispatch from the page instead (`drive eval
"document.querySelector('#save').click()"`).

A **physical device** can be driven too — `drive --target ios`, over a USB
cable — see [Driving a physical device](#driving-a-physical-device). Reach for
the simulator for fast layout iteration, and the device for what only a device
can tell you.

## 4. Build for a real device

A device install needs two things a simulator build doesn't: an embedded
**provisioning profile** (`embedded.mobileprovision`) whose
`ProvisionedDevices` lists your device's UDID, and a code signature carrying
**entitlements** (`application-identifier`, `get-task-allow`, …). Without
both, the install succeeds but launch is denied (*"invalid code signature,
inadequate entitlements or its profile has not been explicitly trusted"*).

So `swift-pwa build --target ios` for a device **fails fast** unless you sign
it — it won't emit an `.ipa` that looks installable but can't launch. Pass
`--sign`, plus a profile and entitlements:

```bash
swift-pwa build --target ios \
  --sign "Apple Development: you@example.com (TEAMID)" \
  --provisioning-profile path/to/app.mobileprovision \
  --entitlements path/to/app.entitlements
# → build/ios/MyApp.ipa  (profile embedded, signed with entitlements)
```

The bundler runs the `xcodebuild` phase **unsigned** (`CODE_SIGNING_ALLOWED=NO`)
and does *all* signing afterward on the assembled `.app`: it embeds the
profile, signs the nested resource bundles, then signs the app with your
entitlements (`--generate-entitlement-der`). Building unsigned matters — the
product is a SwiftPM target, which `xcodebuild` can't auto-provision, so
passing a signing identity to the build phase would fail with *"requires a
development team"* before the post-assembly signing runs. Because we sign
after assembly, **no `DEVELOPMENT_TEAM` or `.xcodeproj` is needed** — a
free-personal-team identity works. Run `swift-pwa doctor --target ios` first —
it checks for a valid signing identity and flags the classic missing **Apple
WWDR intermediate** (a cert that's present but untrusted won't sign).

### `--team`: fewer flags when you already have signing set up

If you've already got Xcode-managed signing (an identity in your keychain and
an installed provisioning profile for the app's bundle id — see below), pass
just your 10-character **Team ID** and swift-pwa fills in the rest:

```bash
swift-pwa build --target ios --team ABCDE12345
# → finds a matching installed .mobileprovision,
#   derives entitlements from it, and signs with the
#   certificate it lists.
```

It only fills the inputs you didn't pass — any explicit `--sign` /
`--provisioning-profile` / `--entitlements` wins. For a **paid** team it finds an
installed portal profile; if none matches it says so and you fall back to the
explicit flags. Find your Team ID with `security find-identity -v -p codesigning`
(the `(……)` suffix) or in the Apple Developer portal.

**Two certificates can share a name.** A new certificate has the same name as the
one it replaces, and the keychain keeps the old one, revoked or not. `codesign`
refuses a name that matches both (`ambiguous (matches …)`). `--team` avoids that: it
picks the certificate the profile lists and passes `codesign` its SHA-1. With an
explicit `--sign`, pass the SHA-1 that `security find-identity -v -p codesigning`
prints in place of the name.

**The target device is part of the match.** A development profile lists the
devices it was minted for, and the OS refuses it on any other — `0xe8008012`,
*"This provisioning profile cannot be installed on this device"*, at the very
last step of an install, which reads like a signing problem when the profile is
in fact correct and current. So when the build knows which device it's for
(`swift-pwa deploy --target ios`, or `build` with `--device` /
`--allow-provisioning-registration`), a profile whose `ProvisionedDevices`
doesn't list it is treated exactly like no profile at all: it's named in the
output and the build falls through to minting one that does. A plain `build`
with no device in view filters nothing.

#### Free personal teams

A **free personal team** has no portal profile to find. Add
`--allow-provisioning-registration` and swift-pwa mints one for you:

```bash
swift-pwa build --target ios --team ABCDE12345 --allow-provisioning-registration
# or, in one step onto the device:
swift-pwa deploy --target ios --team ABCDE12345 --allow-provisioning-registration
```

When `--team` finds no installed profile, this builds a **throwaway one-file app
project** with your app's bundle id against a target device (the sole connected
one, or `--device <udid|name>`) using `xcodebuild -allowProvisioningUpdates
-allowProvisioningDeviceRegistration` — so Xcode registers the device, creates
the App ID, and emits a profile — then signs your real app with it. The flag name
echoes `xcodebuild`'s own consent flag; it's the one step that touches Apple's
portal, so it's opt-in. macOS-only. First time on a new Apple ID, you may need to
accept the free-team agreement by building any app to the device from Xcode once.

Find your free team's 10-char Team ID in Xcode → Settings → Accounts (select the
Apple ID → the Personal Team row), or read it from
`defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier` (the entry
with `isFreeProvisioningTeam = 1`).

Two Apple constraints on **free** teams (not swift-pwa limits) worth knowing:

- **7-day profile expiry.** The minted profile lasts a week; re-run when it
  lapses (the app stops launching).
- **3 apps per device.** A device can hold at most **three** apps signed with a
  free profile at once. A fourth install fails with `ApplicationVerificationFailed`
  / "reached the maximum number of installed apps using a free developer profile"
  — delete a free-provisioned app from the device and retry.
- **A profile is minted per device.** Deploying the same app to a second test
  device needs a second profile; the first one can't cover it. swift-pwa mints
  it for you (see the device-matching note above) rather than embedding the
  first and failing at install time.

> **Note on the signing identity.** A free team's "Apple Development" certificate
> often shows a *different* 10-char id in its name than the team id you pass —
> swift-pwa matches the identity to the profile's embedded certificate (not the
> name), so `--team <freeTeamID>` resolves the right one automatically.

### Getting a profile + entitlements

A SwiftPM executable target isn't an app product type, so `xcodebuild`
won't auto-provision it. Two ways to obtain the profile:

- **Paid team / CI:** download a profile from the Apple Developer portal (or
  `fastlane sigh`), and extract its entitlements:
  `security cms -D -i app.mobileprovision > p.plist && /usr/libexec/PlistBuddy -x -c 'Print :Entitlements' p.plist > app.entitlements`.
- **Personal (free) team:** let swift-pwa mint the profile —
  `--team <TEAMID> --allow-provisioning-registration` (see
  [Free personal teams](#free-personal-teams) above). After the first install, trust the developer profile on the device
  once (Settings → General → VPN & Device Management). If you'd rather do it by
  hand, build a one-file throwaway app target with the **same bundle id** in
  Xcode once with *Automatically manage signing* and reuse the emitted
  `embedded.mobileprovision` with the explicit flags.

Then install with `xcrun devicectl device install app build/ios/MyApp.ipa` (or
`swift-pwa deploy --target ios …`). Alternatively, just run from Xcode
(`xed Package.swift` → pick your device → *Run*) and let it manage signing.

For TestFlight / App Store distribution, `xcodebuild archive` →
`xcodebuild -exportArchive -exportOptionsPlist ...` is still the canonical
chain (a CLI wrapper is a later follow-up).

### When the install itself fails

A device paired over the network can drop its connection while the signed build
runs, and the install that follows fails with CoreDeviceError 4000 — "The device
disconnected immediately after connecting", or "A connection to this device
could not be established". Running the same install again straight away
succeeds, so `deploy` and `drive` retry it once, printing:

```text
swift-pwa: the connection to <device> dropped; retrying the install once.
```

It's intermittent rather than a timeout: on an idle network-paired iPad, one
install in 18 failed this way, after five idle minutes, while others after five,
seven and ten went through.

Any other install failure, or a second drop, stops the deploy with `devicectl`'s
own reason and says the build is intact. Nothing needs rebuilding: fix the
device side, then re-run the same command with `--no-build`. A USB cable avoids
the network transport altogether.

### When `deploy` installs but the app doesn't launch

`swift-pwa deploy --target ios` installs and then launches. A refused *launch*
doesn't fail the deploy — the app is on the device, and every cause is fixed on
the device itself and retried with `--no-build` — so the last line says which of
the two happened:

```
Deployed to <device>.                                  # installed and running
Installed on <device>; the app is not running.         # installed, launch refused
```

The line above it is `devicectl`'s own reason, not a guess. The two you'll meet
most:

- **The screen is locked.** iOS won't foreground an app onto a locked screen, and
  it won't bring the pairing tunnel up for a device that hasn't been unlocked
  since it booted. Unlock it and re-run with `--no-build`.
- **The developer isn't trusted yet.** Only on the first install of a
  development or free-team build: Settings → General → VPN & Device Management →
  (your Apple account) → Trust. `deploy` adds that instruction when `devicectl`
  reports it.

The exit status is 0 either way, because installing without launching is a
legitimate outcome — script against the artifact or a subsequent `drive` call
rather than against the exit code.

### Driving a physical device

`swift-pwa drive --target ios` runs the whole loop against a real iPhone or
iPad — build, sign, install, launch, drive, tear down:

```bash
swift-pwa drive info   --target ios --team ABCDE12345
swift-pwa drive eval   --target ios --team ABCDE12345 "document.title"
swift-pwa drive shot   --target ios --team ABCDE12345 ipad.png
```

It takes the same signing options as `build` and `deploy` (`--team`, `--sign`,
`--provisioning-profile`, `--entitlements`,
`--allow-provisioning-registration`), and `--device <name|udid>` picks one when
several are attached. `--simulator` still selects the simulator.

Three things are worth knowing, because each one fails in a way that doesn't
point at itself:

- **It needs a USB cable.** The control socket listens on the *device's*
  `127.0.0.1`, and nothing in `devicectl` forwards a port — it has no
  networking verb at all. The relay is `usbmuxd`, and only its USB transport
  dials the device's loopback from the inside; a Wi-Fi-paired device isn't
  reachable that way. Installing and launching work fine over Wi-Fi, so a
  device that deploys happily can still refuse to be driven. A **charge-only
  USB-C cable** looks identical to no cable at all — check with
  `ioreg -c IOUSBHostDevice -r -w 0`, which lists nothing if the link carries
  no data.

- **The app must stay frontmost.** On desktop the whole point of the driver is
  that a backgrounded, occluded window still drives correctly. iOS suspends an
  app that isn't frontmost, and a verb sent to a suspended app **doesn't
  fail — it waits**, then completes the moment the app comes forward. A run
  that looks hung is usually an app that went to the background.

- **It's a debug build, so the app must be trusted once.** A development-signed
  app won't launch until the developer is trusted on the device (Settings →
  General → VPN & Device Management). Until then the launch is refused and the
  driver never announces a port.

## 5. Sideloading for personal testing

If you have a paid Apple Developer account but don't want to use Xcode's
Run button (e.g. CI):

```bash
xcodebuild archive \
    -scheme MyApp \
    -workspace . \
    -archivePath build/MyApp.xcarchive \
    -destination 'generic/platform=iOS' \
    -allowProvisioningUpdates

xcodebuild -exportArchive \
    -archivePath build/MyApp.xcarchive \
    -exportOptionsPlist ExportOptions.plist \
    -exportPath build/

# Install via libimobiledevice (`brew install libimobiledevice`).
ideviceinstaller -i build/ios/MyApp.ipa
```

A minimal `ExportOptions.plist` for ad-hoc distribution:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
    "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>development</string>
    <key>teamID</key>
    <string>TEAMID1234</string>
</dict>
</plist>
```

## 6. Auto-updates (enterprise / ad-hoc)

The App Store handles updates for store-distributed apps automatically;
swift-pwa's auto-updater on iOS targets the **enterprise** (Apple
Developer Enterprise Program, `Distribution: <Org Name>` certificate)
and **ad-hoc** (provisioning profile lists specific UDIDs) paths,
which Apple lets users install via `itms-services://` URLs the
system installer trusts.

The contract is: the manifest entry under `ios-aarch64-enterprise`
points at the **install-manifest plist** on your server (not the
`.ipa`). The runtime opens
`itms-services://?action=download-manifest&url=<plist-url>`; the
system pulls the plist, downloads the `.ipa` it references, validates
the signing chain, and installs in place. No Ed25519 key is required
on the swift-pwa side because Apple's signing chain is what's being
trusted.

Wire it the same way as macOS — pass `nil` for `publicKey`:

```swift
import SwiftPWA

ctx.use(UpdaterPlugin(AppleUpdater(
    endpoint: URL(string: "https://updates.example.com/{{target}}/{{current_version}}")!,
    publicKey: nil
)))
```

Sample manifest entry your server returns (the JSON manifest fetched
from `endpoint`):

```json
{
  "version": "0.4.0",
  "platforms": {
    "ios-aarch64-enterprise": {
      "url": "https://updates.example.com/HelloPWA-0.4.0-manifest.plist",
      "signature": ""
    }
  }
}
```

And the install-manifest plist that `url` points at (Apple's format):

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>items</key>
    <array>
        <dict>
            <key>assets</key>
            <array>
                <dict>
                    <key>kind</key><string>software-package</string>
                    <key>url</key>
                    <string>https://updates.example.com/HelloPWA-0.4.0.ipa</string>
                </dict>
            </array>
            <key>metadata</key>
            <dict>
                <key>bundle-identifier</key><string>com.example.hellopwa</string>
                <key>bundle-version</key><string>0.4.0</string>
                <key>kind</key><string>software</string>
                <key>title</key><string>HelloPWA</string>
            </dict>
        </dict>
    </array>
</dict>
</plist>
```

Both the JSON manifest and the install-manifest plist must be served
over HTTPS. The `.ipa` itself can be HTTP-redirected from the plist's
`software-package` URL but the plist URL given to `itms-services://`
must be HTTPS — iOS rejects http manifests outright.

## More than one window on iPad

Off by default, as on macOS, where the user can't open a second copy of an
app's window. An app built around one window has nothing sensible to show in a
second, and with multiple scenes declared iPadOS offers "New Window" for every
app. Turn it on in `pwa.json`:

```json
"ios": { "multiple_windows": true }
```

That sets `UIApplicationSupportsMultipleScenes`, and then:

- **`ctx.createWindow` opens a window beside the others.** A window is a
  scene's, and a scene is the system's to make, so the runtime asks iPadOS for
  one and pairs it with the window that asked, by id. The tutorial's pattern,
  a command of your own that calls `ctx.createWindow`, works unchanged (see
  [Multi-window apps](tutorials/multi-window-apps.md)). Windows created in
  `configure` beyond the first open at every launch, beside any window iPadOS
  brings back, so open secondary windows on demand instead.
- **A window the system opens shows the app's main page.** "New Window" in the
  Dock or the app switcher opens a scene nothing asked for. It gets a window
  built from the first `WindowConfig` the app created.
- **A window the system brings back shows the page it last showed.** iPadOS
  restores an app's windows when it relaunches, and reconnects a background
  window it disconnected to reclaim memory. The page is recorded on the scene's
  session when the window goes to the background, and only a page of the
  app's own comes back: the same bundle, or the same site for a `.remote`
  window. The route is all that's restored; the page's own state is the page's
  to keep.
- **Closing a window from the system UI gets the full close.** The web view
  outlives its scene, so the page still runs `visibilitychange` and
  `pagehide` off screen, what it posts finishes, and `beforeClose(.window)`
  runs, as for `window.close`. A window iPadOS reclaims for memory is closed
  the same way, and comes back as a new window with a new id.
- **`window.focus` brings another window's scene forward.**

iPhone shows one scene at a time whatever `pwa.json` says, so there a second
`ctx.createWindow` throws (`E_UNIMPLEMENTED`) rather than handing back a window
that can never appear. The same goes for an iPad app without the flag.

## Links out of the app, and JavaScript dialogs

Same behaviour as macOS, through the same shared policy — see
[docs/macos-setup.md](macos-setup.md#links-out-of-the-app-and-javascript-dialogs)
for the reasoning and [docs/javascript-api.md](javascript-api.md#systemopenurl--hand-a-url-to-the-operating-system)
for the API. Two iOS specifics:

- **The panels are `UIAlertController`s**, presented from the nearest
  view controller up the webview's responder chain rather than the
  window's root — so an app that hosts the webview inside its own
  controller hierarchy still gets a dialog while something else is
  modal.
- **`canOpenURL` is deliberately not consulted.** It requires every
  scheme to be listed in `LSApplicationQueriesSchemes` and returns
  `false` for anything absent, so preflighting with it would turn a
  declared scheme into a silent refusal. `UIApplication.open` needs no
  such declaration, and its own answer is what `system.openURL` reports
  as `opened`.

Before this, a non-`http` scheme happened to work on iOS — WebKit hands
a URL it can't load to the system — while the same click did nothing at
all on macOS, and an `http` link loaded in place and stranded the app on
both. Both routes now go through the same declaration.

## Video: inline, fullscreen and picture in picture

A `<video>` plays **inline**, in its place on the page, on iPhone as well
as iPad. A `WKWebView` on iPhone defaults to the opposite: every video
leaves the page to play full screen and `playsinline` is ignored, which
takes the app's own controls and layout with it. swift-pwa turns inline
playback on. A page that wants full screen asks for it per element with
`requestFullscreen()` or `webkitEnterFullscreen()`. Element fullscreen is on too,
so `document.fullscreenEnabled` is `true`.

Picture in picture is on wherever iOS offers it, with nothing to configure:

- **iPhone:** available. Measured on an iPhone 17 Pro: a tap on a button
  calling `requestPictureInPicture()` resolved, and the clip moved to
  picture in picture and kept playing. That needed no audio background
  mode. The iPhone *simulator* reports picture in picture unsupported and
  rejects the request with `NotSupportedError`, so don't conclude anything
  about an iPhone from it.
- **iPad:** available. On the simulator, `webkitSupportsPresentationMode('picture-in-picture')`
  answers `true` with or without an audio background mode.

Picture in picture needs a user gesture, so `drive eval` can't start it on
iOS: iOS has no synthetic input to supply one, on a device or the simulator.
A person's tap during a long-running `drive eval` that waits for the page's
result is how it was measured.

## Text selection: the page's items and the selection gesture

`selection.setActions` puts the page's items in the edit menu that appears
beside a selection, ahead of the system's Copy, Look Up and the rest.
Choosing one leaves the selection in place for the page to read.

`selection.subscribe` reports when a selection gesture begins and ends, which
the page can't see for itself: once WebKit takes a finger for a selection
handle, the page gets its `touchstart` and nothing after, and that touch's
`touchend` arrives only with the next touch. A gesture recognizer on the web
view watches every finger without taking part, so `ended` arrives as the
finger lifts. Whether a touch is a selection gesture comes from two signals:
WebKit hides the edit menu when a handle is picked up, and a finger held still
for half a second is a long press. A long press reports `began` before the
selection appears, including one away from text, so read the selection rather
than inferring it. A scroll also hides the menu, but the scroll view is
already dragging by then, so a scroll reports nothing. Measured on an
iPhone 17 Pro.

## Deep links into the app (`url_schemes`)

The inbound direction. Declaring the top-level `url_schemes` key generates
`CFBundleURLTypes` in the `Info.plist`, and a URL the OS routes to the app —
via `scene(_:openURLContexts:)` warm, or the
`connectionOptions.urlContexts` drain at cold launch — reaches the page on the
`app.openURL` channel. See
[docs/tutorials/receiving-deep-links.md](tutorials/receiving-deep-links.md).

```json
"url_schemes": ["myapp"]
```

Two iOS-specific things to expect:

- **iOS asks the user first, once.** A link arriving from an unverified source
  (`xcrun simctl openurl`, another app) raises an **"Open in *MyApp*?"**
  confirmation before the app launches. That's the OS, not the runtime; it is
  remembered after the first approval, and it does not appear when the app
  opens its *own* scheme via `system.openURL`.
- **A file URL still goes to `app.openFile`.** The scene delegate splits the
  arriving contexts by kind rather than filtering, so a document keeps its
  security-scoped grant and a deep link gets its own channel.
- **An OAuth callback does *not* arrive here.** `auth.authorize` uses
  `ASWebAuthenticationSession` on iOS, which routes the redirect straight back to
  the session rather than through `openURL` — so it never touches this channel
  and nothing else listening on it can see the authorization code (asserted on a
  real device by `Scripts/verify-oauth-ios.sh`). Declare the scheme in
  `url_schemes` all the same: the session's `callbackURLScheme` is what the OS
  matches, and an undeclared one never returns. See [docs/auth.md](auth.md).
- **A sign-in started too early fails with an opaque error.**
  `ASWebAuthenticationSession` refuses any anchor whose scene isn't
  `.foregroundActive`, and a freshly launched app is `.foregroundInactive` for a
  moment — so an `auth.authorize` fired from a startup path, or straight off a
  deep link, used to fail with "The operation couldn't be completed. (…error
  3.)" and nothing else. The runtime now waits briefly for a presentable scene,
  and when it still can't present it appends what the anchor actually was
  (`scenes=[…] windows=… key=…`) to the message, because Apple's own text names
  neither the window nor the reason.

## The app's user-visible folder, and why it doesn't outlive the app

`app.documentsDir` / `ctx.documentsDirectory()` resolve to the app's own
`Documents` container on iOS, which is the folder `UIFileSharingEnabled` +
`LSSupportsOpeningDocumentsInPlace` expose in the Files app. It is a real path,
so it serves and streams like anywhere else.

**It reports `survivesUninstall: false`, and that is the truth rather than a
limitation we could code around.** On iOS the visible Documents folder is
*inside* the app container, and deleting the app deletes it. Every other
platform this runtime targets answers `true`. An app that reads the flag can
offer an export before the user uninstalls, rather than implying a permanence
the platform won't provide.

### iCloud is the upgrade, and it needs a paid team

The iOS answer to "files the user keeps" is an iCloud Drive folder, declared
with `NSUbiquitousContainers`. **swift-pwa does not do this for you**, because
it cannot be reached — let alone verified — from the free personal team the rest
of this guide assumes: a free team cannot create an iCloud container at all.

What it takes, so an app with a paid team can decide for itself:

1. **An iCloud container identifier**, `iCloud.<bundle-id>`, created under
   Identifiers → iCloud Containers in the developer portal, and associated with
   the App ID. Note that **a container cannot be deleted once created** — Apple
   keeps the identifier on the team permanently.
2. **The iCloud capability on the App ID**, with *iCloud Documents* enabled.
   This **invalidates existing provisioning profiles for that App ID**, which
   have to be regenerated — so do it on a new App ID rather than on one a
   shipping app uses.
3. **Entitlements** in the signed app:
   `com.apple.developer.icloud-container-identifiers` =
   `["iCloud.$(CFBundleIdentifier)"]` and
   `com.apple.developer.icloud-services` = `["CloudDocuments"]`.
4. **`NSUbiquitousContainers` in `Info.plist`**, keyed by the container id,
   with `NSUbiquitousContainerIsDocumentScopePublic` = `true`,
   `NSUbiquitousContainerSupportedFolderLevels` = `Any`, and
   `NSUbiquitousContainerName` set to the folder name to show in iCloud Drive.
5. **At runtime**, `FileManager.url(forUbiquityContainerIdentifier:)` returns
   the container — `nil` when the user isn't signed into iCloud, which is a
   state to handle rather than an error — and its `Documents` subfolder is what
   appears in iCloud Drive. The first call can be slow; keep it off the main
   thread.

Until someone runs that end to end, it stays documented rather than
implemented: an untested signing path is the shape of bug this project has paid
for before.

## Fullscreen

`window.setFullscreen(true)` hides the status bar and asks iOS to hide the home
indicator. `false` undoes both, and `window.isFullscreen` reports the state. Where UIKit hides the
status bar by itself, as on most iPhones in landscape, it stays hidden either way.

`env(safe-area-inset-*)` and the `--swiftpwa-bar-*` properties follow the change,
as they do a rotation, so lay the page out with those rather than assuming that
hiding the bar frees its space. Measured on an iPhone Duo, iOS 27.3; every value
not listed stayed the same, and all of them came back afterwards:

| Posture | Value | Before | Fullscreen |
| --- | --- | --- | --- |
| Cover screen, portrait | `env(safe-area-inset-right)` | 84 | 84 |
| | `--swiftpwa-bar-right-top` | 174 | 82 |
| Unfolded, landscape | `env(safe-area-inset-right)` | 84 | 0 |
| | `--swiftpwa-bar-top-right` | 84 | 16 |
| | `--swiftpwa-bar-bottom-right` | 84 | 16 |
| | `--swiftpwa-bar-right-top` | 124 | 16 |

So the inner screen gives back the whole rail, while the cover screen keeps its
84pt inset and only takes the status cluster away. A page there that keeps clear
of `env(safe-area-inset-right)` gains nothing. One that runs under the rail gets
its top-right corner back. The bottom inset stayed at 34 on both.

**The home indicator looked the same with fullscreen on or off.** On the Duo, on
both screens, iOS fades it soon after launch and a tap on the page doesn't bring it
back, whatever the app asks for. Another iPhone or an older iOS may differ. Swiping up
still goes home at the first try in fullscreen.

A Dynamic Island iPhone hasn't been measured.

To read another device, over USB:

```bash
Scripts/verify-ios-bar-regions.sh --team <id> --fullscreen
```

It prints the insets and bar regions before, during and after fullscreen, and
checks that they come back.

`window.fullscreen` in `pwa.json` has no effect on iOS or Android. Call
`window.setFullscreen` from the page instead.

## Bar regions

On iOS 27.2 and later the `--swiftpwa-bar-*` properties
([javascript-api.md](javascript-api.md#bar-regions--where-your-own-bars-can-sit-beside-system-ui))
carry UIKit's `UIView.LayoutRegion.bar(onEdge:)` for all four edges, read from
the web view after every layout pass. A rotation, a fold, a window resize and a
safe-area change all trigger a new reading. A change is sent to the open page
and also installed as a document-start script, so the next document lays its
bars out correctly on its first paint.

The app has to be built with Xcode 27.2 or later. An older SDK has no
`bar(onEdge:)`, so the reading compiles out and the page keeps the `env()`
defaults. That also covers iOS 27.1, which has only the form that takes an
extent. That form gives the insets along the edge, but its offset depends on
the extent asked for. Measured on an iPhone Duo (unfolded, portrait, iOS
27.2.1): UIKit centres a top bar on a line 48pt in from the edge and never puts
it closer than 24pt. A 44pt bar gets 26, and anything 48pt or taller gets 24.
The default form reports the region at the system's extent of 48, and the page
centres its own bar in it, which gives the same position.

Measured on an iPhone Duo, iOS 27.2.1. Start and end run left to right on the
top and bottom edges and top to bottom on the sides; every extent was 48.

| Posture (safe area T R B L) | Edge | Offset | Start | End |
| --- | --- | --- | --- | --- |
| Unfolded, portrait (82 0 34 0) | top | 24 | 16 | 144 |
| | bottom | 24 | 16 | 16 |
| | left | 24 | 82 | 34 |
| | right | 24 | 82 | 34 |
| Unfolded, landscape (0 84 34 0) | top | 24 | 16 | 84 |
| | bottom | 24 | 16 | 84 |
| | left | 24 | 16 | 34 |
| | right | 24 | 124 | 34 |
| Cover screen, portrait (0 84 34 0) | top | 24 | 2.3 | 84 |
| | bottom | 24 | 2.3 | 84 |
| | left | 24 | 17.3 | 34 |
| | right | 24 | 174 | 34 |
| Cover screen, landscape (0 0 34 84) | top | 24 | 84 | 17.3 |
| | bottom | 24 | 84 | 17.3 |
| | left | 24 | 82 | 34 |
| | right | 24 | 17.3 | 34 |

The status cluster accounts for the top bar's end inset of 144 in portrait,
and for the right bar's start inset of 124 or 174 where the rail runs down the
side. The cover screen's insets of 2.3 and 17.3 are what UIKit reports there.
In portrait the side regions start below the whole 82pt rail: UIKit doesn't
let a side bar into it.

An iPad window in Stage Manager (iPad Pro 11-inch, iPadOS 27.2, a 907×870
window) moves its bars clear of the window controls in the top-left corner. The
top bar starts 66 in from the left. The left bar starts 75 down, 19.5 in from
the edge, under the controls:

| iPad window, Stage Manager (safe area 32 0 10 0) | Edge | Offset | Start | End |
| --- | --- | --- | --- | --- |
| | top | 32 | 66 | 9.5 |
| | bottom | 10 | 9.5 | 9.5 |
| | left | 19.5 | 75 | 10 |
| | right | 0 | 32 | 10 |

Every extent there is 44. The same app maximized has no controls in the way: the
top region is 10.5 in from each end and the side regions are offset 0.

The `--swiftpwa-corner-*-radius` properties come from a hidden view over the
page whose corners are UIKit's concentric ones (`UICornerConfiguration`
`.containerConcentric()`, iOS 26+), read with `effectiveRadius(corner:)`. That
gives the display's radius on an iPhone and the window's own in an iPad window.
Measured values:

- **Duo, unfolded:** 55 at every corner.
- **Duo cover screen:** 59 at the outer corners and 8 at the two beside the
  hinge. The values follow the corners as the screen rotates, so a page can't
  assume one radius.
- **iPad Pro 11-inch:** the display's 35 when maximized, and the window's 32 in
  Stage Manager.

Check a posture with `Scripts/verify-ios-bar-regions.sh --team <id>` over USB.
It places a 44pt bar on each edge with the documented recipe, plus a split top
bar, and checks that each one sits where the properties say. It also reads the
corner radii and saves a screenshot of the active display. Rotate or fold the
device and run it again with `--no-build`. The app starts in portrait when it
relaunches, so keep the device propped in the posture you want.

## Known limitations on iOS

- **WebKit can lose a page's safe-area insets, and the runtime puts them
  back.** A `viewport-fit=cover` page taller than the screen that navigates in
  its first few tens of milliseconds can leave the next document full-screen
  with every `env(safe-area-inset-*)` at 0 (#282). 150ms after each load the
  runtime compares the page's insets with the web view's own, and if a `cover`
  page reads all zero while the view's aren't, it takes `viewport-fit=cover`
  off the meta tag and puts it back, which makes WebKit send them again. So a
  page that lost them is wrong for about 200ms instead of for good, and an app
  needs no workaround of its own. A page whose insets are genuinely 0, or that
  isn't `cover`, is never touched.
- **There is no quit, so the flush happens on going to the background.** A
  suspended app can be killed without being told, so `ctx.beforeClose` runs
  with reason `.backgrounded` when the app enters the background, under a
  background task, alongside whatever the page posted from `visibilitychange`
  to `hidden` — 3 s at most, and iOS can end it sooner. `pagehide` doesn't
  fire: the page isn't leaving. Closing a window, with `window.close` or from
  the system UI on iPad, gets the full teardown, with the page's last frame laid over the web view so the blank
  document it departs to never shows.

- **A photo dragged from Photos can reach the page as an empty drop, and
  nothing in the app can recover it.** The page's `drop` has `types:
  ["Files"]` and no files. It isn't WebKit's doing: on an iPhone the same drag
  arrives with its file, from WebKit, with nothing added; on two iPads on
  iPadOS 27.0 it arrives empty in Safari too, every way a native app can ask
  Photos for the item fails inside Photos' own service, and Notes can't take
  the drop either (#300). Why is open: the originals could be fetched (export
  to Files worked) and the drag still failed, on an iPad whose iCloud storage
  was full. The same photo saved to Files and dragged from there reached
  Notes, and a drop from Files reaches a page through WebKit with its files,
  so that's the workaround to offer. Treat an empty
  `drop` that advertised `Files` as "the source couldn't provide it" and say
  so; `Scripts/verify-ios-drop.sh` installs a probe page that shows what a
  device delivers, beside Safari and a Notes control.

- **`window.snapshot` can be taller than your page thinks it is.** A page that
  is not `viewport-fit=cover` gets a layout viewport inset by the status bar
  and home indicator, while the webview covers the whole screen — so the
  snapshot's `height` exceeds `innerHeight * devicePixelRatio` and the content
  sits offset inside the picture. Use `viewport-fit=cover`, or account for
  `env(safe-area-inset-top)` yourself. A `rect` is placed in the page's own
  viewport either way. The speed is Apple's best: a full-window
  PNG of a page of body text measured ~60 ms at 1206×2622. See
  [docs/javascript-api.md](javascript-api.md#a-picture-of-your-own-content).

- **The app driver can't synthesize input on iOS.** `eval` / `shot` /
  `windows` / `--route` all work against a real iOS webview, on the simulator
  and on a device, but `click` / `type` / `scroll` are refused on both — iOS
  has no public event-synthesis API, so dispatch DOM events through `eval`
  instead. See [docs/app-driver.md](app-driver.md).

- **Driving a device needs a USB cable, and the app must stay frontmost.**
  Installing and launching work fine over Wi-Fi, but the control socket listens
  on the *device's* loopback and only the USB transport relays into it — see
  [Driving a physical device](#driving-a-physical-device).

- **On-device install needs a provisioning profile — the CLI can mint one for
  free teams.** `swift-pwa build --target ios --sign <identity>` alone runs
  `codesign` but embeds no profile, so its `.ipa` won't install on a device.
  Provide a profile (`--provisioning-profile` + `--entitlements`), let `--team`
  find an installed one (paid teams), or add
  `--allow-provisioning-registration` to mint one for a free personal team (see
  [Free personal teams](#free-personal-teams)). `swift-pwa deploy --target ios`
  then installs + launches via `devicectl`.
- **No automated TestFlight / App Store upload.** `xcrun altool` and
  `xcrun notarytool` aren't wrapped by the CLI; bring your own
  release script. The bundle does carry the build keys App Store Connect
  checks (`DTPlatformName`, `DTSDKName`, `DTXcode`, `CFBundleSupportedPlatforms`
  and the rest), read from the toolchain that built it, as Xcode writes them.
  An upload hasn't been tried, since that needs a paid account.
- **iPhone shows one window.** A second `ctx.createWindow` throws there; see
  [More than one window on iPad](#more-than-one-window-on-ipad).
- **Auto-updater is enterprise / ad-hoc only.** Apps distributed via
  the App Store get updates from the App Store; swift-pwa's
  `AppleUpdater` on iOS targets the `itms-services://` install path,
  which only succeeds when the running build is signed with an
  enterprise distribution certificate or an ad-hoc profile that lists
  the device's UDID. A clean `BridgeError` is returned when the
  system declines to open the URL.
- **Use `dialog.exportFile` — not `dialog.saveFile` — to save on iOS.**
  `saveFile` returns a *destination path the caller writes to*, which iOS
  has no panel for; it returns `nil` (and logs a one-shot stderr warning
  the first time). `dialog.exportFile` is the content-first primitive
  that *does* work: pass the bytes (`dataBase64`) or a source file
  (`path`), and the runtime materializes the content, presents
  `UIDocumentPickerViewController(forExporting:)`, and returns the
  location the user chose (or `nil` if cancelled). It's the same command
  everywhere — desktop and Android implement it too — so a save flow
  written against `exportFile` is portable. The other dialog commands
  (`message`, `confirm`, `openFile`, `openDirectory`) all work —
  `openFile` and `openDirectory` route through
  `UIDocumentPickerViewController` in opening / folder mode. See
  [docs/javascript-api.md](javascript-api.md#dialog).
- **Store the `bookmark` from a pick, not the path.** iOS hands the app a
  *security-scoped* URL for anything outside the app container — iCloud
  Drive, another app's documents, the folders that make "add a library
  folder" worth building. The grant lives on that URL object, and a path
  string can't carry it, so the runtime activates the scope and holds it
  for the session before flattening the pick to a path. That makes the
  returned path readable *now*; it does nothing for the next launch.
  What survives is the token in `bookmarks` (`bookmark` for the first
  selection), redeemed with `dialog.resolveBookmark`, which re-activates
  the scope and hands the path back. Persist the token beside your own
  record of the location. Details and the cross-platform table:
  [docs/javascript-api.md](javascript-api.md#dialog).
- **Not-yet-downloaded iCloud files are yours to handle.** Once a folder
  is reachable, spotting placeholder files
  (`URLResourceKey.ubiquitousItemDownloadingStatusKey`) and pulling them
  down (`FileManager.startDownloadingUbiquitousItem`) is plain Foundation
  on a URL — no runtime involvement, and no swift-pwa command wraps it.
- **The icon drives both the home-screen App Icon and the launch
  screen**, from `ios.icon` when set and the top-level `icon`
  otherwise. **iOS wants full bleed**: `actool` is handed the PNG
  uncropped and iOS applies its own superellipse mask, so art already
  masked for macOS arrives with a squircle nested inside Apple's and the
  transparent padding rendering as a dark border. That is what
  `ios.icon` / `macos.icon` exist for — see
  [docs/macos-setup.md](macos-setup.md).

  From that single 1024×1024 PNG the bundler compiles a real `AppIcon`
  via `actool` (one "universal" asset — Xcode generates the full size
  set — with the resulting `CFBundleIcons*` keys merged into
  `Info.plist`). With dark or tinted art (`"icon": { "light", "dark",
  "tinted" }`) it compiles a generated Icon Composer document instead, so
  the home screen's Dark, Clear and Tinted styles show your art, and each
  `alternate_icons` entry becomes an alternate icon `app.icon.set` switches
  to — see [app-icons.md](app-icons.md). It also generates a minimal
  `LaunchScreen.storyboard`
  with the icon centered on the `window.background_color` (black when
  none is set), compiled via `ibtool`. A light/dark **pair** is written
  into the same asset catalog as a colour set and referenced from the
  storyboard by name, so the launch screen follows the system appearance
  too: a launch screen is static art, but a *named* colour inside it is
  resolved against the launch trait collection. (Same catalog on
  purpose — `actool` writes one `Assets.car` per `--compile`, so a
  second run would replace the first.)

  App-icon generation is best-effort: if the
  icon is missing / not a PNG, or `actool` can't run, the build falls
  back to the system default rather than failing — the build prints a
  one-line icon summary either way (`swift-pwa: app icon ← icon.png`, or
  the fallback reason). To customize the
  launch screen beyond "icon on the background colour", drop your own compiled
  `LaunchScreen.storyboardc` into `<App>.app/` after the build for now.

## Reporting issues

When filing an iOS issue, include:

```bash
sw_vers
xcodebuild -version
xcrun simctl list runtimes | grep iOS
swift --version
```
