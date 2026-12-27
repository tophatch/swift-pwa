import Foundation

/// On-disk schema for `pwa.json`. The single source of truth; all
/// platform-specific manifests (Info.plist, .desktop, AndroidManifest)
/// are *generated* from this file.
public struct PWAManifest: Codable, Sendable, Equatable {
    public var id: String // reverse-DNS, e.g. "com.example.hello"
    public var name: String // human-readable display name; may contain spaces
    /// Explicit override for the executable / SwiftPM target name the
    /// bundlers look for. **Usually unnecessary** — the bundlers discover
    /// the built executable's name from the package itself (via `swift
    /// package describe`), so a `name` with spaces ("Field Notes") works
    /// even though the SwiftPM target ("FieldNotes") can't contain them.
    ///
    /// Set this only when automatic discovery can't pick a single answer
    /// — chiefly a package that declares **more than one executable
    /// product** (so the bundler can't tell which one is the app). It
    /// must exactly match a SwiftPM target name in `Package.swift` (no
    /// whitespace). When set, it takes precedence over discovery on every
    /// platform (macOS / iOS `.app` + `CFBundleExecutable` + xcodebuild
    /// scheme, Linux AppImage binary, Windows `.exe`, Android
    /// `lib<name>.so`). `linux.executable_name`, when set, still overrides
    /// this for the Linux backend specifically.
    public var executableName: String?
    public var version: String // e.g. "1.0.0"
    public var description: String?
    /// The app icon: a path to a 1024×1024 PNG, or one PNG per appearance
    /// (`{ "light", "dark", "tinted" }`). See ``IconArt``.
    public var icon: IconArt?
    /// Icons the person can switch to from the app's settings (JSON key
    /// `alternate_icons`), through `app.icon.set`. Built into the iOS and
    /// Android artifacts, the two platforms that let an app offer this; the
    /// others ignore it and `app.icon.list` reports `supported: false`.
    public var alternateIcons: [AlternateIcon]?
    public var web: WebSection
    public var window: WindowSection
    public var macos: MacOSSection?
    public var ios: IOSSection?
    public var linux: LinuxSection?
    public var windows: WindowsSection?
    public var android: AndroidSection?
    public var updater: UpdaterSection?
    public var build: BuildSection?
    public var ai: AISection?
    public var agent: AgentSection?

    /// Device permissions the platform artifact must declare. See
    /// ``PermissionsSection``; the runtime ceiling is `ctx.permissions`.
    public var permissions: PermissionsSection?

    /// Which URLs may be handed to the OS, and what an off-origin navigation
    /// does. See ``ExternalURLsSection``; seeds `ctx.externalURLs`.
    public var externalUrls: ExternalURLsSection?

    /// URL schemes this app *handles* — the deep links the OS should route to
    /// it (JSON key `url_schemes`). The inbound counterpart to
    /// `external_urls.schemes`, which is what the app may *open*; the two are
    /// separate lists because handling `myapp://` and being allowed to launch
    /// someone else's `things://` are different permissions, and an app
    /// usually wants only one of them.
    ///
    /// ```json
    /// "url_schemes": ["myapp", "myapp-beta"]
    /// ```
    ///
    /// Unlike `document_types`, one list serves every platform: a URL scheme
    /// is the same string everywhere, where a file type is a MIME type on
    /// Linux/Android and an extension on Windows. Each declared scheme reaches
    /// the platform artifact — Apple `CFBundleURLTypes`, an Android
    /// `ACTION_VIEW` intent-filter, a `.desktop` `x-scheme-handler/…` MIME
    /// entry plus `Exec=… %U`, and an MSIX `windows.protocol` extension or the
    /// portable build's `register-url-schemes.cmd`. An arriving URL reaches JS
    /// on the `app.openURL` event channel.
    public var urlSchemes: [String]?

    /// The icon source for one build target — the light art's path — from
    /// that platform's own `icon` when it sets one, otherwise the top-level
    /// ``icon``. ``iconArt(for:)`` carries the other appearances.
    ///
    /// A per-target override exists because the two Apple platforms want
    /// **opposite artwork** from the same project. macOS composites nothing —
    /// `sips`/`iconutil` take the PNG as it is — so the rounded-square mask
    /// has to be drawn into the image, with transparent padding around it.
    /// iOS applies its own superellipse to whatever `actool` is handed, so it
    /// wants full bleed. Give iOS the macOS art and its mask lands inside
    /// Apple's, with the padding rendering as a dark border on the home
    /// screen. One key can't be right for both.
    public func icon(for target: BuildTarget) -> String? {
        iconArt(for: target)?.light
    }

    /// The whole icon for one build target, every appearance included. A
    /// per-target `icon` replaces the top-level one outright rather than
    /// merging with it: the reason a target has its own art at all is that it
    /// wants different pictures.
    public func iconArt(for target: BuildTarget) -> IconArt? {
        let platform = switch target {
        case .macos: macos?.icon
        case .ios: ios?.icon
        case .linux: linux?.icon
        case .windows: windows?.icon
        case .android: android?.icon
        }
        return platform ?? icon
    }

    /// Last-resort fallback for the executable name: `executableName`
    /// when set, otherwise `name`. The bundlers prefer
    /// `ExecutableNameResolver` (which asks SwiftPM for the real product
    /// name); this is used only when that probe can't run.
    public var binaryName: String {
        executableName ?? name
    }

    public struct WebSection: Codable, Sendable, Equatable {
        public var directory: String // path relative to project root
        public var entry: String // default "index.html"
        /// Opt into single-page-app history routing (JSON key `spa_fallback`).
        /// When `true`, `swift-pwa init` seeds the generated window's
        /// `WindowContent.bundled(spaFallback:)` so a hard reload / deep-link
        /// of a client-side route (e.g. `/settings` under a `BrowserRouter`)
        /// is served `entry` instead of 404ing under the custom scheme.
        /// Omit / `false` for a non-SPA app (strict 404s). Seeds build
        /// metadata only — editing it later requires re-running `init` or
        /// updating the generated `main.swift` by hand, like `web.entry`.
        public var spaFallback: Bool?
        public init(directory: String, entry: String = "index.html", spaFallback: Bool? = nil) {
            self.directory = directory
            self.entry = entry
            self.spaFallback = spaFallback
        }
    }

