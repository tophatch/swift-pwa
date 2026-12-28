# The app driver — scripting a running app

`swift-pwa drive` evaluates JavaScript in a running app's page, screenshots its
webview, and reads or sets window geometry — over an **opt-in loopback control
socket**, without taking over the machine.

The gap it closes: Android apps have been scriptable since
`setWebContentsDebuggingEnabled(true)` put the page on a CDP socket that
`adb forward` brings to the host (see
[android-on-device-testing.md](android-on-device-testing.md)). On macOS, Linux
and Windows, `Cmd+Opt+J` / `Ctrl+Alt+J` opens DevTools *for a human* and that is
the whole story — which is why a meaningful share of
[manual-test-cases.md](manual-test-cases.md) is marked human-only.

The usual workaround is worse than it looks. Screen capture plus OS-wide
synthetic clicks needs the app frontmost (so you can't use your computer while a
run is in progress), photographs whatever window drifted on top rather than the
app, and on macOS wants both the Screen Recording and Accessibility TCC grants —
which no CI runner can click through. Every verb here goes through the app's own
renderer instead, so a backgrounded, occluded or offscreen window drives and
screenshots correctly, with no grants at all.

> **Dev and test only.** The driver is not a shipping feature, and a release
> build doesn't contain it. See [Three gates](#three-gates).

## Quickstart

Run these from your app's directory (the one with `pwa.json`):

```bash
swift-pwa drive info                          # what this backend supports
swift-pwa drive eval "document.title"         # JS in the page, JSON out
swift-pwa drive shot out.png                  # PNG of the webview contents
swift-pwa drive windows                       # window ids, size, position

swift-pwa drive click --selector "#save"      # a real, trusted click
swift-pwa drive drag --from 20,20 --to 300,200  # press, move, release
swift-pwa drive type "hello" --selector "input#q"
swift-pwa drive type --key a --modifiers command --activate   # ⌘A (see below)
swift-pwa drive scroll 400                    # positive scrolls down
```

`--modifiers` holds keys down for the keystroke (`shift`, `control`,
`alt`, `command`, comma-separated), so shortcuts are drivable. A name it
doesn't recognise is a usage error rather than a keystroke quietly sent
without the modifier.

**Menu shortcuts on macOS need `--activate`.** ⌘C / ⌘V / ⌘A / ⌘Z are
main-menu key equivalents, and AppKit dispatches a menu item's action
through `NSApp.keyWindow` — which an app that isn't active does not
have. So those shortcuts do nothing at all against a backgrounded app,
and no amount of event synthesis changes that; `--activate` brings the
app forward for the keystroke. It's per-keystroke and off by default,
because giving up the screen is the cost the rest of this driver exists
to avoid. Typing, named keys and page-level shortcuts (anything the page
handles itself) all work backgrounded and don't need it.

One consequence worth knowing when a run reports nothing happened: a
**locked screen** has no active app either, so menu shortcuts can't
dispatch there at all, `--activate` included.

Prefer `--selector` over coordinates: it survives a layout change, and it's
measured and clicked in one round trip so a mid-flight animation can't leave you
clicking where the button *was*. `drive click 0.9 0.5 --fraction` takes viewport
fractions when you genuinely mean a position rather than an element.

By default `drive` **owns the app's lifecycle**: it builds the app, launches it
with the driver env var set, reads the port and per-launch token from the app's
stdout, runs your verb, and tears the app down. Nothing to wire up, and no
process left behind.

Waiting for the page is client-side. `drive` polls for
`document.readyState === 'complete'` before every verb; add your own condition
with `--wait`:

```bash
swift-pwa drive shot ready.png --wait "!!document.querySelector('.viewer canvas')"
swift-pwa drive eval "app.state.count" --wait "window.app?.ready" --timeout 60
```

`--timeout` (default 60s) bounds the app launch, then the page-ready poll and
`--wait`. A cold WebKitGTK start under Xvfb on a software renderer can take
longer than that, and so can the first launch on a freshly booted iOS Simulator;
raise it rather than assuming a hang. An app that exits before it is ready ends
the wait at once.

### Starting on a specific screen

`--route` opens the app's first window at a path inside the bundle rather than
its declared entry, so a test can land on the screen it's about without
navigating there by hand — and without the usual hack of patching
`location.replace(…)` into the built bundle, which mutates the artifact under
test:

```bash
swift-pwa drive shot reader.png --route "/doc.html?id=42"
```

It's a thin wrapper over `SWIFT_PWA_INITIAL_ROUTE`, which works on any launch
(`SWIFT_PWA_INITIAL_ROUTE=/doc.html?id=42 ./MyApp`) and is useful well outside
testing. First window only, bundled content only; see the README.

### Giving each run its own storage

Every launch of an app shares one persistent web data store, so a
`localStorage` key or IndexedDB record one run writes is there in the next, and
runs launched side by side read each other's writes. A test that reads storage
back is then flaky for reasons nothing in the test can see.
`SWIFT_PWA_WEB_DATA=ephemeral` gives a launch a store of its own: it starts
empty, keeps everything in memory, shares nothing with the persistent store or
with any other launch, and is gone when the app quits.

