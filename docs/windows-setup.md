# swift-pwa on Windows (Win32 + WebView2)

The Windows backend wraps `WKWebView`'s closest cousin — Microsoft Edge
WebView2 — through a small C++ COM shim, plus Win32 for window
management, clipboard, tray, and balloon notifications. Swift on
Windows handles the rest via `import WinSDK`.

> **Status:** verified end-to-end against `Examples/HelloPWA` on
> Windows 11 ARM64 (Swift 6.3.1, Visual Studio 2026, WebView2 SDK
> 1.0.3912.50, WIL 1.0.260126.7); x64 builds clean on every commit
> via the `windows-2022` CI runner. Window lifecycle, JS↔Swift
> bridge, clipboard, tray, WinRT toast notifications, Per-Monitor V2
> DPI scaling, and the `Ctrl+Alt+J` DevTools shortcut are all in scope.
> MSIX packaging and the opt-in Evergreen Bootstrapper land in the
> CLI bundler. Richer toast XML (action buttons, scheduled toasts)
> waits on a follow-up.

## 1. Toolchain

| Component                              | Install                                                                                         |
|----------------------------------------|-------------------------------------------------------------------------------------------------|
| Swift 6.2+ for Windows (6.1.2 writes files as zeros) | <https://www.swift.org/install/windows/> — or `winget install --id Swift.Toolchain` |
| Visual Studio Build Tools              | "Desktop development with C++" workload — supplies `cl.exe`, MSVC libs, the Windows 10/11 SDK   |
| WebView2 SDK                           | NuGet package `Microsoft.Web.WebView2` (≥ 1.0.2210)                                             |
| Windows Implementation Libraries (WIL) | NuGet package `Microsoft.Windows.ImplementationLibrary` — `<wil/com.h>` is used by the COM shim |
| WebView2 Runtime                       | <https://developer.microsoft.com/microsoft-edge/webview2/> (preinstalled on Windows 11)         |

The Swift installer wires `import WinSDK` to the Visual Studio /
Windows SDK headers; you don't need any extra plumbing for Win32.

## 2. WebView2 SDK + WIL on the build path

`Sources/CWebView2Shim/swiftpwa_webview2.cpp` includes `<WebView2.h>`
and `<wil/com.h>`, and links `WebView2LoaderStatic.lib`:

- `<WebView2.h>` and the static loader come from the
  `Microsoft.Web.WebView2` NuGet package, which ships per-arch
  loaders under `build/native/{x86,x64,arm64}/WebView2LoaderStatic.lib`.
- `<wil/com.h>` comes from `Microsoft.Windows.ImplementationLibrary`
  (header-only).

```powershell
# In your project root, fetch both NuGet packages:
nuget install Microsoft.Web.WebView2 -OutputDirectory packages -ExcludeVersion
nuget install Microsoft.Windows.ImplementationLibrary -OutputDirectory packages -ExcludeVersion
```

Then enter a Visual Studio Developer Shell with the right architecture
*before* building. The default PowerShell session inherits the system
`LIB`, which on a fresh box may point at x86 MSVC libs and produce
confusing link-time errors like
`msvcrt.lib(chkstk.obj): machine type x86 conflicts with arm64`.

```powershell
# x64 host:
& "C:\Program Files\Microsoft Visual Studio\18\Community\Common7\Tools\Launch-VsDevShell.ps1" -Arch amd64 -HostArch amd64

# arm64 host:
& "C:\Program Files\Microsoft Visual Studio\18\Community\Common7\Tools\Launch-VsDevShell.ps1" -Arch arm64 -HostArch arm64
```

(Adjust the path for VS 2022 / a non-Community edition.)

```powershell
# Pick the arch matching your Swift toolchain. PROCESSOR_ARCHITECTURE
# is "AMD64" on x64 and "ARM64" on Windows-on-ARM.
$arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }

swift build -c release `
  -Xcc "-I$pwd\packages\Microsoft.Web.WebView2\build\native\include" `
  -Xcc "-I$pwd\packages\Microsoft.Windows.ImplementationLibrary\include" `
  -Xlinker "/LIBPATH:$pwd\packages\Microsoft.Web.WebView2\build\native\$arch"
```

**Flags, not `$env:INCLUDE` / `$env:LIB`.** Those worked through Swift 6.3.x and
**stop working on 6.4**, where `swiftbuild` became the default build engine and
passes neither to the tasks that need them. Measured on a real box with
controls: a header reachable only through `INCLUDE` is `'WebView2.h' file not
found`, the same header behind `-Xcc -I` compiles; a library reachable only
through `LIB` is `could not open 'WebView2LoaderStatic.lib'`, the same library
behind `-Xlinker /LIBPATH:` links. `link.exe` does not understand `-L` at all,
which is why the linker flag is spelled `/LIBPATH:`. `swift-pwa build --target
windows` does all of this for you — this recipe is for building the repo itself,
or an app with bare `swift build`.

**One Swift `Platforms` version at a time.** The Windows installer leaves older
releases in place, and `swiftbuild` refuses to start when two are present:
`error: platform 'windows' already registered from …\Platforms\<older>`. It
also leaves the *older* toolchain first on `PATH` while pointing `SDKROOT` at
the new one, which pairs an old compiler with a new SDK (`module compiled with
Swift 6.4 cannot be imported by the Swift 6.3.1 compiler`). Uninstall the
release you're not using, and check `swift --version` after installing.

The static loader (`WebView2LoaderStatic.lib`) is what `Package.swift`
asks for — that means apps don't need to ship `WebView2Loader.dll`
alongside the executable. The WebView2 Runtime itself still has to be
installed; `WindowsAppRuntime` checks for it on startup and prints an
install hint if it's missing.

(If you'd rather pull the SDK via vcpkg, `vcpkg install
microsoft-web-webview2:x64-windows` — or `:arm64-windows` — resolves
the same headers and loader. WIL is also available as
`vcpkg install wil`. Make sure the vcpkg-installed `lib/` dir is on
`LIB`.)

### Per-session prerequisites

`Launch-VsDevShell.ps1` is **per PowerShell session** — every fresh
window needs the VS Developer environment loaded again before
`swift build` will resolve the MSVC toolchain. (Reproducing what
`vsdevcmd.bat` does ourselves is fragile, so we leave it to VS.)

**Auto-loading it.** PowerShell's profile (`$PROFILE`) is the .zshrc
analogue and will run on every shell launch, but most VS users *don't*
auto-load `Launch-VsDevShell.ps1` globally and you probably shouldn't
either:

- VsDevShell mutates ~50 env vars. MSVC's `link.exe` jumps to the
  front of `$env:Path`, shadowing GNU `link` and any other tools
  with colliding names.
- It locks the session to one arch (x64 *or* arm64) and one VS
  install — switching means a fresh shell anyway, defeating the
  point.
- It adds 1–3s to every PowerShell startup, including non-dev
  sessions.

The cleaner per-context options:

- **Windows Terminal profile** — add a "VS Dev" profile in *Settings
  → Profiles → Add new* with `commandline` set to:

  ```text
  powershell.exe -NoExit -Command "& 'C:\Program Files\Microsoft Visual Studio\18\Community\Common7\Tools\Launch-VsDevShell.ps1' -Arch amd64 -HostArch amd64"
  ```

  Default profile stays clean; you pick the dev tab when you need it.

- **VS Code workspace terminal** — drop a `.vscode/settings.json` in
  your swift-pwa-using project that overrides
  `terminal.integrated.profiles.windows` and
  `terminal.integrated.defaultProfile.windows`:

  ```json
  {
    "terminal.integrated.profiles.windows": {
      "VS Dev PowerShell": {
        "path": "powershell.exe",
        "args": ["-NoExit", "-Command",
          "& 'C:\\Program Files\\Microsoft Visual Studio\\18\\Community\\Common7\\Tools\\Launch-VsDevShell.ps1' -Arch amd64 -HostArch amd64"]
      }
    },
    "terminal.integrated.defaultProfile.windows": "VS Dev PowerShell"
  }
  ```

  Per-workspace, no global pollution.

- **Project-local script** — save the loader + (optional) NuGet
  exports as `vendor\Set-SwiftPwaEnv.ps1` and dot-source it (`. .\vendor\Set-SwiftPwaEnv.ps1`)
  whenever you open a fresh shell on the project. Lowest blast
  radius, slight per-session friction.

If you do go the `$PROFILE` route anyway, gate it on the working
directory so non-dev sessions stay clean:

```powershell
# In $PROFILE
if ((Get-Location).Path -like "*\swift-pwa*") {
    & "C:\Program Files\Microsoft Visual Studio\18\Community\Common7\Tools\Launch-VsDevShell.ps1" -Arch amd64 -HostArch amd64
}
```

The WebView2 + WIL `INCLUDE` / `LIB` exports were also a per-session
chore in v0.2; in v0.3 the bundler auto-detects the swift-pwa repo's
`packages/` folder and prepends the matching directories to
`INCLUDE` / `LIB` before launching `swift build`. Walk order, from
the project being bundled:

  1. `<projectRoot>/packages/...` — running inside the swift-pwa repo
  2. `<projectRoot>/../packages/...` — running from a sibling
     directory like `Examples/HelloPWA`
  3. `<projectRoot>/../../packages/...`
  4. `<projectRoot>/.build/checkouts/swift-pwa/packages/...` — when
     swift-pwa is pulled as a git dependency

If any of those resolves, you'll see:

```text
swift-pwa: using the swift-pwa NuGet packages
  WebView2: …\Microsoft.Web.WebView2\build\native\include
  WIL:      …\Microsoft.Windows.ImplementationLibrary\include
  Loader:   …\Microsoft.Web.WebView2\build\native\x64