    public struct WindowSection: Codable, Sendable, Equatable {
        public var title: String
        public var width: Double
        public var height: Double
        public var resizable: Bool
        public var fullscreen: Bool
        /// Native window/webview background colour, applied before the page's
        /// first paint to avoid a white/black flash and to match the scroll
        /// overscroll area; also used as the iOS launch-screen background.
        /// Optional — omit for the platform default (opaque white).
        ///
        /// Accepts either a single hex string (`"#F4F7F5"`, used for both
        /// light and dark) or a light/dark pair
        /// (`{ "light": "#F4F4F2", "dark": "#0C0D0E" }`). The pair drives a
        /// DayNight activity theme on Android so `prefers-color-scheme: dark`
        /// matches inside the WebView. The other backends paint a single
        /// launch colour (they aren't system-theme-aware at runtime yet) and
        /// resolve a pair to its **dark** value — a dark pre-paint flash is
        /// preferable to blinding a dark-mode user with the light colour.
        public var backgroundColor: BackgroundColor?
        /// Remember the window's size — and, where the platform allows,
        /// position — across launches (JSON key `remember_state`). Seeds
        /// `WindowConfig.rememberState` in the generated `main.swift` at
        /// `swift-pwa init` time; the `init` scaffold turns it on for new
        /// apps. **Desktop only** (macOS / GTK3 / Windows restore size +
        /// position, GTK4 / Wayland size only); a no-op on iOS / Android,
        /// whose windows are full-screen. Omit / `false` to always open at
        /// the configured size. Geometry is stored in a `window-state.json`
        /// in the per-app data directory.
        public var rememberState: Bool?
        public init(
            title: String,
            width: Double = 1024,
            height: Double = 768,
            resizable: Bool = true,
            fullscreen: Bool = false,
            backgroundColor: BackgroundColor? = nil,
            rememberState: Bool? = nil
        ) {
            self.title = title
            self.width = width
            self.height = height
            self.resizable = resizable
            self.fullscreen = fullscreen
            self.backgroundColor = backgroundColor
            self.rememberState = rememberState
        }
    }

    /// `window.background_color` — a single hex colour used for both light and
    /// dark, or an explicit light/dark pair. Decodes from either a JSON string
    /// (`"#RRGGBB"`) or an object (`{ "light": …, "dark": … }`) and re-encodes
    /// in the same shape it was written.
    public enum BackgroundColor: Codable, Sendable, Equatable {
        case single(String)
        case dayNight(light: String, dark: String)

        /// The light-mode colour (the single colour when not a pair).
        public var light: String {
            switch self {
            case let .single(c): c
            case let .dayNight(light, _): light
            }
        }

        /// The dark-mode colour (the single colour when not a pair). This is
        /// what non-Android backends use as their one launch colour.
        public var dark: String {
            switch self {
            case let .single(c): c
            case let .dayNight(_, dark): dark
            }
        }

        /// Whether this is an explicit light/dark pair (vs. one colour for both).
        public var isPair: Bool {
            if case .dayNight = self { true } else { false }
        }

        private enum PairKeys: String, CodingKey { case light, dark }

        public init(from decoder: any Decoder) throws {
            if let container = try? decoder.singleValueContainer(),
               let hex = try? container.decode(String.self)
            {
                self = .single(hex)
                return
            }
            let keyed = try decoder.container(keyedBy: PairKeys.self)
            self = try .dayNight(
                light: keyed.decode(String.self, forKey: .light),
                dark: keyed.decode(String.self, forKey: .dark)
            )
        }

        public func encode(to encoder: any Encoder) throws {
            switch self {
            case let .single(hex):
                var container = encoder.singleValueContainer()
                try container.encode(hex)
            case let .dayNight(light, dark):
                var keyed = encoder.container(keyedBy: PairKeys.self)
                try keyed.encode(light, forKey: .light)
                try keyed.encode(dark, forKey: .dark)
            }
        }
    }

    public struct MacOSSection: Codable, Sendable, Equatable {
        public var bundleIdentifier: String? // defaults to top-level `id`
        /// Icon source for this target, overriding the top-level ``icon``.
        /// See ``PWAManifest/icon(for:)`` for why per-target artwork is
        /// sometimes unavoidable.
        public var icon: IconArt?
        public var category: String? // LSApplicationCategoryType
        public var minimumSystemVersion: String? // e.g. "15.0"
        public var copyright: String? // NSHumanReadableCopyright; shown under the version in the About panel
        /// What the app does when its last window closes (JSON key
        /// `last_window_closed`): `reopen` (default), `keep-running` or
        /// `quit`. Seeds `ctx.lastWindowClosed` in the generated `App.swift`
        /// at `swift-pwa init` time — like the `window` block, the running
        /// app's source of truth is the generated Swift, so editing this later
        /// means updating that too.
        ///
        /// macOS-only, because it is the only platform here where an app
        /// outlives its windows: Linux and Windows exit when the last one
        /// closes. See `LastWindowClosedPolicy`.
        public var lastWindowClosed: String?
        /// Let a page's `<video>` play picture in picture (JSON key
        /// `picture_in_picture`). Off by default because macOS's webview only
        /// offers it through private WebKit API, which an app should choose to
        /// ship; iOS has it on without asking. Written into `Info.plist`, so
        /// unlike `last_window_closed` it takes effect on the next build.
        public var pictureInPicture: Bool?
        /// Arbitrary keys merged verbatim into the generated `Info.plist`,
        /// after swift-pwa's own keys (so they override on collision). The
        /// escape hatch for anything the schema doesn't model — App
        /// Transport Security (`NSAppTransportSecurity`), usage strings
        /// (`NSCameraUsageDescription`), custom URL schemes
        /// (`CFBundleURLTypes`), etc. Use the **exact** Info.plist key
        /// names; nested objects/arrays are supported.
        ///
        /// ```json
        /// "macos": { "info_plist": {
        ///   "NSAppTransportSecurity": { "NSAllowsLocalNetworking": true }
        /// } }
        /// ```
        public var infoPlist: [String: JSONValue]?
    }

    public struct IOSSection: Codable, Sendable, Equatable {
        public var bundleIdentifier: String?
        /// Icon source for this target, overriding the top-level ``icon``.
        /// See ``PWAManifest/icon(for:)`` for why per-target artwork is
        /// sometimes unavoidable.
        public var icon: IconArt?
        public var minimumSystemVersion: String? // e.g. "18.0"
        /// `UIDeviceFamily` — which device idioms the app supports
        /// (`1` = iPhone, `2` = iPad). Defaults to `[1, 2]` (universal): a
        /// thin-client WebView app is device-agnostic, and omitting the key
        /// makes iOS treat the app as iPhone-only and letterbox it on iPad.
        /// Override here to ship phone-only (`[1]`) or iPad-only (`[2]`).
        public var deviceFamily: [Int]?
        /// Let the app have more than one window on iPad
        /// (`UIApplicationSupportsMultipleScenes`). Off by default, which is
        /// what a desktop app gets too: the system offers no "New Window", and
        /// a second `ctx.createWindow` throws rather than making a window that
        /// can never appear. On, iPadOS shows its window controls, a window the
        /// app creates opens beside the others, and a window the system opens
        /// or brings back shows the page that window last showed (the app's
        /// main page for a new one). iPhone shows one window regardless.
        public var multipleWindows: Bool?
        /// Arbitrary keys merged into the generated iOS `Info.plist`, after
        /// swift-pwa's own (override on collision). See
        /// ``MacOSSection/infoPlist``.
        public var infoPlist: [String: JSONValue]?
    }

