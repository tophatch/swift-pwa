# JavaScript API

The `__SWIFT_PWA__` object is injected at document-start by `bridge.js`,
so every command call works before user JS loads. Three primitives —
unary `invoke`, server-streaming `subscribe`, and duplex `session` —
cover every plugin.

```js
// Unary: returns a Promise.
const result = await __SWIFT_PWA__.invoke(commandName, payload);

// Streaming (server → client): returns an unsubscribe function. The
// callback fires on every yielded chunk; `end` and errors are surfaced
// internally.
const unsub = __SWIFT_PWA__.subscribe(commandName, payload, (chunk) => {
    /* ... */
});
unsub();

// Duplex session (client ⇄ server): open once, then push frames *into*
// the running subscription while receiving downstream events. Returns
// { push, close }. See "Duplex sessions" below.
const sess = __SWIFT_PWA__.session(commandName, openArgs, {
    onChunk: (event) => { /* server → client */ },
    onError: (err) => {},
    onEnd: () => {},
});
sess.push(frame);   // client → server, into the open session
sess.close();
```

The wire envelope (`{v, ep, kind, id, cmd, payload}`) is identical across
WKWebView, WebKitGTK, and WebView2 — same JS code runs unchanged on
every backend.

## Record shape on the wire

**Object keys arrive sorted, and the same value always encodes to the same
bytes.** Swift's `JSONEncoder` does not preserve declaration order for
synthesized `CodingKeys` — it emits them in hash order, which differs *per
encode* and again per process — so before this was pinned, two `invoke` calls
returning an identical record could put its fields in different orders, and
`JSON.stringify(a) === JSON.stringify(b)` (the obvious way for a page to ask
"did this change?") never matched. Every frame's keys are sorted at the single
point all five backends deliver through, nested objects included, whichever
handler produced them.

The order is Unicode code point, the order `JSONEncoder`'s `.sortedKeys` writes:
uppercase before lowercase (`B` before `a`), and digits compared one at a time
(`a10` before `a2`). Don't rely on the order to mean anything; rely on it being
the same every time.

So this is safe:

```js
const before = JSON.stringify(await __SWIFT_PWA__.invoke('items.list'));
// ...later...
const after = JSON.stringify(await __SWIFT_PWA__.invoke('items.list'));
if (before === after) { /* genuinely unchanged */ }
```

Two things this does *not* promise. Key **order** is fixed, but an optional
Swift property that is `nil` is still omitted rather than sent as `null`, so a
record's key **set** can differ between calls when a field goes from absent to
present — a real change, correctly reflected. And ordering applies to what
crosses the bridge as JSON; a plugin that hands you a pre-serialized string is
responsible for its own contents.

A reply or chunk that isn't well-formed JSON — bytes a raw `register` handler
built by hand, say — rejects that call with `E_ENCODE`, naming the byte where
it stopped, rather than reaching the page.

## Navigating away