```

If you're invoking `swift build` directly (e.g. plain `swift build -c
release` outside the bundler), the auto-detect doesn't run and you
still need to pass the paths yourself:

```powershell
# Reuse the swift-pwa repo's NuGet packages from any sibling project:
$arch     = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
$swiftpwa = "C:\path\to\swift-pwa"  # absolute path to the swift-pwa checkout

swift build -c release `
  -Xcc "-I$swiftpwa\packages\Microsoft.Web.WebView2\build\native\include" `
  -Xcc "-I$swiftpwa\packages\Microsoft.Windows.ImplementationLibrary\include" `
  -Xlinker "/LIBPATH:$swiftpwa\packages\Microsoft.Web.WebView2\build\native\$arch"
```

Symptoms of forgetting:

| Missing                    | Failure mode                                                                                                                                                          |
|----------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `Launch-VsDevShell.ps1`    | `lld-link: error: could not open 'msvcrt.lib'` — even at the manifest-compile stage.                                                                                  |
| `-Xcc -I` (WebView2 / WIL) | `CWebView2Shim`: `'WebView2.h' file not found` or `'wil/com.h' file not found`. Plain `swift build` only — the bundler passes these for you.                          |
| `-Xlinker /LIBPATH:`       | `lld-link: error: could not open 'WebView2LoaderStatic.lib'`. Plain `swift build` only — same.                                                                        |
| stdlib junction            | `error: unable to load standard library for target 'x86_64-unknown-windows-msvc'`. See [One-time stdlib junction](#one-time-stdlib-junction-swift-asserts-installer). |

### One-time stdlib junction (Swift `+Asserts` installer)

The official Swift Windows installer ships two toolchain trees:
`Toolchains\6.x.y+Asserts` (the default on PATH) and `Platforms\6.x.y\Windows.platform\Developer\SDKs\Windows.sdk`.  
The `+Asserts` tree intentionally omits a `lib\swift\windows` directory — it
expects `swiftc` to resolve the stdlib via `SDKROOT`. However, SwiftPM's
manifest compiler (`swift package`) invokes `swiftc` directly without that
variable, so on a fresh install you get:

```
<unknown>:0: error: unable to load standard library for target 'x86_64-unknown-windows-msvc'
error: 'swift-pwa': Invalid manifest
```

The fix is a one-time directory junction that makes the Platform SDK's stdlib
visible where the toolchain expects it:

```powershell
# Run once after installing Swift (adjust the version number if needed):
$base = "$env:LOCALAPPDATA\Programs\Swift"
New-Item -ItemType Junction `
    -Path  "$base\Toolchains\6.3.1+Asserts\usr\lib\swift\windows" `
    -Target "$base\Platforms\6.3.1\Windows.platform\Developer\SDKs\Windows.sdk\usr\lib\swift\windows"
```

The junction survives reboots and only needs to be recreated if you reinstall
or upgrade Swift. Verify it worked:

```powershell
Test-Path "$env:LOCALAPPDATA\Programs\Swift\Toolchains\6.3.1+Asserts\usr\lib\swift\windows\x86_64\swiftCore.lib"
# → True
```

### Windows on ARM

The backend is architecture-clean — no inline asm, no x86 intrinsics,
the C++ shim is just COM + Win32 + header-only WRL/WIL — so it builds
for `aarch64-pc-windows-msvc` the same way it does for x64.

| Host           | Swift toolchain                           | WebView2 lib path                               |
|----------------|-------------------------------------------|-------------------------------------------------|
| Windows x64    | `swift-6.x.y-RELEASE-windows10.exe`       | `build/native/x64/WebView2LoaderStatic.lib`     |
| Windows on ARM | `swift-6.x.y-RELEASE-windows10-arm64.exe` | `build/native/arm64/WebView2LoaderStatic.lib`   |

Caveats specific to ARM:

- **Build natively on the ARM box.** Swift-for-Windows's cross-compile
  story (x64 host → arm64 target, or vice versa) is still rough at the
  SDK-layout layer. Running `swift build` on an ARM64 install of
  Windows is the path that "just works" today.
- **The portable bundle is host-arch.** `swift run swift-pwa build
  --target windows` produces a folder containing whatever
  `swift build -c release` emitted on the calling machine — Swift's
  cross-compile is still rough enough that we don't try to drive it
  from the bundler. To ship both architectures, build twice on the
  matching hosts (or via two CI runners) and label the output
  folders `MyApp-arm64/` and `MyApp-x64/`. For MSIX, `--arch arm64`
  / `--arch x64` controls the `<Identity ProcessorArchitecture>`
  attribute the OS validates against — the value must match the
  EXE's actual architecture (i.e. the host's Swift toolchain), or
  `Add-AppxPackage` rejects the install with "doesn't match this
  device".
- **WebView2 Runtime is preinstalled** on Windows 11 ARM and on
  Windows 10 ARM since the 21H2 update. Older ARM boxes (the
  original Surface Pro X on 1809/1903) are the only realistic
  install-prompt scenario; the runtime detection in
  `WindowsAppRuntime` covers it.

## 3. Build & run

Easiest on x64 is the prebuilt CLI from the latest GitHub release. It is a
zip, not a bare `.exe`: the Swift runtime DLLs travel beside `swift-pwa.exe`,
and Windows loads them from the exe's own folder before `PATH`, so the CLI runs
whatever Swift the box has installed, or none. Keep the folder together.

```powershell
Invoke-WebRequest `
    -Uri https://github.com/tophatch/swift-pwa/releases/latest/download/swift-pwa-windows-x86_64.zip `
    -OutFile $env:TEMP\swift-pwa-cli.zip
Expand-Archive $env:TEMP\swift-pwa-cli.zip -DestinationPath $env:USERPROFILE\swift-pwa-cli -Force
# Put $env:USERPROFILE\swift-pwa-cli on $env:Path.