    /// On-device AI configuration for the `ai.*` plugin.
    public struct AISection: Codable, Sendable, Equatable {
        /// Bundle the portable on-device **llama.cpp** backend
        /// (`SwiftPWALlama` / `LlamaBackend`) into the build. When `true`,
        /// `swift-pwa build` sets `SWIFT_PWA_LLAMA=1` for the underlying
        /// `swift build` / `xcodebuild`, so SwiftPM pulls in the prebuilt
        /// llama xcframework (`.binaryTarget`, downloaded + checksum-verified
        /// once, cached) and the app can `ctx.use(AIPlugin(LlamaBackend(...)))`.
        ///
        /// Off by default — keeps the ~30MB Apple-only binary out of builds
        /// that don't want it. **Apple (macOS / iOS) only** for now; ignored
        /// (with a warning) for other targets. Apps that only use Apple
        /// Foundation Models don't need this.
        public var localLlama: Bool?

        /// Bundle the **Android Gemini Nano** backend (`SwiftPWAGeminiNano` /
        /// `GeminiNanoBackend`) into the build — the platform built-in
        /// on-device model (via ML Kit GenAI's Prompt API, backed by AICore),
        /// the Android counterpart to Apple Foundation Models. When `true` on
        /// `--target android`, `swift-pwa build` sets `SWIFT_PWA_GEMINI_NANO=1`
        /// for the underlying `swift build` (so SwiftPM pulls in the
        /// `SwiftPWAGeminiNano` target) **and** the generated Gradle scaffold
        /// adds the `com.google.mlkit:genai-prompt` dependency + the Kotlin
        /// dispatch the backend RPCs into. The app then wires
        /// `ctx.use(AIPlugin(GeminiNanoBackend()))`.
        ///
        /// No app-shipped weights — AICore manages the model and downloads it
        /// on demand (surfaced through `ai.ensureModel`). Off by default.
        /// **Android only**; ignored (with a warning) for other targets.
        public var geminiNano: Bool?

        /// Bundle the **Windows Phi Silica** backend (`SwiftPWAPhiSilica` /
        /// `PhiSilicaBackend`) into the build — the platform built-in on-device
        /// model exposed by the Windows AI APIs in the **Windows App SDK**, the
        /// Windows counterpart to Apple Foundation Models / Android Gemini
        /// Nano. When `true` on `--target windows`, `swift-pwa build` sets
        /// `SWIFT_PWA_PHI_SILICA=1` for the underlying `swift build` (pulling in
        /// the `SwiftPWAPhiSilica` target + its `CPhiSilica` C++/WinRT shim) and
        /// arranges the Windows App SDK headers/bootstrapper on the build +
        /// runtime path.
        ///
        /// No app-shipped weights — the model is system-managed (pre-installed
        /// on Copilot+ NPU PCs; downloaded on demand via `ai.ensureModel` on
        /// supported GPUs). Off by default — keeps the Windows App SDK
        /// dependency out of builds that don't want on-device AI. **Windows
        /// only**; ignored (with a warning) for other targets.
        public var phiSilica: Bool?

        /// Bundle the **ONNX Runtime** tier (`SwiftPWASegmentation` /
        /// `MobileSAMBackend`) into the build — on-device promptable image
        /// segmentation exposed through the separate `ai.vision.*` plugin
        /// namespace. When `true`, `swift-pwa build` sets
        /// `SWIFT_PWA_ONNXRUNTIME=1` for the underlying `swift build` (so
        /// SwiftPM's manifest evaluation includes `SwiftPWASegmentation` +
        /// its platform ONNX Runtime target) and the app can
        /// `ctx.use(VisionPlugin(MobileSAMBackend(...)))`.
        ///
        /// Per platform:
        /// - **Apple (macOS / iOS)** — just sets the flag; SwiftPM's
        ///   `.binaryTarget` downloads + checksum-verifies the ONNX Runtime
        ///   xcframework. The vendored xcframework embeds protobuf, which
        ///   needs `libc++` linked — add
        ///   `.linkedLibrary("c++", .when(platforms: [.macOS, .iOS]))` to
        ///   your executable target's `linkerSettings` (see
        ///   `Examples/CritterFacts/Package.swift`).
        /// - **Android** — additionally resolves the prebuilt
        ///   `libonnxruntime.so` per requested ABI (downloaded +
        ///   checksum-verified, or read from a local `Vendor/onnxruntime-android/`
        ///   vendoring), puts its directory on that ABI's link search path so
        ///   the per-ABI cross-compile resolves `-lonnxruntime`, and stages the
        ///   `.so` into `jniLibs/<abi>/` so the APK doesn't crash at launch
        ///   with `UnsatisfiedLinkError`. Only `arm64-v8a` is published today
        ///   — see `OnnxRuntimeAndroidArtifact`.
        /// - **Linux / Windows** — resolves Microsoft's prebuilt **CPU**
        ///   `libonnxruntime.so` / `onnxruntime.dll`+`.lib` (downloaded +
        ///   checksum-verified, or from a local `Vendor/onnxruntime-desktop/`
        ///   vendoring), puts its directory on the link step's search path,
        ///   and stages the shared lib into the
        ///   AppImage / next to the `.exe`. See `ai.onnx_gpu` below to move
        ///   desktop inference onto the GPU.
        ///
        /// Off by default.
        public var localOnnxRuntime: Bool?

        /// Move the desktop (Linux / Windows) ONNX Runtime tier onto the
        /// **GPU**, layered on `ai.local_onnx_runtime` (which must also be
        /// set). When `true`, `swift-pwa build` resolves the GPU-enabled
        /// ONNX Runtime build instead of the CPU one and sets
        /// `SWIFT_PWA_ONNXRUNTIME_GPU=1` so `MobileSAMBackend` compiles its
        /// execution-provider selection in:
        /// - **Windows** — **DirectML** (cross-vendor: any DX12 GPU —
        ///   NVIDIA / AMD / Intel — with no external runtime dependency, since
        ///   DirectML is in-box on Windows 10+). `DirectML.dll` is staged next
        ///   to the `.exe` alongside the DirectML `onnxruntime.dll`.
        /// - **Linux** — **CUDA** (NVIDIA only). The CUDA runtime + cuDNN are
        ///   *not* bundled — they must be present on the target; a missing or
        ///   mismatched CUDA runtime is not fatal, it just falls back to CPU.
        ///
        /// Inference **auto-detects** at runtime: the GPU execution provider is
        /// tried first and transparently falls back to CPU when no usable GPU /
        /// driver (Linux: / CUDA runtime) is present, so a GPU-built app still
        /// runs everywhere. `ai.vision.info`'s `provider` field reports which
        /// engaged. Desktop-only — ignored (with a warning) on macOS / iOS /
        /// Android (those already run the OS-appropriate ONNX Runtime build).
        /// See [docs/proposals/onnx-gpu-execution-providers.md]. Off by default.
        public var onnxGpu: Bool?

        public init(
            localLlama: Bool? = nil, geminiNano: Bool? = nil, phiSilica: Bool? = nil,
            localOnnxRuntime: Bool? = nil, onnxGpu: Bool? = nil
        ) {
            self.localLlama = localLlama
            self.geminiNano = geminiNano
            self.phiSilica = phiSilica
            self.localOnnxRuntime = localOnnxRuntime
            self.onnxGpu = onnxGpu
        }
    }