```bash
SWIFT_PWA_WEB_DATA=ephemeral swift-pwa drive eval "localStorage.length"   # 0, every time
SWIFT_PWA_WEB_DATA=ephemeral SWIFT_PWA_DRIVE=0 ./.build/debug/MyApp &
```

`drive` passes it on to every launch it makes, simulator and device included.
It covers web storage only — `localStorage`, IndexedDB, cookies and caches —
not the app's own files, which stay where `app.documentsDir` says. The app's
windows share the launch's store with each other, as they share the persistent
one. Each engine uses its own in-memory store: a non-persistent
`WKWebsiteDataStore` on Apple, an ephemeral WebKitGTK context or network session
on Linux, and an InPrivate WebView2 profile on Windows, named for the launch so
two running at once don't meet in the browser process WebView2 shares between
them. Any other value is reported on stderr and the launch stays persistent.
On Android, which starts an app with none of its caller's environment, a
debug build takes it as a launch extra instead (`adb shell am start -S -n
<package>/.MainActivity --es SWIFT_PWA_WEB_DATA ephemeral`), and the store is
a data directory of the process's own, deleted by the next launch, since
WebView has no in-memory one (see
[android-on-device-testing.md](android-on-device-testing.md#launch-variables)).

### Driving on the iOS Simulator

```bash
swift-pwa drive eval --simulator "getComputedStyle(document.body).paddingTop"
swift-pwa drive shot --simulator --route "/reader.html?id=42" reader.png
swift-pwa drive info --simulator
```

`--simulator` (equivalently `--target ios --simulator`) moves the whole loop onto
a simulator: a **debug** `.app` via the same `build --target ios --simulator` an
adopter runs, `simctl install`, `simctl launch --console-pty` with the driver env
var passed through as `SIMCTL_CHILD_SWIFT_PWA_DRIVE`, the handshake read off the
app's console, then the verb, then `simctl terminate`. Pick a device with
`--device "iPad Pro 13-inch (M4)"`; otherwise a booted simulator wins, else the
first one of the newest installed iOS version.

None of that is new machinery in the app — the iOS runtime has started the
control socket since the driver shipped. What was missing was a way to get a
debug build onto a simulator: `deploy` built release only, where the socket isn't
compiled in at all. Checking a safe-area or full-bleed change therefore meant
deploy → `simctl launch` → `simctl io screenshot` → crop → look, once per
iteration, with anything time-dependent caught by burst-screenshotting.

One caveat about CI: this path is verified by hand and by an opt-in
`simulator-drive` job (`workflow_dispatch` or weekly), not on every PR. On a
GitHub runner the `xcodebuild` underneath it twice ran past 28 minutes and had to
be killed, while the same app bundles for macOS there in 45 seconds and the same
simulator run takes ~16s on a local Mac. The first install and launch after a
boot are slow there too: up to two minutes and over a minute, against seconds for
the next run. If you wire `drive --simulator` into your own CI, pass
`--timeout 300`, give the step itself longer than that, and let its stderr reach
the log — the phase lines (build → boot → install → launch) are what tell you
where a stall is.

One honest limit, shared with a real device: **synthetic input is refused** —
`drive info` reports `input.pointer: false`, because iOS exposes no public way to
inject an event into a `WKWebView`; dispatch from the page instead (`drive eval
"document.querySelector('#save').click()"`).

A **physical device** is driven by `drive --target ios` (no `--simulator`), over
USB — see [Per-backend support](#per-backend-support) for the cable and
stay-frontmost requirements that come with it.

### Driving an app you launched yourself

For a session of several commands against one app — or to drive an app started
by something other than `drive` — launch it with `SWIFT_PWA_DRIVE=<port>` (`0`
asks the OS for a free one) and attach:

```bash
SWIFT_PWA_DRIVE=0 ./.build/debug/MyApp &
# → swift-pwa driver listening port=51234 token=8f0c…

swift-pwa drive eval "document.title" --attach 51234 --token 8f0c…
swift-pwa drive shot after.png --attach 51234 --token 8f0c…
```

### Choosing a window

Verbs act on the app's only open window. With more than one open, name it —
ambiguity is an error rather than a guess, because silently driving the wrong
window is the failure mode that makes a driver worse than useless:

```bash
swift-pwa drive windows                       # ids and geometry
swift-pwa drive eval "location.href" --window <id>
```

## Three gates

A loopback port that evaluates arbitrary JS inside a running app is reachable by
every local user account, so one gate isn't enough:

1. **Compile.** The driver is behind `#if SWIFT_PWA_DRIVER`, defined for **debug
   builds only**. A shipped release binary does not contain the code at all — it
   won't listen even with the env var set. Build with `SWIFT_PWA_DRIVER=1` to
   put it into a release build deliberately (for driving an optimized build).
2. **Environment.** A driver-capable build still doesn't listen until
   `SWIFT_PWA_DRIVE` names a port. Unset — every normal launch — nothing binds.
3. **Token.** A fresh random token per launch, printed on stdout, required on
   every frame. An env-only gate is one `launchctl setenv` away from being a
   hole.

## Per-backend support

`capabilities` (`swift-pwa drive info`) reports what the backend in front of you
actually does, rather than a documented ideal — the same posture as `Window`'s
best-effort `setPosition`.

| Backend | `eval` | `screenshot` | Notes |
| --- | --- | --- | --- |
| **macOS** | Yes | Yes | `WKWebView.takeSnapshot` — renders offscreen, so no frontmost / unoccluded requirement and no TCC grant |
| **iOS Simulator** | Yes | Yes | Same adapter as macOS. `drive --simulator` runs the whole loop; **no synthetic input** (iOS has no public event-synthesis API) |
| **iOS device** | Yes | Yes | `drive --target ios` runs the whole loop over **USB**. Same adapter and the same lack of synthetic input; the app must stay frontmost — see below |
| **Linux GTK3** | Yes | Yes | `webkit_web_view_get_snapshot` → cairo PNG |
| **Linux GTK4** | Yes | Yes | `webkit_web_view_get_snapshot` → `GdkTexture` → PNG. Wayland has no screen-grab fallback, so the renderer snapshot is the only option |
| **Windows** | Yes | Yes | `ICoreWebView2.CapturePreview`. Verified against a running app on Windows 11 x64 — but the app has to be on an interactive desktop, see below |
| **Android** | — | — | Already scriptable over CDP — see [android-on-device-testing.md](android-on-device-testing.md). `drive --target android` is refused with that pointer, as is a desktop target other than the machine you're on |

The same pixels are reachable from the **page**, as `window.snapshot` — an app
animating its own content needs a picture of itself, and the web has no API
that rasterises a DOM subtree. Android implements that one (through
`PixelCopy`) even though it has no `screenshot` verb here. See
[javascript-api.md](javascript-api.md#a-picture-of-your-own-content).

> **Windows: the app needs an interactive desktop.** Driving over SSH is the
> case that bites, because Windows OpenSSH puts your shell in **session 0**, the
> non-interactive services session. WebView2 refuses to create a controller
> there — the app starts, the driver attaches, `info` answers, and then every
> page-dependent verb times out behind one line on stderr:
>
> ```text
> swift-pwa: CreateCoreWebView2Controller failed: 0x80070578
> ```
>
> `0x80070578` is `ERROR_INVALID_WINDOW_HANDLE`. Nothing is wrong with the app
> or the driver; there is simply no desktop to put a window on. Run the app in
> the logged-on user's session instead and attach to it, which is what
> [Driving an app you launched yourself](#driving-an-app-you-launched-yourself)
> is for. From an SSH shell, a scheduled task with `/it` gets you there:
>
> ```bat
> schtasks /create /tn DriveMyApp /tr "C:\path\to\launch.bat" /sc once /st 23:59 /f /it /ru <user>
> schtasks /run /tn DriveMyApp
> ```
>
> where `launch.bat` sets `SWIFT_PWA_DRIVE` and redirects the app's stdout to a
> file you can read the port and token back from. The control socket is loopback
> TCP, which crosses the session boundary fine — so the CLI can keep running in
> the SSH shell. A local RDP or console session needs none of this.

> **iOS device: USB, and keep the app on screen.** `drive --target ios` builds,
> signs, installs, launches and drives a real iPhone or iPad. Two limits are
> particular to it.
>
> It needs a **cable**. The control socket listens on the *device's*
> `127.0.0.1`, and `devicectl` has no port-forwarding verb — no networking verb
> at all. The relay is `usbmuxd`: the host asks it to connect, and its
> counterpart inside the device dials `127.0.0.1:<port>` locally, which is the
> one path that reaches a loopback listener. Only the USB transport does that,
> so a Wi-Fi-paired device — which installs and launches perfectly well — can't
> be driven. A charge-only USB-C cable presents as no cable at all;
> `ioreg -c IOUSBHostDevice -r -w 0` lists nothing when the link carries no
> data.
>
> And the app has to stay **frontmost**. Everywhere else, driving a
> backgrounded or occluded window is the whole point. iOS suspends an app that
> isn't frontmost, and a verb sent to a suspended app *doesn't fail* — the TCP
> connection still completes (the kernel accepts it from the listen backlog),
> the request queues, and it answers the moment the app returns to the
> foreground. A run that appears to hang is usually an app that went to the
> background.

### Dragging

```bash
swift-pwa drive drag --from 20,20 --to 200,20 --to 200,200 --duration 400
swift-pwa drive drag --from-selector "#handle" --to-selector "#dropzone"
swift-pwa drive drag --from 0.2,0.8 --to 0.8,0.2 --fraction --modifiers shift
```

**The moves in between are the point.** A press and a release at two
coordinates drives no momentum, no inertia, no rubber-banding and nothing else
that reads velocity — which is most of what a drag gesture is for. So `drag`
interpolates a path and paces it over `--duration` (milliseconds) in real
elapsed time, and `--to` repeats so a multi-segment gesture is one command.
Steps are spread by *distance* rather than one share per segment, so an
L-shaped drag doesn't crawl along its short leg and jump along its long one.

Pacing is to a deadline, not a sleep between sends: every move is a synchronous
round trip to the app, so a fixed sleep per move overshoots — measured at
roughly 2x on a local macOS app. Where the round trips can't keep up with a
short `--duration` the verb says so rather than reporting the time it was asked
for; lower `--steps` for a genuinely quicker gesture.

> **A page may see fewer `pointermove` events than were sent.** Engines coalesce
> moves, and that is correct behaviour — `getCoalescedEvents()` exists for it.
> Assert on what the gesture *did* (the element moved, the velocity was
> non-zero), not on a move count.

### Checking the keyboard and editing paths

[`Scripts/verify-driven-input.sh`](../Scripts/verify-driven-input.sh) drives a
real app through the behaviours that only a driven run can check: select-all /
cut / type / paste, type → undo → redo, a page that claims the undo key with
`preventDefault` keeping it, typing into a freshly focused field, and a
multi-segment drag. It reports what the backend in front of it can do and
**skips** — never silently passes — the checks it can't run.

Two things it is deliberately written around, both of which otherwise produce a
green run that proves nothing:

- The obvious editing sequence (⌘A → ⌘C → ⌘V → ⌘X → ⌘Z) **round-trips to its
  own starting state**, which is equally consistent with everything working and
  with only select-all working. Every step in the script leaves a *distinct*
  value.
- **A quiet environment is not a passing test.** A locked macOS screen has no
  key window and an SSH shell has no interactive desktop; in both, every
  shortcut fails exactly as a broken fix would. So the script leads with a
  control keystroke that must land, and on macOS adds a second control for
  whether the app can become active at all — menu key equivalents need a key
  window, plain typing doesn't, so one control can't cover both.

### Synthetic input

`input.pointer` / `input.key` / `input.wheel` deliver events into the app's
**own** event queue. The page receives *trusted* events — `isTrusted: true`,
full hit testing, focus and default actions — which is the thing a DOM event
dispatched from `eval` can't give you, since those arrive untrusted and skip
default behaviour. And because nothing goes near the OS-wide HID tap, the real
cursor never moves and the window needn't be frontmost.

**Named keys carry the character macOS sends for them.** `--key ArrowRight` is
delivered with AppKit's private-use code point (U+F703) and the `function` /
`numericPad` flags a real arrow-key event has, not with an empty `characters`
string — an empty one is not "no character" to WebKit, it's a *dead key*, and
until 0.9.11 every named key (arrows, `Enter`, `Tab`, `Escape`, `Backspace`)
arrived in the page as `key: "Dead"` while `code` and `keyCode` looked right.
`Backspace` and `Delete` are also distinct keys now, as they are on a keyboard.

**No alert beep.** A `keyDown` nothing in the page handles ends at AppKit's
`noResponder`, which beeps — audibly, on your machine, once per keystroke, which
rather undercuts driving an app in the background. A driver build recognises the
events it injected and suppresses that feedback for those only; a key *you* press
that nothing handles still beeps.

> **macOS: driver builds accept first mouse.** Making that last part true takes
> one deliberate difference from a shipped build. AppKit's click-through rule is
> that a `mouseDown` landing in a window which isn't key gets consumed as "click
> to activate" rather than delivered, unless the view under it accepts first
> mouse — and `WKWebView` doesn't. So a driver build substitutes a `WKWebView`
> subclass that does, and a release build keeps the platform default, since
> whether a click into an unfocused window should reach the page is the
> adopter's design decision rather than swift-pwa's.
>
> The cost is that debug and release differ in that one behaviour. If you're
> testing click-through by hand, test a release build.

| Backend | pointer / key / wheel | delivery | pointer types | pressure | tilt |
| --- | --- | --- | --- | --- | --- |
| **macOS** | Yes | `appQueue` | `mouse` | — | — |
| **Linux GTK3** | Yes | `appQueue` | `mouse` | — | — |
| **Windows** | Yes | `appQueue` | `mouse` | — | — |
| **Linux GTK4** | Yes | `displayServer` | `mouse` | — | — |
| **iOS** | — | — | — | — | — |

**`delivery` is the column to read before writing a harness.** The two values
are not degrees of the same thing:

- **`appQueue`** is everything described above — the event goes into the app's
  own queue, the OS input layer is never touched, the real cursor doesn't move,
  and the window needn't be focused. macOS builds the `NSEvent` and hands it to
  its own `NSWindow`. GTK3 pushes through `gtk_main_do_event`, GTK's own
  dispatch entry point, so it works **under Xvfb** — on a display server with no
  input device at all, which is what makes it usable in CI. Windows goes through
  the DevTools protocol (`Input.dispatchKeyEvent` / `dispatchMouseEvent` via
  `CallDevToolsProtocolMethod`), injecting at the browser level, which is the
  same mechanism Puppeteer and Playwright drive Chromium with — WebView2's own
  `SendPointerInput` needs a composition controller swift-pwa doesn't create.

- **`displayServer`** is GTK4, and it is a weaker guarantee. GTK4 removed event
  synthesis outright — `GdkEvent` is opaque with no public constructors,
  `gtk_main_do_event` is gone, and `gdk_display_put_event` survives with nothing
  to hand it — so the only route left is XTEST, the X server's test extension.
  Events enter at the *server*, which means **the window must hold input focus**,
  the real pointer really moves, and only X11 and XWayland clients can be
  reached: a native Wayland session reports no input support at all. Under Xvfb
  none of that costs anything, which is the case it exists for. libXtst is
  `dlopen`ed, so a box without it reports no input rather than failing to build.

On iOS, dispatch DOM events through `eval` instead — untrusted, but enough for
a large share of UI assertions.

**The clipboard is the one thing Windows can't drive.** A driven `Ctrl+X` or
`Ctrl+C` there runs the *edit* — the field empties — but nothing reaches the
system clipboard, so a following `Ctrl+V` has nothing to restore. Measured: the
field goes empty and `Get-Clipboard` is still empty. It is a property of how the
events arrive rather than a bug in the app: Chromium runs clipboard commands in
the browser process off a native key event, while the DevTools protocol
dispatches into the renderer. A real user's `Ctrl+C` works normally. To move
text in a driven run, use the page's own clipboard API or set the value through
`eval`.

**A request a backend can't honour is refused, not downgraded.** Ask macOS for
a `pen` pointer and you get `E_DRIVER_UNSUPPORTED`, because AppKit exposes no
synthesizable tablet-pointer event and the page would see `pointerType:
"mouse"` — a stylus test that silently ran as a mouse click would pass while
proving nothing. Check `drive info` and branch on it rather than assuming.

Stylus and touch are modelled in the contract (`pointerType`, `pressure`,
`tiltX` / `tiltY`) even though no shipped backend produces them yet — the wire
format shouldn't have to break later to admit an input path that was always
going to matter.

## Screenshots are of the webview, not the screen

This is the property that makes the driver usable while you keep working. The
capture comes from the webview's own compositor, so it is:

- **complete** even when the window is occluded, minimized, on another
  Space/workspace, or (mostly) offscreen;
- **only the app** — no title bar, no window that drifted on top;
- **grant-free** — no Screen Recording prompt on macOS.

Verified by driving a window moved to `(-984, -768)` — almost entirely off the
display — and getting back a full, correctly rendered 1024×768 viewport.

> **On macOS a shot leaves out `backdrop-filter`.** A blurred panel comes back
> as its own background over the content behind it, unblurred, so a blur that
> works on screen looks broken in every shot. WebKit's snapshot renders the
> page's layers itself, and on macOS a backdrop filter is applied by the window
> server, which the snapshot never goes through. Measured over a sharp
> checkerboard: as sharp inside the blurred panel as outside it on macOS,
> blurred on the iOS Simulator; Android and WebView2 shots show the blur too.
> `window.snapshot` takes the same path, so it has the same gap on macOS.
> Capturing the window instead would need the Screen Recording permission, which
> is a grant swift-pwa doesn't ask for. To check a blur by eye, look at the
> window, or capture it yourself with `screencapture -l <window id>`.

> **A clean screenshot of an occluded window can still be a stale one.** The
> capture is complete, but WebKit **throttles `requestAnimationFrame` for a window
> the compositor isn't showing** — measured at 1 frame in 3 seconds while
> minimized, against 183 when visible. So a page that draws, or restores its
> state, inside a rAF callback does nothing while it's covered, and the
> screenshot shows that stale content perfectly sharply. It reads as an app bug;
> it isn't one. An adopter lost an hour to it twice ("EPUB renders nothing",
> "reading position isn't restored" — both fine when the window was visible).
>
> `drive windows` reports each window's `visibility` (`visible` / `hidden` /
> `unknown`), and **every verb warns on stderr** when its target window isn't on
> screen. If a run depends on rendering, bring the window to the front — or use
> [`--background`](#running-a-suite-without-losing-the-machine----background),
> which switches the throttling off rather than working around it.
>
> Who can answer: **macOS** properly (`NSWindow.occlusionState`, which also
> covers another Space and a sleeping display); **Windows** detects minimized
> only; **Linux** and **Android** report `unknown`, because X11/Wayland expose no
> occlusion query and a backend answering `visible` there would be guessing.

Coordinates in `window.setSize` / `window.setPosition` are read back rather than
echoed, because both are best-effort: macOS clamps a window to keep part of it
on screen, and GTK4 / Wayland refuse to position a window at all.

## Running a suite without losing the machine — `--background`

A single `drive` verb is over in a second. A **suite** is not: one app per test
file, thirty-seven of them, each launch coming to the front and taking focus, and
several minutes during which the machine can't be used for anything else.

`--background` launches the app **off screen and inactive**:

```bash
swift-pwa drive eval --background "document.title"
```

For an app you launch yourself, it's an environment variable like the port —
`SWIFT_PWA_DRIVE_BACKGROUND=1` alongside `SWIFT_PWA_DRIVE=0` — and then you
`--attach` as usual. (`--background` with `--attach` is refused: the app's
window is placed at launch, and a flag on a later verb can't reach back and
change it.)

What changes, all of it scoped to a driver build with the variable set:

- the window is **shown but parked off screen** — shown, because every engine
  here stops rendering a window that isn't on screen *at all*, which is the
  trap the next section is about;
- the app doesn't take the focus: macOS takes the `.accessory` policy (no Dock
  icon, no menu bar) and never calls `NSApp.activate`, GTK3 maps the window
  with `focus-on-map` off, Windows shows it with `SW_SHOWNOACTIVATE`. None of
  the three appears in the Dock, taskbar, window switcher or pager. On macOS
  the first window is also ordered in only once the app has finished
  launching: AppKit activates a launching app that already has a window up at
  that point, whatever its policy, and does it when the process that launched
  the app is frontmost — a suite started from an editor's terminal (#283);
- `window.focus` stops raising the app, so a page that polls it until
  `!document.hidden` still gets what it wants — rendering — without the window
  coming back;
- the run doesn't write the app's remembered window geometry — a suite that
  resizes the window for a responsive check shouldn't leave the user's app
  opening at 500×368 forever.

### Why an off-screen window still renders

Hiding the window is the obvious way to do this and it doesn't work: an engine
stops servicing `requestAnimationFrame` for a window the compositor isn't
showing, so a page that draws in a rAF callback silently does nothing, and
*neither* the page nor the driver fails. It is true on every backend measured —
WebKitGTK serves **0 fps** and reports `document.visibilityState === "hidden"`
for an iconified window (GTK3 under a real window manager), and WebKit on macOS
does the same for a window that is merely covered.

Measured on macOS 26.6.2 — frames per second in a rAF loop, with a
`takeSnapshot` pixel check as proof the page really drew:

| Window | Default | Occlusion detection off |
| --- | --- | --- |
| On screen, never key, app never activated | 63 | 63 |
| Covered by another window | 0–17 | 63 |
| Parked fully off screen | 0 | 63 |
| `orderOut` — not in the window list at all | 0 | 0 |

Three things follow. **Key and active are irrelevant** — a window that never
becomes key, in an app that never activates, runs at full rate; the focus theft
and the frame throttling read as one problem and are two.
**`-[WKWebView _setWindowOcclusionDetectionEnabled:]` switches the throttling
off**, and with it off the page reports `document.visibilityState === 'visible'`
throughout. **The window still has to exist** — `orderOut` is a different signal
and no SPI covers it, which is why the mode parks a window rather than hiding
one.

The flag has to be set while the page is still being serviced: setting it after a
page has already gone hidden doesn't bring it back. The adapter does it at
construction, which is simply the earliest point.

### What it doesn't change

Input and screenshots already worked this way — synthetic input goes into the
app's own event queue and a screenshot comes from the engine's own compositor, so
neither ever needed the window on screen. Verified in this mode on all three:
`drive click` and `drive type` landing on macOS, and a screenshot of live content
everywhere (macOS, GTK3, Windows), with the frontmost application never changing.
On macOS, `Scripts/verify-background-focus.sh` checks the frontmost application
from a launcher that is frontmost itself — the only case where it can change —
with a normal launch as the control that has to take the front.

**Except the wheel, on macOS.** WebKit there drops a wheel event for a window
parked off every display — correctly addressed, hit-tested to the webview, even
handed to `scrollWheel(with:)` directly, and nothing reaches the page — while
the same event lands in an *inactive* window that is on screen, so it is the
position and not the focus (#264). Pointer and key events are unaffected. So on
macOS `drive info` reports `input.wheel: false` in a backgrounded run and
`drive scroll` fails, naming `--background`, instead of returning success for a
scroll that never happened. Run a test that needs a real wheel — scroll
chaining, `overscroll-behavior`, a wheel-driven page turn — without
`--background` there. GTK3 and Windows deliver it backgrounded
(`Scripts/verify-driven-input.sh --background --only wheel`, and the `.ps1` with
`-Background`).

GTK4's synthetic input is the exception, and for an unrelated reason: it goes
through XTEST, which needs the window focused — so it can't be driven under
`--background` in any case. `drive info` reports that as `input.delivery:
displayServer`.

`drive type --activate` is the exception, and deliberately so: menu key
equivalents (⌘C / ⌘V / ⌘Z) need an *active* app, so asking for one brings the app
forward for that keystroke. Don't pass it in a run you want to stay invisible.

### Where it works

Three of the four desktop backends, by three different mechanisms — and the
measurement is what picked each one:

| Backend | Mechanism | Measured off screen |
| --- | --- | --- |
| **macOS** | `.accessory` policy, no `NSApp.activate`, window parked off screen with `constrainFrameRect` overridden, occlusion detection off | 60 fps, `visible`, frontmost application unchanged |
| **Linux GTK3** | `focus-on-map` off, `gtk_window_move` off screen (again *after* mapping), keep-below, skip taskbar/pager | 122 fps, `visible`, active window unchanged |
| **Windows** | `WS_EX_TOOLWINDOW`, created off screen, `SW_SHOWNOACTIVATE` | 128 fps, `visible`, foreground window unchanged |
| **Linux GTK4** | — refused, see below | — |

**Only macOS needs the private API.** WebKitGTK doesn't throttle an off-screen
window at all (83 fps at (-32000, -32000) under a real window manager — it is
*iconifying* that stops it), and neither does WebView2. WebKit on macOS is the
outlier, which is also why the problem wasn't already common knowledge.

**GTK4 can't, and says so.** It dropped window positioning outright — `setPosition`
is a documented no-op there — so there is nowhere off screen to put the window,
and hiding it instead stops the page. Run the whole command on a nested display
instead, which is invisible and unthrottled (measured: 84 fps under Xvfb):

```bash
xvfb-run -a swift-pwa drive shot out.png
```

`--background` asks the app what it actually did (`capabilities.background`, in
`drive info`) and repeats it on stderr, so a backend that ignores the request
can't look like a broken flag. iOS is refused outright: a backgrounded app there
is a *suspended* app, and a verb sent to one doesn't fail — it queues and answers
when the app comes forward.

Two limits worth knowing. **A window manager decides how far off screen a window
may go** — xfwm4 clamped (-32000, -32000) to (-1005, -773), which was still
entirely off a 1600×1200 screen but needn't be on every geometry; that is why the
GTK3 window is also kept below everything else. And the macOS mechanism rests on
private API, so if `_setWindowOcclusionDetectionEnabled:` ever goes away the mode
degrades to a **visible** run with a line on stderr, rather than an invisible one
whose page never paints. A unit test pins the selector so we hear about it before
an adopter does.

## Handing the app to an agent — `swift-pwa mcp`

`swift-pwa mcp` serves the same verbs to an agent as **MCP tools** over stdio,
so it can change a stylesheet, screenshot the webview, and *look at the result*
without a human present. Today that loop costs a screen takeover and two TCC
grants, which is why nobody runs it and why UI regressions land unverified.

Register it with an MCP host as a stdio server, with your app's directory as the
working directory:

```jsonc
{
  "mcpServers": {
    "my-app": { "command": "swift-pwa", "args": ["mcp"], "cwd": "/path/to/my-app" }
  }
}
```

| Tool | |
| --- | --- |
| `app_screenshot` | PNG of the webview — `maxWidth` downscales it, which matters because a full-resolution Retina capture is megabytes of base64 in the agent's context |
| `app_eval` | run JS in the page, get JSON back — awaited and reported like `drive eval` |
| `app_click` / `app_type` / `app_press_key` / `app_scroll` | trusted input, where the backend supports it |
| `app_windows` / `app_capabilities` | geometry, and what this backend can actually do |

The app is built and launched on the **first tool call** — not when the host
connects, since an MCP host spawns its servers eagerly and a window appearing
before the agent asked for anything would be a surprise — and torn down when the
session ends.

Everything the server logs, including build output, goes to **stderr**: stdout
carries the protocol stream and the spec requires it contain nothing else.

> **This is the dev-only door, not the shipping one.** It inherits the driver's
> three gates, so it only reaches a debug build you launched yourself. Exposing a
> *shipped* app's own commands to an agent is a different feature with a
> different gate — runtime consent from the end user, who is the party actually
> exposed — and lives in [agent-tools.md](agent-tools.md), where the developer's
> half (a `pwa.json` allowlist, checked against the app's real command catalog)
> has landed and the runtime consent gate is next.

## Where the web bundle comes from

`drive` runs the **bare SwiftPM product**, not the bundle `swift-pwa build`
produces — that's what makes a driven run fast. But a plain `swift build` stages
no `web/` anywhere, so the app has nothing to serve unless something supplies it.

`drive` does two things about that before launching:

1. Sets **`SWIFT_PWA_WEB_ROOT`** to your `pwa.json` `web.directory`. An app whose
   `App.swift` calls `WindowContent.bundledWeb(...)` picks it up. This is the one
   that handles a web directory **outside** the SwiftPM target (`../public`), and
   a tree too large to declare as a SwiftPM resource.
2. **Symlinks** that directory next to the built binary, where an app scaffolded
   before `bundledWeb` looks (`Bundle.main.resourceURL/web`). A link rather than
   a copy — a real app's web directory is not small.

If your app was scaffolded earlier and resolves the web root itself, either
leave it (the symlink covers you) or move to the one-liner:

```swift
content = try WindowContent.bundledWeb(entry: "index.html", spaFallback: false)
```

Declaring `resources: [.copy("web")]` also works, and then you pass
`Bundle.module.bundleURL.appendingPathComponent("web")` as a `fallbacks` entry —
but SwiftPM copies the tree on every build, so it's the wrong tool for anything
large.

> **Don't reach for `#filePath`** to find your source tree at runtime. It bakes
> an absolute path from the build machine into the binary, which is wrong the
> moment the app runs anywhere else — and it ships in release builds.
> `SWIFT_PWA_WEB_ROOT` is read **only** in driver-compiled (debug) builds, on
> purpose: an installed app that honoured it would let anyone point it at web
> content of their choice, running behind the app's full `invoke` surface.

## Wire protocol

You don't need this to use `swift-pwa drive`; it's here so you can write your
own client (a test harness, an editor plugin) without reverse-engineering the
socket.

Newline-delimited JSON over loopback TCP, one request per line, one response per
line, requests served one connection at a time:

```jsonc
// →
{"id": 1, "token": "8f0c…", "cmd": "eval", "payload": {"js": "document.title"}}
// ←
{"id": 1, "ok": true, "result": "CritterFacts"}
```

| Command | Payload | Result |
| --- | --- | --- |
| `capabilities` | — | `{protocol, backend, verbs, screenshot, input, windows}` |
| `window.list` | — | `[{id, title, size, position, fullscreen}]` |
| `eval` | `{js, window?}` | the JSON value the expression evaluated to (a promise fails to serialize — see `--await`) |
| `screenshot` | `{window?}` | `{pngBase64, bytes}` |
| `window.setSize` | `{width, height, window?}` | the size the window actually took |
| `window.setPosition` | `{x, y, window?}` | the position the window actually took |
| `input.pointer` | `{type, x, y, pointerType?, button?, buttons?, clickCount?, pressure?, tiltX?, tiltY?, modifiers?, window?}` | `null` |
| `input.key` | `{type, key, code?, text?, modifiers?, activate?, window?}` | `null` |
| `input.wheel` | `{x, y, deltaX?, deltaY?, modifiers?, window?}` | `null` |

`type` is `down` / `up` / `move` for a pointer and `down` / `up` for a key.
`modifiers` is an array — `["shift", "meta"]`. Coordinates are window-local CSS
pixels; `capabilities.input` says what the backend will actually accept.
`activate` brings the app forward before the keystroke, which macOS menu
shortcuts such as ⌘C need.

**A drag's moves need `buttons: ["left"]`.** `button` names the button that a
`down` or `up` changes; `buttons` lists the ones held during the event, as in the
DOM. A `move` without it is a hover, so the page sees a press and a release with
no dragging in between. (On GTK4 the display server tracks held buttons itself,
so a drag works either way there.) The `down` and the `up` don't need it:

```jsonc
{"id": 1, "token": "8f0c…", "cmd": "input.pointer", "payload": {"type": "down", "x": 20, "y": 20}}
{"id": 2, "token": "8f0c…", "cmd": "input.pointer", "payload": {"type": "move", "x": 60, "y": 20, "buttons": ["left"]}}
{"id": 3, "token": "8f0c…", "cmd": "input.pointer", "payload": {"type": "move", "x": 100, "y": 20, "buttons": ["left"]}}
{"id": 4, "token": "8f0c…", "cmd": "input.pointer", "payload": {"type": "up", "x": 100, "y": 20}}
```

Send several moves, not one: a gesture that reads speed or distance needs points
in between. `swift-pwa drive drag` and the MCP `app_drag` tool do all of this for
you.

Errors come back as `{"id": 1, "ok": false, "error": {"code", "message"}}`:

| Code | Meaning |
| --- | --- |
| `E_DRIVER_AUTH` | missing or wrong token |
| `E_DRIVER_REQUEST` | malformed frame, or a verb's arguments are wrong |
| `E_DRIVER_COMMAND` | unknown verb |
| `E_DRIVER_WINDOW` | no such window, no windows open, or ambiguous |
| `E_DRIVER_UNSUPPORTED` | the verb isn't implemented on this backend |

`wait` and viewport-fraction clicks are deliberately **not** verbs — they live
in the client, where changing their semantics doesn't mean rebuilding the app.

## `eval` returns JSON

`evaluateJavaScript` resolves to the JSON serialization of the expression's
value on every backend, so `drive eval` prints real JSON you can pipe into `jq`:

```bash
swift-pwa drive eval "({ items: store.items.length, ready: app.ready })" | jq .items
```

A JS string therefore arrives quoted (`"CritterFacts"`), objects and arrays
arrive as objects and arrays, and `undefined` arrives as `null`.

### Promises are awaited

A script that produces a promise gets its **settled value**, with no flag:

```bash
swift-pwa drive eval "fetch('/api/x').then(r => r.status)"
swift-pwa drive eval "(async () => (await navigator.mediaDevices.enumerateDevices()).length)()"
```

This is worth stating because no backend does it — Apple's `evaluateJavaScript`,
WebKitGTK, WebView2 and Android's WebView all hand the `Promise` object back
verbatim, where it fails to serialize. `drive` waits client-side by polling the
same `eval` verb (as `--wait` does), so it needs no app-binary change and
behaves identically everywhere.

- **A throw is an error, not a value** — `E_EVAL_THREW` carrying the
  exception's name and message (`ReferenceError: …`). Caught in the page
  rather than left to the engine, because the engines disagree: WebKit fails
  the evaluation, while WebView2 completes it with `null`, the same answer as
  a script whose value really is `null`.
- **A rejection is an error, not a value** — `E_EVAL_REJECTED` carrying the
  rejection's message.
- **`--timeout` bounds the wait.** A promise that never settles fails at the
  deadline saying so, rather than hanging forever.
- **A page that navigates mid-flight** fails `E_EVAL_LOST` rather than hanging.

Nothing about non-promise scripts changed. The script is run through indirect
`eval`, so it is still a *program*, not an expression: statements work,
declarations still land on the global object and persist for the life of the
app, and the result is still the completion value (`window.a = 1; window.b = 2`
→ `2`).

> **Pages that forbid `eval`.** If the page's CSP has no `unsafe-eval`, the
> promise-awaiting path can't run and `drive` falls back to evaluating the
> script directly — the old behaviour, promises included, and on Windows a
> throw there still reads as `null`. Detection runs a
> harmless constant through `eval` *before* your script, so a blocked page never
> executes it twice.

## Related

- [android-on-device-testing.md](android-on-device-testing.md) — driving the
  page over CDP on Android, which the driver doesn't replace.
- [agent-tools.md](agent-tools.md) — the shipping counterpart: exposing an app's
  *own* commands to an agent, which this transport is meant to carry.
- [proposals/swift-pwa-app-driver.md](proposals/swift-pwa-app-driver.md) — the
  design behind both.