swift-pwa init MyApp
cd MyApp
swift-pwa build --target windows                       # → build\MyApp\MyApp.exe (+ web/, pwa.json)
```

To update the CLI later, re-run both lines above with the new release.
(`swift-pwa self-update` is macOS / Linux only — Windows can't replace a
running `.exe`, so it just prints these manual steps.)

**Through v0.11.2 the Windows asset was a bare `.exe`,** which loads the Swift
runtime from `PATH`. Built with 6.3.1, it exited `0xC0000139`
(`STATUS_ENTRYPOINT_NOT_FOUND`) without printing anything on a box whose only
runtime was 6.4 (#261). The `.exe` is still published beside the zip for older
scripts that name it, and works only where a matching runtime is on `PATH`.

**On arm64, build the CLI rather than using the x64 zip.** It would run under
emulation, but the CLI decides the WebView2 loader and ONNX Runtime
architecture from its *own* build, so an x64 CLI picks x64 libraries for the
native arm64 toolchain and the link fails. GitHub's arm64 runners can't host a
usable Swift toolchain yet, so there's no published arm64 asset; on the box,
`swift build -c release --product swift-pwa` in a checkout of the release tag,
then `Scripts\package-windows-cli.ps1 -Exe .build\release\swift-pwa.exe -Out
swift-pwa-windows-arm64.zip -Verify` makes the same self-contained zip.

Or build the CLI from a swift-pwa checkout (useful when you're
hacking on the bundler itself — same dance as the iOS / macOS docs):

```powershell
swift build                                            # debug
swift build -c release                                 # ship build
swift run swift-pwa init MyApp                         # scaffold a project
swift run swift-pwa build --target windows             # → build\MyApp\MyApp.exe (+ web/, pwa.json)
```

The bundler produces a portable folder. Drop it on any Windows 10 21H2+
or Windows 11 box that has the WebView2 Runtime, and double-click
`MyApp.exe`.

The bundled EXE is flipped to the **WINDOWS** subsystem (via `editbin
/SUBSYSTEM:WINDOWS`) so it launches as a GUI app with no stray console
window — SwiftPM otherwise links it as a console app, which makes Explorer
open a terminal alongside the window. `editbin` ships with the MSVC toolset
and is on PATH inside a VS Developer shell; if it's missing the build still
succeeds but warns, and the EXE keeps its console. (A consequence: `print` /
stderr don't appear when the app is launched from Explorer — use `swift run`
during development to see logs.)

### Live reload

`swift-pwa dev` works on Windows (it used to be macOS / Linux only). Run it
from your project root:

```powershell
swift-pwa dev                              # serves web/ with live reload, launches the app
swift-pwa dev --server http://localhost:5173   # or point at your own bundler's dev server
```

It serves your `web/` directory over a loopback port, injects a live-reload
client, and refreshes the WebView2 window whenever you save a file — no JS
framework or external server needed. Run it inside a VS Developer shell so the
`swift run` it launches finds the MSVC toolchain (same requirement as
`swift build`). The loopback server is a small Winsock listener; a fixed
`--port` (default 4321) keeps a stable dev origin so per-origin web storage
(OPFS / localStorage / IndexedDB) persists across launches.

For an MSIX/Appx package instead of a portable folder:

```powershell
swift run swift-pwa build --target windows --package-format msix
swift run swift-pwa build --target windows --package-format msix --arch arm64
swift run swift-pwa build --target windows --package-format msix --sign <thumbprint-or-pfx>
```

The bundler stages the EXE, web bundle, a generated `AppxManifest.xml`,
and a `Square150x150Logo.png` (taken from `pwa.json`'s `icon` if
provided, otherwise a 1×1 placeholder — the build prints a one-line
icon summary either way). With `dark` art (`"icon": { "light", "dark" }`)
it also stages taskbar logos per taskbar theme — the dark art for a dark
taskbar, the light art for a light one — and indexes them into
`resources.pri` with `makepri.exe`; see [app-icons.md](app-icons.md). Then
it drives `makeappx.exe pack`
and — if `--sign` is supplied — `signtool.exe sign`. Both binaries
ship with the Windows SDK; no extra install needed once you've launched
the VS Developer Shell. `--arch` is one of `x64` (default), `x86`, or
`arm64`; it sets `<Identity ProcessorArchitecture>` and must match the
host Swift toolchain's architecture (we don't cross-compile). The
signed MSIX installs on any Windows 10 1809+ box; an unsigned MSIX is
sideloadable on developer-mode boxes only.

To embed the WebView2 Evergreen Bootstrapper (~1.7 MB) in either the
portable bundle or the MSIX so the app can self-install the runtime:

```powershell
swift run swift-pwa build --target windows --bootstrap-webview2
```

`WindowsAppRuntime` detects a missing runtime at startup, finds
`MicrosoftEdgeWebview2Setup.exe` next to the EXE, and prompts the user
via a MessageBox before `ShellExecuteEx`-ing it with elevation.

### What travels in the bundle

The portable folder is self-contained: it runs on a machine with no Swift
toolchain. Three things make that true:

- **The Swift runtime travels beside the `.exe`.** A Swift executable on
  Windows loads `swiftCore.dll`, `Foundation.dll` and the rest at launch, and
  `--static-swift-stdlib` is silently ignored on Windows. So the bundler walks
  the exe's DLL imports and copies every one it finds in the toolchain's
  runtime folder (which also carries the matching VC++ runtime); Windows looks
  in the exe's own folder before `PATH`. Until 0.11.3 it didn't, and a bundle
  only started where a Swift toolchain was on `PATH`; elsewhere it stopped at
  "FoundationNetworking.dll was not found". The folder is larger for it, by
  the size of the runtime.
- **`bridge.js` is compiled into the binary** rather than shipped as a SwiftPM
  resource bundle.
- **Resource bundles are staged next to the `.exe`**, which is where
  `Bundle.module` looks on Windows. Until 0.9.10 neither this nor `bridge.js`
  happened, so a bundle read its runtime out of the build machine's `.build/`
  directory and crashed on launch on any other box.

**There is no single-file build.** The loader can't take a DLL from inside an
exe, so one file can't carry the Swift runtime, and an exe without it starts
only where Swift is installed. To hand an app to someone, ship the folder
(zipped) or an MSIX, which packages the same folder.

The portable auto-updater replaces only the `.exe`, so an update must be
built with the same Swift toolchain as the version it replaces — see
[auto-updates.md](auto-updates.md#windows-portable--msix).

`Scripts/bundle-smoke-windows.ps1` (and CI's `bundle-smoke-windows` job) checks
this: it bundles a fresh `init` app, moves the bundle away from the build,
and launches it with only Windows on `PATH`. With `-Drive` it also builds a
debug bundle, launches it with a window and drives the page (`typeof
__SWIFT_PWA__`, an awaited promise), which needs an interactive desktop: CI's
hosted runner has one, an SSH session doesn't (see
[app-driver.md](app-driver.md)).

**A bundled app takes its name from the `.exe`'s version resource; a bare
binary doesn't have one.** There is no `Info.plist` here, so `swift-pwa build
--target windows` writes `pwa.json`'s `name` and `version` into the exe's
`VS_VERSIONINFO` (`ProductName`, `FileDescription`, `ProductVersion`) and the
runtime reads `ProductName` back, so `app.documentsDir` is `Documents\Example
Reader` rather than `Documents\ExampleReader` (#263). A `swift build` binary run outside `swift-pwa dev` /
`drive` has no resource and answers its executable name. `app.dataDir` and the
WebView2 profile stay scoped by executable name either way, as they always were.
`Scripts\verify-app-identity.ps1` measures the bare and folder cases against a
fresh scaffold.
See [javascript-api.md](javascript-api.md#what-an-app-is-called-when-theres-no-bundle).

### Vendoring a native library (`windows.native_library_dirs`)

If your app links a native library Windows doesn't ship — a SQLite build of
your own, say — name the directory holding its headers and the directory
holding its import library and DLL:

```json
"windows": {
  "native_include_dirs": ["Vendor/sqlite/include"],
  "native_library_dirs": ["Vendor/sqlite/windows-x64"]
}
```

`native_include_dirs` goes on the header search path of every C compile and
clang-module build in your package (`-Xcc -I<dir>` — the same way swift-pwa
passes the WebView2 and WIL headers), which is what lets a C shim's
`#include <sqlite3.h>` resolve. It is the half the build reaches first: without
it the compile fails with `'sqlite3.h' file not found` and the link step below
never happens. Nothing is staged from it — a header is a build-time input.

Each library directory goes on the link step's search path (`-Xlinker /LIBPATH:<dir>`
— `link.exe` does not understand `-L`), and every `.dll` in it is copied next
to the `.exe`, which is where Windows' loader looks first. Both halves are
needed: a bundle that links here and ships without the DLL dies at launch on
the user's machine with a missing-DLL dialog that names no fix.

Paths are relative to the project root (the directory holding `pwa.json`); an
absolute path is used as given. A directory that isn't there fails the build,
naming the entry, rather than reaching the linker as
`could not open 'sqlite3.lib'`. Everything in the directory is staged, not just
what the `.exe`'s import table names — a DLL the app `LoadLibrary`s is in
neither list.

The alternative is a `-L` in your `Package.swift`'s `unsafeFlags`, which
poisons dependency resolution for anything that depends on your package; a
global `LIB` no longer reaches the link step, and a global `INCLUDE` no longer
reaches the compile, under Swift 6.4's `swiftbuild` engine. Linux and Android
have the same keys (Android's with an
`<abi>` placeholder — see [docs/android-setup.md](android-setup.md)); on Apple,
use a `.binaryTarget` xcframework instead.

## 4. Optional — On-device AI (llama.cpp)

The portable on-device AI backend (`SwiftPWALlama` / `LlamaBackend`) runs a
GGUF model locally. It's the same backend and the same `pwa.json` flag on every
platform; what differs by architecture is the compute path:

|Host arch|Compute|Notes|
|---|---|---|
|**x64**|**Vulkan GPU** (CPU fallback)|One build covers NVIDIA + AMD + Intel via the driver's Vulkan ICD.|
|**arm64** (Snapdragon X Copilot+)|**CPU**|Runs on the CPU. Small models (0.5–3B) are comfortable on Snapdragon X. (A GPU path exists but is experimental — see below.)|