    /// The **ceiling** on what this app may ever surface to an AI agent —
    /// the developer's half of the two-gate design in
    /// [docs/proposals/swift-pwa-app-driver.md]. Absent (the default) means the
    /// app exposes nothing, ever.
    ///
    /// This section alone exposes nothing at runtime: it declares which of the
    /// app's own commands are *eligible*. The user still has to turn exposure
    /// on, per session, inside the app. A build flag on its own would be the
    /// developer consenting on the user's behalf; a runtime toggle on its own
    /// would be a yes/no over a surface nobody bounded.
    ///
    /// `swift-pwa build` resolves every entry against the app's live command
    /// catalog (the same headless dump `swift-pwa codegen` uses) and **fails
    /// the build** on a name that doesn't exist — a typo would otherwise expose
    /// nothing and a rename would silently *un*-expose, both quietly. Run it on
    /// its own with `swift-pwa agent check`.
    ///
    /// ```json
    /// "agent": {
    ///   "expose": [
    ///     { "command": "book.open",   "description": "Open a book by id.", "read_only": true },
    ///     { "command": "book.delete", "description": "Delete a book.",     "destructive": true }
    ///   ]
    /// }
    /// ```
    public struct AgentSection: Codable, Sendable, Equatable {
        /// The eligible commands. An empty list is the same as omitting the
        /// section — nothing is eligible.
        public var expose: [ExposedCommand]?

        public init(expose: [ExposedCommand]? = nil) {
            self.expose = expose
        }
    }

    /// One command an app is willing to offer an agent, plus the risk
    /// annotations that drive both the MCP tool hints and the wording of the
    /// app's own consent UI ("4 read-only tools, 1 that can delete" beats
    /// "allow agent access?").
    ///
    /// The annotations are the developer's claim about their own commands, so
    /// they're exactly as trustworthy as the app — the MCP spec says as much of
    /// tool annotations in general. They inform the user; they don't constrain
    /// the runtime.
    public struct ExposedCommand: Codable, Sendable, Equatable {
        /// The registered command name, e.g. `book.open`. Must exist in the
        /// app's catalog at build time.
        public var command: String
        /// What the command does, in one line. Required: this is what the agent
        /// reads to decide whether to call it, so an undocumented tool is an
        /// unusable one.
        public var description: String
        /// The command only reads state. Maps to MCP's `readOnlyHint`.
        public var readOnly: Bool?
        /// The command can destroy or overwrite something the user cares about.
        /// Maps to MCP's `destructiveHint`.
        public var destructive: Bool?
        /// Calling it twice with the same arguments is the same as calling it
        /// once. Maps to MCP's `idempotentHint`.
        public var idempotent: Bool?
        /// The command touches the outside world (network, other people's
        /// data) rather than a closed local domain. Maps to MCP's
        /// `openWorldHint`.
        public var openWorld: Bool?
        /// The name the agent sees, if the derived one (`book.open` →
        /// `book_open`) isn't what you want. Must be unique across the list.
        public var toolName: String?

        public init(
            command: String,
            description: String,
            readOnly: Bool? = nil,
            destructive: Bool? = nil,
            idempotent: Bool? = nil,
            openWorld: Bool? = nil,
            toolName: String? = nil
        ) {
            self.command = command
            self.description = description
            self.readOnly = readOnly
            self.destructive = destructive
            self.idempotent = idempotent
            self.openWorld = openWorld
            self.toolName = toolName
        }
    }

    public struct LinuxSection: Codable, Sendable, Equatable {
        public var desktopCategories: [String]? // e.g. ["Utility"]
        /// Icon source for this target, overriding the top-level ``icon``.
        /// See ``PWAManifest/icon(for:)`` for why per-target artwork is
        /// sometimes unavoidable.
        public var icon: IconArt?
        public var executableName: String? // defaults to top-level `id` last component
        /// File types this app opens, declared in the generated `.desktop`
        /// entry so the desktop environment associates the app with them
        /// ("Open with"). The Linux counterpart to Apple's
        /// `CFBundleDocumentTypes` / Android's `android.document_types`. Linux
        /// associates by **MIME type**, so each entry lists MIME types; they
        /// become the `.desktop` `MimeType=` list, and the `Exec=` line gains a
        /// `%F` field code so the opened file's path is passed as an argument
        /// (which the runtime forwards to the `app.openFile` JS channel). Unset
        /// → no `MimeType=` line and a bare `Exec=` (launcher-only), byte-for-
        /// byte as before.
        ///
        /// ```json
        /// "linux": { "document_types": [{ "mime_types": ["image/png", "application/pdf"] }] }
        /// ```
        public var documentTypes: [MimeDocumentType]?
        /// Directories holding native libraries this app vendors itself —
        /// anything the platform doesn't ship and swift-pwa doesn't resolve for
        /// you (the reported case: SQLite, built per ABI, for GRDB). Each is
        /// put on the link step's library search path, and the shared libraries
        /// in it are staged into the app so it doesn't link cleanly and then
        /// die at load.
        ///
        /// The alternative an app is otherwise left with — a `-L` in
        /// `unsafeFlags` — poisons dependency resolution for anything that
        /// depends on the package, and a global `LIBRARY_PATH` / `LIB` no
        /// longer reaches the link step at all under Swift 6.4's `swiftbuild`
        /// engine. See ``NativeLibrarySearch``.
        ///
        /// Paths are relative to the project root (the directory holding
        /// `pwa.json`); an absolute path is used as given. Everything in the
        /// directory is staged, not just what the built binary's `DT_NEEDED`
        /// list names — that list misses anything the app `dlopen`s, and the
        /// miss only surfaces at runtime.
        ///
        /// The `.so` files are handed to `linuxdeploy --library`, so they land
        /// in the AppImage's `usr/lib` with the runtime path already set.
        ///
        /// ```json
        /// "linux": { "native_library_dirs": ["Vendor/sqlite/linux-x86_64"] }
        /// ```
        public var nativeLibraryDirs: [String]?
        /// Directories holding the **headers** for the libraries this app
        /// vendors — the other half of ``nativeLibraryDirs``, and the half the
        /// build reaches first. Each goes on the header search path of every C
        /// compile and clang-module build in the package (`-Xcc -I`), which is
        /// what lets a C shim's `#include <sqlite3.h>` resolve. Without it the
        /// build dies at the first Swift module importing that shim, long
        /// before any link step — so an app that could declare only the library
        /// half couldn't vendor anything with an API at all.
        ///
        /// A separate key rather than something ``nativeLibraryDirs`` implies,
        /// because the two are genuinely different search paths: a header is
        /// architecture-independent and the library usually isn't, so they sit
        /// in different directories in the layout this was reported against.
        ///
        /// Paths are relative to the project root (the directory holding
        /// `pwa.json`); an absolute path is used as given. Nothing is staged
        /// into the app — a header is a build-time input, and only the
        /// libraries have to travel.
        ///
        /// A global `CPATH` is not the alternative: Swift 6.4's `swiftbuild`
        /// engine doesn't forward it to the compile task, the same way it
        /// stopped forwarding `LIBRARY_PATH` to the link task (#219, #238).
        /// See ``NativeLibrarySearch``.
        ///
        /// ```json
        /// "linux": { "native_include_dirs": ["Vendor/sqlite/include"] }
        /// ```
        public var nativeIncludeDirs: [String]?
    }

