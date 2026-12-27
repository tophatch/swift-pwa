# swift-pwa on Linux (GTK3 + WebKitGTK 4.1, or GTK4 + WebKitGTK 6.0)

Two parallel Linux backends, selected at build time via the
`SWIFT_PWA_GTK4` environment variable. Both go through the same
`SwiftPWAGTK` Swift module, so downstream code is identical:

| Backend | Build command                  | System dev packages                                                     | Tested distro          |
|---------|--------------------------------|-------------------------------------------------------------------------|------------------------|
| GTK3    | `swift build` (default)        | `libgtk-3-dev`, `libwebkit2gtk-4.1-dev`, `libayatana-appindicator3-dev` | Ubuntu 22.04 / 24.04   |
| GTK4    | `SWIFT_PWA_GTK4=1 swift build` | `libgtk-4-dev`, `libwebkitgtk-6.0-dev`                                  | Ubuntu 24.04+ / 26.04  |

Pick GTK3 if you're shipping to older distros (Ubuntu 22.04 LTS doesn't
have WebKitGTK 6.0 in apt without a PPA). Pick GTK4 for modern distros
and the long-term direction. JS↔Swift bridge round-trip is verified
end-to-end against `Examples/HelloPWA` on both.

## 1. Install Swift 6.4+

> **6.4 is what swift-pwa is built and tested with on Linux.** Older releases
> fail in two ways:
>
> - **6.2** can stop in a dependency, with `unknown attribute 'nonexhaustive'`:
>   swift-crypto 5 says it supports 6.2, and 5.4.0 doesn't compile on 6.2.0.
> - **6.0.x** builds, and the GTK4 backend then never renders. The window opens
>   on `about:blank` and stays there, because the custom `pwa://` scheme handler
>   is never invoked, with nothing on stderr. If you see a blank window and no
>   error, check `swift --version` first.
>
> Mind that **swiftly honours the `.swift-version` file inside a checkout**, so
> the toolchain building your app may not be the one your login shell reports.
> This repo pins `6.4` there.