Everything a page subscribes belongs to *that document*, not to the window.
Navigate the window — a link, `location.assign`, a router that does a real page
load — and the runtime cancels every stream, session, and in-flight `invoke`
the old document opened, before the new document's scripts run. Nothing to
unsubscribe on the way out, and no need for a `pagehide` handler to clean up.
(Saving data on the way out is a different matter — see
[Closing and quitting](#closing-and-quitting).)

That works because `bridge.js` mints an **epoch** per document and announces it
on the channel at document start; `ep` on every frame in both directions is the
same value. A frame stamped with a departed document's epoch is dropped rather
than resolved, which matters because correlation ids restart at `1` in each
document: without it a stream that outlived its document would deliver against
whatever the *new* document has since put in that id — its own handler, for a
different channel, with no error anywhere. Since the epoch travels on the wire
rather than through a per-backend navigation callback, all five platforms behave
identically, including the three whose webviews expose no `didCommit` equivalent.

Only the top frame takes part. `bridge.js` is injected into subframes too, and
a subframe announcing its own epoch would read as a navigation and cancel the
parent's subscriptions — so a subframe sends unstamped frames instead and keeps
the behaviour it has always had here: its correlation ids share the window's id
space, and replies are delivered to the top frame. You can't drive the bridge
from an embedded frame anyway: `bridge.js` is injected into the top frame only,
so an `<iframe>` has no `__SWIFT_PWA__` to call. Your own same-origin content
reaches it through `window.parent.__SWIFT_PWA__`, which works on every backend
and is where the reply arrives regardless.

One limit: the teardown is triggered by the new document announcing itself, so
a window navigated to content that runs no JavaScript at all (a PDF or an image
loaded directly into the webview) keeps the previous document's streams alive
until the next real document or until the window closes. They can't misroute —
nothing is there to receive them — but they do keep running.

To discover what's actually wired up at runtime — which opt-in plugins
the Swift side installed, plus any custom commands — call `__platform.info`.
It returns the live command list so the page can feature-detect instead
of guessing:

```js
const info = await __SWIFT_PWA__.invoke('__platform.info');
// { os, commands, tempDir, physicalMemoryBytes, appMemoryLimitBytes, deviceName }
if (info.commands.includes('biometric.authenticate')) { /* show the unlock button */ }
```

`physicalMemoryBytes` is the total device RAM (exact and uncapped — a strictly
better signal than `navigator.deviceMemory`, which is quantized, capped at 8 GB,
and absent in WKWebView/iOS). `appMemoryLimitBytes` is the per-app ceiling where
the OS defines one (Android's large-heap class), else `null`. Both are static
for the session; for a live "available now" read and a memory-pressure event,
see [`system.*`](#system).

`deviceName` is what to call this device in something a person reads — a
"continue reading on…" list, a sync sidecar, a bug report. Use it instead of a
hostname: `ProcessInfo.hostName` is `localhost` on every Android device, which
is how "continue reading from localhost" ends up in an app's UI. It's the model
on Android, the device's own name on iOS, and the hostname on the three
desktops, never empty.

For a *typed* catalog rather than just names, `__bridge.describe` returns one
`CommandDescriptor` (`{ name, kind, args, result, inbound? }`) per command
registered with a typed handler — the input to the typed-client generator:

```js
const catalog = await __SWIFT_PWA__.invoke('__bridge.describe');
```

`swift-pwa codegen` turns that catalog into a typed TypeScript client over
`__SWIFT_PWA__` (typed `invoke` / `subscribe` / `session` call sites). You don't
need to capture `__bridge.describe` by hand: run `swift-pwa codegen` in your
app's directory and it builds the app, dumps the catalog headlessly, and writes
`bridge.ts` in one step — see [docs/swift-api.md](swift-api.md#typed-client-codegen).

## Closing and quitting

A page hears it's going the way it would in a browser — `visibilitychange` to
`hidden`, then `pagehide` — whether its window is closing or the app is
quitting, on every backend. Flush there, and nothing else is needed:

```js
document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "hidden") __SWIFT_PWA__.invoke("prefs.save", pending);
});
```

The runtime makes that true rather than leaving it to the platform, which
otherwise gave the page nothing: a quit never closed a window at all, and a
closing window stopped its bridge in the same turn it said `willClose`. Now a
closing window is taken off screen, `willClose` is delivered to
`window.subscribe` while the bridge is still up, and the page is navigated to a
blank document so it runs its genuine unload. The invokes its handlers post are
**allowed to finish** — unlike an ordinary navigation, which cancels them —
before the window goes or the process exits. It's bounded: 1 s for a window, 3 s
for a quit. The Swift half, `ctx.beforeClose`, runs after the page; see
[swift-api.md](swift-api.md#before-a-window-closes-or-the-app-quits).

On **iOS and Android** there is no quit: going to the background is the last
moment an app is sure to run, and the page gets `visibilitychange` to `hidden`
there. The runtime keeps the app running until the invokes that handler posted
have finished. `pagehide` doesn't fire, because the page isn't leaving.

Handle `visibilitychange`, not only `pagehide`: it's the one signal that covers
backgrounding too, and it's what web guidance recommends for the same reason.

## Duplex sessions (`session`)

`subscribe` is one-directional — the server streams to you and you can only
*close* it. A **session** is the two-way version: you open it once, then push
client frames *into* the running subscription while downstream events arrive on
the same correlated channel. Use it for live, interactive streams a plain
`subscribe` can't express — continuous-mic evaluation, an interactive
generation loop, a collaborative feed.

```js
// Open. `openArgs` is the one-time opening payload (like a subscribe payload).
const sess = __SWIFT_PWA__.session('speech.evaluate', { lang: 'en' }, {
    onChunk: (event) => renderPartial(event),   // server → client, many
    onError: (err) => showError(err),
    onEnd: () => finalize(),                     // server finished the stream
});

// Push client frames into the open session (fire-and-forget). A no-op once
// the session has ended or been closed.
mic.on('data', (pcm) => sess.push({ pcm }));

// Close it (half-nothing fancy — sends an unsubscribe under the hood).
sess.close();
```

The Swift side of a session is a `registerSession` command (see
[docs/swift-api.md](swift-api.md)). Notes:

- **Ordering** is preserved: pushes travel the same single message channel as
  the open, in send order.
- **No back-pressure JS→Swift.** The native `postMessage` can't block, so pushes
  are buffered with a bounded, drop-oldest policy — a client that floods faster
  than the handler drains loses the *oldest* buffered frames. (The Swift side
  sizes the buffer per command and can observe the drop count; see
  [docs/swift-api.md](swift-api.md#duplex-sessions).) If you can't tolerate loss
  (e.g. a command channel), ack-gate in your own protocol: have the handler
  yield a downstream event and wait for it before pushing the next frame.
- **Binary** (audio, images) rides in a frame as base64, same as every other
  binary on the bridge.
- A malformed push (one that doesn't decode to the handler's frame type) is
  dropped and logged — it doesn't tear the session down.

Live demo: the **Duplex session** card in `Examples/HelloPWA/web/index.html`
(push numbers, the handler keeps a per-session running total and streams it back).

## Built-in plugins (auto-installed on every backend)

### `window.*`

```js
const { id }     = await __SWIFT_PWA__.invoke('window.id');
const { ids }    = await __SWIFT_PWA__.invoke('window.list');
await __SWIFT_PWA__.invoke('window.setTitle',      { title: 'Hello' });
const { title }  = await __SWIFT_PWA__.invoke('window.title');
await __SWIFT_PWA__.invoke('window.setSize',       { width: 1024, height: 768 });
const { width, height } = await __SWIFT_PWA__.invoke('window.size');
await __SWIFT_PWA__.invoke('window.setPosition',   { x: 100, y: 100 });
const { x, y }   = await __SWIFT_PWA__.invoke('window.position');
await __SWIFT_PWA__.invoke('window.focus');
await __SWIFT_PWA__.invoke('window.minimize');
await __SWIFT_PWA__.invoke('window.maximize');
await __SWIFT_PWA__.invoke('window.setFullscreen', { on: true });
const { value: isFullscreen } = await __SWIFT_PWA__.invoke('window.isFullscreen');
await __SWIFT_PWA__.invoke('window.close');

const { value: canSnapshot } = await __SWIFT_PWA__.invoke('window.canSnapshot');
const shot = await __SWIFT_PWA__.invoke('window.snapshot');
// { pngBase64, width, height, bytes }

// Streaming: didFocus / didBlur / didResize / didMove / didMinimize /
// didDeminiaturize / didEnterFullscreen / didExitFullscreen / willClose.
const unsub = __SWIFT_PWA__.subscribe('window.subscribe', {}, (event) => {
    console.log(event.type, event);
});
```

`Window.position()` / `setPosition` / `.didMove` are no-ops on the GTK4
backend (Wayland refuses to give apps their own position). On iOS a window
fills its scene, whose size is the user's to set, so `setSize`, `setPosition`,
`minimize` and `maximize` do nothing there; `window.size` reports the scene's.

On a phone or tablet the window already fills the screen, so
`window.setFullscreen` hides the system UI over it: the status bar on iOS ([ios-setup.md](ios-setup.md#fullscreen)), the status and
navigation bars on Android
([android-setup.md](android-setup.md#fullscreen-cutouts-and-corners)).

#### A picture of your own content

`window.snapshot` returns the webview's rendered pixels as a PNG. For a
worked crossfade, see
[Making it feel native](tutorials/making-it-feel-native.md#animate-a-change-with-a-picture-of-the-page). It exists
because the web has no API that rasterises a DOM subtree: the libraries that
fill that gap re-implement the renderer in JavaScript, which is slow and blind
to shadow-root CSS and `@font-face` — and the engine already has the pixels.
The use it was asked for is an app animating its own content: snapshot the
outgoing page, jump the DOM to the next one, peel the snapshot away on a canvas
overlay with the live page underneath.

```js
const { pngBase64, width, height } = await __SWIFT_PWA__.invoke('window.snapshot');
const bitmap = await createImageBitmap(
    await (await fetch(`data:image/png;base64,${pngBase64}`)).blob()
);
canvas.width = width;              // device pixels, not CSS pixels
canvas.height = height;
canvas.getContext('2d').drawImage(bitmap, 0, 0);
```

Pass `rect` to picture one part of the window — in CSS pixels relative to the
viewport, which is what `getBoundingClientRect()` returns:

```js
const r = page.getBoundingClientRect();
const shot = await __SWIFT_PWA__.invoke('window.snapshot', {
    rect: { x: r.x, y: r.y, width: r.width, height: r.height }
});
```

Pass `scale` for a smaller picture: a factor in (0, 1] on its width and
height, so `1 / devicePixelRatio` gives CSS pixels. It's the way to a cheaper
picture when the part you need is the whole window, as a page turn on a phone
is. It combines with `rect`:

```js
const shot = await __SWIFT_PWA__.invoke('window.snapshot', { scale: 1 / devicePixelRatio });
```

Six things worth knowing:

- **`width` / `height` are device pixels.** On a Retina or high-DPI display
  they are `devicePixelRatio` times the window's CSS size. Size the canvas in
  device pixels and scale it down in CSS, or the picture is soft.
- **Take it before you mutate the DOM.** Every backend flushes pending layout
  first, so a snapshot taken *after* the change shows the change — which is the
  opposite of what a transition wants.
- **A `rect` is cut out before the PNG is encoded**, and the encode is most of
  what a snapshot costs, so a quarter of the window costs roughly a quarter.
  It is clipped to the viewport and widened to whole CSS pixels, so the
  picture is `width * devicePixelRatio` wide; a rect wholly outside the
  viewport, or with no area, fails with `E_DECODE`. It lands where the page
  meant at any zoom (Android zooms a page out when its content overflows) and,
  on iOS, whether or not the page is `viewport-fit=cover`.
- **`scale` shrinks the picture before the encode as well**, so half the
  width and height costs roughly a quarter. The picture is
  `width * devicePixelRatio * scale` wide, at least one pixel. A smaller
  picture drawn at the same CSS size is softer, which a picture that is about
  to move rarely shows. A `scale` above 1, at or below 0, or not a number
  fails with `E_DECODE`.
- **Ask `window.canSnapshot` first** rather than catching `E_UNIMPLEMENTED` per
  call. It answers without rendering anything, so an app can offer the feature
  or fall back once at startup.
- **On macOS it leaves out `backdrop-filter`.** A blurred panel comes back
  unblurred, because there the window server applies the blur and the snapshot
  renders the page's layers without it. iOS, Android and Windows include it.
  Hide blurred chrome before snapshotting a page you'll show in its place.

It is the webview's pixels, not the screen's, so it works while the window is
occluded or in the background and needs no screen-recording permission
anywhere. The cost is a full-window PNG encode plus base64 — `bytes` reports
the PNG's own size before base64, which is the number to watch if you are
driving an animation with it.

**What it costs, measured.** A full-window PNG of a page of body text is ~60 ms
on macOS, iOS and both Linux backends. **Windows (239 ms) and Android (406 ms)
are four to seven times slower** — a bigger surface, PNG-encoded and, on
Android, base64'd across the JNI boundary. Design for that: on those two, pass
a `rect` for the part you animate, and take the picture when the gesture starts
rather than during it. The top-left quarter of a page of body text measured
120 ms against 316 ms for the whole window on a Galaxy Z Fold7, and 131 ms
against 209–578 ms on a Windows 11 arm64 laptop. The per-platform table is in
the README's footnote 35.

**Android captures the composited surface**, through `PixelCopy` rather than
the view's own draw, because a software `View.draw` misses every GPU layer —
a full-screen `<canvas>` came back as one flat colour while the DOM around it
was perfect. The consequence: on Android the window has to be **on screen**
for the best capture. A backgrounded window falls back to the view's draw,
which still returns the DOM but not `<canvas>`, WebGL or video. The other four
backends snapshot through their renderer and have neither limitation.

**On Windows the pixels are colour-managed.** `CapturePreview` returns the
display's colour space with that display's ICC profile embedded in the PNG, so
on a wide-gamut monitor a page's `#0000ff` comes back as `#2200ff` — the same
colour, different numbers. Drawing it renders correctly; sampling the bytes and
expecting your own sRGB values back does not work there. A `rect` goes through
a different capture (DevTools' `Page.captureScreenshot`, since `CapturePreview`
takes no region), and how that one handles a wide-gamut display hasn't been
measured: on an sRGB display both return the page's own values.

**On iOS the picture can be taller than your page thinks.** A page that is not
`viewport-fit=cover` has a layout viewport inset by the status bar and home
indicator, while the webview covers the whole screen — so `height` exceeds
`innerHeight * devicePixelRatio` and the content is offset within the picture.
Use `viewport-fit=cover`, or account for `env(safe-area-inset-top)` yourself.
A `rect` doesn't have this problem: it is placed in the page's own viewport.

### `app.*`

Process-level lifecycle and identity — the things `window.*` deliberately
doesn't cover. `window.close` closes a *window*; `app.quit` exits the
whole process (on macOS, closing the last window leaves the app alive in
the menu bar, so a "Quit" button wants `app.quit`).

```js
await __SWIFT_PWA__.invoke('app.quit');              // clean exit (code 0)
await __SWIFT_PWA__.invoke('app.quit', { exitCode: 1 });
const { value: name }    = await __SWIFT_PWA__.invoke('app.name');
const { value: version } = await __SWIFT_PWA__.invoke('app.version');

const { value: dataDir }  = await __SWIFT_PWA__.invoke('app.dataDir');
const { value: cacheDir } = await __SWIFT_PWA__.invoke('app.cacheDir');

const { path, survivesUninstall } = await __SWIFT_PWA__.invoke('app.documentsDir');
```

`app.name` / `app.version` read the bundle's `Info.plist`
(`CFBundleDisplayName` / `CFBundleShortVersionString`). `name` falls back
to the process name when no bundle is present; `version` is the empty
string on hosts without an `Info.plist` (Linux / Android).

### What an app is called when there's no bundle

`app.name` is not cosmetic: `app.documentsDir` is derived from it, so a name
that changes moves the user's folder. The sources, in order — a name the
backend installed (Android's Activity label, or `AppPlugin.setDisplayName`), the
name the bundler embedded (below), the name `pwa.json` gives, passed through by
`swift-pwa dev` / `drive` / the catalog dump, and then the bundle, falling back
to the executable.

That middle source exists because a SwiftPM target name **can't contain a
space**. Before it, an app whose `pwa.json` said `"Aether Reader"` answered
`AetherReader` from a `swift build` binary and `Aether Reader` once bundled — so
a development run created an empty `~/Documents/AetherReader` beside the user's
real library and showed it as empty. The private `dataDir` / `cacheDir` still
differ between the two on purpose: a driven run keeping its own state off the
installed app's is useful, and a shipped app scopes them by bundle id anyway.

**Linux and Windows have no `Info.plist`, so the bundler writes the name where
each platform keeps one** (#263). `Bundle.main.infoDictionary` is empty there
(measured), so before this an installed app answered its executable name — the
target name — and put the user's folder in `Documents\ExampleReader`. Now:

- **Windows**: `swift-pwa build --target windows` writes a version resource into
  the `.exe` — `ProductName` and `FileDescription` from `pwa.json`'s `name`, the
  version from `version` — and the runtime reads `ProductName` back. It is also
  what Explorer and Task Manager show.
- **Linux**: the runtime reads `Name=` from the `.desktop` entry installed at
  `<prefix>/share/applications/<exe>.desktop` beside `<prefix>/bin/<exe>` —
  where the AppImage bundler puts it, and where a distro package would.

**This name does not move `app.dataDir`, `app.cacheDir` or the webview's
storage.** Those were scoped by executable name on these two platforms in every
earlier release; renaming them would strand each user's `localStorage` and
IndexedDB to tidy a folder name. Only `app.name` and `app.documentsDir` follow
it. A bare `swift build` binary has no resource and no `.desktop` entry, so it
keeps answering its executable name outside the tooling.

`AppPlugin.setDisplayName` still overrides all of this, and is what Android's
backend calls with the Activity label — but unlike the bundled name it *does*
feed the private containers, so calling it on a shipped Linux or Windows app
moves `dataDir` too.

`app.dataDir` / `app.cacheDir` return the platform's per-app **persistent**
and **disposable** writable directories (created on first call) —
`~/Library/Application Support/<bundle-id>` and `~/Library/Caches/<bundle-id>`
on macOS, the XDG data/cache dirs on Linux, `%APPDATA%` / `%LOCALAPPDATA%`
on Windows, the Activity `filesDir` / `cacheDir` on Android. `dataDir` is
where you extract a downloaded content pack (see `fs.extractZip`); the OS
may evict `cacheDir` at any time, so only put regenerable artifacts there.

`app.documentsDir` is the third and the different one: the folder this app owns
**that the user can see** — `~/Documents/<App>` on macOS, `$XDG_DOCUMENTS_DIR/<App>`
on Linux, `Documents\<App>` on Windows, `/sdcard/Documents/<App>` on Android
(which needs no permission), and the app's own `Documents` container on iOS.
Created on first call. It is where content the *user* should keep belongs —
books they added, documents they authored — as against the two above, which are
the app's private containers and go when the app does.

It's a real path everywhere, so it can be passed straight to
[`serveDirectory`](swift-api.md#serving-extra-directories-content-packs) and
streamed with ranges — which is what makes it the default library location.

`survivesUninstall` is the one fact to branch on, and it is **false on iOS**,
where the visible Documents folder lives inside the app container and is removed
with the app. An app that knows can offer an export instead of implying a
permanence the platform won't provide. (iCloud's `NSUbiquitousContainers` is the
iOS answer and needs an entitlement a free team can't have, so it isn't the
default — see [ios-setup.md](ios-setup.md).)

#### `app.lastWindowClosed` — what closing the last window does

```js
const { value } = await __SWIFT_PWA__.invoke('app.lastWindowClosed');
// → "reopen" | "keep-running" | "quit"

// Setting replies with the value now in force, so a checkbox round-trips
// in one call:
await __SWIFT_PWA__.invoke('app.lastWindowClosed', { value: 'quit' });
```

**macOS only** in effect — it's the one platform here where an app
outlives its windows; Linux and Windows exit when the last one closes,
and the value is stored but ignored there. `reopen` (the default) keeps
the app running and brings the window back when it's next activated;
`keep-running` stays windowless; `quit` terminates. See
[docs/macos-setup.md](macos-setup.md#what-happens-when-the-last-window-closes-macoslast_window_closed).

#### `app.icon.list` / `app.icon.set` — the icon the user picks

```js
const { current, alternates, supported } = await __SWIFT_PWA__.invoke('app.icon.list');
// supported: false → leave the setting out (macOS, Windows, Linux)
// alternates: the names in pwa.json's alternate_icons, sorted; current: one of them, or null for the primary

await __SWIFT_PWA__.invoke('app.icon.set', { name: 'sketch' }); // { name: null } → the primary icon
```

iOS and Android only. On iOS the system confirms the change with an alert
of its own, and `set` resolves when the person dismisses it; the page doesn't
run while the alert is up, so don't await it on a path that has to carry on.
An undeclared name fails with `E_NOT_FOUND`, and `set` on a platform without
alternate icons with `E_UNIMPLEMENTED`. The icons themselves — and the dark,
clear and tinted art each can carry — come from `pwa.json`; see
[app-icons.md](app-icons.md).

The change applies to the very next close — nothing is cached at launch —
so this is the command to put behind a preference checkbox. **Storing the
user's choice is your app's job**: `pwa.json`'s `macos.last_window_closed`
sets the launch default, and re-applying a remembered preference over it
is one `invoke` at startup. The runtime deliberately doesn't persist it,
so there's never a question of which of the two wins.

#### `app.openFile` — OS "Open With" / launch-with-file

When the OS launches (or foregrounds) your app *with* a document — Finder /
Explorer "Open With", `open -a MyApp file`, a file double-clicked on a type
your app handles — the file path(s) arrive as a **server-push event** on the
`app.openFile` channel. Subscribe with `on` (see [`events.*`](#events--server-initiated-push)):

```js
__SWIFT_PWA__.on('app.openFile', ({ paths, names, mimeTypes }) => {
    paths.forEach((path, i) => openDocument(path, names[i], mimeTypes[i]));   // read via fs.readBinary
});
```

Key points:

- **Cold-start safe.** The most common case is *the file launches the app*, so
  the open event fires before the WebView (and this listener) exists. The event
  is emitted **retained**, so it replays to your listener as soon as you
  subscribe — you never miss the launch file. (Consequence: a manual page reload
  re-subscribes and re-receives the launch file; ignore a repeat if that matters.)
- **Payload** is `{ paths: string[], names: string[], mimeTypes: (string | null)[] }`,
  index-aligned — selecting multiple files in one "Open With" delivers them as
  one event. `names[i]` is the file's name: on Android `paths[i]` is a
  `content://` URI whose last segment is often an id, so the name comes from
  the provider; elsewhere it's the path's last component. `mimeTypes[i]` is the
  type the sending app or provider declared, or `null` when none was — always
  `null` for a desktop open, where the name already says what the file is. So
  `mimeTypes[i] ?? typeFromName(names[i])` works on every platform.
- **macOS sandbox.** A file handed over by Launch Services is readable via
  `fs.readBinary` — the runtime holds the security-scoped grant for the session,
  so no extra step is needed on your side.

You still have to **declare** which file types your app handles (the event only
fires for a launch the OS routes to you, or an explicit `open -a`). On Apple that
goes through the `info_plist` passthrough (see [macos-setup.md](macos-setup.md)):

```json
"macos": { "info_plist": { "CFBundleDocumentTypes": [
    { "CFBundleTypeName": "Image", "CFBundleTypeRole": "Viewer",
      "LSItemContentTypes": ["public.png", "public.jpeg"] }
] } }
```

Platform coverage: **macOS** (`application(_:open:)`) and **iOS**
(`scene(_:openURLContexts:)`, including cold-launch) via Launch Services;
**Linux** and **Windows** via the launch file-argument convention (`.desktop`
`Exec=… %F` / file-association argv); and **Android** via `ACTION_VIEW` /
`ACTION_SEND` intents (declare the handled MIME types with
[`android.document_types`](android-setup.md#file-associations-androiddocument_types),
which generates the intent-filters). On Android `paths` are `content://` URIs —
read them with `fs.readBinary` the same way; the URI's read grant is held for
the launching activity's lifetime.

#### `app.openURL` — inbound deep links

The other direction of [`system.openURL`](#systemopenurl--hand-a-url-to-the-operating-system):
when the OS routes a URL in one of *your* schemes to your app — a `myapp://…`
link clicked in Mail, `open myapp://x`, an Android notification — it arrives as
a **server-push event** on the `app.openURL` channel:

```js
__SWIFT_PWA__.on('app.openURL', ({ url }) => router.go(url));
```

Key points:

- **Cold-start safe**, the same way `app.openFile` is: the link usually *launches*
  the app, so the event fires long before your listener exists. It's emitted
  **retained** and replays on subscribe. Subscribe at startup, not behind a
  click — deferring it loses exactly the case the channel exists for.
- **Payload** is `{ url: string, urls: string[] }`. One OS event can carry
  several URLs (`open myapp://a myapp://b`), so `urls` is the full list and
  `url` is the first — destructure `{ url }` for the ordinary single-link case.
  They're batched into one event rather than emitted one apiece because
  retention keeps only a channel's *latest* value, and a late subscriber would
  otherwise see only the last link.
- **An OAuth callback arrives here on Android and not on iOS.** `auth.authorize`
  catches the redirect on Android by matching `state` against URLs on this
  channel — everything that doesn't match stays an ordinary deep link and still
  reaches your handler. On iOS `ASWebAuthenticationSession` takes the callback
  directly, so it never appears here at all and your router doesn't have to
  filter authorization codes out of it. See [docs/auth.md](auth.md).
- **A separate channel from `app.openFile`**, deliberately: a path to read and a
  URL to route are different payloads, and an app that handles documents
  shouldn't start receiving deep links it never declared. A `file://` URL counts
  as a document and goes to `app.openFile`.

**Declare the schemes you handle** with the top-level `url_schemes` key — the
event only fires for a URL the OS actually routes to you:

```json
"url_schemes": ["myapp"]
```

One list covers all five platforms (a scheme is the same string everywhere,
unlike a file type), and `swift-pwa build` turns it into the registration each
one needs: Apple `CFBundleURLTypes`, an Android `ACTION_VIEW` +
`BROWSABLE` intent-filter, a `.desktop` `x-scheme-handler/…` entry with
`Exec=… %U`, and an MSIX `windows.protocol` extension — or, for the portable
Windows exe, a `register-url-schemes.cmd` the user runs once.

> **`url_schemes` and `external_urls.schemes` are different lists.** This one is
> what your app *handles*; that one is what it may *open*. An app that opens its
> own deep links (a notification that re-enters the app, say) needs the scheme in
> both — declaring it as handled does not grant permission to launch it, because
> most apps want only one of the two.

A system-owned scheme (`https`, `mailto`, `file`, …) is refused at build time:
handling `https://` links is app-link / universal-link verification, a different
mechanism with its own server-side proof, which this doesn't cover.

Walkthrough: [docs/tutorials/receiving-deep-links.md](tutorials/receiving-deep-links.md).

### `system.*`

Device / OS facts that aren't application identity (`app.*`) or window state
(`window.*`). Auto-installed on every backend.

```js
const m = await __SWIFT_PWA__.invoke('system.memory');
// { physicalBytes, availableBytes, appLimitBytes, lowMemory }
if (m.availableBytes != null && m.availableBytes < 256 * 1024 * 1024) {
    shrinkCaches();   // running low right now
}
```

`system.memory` is a **live, point-in-time** read (unlike the static totals on
`__platform.info`), so call it on a debounce before growing a cache — not per
frame. Fields:

- `physicalBytes` — total device RAM (same as `__platform.info`'s
  `physicalMemoryBytes`).
- `availableBytes` — allocatable right now, or `null` where the platform gives
  no portable signal. **On iOS this is the remaining per-app headroom before the
  OS jetsams you** (`os_proc_available_memory()`) — the number a memory-scaled
  cache actually wants — which is why iOS reports it here and leaves
  `appLimitBytes` `null`.
- `appLimitBytes` — the per-app OS ceiling (Android's large-heap class), else
  `null` (desktop, iOS).
- `lowMemory` — the OS's own "under pressure" flag on Android
  (`MemoryInfo.lowMemory`); a heuristic (`availableBytes` below ~⅛ of physical)
  elsewhere.

#### `system.memoryPressure` — shed caches before you're killed

The OS asking your app to free memory *before* it kills the process. A
server-push event on the [`events.*`](#events--server-initiated-push) bus:

```js
__SWIFT_PWA__.on('system.memoryPressure', ({ level }) => {
    // level ∈ 'warning' | 'critical'
    shrinkCaches(level);   // e.g. drop to LOD-only, force-drain LRUs
});
```

Platform coverage: **iOS / macOS** via `DispatchSource.makeMemoryPressureSource`,
**Android** via `onTrimMemory` (`RUNNING_LOW`/`RUNNING_MODERATE` → `warning`,
`RUNNING_CRITICAL`/`COMPLETE` → `critical`). **Linux and Windows have no portable
signal, so the event never fires there** — treat it as best-effort and always
also size caches from `system.memory` so you degrade gracefully where there's no
pressure feed.

#### `system.openURL` — hand a URL to the operating system

Opens a URL **outside** the app: the default browser for `https`, the mail
client for `mailto`, whichever app registered a custom scheme.

```js
const { opened } = await __SWIFT_PWA__.invoke('system.openURL', {
    url: 'https://example.com/docs',
});
if (!opened) showFallback();   // nothing on this machine handles it
```

`opened: false` is an answer, not a failure — a deep link into an app the user
may not have installed comes back `false` rather than throwing, so you can offer
something else. Two things *are* errors:

| Code | Meaning |
|---|---|
| `E_URL_SCHEME` | The app hasn't declared this scheme — see below. |
| `E_URL` | Not a URL the system can open: unparseable, a `pwa:` / `file:` / `javascript:` URL, or **a URL on the app's own origin** — including the `https://swift-pwa.local` the Windows and Android backends serve the bundle from. Handing those to the OS opens a browser on a page only the app can answer. |

**Declaring schemes.** `http`, `https`, `mailto` and `tel` work out of the box.
Anything else — an app's own deep-link scheme, a conferencing handler — has to
be declared, because opening a URL launches whatever is registered for it and
the page asking isn't always your own code (`bridge.js` runs in subframes too,
and a link in user-authored content is written by the user):

```json
"external_urls": { "schemes": ["things", "obsidian"] }
```

`swift-pwa init` seeds that into `ctx.externalURLs.declare(schemes:)` in
`App.swift`, which is what the running app reads; `swift-pwa build` rejects a
scheme that can't be one. A refusal logs a diagnostic naming the fix, because
all the page sees is an error code.

**When you can't know the schemes in advance**, opt out of the allowlist:

```json
"external_urls": { "allow_any_scheme": true }
```

This is for an app whose URLs are written by the person using it rather than by
its own code — a note with whatever deep link they typed, where the list is
"whatever they have installed". An allowlist there can only be a guess, and the
app they own that you didn't list is refused with no fix short of a rebuild,
while the OS is already the thing that decides what a scheme routes to (an
unhandled one answers `{ opened: false }` either way).

It softens nothing else: `pwa:`, `file:`, `about:`, `javascript:`, `data:`,
`blob:` and the app's own origin stay refused, so the `E_URL` row above is
unchanged.

**It applies to the app's own page, not to content it embeds** — on the backends
that can tell the difference. `bridge.js` is injected into every frame, so an
`<iframe>` reaches the same commands; where the backend reports which frame
called, an embedded one keeps the declared allowlist and is refused with
`E_URL_SCHEME` plus a diagnostic saying so. The identity comes from the webview,
never from the page: content that can't be trusted with a capability can't be
trusted to describe itself either.

| Backend | Reports the calling frame | So `allow_any_scheme` is |
|---|---|---|
| macOS, iOS | Yes — `WKScriptMessage.frameInfo` | scoped to the app's own page |
| Android | Yes — `WebViewCompat.addWebMessageListener`; `.unknown` on a System WebView older than ~85 | scoped to the app's own page, or any frame on that fallback |
| Windows | Not needed — embedded content can't reach the bridge at all there | scoped to the app's own page |
| Linux GTK3, GTK4 | **No** — the UI process isn't told (`WebKitFrame` is web-process-extension only) | any frame |

Where it isn't reported, the flag keeps its broader meaning rather than silently
doing nothing — an app that set it would otherwise find its links working on some
platforms and refused on others with no diagnostic that explains why. Either way,
leave it off for an app that hosts other people's content.

> **Platform coverage.** All five.

#### Leaving the app: off-origin links

A main-frame navigation that leaves the app's own origin — a link to a website,
`location.assign` to one, a `target="_blank"` — is **handed to the system
browser**, and the app stays where it was. Loading it in place is what a webview
does by default, and it strands the app: there is no address bar and no back
button, so the window becomes a browser showing someone else's site with no way
home.

Unaffected: same-origin navigation (including a router doing a real page load),
subframes, and `about:` / `blob:` / `data:` URLs, which can't reach another site.
A window opened on `WindowContent.remote` counts *its own site* as the app, so a
wrapper around a web app can navigate that site freely.

Handled on all five platforms. One platform difference worth knowing: on Linux, WebKitGTK's navigation decision
carries no frame information, so a link clicked **inside a cross-origin
iframe** is handed to the browser there while the other backends leave it to
the embed. See [Linux setup](linux-setup.md#links-out-of-the-app) for why, and
what it buys.

To turn it off — for an app that deliberately hosts other people's pages and has
its own way back:

```json
"external_urls": { "off_origin_navigation": "in-app" }
```

#### `alert()`, `confirm()` and `prompt()`

These work on macOS and iOS: a sheet on macOS, a modal alert on iOS, with
`confirm()` returning the button and `prompt()` the entered text. They are
attached to the window that raised them rather than app-modal, so one window's
`confirm()` doesn't block another's. A dialog raised by a cross-origin subframe
names the origin that raised it.

> Before 0.11 `WKWebView` showed nothing for any of the three — it is the only
> engine here with no built-in JavaScript panel, so a page's `alert()` returned
> in 0 ms with nothing on screen and no way to detect it. The other engines
> ship their own: measured, **WebKitGTK 4.1 / 6.0, WebView2 and Android's
> WebView all block the page on `alert()`**, so they were never broken and get
> the engine's dialog rather than a swift-pwa one. If you want one dialog
> everywhere, draw your own — the better answer for an app with its own design
> language anyway.

### `clipboard.*`

```js
await __SWIFT_PWA__.invoke('clipboard.writeText', { text: 'copied!' });
const { text } = await __SWIFT_PWA__.invoke('clipboard.readText');
await __SWIFT_PWA__.invoke('clipboard.clear');
```

`clear()` wipes on Apple; on X11 / Wayland it only relinquishes local
ownership of the selection.

### `permissions.*`

Where a capability stands with the OS right now, and how to ask for it — for
the one kind of permission no web API asks for.

```js
const { state } = await __SWIFT_PWA__.invoke('permissions.status', { name: 'allFiles' });
// 'granted' | 'denied' | 'unavailable'
if (state === 'denied') {
    await __SWIFT_PWA__.invoke('permissions.request', { name: 'allFiles' });
}
```

`granted` is usable now; `denied` is worth a button, because `request` reaches a
prompt or a Settings screen; `unavailable` never becomes granted on this build,
so the app needs its other route rather than a button. Camera, microphone,
location and notifications keep asking through their own web APIs — this is for
`allFiles`, and for the "should I even show this" read that comes first. Full
story, including what each platform answers and what to do when a store won't
approve the permission: [permissions.md](permissions.md).

### `selection.*` — your items in the system selection menu, and when a selection gesture ends

When text is selected with a finger, iOS draws its edit menu beside the
selection and Android its floating toolbar. A page can't add to either, and
it can't tell when the finger lets go: once the platform takes a touch for
selection the page gets no `touchend`, no `pointerup`. These two commands fill
both gaps.

```js
// Your items, first in the platform's own selection menu. An empty list
// puts the menu back as the platform builds it.
await __SWIFT_PWA__.invoke('selection.setActions', { actions: [
    { id: 'highlight', title: 'Highlight' },
    { id: 'note',      title: 'Note' },
] });

const unsub = __SWIFT_PWA__.subscribe('selection.subscribe', null, (event) => {
    if (event.type === 'action') {
        // The selection is still in place: read it from the DOM as usual.
        const range = getSelection().getRangeAt(0);
        apply(event.id, range);
    } else if (event.type === 'gesture') {
        // 'began' when a finger the platform took for selection goes down,
        // 'ended' when it lifts (or the platform ends the gesture itself).
        selectionHeld = event.phase === 'began';
    }
});
```

Both are per window: the items show in the calling window's menu, and the
events are that window's. Ids must be unique and ids and titles non-empty;
anything else is refused with `E_DECODE` rather than shown as a blank item.

Where the items show, per platform:

| Platform              | Menu                                | Notes                                                            |
| --------------------- | ----------------------------------- | ---------------------------------------------------------------- |
| iOS / iPadOS          | the edit menu beside the selection  |                                                                  |
| Android               | the floating selection toolbar      | A change made while a toolbar is open applies from the next one. |
| macOS                 | the right-click menu on a selection | Not on a link's or an image's menu.                              |
| Windows               | the right-click menu on a selection | With a finger, under *…* in WebView2's own small menu.           |
| Linux (GTK3 and GTK4) | the right-click menu on a selection |                                                                  |

`selection.subscribe`'s `gesture` events come from wherever each platform can
see the finger, so a page needs no platform branch: the native view on iOS and
Android, where the page can't; the page's own `pointerdown` / `pointerup` for a
mouse, a pen, and a desktop long press; and on Windows, the touch screen's raw
input for a selection-handle drag, which WebView2 hides from the page. Where
the page sees the press, `began` arrives when it first makes a selection (a
click that only places the caret isn't a selection gesture) and `ended` on its
release. WebKitGTK turns a finger into mouse events (a double-tap or a long
press then drag selects), so on Linux a touch selection reports like a
mouse's. On iOS and Android:

- **A long press reports `began` when the platform takes it**, a moment before
  the selection appears, so a long press away from text gives a `began` /
  `ended` pair with nothing selected. Read the selection, don't infer it.
- **A handle drag reports `began` when the handle is picked up and `ended` as
  the finger lifts.** On iOS the page's own `touchend` for that finger arrives
  only with the next touch, so `ended` is the only timely signal.
- **On Android, a handle drag ends when no part of the selection is left in
  view, or when script changes the selection** — Chromium's rule, not swift-pwa's (measured
  on WebView 157, Android 17). A page that turns under a held handle therefore
  gets `ended` at the turn, and the reader has to pick the handle up again. A
  turn that leaves even a few pixels of the selection on screen keeps the drag
  going. Once Chromium drops the handle, Android cancels the finger's touch
  stream, so neither the page nor swift-pwa sees that finger again until it
  lifts and comes back down.

### `events.*` — server-initiated push

A runtime-owned event bus for events the client *didn't* explicitly request —
a file appeared, an import finished, a background job progressed. Swift pushes
on a named channel and every subscriber (in every window) receives it. Two
convenience helpers wrap the `events.*` commands:

```js
// Subscribe to a channel. `on` returns an unsubscribe function.
const off = __SWIFT_PWA__.on('library:changed', (payload) => {
    console.log('library changed', payload);
});

// Publish from JS. Fans out to every subscriber in every window, so it
// doubles as a cross-window message bus.
await __SWIFT_PWA__.emit('ui:theme', { dark: true });

// A retained channel replays its latest value to subscribers that connect
// later — no more "subscribed too late and missed the event".
await __SWIFT_PWA__.emit('job:progress', { pct: 40 }, { retain: true });

off(); // stop listening
```

The Swift side pushes with `ctx.emit('library:changed', payload)` — see
[swift-api.md](swift-api.md#server-push-events). `on` / `emit` are thin sugar
over `subscribe('events.subscribe', …)` / `invoke('events.emit', …)`; the raw
commands are available if you need them.

## Filled web APIs (no `__SWIFT_PWA__` call, no plugin)

Some things a native app needs are already *standard web APIs* that only some
engines implement. Where that's true, swift-pwa fills the standard API natively
instead of offering a swift-pwa-shaped one beside it — so you write the code
you'd write for the web, once, and it behaves the same on all five platforms.
The fill installs only where the engine lacks the API, and never wraps a real
implementation.

### `navigator.audioSession` — what your audio means to the device

The [W3C Audio Session API](https://www.w3.org/TR/audio-session/). It decides
whether your audio interrupts the user's music or mixes with it, whether it
keeps playing when your app isn't in front, and — on iOS — whether your page
keeps running at all once it's backgrounded.

```js
navigator.audioSession.type = 'playback';   // media, read-aloud, ambient sound
navigator.audioSession.type = 'ambient';    // a game: don't stop the user's music
```

| type | what it means |
| --- | --- |
| `playback` | Media the user chose to hear. Interrupts other audio; keeps playing in the background. |
| `ambient` | Sound that isn't the point — game and UI audio. Mixes with whatever is already playing. |
| `transient` | A short sound that ducks other audio for its duration. |
| `transient-solo` | A short sound that silences other audio for its duration. |
| `play-and-record` | Simultaneous capture and playback — a call, live transcription. |
| `auto` | Let the engine decide. The default. |

Reading `.type` back reports what the *platform* did, which is not always what
you asked for: an OS may coerce or refuse a type, and you want to find that out
rather than assume. `.state` is `"active"`, `"inactive"` or `"interrupted"`
(something else took the audio — a call — and you should pause).

**Set it if you play audio at all.** An app that never does works perfectly in
every foreground test and then stops playing the moment an iPhone user leaves
the app, because WebKit suspends a page's `AudioContext` in the background
unless a session type says otherwise. `UIBackgroundModes` does not fix this and
neither does anything in `pwa.json` — this one line does.

**If you generate audio as you play it** (streaming TTS, procedural music),
schedule chunks on the audio clock rather than from a timer. Timers are
throttled hard when a window isn't visible — measured at 2 Hz on macOS and
~1 Hz on a backgrounded iPhone — while the `AudioWorklet` render thread and
`AudioBufferSourceNode.start(when)` keep perfect time. Chunks of a second or
more, scheduled ahead, ride through it.

**Where it changes what the OS does.** The API is the same on all five — set
it once, never branch — but what the platform does with it is not:

| | `navigator.audioSession` | effect |
| --- | --- | --- |
| macOS, iOS | the engine's own implementation | full — including the background behaviour above |
| Android | filled, over `AudioManager` audio focus | full — `playback` stops other audio, `ambient` leaves it playing |
| Linux (GTK3/GTK4), Windows | filled, recorded and reported | **none** — see below |

On Linux and Windows the type is recorded and reads back, but drives nothing,
because there is nothing for an app to drive: the playing stream belongs to the
*webview's own process* (`WebKitWebProcess`, `msedgewebview2.exe`), and both
platforms set audio policy per-stream by whoever created the stream. Android is
the exception that makes the fill possible there — its audio focus is per-app,
so the shell can hold focus on the webview's behalf.

That costs you less than it sounds. The problems the type exists to solve —
audio stopping in the background, the page being frozen — are measured *not to
happen* on desktop: a minimized GTK3, GTK4 or WebView2 window keeps its audio
clock and its media element running. Set the type anyway, so the one line keeps
working when the user runs your app on a phone.

**You'll be told if you forget.** Forgetting is invisible on the machine you're
developing on, and the platform where it bites is the one you may not own — so
two things point at it, both quiet unless you're actually affected:

- **At runtime**, the first time audio really starts — a media element playing,
  or an `AudioContext` reaching the `running` state — with the type still
  `auto`, one `console.warn` names the consequence and the line to add. A page
  that has already set a type, has an `<audio>` element it never plays, or
  renders through an `OfflineAudioContext` never sees it, and a type set in the
  same handler that starts the sound counts either way round.
- **At build time**, `swift-pwa doctor` says so when your `web/` uses audio and
  mentions no `audioSession` anywhere. It's advisory, never a failure, and it
  names the file it matched — so a bundled framework that merely contains the
  word is dismissed at a glance instead of investigated.

### `navigator.mediaSession` — the lock screen, the notification, the headset button

The [W3C Media Session API](https://www.w3.org/TR/mediasession/). It's what puts
your app in the system's media controls, and what makes a headset button or a
keyboard's play key do the right thing.

```js
navigator.mediaSession.metadata = new MediaMetadata({
  title: 'Chapter 4', artist: 'The Book', album: 'Part One',
  artwork: [{ src: '/covers/book.png', sizes: '512x512', type: 'image/png' }],
});
navigator.mediaSession.playbackState = 'playing';
navigator.mediaSession.setActionHandler('pause', () => audio.pause());
navigator.mediaSession.setActionHandler('nexttrack', () => next());
```

Only the actions you register a handler for are offered by the OS — a transport
button that does nothing is worse than one that isn't there.

**Register a `pause` handler if you play anything long.** Without one, a user
who hits pause on their headphones has no way to stop your audio short of
leaving the app.

| | `navigator.mediaSession` |
| --- | --- |
| macOS, iOS, Linux (GTK3/GTK4), Windows | the engine's own — reaching the OS media keys, the lock screen, and MPRIS / SMTC respectively |
| Android | filled, over a platform `MediaSession` + a transport notification |

Android is the only engine of the five whose WebView doesn't expose the API at
all; without the fill, an Android app playing audio is invisible to the system.

Two Android notes:

- **The notification needs the notification permission.** Media controls appear
  once `POST_NOTIFICATIONS` is granted (Android 13+ asks at runtime); request it
  with the [`notifications.*`](#notifications) plugin. The `MediaSession` itself
  — and therefore media *keys* — works without it.
- **Artwork is fetched by the page, not by the OS.** `MediaMetadata.artwork`
  works — the cover appears on the lock screen and in the notification — but the
  fill reads the image *in your document* and sends the bytes, rather than
  handing the platform your URL. That is why it works at all: an artwork `src`
  in your own bundle sits on a virtual origin no other process on the device can
  resolve, and a `blob:` handle exists nowhere but that document. It also means
  any URL your page can fetch is fair game, including `blob:` and `data:`.

  Two consequences worth knowing. The fill picks the entry closest to **512 px**
  rather than the first or the largest, so offering several `sizes` gets you the
  sharp one without pushing a print-resolution master through the bridge; and
  artwork over **4 MB** is skipped with a `console.warn`, leaving the track
  showing without its image. The text is published immediately and the image
  follows when it loads, so a cover that has to be downloaded never delays the
  controls appearing.

### `navigator.vibrate` — a tick under the finger

The [W3C Vibration API](https://www.w3.org/TR/vibration/), for haptics.

```js
navigator.vibrate(10);             // a light tick: a word found, a tile placed
navigator.vibrate(30);             // a firmer one
navigator.vibrate([20, 80, 20]);   // two taps: on, off, on, in milliseconds
navigator.vibrate(0);              // stop
```

It's safe to call on every platform without checking for it first. What the user
feels depends on the hardware:

| | `navigator.vibrate` | effect |
| --- | --- | --- |
| iPhone | filled, over Core Haptics | a pulse up to 30 ms is a single tap, lighter when shorter; a longer one buzzes for its length |
| iPad | filled | none: no iPad has the hardware |
| Android | the engine's own | the phone's vibration motor. Nothing in silent mode or Do Not Disturb |
| macOS | filled, over the trackpad's haptics | one tap per pulse, whatever its length, and only while a finger is on a Force Touch trackpad |
| Linux (GTK3/GTK4) | filled | none: nothing to vibrate |
| Windows | the engine's own | none on a PC with nothing to vibrate |

It returns `false`, and does nothing, while the page is hidden or before the user
has first clicked, tapped or typed in it. Otherwise it returns `true`, even where
there is nothing to vibrate, so the return value doesn't tell you whether the
user felt anything. Don't make a tick the only sign that something happened.

**On Android, `navigator.vibrate(0)` may not stop a vibration.** On a Galaxy Z
Fold8 (Android 17, WebView 159) a 5000 ms one ran to its end after `vibrate(0)`,
which returned `true`; `vibrate([])` was the same. It's the engine's own
implementation, so the runtime doesn't change it. Keep single pulses short. If you
do have to cut one off, `navigator.vibrate(1)` replaced it on that phone, at the
cost of a small tick.

Android needs the `VIBRATE` permission, which the generated project declares.
It's an install-time permission, so the user isn't asked.

### `setSinkId` — choosing an output device, and where it isn't offered

`HTMLMediaElement.setSinkId()` routes one element's audio to a chosen output.

| | |
| --- | --- |
| macOS, iOS, Windows | supported by the engine — after a media permission grant, `enumerateDevices()` lists outputs with real ids and `setSinkId` accepts them |
| Linux (GTK3/GTK4), Android | **absent, and deliberately not filled** |

Feature-detect it and hide your device picker when it's missing:

```js
if ('setSinkId' in audioEl) { /* offer the user an output picker */ }
```

**Why it isn't filled** where the engine lacks it, when `audioSession` and
`mediaSession` are: `setSinkId` is per-*element*, so a page may legitimately
send one element to the speakers and another to a headset. Anything the native
shell can do is per-*process* — it would route all of the webview's audio or
none — so a fill couldn't honour the contract, and would fail silently when a
page used two elements. Since `'setSinkId' in element` is how you decide whether
to show a picker at all, a fill would make apps offer a control that lies.
Absent is the honest answer.

**Note on measuring this yourself:** device labels and ids are gated behind a
media permission grant on every engine. Call `enumerateDevices()` before
`getUserMedia` has been granted and every platform reports zero outputs — which
looks like a finding and isn't.

## Bar regions — where your own bars can sit beside system UI

`env(safe-area-inset-*)` gives one band per edge. That keeps content clear, but
when system UI covers only *part* of an edge, the inset is still the whole band.
On an iPhone Duo, unfolded, the top inset is an 82pt rail with the status
cluster in its right-hand corner. A header placed with `env()` alone has to sit
below all 82pt, even though most of the rail is empty.

The same goes for the sides. In landscape, and on the Duo's cover screen, the
rail runs down one side with the status cluster at its top, and a vertical
toolbar can sit in the rail below it.

The runtime keeps four properties per edge current on the root, through
rotation, folding and window resizes:

| Property | Meaning |
| --- | --- |
| `--swiftpwa-bar-top-offset` | the top bar's distance from the top edge |
| `--swiftpwa-bar-top-left` / `-right` | its insets from the left and right edges |
| `--swiftpwa-bar-top-height` | the system's bar height there, or `0px` |
| `--swiftpwa-bar-bottom-offset` | the bottom bar's distance from the bottom edge |
| `--swiftpwa-bar-bottom-left` / `-right` | its insets from the left and right edges |
| `--swiftpwa-bar-bottom-height` | the system's bar height there, or `0px` |
| `--swiftpwa-bar-left-offset` | a left-hand bar's distance from the left edge |
| `--swiftpwa-bar-left-top` / `-bottom` | its insets from the top and bottom edges |
| `--swiftpwa-bar-left-width` | the system's bar width there, or `0px` |
| `--swiftpwa-bar-right-offset` | a right-hand bar's distance from the right edge |
| `--swiftpwa-bar-right-top` / `-bottom` | its insets from the top and bottom edges |
| `--swiftpwa-bar-right-width` | the system's bar width there, or `0px` |

Place a bar with them, and centre one thinner than the system's bar:

```css
header {
  position: fixed;
  height: 44px;
  top: calc(var(--swiftpwa-bar-top-offset) + max(0px, (var(--swiftpwa-bar-top-height) - 44px) / 2));
  left: var(--swiftpwa-bar-top-left);
  right: var(--swiftpwa-bar-top-right);
}

nav.tools {
  position: fixed;
  width: 44px;
  right: calc(var(--swiftpwa-bar-right-offset) + max(0px, (var(--swiftpwa-bar-right-width) - 44px) / 2));
  top: var(--swiftpwa-bar-right-top);
  bottom: var(--swiftpwa-bar-right-bottom);
}
```

The `max()` matters. Where no bar region is known the height or width is
`0px`, and without the `max()` the bar would move outward by half its own
thickness.

Every edge has a region in every posture, and regions on neighbouring edges
overlap at the corners. Which bars a layout uses, and which one gives way where
two meet, is the page's decision.

### Split bars

A camera cutout in the middle of an edge leaves no room for a whole bar beside
it, so the region above puts the bar below the cutout, and the page loses that
strip. A page that can lay a bar out in two halves can keep it. Each edge has
four more properties for that:

| Property | Meaning |
| --- | --- |
| `--swiftpwa-bar-top-split-offset` / `-split-height` | where the split bar sits: at the edge, centred on the cutout's line |
| `--swiftpwa-bar-top-gap-left` / `-gap-right` | the gap the halves leave: its insets from the left and right edges |
| `--swiftpwa-bar-left-split-offset` / `-split-width` | the same for a side bar |
| `--swiftpwa-bar-left-gap-top` / `-gap-bottom` | its gap's insets from the top and bottom edges |

`bottom` and `right` follow the same pattern.

```css
.half { position: fixed; height: 44px;
        top: calc(var(--swiftpwa-bar-top-split-offset)
                  + max(0px, (var(--swiftpwa-bar-top-split-height) - 44px) / 2)); }
.half.first { left: var(--swiftpwa-bar-top-left); right: calc(100% - var(--swiftpwa-bar-top-gap-left)); }
.half.second { left: calc(100% - var(--swiftpwa-bar-top-gap-right)); right: var(--swiftpwa-bar-top-right); }
```

With no cutout in the middle of the edge, the split bar is the whole bar and the
gap is a zero-width one at `50%`, so the halves meet at the centre. A split
layout therefore works on every platform without a fallback.

### Corner radii

Four more properties give the radius of the screen or window corner that rounds
each of the page's corners. A bar or panel in a corner can follow that curve
instead of being clipped by it:

| Property | Meaning |
| --- | --- |
| `--swiftpwa-corner-top-left-radius`, `-top-right-`, `-bottom-right-`, `-bottom-left-` | the radius at that corner of the page, or `0px` |

A corner of the page that isn't a corner of the window reads `0px`. Examples
are the top corners under a macOS title bar, or every corner of an Android page
that sits inside the system bars. For a shape inset from the corner, the
concentric radius is `max(0px, var(--swiftpwa-corner-top-left-radius) - inset)`.

**Where the values come from:**

| Platform | Bar regions | Corner radii |
| --- | --- | --- |
| iOS 27.2+ (app built with Xcode 27.2+) | UIKit's `UIView.LayoutRegion.bar(onEdge:)`, at the system's bar height | UIKit's concentric corners (iOS 26+) |
| iOS before 27.2 | the `env()` defaults | UIKit's concentric corners on iOS 26; `0px` before |
| Android, fullscreen | from the display cutouts Android declares, as below | the screen's rounded corners (Android 12+) |
| Android, not fullscreen | the `env()` defaults | the same, `0px` where the page doesn't reach a display corner (a split-screen or desktop window's own corners aren't reported) |
| macOS | the `env()` defaults | AppKit's concentric corners (macOS 27+, built with Xcode 27) |
| Linux, Windows | the `env()` defaults | `0px`: neither reports a window's radius |

The defaults are the matching `env(safe-area-inset-*)` for each offset and
inset, and `0px` for each height and width. The engine keeps them current
itself, so a page can use these names everywhere with no fallback of its own. A
desktop window draws its titlebar outside the page, so there all of the defaults
are `0px`. On Android they are too for a page between the system bars; one with
`viewport-fit=cover` reads the bars' insets
([android-setup.md](android-setup.md#the-system-bars-and-viewport-fit)).
Checked on a Galaxy Z Fold8 (Android 17).

**Android in fullscreen.** `window.setFullscreen(true)` lays the page over the
whole display, cutouts included, on every device. The bar regions then come from
the cutouts Android declares, one per edge:

- A cutout in the outer quarter of an edge keeps the bar beside it, along the
  rest of the edge and centred on the cutout's line.
- A cutout further in puts the whole bar below it, and splits the split bar
  around it.
- A cutout within 64px of a neighbouring edge also shortens that edge's bar.

Android's bounding boxes already include its own clearance around the hole, so
nothing is added. On a Galaxy Z Fold8's cover screen (a hole at the top centre)
the whole bar sits 39.6px down. On a Galaxy Tab S12 Ultra in landscape (a notch
at the top centre) the whole bar sits 16.6px down, and the split bar sits at the
edge with a 68.6px gap. Android only reports cutouts a device declares. The
Fold8's inner screen has a camera hole that it doesn't declare, so a
fullscreen page there can't avoid that hole. The choice there is between
fullscreen without avoidance and staying inside the system bars.

On an iPhone Duo, unfolded and in portrait, the top region is offset 24, left 16,
right 144 and height 48. A 44px bar lands at y 26, from x 16 to 525: beside the
status cluster and centred on it, where UIKit would place a 44pt bar of its own.
The 27.1 form of the API takes a height and, for a bar under 48pt, gives a
different offset. Reporting the region at the system height and centring in it
reproduces that. On the cover screen, in portrait, the right region is the rail
below the status cluster: offset 24, from y 174 down to the home indicator. The
Duo's corner radius is 55. In an iPad window in Stage Manager the bars move
clear of the window controls. See [ios-setup.md](ios-setup.md#bar-regions) for
every posture measured.

The properties live in a stylesheet the runtime adopts at document start
(`document.adoptedStyleSheets`), not in your markup, and they are present
before the page's first script runs. A page that assigns
`document.adoptedStyleSheets` outright removes that sheet, and gets it back
only with the next update. Append to the array instead.

## Opt-in plugins (require `ctx.use(...)` on the Swift side)

### `dialog.*`

```js
await __SWIFT_PWA__.invoke('dialog.message',
    { title: 'Heads up', message: 'Saved.', kind: 'info' });

const { ok } = await __SWIFT_PWA__.invoke('dialog.confirm',
    { message: 'Discard changes?',
      okLabel: 'Discard', cancelLabel: 'Keep editing' });

const { paths } = await __SWIFT_PWA__.invoke('dialog.openFile', {
    filters: [{ name: 'Images', extensions: ['png', 'jpg'] }],
    multiple: false,
});

// saveFile returns a destination path you then write to yourself
// (desktop + Android). It's a no-op on iOS — use exportFile there.
const { path } = await __SWIFT_PWA__.invoke('dialog.saveFile',
    { defaultName: 'report.pdf' });

// exportFile is "save this content" — you hand it the bytes, it lets the
// user pick a location and writes them for you. Works on every platform,
// including iOS. Supply exactly one of `dataBase64` or `path`:
const { path: saved } = await __SWIFT_PWA__.invoke('dialog.exportFile', {
    defaultName: 'report.csv',
    dataBase64: btoa('a,b,c\n1,2,3\n'),
    filters: [{ name: 'CSV', extensions: ['csv'] }],
});
// or export a file already on disk (e.g. one you wrote via fs.*):
// await __SWIFT_PWA__.invoke('dialog.exportFile', { path: '/…/report.csv' });

// Single directory (backward-compatible `path`), or several with `multiple`:
const { path: dir } = await __SWIFT_PWA__.invoke('dialog.openDirectory');
const { paths: dirs } = await __SWIFT_PWA__.invoke('dialog.openDirectory',
    { multiple: true });

// Every pick also comes with a bookmark per path — store that, not the path,
// if you want the location back after a restart:
const { path: folder, bookmark } =
    await __SWIFT_PWA__.invoke('dialog.openDirectory');
localStorage.setItem('libraryFolder', bookmark);

// …on a later launch:
const stored = localStorage.getItem('libraryFolder');
const { path, stale, bookmark: refreshed } =
    await __SWIFT_PWA__.invoke('dialog.resolveBookmark', { bookmark: stored });
if (path == null) {
    // The grant is gone — deleted, revoked, or an unmounted volume. Ask the
    // user to pick again.
} else if (stale) {
    localStorage.setItem('libraryFolder', refreshed);
}
```

`dialog.openDirectory` returns both `paths` (every selected directory) and
`path` (the first, kept for callers written before multi-select landed).
`multiple` is desktop-only — macOS / Windows / GTK / iOS honor it; on Android
the SAF tree picker grants one directory per launch, so at most one path comes
back.

**Bookmarks: what a path can't carry.** `dialog.openFile` and
`dialog.openDirectory` also return `bookmarks` — one entry per path, same order,
`null` where the platform couldn't mint one (`openDirectory` adds a `bookmark`
convenience for the first, mirroring `path`). A bookmark is an **opaque token**:
store it and hand it back to `dialog.resolveBookmark` verbatim, don't parse it.

The reason it exists is that on two of the five platforms a picked location
isn't reachable from its path alone:

| Platform | What the token holds | Without it |
| --- | --- | --- |
| iOS | Foundation bookmark data from the picker's security-scoped URL | A folder outside the app container is unreadable — the runtime holds the scope for the session, but nothing survives a relaunch |
| Android | The SAF `content://` URI, with a *persisted* permission taken at pick time | The URI throws on the next launch — a picker's grant dies with the task |
| macOS | A bookmark, app-scoped when the app is sandboxed | Sandboxed apps lose access at relaunch (needs the `com.apple.security.files.bookmarks.app-scope` entitlement); unsandboxed apps are fine |
| Linux / Windows | The path — there's no grant to preserve | Nothing lost |

`dialog.resolveBookmark` returns `{ path, stale, bookmark }`. `path` is `null`
when the token no longer resolves — the folder was deleted, the user revoked
access, the volume isn't mounted — which is the app's cue to ask for a fresh
pick rather than an error to report. Resolving also **re-activates the grant for
the rest of the session**, so `fs.*` works on the returned path immediately.
When `stale` is `true` the token resolved but wants replacing: store the
`bookmark` that came back with it. A malformed token — or one minted on a
different platform — throws `E_HANDLER`.

**`dialog.saveFile` vs `dialog.exportFile`.** `saveFile` returns a *destination
path you then write to* — natural on desktop and Android, but a no-op on iOS
(returns `null`), which has no "pick a location, get a writable path" panel.
`exportFile` is the *content-first* counterpart: you pass the bytes (`dataBase64`)
or a source file (`path`), the platform's save/export UI lets the user choose a
location, and the backend does the write — returning the destination
(a filesystem path on desktop, the picked file's path on iOS, a `content://`
URI on Android) or `null` if cancelled. `exportFile` is the portable "let the
user save this" primitive and the **recommended** way to save on iOS. Provide
exactly one of `dataBase64` / `path`. GTK4 dialogs require GTK 4.10+.

### `fs.*`

```js
await __SWIFT_PWA__.invoke('fs.writeText',   { path, contents: 'hi' });
const { contents } = await __SWIFT_PWA__.invoke('fs.readText', { path });

await __SWIFT_PWA__.invoke('fs.writeBinary', { path, dataBase64: '...' });
const { dataBase64 } = await __SWIFT_PWA__.invoke('fs.readBinary', { path });

const { exists } = await __SWIFT_PWA__.invoke('fs.exists',   { path });
await __SWIFT_PWA__.invoke('fs.mkdir',    { path, recursive: true });
await __SWIFT_PWA__.invoke('fs.remove',   { path, recursive: true });
const { entries } = await __SWIFT_PWA__.invoke('fs.readDir', { path });
// → entries: [{ name, path, isDir, isFile, size, modified }], size and
//   modified as fs.metadata reports them, so a rescan needs no call per file.
//   Optional loadingTimeoutMs: how long to wait for an Android network
//   provider's current listing (default 10 s; 0 = its cache, at once); a
//   provider that hasn't answered in time fails with E_STILL_LOADING
await __SWIFT_PWA__.invoke('fs.copy',     { from, to });
await __SWIFT_PWA__.invoke('fs.rename',   { from, to });
const meta = await __SWIFT_PWA__.invoke('fs.metadata', { path });
// → { size, isDir, isFile, modified }
// size: bytes, ABSENT when the source doesn't know
// modified: ms since epoch, absent when the source doesn't record one
const { image } = await __SWIFT_PWA__.invoke('fs.thumbnail', { path, maxSize: 256 });
// → image: { dataBase64, mimeType: 'image/png', width, height }, or null
//   when the platform has no thumbnail for the file
```

**`fs.thumbnail`** is the platform's own thumbnail of a file — the cover a
file manager shows — so a shelf of documents can show covers without the page
rendering each one, and without reading the file at all where it isn't local.
A cloud file gets the thumbnail its provider hands out (Drive renders one
server-side) or `null`; the call never downloads the document. `null` is the
normal answer for a type nothing thumbnails, and not an error; a path that
doesn't exist is. `maxSize` (1–4096, default 256) bounds the longer side, and a
provider may answer smaller: Google Drive for desktop on macOS gives a 128×128
crop of the page whatever is asked for.

```js
const { image } = await __SWIFT_PWA__.invoke('fs.thumbnail', { path: book.path });
cover.src = image ? `data:${image.mimeType};base64,${image.dataBase64}` : genericCover;
```

| | Where it comes from | A cloud file that isn't local |
|---|---|---|
| macOS, iOS | QuickLook (`QLThumbnailGenerator`), thumbnails only, never the type's icon | The provider's thumbnail; the file stays dataless |
| Android | A document's provider, when it declares `FLAG_SUPPORTS_THUMBNAIL`; `ThumbnailUtils` (images, video) and `PdfRenderer` (page one) for a local file | Drive's server-side render, ~12 KB received for a 40 MB PDF |
| Windows | The shell (`IShellItemImageFactory`, thumbnails only) | `null`: the shell won't draw a OneDrive placeholder without its bytes |
| Linux | The freedesktop thumbnail cache, then the desktop's thumbnailer for the type | The cache only, for a file on a FUSE or network mount |

Windows has no PDF thumbnailer of its own — a PDF gives `null` unless a reader
that installs one (Acrobat, PowerToys) is there. Linux gives what the installed
thumbnailers draw: GNOME and XFCE ship them for PDFs and images, a minimal
install may have none. See each platform's setup doc for the detail.

`FsPlugin` does not enforce a path scope. Apps that need a sandbox
should layer it themselves — typically by gating writes behind
`dialog.openFile` so the user grants paths through the picker.

`size` and `modified` are **absent rather than zero** when the source genuinely
doesn't know — check with `m.size == null`, not `!m.size`, so a real empty file
isn't mistaken for an unknown one. A filesystem path always knows both; the
case this exists for is an Android `DocumentsProvider` backed by a network
(Drive, OneDrive, Dropbox), which is entitled to omit either and does. Saying
`0` there is a claim a caller acts on: it skips the read, renders an empty row,
or refuses to copy.

On **Android**, a `path` can be a `content://` URI from a SAF picker as well as
a filesystem path, and `fs.readDir` walks a **tree** URI from
`dialog.openDirectory` — each entry's `path` is its own document URI, which
`fs.readBinary` and `fs.readDir` both accept, so a folder the user picked is a
library you can list, descend and read. The tree URI followed by `/` and a
relative path names a document below it, for every call, and `fs.writeText` /
`fs.writeBinary` create the file (in a folder that exists) and `fs.mkdir` the
folders, so writing into a picked folder is the same code as on desktop:
`tree + '/.sync/progress/phone.json'`. See
[android-setup.md](android-setup.md#walking-a-folder-the-user-picked); `remove`
/ `copy` / `rename` still refuse a content URI.

**Zip extraction (content packs)** — available only when an archive
extractor is injected: `ctx.use(FsPlugin(SystemFs(extractor: ZIPExtractor())))`
(import `SwiftPWAArchive`). Bytes never cross the bridge — extraction is
path-to-path:

```js
// Peek the central directory before committing to a multi-GB extract:
const { entries } = await __SWIFT_PWA__.invoke('fs.listZip', { from });
// → entries: [{ path, isDirectory, isSymlink, uncompressedSize, compressedSize }]

// Extract (optional zip-bomb guards; omitted → safe defaults):
const r = await __SWIFT_PWA__.invoke('fs.extractZip', {
    from, to,
    maxUncompressedBytes, maxEntries, maxCompressionRatio  // all optional
});
// → { entries, uncompressedBytes }

// Or stream progress for a big extract:
const unsub = __SWIFT_PWA__.subscribe('fs.extractZipProgress', { from, to }, (e) => {
    if (e.type === 'progress') updateBar(e.entriesDone, e.totalEntries);
    else if (e.type === 'done') done(e.entries);
});
```

Path-traversal and symlink entries are rejected, and the zip-bomb guards
(uncompressed-size / entry-count / compression-ratio) abort with the
output cleaned up. A typical flow: `dialog.openFile` → `fs.extractZip`
into `app.dataDir()` → reference the media via a
[`serveDirectory`](swift-api.md#serving-extra-directories-content-packs)
mount. Available on macOS / iOS / Linux / Android (Windows: pending).

On **Android**, `dialog.openFile` returns a `content://` SAF URI, and you can
pass it straight to `fs.listZip` / `fs.extractZip` as `from` — they read it
via the system `ContentResolver`, so a user-picked archive extracts off-bridge
with no `readBinary`/`writeBinary` materialize step. (The destination `to` must
still be a real path under `app.dataDir()`: extraction writes through the
filesystem, not through a provider.)

**Zip creation (authoring / re-exporting a pack)** — the inverse of
`fs.extractZip`, gated on the same injected extractor. For the common
case (a small pack) build the `.zip` in the browser as a `Blob`; reach for
`fs.createZip` only when the pack is too big to zip in memory (a multi-GB
folder of video) — bytes stay off the bridge, path-to-path:

```js
// Zip a folder (e.g. an authored pack, or an already-installed pack whose
// source is a folder under app.dataDir() the browser can't re-fetch):
const r = await __SWIFT_PWA__.invoke('fs.createZip', {
    from, to,                 // from: source dir, to: output .zip path
    compression: 'stored'     // 'stored' (default) | 'deflate'
});
// → { entries, uncompressedBytes }

// Or stream progress for a big archive:
const unsub = __SWIFT_PWA__.subscribe('fs.createZipProgress', { from, to }, (e) => {
    if (e.type === 'progress') updateBar(e.entriesDone, e.totalEntries);
    else if (e.type === 'done') done(e.entries);
});
```

Default `compression` is `'stored'` — pack media (png / webm / jpg / mp4)
is already compressed, so deflate burns CPU for ~0% gain. Use `'deflate'`
for compressible (text-like) payloads. Symlinks in the source are skipped
(not followed, not stored), and a failed create leaves no partial `.zip`.

### `tray.*`

```js
await __SWIFT_PWA__.invoke('tray.setIcon',    { path: '/path/to/icon.png' });
await __SWIFT_PWA__.invoke('tray.setTooltip', { text: 'My app' });
await __SWIFT_PWA__.invoke('tray.setMenu',    { items: [
    { id: 'show', label: 'Show window' },
    { id: '',     label: '', separator: true },
    { id: 'quit', label: 'Quit', enabled: true },
]});
await __SWIFT_PWA__.invoke('tray.setVisible', { visible: true });

const unsub = __SWIFT_PWA__.subscribe('tray.subscribe', {}, (event) => {
    // event.type === 'click' | 'menuItemClicked'
});
```

No-op stub on iOS and the GTK4 backend (no available system tray).
`TrayEvent.click` is macOS-only — the freedesktop StatusNotifierItem
spec gives the desktop panel ownership of click semantics on Linux.

### `notifications.*`

```js
const { granted } = await __SWIFT_PWA__.invoke('notifications.requestAuthorization');
if (granted) {
    await __SWIFT_PWA__.invoke('notifications.send', {
        title: 'Build complete', body: 'Done in 4.3s', sound: true,
    });
}
```

Apple platforms require a bundled, signed app — `UNUserNotificationCenter`
raises an `NSException` from a process without a `CFBundleIdentifier`.
The plugin pre-flights and throws a clean `BridgeError` instead of
crashing, but actual banners only appear after `swift run swift-pwa
build --target macos` (or via Xcode).

### `biometric.*`

```js
const status = await __SWIFT_PWA__.invoke('biometric.canAuthenticate');
// → { available, kind, reason? }
//   kind ∈ {none, touchID, faceID, opticID, windowsHello, unknown}

if (status.available) {
    const { authenticated, error } = await __SWIFT_PWA__.invoke(
        'biometric.authenticate', { reason: 'Unlock the journal' });
}
```

User cancellation reports `authenticated: false` with `error:
"cancelled"` (or platform-equivalent string) rather than throwing.
System-level errors (no sensor, lockout, policy disabled) propagate as
`BridgeError`. Linux is a stub that always reports `available: false`.

**Accepting the device passcode as well.** `allowDeviceCredential:
true` on either command widens the policy to the account password /
device passcode / PIN / pattern. Pass it to *both* — the availability
answer is policy-specific, so asking the narrower question and then
running the wider one means hiding a feature that would have worked:

```js
const opts = { allowDeviceCredential: true };
const status = await __SWIFT_PWA__.invoke('biometric.canAuthenticate', opts);
await __SWIFT_PWA__.invoke('biometric.authenticate', { reason: 'Unlock', ...opts });
```

Use it for anything a user can get *locked out of*. Biometrics-only is
the right default for a re-confirmation ("authorize this payment"),
but a lock the app puts on the user's own content becomes unopenable
on a Mac whose Touch ID enrolment was removed, or a phone whose face
no longer matches. Per platform: Apple swaps `LAPolicy`, Android adds
`DEVICE_CREDENTIAL` to the allowed authenticators (and the prompt's
Cancel button becomes "Use PIN"), Windows already offers the PIN
either way, and Linux stays unavailable.

Note that with the wider policy `kind` can be `none` while `available`
is `true` — there's no sensor, but there is a passcode. Branch on
`available`, never on `kind`.

### `updater.*`

```js
// One-shot probe.
const info = await __SWIFT_PWA__.invoke('updater.check');
if (info) console.log(`Update available: ${info.version}`);

// Streaming flow — typical "show update UI" pattern.
const unsub = __SWIFT_PWA__.subscribe('updater.run', null, (event) => {
    switch (event.type) {
        case 'checking':         /* show spinner */ break;
        case 'available':        /* event.info.version, event.info.notes */ break;
        case 'upToDate':         /* hide spinner */ break;
        case 'downloadProgress': /* event.bytesDownloaded, event.contentLength */ break;
        case 'readyToInstall':
            __SWIFT_PWA__.invoke('updater.installAndRelaunch');
            break;
        case 'error':            /* event.code, event.message */ break;
    }
});

// Streaming install — surfaces the platform's post-commit lifecycle.
// On desktop backends the stream finishes silently (the running
// process is replaced before any event could be observed); on
// Android it relays `PackageInstaller.STATUS_*` broadcasts.
const unsubInstall = __SWIFT_PWA__.subscribe('updater.install', null, (event) => {
    switch (event.type) {
        case 'installCommitted': /* OS install prompt is on screen */ break;
        case 'installSucceeded': /* very brief on Android — system replaces process */ break;
        case 'installFailed':    /* event.code (e.g. "STATUS_FAILURE_ABORTED"), event.message */ break;
        case 'error':            /* the commit itself failed */ break;
    }
});
```

See [docs/auto-updates.md](auto-updates.md) for the manifest format
and the runtime install path on each backend, and
[docs/android-setup.md §6.1.2](android-setup.md#612-observing-the-updater-install-result)
for the Android-specific `updater.install` lifecycle.

### `ai.*`

On-device (or otherwise native) LLM inference, so the page stays
provider-agnostic. Probe once at startup and route on `available`.

```js
const info = await __SWIFT_PWA__.invoke('ai.info', {});
// → { available, backend, model?, streaming, structuredOutput, provider? }
// provider? — which execution provider an ONNX-tier backend actually loaded
//   on ("cpu" | "coreml" | "cuda" | "directml"); absent until a session
//   exists. Diagnostic: an accelerator that fails to initialize falls back to
//   CPU silently, so this is the only way to tell the two apart.
if (!info.available) { /* fall back to your own (e.g. cloud) tier */ }

// One-shot structured generation — returns a parsed, schema-valid object.
const obj = await __SWIFT_PWA__.invoke('ai.generateJSON', {
    system: '…', prompt: '…',
    schema: { type: 'object', required: ['summary'] },
});

// Streaming text — `delta` chunks, then a terminal `done`.
__SWIFT_PWA__.subscribe('ai.generateStream', { prompt }, (e) => {
    if (e.type === 'delta') appendToken(e.text);
});

// Vision (when info.vision): attach images to any text command.
await __SWIFT_PWA__.invoke('ai.generate', {
    prompt: 'Describe this.', images: [{ path: '/photo.jpg' }],
});

// Image gen/edit — one command, operation chosen by which fields you send.
// Text→image (when info.imageGeneration):
const { images } = await __SWIFT_PWA__.invoke('ai.generateImage', {
    prompt: 'a watercolor fox', steps: 20, outputDirectory: dataDir + '/gen',
});
// Inpaint (when info.imageEditing) — image + mask (white = edit), prompt optional:
await __SWIFT_PWA__.invoke('ai.generateImage', {
    image: { path: '/photo.jpg' }, mask: { path: '/mask.png' },
    outputDirectory: dataDir + '/edited',
});
// streaming variant: subscribe('ai.generateImageStream', …) for step progress

// Audio in (when info.audioInput) — e.g. phoneme evaluation from a recording.
const score = await __SWIFT_PWA__.invoke('ai.generateJSON', {
    prompt: 'Score this pronunciation.', audio: [{ path: '/utterance.wav' }],
    schema: { type: 'object', required: ['overallScore'] },
});
// Audio out (when info.audioGeneration) — TTS.
const { audio } = await __SWIFT_PWA__.invoke('ai.generateAudio', { prompt: 'kiitos' });
// streaming variant: subscribe('ai.generateAudioStream', …) — handle both `chunk`
// and `done`: a backend that can't synthesize incrementally (every shipped one
// today) emits a single `done` with the finished audio.

// Per-request voice cloning (when info.voiceCloning) — clone from a reference
// clip + its transcript. The reference rides on the request, so it can change
// per call (a user-switchable voice) with no backend re-init.
const { audio: cloned } = await __SWIFT_PWA__.invoke('ai.generateAudio', {
    prompt: 'kiitos',
    referenceAudio: { path: '/voices/narrator.wav' }, // or { dataBase64 }
    referenceText: 'the transcript of the reference clip',
});

// Release the backend's cached model weights / inference sessions after a run,
// returning it to its just-constructed state (the next generate reloads
// lazily). Lets a shell proactively free a multi-GB on-device model — e.g. from
// a `system.memoryPressure` listener — instead of holding it resident. A no-op
// for backends that cache nothing (remote / not-configured).
await __SWIFT_PWA__.invoke('ai.unload');
```

`ai.generateJSON` always returns schema-valid JSON regardless of backend
(native schema-constrained decoding where available, otherwise a
prompt-and-validate fallback), and composes with multimodal `images` /
`audio` input + `schema`. Errors carry stable codes (`E_AI_UNAVAILABLE`,
`E_AI_GENERATION`, `E_AI_STRUCTURED_OUTPUT`). `ai.info` reports
`available: false` until a backend is installed, so check it rather than
assuming — which of text / image / audio a build can do depends on the
backends it was built with. Full reference, backend protocol, and roadmap:
[docs/ai-plugin.md](ai-plugin.md).

**If you play the audio you generate, declare a session type.** Generated
speech is the case that bites hardest: the clip plays perfectly in every
foreground test and stops the moment an iPhone user leaves the app, because
WebKit suspends a backgrounded page's audio unless a type says otherwise.
One line, before you play anything:

```js
navigator.audioSession.type = 'playback';
```

See [`navigator.audioSession`](#navigatoraudiosession--what-your-audio-means-to-the-device) for the
full story, and `Examples/CritterFacts/…/web/speak.html` for a worked one —
it also publishes the clip to the lock screen. Generating audio faster than
real time is not a given (measured ~2.5x *slower* than real time on-device),
so synthesize the whole clip and play it, rather than streaming into a buffer
that will underrun.

### `ai.run` / `ai.describeInputs` — run an imported workflow at runtime

`ai.generateImage` above has a *fixed* field set. `ai.run` is the open door:
the web app hands a provider **a graph and a connection per call** and runs it —
no rebuild per workflow or per endpoint. The surface is **provider-agnostic**,
routed on a `provider` id: a *graph* provider (**ComfyUI** — any "Save (API
Format)" graph the app imported, endpoint + graph in the call) and *fixed-schema*
providers (**Imagen** cloud, **on-device** Stable Diffusion / LaMa, or a
**config-driven** `RESTImageProvider` for an arbitrary cloud API — Gemini image /
OpenAI / Qwen, chosen by a descriptor) answer the same `describeInputs` → controls
→ `run` loop. Opt-in on the Swift side with a list of providers:
`ctx.use(AIWorkflowPlugin(providers: [ComfyUIWorkflowProvider(), imagenProvider, RESTImageProvider(providerID: "gemini-image", spec: .geminiImage()), AIBackendWorkflowProvider(providerID: "on-device", backend: sd)], client: …, secrets: …))`.

```js
// 1. Ask the provider what the graph's overridable inputs are. For ComfyUI this
//    crosses the graph's literal (widget) inputs with the box's /object_info, so
//    each field gets a real type / range / combo options — no hand-written map.
const schema = await __SWIFT_PWA__.invoke('ai.describeInputs', {
    provider: 'comfyui',
    connection: { baseURL: 'http://my-nas.local:8188' },
    graph: importedGraphJSON,        // object or string; omit for fixed providers
    // titledOnly: true              // graph providers: only author-titled inputs
});
// schema.inputs: [{ key, label, type, value, min?, max?, step?, options?, group?, isImage }]
//   type: 'text' | 'int' | 'float' | 'bool' | 'enum' | 'image' | 'mask' | 'seed'
//   key:  an opaque handle you send run values under — "<nodeID>/<inputName>" for ComfyUI.
// schema.degraded === true ⇒ the box was unreachable, so it's a graph-only
//   schema (widget-derived types, no ranges/options); values still run.

// 2. Run it, streaming progress → image(s) → done. `inputs` is keyed by the
//    schema's `key`; an image/mask value is { dataBase64 } or { path }, uploaded
//    by the provider before the run. A `seed` of null randomizes per run.
const stop = __SWIFT_PWA__.subscribe('ai.run', {
    provider: 'comfyui',
    connection: {
        baseURL: 'http://my-nas.local:8188',
        headers: {},                 // open bag — reverse-proxy tokens, custom auth
        // secretRef: 'my-api-key',   // resolved server-side against secrets.* into ${secret} headers
    },
    graph: importedGraphJSON,
    inputs: {
        '6/text': 'a red panda astronaut',
        '10/image': { dataBase64: '…' },   // a reference / control image
        '3/seed': null,                     // randomized per run, echoed back
    },
    // outputDirectory: dataDir + '/runs',  // omit ⇒ images come back as dataBase64
}, (e) => {                          // onChunk
    if (e.jobId) lastJobId = e.jobId;                                // remember for recovery (below)
    if (e.type === 'progress') updateBar(e.value, e.max, e.stage);   // value/max fine when available
    if (e.type === 'image')    show(e.image, e.width, e.height);     // image: { dataBase64|path, mimeType, seed }
    if (e.type === 'done')     markDone();
}, (err) => showError(err),          // onError
   () => finish());                  // onEnd
// cancel: stop()  → the provider interrupts the running job (ComfyUI POST /interrupt).

// Recovery: every event carries a `jobId` once the job is submitted. If the
// stream is torn down (e.g. the app was backgrounded and a poll failed),
// re-issue ai.run with that id — no graph/inputs — to re-attach: the provider
// checks the box's /history + /queue and resumes streaming, or returns the
// finished outputs, or errors fast if the id is gone.
__SWIFT_PWA__.subscribe('ai.run', { provider: 'comfyui', connection, jobId: lastJobId }, onChunk, onError, onEnd);
```

Progress is coarse (`stage: 'queued' → 'running'`) plus per-step `value`/`max`
when the provider can stream it (ComfyUI over `/ws`; a fixed provider emits a
single `running` then the image). `secretRef` is resolved against
[`secrets.*`](#secrets--secure-secret-storage) **on the Swift side**, so key
material never enters the page. A unary `invoke('ai.run', …)` form also works
for callers that don't need progress.

**Fixed-schema providers (Imagen, on-device).** These have no graph and don't
reach a per-call endpoint, so `connection` is **optional** — omit it. Same
schema shape, same event stream; there's just less to send:

```js
const schema = await __SWIFT_PWA__.invoke('ai.describeInputs', { provider: 'imagen' });
//   → [{ key: 'prompt', type: 'text' }, { key: 'aspectRatio', type: 'enum', options: [...] },
//      { key: 'count', type: 'int', min: 1, max: 4 }, { key: 'seed', type: 'seed' }, …]
const stop = __SWIFT_PWA__.subscribe('ai.run', {
    provider: 'imagen',                     // or 'on-device'
    inputs: { prompt: 'a red panda astronaut', aspectRatio: '16:9', count: 1, seed: null },
}, onChunk, onError, onEnd);
// `jobId` / recovery is a graph-provider (ComfyUI) affordance only.
```

Deep dive + the Swift `runWorkflow` / `inspectWorkflow` primitives:
[docs/remote-ai.md](remote-ai.md).

### `ai.vision.*` — promptable on-device image segmentation

Unrelated to `ai.info`'s `vision` flag above (that's *generative* backends
accepting image input, e.g. "describe this photo"). `ai.vision.*` is a
**separate**, *discriminative* contract — SAM-family models turning an
image + a spatial prompt (point/box) into object masks — installed via its
own `VisionPlugin`, not `AIPlugin`. Encoding an image is the expensive
step, so it's a session: open once per image, then decode (segment) many
times cheaply against the cached embedding.

```js
const info = await __SWIFT_PWA__.invoke('ai.vision.info', {});
// → { available, backend, model?, pointPrompts, boxPrompts, multimask,
//     autoMask, maxImageSize, sessionCaching }
if (!info.available) { /* hide the ML object-select affordance */ }

// Open a session — runs the (expensive) encoder. Prefer `path` over
// `dataBase64` for doc-sized images so the bytes don't cross the bridge.
const { sessionId, width, height } = await __SWIFT_PWA__.invoke(
    'ai.vision.openSession', { image: { path: dataDir + '/layer-cache.png' } }
);

// Segment at a prompt — runs the (cheap) decoder. Coordinates are in
// source-image pixels (the dims openSession returned).
const { masks } = await __SWIFT_PWA__.invoke('ai.vision.segment', {
    sessionId, points: [{ x: 120, y: 84, label: 1 }], multimask: true,
});
// masks: [{ bounds: [x0, y0, x1, y1], rle: [...], score }], best-first

await __SWIFT_PWA__.invoke('ai.vision.closeSession', { sessionId });
```

Each mask's `rle` is a row-major run-length encoding over its `bounds` box
(first run = background pixel count) — compact for many-mask results and
trivial to decode into a bitmap. Errors carry stable codes
(`E_VISION_UNAVAILABLE`, `E_VISION_SESSION` for an unknown/evicted
`sessionId`, `E_VISION_SEGMENTATION`, `E_VISION_MODEL` for a failed
`ensureModel` download). `ai.vision.ensureModel` (subscribe) streams
`AIDownloadEvent` frames — a single aggregate `progress` bar then a terminal
`done` — the same shape as `ai.ensureModel` for the llama model; call it once
before the first `ai.vision.openSession` when using a downloadable backend
(`MobileSAMBackend(cacheDirectory:)`).

**Automatic mask generation** (`autoMask: true` backends, e.g. `MobileSAMBackend`)
segments *every* object at once — a grid-of-prompts sweep + non-max-suppression:

```js
// Streaming (recommended — a full sweep is many decoder passes):
__SWIFT_PWA__.subscribe('ai.vision.segmentAllStream',
    { sessionId, pointsPerSide: 16, iouThreshold: 0.88, minAreaPx: 16 },
    (e) => {
        if (e.type === 'progress') setBar(e.done, e.total);
        else if (e.type === 'done') useMasks(e.masks); // same [{bounds,rle,score}] shape
    });
// Unary ai.vision.segmentAll returns the final masks in one reply (small images).
```

`pointsPerSide` (default 16, capped at 32) sets grid density; `iouThreshold`
(default 0.88) is the NMS dedup threshold; `minAreaPx` drops specks. Masks come
back best-score-first.

**Device-capability timing** (`autoMask: true` backends) — `ai.vision.benchmark`
runs a synthetic encode + decode + small AMG sweep and returns
`{ encodeMs, decodeMs, segmentAllMs, deviceClass }` (`deviceClass` is a coarse
`'high'`/`'mid'`/`'low'` bucket). Use it for a one-shot capability gate — though
timing your own first real `openSession`/`segment` and caching the verdict is
cheaper and more representative of your actual images.

```js
const b = await __SWIFT_PWA__.invoke('ai.vision.benchmark', {});
if (b.deviceClass === 'high') enableSegmentEverythingUX();
```

A real backend (`MobileSAMBackend`, all platforms — Apple/Android/Linux/Windows,
verified against real weights) exists as of this writing, but isn't
auto-installed — an app must opt in via `ctx.use(VisionPlugin(...))` and either
bundle weights or use the downloadable tier (see the `mobilesam-vendor` GitHub
Release), so `ai.vision.info` reports `available: false` until then. See
[docs/proposals/segmentation-plugin.md](proposals/segmentation-plugin.md)
for the full design, current implementation status, and the ONNX Runtime
packaging work underway.

### `process.*` — subprocesses (desktop only)

Launch and manage an external child process: stream its stdout/stderr, feed
its stdin, and have it torn down automatically when the page goes away. This is
the escape hatch for wrapping an existing CLI/daemon — a converter, an indexer,
a local model server, or an out-of-process TTS synthesizer. Register it Swift-
side with `ctx.use(ProcessPlugin(SystemProcess()))`.

```js
// Spawn + stream. The first frame is `spawned` (with the pid); then `stdout`
// / `stderr` (base64 bytes), then a terminal `exit`.
let pid;
const off = __SWIFT_PWA__.subscribe('process.stream',
    { command: 'python3', args: ['tts.py'], cwd: '/app', env: { RATE: '24000' } },
    (frame) => {
        if (frame.type === 'spawned') pid = frame.pid;
        else if (frame.type === 'stdout') playPCM(atob(frame.dataBase64));
        else if (frame.type === 'exit')   console.log('exited', frame.code);
    });

// Feed stdin (base64), optionally closing it to signal EOF.
await __SWIFT_PWA__.invoke('process.write',
    { pid, dataBase64: btoa('speak this\n'), closeStdin: false });

// Terminate explicitly (SIGTERM)…
await __SWIFT_PWA__.invoke('process.kill', { pid });
// …or just `off()` — unsubscribing (or closing the window) kills the child.
```

**Guaranteed teardown.** A child's lifetime is bound to its `process.stream`
subscription: unsubscribe, or close the owning window, and the child is
terminated — orphaned children can't happen. **Desktop only** (macOS / Linux /
Windows); on iOS / Android the sandbox forbids spawning and `process.stream`
fails with `E_UNIMPLEMENTED`. Full reference and security notes:
[docs/process-plugin.md](process-plugin.md).

### `net.*` — native HTTP (all platforms)

A native, **CORS-free** HTTP client — the counterpart to `fetch`, but on the
Swift side, so it isn't bound by the WebView's same-origin/CORS policy, can set
headers a page can't (`Authorization`, custom `User-Agent`), and reaches LAN
appliances and non-CORS APIs. Register it Swift-side with the platform client:
`ctx.use(NetPlugin(URLSessionNetworkClient()))` (desktop/Apple) or
`ctx.use(NetPlugin(AndroidNetworkClient()))` (Android).

```js
// Unary request. Body rides as base64 both ways. A non-2xx is a `status`, not
// an error — only a transport failure rejects (E_NET).
const res = await __SWIFT_PWA__.invoke('net.request', {
    method: 'POST',                       // default 'GET'
    url: 'https://api.example.com/v1/thing',
    headers: { Authorization: 'Bearer …' },
    bodyBase64: btoa(JSON.stringify({ hello: 'world' })),
    timeoutMs: 30000,                     // default 60000
});
if (res.status === 200) console.log(atob(res.bodyBase64));

// Stream a download to a native path (big payloads skip the base64 bridge).
const off = __SWIFT_PWA__.subscribe('net.download',
    { url: 'https://example.com/big.bin', destPath: '/path/big.bin', sha256: 'abcd…' },
    (frame) => {
        if (frame.type === 'progress') updateBar(frame.bytesDownloaded, frame.totalBytes);
        else if (frame.type === 'done') console.log('wrote', frame.path);
    });
```

**Opt-in** (arbitrary outbound requests from native are powerful). On **Android**,
plain `http://` to a LAN host also needs the host allow-listed via
`android.network.cleartext_domains` in `pwa.json` (HTTPS needs nothing). Full
reference: [docs/net-plugin.md](net-plugin.md).

### `image.*` — convert an image the webview can't display

The webview is often the least capable image decoder on the device. Measured by
driving a real app on each engine this project ships on:

| | HEIC | AVIF |
|---|---|---|
| WKWebView (macOS, iOS) | renders | renders |
| WebKitGTK 4.1 / 6.0 | never | never |
| WebView2 (Chromium) | never | renders |
| Android `WebView` (Chromium) | never | renders |

So **HEIC renders in exactly one of the four** — and HEIC is what every photo an
iPhone writes to iCloud Drive actually is. The platform *underneath* the webview
is another matter: Apple's ImageIO and Android's `BitmapFactory` both decode
HEIC and AVIF. `image.*` exposes that decoder, so an app taking photos from a
user's filesystem can convert on import instead of refusing the format.

Opt-in — add the `SwiftPWAImage` product and register it:

```swift
ctx.use(ImagePlugin(PlatformImageTranscoder()))
```

```js
// Ask first. The answer is per-platform, and on Windows per-machine.
const { decode, encode } = await __SWIFT_PWA__.invoke('image.info');
// e.g. { decode: ["avif","heic","heif","jpeg","png",…], encode: ["png","jpeg"] }

if (decode.includes('heic')) {
    const out = await __SWIFT_PWA__.invoke('image.transcode', {
        path: pickedPath,              // or dataBase64
        format: 'jpeg',                // 'png' | 'jpeg', default 'png'
        maxSide: 2048,                 // bound the longest edge
        quality: 0.85,                 // jpeg only
        outputPath: `${cacheDir}/${id}.jpg`,   // omit to get dataBase64 back
    });
    img.src = out.path;                // { path, width, height, bytes }
}
```

Notes worth knowing before you use it:

- **Pass `maxSide` for anything camera-sized.** A 24-megapixel photo is ~72 MB
  of RGB per buffer, and on Android that has to cross a JNI RPC. The transcoder
  bounds decodes at 4096 by default for exactly this reason.
- **Prefer `outputPath` to inline bytes** for large images — without it the
  result crosses the bridge as base64.
- `width` / `height` in the result are the **output** dimensions, so a caller
  that passed `maxSide` learns what it actually got.
- A format this build can't read or write throws **`E_IMAGE_UNSUPPORTED`**;
  anything else that fails throws `E_IMAGE`. The two are distinct because the
  first is a question `image.info` could have answered first.
- **Windows reads what the machine has, not what the build has.** It goes
  through WIC, so HEIC works when the HEVC codec extension is installed (the
  paid/OEM-supplied one) and simply isn't in `image.info`'s list when it isn't.
  That also buys TIFF, JPEG XL and camera RAW for free — a real box enumerated
  66 decodable extensions.
- **Linux decodes HEIC/AVIF only if the machine has libheif.** WebKitGTK links
  no HEIF or AVIF decoder, and the vendored `stb_image` behind `image.*` reads
  PNG/JPEG only — so the formats come from **libheif**, which is `dlopen`ed at
  runtime rather than linked. Nothing to install at build time and nothing
  bundled; on a machine with libheif and its codec plugins (both test boxes had
  them) HEIC and AVIF decode, and on one without they are simply missing from
  `image.info`.

### `secrets.*` — secure secret storage

Store small secrets — an API token, a sync credential, a license key — in the
**operating system's secure store** (Keychain on Apple, Keystore-backed
`EncryptedSharedPreferences` on Android, DPAPI on Windows, the Secret Service on
Linux) instead of `localStorage` or a plaintext file. Register it Swift-side
with the platform store:
`ctx.use(SecretsPlugin(KeychainSecretStore()))` (Apple),
`ctx.use(SecretsPlugin(AndroidSecretStore()))` (Android).

```js
// Store / read / delete. Values are strings (base64 for binary).
await __SWIFT_PWA__.invoke('secrets.set',    { key: 'google-ai', value: 'sk-…' });

const { value } = await __SWIFT_PWA__.invoke('secrets.get', { key: 'google-ai' });
// value: string | null — a missing key is `null`, NOT an error.

await __SWIFT_PWA__.invoke('secrets.delete', { key: 'google-ai' }); // idempotent
```

A missing key returns `{ value: null }`; a store failure (unavailable, access
denied) rejects with `E_SECRETS`. **Opt-in** — reaching the OS keychain is a
capability an app enables explicitly. The framework never persists a secret for
you; this is a thin, audited bridge to the OS store. Common pairing: a remote
`AIBackend`'s API-key closure reads straight through it —
`ImagenProvider(apiKey: { try? await store.get("google-ai") })`. Full reference
and the per-platform store table: [docs/secrets.md](secrets.md).

### `auth.*` — signing in with a cloud provider (all platforms)

Opt-in (`AuthPlugin`). Opens a provider's consent page in the **system browser**
and catches the OAuth redirect back — the one step of an authorization-code flow
an app in a shell couldn't do for itself. Register it with one line that
compiles on every platform:
`ctx.use(AuthPlugin(networkClient: URLSessionNetworkClient()))`
(`AndroidNetworkClient()` on Android).

Not an in-page flow: Google, GitHub and Microsoft all refuse to render consent
inside an embedded webview (`disallowed_useragent`), which is RFC 8252 §8.12
working as intended — an app that hosts the consent page can read the password
out of it.

```js
const { code, codeVerifier, redirectUri } =
  await __SWIFT_PWA__.invoke('auth.authorize', {
    authorizationEndpoint: 'https://accounts.google.com/o/oauth2/v2/auth',
    clientId: '…',
    scopes: ['https://www.googleapis.com/auth/drive.readonly'],
    redirect: 'auto',                            // desktop → loopback; mobile → pass { scheme }
    extraParams: { access_type: 'offline' },
    timeoutMs: 300000,
  });

const tokens = await __SWIFT_PWA__.invoke('auth.exchange', {
  tokenEndpoint: 'https://oauth2.googleapis.com/token',
  clientId: '…', code, codeVerifier, redirectUri,
});
// { accessToken, refreshToken?, expiresIn?, tokenType?, scope?, idToken? }
```

`codeVerifier` and `redirectUri` are returned, not passed: the verifier is
generated inside the flow, and with a loopback redirect the URI isn't known
until the OS assigns a port — which the exchange then has to repeat byte for
byte (RFC 6749 §4.1.3).

**PKCE (`S256`) and `state` are always on and can't be configured off.** A
callback whose `state` doesn't match is dropped and the flow keeps waiting,
except under Apple's one-shot `ASWebAuthenticationSession`, where it throws
`E_AUTH_STATE`.

`redirect: 'auto'` picks loopback on macOS / Linux / Windows and **refuses on
iOS / Android unless you pass `{ scheme }`** — the scheme there is
provider-specific (Google's is the reversed client ID) and `pwa.json`'s
`url_schemes` never reaches the running process, so a guess would fail minutes
later at the provider's redirect with the app showing nothing.

Errors: `E_AUTH_CANCELLED`, `E_AUTH_TIMEOUT`, `E_AUTH_DENIED`, `E_AUTH_STATE`,
`E_AUTH_REDIRECT`, `E_AUTH_TOKEN`. Nothing is stored — pair it with
[`secrets.*`](#secrets--secure-secret-storage). Full reference:
[docs/auth.md](auth.md).

### `ble.*` — Bluetooth LE (all platforms)

Opt-in (`BLEPlugin`), gated on the `bluetooth` permission. Central role only.
The one capability here with **no web fallback**: Web Bluetooth has never
shipped in WKWebView, and Android's embedded WebView doesn't expose it.

```js
const { isAvailable, reason } = await __SWIFT_PWA__.invoke('ble.availability', {});

// Raw, not de-duplicated — watching RSSI settle is how a picker gets built.
const stop = __SWIFT_PWA__.subscribe('ble.scan',
    { services: ['ffe0'], namePrefix: 'Plotter-', timeoutMs: 15000 },
    (p) => { /* { id, name, rssi, services, manufacturerDataBase64, isConnectable, timestamp } */ });
stop();                                        // stops the radio, not just delivery

// A connection is a duplex session; closing it disconnects.
const link = __SWIFT_PWA__.session('ble.connect', { id, timeoutMs: 15000 }, {
    onChunk: (e) => { /* ready | notify | read | ack | state | failed */ },
});
link.push({ kind: 'subscribe', characteristic: 'ffe1', token: 1 });
link.push({ kind: 'write', characteristic: 'ffe1', valueBase64, withResponse: true, token: 2 });
link.push({ kind: 'read', characteristic: 'ffe1', token: 3 });
link.close();
```

UUIDs are **always full 128-bit lower-case on the wire**, in both directions —
each platform spells them differently, and a page comparing against one form
silently matches nothing on the others. Short forms are accepted as input.

A `failed` event is one operation failing; the link stays open. A dropped link
emits `state{connected:false}` and keeps retrying, re-emitting `ready` on
reconnect. Errors: `E_BLE_DENIED`, `E_BLE_UNAVAILABLE` (this machine, right
now), `E_BLE_NOT_FOUND`, `E_BLE_DISCONNECTED`, `E_BLE_GATT`, `E_BLE_TIMEOUT`.
Full reference: [bluetooth.md](bluetooth.md).

### `agent.*` — let a user offer your commands to an AI agent (desktop only)

Turns your app's *own* commands into MCP tools an agent can call — `book.open`,
not "click at 400,300". Register the ceiling Swift-side with
`ctx.use(AgentPlugin(tools: [...]))`, and mirror it in `pwa.json`'s
`agent.expose` so `swift-pwa build` can check the two agree.

These four commands exist so **your page can draw the consent UI**. Nothing is
exposed until a user calls `agent.enable`.

```js
// Current state, including the declared tools and their risk annotations.
const state = await __SWIFT_PWA__.invoke('agent.status');
// { enabled, attached, port, token, tools: [{ command, description, readOnly, destructive, … }] }

// The user says yes. Binds a loopback port and mints a token for this session.
const on = await __SWIFT_PWA__.invoke('agent.enable');   // → { …, port: 51423, token: '…' }

// The user says no. Closes the listener AND drops a connected client.
await __SWIFT_PWA__.invoke('agent.disable');

// Live state — a client attaching or dropping happens in the runtime, so a
// page that polled would be stale exactly when it matters.
const stop = __SWIFT_PWA__.subscribe('agent.state', undefined, (state) => render(state));
```

Show `port` and `token` to the user as a host configuration to paste; their
agent host runs `swift-pwa mcp --agent --attach <port> --token <token>`, which
relays to your running app. Your app re-checks its allowlist on every call.

**Off at launch, per session, revocable** — nothing is persisted, and a fresh
token is minted each time. While access is open, swift-pwa shows a system-tray
status item your app can't suppress. `agent.*` is itself refused in
`agent.expose`: a tool that could call `agent.enable` would widen its own
access. Desktop only. Guide:
[docs/tutorials/letting-an-agent-use-your-app.md](tutorials/letting-an-agent-use-your-app.md);
full reference: [docs/agent-tools.md](agent-tools.md).

## Custom commands

The Swift side can register arbitrary commands; JS calls them through
the same `invoke` / `subscribe` surface:

```swift
ctx.registry.register("my.greet", typed: { (args: GreetArgs, _) -> String in
    "hello, \(args.name)"
})
```

```js
const greeting = await __SWIFT_PWA__.invoke('my.greet', { name: 'Ada' });
```

See [docs/swift-api.md](swift-api.md) for the registration side.