    /// One MIME-based document-type entry (Linux / Android share the shape).
    public struct MimeDocumentType: Codable, Sendable, Equatable {
        public var mimeTypes: [String]
        public init(mimeTypes: [String]) { self.mimeTypes = mimeTypes }
    }

    /// Windows-specific configuration.
    public struct WindowsSection: Codable, Sendable, Equatable {
        /// File types this app opens. Windows associates by **file extension**
        /// (not MIME type), so each entry lists extensions. For an **MSIX**
        /// build they become a `<uap:FileTypeAssociation>` extension in the
        /// generated `AppxManifest.xml` (the OS registers the association on
        /// install); for a **portable** `.exe` the bundler emits
        /// `register-file-types.cmd` / `unregister-file-types.cmd` next to the
        /// exe (a portable app has no installer, so the user runs the script
        /// once to write the `HKCU\Software\Classes` entries pointing at the
        /// exe's current location). Either way an opened file's path reaches
        /// the `app.openFile` JS channel via the launch-argv scan. Unset → no
        /// association (launcher-only), output byte-for-byte as before.
        ///
        /// ```json
        /// "windows": { "document_types": [{ "extensions": [".foo", ".bar"], "name": "MyApp Document" }] }
        /// ```
        public var documentTypes: [ExtensionDocumentType]?
        /// Icon source for this target, overriding the top-level ``icon``.
        /// See ``PWAManifest/icon(for:)`` for why per-target artwork is
        /// sometimes unavoidable.
        public var icon: IconArt?
        /// Directories holding native libraries this app vendors itself —
        /// anything the platform doesn't ship and swift-pwa doesn't resolve for
        /// you (the reported case: SQLite, built per ABI, for GRDB). Each is
        /// put on the link step's library search path, and the shared libraries
        /// in it are staged into the app so it doesn't link cleanly and then
        /// die at load.
        ///
        /// The alternative an app is otherwise left with — a `-L` in
        /// `unsafeFlags` — poisons dependency resolution for anything that
        /// depends on the package, and a global `LIBRARY_PATH` / `LIB` no
        /// longer reaches the link step at all under Swift 6.4's `swiftbuild`
        /// engine. See ``NativeLibrarySearch``.
        ///
        /// Paths are relative to the project root (the directory holding
        /// `pwa.json`); an absolute path is used as given. Everything in the
        /// directory is staged, not just what the built binary's `DT_NEEDED`
        /// list names — that list misses anything the app `dlopen`s, and the
        /// miss only surfaces at runtime.
        ///
        /// The `.dll` files are copied next to the `.exe` (and into the MSIX),
        /// which is where Windows' loader looks first.
        ///
        /// ```json
        /// "windows": { "native_library_dirs": ["Vendor/sqlite/windows-x64"] }
        /// ```
        public var nativeLibraryDirs: [String]?
        /// Directories holding the **headers** for the libraries this app
        /// vendors — the other half of ``nativeLibraryDirs``, and the half the
        /// build reaches first. Each goes on the header search path of every C
        /// compile and clang-module build in the package (`-Xcc -I`), which is
        /// what lets a C shim's `#include <sqlite3.h>` resolve. Without it the
        /// build dies at the first Swift module importing that shim, long
        /// before any link step — so an app that could declare only the library
        /// half couldn't vendor anything with an API at all.
        ///
        /// A separate key rather than something ``nativeLibraryDirs`` implies,
        /// because the two are genuinely different search paths: a header is
        /// architecture-independent and the library usually isn't, so they sit
        /// in different directories in the layout this was reported against.
        ///
        /// Paths are relative to the project root (the directory holding
        /// `pwa.json`); an absolute path is used as given. Nothing is staged
        /// into the app — a header is a build-time input, and only the
        /// libraries have to travel.
        ///
        /// A global `CPATH` is not the alternative: Swift 6.4's `swiftbuild`
        /// engine doesn't forward it to the compile task, the same way it
        /// stopped forwarding `LIBRARY_PATH` to the link task (#219, #238).
        /// See ``NativeLibrarySearch``.
        ///
        /// ```json
        /// "windows": { "native_include_dirs": ["Vendor/sqlite/include"] }
        /// ```
        public var nativeIncludeDirs: [String]?
        public init(
            documentTypes: [ExtensionDocumentType]? = nil,
            icon: IconArt? = nil,
            nativeLibraryDirs: [String]? = nil,
            nativeIncludeDirs: [String]? = nil
        ) {
            self.documentTypes = documentTypes
            self.icon = icon
            self.nativeLibraryDirs = nativeLibraryDirs
            self.nativeIncludeDirs = nativeIncludeDirs
        }
    }

    /// One extension-based document-type entry (Windows).
    public struct ExtensionDocumentType: Codable, Sendable, Equatable {
        /// Extensions to associate — with or without the leading dot
        /// (`".foo"` or `"foo"`); the generators normalize to a lowercase,
        /// dot-prefixed form.
        public var extensions: [String]
        /// Optional human-readable name for the file type (the MSIX
        /// association group name is derived from it, and it seeds the
        /// portable-exe ProgID description). Defaults derived from the app.
        public var name: String?
        /// Optional MIME content type recorded on the association.
        public var contentType: String?
        public init(extensions: [String], name: String? = nil, contentType: String? = nil) {
            self.extensions = extensions
            self.name = name
            self.contentType = contentType
        }
    }