The recommended path is Swiftly, the official toolchain manager.
Per [swift.org/install/linux](https://www.swift.org/install/linux/) the
current install flow is:

```bash
curl -O https://download.swift.org/swiftly/linux/swiftly-$(uname -m).tar.gz && \
    tar zxf swiftly-$(uname -m).tar.gz && \
    ./swiftly init --quiet-shell-followup && \
    . "${SWIFTLY_HOME_DIR:-$HOME/.local/share/swiftly}/env.sh" && \
    hash -r

swiftly install latest    # or pin a version, e.g. `swiftly install 6.4.4`
swift --version           # expect 6.4+
```

(The older `curl … swiftly-install.sh | bash` flow is deprecated — that
URL no longer serves the current installer.)

Or grab a tarball directly from <https://swift.org/download/>.

## 2. System dependencies

### GTK3 + WebKitGTK 4.1 (default)

```bash
sudo apt-get update
sudo apt-get install -y \
    build-essential \
    pkg-config \
    libgtk-3-dev \
    libwebkit2gtk-4.1-dev \
    libayatana-appindicator3-dev \
    libglib2.0-dev \
    xvfb \
    wget \
    file \
    zlib1g-dev   # Swift sometimes needs this on minimal images
```

`libayatana-appindicator3-dev` powers `TrayPlugin` (StatusNotifierItem
over D-Bus, with a fallback to `GtkStatusIcon` on legacy desktops).
It's a hard build dep of the GTK3 backend even if you don't use
`TrayPlugin` — the C shim is part of the target.

`libsecret-1-dev` is **not** needed to build, despite `SwiftPWACore`
carrying `LinuxSecretStore` (the `secrets.*` plugin) on every Linux
build. `CSecretShim` `dlopen`s libsecret at first use rather than
linking it, so nothing includes its headers and nothing lands in the
binary's `DT_NEEDED` list. An app that stores a secret needs the
**runtime** library present (`libsecret-1-0`, which a desktop install
already has) plus a running keyring; one that never does runs on a box
without either, and `secrets.*` reports which of the two is missing
rather than a generic failure.

> The library prints `libayatana-appindicator is deprecated. Please
> use libayatana-appindicator-glib in newly written code.` to stderr
> at startup. Soft deprecation, not a removal — the library still
> works on every distro that has it, and it only affects the **GTK3**
> backend. The **GTK4** tray takes a different route entirely (see
> below): it speaks the StatusNotifierItem + `com.canonical.dbusmenu`
> D-Bus protocols directly over GDBus, so it has no appindicator
> dependency at all.

### GTK4 tray (StatusNotifierItem over GDBus)

The GTK4 backend can't use `libayatana-appindicator3` (it links GTK3,
and a process can't link both GTK versions), and
`libayatana-appindicator-gtk4` isn't packaged on target distros. So the
GTK4 `TrayPlugin` implements the freedesktop **StatusNotifierItem** and
**com.canonical.dbusmenu** protocols directly over **GDBus**, using
GdkPixbuf to load the icon. Both `gio-2.0` and `gdk-pixbuf-2.0` are
already pulled in by `libgtk-4-dev`, so the GTK4 tray needs **no extra
apt package**.

The cross-platform `Tray` API is unchanged — the same
`TrayPlugin(SystemTray())` and the same `tray.*` JS work on GTK4. As on
GTK3, only menu-item activations reach the app (`tray.subscribe`); the
SNI spec gives the desktop panel ownership of icon-click semantics, so
`.click` is never emitted on Linux.

Sanity-check the headers are findable:

```bash
pkg-config --modversion gtk+-3.0                       # any 3.x
pkg-config --modversion webkit2gtk-4.1                 # any 2.4x
pkg-config --modversion ayatana-appindicator3-0.1      # any 0.5.x+
```

### GTK4 + WebKitGTK 6.0

```bash
sudo apt-get install -y \
    build-essential \
    pkg-config \
    libgtk-4-dev \
    libwebkitgtk-6.0-dev \
    libglib2.0-dev \
    xvfb \
    wget \
    file \
    zlib1g-dev
```

Sanity-check:

```bash
pkg-config --modversion gtk4               # any 4.x
pkg-config --modversion webkitgtk-6.0      # any 2.4x
```

## 3. Optional — AppImage tooling (only needed for `swift-pwa build --target linux`)

```bash
sudo wget -O /usr/local/bin/linuxdeploy \
    https://github.com/linuxdeploy/linuxdeploy/releases/download/continuous/linuxdeploy-x86_64.AppImage
sudo wget -O /usr/local/bin/linuxdeploy-plugin-appimage \
    https://github.com/linuxdeploy/linuxdeploy-plugin-appimage/releases/download/continuous/linuxdeploy-plugin-appimage-x86_64.AppImage
sudo chmod +x /usr/local/bin/linuxdeploy /usr/local/bin/linuxdeploy-plugin-appimage
```

**FUSE isn't required.** Both tools are AppImages, which normally self-mount over
FUSE — so they'd fail outright in a container or on a CI runner that has no
`/dev/fuse`. `swift-pwa build --target linux` runs them with
`APPIMAGE_EXTRACT_AND_RUN=1` instead, which unpacks each to a temp directory and
runs it from there. That's not only for portability: on the FUSE path the build
**never returns** — `linuxdeploy` finishes, the `.AppImage` is complete and
correct on disk, and the CLI then waits forever on a child that has exited but
whose mount daemon lingers (measured at 84 minutes before being killed, on two
different machines). Extract-and-run also happens to be faster end to end
(26 seconds against never finishing). Nothing to configure — it's just worth
knowing why you'll see `appimage_extracted_…` paths in the build output.

## 4. Clone and build

```bash
git clone https://github.com/tophatch/swift-pwa
cd swift-pwa

# GTK3 build (default).
swift build

# Or, GTK4 build.
SWIFT_PWA_GTK4=1 swift build

# Run unit tests (Core + CLI). Backend-agnostic; always works headless.
swift test --filter SwiftPWACoreTests
swift test --filter SwiftPWACLITests
```

Each build prints which backend it selected, e.g.:

```text
swift-pwa: Linux backend selection = GTK4 + WebKitGTK 6.0
```

If that line says GTK3 when you wanted GTK4 (or vice versa), it's
almost always SwiftPM's manifest cache. The env var is read during
manifest evaluation, but SwiftPM hashes `Package.swift` to decide
whether to re-evaluate — env-var-only changes don't invalidate the
cache. **Run `swift package clean` (or `rm -rf .build`) before
toggling between backends.**

The `SWIFT_PWA_GTK4` env var swaps which system-library targets are in
the SwiftPM package graph, so `pkg-config` only resolves the deps for
the backend you're actually building. The Apple `WKWebViewTests` target
won't build on Linux (gated by `#if canImport(WebKit)`), so SwiftPM
skips it.

### libxml2 2.14+ (Ubuntu 25.10, 26.04): the toolchain needs a compat shim

libxml2 2.14 bumped its SONAME to `libxml2.so.16` **and dropped the
versioned symbols** (`LIBXML2_2.4.30` and friends). Swift's prebuilt
`libFoundationXML.so` still has a `DT_NEEDED` on `libxml2.so.2` and
imports those versioned symbols, so on any distro shipping libxml2 2.14
or newer you hit this in two stages:

1. **The toolchain won't start** — `libxml2.so.2: cannot open shared
   object file`. A symlink fixes this much:

   ```bash
   sudo ln -s /usr/lib/x86_64-linux-gnu/libxml2.so.16 \
              /usr/lib/x86_64-linux-gnu/libxml2.so.2
   ```

2. **`swift test` still won't link.** The symlink satisfies the *name*
   but not the ABI, so linking the test bundle fails with a wall of
   `undefined reference to 'xmlInitParser@LIBXML2_2.4.30'`. Two CLI test
   files import `FoundationXML`, so this takes down the whole bundle.
   Product builds are unaffected — only tests.

   Distros no longer package a `.so.2` compat build, and the archived
   one needs ICU 74, which those distros also no longer ship. The fix
   that terminates is a user-local libxml2 2.12 (the last series with
   the old SONAME and versioned symbols) built **without ICU**:

   ```bash
   curl -sLO https://download.gnome.org/sources/libxml2/2.12/libxml2-2.12.9.tar.xz
   tar xf libxml2-2.12.9.tar.xz && cd libxml2-2.12.9
   ./configure --prefix="$HOME/libxml2-compat" \
               --without-icu --without-python --without-lzma --disable-static
   make -j"$(nproc)" && make install
   ```

   Then point both the linker and the loader at it — `-rpath-link`
   because the missing symbols come from `libFoundationXML.so`'s own
   `DT_NEEDED` (plain `-L` / `LIBRARY_PATH` does *not* cover that case):

   ```bash
   XML="$HOME/libxml2-compat/lib"
   LD_LIBRARY_PATH="$XML" swift test -Xlinker -rpath-link -Xlinker "$XML"
   ```

   `Scripts/remote-linux.sh provision` does all of the above on a remote
   box, and its `build` / `test` commands wire the flags up automatically
   when the shim is present.

On distros still on libxml2 2.9–2.13 none of this applies; a
`libxml2.so.2: no version information available` warning there is
cosmetic.

### Driving a Linux box from a non-Linux dev machine

The GTK targets are `#if os(Linux)`, so they never compile on macOS or
Windows, and CI only *compiles* them — no GUI. Runtime checks need a
real box. `Scripts/remote-linux.sh` is the repeatable form of that:

```bash
# One-time, only on libxml2 2.14+ distros (see above).
Scripts/remote-linux.sh --host <ssh-host> provision

# Sync the working tree, build, run the GUI-gated suite under Xvfb.
Scripts/remote-linux.sh --host <ssh-host> --gtk4 build
Scripts/remote-linux.sh --host <ssh-host> --gtk4 test --filter GTKFullscreenStateTests
```

The host comes from `--host` or `$SWIFT_PWA_LINUX_HOST`. Pin
`--toolchain` when the box has several installed: mixing toolchains in
one `.build` fails with *module compiled with Swift X cannot be imported
by the Swift Y compiler*, and the fix is `--clean`. Note that
`--filter` matches swift-testing's *type* name
(`GTKFullscreenStateTests`), not the `@Suite` display name.

## 5. Run the example

```bash
# Display required for any GUI run.
swift run --package-path Examples/HelloPWA HelloPWA
# or, GTK4:
SWIFT_PWA_GTK4=1 swift run --package-path Examples/HelloPWA HelloPWA
```

If you're SSH'd in headlessly:

```bash
# Run inside Xvfb so it doesn't need a real display.
Xvfb :99 -screen 0 1280x720x24 &
# GDK_BACKEND=x11 is not optional on GTK4 — see below.
GDK_BACKEND=x11 DISPLAY=:99 swift run --package-path Examples/HelloPWA HelloPWA &
sleep 2
# Take a screenshot to prove it rendered.
DISPLAY=:99 import -window root /tmp/swift-pwa.png
```

**Pin `GDK_BACKEND=x11`, or a GTK4 run can miss your Xvfb entirely.** GTK4
prefers the Wayland backend, and `wl_display_connect(NULL)` falls back to the
socket named `wayland-0` when `WAYLAND_DISPLAY` is unset — so on a box with a
logged-in desktop session, an app launched over SSH with `DISPLAY=:99` opens
its window on *that* session's compositor and leaves `:99` empty. It fails
confusingly rather than loudly: the app starts, the driver attaches, `eval`
works and reports a window with sensible geometry, while `xwininfo -root
-tree` on `:99` shows zero children and every injected keystroke goes nowhere.
`xwininfo` is the quick check — a display with no children means the window
isn't there, not that the app is broken.

## 6. Build an `.AppImage`

Easiest is to install the prebuilt CLI from the latest release:

```bash
curl -L https://github.com/tophatch/swift-pwa/releases/latest/download/swift-pwa-linux-x86_64 \
    -o /usr/local/bin/swift-pwa
chmod +x /usr/local/bin/swift-pwa

swift-pwa init MyApp
cd MyApp
swift-pwa build --target linux
# → build/linux/MyApp-x86_64.AppImage
./build/linux/MyApp-x86_64.AppImage
```

Or build the CLI from a swift-pwa checkout (useful when you're
hacking on the bundler itself):

```bash
swift build --product swift-pwa
cd Examples/HelloPWA
../../.build/debug/swift-pwa build --target linux
# → build/linux/HelloPWA-x86_64.AppImage
./build/linux/HelloPWA-x86_64.AppImage
```

The AppImage is self-contained: `web/` is staged beside the binary in
`usr/bin` (which is where the runtime looks — it went to
`usr/share/<exe>/web` before 0.9.10, where nothing found it),
`bridge.js` is compiled into the binary
(not a SwiftPM resource bundle — one can't be reached from inside a macOS
`.app`, so the runtime doesn't use one on any platform), and any resource
bundle your own target or a dependency produces is staged next to the
binary in `usr/bin`, which is where `Bundle.module` looks on Linux. Until
0.9.10 neither happened, so an AppImage read its runtime out of the build
machine's `.build/` and crashed on launch on any other box.

### Vendoring a native library (`linux.native_library_dirs`)

If your app links a native library the distro doesn't ship — a SQLite build of
your own, say — name the directory holding its headers and the directory
holding its binaries:

```json
"linux": {
  "native_include_dirs": ["Vendor/sqlite/include"],
  "native_library_dirs": ["Vendor/sqlite/linux-x86_64"]
}
```

`native_include_dirs` goes on the header search path of every C compile and
clang-module build in your package (`-Xcc -I<dir>`), which is what lets a C
shim's `#include <sqlite3.h>` resolve. It is the half the build reaches first:
without it the compile fails with `'sqlite3.h' file not found` and the link
step below never happens. Nothing is staged from it — a header is a build-time
input.

Each library directory goes on the link step's search path (`-Xlinker -L<dir>`), and
every `.so` in it is handed to `linuxdeploy --library`, so it lands in the
AppImage's `usr/lib` with the rpath already patched. Both halves are needed: an
AppImage that links here and ships without the library dies at launch on a box
that doesn't happen to have it.

Paths are relative to the project root (the directory holding `pwa.json`); an
absolute path is used as given. A directory that isn't there fails the build,
naming the entry, rather than reaching the linker as
`cannot find -lsqlite3`. Everything shared in the directory is staged, not just
what the binary's `DT_NEEDED` list names — a library the app `dlopen`s is in
neither list, and its absence would only surface at runtime.

The alternative is a `-L` in your `Package.swift`'s `unsafeFlags`, which
poisons dependency resolution for anything that depends on your package; a
global `LIBRARY_PATH` no longer reaches the link step, and a global `CPATH` no
longer reaches the compile, under Swift 6.4's `swiftbuild` engine. Android has
the same keys with an `<abi>` placeholder (see
[docs/android-setup.md](android-setup.md)); on Apple, use a `.binaryTarget`
xcframework instead.

## 7. Optional — On-device AI (llama.cpp, Vulkan)

The portable on-device AI backend (`SwiftPWALlama` / `LlamaBackend`) runs a
GGUF model locally, **GPU-accelerated via Vulkan** on Linux x86_64 — one
build covers NVIDIA + AMD + Intel through the driver's Vulkan ICD, with CPU
fallback when no capable device is present. It's the same backend and the
same `pwa.json` flag as Apple; only the GPU path differs (Metal → Vulkan).
See [docs/ai-plugin.md](ai-plugin.md#available-backend-llamacpp) for the API.

Enable it per app in `pwa.json`:

```json
{
  "ai": { "local_llama": true }
}
```

**Build-time prerequisite:** the Vulkan loader's dev package, so the link
step resolves `-lvulkan`:

```bash
sudo apt-get install -y libvulkan-dev
```

Then build as usual — `swift-pwa build --target linux` sees the flag,
downloads the prebuilt `libllama.a` (checksum-verified, cached under
`~/.cache/swift-pwa/llama-linux/`), and links it:

```bash
swift-pwa build --target linux
```

**Runtime prerequisite:** the end user's machine needs a **Vulkan 1.2+
driver / ICD** for GPU acceleration (Mesa for AMD/Intel — `mesa-vulkan-drivers`
— or the proprietary NVIDIA driver). With no usable ICD the model still runs
on the CPU. `linuxdeploy` bundles the Vulkan *loader* (`libvulkan.so.1`) into
the AppImage automatically; the ICD and GPU driver come from the host.

Building the lib yourself (when hacking on swift-pwa, or to produce the
release artifact) uses [`Scripts/build-llama-linux.sh`](../Scripts/build-llama-linux.sh),
which needs the **Vulkan SDK** (for `glslc` + SPIRV-Headers — `libvulkan-dev`
alone is not enough). Install the [LunarG SDK](https://vulkan.lunarg.com/sdk/home#linux),
`source <sdk>/setup-env.sh`, run the script, then point the build at the
result with `SWIFT_PWA_LLAMA_LINUX_LIB_DIR=…/Vendor/llama-linux`.

**Tests that link `SwiftPWALlama` need a lib built that way.** Swift 6.4 makes
each test target a shared library, and the published `libllama.a` isn't
position-independent, so the link stops with `requires dynamic R_X86_64_PC32
reloc`. The script's output is. An app is an executable and links the published
one as before.

## 8. Optional — On-device segmentation (`ai.vision.*`, ONNX Runtime)

Promptable image segmentation (`MobileSAMBackend`, SAM-family) runs on Linux
x86_64 via Microsoft's prebuilt **CPU** ONNX Runtime. Same `pwa.json` opt-in
shape as llama:

```json
{
  "ai": { "local_onnx_runtime": true }
}
```

`swift-pwa build --target linux` then downloads the checksum-pinned
`libonnxruntime.so` (cached under `~/.cache/swift-pwa/onnxruntime-linux/`),
links it, and hands it to `linuxdeploy --library` so it's bundled into the
AppImage (SONAME-correct). No system package is needed — the runtime is
self-contained; image decode uses a vendored stb_image, so there's no
CoreGraphics dependency. See [docs/ai-plugin.md](ai-plugin.md) and the
[segmentation proposal](proposals/segmentation-plugin.md) for the API.

> **Swift 6.1+ required for this target.** The `SwiftPWASegmentation` target's
> actor-isolated error-mapping helper trips a strict-concurrency diagnostic on
> Swift 6.0.x that region-based isolation in 6.1 resolved. The rest of
> swift-pwa still builds on 6.0; only `ai.local_onnx_runtime` needs 6.1+.

Building/publishing the vendored lib yourself uses
[`Scripts/vendor-onnxruntime-linux.sh`](../Scripts/vendor-onnxruntime-linux.sh)
(then `SWIFT_PWA_ONNXRUNTIME_LINUX_LIB_DIR=…/Vendor/onnxruntime-desktop/linux-x86_64`).

### GPU acceleration (`ai.onnx_gpu`, NVIDIA CUDA)

To run the segmentation encoder/decoder on an **NVIDIA GPU** instead of the
CPU, add the sibling flag (it implies `ai.local_onnx_runtime`):

```json
{
  "ai": { "local_onnx_runtime": true, "onnx_gpu": true }
}
```

`swift-pwa build --target linux` then vendors the checksum-pinned **CUDA 12**
ONNX Runtime — three shared libs (the runtime, the shared-provider bridge, and
the CUDA execution provider, ~366 MB) — and bundles all three into the AppImage.
At runtime the CUDA EP is tried first and the app **falls back to the CPU
transparently** if a GPU can't be used, so the same AppImage runs on machines
without an NVIDIA GPU. `ai.vision.info` reports the active `provider`
(`"cuda"` or `"cpu"`).

> **The CUDA runtime + cuDNN are *not* bundled** — they're expected on the
> target machine, and the **minor** version matters more than the docs of either
> project suggest. ORT 1.29's Linux CUDA build is compiled against **CUDA 12.8 +
> cuDNN 9**, and its provider library imports `cudaLibraryGetKernel`, a symbol
> **CUDA 12.4 does not export**. Measured on one box, same build, only
> `LD_LIBRARY_PATH` differing: against the system CUDA 12.4 the EP fails to load
> and `ai.vision.info` reports `"cpu"`; against a CUDA 12.8 runtime it reports
> `"cuda"`. So install CUDA **12.8 or newer** (12.x, not 13 — we vendor the
> `gpu_cuda12` build) plus cuDNN 9, e.g. via NVIDIA's apt repo. ORT 1.27 was
> content with 12.4, so a machine that worked before the 1.29 bump can quietly
> drop to CPU.
>
> A missing or mismatched CUDA runtime is not an error — the CUDA EP just fails
> to load and the app runs on CPU (a one-line notice on stderr, naming the
> symbol; `ai.vision.info` reports `"cpu"`). This brittleness is why Linux GPU is
> CUDA/NVIDIA-only and behind an explicit opt-in.

There is **no** cross-vendor prebuilt GPU path on Linux (unlike Windows
DirectML, and unlike llama.cpp's single Vulkan build): AMD Radeon iGPUs aren't
ROCm targets and ONNX Runtime ships no native Vulkan/WebGPU EP, so AMD/Intel
parts stay on the CPU here. See
[docs/proposals/onnx-gpu-execution-providers.md](proposals/onnx-gpu-execution-providers.md)
for the full matrix. Vendoring the GPU libs yourself uses
[`Scripts/vendor-onnxruntime-linux-gpu.sh`](../Scripts/vendor-onnxruntime-linux-gpu.sh)
(then `SWIFT_PWA_ONNXRUNTIME_LINUX_GPU_LIB_DIR=…/Vendor/onnxruntime-desktop-gpu/linux-x86_64`).

## Keyboard shortcuts

| Shortcut               | Action                                                   |
|------------------------|----------------------------------------------------------|
| `Ctrl+Q`               | Quit (matches the Windows binding).                       |
| `Ctrl+Alt+J`           | Open the WebKit inspector.                                |
| `Ctrl+Z` / `Ctrl+Shift+Z` | Undo / redo in the focused editable element.           |

Cut, copy, paste and select-all need no binding — WebKit's GTK port
handles those itself. **Undo and redo it leaves to the embedder**, so
swift-pwa supplies them via
`webkit_web_view_execute_editing_command`; before v0.10.4 they simply
did nothing.

The two groups differ in precedence, deliberately. `Ctrl+Q` and
`Ctrl+Alt+J` are bound ahead of focus (a GTK3 accel group, a
global-scope `GtkShortcutController` on GTK4), so they fire even while a
text input has the keyboard. **Undo does not**: it runs only after the
page has declined the key, so an app that implements its own `Ctrl+Z` —
a drawing or editing app, the kind most likely to want it — keeps it by
calling `preventDefault()`. That matches macOS.

### Links out of the app

A main-frame navigation that leaves the app's own origin is handed to the
desktop (`g_app_info_launch_default_for_uri`) instead of loading in place,
which is what strands an app that has no address bar and no back button. Same
rule as every other backend — `ctx.externalURLs`, seeded from `pwa.json`'s
`external_urls`; see [the JS API](javascript-api.md#systemopenurl--hand-a-url-to-the-operating-system).

**Two mechanisms here, for a reason worth knowing.** WebKitGTK's
`decide-policy` gives a navigation decision **no frame information** —
measured: a cross-origin `<iframe>`'s own load is indistinguishable from the
main frame navigating away, and `webkit_navigation_action_get_frame_name()` is
NULL for both. Acting on every navigation decision would therefore hand every
embedded map or video to the browser, which is worse than the bug being fixed.
So:

- **Navigation decisions** are acted on only for a *user-initiated*
  navigation — a link click or a form submission — plus `window.open`. No
  request is made for those.
- **Response decisions** carry `is_main_frame_main_resource`, which is exact,
  and catch the rest: a programmatic `location.href = …` to another site. The
  request has been sent by the time it is cancelled; the page stays where it
  was.

The practical edge: a link clicked **inside** a cross-origin iframe is treated
as user-initiated and opens in the browser. For embedded third-party content
that is usually what a user wants, and it is the price of embeds working at
all.

`alert()`, `confirm()` and `prompt()` need nothing from the runtime here —
WebKitGTK ships its own script dialogs (measured on 4.1 and 6.0), unlike
`WKWebView`, which has none and needed the Apple backend to grow a
`WKUIDelegate`.

### Deep links into the app (`url_schemes`)

The other direction: declare the schemes your app handles with the top-level
`url_schemes` key and a `myapp://…` link routes to the app, arriving on the
`app.openURL` JS channel (see
[the JS API](javascript-api.md#appopenurl--inbound-deep-links)).

```json
"url_schemes": ["myapp"]
```

freedesktop expresses a URL handler as a **pseudo-MIME type**, so each scheme
becomes a `MimeType=x-scheme-handler/myapp;` entry in the generated `.desktop`
file, and `Exec=` gains the `%U` field code so the desktop passes the URL as an
argument.

**`%U` replaces `%F` when both a scheme and `linux.document_types` are
declared.** A field code is singular and `%U` is the general one — it accepts
URLs *and* local paths, where `%F` would drop every deep link. The consequence
worth knowing: with `%U` the desktop hands local files over as `file:///…`
URIs rather than bare paths, so the runtime's launch-argument scan accepts a
`file:` URL as a path (percent-decoded) and still routes it to `app.openFile`.

Installing the `.desktop` entry is what registers the handler; a built
`.AppImage` on its own isn't registered with anything. Either install it
normally or point the association by hand:

```bash
xdg-mime default myapp.desktop x-scheme-handler/myapp
xdg-open "myapp://hello"
```

## Text selection: the page's items in the context menu

`selection.setActions` puts the page's items first in WebKitGTK's
right-click menu on a text selection, with a separator before WebKit's own,
on both backends: the `context-menu` signal's hit-test result says whether
the menu is for a selection. A mouse selection's `began` / `ended` come from
the page's pointer events. Measured on WebKitGTK 2.52, GTK3 and GTK4.

On a touch screen WebKitGTK has no selection handles: it turns a finger into
mouse events. A double-tap selects a word, a long press followed by a drag
selects a range, and a long press on its own opens the context menu at the
lift — with the page's items when it lands on a selection. Because the page
sees these as mouse presses, `selection.subscribe` reports them as it reports
a mouse. Measured on Ubuntu 25.10 (GNOME on Wayland) with a virtual touch
screen, WebKitGTK 2.52.3, both backends.

## Media the app serves (`<video>`, `<audio>`)

A `<video>` or `<audio>` pointed at a file the app serves plays and seeks as
it does on the other platforms, whether the file is in `web/` or under a
`ctx.serveDirectory` mount. Nothing in the page changes for it.

It takes a detour that only Linux needs. WebKitGTK plays media through
GStreamer, and the WebKit source element it hands GStreamer accepts `http`,
`https` and `blob` only. A scheme registered with
`webkit_web_context_register_uri_scheme` serves `fetch` and `<img>` but never
reaches a media element: WebKit refuses `pwa://` with
`MEDIA_ERR_SRC_NOT_SUPPORTED` before asking for a byte, and an embedder can't
change that list
([#349](https://github.com/tophatch/swift-pwa/issues/349)). So each app also
serves its files over plain HTTP on `127.0.0.1`. `bridge.js` points every media
URL on the app's origin at that server: the `src` property, `setAttribute`,
markup, `<source>` children and `new Audio(url)`. Reading `src`, `currentSrc`
or `getAttribute("src")` still gives the app's own URL.

What the server answers is what `pwa://` answers: the same files, the same
mounts (including ones added after launch) and the same `Range` handling, so a
long clip seeks without reading the whole file. Each request needs a random
per-launch token in its path and `127.0.0.1` as its `Host`. It answers only
`GET` and `HEAD`, and its CORS headers name the app's own origin and no other,
so a frame from a `crossorigin` video stays readable to the app's canvas.

Measured on WebKitGTK 2.52.3 (GTK3) and 2.52.6 (GTK4), from a build and from a
relocated AppImage, with VP8 + Opus WebM and H.264 + AAC MP4.
`Scripts/verify-served-media.sh` runs the checks against whichever backend the
box has, and the `bundle-smoke-linux` CI job runs them against an AppImage.

## Known limitations on Linux

**Corner radii read `0px`** ([javascript-api.md](javascript-api.md#corner-radii)). Whether a window has rounded corners,
and how round, is up to the GTK theme and the window manager or compositor,
and neither tells the app. This is the same on GTK3 and GTK4.

**Media in a subframe isn't routed.** `bridge.js` runs in the top frame only,
so a `<video>` inside a same-origin `<iframe>` that points at a served file
still fails as described above. Put the player in the top document, or give
the frame a `blob:` URL.

**Serialized markup shows the loopback URL.** `outerHTML`, `innerHTML` and
`element.attributes` report the `src` the element was actually given,
`http://127.0.0.1:<port>/<token>/…`. The `src`, `currentSrc` and
`getAttribute("src")` reads report the app's own URL.

**Which formats play is up to the system's GStreamer plugins.** Without a
decoder for a format, a clip fails with the same `MEDIA_ERR_SRC_NOT_SUPPORTED`
as a serving fault. WebM (VP8/VP9, Opus) needs `gstreamer1.0-plugins-good`;
H.264 and AAC need `gstreamer1.0-libav` or another H.264 decoder. To tell a
missing codec from a serving problem, play the same bytes through a `blob:`
URL. If that fails too, the codec is missing.

**No picture in picture for `<video>`.** WebKitGTK exposes no picture in
picture API at all on either backend: `document.pictureInPictureEnabled` and
`video.requestPictureInPicture` are both `undefined`, so feature detection
finds nothing to offer. Element fullscreen works as it does in a browser
(`requestFullscreen()`, and the fullscreen button in `<video controls>`).
Measured on WebKitGTK 4.1 and 6.0, version 2.52.

**One app icon, with no styles and no alternates.** The freedesktop icon theme
has no per-app dark variant and no way for an app to switch its icon, so the
AppImage uses the `light` art and `app.icon.list` reports `supported: false`.
See [app-icons.md](app-icons.md).

**`fs.thumbnail` gives what the desktop's thumbnailers draw.** It reads the
shared thumbnail cache (`~/.cache/thumbnails`) first, then runs the
`.thumbnailer` entry the desktop installed for the file's type and stores what
it draws in that cache, where the file manager finds it too. GNOME has no
thumbnail service, only those entries (Ubuntu 26.04 has no tumbler), and XFCE's
tumbler reads the same ones, so running them covers both. A type with no entry
answers `null`, as does a minimal install with none at all. A file on a FUSE or
network mount (a GVFS Google Drive, sshfs) gets the cache only, because a
thumbnailer reads the whole file. Two quirks it handles: Ubuntu's AppArmor
profiles let a thumbnailer write only to GNOME's own output path, and atril's
entry reads the size as a width (256×331 for a page asked for at 256), so the
runtime runs it once more at the size that fits. Verified on Ubuntu 26.04
(GNOME, GTK4, no tumbler) and Ubuntu 25.10 (GTK3, tumbler installed) with
`Scripts/verify-thumbnail.sh`, which also checks the cached thumbnail with GIO's
own validity test.

**SIGTERM is a quit, not an ending.** A session ending, `systemd` stopping a
unit, or `kill` goes through the same path as Ctrl+Q — every page gets its
teardown and `ctx.beforeClose` runs with reason `.system` — so an app ends in
under the 3 s budget instead of mid-write. SIGKILL can't be caught, by anything.

**On a GTK4 box nobody is logged in to, what a page posts can wait.** Measured
on a headless GTK4 machine with no active seat session: a freshly loaded page's
invokes reached Swift only once the app sent the page something (any
`evaluateJavaScript`, a driver verb), then all at once — WebKitGTK's
`script-message-received` didn't fire until then, while the page rendered at
63 fps. With a user logged in at the console, everything arrived on time:
on the desktop itself (Wayland and X11), and in the same SSH-launched
`xvfb-run` that had held them. Not seen on GTK3. The suspect is the GPU render
nodes, which logind grants only to the active session's user (the held runs
logged `renderD129: Permission denied`), but hiding them entirely didn't
reproduce it, so the mechanism is unproven. Users on a desktop don't hit it; a
CI or headless test box can, so a harness waiting for a page's first message
there should nudge it (`Scripts/verify-close-flush.sh` does).

**An installed app takes its name from its `.desktop` entry; a bare binary
doesn't have one.** There is no `Info.plist` here, so the runtime reads `Name=`
from `<prefix>/share/applications/<exe>.desktop` beside `<prefix>/bin/<exe>` —
where the AppImage bundler writes it from `pwa.json`, and where a distro package
puts it — and `app.documentsDir` follows (#263). A `swift build` binary run
outside `swift-pwa dev` / `drive` has no entry and answers its executable name,
the SwiftPM target, which can't contain a space. `app.dataDir` and the
WebKitGTK storage stay scoped by executable name either way, as they always
were. `Scripts/verify-app-identity.sh` measures the driven, bare, bundled and
declared cases.
See [javascript-api.md](javascript-api.md#what-an-app-is-called-when-theres-no-bundle).

**No OS sign-in browser.** `auth.authorize` opens the *default* browser and
catches the OAuth redirect on a loopback `127.0.0.1` listener. Apple has
`ASWebAuthenticationSession` — one object for the browser, the callback and
cancellation, plus the prompt that shares Safari's cookies — and Linux has no
cross-desktop equivalent to fill it with. Two consequences worth knowing: the
user's browser session is whatever their browser already has (no separate
cookie jar to prompt about), and **closing the browser tab isn't observable**, so
a cancelled sign-in reaches the app as `E_AUTH_TIMEOUT` at the end of
`timeoutMs` rather than as `E_AUTH_CANCELLED`. Give the waiting state its own
Cancel button. See [docs/auth.md](auth.md).

**GTK4 can't run the driver's backgrounded mode.** `swift-pwa drive
--background` (see [docs/app-driver.md](app-driver.md#running-a-suite-without-losing-the-machine----background))
parks the app's window off screen so a test suite doesn't take over the machine.
**GTK3 does it**: `focus-on-map` off, moved off screen, kept below, out of the
taskbar and pager — measured under a real window manager at 122 fps with
`document.visibilityState === "visible"` and the active window unchanged.
**GTK4 can't**, because it dropped window positioning outright (the same reason
`Window.setPosition` is a no-op there), and hiding the window instead is not a
substitute: WebKitGTK stops servicing `requestAnimationFrame` for an *iconified*
window — measured at 0 fps and `hidden`, against 83 fps for the same window
parked at (-32000, -32000). A GTK4 app tells you so on stderr and reports
`background: false` from `drive info`.

The way to get an invisible run on GTK4 is a nested display, which also keeps
the page rendering (measured: 84 fps under Xvfb):

```bash
xvfb-run -a swift-pwa drive shot out.png
```

One caveat on GTK3: how far off screen a window may actually go is the window
manager's decision — xfwm4 clamped (-32000, -32000) to (-1005, -773), which was
still entirely off a 1600×1200 screen but needn't be on every geometry. Hence
the keep-below, so anything that does remain sits behind whatever you're
working in.

**A command handler can't tell which frame called it.** `CommandContext.frame`
is `.unknown` on both GTK backends — the only two where it is (what each
backend reports is tabulated in
[docs/swift-api.md](swift-api.md#which-frame-is-calling), rather than listed
again here where it would go stale). This isn't a gap we haven't got to — the
UI process genuinely
isn't told: WebKitGTK's `script-message-received` signal carries only the
message value, and `WebKitFrame` is guarded to the web-process extension API
(`#error "Only <webkit/webkit-web-process-extension.h> can be included
directly"`) in both 4.1 and 6.0. Reaching it means shipping a second `.so` that
loads inside WebKit's own web process and bundling it into the AppImage.

The visible consequence is `external_urls.allow_any_scheme`: where the frame is
reported it covers the app's own page while an embedded `<iframe>` keeps the
declared allowlist, and on Linux it applies to any frame. It is not
self-reportable — `bridge.js`
runs *inside* the frame in question, so asking the page would mean trusting the
content the check exists to constrain. Don't turn the flag on for a Linux app
that embeds other people's content.

**HEIC / AVIF need libheif at runtime, and the webview can't render them at
all.** WebKitGTK (both 4.1 and 6.0, as distros ship them) links no HEIF or AVIF
decoder — verified with `ldd`, they carry JPEG XL instead — so an `<img>` for
either format shows nothing, whatever `Content-Type` it is served with. The
`image.*` plugin converts them instead, decoding through **libheif**, which is
`dlopen`ed at runtime rather than linked: nothing to install to *build*, nothing
bundled in the AppImage, and no build flag. On a machine with `libheif1` plus
its codec plugins (`libheif-libde265` for HEIC, `libheif-aomdec` for AVIF — both
present by default on the Ubuntu boxes this is tested on) the formats appear in
`image.info` and decode; on a machine without, they are simply absent from that
list and a conversion fails with `E_IMAGE_UNSUPPORTED` rather than producing a
broken image. The vendored stb decoder behind `image.*` covers PNG and JPEG
only, so libheif is the whole story for these two formats here.

- **The app driver's synthetic input on GTK4 needs X11 and the focused
  window.** GTK4 removed event synthesis outright — `GdkEvent` is opaque with no
  public constructors and `gtk_main_do_event` is gone — so unlike GTK3, which
  pushes events straight into GTK's own dispatch, the GTK4 backend drives input
  through **XTEST**, the X server's test extension. Events enter at the server,
  which means the target window must hold input focus, the real pointer really
  moves, and only X11 and XWayland clients can be reached: on a native Wayland
  session `drive info` reports no input support at all rather than pretending.
  Under Xvfb — no input device, nothing competing for focus — none of that
  costs anything, which is the case it exists for. `libXtst.so.6` is `dlopen`ed,
  so a box without it reports no input rather than failing to build. The
  capability report distinguishes the two paths as `input.delivery`:
  `displayServer` on GTK4, `appQueue` on GTK3. See
  [app-driver.md](app-driver.md#synthetic-input).

- **`ble.connect` to a dual-mode peripheral fails.** A Mac, a phone, anything
  that also speaks classic Bluetooth advertises over LE from the same address
  its classic radio uses, so BlueZ keeps a single device object carrying both
  identities and `Device1.Connect()` takes the classic route — ending at
  `br-connection-key-missing`, a pairing error about a transport nobody asked
  for. Pairing the device once (`bluetoothctl pair <address>`) is the usual fix,
  and the error message says so. Measured rather than inferred: removing the
  cached device and rebuilding it from an LE-only scan doesn't change BlueZ's
  mind, and `bluetoothctl connect` "succeeds" only by starting that classic
  pairing. An LE-only peripheral — which is what a real device is — never takes
  this path, and both GTK backends drive one end-to-end.

The Linux backends are hand-rolled against the GTK / WebKitGTK C APIs.
End-to-end functionality is in place on both — JS `__SWIFT_PWA__.invoke()` /
`subscribe()` round-trip through the bridge — but a few rough edges
remain:

- **Camera, microphone and location need a declaration.** WebKitGTK asks the
  embedder before letting a page use them, and an undeclared request is
  refused — with a diagnostic on stderr naming the fix. Add
  `ctx.permissions.declare(.microphone)` (etc.) in `configure`; see
  [docs/permissions.md](permissions.md). Screen capture, pointer lock and
  encrypted-media key systems are refused on every backend and have no
  declaration. Two Linux-specific traps when testing capture: over SSH you must
  export `XDG_RUNTIME_DIR=/run/user/$(id -u)` or WebKit sees no audio devices at
  all, and geolocation needs a working GeoClue provider — with the permission
  granted but no provider you get `POSITION_UNAVAILABLE` / `TIMEOUT` rather than
  `PERMISSION_DENIED`.
- **`Window.position()` / `setPosition` / `.didMove` are no-ops on the
  GTK4 backend.** GTK4 dropped the position APIs entirely (Wayland
  refuses to give apps their own position; CSD makes the concept
  ambiguous). `position()` returns `.zero`, `setPosition` silently
  no-ops, and `.didMove` events are never emitted on GTK4. The GTK3
  backend supports all three. **Consequence for window state memory**
  (`window.remember_state`): GTK3 restores both size and position, but
  **GTK4 restores size only** — since it can neither read nor set a
  position, none is ever saved, and the window opens at its remembered
  size wherever the compositor places it. Off-screen restore (a monitor
  that was present when the geometry was saved is now gone) isn't clamped
  yet on any backend.
- **WM-driven minimize / fullscreen events aren't observed** — focus now is.
  `WindowEvent.didMinimize` / `.didDeminiaturize` / `.didEnterFullscreen` /
  `.didExitFullscreen` are still only emitted when the corresponding
  `Window.minimize()` / `setFullscreen()` method is called programmatically, so
  a user double-clicking the titlebar or hitting F11 doesn't reach subscribers
  on either backend. The fix is to wire GTK3's `window-state-event`, or GTK4's
  `notify::fullscreened` / `notify::minimized`, the way the resize signals are
  hooked. Note that *programmatic* fullscreen state **is** tracked:
  `Window.isFullscreen()` reflects the last `setFullscreen(_:)` call (and the
  initial `window.fullscreen` config) on both backends — it just doesn't yet
  observe a WM/F11-driven toggle.

  **`.didFocus` / `.didBlur` are wired to follow the window manager**, on both
  backends, via `notify::is-active` — so alt-tabbing away and back should reach
  subscribers. They are de-duplicated against an explicit `Window.focus()` call,
  which reports focus too: presenting a window makes it active, and the signal
  arriving right behind the call would otherwise say the same thing twice.

  **Compile-verified only, so far.** The signal is not observed firing on either
  backend: a probe under Xvfb can't measure it, because a scaffolded app maps no
  window there (#222) and nothing that isn't mapped can become active — so a
  backend that emits nothing and one that works look identical. The Android and
  iOS halves of the same change *are* device-verified; these two aren't.
- **The tray icon needs a StatusNotifierHost.** Both Linux backends
  publish the tray over the freedesktop StatusNotifierItem D-Bus protocol
  (GTK3 via `libayatana-appindicator`, GTK4 hand-rolled over GDBus). It
  shows in Plasma, Sway/waybar, XFCE, MATE, Cinnamon, etc. out of the
  box; **bare GNOME Shell needs the AppIndicator extension** (GNOME
  dropped its own tray host). Where no host is present the item is
  published anyway — GTK4 owning a bus name of its own, GTK3 exporting
  onto the app's own connection — and registers as soon as a host
  appears, so nothing crashes and the icon just isn't drawn until then.
  (That the objects exist with no panel running is also what lets the
  tray be tested headlessly.) Also per the SNI spec, icon clicks
  are owned by the panel, so `.click` (`tray.subscribe`) never fires on
  Linux; only menu-item activations do.
- **Nothing recolours *your* tray art, but the panel's likely polarity is
  readable.** There's no equivalent of AppKit's template tinting on Linux, so a
  black-silhouette icon stays black against a dark panel. `Tray.prefersLightArt`
  answers `true` when light art is the better bet, read from the XDG desktop
  portal's `org.freedesktop.appearance` / `color-scheme` preference, so an app
  can ship two variants and pick — which is what the runtime's own agent-access
  indicator does. The mapping is deliberately asymmetric: only an explicit
  *prefer light* gives `false`, because `color-scheme` describes the user's app
  theme rather than the panel (GNOME's top bar is dark in both modes) and most
  default panels are dark. No portal, no Settings backend and no session bus all
  answer `true` for the same reason. The case this gets wrong is a light panel on
  a desktop with no portal.
- **No `system.memoryPressure` event.** `system.memory` works (total RAM,
  plus `availableBytes` from `/proc/meminfo`'s `MemAvailable`), but Linux has
  no portable per-process memory-pressure signal, so the
  `system.memoryPressure` event never fires here (it does on
  iOS/macOS/Android). Size memory-scaled caches from a `system.memory` read
  rather than relying on the push event, and treat the event as best-effort.
- **AppImage builds need a real PNG icon.** The source is `linux.icon`
  when set and the top-level `icon` otherwise. If it is
  absent or non-PNG, the bundler embeds a transparent placeholder
  so `linuxdeploy` doesn't hang on its prompt path. The build prints a
  one-line icon summary (`swift-pwa: app icon ← icon.png`, or the
  fallback reason) so a placeholder substitution isn't silent.
- **On-device llama.cpp is x86_64-only on Linux.** The prebuilt
  `libllama.a` (see §7) is published for x86_64; arm64 Linux isn't built
  yet, so `ai.local_llama` on a `--target linux` build from an aarch64
  host reports that and is skipped. GPU acceleration further needs a
  Vulkan 1.2+ driver/ICD at runtime — without one the model falls back to
  the CPU rather than failing.
- **Swiftly's bundled toolchain prints noisy warnings** on Ubuntu
  (`libxml2.so.2: no version information available`, `prohibited
  flag(s): -pthread`). Cosmetic; ignore.
- **`BiometricAuthPlugin` is unsupported on Linux.** There is no
  cross-distro biometric primitive that maps cleanly onto a
  per-app library: `libfprint` only covers a subset of fingerprint
  readers and isn't preinstalled, polkit gives root-style
  authorization rather than a "prove the user is here" prompt,
  and PAM is system-level configuration that an app shouldn't
  poke at. The Linux `SystemBiometricAuth` always reports
  `available: false` (`reason: "biometric authentication is not
  supported on Linux"`); `authenticate` returns `authenticated:
  false` with the same string in the `error` field rather than
  throwing — apps can fall back to a passphrase flow and treat
  the `available` flag as the universal cue.
  `allowDeviceCredential: true` doesn't change this: there is no
  system "prove the user is here" prompt on Linux to fall back to
  either.
- **GTK4 dialogs require GTK 4.10+.** `DialogPlugin` on the GTK4
  backend is wired through `GtkAlertDialog` (message + confirm) and
  `GtkFileDialog` (open / save / directory), both added in GTK 4.10.
  Older GTK4 versions will fail at link time on the
  `swiftpwa_alert_dialog_run` / `swiftpwa_file_dialog_run` symbols.
  Either upgrade GTK or stick with the default GTK3 backend (which
  uses `GtkMessageDialog` / `GtkFileChooserDialog` and has no version
  floor beyond what WebKitGTK 4.1 itself requires).
- **Auto-updater is `in_place` only on Linux.** `LinuxAppImageUpdater`
  ships in v0.4 and covers the full download → Ed25519 verify →
  atomic-rename → relaunch pipeline against the running AppImage's
  path (read from the `APPIMAGE` env var the AppImage runtime sets).
  The `pwa.json` `updater.linux.appimage_strategy` field is reserved
  for a future iteration that adds `side_by_side` (write the new
  AppImage alongside the old and update a `~/.local/bin` symlink
  rather than swapping in place). See [docs/auto-updates.md](auto-updates.md)
  for the full publishing flow.
- **Content packs are fully supported.** `fs.extractZip` / `fs.listZip` /
  `fs.createZip` use ZIPFoundation (Linux links it the same as Apple), and
  `ctx.serveDirectory(_:at:)` serves through the `pwa://localhost`
  scheme handler with HTTP `Range` / `206 Partial Content` support on
  **both** GTK backends — a seeked `GFileInputStream` streams a
  multi-GB `.webm` off disk rather than buffering it, verified headless
  on WebKitGTK 6.0. No Linux-specific caveat beyond the usual GTK
  backend selection.

If you hit linker errors around `webkit_*` symbols, the most common
cause is `pkg-config --libs <module>` returning empty — confirm with:

```bash
pkg-config --libs webkit2gtk-4.1     # GTK3 backend
pkg-config --libs webkitgtk-6.0      # GTK4 backend
```

If the output is empty, your dev package install is broken. Reinstall.

## Threading model on Linux

Swift's `MainActor` executor on Linux is libdispatch's main queue, and
neither `gtk_main()` (GTK3) nor a bare `g_main_loop_run` (GTK4) drains
it. Through v0.10.7 that meant `await MainActor.run { … }` from a
cooperative-pool task — or a method on your own `@MainActor` class —
**hung forever** once the GTK loop was running, with no error and
nothing on stderr (#216).

Both GTK runtimes now watch libdispatch's main-queue handle on the
default `GMainContext` and drain it when it signals, which is the same
integration CoreFoundation performs. So your own `@MainActor` code
works, and so does `DispatchQueue.main.async`. Nothing to opt into.

swift-pwa's own UI work still routes through
[`MainThread.run`](../Sources/SwiftPWACore/MainThread.swift), whose hook
both GTK runtimes point at `g_idle_add` — it is one hop rather than two
and it keeps working in contexts where nothing is draining the main
queue (a headless `agent.expose` catalog dump, a unit test). Either is
correct in your own commands now; prefer `MainThread.run` when the work
must touch GTK.

`Scripts/verify-main-actor.sh` drives a scaffolded app through all four
shapes on a real box; run it after touching the GTK run loop.

### `swift test` occasionally hangs at exit on Linux

The same libdispatch main queue is behind an intermittent flake when you
run the test suite on Linux: every test passes, then the process **fails
to exit**. A swift-testing bundle's async `@main` parks the main thread in
`dispatch_main()` (`swift_task_asyncMainDrainQueue`) after the run
completes, waiting for the wakeup that fires the final `exit()` — and that
wakeup is intermittently lost (a swift-corelibs-libdispatch main-queue
race). It reproduces on Swift 6.0.3 **and** 6.2.0 (so it isn't
toolchain-specific), independent of which tests run and of `--no-parallel`,
and lately runs *hot* — a majority of runs park at exit — so it can't be
waited out with a couple of retries. It always clears on a fresh process.

This is purely a *process-exit* hang — the tests themselves have already
passed. A timeout-and-retry wrapper handled it for a while, but the flake
runs hot enough on the hosted gtk runners that blind retries began failing
otherwise-green jobs (the hang eats `swift test`'s stdout summary, so a
wrapper can't tell "passed then hung" from "hung mid-run"). CI now runs the
Linux test step through [`Scripts/ci-test-linux.sh`](../Scripts/ci-test-linux.sh),
which sidesteps that entirely: it launches the **built tests directly**
(`swift build --build-tests` runs first; 6.4 leaves one runner per target, and
each is run in turn) and has swift-testing write its
**structured event stream to a file** (`--event-stream-output-path`). Two
facts make that robust:

- A failed expectation is written as a `"symbol":"fail"` issue event
  *mid-run*, flushed with the bulk of the stream — so **failures are always
  observed and reported, never masked**.
- Because the hang is *post-run*, the pass signal is the hang itself: once the
  bundle has run tests and gone **quiescent** (no new events for several
  seconds while still alive) with no failure recorded, the run passed and the
  script kills the parked process. (`runEnded`, when it happens to flush
  before the hang, is a fast path to the same verdict.)

swift-testing block-buffers the event stream, so its trailing chunk is often
lost to the exit-hang's kill — which is exactly why the verdict comes from the
mid-run failure events + the quiescence signal, not the trailing `runEnded`. A
test process that instead *crashes* at exit (the other face of the same
swift-corelibs race — no verdict written) is retried; a deterministic crash
recrashes and fails the job.

If you hit the hang locally, build once (`swift build --build-tests`) then
invoke the wrapper (`bash Scripts/ci-test-linux.sh`), or just re-run `swift
test`. The wrapper takes swift-testing filters as arguments — with none it
uses CI's two backend-agnostic targets — so a **backend** suite gets the same
handling: `bash Scripts/ci-test-linux.sh GTKFullscreenStateTests`. That isn't
optional for the GUI-gated GTK suites. They're short enough that the
crash-at-exit lands squarely on the buffered tail, so a plain `swift test`
reports a fully passing run as `exited with unexpected signal code 6` with the
passing lines missing — observed taking three attempts to get a clean verdict
on a GTK3 box. `Scripts/remote-linux.sh test` routes through the wrapper for
this reason. See issue #39 for the full investigation, including the dead ends
(stdout `stdbuf`, `--xunit-output`, `| tee`, SIGCONT-nudging) and the one
documented caveat: a test that hung *mid-run* with no output would be
indistinguishable from the post-run park — the suite has no such test.

## Reporting issues

When filing a Linux issue, include:

```bash
swift --version
lsb_release -a
echo "SWIFT_PWA_GTK4=${SWIFT_PWA_GTK4:-unset}"
# GTK3:
pkg-config --modversion gtk+-3.0 webkit2gtk-4.1 2>/dev/null
# GTK4:
pkg-config --modversion gtk4 webkitgtk-6.0 2>/dev/null
```