On **arm64** this is also the *unpackaged, any-GGUF, no-token* fallback to
[Phi Silica](#5-on-device-ai-phi-silica), whose generation needs an MSIX package
**and** a Microsoft LAF token — llama needs neither. See
[docs/ai-plugin.md](ai-plugin.md#available-backend-llamacpp) for the API.

> **Experimental — arm64 Adreno GPU.** The Snapdragon Adreno *is* a Vulkan 1.3
> device, and the arm64 Vulkan build path works end to end (the LunarG **warm**
> Windows-ARM SDK provides `glslc` + an arm64 `vulkan-1.lib`; ggml-vulkan compiles
> with `clang-cl`; the loader finds the Adreno ICD). **But the Adreno X1's Vulkan
> *compute* currently returns incorrect output** — verified directly: the same
> model + binary is coherent on the CPU and garbage the moment the Adreno is used,
> and it's immune to every ggml-vulkan correctness flag. This is upstream
> (Qualcomm Vulkan driver / ggml shader) immaturity, not swift-pwa. So arm64 ships
> **CPU-only**, and the GPU build is gated behind an opt-in for re-testing as the
> stack matures: build the lib with `LLAMA_WIN_ARM64_VULKAN=1 pwsh
> Scripts/build-llama-windows.ps1 -Arch arm64`, and set the same `LLAMA_WIN_ARM64_VULKAN`
> when building your app so `vulkan-1` links. Do **not** ship it — output is wrong.

Enable it per app in `pwa.json`:

```json
{
  "ai": { "local_llama": true }
}
```

Then build as usual from your VS Developer PowerShell —
`swift-pwa build --target windows` sees the flag, downloads the prebuilt
`llama.lib` (checksum-verified, cached under
`%LOCALAPPDATA%\swift-pwa\llama-windows\`), prepends its directory to `LIB`, and
links it:

```powershell
swift run swift-pwa build --target windows
```

**Build-time prerequisite (x64 only):** the [Vulkan SDK](https://vulkan.lunarg.com/sdk/home#windows),
so the link step resolves `vulkan-1.lib` (the loader import library). Install it
(the winget package id is `KhronosGroup.VulkanSDK`) — it sets `VULKAN_SDK`
machine-wide, and `swift-pwa build` reads `VULKAN_SDK` to add the SDK's `Lib` to
the linker search path automatically (alongside the downloaded `llama.lib`). A
bare GPU driver's `vulkan-1.dll` alone is **not** enough at link time. On
**arm64** the lib is CPU-only, so **no Vulkan SDK is needed** — the build links
`llama.lib` alone.

**Runtime prerequisite (x64):** the end user's machine needs a **Vulkan 1.2+
driver / ICD** for GPU acceleration (the GPU vendor's standard Windows driver
provides both the ICD and `vulkan-1.dll` in `System32`). With no usable ICD the
model still runs on the CPU. On **arm64** inference is on the CPU, so there's no
runtime GPU prerequisite.

Building the lib yourself (when hacking on swift-pwa, or to produce the release
artifact) uses [`Scripts/build-llama-windows.ps1`](../Scripts/build-llama-windows.ps1),
which needs MSVC (`cl.exe` / `lib.exe` on PATH — run from a VS Developer
PowerShell). For **x64** it also needs the **Vulkan SDK** (for `glslc` +
SPIRV-Headers). For **arm64** pass `-Arch arm64` and run from an **arm64**
developer shell (no Vulkan SDK) — but note ggml's CPU backend **refuses MSVC on
ARM** (`"MSVC is not supported for ARM, use clang"`), so the script drives the
arm64 compile with **`clang-cl`** instead of `cl`. It auto-finds one: on PATH,
else the **Swift toolchain's** (the same `usr\bin` as `swift.exe` — so a box with
Swift installed already has it), else a standard LLVM install. Run the script,
then point the build at the result with
`$env:SWIFT_PWA_LLAMA_WINDOWS_LIB_DIR='…\Vendor\llama-windows'`.

### On-device segmentation (`ai.vision.*`, ONNX Runtime)

Promptable image segmentation (`MobileSAMBackend`, SAM-family) runs on Windows
x64 and arm64 via Microsoft's prebuilt **CPU** ONNX Runtime. Opt in exactly like
llama:

```json
{
  "ai": { "local_onnx_runtime": true }
}
```

`swift-pwa build --target windows` then downloads the checksum-pinned
`onnxruntime.lib` + `onnxruntime.dll` for the host's architecture (cached under
`%LOCALAPPDATA%\swift-pwa\onnxruntime-windows\`), puts the lib dir on `LIB` for
the link step, and **stages `onnxruntime.dll` next to the built `.exe`** so it
loads at launch. No SDK is needed (image decode uses a vendored stb_image, not
any Windows imaging API). See [docs/ai-plugin.md](ai-plugin.md) and the
[segmentation proposal](proposals/segmentation-plugin.md) for the API.

Building/publishing the vendored libs yourself uses
[`Scripts/vendor-onnxruntime-windows.sh`](../Scripts/vendor-onnxruntime-windows.sh)
(`ARCH=arm64` for the arm64 pair; then
`$env:SWIFT_PWA_ONNXRUNTIME_WINDOWS_LIB_DIR='…\Vendor\onnxruntime-desktop\windows-x86_64'`,
or `windows-arm64`).

#### GPU acceleration (`ai.onnx_gpu`, DirectML)

To run segmentation on the **GPU**, add the sibling flag (it implies
`ai.local_onnx_runtime`):

```json
{
  "ai": { "local_onnx_runtime": true, "onnx_gpu": true }
}
```

Windows uses **DirectML**, which is genuinely **cross-vendor** — any Direct3D
12 GPU (NVIDIA, AMD, Intel) — and **in-box on Windows 10+**, so there's no
external runtime to install (unlike Linux CUDA). `swift-pwa build --target
windows` vendors the checksum-pinned DirectML ONNX Runtime and stages
`onnxruntime.dll` (the DirectML build, which keeps the CPU EP for fallback),
`onnxruntime_providers_shared.dll`, and `DirectML.dll` next to the `.exe`.
At runtime the DirectML EP is tried first with a
**transparent CPU fallback** if no usable GPU is present; `ai.vision.info`
reports the active `provider` (`"directml"` or `"cpu"`).

> The DirectML build is NuGet-only and its latest version (ORT 1.24.4) lags the
> CPU build (1.29.0), so it links against its own pinned header set — an
> internal detail that doesn't affect the `pwa.json` opt-in. See
> [docs/proposals/onnx-gpu-execution-providers.md](proposals/onnx-gpu-execution-providers.md).

**DirectML is x64-only here.** Its pinned build has no arm64 pair, so on an
arm64 host `ai.onnx_gpu` fails the build with a message saying so rather than at
the linker. Microsoft's `Microsoft.ML.OnnxRuntime.DirectML` NuGet package does
carry `runtimes\win-arm64\native`; point
`SWIFT_PWA_ONNXRUNTIME_WINDOWS_DIRECTML_LIB_DIR` at that plus `DirectML.dll` to
try it, unmeasured.

Vendoring the GPU libs yourself uses
[`Scripts/vendor-onnxruntime-windows-directml.sh`](../Scripts/vendor-onnxruntime-windows-directml.sh)
(then `$env:SWIFT_PWA_ONNXRUNTIME_WINDOWS_DIRECTML_LIB_DIR='…\Vendor\onnxruntime-desktop-gpu\windows-x86_64'`).

## 5. On-device AI: Phi Silica

The `ai.*` plugin's Windows platform built-in is **Phi Silica**, via the
[Windows AI APIs](https://learn.microsoft.com/windows/ai/apis/phi-silica)
(`LanguageModel`) in the **Windows App SDK** — the counterpart to Apple
Foundation Models / Android Gemini Nano. See
[docs/ai-plugin.md](ai-plugin.md#available-backend-windows-phi-silica) for the
cross-platform contract; this section is the Windows build + deployment
specifics.

Turn it on in `pwa.json` and wire the backend:

```json
{ "ai": { "phi_silica": true } }
```

```swift
import SwiftPWAPhiSilica

runtime.run { ctx in
    #if os(Windows)
        ctx.use(AIPlugin(PhiSilicaBackend(unlockToken: myLAFToken)))
    #endif
}
```

`swift-pwa build --target windows` sets `SWIFT_PWA_PHI_SILICA=1` (pulling in the
`SwiftPWAPhiSilica` target + the `CPhiSilica` C++/WinRT shim) and the MSIX
manifest generator declares the `systemAIModels` restricted capability.

**Build prerequisites** (in addition to §2's WebView2/WIL): the **Windows App
SDK** NuGet (`Microsoft.WindowsAppSDK`) must be on the build path. The AI APIs
ship as `.winmd` metadata, so the C++/WinRT projection headers
(`winrt/Microsoft.Windows.AI.Text.h`, …) are generated with `cppwinrt.exe`
against the SDK's `metadata\*.winmd` (`-input <AI metadata> -input <Foundation
metadata> -input sdk`). Put the generated projection dir + the Foundation +
Runtime `include` dirs on `INCLUDE`, and the Foundation
`lib\native\<arch>` (for `Microsoft.WindowsAppRuntime.Bootstrap.lib`) on `LIB`.
The shim bootstraps the runtime via `MddBootstrapInitialize2` using the SDK's
own `WindowsAppSDK-VersionInfo.h` constants. Verified building on **arm64**
(Snapdragon X Copilot+).

**Two hard runtime requirements — both Windows-platform policy, not swift-pwa:**

1. **MSIX package identity.** The Windows AI APIs refuse to run from an
   *unpackaged* exe — `GetReadyState()` returns `CapabilityMissing` and
   generation throws `E_ACCESSDENIED`. swift-pwa's default portable exe
   therefore **cannot** reach Phi Silica; ship it from a
   **`build --target windows --package-format msix`** build (which declares the
   `systemAIModels` capability and the `Microsoft.WindowsAppRuntime` framework
   dependency). With identity in place, `ai.info` reports `available: true` /
   `Ready` on a Copilot+ NPU.
2. **A Limited Access Feature unlock token.** `com.microsoft.windows.ai.languagemodel`
   is a LAF: generation needs a Microsoft-issued token tied to your app's
   package family name (request via the LAF Access Token Request Form linked
   from the Phi Silica docs). Pass it as `PhiSilicaBackend(unlockToken:)` — the
   backend calls `LimitedAccessFeatures.TryUnlockFeature` (the attestation
   string is auto-built from the running package's identity). Without the token,
   the model is `Ready` but `generate` throws *"Limited Access Feature is not
   available"*.

**Hardware.** Phi Silica runs on Copilot+ PC NPUs (best; model pre-installed)
and NVIDIA RTX 30-series+ GPUs (model downloaded on demand via
`ai.ensureModel`); AMD GPU support is "coming soon" upstream. A device that
can't run it reports `available: false` and the app falls back to its own tier.

## 6. Architecture sketch

```
+-----------------------------+        +---------------------------+
| WindowsAppRuntime           |        | CWebView2Shim (C++)       |
|  - SetProcessDpiAwareness   |        |  - CreateCoreWebView2Env  |
|  - SetCurrent..AppUserModel |        |  - CreateController       |
|  - swiftpwa_toast_init(..)  |        |  - WebMessageReceived     |
|  - OleInitialize            |  --->  |  - ExecuteScript          |
|  - install MainThread hook  |        |  - WebResourceRequested   |
|  - GetMessageW / Dispatch   |        |  - swiftpwa_toast_send    |
+-------------+---------------+        |    (C++/WinRT, ToastMgr)  |
              |                        +---------------------------+
              v
+-----------------------------+
| Win32Window                 |  + SystemClipboard (Win32 CB API)
|  - CreateWindowExW          |  + SystemTray (Shell_NotifyIconW)
|  - WM_SIZE → fitTo(client)  |  + SystemNotifications (WinRT toast,
|  - WM_DPICHANGED → resize   |    Shell_NotifyIcon balloon fallback)
|  - DIP ↔ physical px        |
|  - WebView2Adapter          |
+-----------------------------+
```

A few load-bearing details:

- **MainThread hook is a hidden message-only window.** Same reason
  Linux's hook routes through `g_idle_add`: Swift's MainActor
  executor is backed by libdispatch's main queue, which `GetMessageW`
  doesn't pump. `MainThread.run` posts `WM_APP+1` carrying a heap-boxed
  closure to the dispatcher window; its WndProc unboxes and fires.
- **The pump waits on libdispatch's main queue as well as on messages.**
  That hook covers swift-pwa's own UI work; it never covered *your*
  `@MainActor` code, which through v0.10.7 was enqueued onto the main
  queue and never ran — a bridge command that touched a `@MainActor`
  class simply never returned, with no error and nothing on stderr
  (#216). The loop is now `MsgWaitForMultipleObjectsEx` over
  libdispatch's main-queue handle plus `QS_ALLINPUT`, draining the queue
  when the handle signals, which is the same integration CoreFoundation
  performs on Windows. Your own `@MainActor` code works, and so does
  `DispatchQueue.main.async`. A modal loop you enter yourself (a Win32
  dialog's own pump) still won't drain it.
  `Scripts/verify-windows-main-actor.ps1` checks this end to end; run it
  after touching the message pump.
- **`pwa://`-style content uses a virtual host, not a custom scheme.**
  WebView2 enforces same-origin checks on custom schemes that would
  break ESM imports and `fetch`, so bundled content lives on
  `https://swift-pwa.local/` and the window navigates there.
- **Everything on that origin is served by `WebResourceRequested`
  interception — *not* `SetVirtualHostNameToFolderMapping`.** The folder
  mapping is the obvious tool and we used it until it was measured: a host
  that has a mapping answers requests **before** `WebResourceRequested` is
  raised, so an interception handler on that origin never sees a single
  request. Using both means the mapping silently wins. Since the mapping
  maps a whole *host* and can't cover a same-origin subpath, that left
  every `ctx.serveDirectory(_:at:)` mount unreachable (see the entry in
  §Known limitations). The bundle, served-directory mounts and the
  SPA-history fallback now all resolve through the same shared router the
  other four backends use, range-aware.
- **Notifications go through `Windows.UI.Notifications.ToastNotificationManager`.**
  The C++/WinRT shim (`swiftpwa_toast.cpp`) constructs a
  `ToastGeneric` XML payload and `Show()`s it through a notifier
  bound to the process's AUMID. We didn't take a `swift-winrt`
  dependency for this — the WinRT surface area is one notifier, one
  XML payload, one event, so a flat C ABI over the same handful of
  WinRT calls is the simpler path (same rationale as keeping
  WebView2's COM behind `swiftpwa_webview2.cpp`). When the WinRT
  path fails (Server Core without the Desktop Experience, missing
  AUMID, etc.) `SystemNotifications` falls back to a
  `Shell_NotifyIconW` balloon tip so something still shows.
- **Tray uses `Shell_NotifyIconW`, not the StatusNotifierItem spec.**
  Windows has no SNI; Microsoft has not migrated the notification
  area to a modern API. Right-click pops a `TrackPopupMenu`; left-click
  emits `TrayEvent.click` only when no menu is currently set, mirroring
  the macOS `NSStatusItem` behavior.

## Keyboard shortcuts

| Shortcut       | Action                                        |
|----------------|-----------------------------------------------|
| `Ctrl+Q`       | Quit (matches the Linux GTK binding).         |
| `Ctrl+Alt+J`   | Open WebView2 DevTools in a separate window.  |

The DevTools binding is cross-platform: `Cmd+Opt+J` on macOS via
WKWebView's `_showInspector:` SPI and `Ctrl+Alt+J` on Linux via
`webkit_web_inspector_show`.

## Pinch zoom follows the viewport tag

A page whose viewport tag rules zoom out — `user-scalable=no`, or a
`maximum-scale` of 1 or less — isn't pinch-zoomed, by touch or touchpad, as on
iOS, macOS and Android. WebView2 ignores the tag itself, like desktop Chromium,
so swift-pwa injects a short script that reads it once the document is parsed
and, only when it rules zoom out, adds `touch-action: pan-x pan-y` to the root
(as a constructed stylesheet, not in the page's DOM) and cancels Ctrl-`wheel`,
which is how Chromium delivers a touchpad pinch. A page with no such tag is
untouched.

The pinch's events still reach the page — two-finger `touchmove`, and
Ctrl-`wheel` for a touchpad — so a page that gives a pinch its own meaning
handles it as anywhere else. That is why this isn't WebView2's
`IsPinchZoomEnabled`: measured, the setting stops a page's zoom only if it's
set before the page loads, and the page then receives none of the pinch's
events. The tag is read once per document; a page that rewrites its viewport
tag later keeps the first decision. Ctrl-`+` / Ctrl-`-` zoom isn't affected.
`Scripts/verify-windows-pinch-zoom.ps1` checks it, with a `-Released` control.

## Location (`geo.*`)

`Windows.Devices.Geolocation` is **built-in WinRT**, so unlike the Phi Silica
tier it needs no NuGet package, no Windows App SDK bootstrapper and nothing to
provision — the shim rides the `WindowsApp.lib` the WebView2 target already
links.

Access is governed by **Settings → Privacy & security → Location**. An
unpackaged Win32 app doesn't get its own entry there; it's covered by the
*desktop apps* toggle, so a refusal usually means location is off for desktop
apps generally rather than for your app specifically. `E_GEO_DENIED` says so
rather than just "denied", because otherwise you go looking for a per-app switch
that doesn't exist.

Verified on Windows 11 x64: `geo.current` returns a 115 m fix. Note that driving
an app over SSH needs the `schtasks /it` launch described in
[app-driver.md](app-driver.md) — a WebView2 controller can't be created in
Session 0 — plus `SWIFT_PWA_WEB_ROOT` when running the bare SwiftPM binary
rather than a bundle.

## Links out of the app

A main-frame navigation that leaves the app's own origin is cancelled and
handed to the shell (`ShellExecuteW`) rather than loading in place — which is
what strands an app whose window has no address bar and no back button. The
rule is the shared `ctx.externalURLs` policy, seeded from `pwa.json`'s
`external_urls`; see [the JS API](javascript-api.md#systemopenurl--hand-a-url-to-the-operating-system).

WebView2 makes this easier than the other backends: `NavigationStarting` is
**top-level only** (subframe navigations are raised separately on
`FrameNavigationStarting`, which the shim deliberately doesn't subscribe to),
so an embedded iframe keeps working without any heuristics. `NewWindowRequested`
covers `target="_blank"` / `window.open`.

`alert()`, `confirm()` and `prompt()` need nothing from the runtime: WebView2
shows its own script dialogs unless an app turns them off
(`AreDefaultScriptDialogsEnabled`), and swift-pwa doesn't. Measured on an x64
box — `alert()` blocks the page until it is dismissed.

## Deep links into the app (`url_schemes`)

The other direction: declare the schemes your app handles with the top-level
`url_schemes` key and a `myapp://…` link routes to the app, arriving on the
`app.openURL` JS channel (see
[the JS API](javascript-api.md#appopenurl--inbound-deep-links)).

```json
"url_schemes": ["myapp"]
```

Windows delivers the URL as the process's **command-line argument**, the same
convention a file association uses, and the runtime forwards it. How the
registration gets written depends on the package format:

- **MSIX** (`--package-format msix`): a `windows.protocol` extension
  (`<uap:Protocol Name="myapp"/>`) in the generated `AppxManifest.xml`. The OS
  registers it when the package installs.
- **Portable `.exe`**: there is no installer, so the bundler writes
  `register-url-schemes.cmd` and `unregister-url-schemes.cmd` next to the exe.
  Run the first once — it writes per-user (`HKCU\Software\Classes`) entries
  pointing at the exe *at its current location*, so move the folder and you
  re-run it. This is the same opt-in shape as `register-file-types.cmd`, kept
  as a separate pair of files because handling a file type and handling a URL
  scheme are separate decisions.

> **An OAuth sign-in doesn't need any of this.** `auth.authorize` defaults to a
> loopback redirect on Windows (`http://127.0.0.1:<port>/callback`) precisely
> because a portable `.exe` would otherwise need the user to run
> `register-url-schemes.cmd` *before* they could finish signing in for the first
> time — at a moment the app has no way to explain. See [docs/auth.md](auth.md).

A protocol class differs from a file class in one detail worth knowing if you
write the registry by hand: the key *is* the scheme, and it carries an **empty
`URL Protocol` value** whose mere presence is what marks the class as a URL
handler.

Try it with `start myapp://hello`.

## Driving a Windows box from a non-Windows dev machine

The Windows targets never compile on macOS or Linux, and CI can build them but
has no desktop to run an app on. `Scripts/remote-windows.sh` copies the working
tree to a box over SSH, loads the Visual Studio dev environment there, and
builds with the WebView2 / WIL headers passed as flags — each of which fails in
its own way when done by hand (AppleDouble files from macOS `tar`, a bare SSH
shell with no MSVC, `INCLUDE` ignored since Swift 6.4, cmd quoting over ssh):

```bash
# The Windows test runner — the stand-in for `swift test`, which finds no tests here.
Scripts/remote-windows.sh --host <ssh-host> runner

# Build a product, or run any PowerShell inside the primed checkout.
Scripts/remote-windows.sh --host <ssh-host> build -- --product swift-pwa
Scripts/remote-windows.sh --host <ssh-host> run -- 'swift build @SwiftFlags -c release'
```

The host comes from `--host` or `$SWIFT_PWA_WINDOWS_HOST`. It syncs into
`~\swift-pwa-remote` rather than any checkout already on the box, copies the
NuGet `packages\` in from one on first use (`--packages-from` names it), and
picks the x64 or arm64 toolchain and loader from the box itself. `--clean`
after a C-shim header change, as on Linux.

## Verifying that the bundle origin actually serves

CI launches a bundled app and drives its page (`bundle-smoke-windows`), but
`swift test` can't run on Windows, so **nothing automated fetches a mount on
the bundle origin** -- only the page itself. That is precisely how
[#159](https://github.com/tophatch/swift-pwa/issues/159) shipped: every
`ctx.serveDirectory(_:at:)` mount was unreachable for several releases while
the build stayed green.

`Scripts/verify-windows-serving.ps1` closes that loop on a real box. It
scaffolds a throwaway app against your checkout, mounts a directory with known
bytes, and has the page assert the bundle, the mount and a 404 -- reporting by
**exit code**, because a bundled app is a console-less GUI process with nowhere
to print and the box may well be locked:

```powershell
powershell -File Scripts/verify-windows-serving.ps1 -Repo C:\src\swift-pwa
```

Run it after touching `WebView2Adapter`'s
serving path, `AssetProvider`, or anything about how the bundle origin is
served. It is checked against the bug it was written for: on the pre-fix code it
reports `FAIL folder - /packs/photo.png (expected 200)`.

## Video: fullscreen and picture in picture

A page's `<video>` works as it does in Edge. `requestPictureInPicture()`
opens WebView2's own floating window and playback carries on in it.
`requestFullscreen()`, or the button in `<video controls>`, takes the
**window** fullscreen, not just the webview. WebView2 on its own fills only
its own bounds, so the backend follows `ContainsFullScreenElementChanged`.
Leaving element fullscreen keeps an app that called `window.setFullscreen`
fullscreen. `window.isFullscreen` and the fullscreen window events still
describe only the app's own request. Measured on Windows 11 x64.

## Text selection: the page's items in the context menu

`selection.setActions` puts the page's items first in WebView2's right-click
menu on a text selection, with a separator before WebView2's own; a link's or
an image's menu is left alone. WebView2 builds that menu in its own process,
so the backend hands it the list and answers `ContextMenuRequested`.

On a touch screen a long press opens WebView2's own small menu (*Copy* and
*…*) rather than the context menu, and WebView2 has no API to add to it. The
page's items are one tap further, under *…*.

`selection.subscribe`'s gestures come from the page's own pointer events for
a mouse, a pen, and a long press with a finger, which the page sees from
`pointerdown` to `pointerup`. A **selection-handle drag** is hidden from the
page completely: Chromium takes the finger before the page does, so the page
gets only `selectionchange`, and WebView2's input window belongs to another
process. The backend therefore reads the touch screen's raw input
(`RIDEV_INPUTSINK` on a hidden window of the app's own): a digitizer sends
reports while a finger is down and stops when it lifts. A selection change
with no press the page can see, while a finger is down, is a handle drag;
`ended` follows about 60 ms after the last report. Only the reports' arrival is
used, never their contents, and only while the app is in front. Measured with a
finger on a Surface (Snapdragon X, Windows 11): a handle drag reported `began`
120 ms in and `ended` 64 ms after the lift; taps and scrolls reported nothing.
Menus measured on Windows 11 x64 and arm64.

## Known limitations (Windows-specific)

**Corner radii read `0px`** ([javascript-api.md](javascript-api.md#corner-radii)). Windows 11 rounds a window's corners
unless it is maximized, snapped or fullscreen, but no API reports the radius,
only the app's corner preference (`DWMWA_WINDOW_CORNER_PREFERENCE`). Rather
than hard-code Windows' current radius, which could silently go wrong on a
build that changes it, the runtime reports what it can actually read, which is
nothing. A page that wants to follow the corner can assume Windows 11's 8px at
the bottom corners of a restored window. The top corners sit under the title
bar either way.

**App icon styles are the MSIX taskbar logo only, and there are no alternate
icons.** A dark taskbar shows the `dark` art from an MSIX; the portable
`.exe` embeds one icon, the `light` art. Windows has no tinted style, and no
way for an app to let the person pick its icon, so `app.icon.list` reports
`supported: false`. See [app-icons.md](app-icons.md).

**`fs.thumbnail` gives no PDF thumbnail without a reader that installs one,
and none for a OneDrive placeholder.** It asks the shell for the thumbnail
Explorer shows (`SIIGBF_THUMBNAILONLY`, never the type's icon). Windows 11 has
no PDF thumbnailer of its own — a PDF answers `null` until Acrobat, PowerToys
or similar registers a handler — and the shell refuses to draw a file whose
bytes are in the cloud (`WTS_E_DATAFILEUNAVAILABLE`) rather than download it,
so a OneDrive placeholder answers `null` too and stays a placeholder.
Measured on Windows 11 x64 and arm64 with `Scripts\verify-thumbnail-windows.ps1`
(`-OneDrive` adds the placeholder rows).

**`fs.readDir` and `fs.metadata` report a symbolic link itself, not what it
names.** They read a file's kind, size and time from its directory entry
(`GetFileAttributesExW`) rather than through Foundation, which opens the file
to answer — and opening a OneDrive placeholder downloads it, so listing a
OneDrive folder used to fetch every file in it. Links are rare on Windows; a
cloud library isn't.

**A logoff or shutdown gets at most 4.5 s.** Windows ends the process as soon
as `WM_ENDSESSION` returns, so the runtime pumps messages and the main queue
inside that handler until every page's teardown and `ctx.beforeClose` (reason
`.system`) have finished — 4 s for the work itself, under the roughly 5 s
Windows allows before it calls the app hung. Nothing here vetoes the session
ending (`WM_QUERYENDSESSION` always answers yes).

**`window.snapshot` returns colour-managed pixels, and is slower here.**
`ICoreWebView2.CapturePreview` hands back the *display's* colour space with
that display's ICC profile embedded in the PNG, so on a wide-gamut monitor a
page's `#0000ff` reads back as `#2200ff` — the same colour, different numbers.
Drawing the snapshot renders correctly; a page that samples the bytes expecting
its own sRGB values will not get them. The cost is also four times Apple's or
Linux's: a page of body text at 2022×1466 measured **239 ms** against ~60 ms
there, nearly all of it inside the call. A `rect` costs much less (a quarter
of the window: 131 ms against 209–578 ms on an arm64 laptop) and goes through
DevTools' `Page.captureScreenshot` with a clip rather than `CapturePreview`,
which takes no region. So does any `scale` below 1, whole window included,
because `CapturePreview` takes no size either. At scale 1 that capture embeds
the display's profile as `CapturePreview` does. At any other scale DevTools
writes the same display-space pixels with no profile, and on a wide-gamut
monitor a page's `#ff0000` read back as `#eb2f21` (#344). The backend copies
the profile from a one-pixel capture at scale 1 onto the scaled picture, for
about 25 ms, and the colours then match the full-size picture's. Measured on a
wide-gamut x64 laptop; a body-text window went from 226 ms to 110–119 ms at
`scale: 0.5`. `Scripts\verify-window-snapshot.ps1` measures all of it (it needs
`-PackagesDir` pointing at the WebView2 / WIL NuGet packages, since the probe
app builds `CWebView2Shim` like any Windows app). On a machine with no Python
it keeps the probe's reply and says where, for
`Scripts/report-window-snapshot.py` to read elsewhere.

**Through 0.11.0, `swift-pwa build --target windows` could not complete on a
Swift 6.4 box.** Every build runs a headless catalog dump to check `permissions`
and `agent.expose` against the app, and that dump compiles `CWebView2Shim` like
any other build — but the WebView2 / WIL directories were resolved inside the
bundler and reached only the bundler's own `swift build`. They rode on `INCLUDE`
/ `LIB` everywhere else, and 6.4 stopped forwarding those, so the build died at
`'wil/com.h' file not found` before the bundler ran. The CLI now passes them to
its host runs (`dev` and `drive` too). A box still on 6.3.x never saw it. In the
same change: an app declaring `windows.native_library_dirs` crashed SwiftPM with
`Duplicate values for key: ProcessEnvironmentKey(value: "PATH")`, because the
runtime-environment override was keyed `PATH` while Windows spells it `Path` and
compares the two as equal.

**A Windows build compiles the app once.** The permission check that every
build runs first (see above) compiles the app in the configuration being built,
with the same search paths, and the bundler packages that exe rather than
running `swift build` again. A build whose permission check didn't run, or left
no exe, still builds.

**On GitHub's hosted Windows runners, any `swift build` can stall for tens of
minutes.** Swift 6.4.0's build planner sits at four cores on
`[Pre-planning 1 / N]`, compiling nothing, in about half of our CI runs, for
the app's build and for a plain debug build alike. One stall lasted 63
minutes, where a Windows 11 machine takes about 4 s for the same step. It's
swift-build's (swiftlang/swift-build#1883), and not reproducible off the
runners. Stacks taken during the stall show the planner's clang
tool-discovery processes (`clang -v -E -dM ... -c NUL`) blocked writing to a
pipe the planner has stopped reading; from outside, that is three `clang`
processes at zero CPU while the build spins.

`Scripts/windows-build-watchdog.ps1` runs a build command and watches for
exactly that: a `clang` under it that has used no CPU for three minutes. It
prints the stuck processes' command lines, kills the stalled build, and runs
the command again, up to three times. Every Windows build in this repo's CI goes through it.
A clean `swift build --product swift-pwa` of 755 steps ran under it at a
one-minute threshold without being touched. To use it in your own workflow:

```powershell
& ./Scripts/windows-build-watchdog.ps1 -- swift build -c release @flags
```

Options go before the `--`: `-StallMinutes` (default 3) and `-Retries`
(default 3). A command that fails on its own keeps its exit code.

**A window moved to a negative coordinate used to kill the app.** `WM_MOVE`
packs its coordinates as *signed* 16-bit words, and the handler read them
unsigned out of an `Int32(lParam)` conversion that **trapped** for any value
with the high bit set: a window moved to (-32000, -32000) packs to 0x8300_8300,
which is past `Int32.max` as the `LPARAM` really is, and the app died in
`Integers.swift: Not enough bits to represent the passed value` inside its own
window procedure. Fixed in the same change as the driver's backgrounded mode,
which is what found it — but the case that meets it in ordinary use is a
**second monitor placed left of or above the primary one**, where window
coordinates are negative. Before the fix, a window merely *reported* the wrong
position there (-100 read back as 65436) and crashed outright once the packed
value went negative.

**HEIC decoding depends on a codec extension the machine may not have.** WebView2
is Chromium, which has AVIF but no HEIC decoder, so an iPhone photo won't render
in an `<img>`. The `image.*` plugin converts it using **WIC**, the platform
codec — but what WIC can read is a property of the *machine*: HEIC is HEVC-coded
and needs Microsoft's HEVC Video Extension (the paid / OEM-supplied one), and
AVIF needs the AV1 Video Extension. `image.info` enumerates the decoders
actually registered rather than claiming a fixed list, so **ask before relying
on a format** — on the test box that list ran to 66 extensions including TIFF,
JPEG XL and camera RAW, but a bare install can be much shorter. A format that
isn't there fails with `E_IMAGE_UNSUPPORTED` rather than a broken image.

This table now governs **every** file on the bundle origin — the bundle itself
as well as `serveDirectory` mounts and the SPA fallback — because all of them
are served through the interception path. It used to cover only the mounts, with the bundle served natively by
`SetVirtualHostNameToFolderMapping` and Chromium picking its own `Content-Type`
(measured then: `.avif` → `image/avif`, `.heic` → `application/octet-stream`).
So a bundled file's type is ours to get right, and it no longer differs from the
same file served out of a mount.

- **An `<iframe>` can't reach the bridge at all.** `bridge.js` is injected into
  every frame, but WebView2 raises a frame's `postMessage` on that frame's own
  `ICoreWebView2Frame2::WebMessageReceived` rather than the window's — so a
  call from embedded content reaches no command here, where it would on the
  other four backends. That makes Windows the strictest of the five and
  `ctx.frame` always `.main`, which is why `external_urls.allow_any_scheme`
  covers the app's own page here with nothing to scope it against.

  The refusal is *reported*: each one logs a line naming the frame's document
  and the command it tried, because WebView2 would otherwise drop it with
  nothing anywhere to explain the difference. If a frame of yours needs a
  command, have the top-level document call on its behalf — the pattern that
  works on every backend, since a reply goes to the top frame regardless.
  `Scripts/verify-windows-frame-identity.ps1` checks all of this on a real box.

- **`ble.*` in an MSIX build needs the `bluetooth` device capability**, which
  `swift-pwa build` emits from `permissions.device` in `pwa.json`. A portable
  `.exe` reaches the radio with no declaration at all, so an app that declares
  Bluetooth in Swift and forgets `pwa.json` works from a folder and fails once
  installed — the build's cross-check is what catches that.
- **Windows closes an idle LE link.** There is no `Connect()` in WinRT: reading
  the service tree is what opens the connection, and the OS drops it again as
  soon as nothing needs it. The backend holds a `GattSession` with
  `MaintainConnection` for you; without one you'd see `ready` fire repeatedly as
  the link re-establishes on each call.

- **`swift-pwa drive` needs an interactive desktop, so it can't be run over
  SSH.** Windows OpenSSH puts your shell in **session 0**, the non-interactive
  services session, and WebView2 refuses to create a controller there. The
  failure is quiet and misleading: the app starts, the driver attaches,
  `drive info` answers correctly, and then every verb that needs the page times
  out, behind one line on stderr —
  `swift-pwa: CreateCoreWebView2Controller failed: 0x80070578`
  (`ERROR_INVALID_WINDOW_HANDLE`). Confirm with `query session`, which lists the
  logged-on desktop separately. The fix is to launch the app in that session and
  attach to it rather than letting `drive` own its lifecycle — the control socket
  is loopback TCP, so it crosses the session boundary fine. A local console or
  RDP session needs none of this. Recipe in
  [docs/app-driver.md](app-driver.md#per-backend-support).
- **Synthetic input can't reach the clipboard.** `drive`'s `click` / `type` /
  `drag` / `scroll` all work here — they go through the DevTools protocol
  (`Input.dispatchKeyEvent` / `dispatchMouseEvent`), which injects at the
  browser level, so the page sees trusted events without the window needing to
  be foreground. WebView2's own `SendPointerInput` is still out of reach (it
  needs a composition controller swift-pwa doesn't create), but nothing depends
  on it.

  The exception is the clipboard: a driven `Ctrl+X` or `Ctrl+C` runs the *edit*
  — the field empties — while nothing lands on the system clipboard, so a
  following `Ctrl+V` restores nothing. Measured: the field goes empty and
  `Get-Clipboard` is still empty. Chromium runs clipboard commands in the
  browser process off a native key event, and the DevTools protocol dispatches
  into the renderer, so this is a property of driving rather than a bug in the
  app — a real user's `Ctrl+C` works normally. Move text through the page's own
  clipboard API or set the value via `eval`.
- **A tray icon lands in the hidden-icon overflow, not on the taskbar.**
  Windows 11 puts every newly-registered notification-area icon behind the
  taskbar's chevron by default, and there's no supported API to promote it out —
  the user decides, under *Settings → Personalization → Taskbar → Other system
  tray icons*. Worth knowing if your app treats the tray as its primary surface,
  and worth saying out loud for the agent-access indicator
  ([docs/agent-tools.md](agent-tools.md#the-indicator)), whose job is to be
  seen: on Windows a user has to expand the overflow to see it. macOS and both
  Linux backends show a tray item immediately.
- **A tray icon shows at the small-icon metric, and a PNG is repackaged to get
  there.** `Shell_NotifyIconW` wants an `HICON`, and the Win32 loader behind it
  reads `.ico` only — so the runtime wraps PNG bytes in a single-entry icon
  container before loading, which is why `tray.setIcon({ path: 'icon.png' })`
  works here as it does on macOS and Linux. Supply art that reads at **16 px**:
  it's loaded at `SM_CXSMICON` rather than being downscaled from 32. Nothing
  recolours your art — macOS-style template images (a black silhouette) come out
  black on a dark taskbar. `Tray.prefersLightArt` reports the taskbar's polarity
  from `SystemUsesLightTheme` if you want to ship two variants, which is what
  the agent indicator does.
- **No `system.memoryPressure` event.** `system.memory` works (total RAM and
  `availableBytes` via `GlobalMemoryStatusEx`), but the runtime doesn't emit
  the `system.memoryPressure` event on Windows (it fires on iOS/macOS/Android).
  Windows *does* expose `CreateMemoryResourceNotification`, but it's a coarse
  low/high object rather than the graded warning/critical bands the event
  models, so it isn't wired yet — size memory-scaled caches from a
  `system.memory` read and treat the event as best-effort.
- **The portable `.exe` embeds a multi-size icon.** `pwa.json`'s icon
  (`windows.icon` when set, else the top-level `icon`)
  is injected into the portable `.exe` as an `RT_GROUP_ICON` / `RT_ICON`
  resource via the Win32 `UpdateResource` API (the same post-link resource
  editing the bundler does for the Common Controls manifest, so no extra
  tool is needed) — it shows in Explorer / the taskbar / Alt-Tab. Rather
  than shipping one image and letting the shell downscale it (which looked
  soft at small sizes), the bundler pre-renders the source down to dedicated
  **16 / 32 / 48 / 256 px** slots (an area-average, premultiplied-alpha
  resize so transparent edges stay clean) and lists them all in the group;
  the largest slot is the source PNG verbatim, and only sizes smaller than
  the source are rendered. A missing / non-PNG icon leaves the default
  Windows icon and never fails the build (reported in the build's one-line
  icon summary).
- **Action Center persistence requires a Start-menu shortcut.** The
  runtime sets a stable AppUserModelID at process start
  (`SwiftPWA.<exe-stem>`) which is enough for toasts to *show*, but
  Windows only keeps them in Action Center across reboots when the
  AUMID also matches a Start-menu `.lnk` registered with the same id.
  The MSIX path takes care of this automatically; portable bundles
  shipping outside an installer don't get persistence.
- **Notification ids are synthesized UUIDs.** The cross-platform
  `Notifications` protocol doesn't currently expose a caller-supplied
  tag, so `swift-pwa` synthesizes a UUID per send. The shim itself
  (`swiftpwa_toast_send`) takes a tag; surfacing it requires a
  protocol-level addition.
- **MSIX cross-compile not supported.** `--arch x64 | x86 | arm64`
  controls `<Identity ProcessorArchitecture>`, but the EXE itself
  comes out of `swift build` for the *host* architecture. To ship
  ARM64 + x64 packages, build twice — once on each host arch — with
  the matching `--arch` value. `Add-AppxPackage` rejects mismatched
  identity / EXE arch with "doesn't match this device".
- **MSIX post-install relaunch needs `msixIdentityName:`.** When the
  app is packaged via `swift-pwa build --target windows --package-format
  msix`, pass `msixIdentityName:` to `WindowsUpdater(installMode: .msix,
  …)` matching `pwa.json`'s `id` (with non-alphanumeric / non-dot /
  non-hyphen characters stripped — the same transform the bundler
  applies). Without it, the helper still updates the package on disk
  but skips the relaunch line and the user re-launches from Start.
- **Portable updates need a user-writable install location.**
  `WindowsUpdater(installMode: .portable)` rewrites the running EXE in
  place via a PowerShell helper. Apps installed under `C:\Program
  Files\…` without an elevation step on install will see the helper's
  `Move-Item` fail. Recommend installing portable bundles under
  `%LOCALAPPDATA%` or the user's home directory; switch to MSIX if you
  need elevation-free updates against a system-wide install. See
  [docs/auto-updates.md](auto-updates.md) for the full publishing flow.
- **`updater.windows.install_mode` field is reserved.** The
  `pwa.json` `updater.windows.install_mode` (`passive` / `silent`) is
  not consumed yet — `Add-AppxPackage` runs in its default mode.
- **`allowDeviceCredential` changes nothing on Windows.**
  `UserConsentVerifier` always offers the PIN alongside the
  biometric, and a user with no Windows Hello credential has no PIN
  either — so the biometrics-only and either-one answers are the
  same answer. The flag is accepted and ignored, which is what lets
  a page that sets it behave identically here and on Apple/Android.
- **`BiometricAuthPlugin` works on both packaged and unpackaged
  builds, via the `IUserConsentVerifierInterop` desktop-app
  variant.** The static
  `Windows.Security.Credentials.UI.UserConsentVerifier::RequestVerificationAsync`
  entry point assumes package identity; from a portable Win32 EXE
  the symptom is that calling `biometric.authenticate` lights up
  the camera indicator (verification *started*) but the consent
  dialog never displays — so the IAsyncOperation hangs and the JS
  side never sees a reply. The shim therefore goes through
  `IUserConsentVerifierInterop::RequestVerificationForWindowAsync`,
  passing `GetForegroundWindow()` as the parent HWND. The dialog
  appears anchored to whatever the user is looking at, which is
  the documented path for unpackaged Win32 desktop apps. The
  plugin has no link-time dependency on the WinRT projection
  toolchain; the call surface lives in
  `Sources/CWebView2Shim/swiftpwa_biometric.cpp` (C++/WinRT,
  header-only) and links the same `WindowsApp.lib` we already pull
  in for toasts. If you do ship MSIX, the static path is also
  available — but using interop unconditionally keeps the code
  paths shared between the two distribution shapes.
- **Newly-added shim headers can stay stale across `swift build`.**
  When a new `.h` lands in `Sources/CWebView2Shim/include/` (e.g.
  `swiftpwa_dialog.h`, `swiftpwa_biometric.h`), an *incremental* Swift
  build under `.build/x86_64-unknown-windows-msvc/release/` sometimes
  doesn't regenerate the clang module map and the new symbols stay
  invisible to Swift. Symptom: "no such module" or "use of unresolved
  identifier `swiftpwa_<...>`" on a build that just compiled the
  matching `.cpp` cleanly. Fix: delete the arch-qualified release
  output (a full `.build` wipe is not needed):

  ```powershell
  Remove-Item -Recurse .build\x86_64-unknown-windows-msvc\release
  ```

  This is a SwiftPM cache-invalidation quirk, not a swift-pwa bug.
  Drops out of every fresh checkout, so you'll only hit it after
  pulling new header files into an already-built tree.
- **`DialogPlugin.confirm` routes through `TaskDialogIndirect` only
  when labels are customised.** `MessageBoxW` is the simpler / more
  forgiving path; its buttons are fixed to system-localised "OK" /
  "Cancel". Whenever the JS caller passes a non-`null` `okLabel` or
  `cancelLabel`, the shim falls back to `TaskDialogIndirect` (themed,
  allows custom text), which lives in `comctl32` **v6** — and v6
  only loads when the EXE has a `Microsoft.Windows.Common-Controls`
  manifest dependency baked into its resource section. The CLI
  bundler writes that manifest into the exe post-build as `RT_MANIFEST`
  id 1, through the same kernel32 resource API as the icon and version
  (`WindowsBundler.embedComCtl6Manifest`), so it needs no SDK tool on
  PATH; the C++ shim cannot do it via `#pragma comment(linker,
  "/manifestdependency:...")` because `lld-link` (Swift-on-Windows
  uses clang-cl + lld-link, not MSVC's link.exe) silently drops the
  pragma at .obj-merge time. Through 0.11.7 this went through `mt.exe`,
  was skipped with a warning when `mt.exe` wasn't on PATH, and — like
  every resource edit then — left the exe's COFF header pointing at a
  symbol table the edit had dropped, so `dumpbin` couldn't read a
  bundled exe (#276). The symbol table is now carried across each edit.
- **`.build\release` symlink warning is cosmetic.** Without
  Developer Mode (Settings → For developers → Developer Mode) or
  Administrator privileges, SwiftPM can't create the
  `.build\release` symlink to the arch-qualified output directory
  and prints

  ```text
  warning: unable to create symbolic link at .build\release: encountered an I/O error (code: 512)
  ```

  on every `swift build`. The bundler scans for the
  `*-windows-msvc\release\<Name>.exe` directly, so the warning is
  safe to ignore; enabling Developer Mode silences it but isn't
  required.
- **The Evergreen Bootstrapper trusts the WebView2 registry.** The
  `--bootstrap-webview2` install path works end-to-end on a fresh
  machine where the runtime was never installed. On a *partially
  broken* WebView2 install (binaries missing but registry entries
  still present — typically the result of a manual delete or a
  failed uninstall),
  `MicrosoftEdgeWebview2Setup.exe` reads the registry, decides the
  runtime is already installed, and exits without writing anything.
  The user is left with the same "WebView2 Runtime not found"
  diagnostic. Recovery is to run an Edge repair (Settings → Apps
  → Microsoft Edge → Modify → Repair) — the WebView2 Runtime is
  shipped as part of Edge's redistributable on stable Win11. We
  don't try to detect this state from the runtime side because
  there's no signal beyond the same `COREWEBVIEW2_E_RUNTIME_NOT_FOUND`
  HRESULT a clean-uninstalled box returns.
- **`swift test` doesn't work on Windows; tests run via a dedicated
  executable.** SwiftPM's swift-testing discovery build plugin emits
  0-byte stubs for every suite on Windows (verified on Swift 6.1.2 and
  6.3.1, x64 and arm64), so the test bundle finds zero tests at
  runtime and `swift test` exits 1 with no stderr. `--list-tests` /
  `--dump-tests-json` hang on the same path, which was the source of
  the `error: abnormal(312)` CI signature when `--filter` was used.
  `--disable-xctest` doesn't help — the swift-testing pass also finds
  zero tests because the discovery sections aren't populated.
  Windows test coverage therefore lives in
  [Sources/SwiftPWAWindowsTestRunner/main.swift](../Sources/SwiftPWAWindowsTestRunner/main.swift),
  a plain executable that re-expresses the `WindowsUpdater` and WIC
  (`image.*`) assertions with a small harness. Run it with
  `swift run SwiftPWAWindowsTestRunner` (or `Scripts/remote-windows.sh
  runner` from another machine); CI does the same. The other suites (`SwiftPWACoreTests` etc.) get
  compile-checked on Windows via `swift build --build-tests` but can't
  be *run* until SwiftPM's Windows discovery is fixed upstream.
- **Content packs: extraction/creation are `tar.exe`, served mounts use
  `WebResourceRequested`.** `fs.extractZip` / `fs.listZip` / `fs.createZip`
  work on Windows, but **not** via ZIPFoundation — its `CZLib` shim uses
  `#import <zlib.h>`, which clang-cl rejects, and Windows ships no
  system zlib. The same `ZIPExtractor` type therefore shells to
  `tar.exe` (libarchive's bsdtar, bundled in Windows 10 1803+),
  enforcing the traversal / symlink / zip-bomb guards via a pre-extract
  `tar -tvf` listing pass. `fs.createZip` runs `tar --format zip
  --options zip:compression=store|deflate`. One degradation: bsdtar's
  listing doesn't expose per-entry *compressed* size, so the
  `maxCompressionRatio` guard is a no-op on Windows (the
  `maxUncompressedBytes` / `maxEntries` guards still apply). The `tar.exe`
  paths aren't exercised by CI (SwiftPM test discovery is broken on
  Windows, so the job builds but doesn't run tests). For **serving**,
  the whole bundle origin — bundle and `ctx.serveDirectory(_:at:)` mounts
  alike — goes through one `WebResourceRequested` interception handler,
  with range support implemented in the C++ shim. It cannot be shared with
  `SetVirtualHostNameToFolderMapping`: a mapped host answers before the
  event is raised, so any mapping makes the handler dead.
- **On-device llama.cpp on Windows: x64 is GPU (Vulkan), arm64 is CPU.** The
  prebuilt `llama.lib` (see §4) is published for both arches — x64 is the
  **Vulkan** GPU build (NVIDIA/AMD/Intel via the driver ICD; needs the Vulkan
  SDK's `vulkan-1.lib` at link time and a Vulkan 1.2+ driver / ICD at runtime,
  else CPU fallback), and **arm64** (Snapdragon X) is **CPU-only** (built with
  `clang-cl`, no Vulkan SDK). An experimental arm64 Adreno-Vulkan build path
  exists behind `LLAMA_WIN_ARM64_VULKAN` but is **not shipped** — the Adreno
  X1's Vulkan compute currently returns incorrect output (upstream Qualcomm /
  ggml immaturity). CI's `windows-llama` job is a **link check only** and stays
  **x64** (no GPU on runners, `swift test` can't run on Windows, and the arm64
  Swift-on-Windows toolchain isn't CI-viable yet); arm64 is device-verified on a
  Snapdragon X box and real GPU verification happens on the x64 dev box.