    /// Android-specific configuration. Defaults are aggressive — the
    /// generated Gradle scaffold targets API 36 (min 28) and includes
    /// only the ABIs the host can build natively. Anything not set
    /// falls back to a sensible value derived from the top-level
    /// fields (package id from `id`, label from `name`, etc.).
    ///
    /// Example:
    /// ```json
    /// "android": {
    ///   "package_id": "com.example.hello",
    ///   "min_sdk": 28,
    ///   "target_sdk": 36,
    ///   "abis": ["arm64-v8a", "x86_64"],
    ///   "version_code": 1
    /// }
    /// ```
    public struct AndroidSection: Codable, Sendable, Equatable {
        /// Java-style package id baked into `applicationId` and the
        /// `package` attribute on the generated `AndroidManifest.xml`.
        /// Defaults to the top-level `id` if it already looks like a
        /// package id (contains a dot); otherwise to
        /// `dev.swiftpwa.<id>`.
        public var packageId: String?
        /// Icon source for the Android build, overriding the top-level
        /// ``icon``. `tinted` art makes the launcher icon an adaptive icon
        /// with a themed layer; see ``IconArt``.
        public var icon: IconArt?
        /// Minimum SDK the generated Gradle scaffold accepts, *and*
        /// the API level the cross-compile triple is built against.
        /// Defaults to 28 (Android 9) — the floor of the Swift
        /// Android SDK 6.2 distribution (the older API 24 floor was
        /// dropped in that release). Values below 28 are clamped
        /// when constructing the cross-compile triple, with a
        /// printed warning, since SwiftPM would otherwise silently
        /// resolve to the wrong-arch resource path.
        public var minSdk: Int?
        /// Target SDK declared in the manifest. Defaults to 36
        /// (Android 16) — the current Play Store minimum. The build says
        /// so when this is lower.
        public var targetSdk: Int?
        /// ABIs to include in `jniLibs/`. Defaults to
        /// `["arm64-v8a", "x86_64"]`. The CLI errors out if the host
        /// toolchain can't produce a `.so` for any listed ABI; the
        /// caller can drop entries to scope down to whatever they
        /// have.
        public var abis: [String]?
        /// `versionCode` for the manifest. Defaults to 1 if unset;
        /// production apps should bump this with each release. The
        /// human-readable `versionName` comes from the top-level
        /// `version`.
        public var versionCode: Int?
        /// File types this app opens, used to generate `ACTION_VIEW` /
        /// `ACTION_SEND` intent-filters on the launcher activity so the app
        /// appears in Android's "Open with" / share sheet. The Android
        /// counterpart to Apple's `CFBundleDocumentTypes` (declared there via
        /// the `ios`/`macos` `info_plist` passthrough). When a user opens a
        /// matching file, its `content://` URI is delivered to JS on the
        /// `app.openFile` event channel (read it with `fs.readBinary`). Unset
        /// → no association (the app only opens from the launcher).
        ///
        /// ```json
        /// "android": { "document_types": [{ "mime_types": ["image/png", "image/jpeg"] }] }
        /// ```
        public var documentTypes: [DocumentType]?
        /// Network policy for the generated app. Currently just an opt-in
        /// cleartext (plain-`http://`) allow-list for talking to LAN
        /// appliances / dev servers (e.g. a local ComfyUI). See
        /// ``NetworkSection``.
        public var network: NetworkSection?
        /// Android permission names emitted **verbatim** as extra
        /// `<uses-permission>` entries in the generated manifest.
        ///
        /// The top-level `permissions` block declares capabilities the *web
        /// platform* has a name for — camera, microphone, geolocation — and
        /// each maps onto whatever the platform calls it. This is the other
        /// half: a permission that exists only on Android, which that mapping
        /// therefore can't reach. `MANAGE_EXTERNAL_STORAGE` is the case that
        /// prompted it — an app that reads folders the user points it at, by
        /// path, needs All-files access and had no way to ask for it (#214).
        /// Editing the generated `AndroidManifest.xml` doesn't survive: the
        /// next `swift-pwa build` regenerates the file.
        ///
        /// Emitted as given, after the built-in and web-derived entries, with
        /// duplicates dropped. Declaring a permission grants nothing on its own
        /// — a *dangerous* or *special* permission still needs its runtime
        /// request (for All-files access, the
        /// `ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION` hand-off to
        /// Settings). Some permissions carry store-policy consequences, which
        /// is the app's call to make and not a reason the manifest can't
        /// express them.
        ///
        /// ```json
        /// "android": { "permissions": ["android.permission.MANAGE_EXTERNAL_STORAGE"] }
        /// ```
        public var permissions: [String]?
        /// Directories holding native libraries this app vendors itself —
        /// anything the platform doesn't ship and swift-pwa doesn't resolve for
        /// you (the reported case: SQLite, built per ABI, for GRDB). Each is
        /// put on the link step's library search path, and the shared libraries
        /// in it are staged into the app so it doesn't link cleanly and then
        /// die at load.
        ///
        /// The alternative an app is otherwise left with — a `-L` in
        /// `unsafeFlags` — poisons dependency resolution for anything that
        /// depends on the package, and a global `LIBRARY_PATH` / `LIB` no
        /// longer reaches the link step at all under Swift 6.4's `swiftbuild`
        /// engine. See ``NativeLibrarySearch``.
        ///
        /// Paths are relative to the project root (the directory holding
        /// `pwa.json`); an absolute path is used as given. Everything in the
        /// directory is staged, not just what the built binary's `DT_NEEDED`
        /// list names — that list misses anything the app `dlopen`s, and the
        /// miss only surfaces at runtime.
        ///
        /// **`<abi>` is substituted** with each ABI being built, which is what
        /// makes a multi-ABI build expressible: the bundler links every ABI in
        /// one process, so a single global search path could only ever carry
        /// one ABI's copy. The staged `.so` files land in `jniLibs/<abi>/`
        /// beside the app's own.
        ///
        /// ```json
        /// "android": { "native_library_dirs": ["Vendor/sqlite/<abi>"] }
        /// ```
        public var nativeLibraryDirs: [String]?
        /// Directories holding the **headers** for the libraries this app
        /// vendors — the other half of ``nativeLibraryDirs``, and the half the
        /// build reaches first. Each goes on the header search path of every C
        /// compile and clang-module build in the package (`-Xcc -I`), which is
        /// what lets a C shim's `#include <sqlite3.h>` resolve. Without it the
        /// build dies at the first Swift module importing that shim, long
        /// before any link step — so an app that could declare only the library
        /// half couldn't vendor anything with an API at all.
        ///
        /// A separate key rather than something ``nativeLibraryDirs`` implies,
        /// because the two are genuinely different search paths: a header is
        /// architecture-independent and the library usually isn't, so they sit
        /// in different directories in the layout this was reported against.
        ///
        /// Paths are relative to the project root (the directory holding
        /// `pwa.json`); an absolute path is used as given. Nothing is staged
        /// into the app — a header is a build-time input, and only the
        /// libraries have to travel.
        ///
        /// **`<abi>` is substituted** here too, for the uncommon layout where
        /// the headers really are per-ABI — refusing it on one key and
        /// accepting it on its sibling is the kind of asymmetry nobody guesses
        /// right.
        ///
        /// A global `CPATH` is not the alternative: Swift 6.4's `swiftbuild`
        /// engine doesn't forward it to the compile task, the same way it
        /// stopped forwarding `LIBRARY_PATH` to the link task (#219, #238).
        /// See ``NativeLibrarySearch``.
        ///
        /// ```json
        /// "android": { "native_include_dirs": ["Vendor/sqlite/include"] }
        /// ```
        public var nativeIncludeDirs: [String]?
        public init(
            packageId: String? = nil,
            minSdk: Int? = nil,
            targetSdk: Int? = nil,
            abis: [String]? = nil,
            versionCode: Int? = nil,
            signing: AndroidSigningSection? = nil,
            documentTypes: [DocumentType]? = nil,
            network: NetworkSection? = nil,
            permissions: [String]? = nil,
            nativeLibraryDirs: [String]? = nil,
            nativeIncludeDirs: [String]? = nil
        ) {
            self.packageId = packageId
            self.minSdk = minSdk
            self.targetSdk = targetSdk
            self.abis = abis
            self.versionCode = versionCode
            self.signing = signing
            self.documentTypes = documentTypes
            self.network = network
            self.permissions = permissions
            self.nativeLibraryDirs = nativeLibraryDirs
            self.nativeIncludeDirs = nativeIncludeDirs
        }

        /// One `android.document_types` entry: a set of MIME types the app
        /// handles (`"image/png"`, `"application/pdf"`, `"image/*"`). Each
        /// becomes `<data android:mimeType="…"/>` in the generated
        /// intent-filters.
        public struct DocumentType: Codable, Sendable, Equatable {
            public var mimeTypes: [String]
            public init(mimeTypes: [String]) { self.mimeTypes = mimeTypes }
        }

        /// `android.network` — network policy knobs.
        ///
        /// Android blocks plain-`http://` (cleartext) traffic by default
        /// (`usesCleartextTraffic="false"`), which stops an app from reaching a
        /// local-network appliance such as a ComfyUI instance on
        /// `http://192.168.x.x:8188`. `cleartextDomains` opts specific hosts back
        /// in via a generated `res/xml/network_security_config.xml` whose
        /// `base-config` keeps cleartext **off** globally and permits it only for
        /// the listed hosts — the least-broad fix, and the shape least likely to
        /// draw app-store scrutiny (a blanket `usesCleartextTraffic="true"` is a
        /// known review flag, so it's deliberately not offered). Unset / empty ⇒
        /// the manifest is byte-for-byte unchanged (cleartext stays off).
        ///
        /// Entries are Android network-security-config **domains**: a concrete
        /// hostname (`"nas.local"`, `"192.168.1.50"`) or an mDNS-style suffix
        /// (`"*.local"` → the base domain `local` with `includeSubdomains`).
        /// Bare CIDR ranges aren't expressible in the config — list the concrete
        /// host(s) instead.
        ///
        /// ```json
        /// "android": { "network": { "cleartext_domains": ["nas.local", "192.168.1.50"] } }
        /// ```
        public struct NetworkSection: Codable, Sendable, Equatable {
            public var cleartextDomains: [String]?
            public init(cleartextDomains: [String]? = nil) { self.cleartextDomains = cleartextDomains }
        }

        /// Release signing configuration. When set, the generated
        /// `app/build.gradle.kts` declares a `signingConfigs.release`
        /// block referencing this keystore + alias and applies it to
        /// the `release` build type. Passwords are *not* stored here
        /// — the generated Gradle script reads them from the
        /// `SWIFT_PWA_ANDROID_STORE_PASSWORD` and
        /// `SWIFT_PWA_ANDROID_KEY_PASSWORD` environment variables and
        /// fails the configure step with a clear error if either is
        /// missing. CI machines set the two env vars before invoking
        /// `./gradlew assembleRelease`; dev machines can do the same
        /// in their shell profile or under an `op run` / `direnv`
        /// wrapper. See `docs/android-setup.md` for the wiring.
        public var signing: AndroidSigningSection?
    }

    /// Release signing configuration referenced by the generated
    /// Gradle scaffold. Holds only the *non-secret* fields: the
    /// keystore path (relative to the project root, or absolute) and
    /// the alias inside it. Passwords are deliberately out of scope —
    /// `pwa.json` is checked in, so anything sensitive here would
    /// leak.
    public struct AndroidSigningSection: Codable, Sendable, Equatable {
        /// Path to the keystore file. Relative paths are resolved
        /// against the project root (the directory containing
        /// `pwa.json`). The bundler bakes the resolved absolute path
        /// into the generated `app/build.gradle.kts` so the Gradle
        /// project — which lives under `build/<name>-android/` and is
        /// regenerated on every `swift-pwa build` — doesn't need to
        /// know where the keystore physically lives.
        public var keystore: String
        /// Alias of the key inside the keystore. Required by
        /// `keytool -genkeypair` and matched verbatim by the generated
        /// `signingConfigs.release.keyAlias = "..."` line.
        public var keyAlias: String
        /// Keystore format. Defaults to `"jks"`. `"pkcs12"` is the
        /// `keytool` default since JDK 9 and is what most modern
        /// pipelines produce; both are accepted by the AGP signing
        /// task.
        public var storeType: String?
        /// Enable v1 (JAR) signature scheme. Defaults to true. Only
        /// relevant for distributions that need to install on devices
        /// older than API 24 (Android 7.0) — every newer Android
        /// release also accepts v2/v3, which the AGP task adds in
        /// parallel by default.
        public var v1SigningEnabled: Bool?
        /// Enable v2 (full APK) signature scheme. Defaults to true.
        /// AGP would set this on automatically; the field exists so
        /// pipelines that disable it for a niche reason (e.g. a third-
        /// party signing tool that re-signs only with v3+) can express
        /// that.
        public var v2SigningEnabled: Bool?

        public init(
            keystore: String,
            keyAlias: String,
            storeType: String? = nil,
            v1SigningEnabled: Bool? = nil,
            v2SigningEnabled: Bool? = nil
        ) {
            self.keystore = keystore
            self.keyAlias = keyAlias
            self.storeType = storeType
            self.v1SigningEnabled = v1SigningEnabled
            self.v2SigningEnabled = v2SigningEnabled
        }
    }

    /// Auto-updater configuration. Optional — apps that don't ship
    /// in-app updates (e.g. App Store / Mac App Store distribution,
    /// Microsoft Store MSIX) leave this section out. The runtime side
    /// (`UpdaterPlugin` + a backend `Updater`) is opt-in regardless;
    /// this section primarily configures the *publishing* side (CLI
    /// manifest signing, planned in v0.4) and documents the runtime's
    /// expected wiring.
    ///
    /// Example:
    /// ```json
    /// "updater": {
    ///   "endpoint": "https://updates.example.com/{{target}}/{{current_version}}",
    ///   "public_key": "RWQf6...",
    ///   "pubkey_algorithm": "ed25519",
    ///   "auto_check": true,
    ///   "check_interval_seconds": 21600,
    ///   "windows": { "install_mode": "passive" },
    ///   "linux":   { "appimage_strategy": "in_place" }
    /// }
    /// ```
    public struct UpdaterSection: Codable, Sendable, Equatable {
        /// HTTPS URL of the JSON manifest endpoint. May contain
        /// `{{target}}` and `{{current_version}}` placeholders.
        public var endpoint: String

        /// Base64 of the raw 32-byte Ed25519 public key. Required for
        /// macOS / Windows / Linux backends; ignored on iOS (where
        /// `itms-services://` validates the .ipa via Apple's signing
        /// chain). Minisign-format key parsing is a planned follow-up.
        public var publicKey: String?

        /// Signature algorithm. Only `"ed25519"` is supported today;
        /// the field exists so the schema can extend without a
        /// breaking change.
        public var pubkeyAlgorithm: String?

        /// Whether the runtime should poll on its own. Defaults to
        /// false — most apps want to drive checks from a menu item or
        /// foregrounding event rather than a timer.
        public var autoCheck: Bool?

        /// Polling cadence when `auto_check` is true.
        public var checkIntervalSeconds: Int?

        public var windows: WindowsUpdater?
        public var linux: LinuxUpdater?

        public struct WindowsUpdater: Codable, Sendable, Equatable {
            /// `"passive"` (no UI, no reboot prompts; default) or
            /// `"silent"` (no UI at all). Reserved for the Windows
            /// updater backend (pending in v0.4).
            public var installMode: String?
        }

        public struct LinuxUpdater: Codable, Sendable, Equatable {
            /// `"in_place"` (atomic-rename onto the running AppImage's
            /// path; default) or `"side_by_side"` (write next to the
            /// running AppImage and let the launcher pick it up next
            /// time). Reserved for the Linux updater backend (pending
            /// in v0.4).
            public var appimageStrategy: String?
        }
    }

    /// Build-lifecycle configuration. Optional — apps with no codegen /
    /// asset step leave it out.
    ///
    /// Example:
    /// ```json
    /// "build": { "prebuild": "node scripts/build-packs-index.mjs" }
    /// ```
    public struct BuildSection: Codable, Sendable, Equatable {
        /// A command run from the project root *before* `web/` is staged
        /// into the bundle, on every `swift-pwa build` (and therefore on
        /// every cloud release that calls it). Use it for the step that
        /// produces part of `web/` — a sprite-atlas packer, an esbuild /
        /// Tailwind pass, a generated index file. A non-zero exit aborts
        /// the build, so a half-baked `web/` never ships.
        ///
        /// It runs through the platform shell (`/bin/sh -c` on macOS /
        /// Linux, `cmd /c` on Windows), so the string can use pipes /
        /// redirection / `&&`. That also means it's host-shell-divergent:
        /// keep it to a portable invocation (`node …`, `npm run build`)
        /// if the same `pwa.json` drives a cross-platform CI matrix.
        /// Skip it for a fast local iteration with `build --skip-prebuild`.
        public var prebuild: String?

        /// A command run from the project root *after* the platform artifact
        /// is produced, on every `swift-pwa build`. Use it for an
        /// "after bundling" step the CLI doesn't do itself — patching the
        /// generated `Info.plist`, extra code-signing, emitting a checksum.
        /// The absolute path to the produced artifact (the `.app` / `.ipa` /
        /// `.AppImage` / Windows bundle dir / Android Gradle project) is
        /// passed in the **`SWIFT_PWA_ARTIFACT`** environment variable, and
        /// `SWIFT_PWA_TARGET` carries the target name. A non-zero exit fails
        /// the build. Same shell semantics as `prebuild`; skip it with
        /// `build --skip-postbuild`.
        public var postbuild: String?

        /// Directories served on the bundle origin under an app-chosen path
        /// prefix (e.g. `/packs`), so page JS can reference runtime-imported
        /// content with an origin-relative URL on every backend. On **desktop**
        /// `ctx.serveDirectory(_:at:)` is the imperative equivalent and is read
        /// at `configure()` time; on **Android** the `WebViewAssetLoader` is
        /// built at Activity-init (before any Swift runs), so mounts that must
        /// exist at startup have to be declared here — the bundler wires each
        /// into the generated Kotlin as an `addPathHandler`. See the
        /// content-packs design doc.
        ///
        /// ```json
        /// "build": { "serve": [ { "mount": "/packs", "from": "data/packs" } ] }
        /// ```
        public var serve: [ServeMount]?

        public init(prebuild: String? = nil, postbuild: String? = nil, serve: [ServeMount]? = nil) {
            self.prebuild = prebuild
            self.postbuild = postbuild
            self.serve = serve
        }
    }

    /// One served-directory declaration (see ``BuildSection/serve``).
    public struct ServeMount: Codable, Sendable, Equatable {
        /// The origin-relative path prefix page JS uses (e.g. `/packs`). Must
        /// not be the bundle root `/`.
        public var mount: String
        /// Source directory, relative to the per-app **data** dir by default
        /// (`data/packs` → `<dataDir>/packs`). A `cache/…` prefix roots it at
        /// the **cache** dir instead. These are the only two roots an Android
        /// app can serve from without a runtime path.
        public var from: String

        public init(mount: String, from: String) {
            self.mount = mount
            self.from = from
        }
    }

    public static func load(from url: URL) throws -> PWAManifest {
        // `Data(contentsOf: fileURL)` is unreliable on swift-corelibs-
        // foundation under Windows: the file URL is routed through a
        // URL-loading path that returns NSCocoaError 260 ("file
        // doesn't exist") even when the file does exist. Read via
        // path string for `file://` URLs to go straight through
        // `CreateFileW` / `fopen` — works identically on every host.
        // (Apple Foundation's `Data(contentsOf:)` is fine, but
        // routing the same way there too keeps the behavior uniform.)
        let data: Data
        if url.isFileURL {
            guard let bytes = FileManager.default.contents(atPath: url.path) else {
                throw NSError(
                    domain: NSCocoaErrorDomain,
                    code: 260,
                    userInfo: [
                        NSFilePathErrorKey: url.path,
                        NSLocalizedDescriptionKey: "Couldn't read pwa.json at \(url.path)"
                    ]
                )
            }
            data = bytes
        } else {
            data = try Data(contentsOf: url)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(PWAManifest.self, from: data)
    }

    public func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        try encoder.encode(self).write(to: url)
    }
}

/// A JSON value of arbitrary shape, used for the `info_plist` passthrough
/// (see ``PWAManifest/MacOSSection/infoPlist``). Codable so it rides along
/// in the manifest; `plistValue` lowers it to the `Any` graph
/// `PropertyListSerialization` accepts.
///
/// Note: `pwa.json` is decoded with `.convertFromSnakeCase`, which is a
/// no-op for keys that contain no underscores — i.e. every conventional
/// CamelCase Info.plist key (`NSAppTransportSecurity`, `CFBundleURLTypes`)
/// passes through unchanged. Avoid underscores in passthrough keys.
public enum JSONValue: Codable, Sendable, Equatable {
    case string(String)
    case bool(Bool)
    case int(Int)
    case double(Double)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            // Bool before Int: JSON `true`/`false` decode as Bool, numbers don't.
            self = .bool(b)
        } else if let i = try? c.decode(Int.self) {
            self = .int(i)
        } else if let d = try? c.decode(Double.self) {
            self = .double(d)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else if let o = try? c.decode([String: JSONValue].self) {
            self = .object(o)
        } else {
            throw DecodingError.dataCorruptedError(
                in: c, debugDescription: "Unsupported JSON value in pwa.json passthrough"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case let .string(s): try c.encode(s)
        case let .bool(b): try c.encode(b)
        case let .int(i): try c.encode(i)
        case let .double(d): try c.encode(d)
        case let .array(a): try c.encode(a)
        case let .object(o): try c.encode(o)
        case .null: try c.encodeNil()
        }
    }

    /// The `Any` graph for `PropertyListSerialization`. `.null` has no
    /// plist representation, so a null leaf is dropped by the caller.
    public var plistValue: Any? {
        switch self {
        case let .string(s): s
        case let .bool(b): b
        case let .int(i): i
        case let .double(d): d
        case let .array(a): a.compactMap(\.plistValue)
        case let .object(o): o.reduce(into: [String: Any]()) { acc, kv in
                if let v = kv.value.plistValue { acc[kv.key] = v }
            }
        case .null: nil
        }
    }
}
