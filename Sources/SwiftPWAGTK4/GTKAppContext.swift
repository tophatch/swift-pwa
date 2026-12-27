#if os(Linux)
    import CGtk4Shim
    import Foundation
    import SwiftPWACore

    @MainActor
    public final class GTKAppContext: AppContext {
        public static let shared = GTKAppContext()

        public let registry = CommandRegistry()
        public let assetProvider = AssetProvider()
        public let events = EventBus()
        public let permissions = PermissionPolicy()
        public let externalURLs = ExternalURLPolicy()

        /// The platform pieces a plugin can pick up without the app naming a
        /// backend type (see ``AppContext/urlOpener``). Linux has no OS
        /// authorization browser — no `ASWebAuthenticationSession` equivalent
        /// exists across desktops — so a sign-in there opens the default
        /// browser and catches the redirect on loopback.
        public let urlOpener: (any URLOpener)? = GTKURLOpener()
        /// Stored to satisfy ``AppContext``; this backend never reads it.
        /// macOS is the only platform where an app outlives its windows —
        /// see ``LastWindowClosedPolicy``.
        public var lastWindowClosed: LastWindowClosedPolicy = .reopen
        public private(set) var windows: [WindowID: any Window] = [:]
        /// Serves this app's files to WebKitGTK's media player, which can't read
        /// `pwa://` (#349, see ``LoopbackMediaServer``). Started by the first
        /// window that shows bundled content and kept for the app's life.
        private var mediaServer: LoopbackMediaServer?
        private var mediaServerFailed = false
        public var pendingExitCode: Int32?
        private var installedPlugins: Set<String> = []

        /// The owned `GMainLoop*` driven by `GTKAppRuntime.run`. GTK4
        /// dropped `gtk_main()` / `gtk_main_quit()`, so we manage the
        /// loop ourselves and keep a handle so `quit()` can stop it.
        private var mainLoop: OpaquePointer?

        /// Where this window's `bridge.js` sends media on the app's origin, or
        /// nil when the window shows remote content (which has no such media)
        /// or the server couldn't start.
        func mediaRoute(for content: WindowContent) -> BridgeScript.MediaRoute? {
            guard case .bundled = content else { return nil }
            if mediaServer == nil, !mediaServerFailed {
                do {
                    mediaServer = try LoopbackMediaServer.start(provider: assetProvider)
                } catch {
                    // A real boundary — a socket. The app still runs; only its
                    // served <video> and <audio> won't load, so say which.
                    mediaServerFailed = true
                    RuntimeDiagnostics.emit(
                        "swift-pwa: couldn't start the loopback media server (\(error)); "
                            + "<video> and <audio> served from the app won't load in this run."
                    )
                }
            }
            return mediaServer.map {
                BridgeScript.MediaRoute(base: $0.baseURL, origin: "\(assetProvider.scheme)://\(assetProvider.host)")
            }
        }

        private init() {
            use(WindowPlugin())
            use(SelectionPlugin())
            use(PlatformInfoPlugin())
            use(SystemPlugin(urlOpener: GTKURLOpener()))
            use(AppPlugin())
            use(PermissionsPlugin())
            use(EventsPlugin())
            // Backs the `navigator.audioSession` polyfill. Records the type and
            // reports it; it drives no platform mechanism, because this one has
            // none an embedder can reach — the playing stream belongs to the
            // webview's own process, and session policy here is set per stream
            // by its creator. See `RecordingAudioSession` for the measurements.
            use(AudioSessionPlugin(RecordingAudioSession()))
            use(ClipboardPlugin(SystemClipboard()))
            // Backs the `navigator.vibrate` fill: WebKitGTK has no Vibration
            // API, and a Linux desktop has nothing to vibrate.
            use(HapticsPlugin(NoHaptics()))
        }

        @discardableResult
        public func createWindow(_ config: WindowConfig) throws -> any Window {
            // GTK4 restores size but not position: it never emits `.didMove`
            // and ignores `config.origin` (the compositor owns placement), so
            // no `x`/`y` is ever saved and `restore` only seeds the size.
            let effective = WindowStateStore.shared.restore(config)
            let win = try GTKWindow(config: effective, app: self)
            WindowStateStore.shared.track(win, config: effective)
            windows[win.id] = win
            return win
        }

        public func use(_ plugin: any Plugin) {
            let name = type(of: plugin).pluginName
            guard installedPlugins.insert(name).inserted else { return }
            plugin.register(into: registry, app: self)
        }

        public func window(_ id: WindowID) -> (any Window)? { windows[id] }

        public func quit(exitCode: Int32) {
            quit(exitCode: exitCode, reason: .quit)
        }

        /// Quit once every window's page has finished and the app's
        /// `beforeClose` handlers have run, within ``CloseBudget/quit`` (#281).
        func quit(exitCode: Int32, reason: CloseReason) {
            pendingExitCode = exitCode
            guard Self.isLoopRunning else {
                if let loop = mainLoop { g_main_loop_quit(loop) }
                return
            }
            guard !quitting else { return }
            quitting = true
            Task { @MainActor in
                await Closing.beforeQuit(self, reason: reason)
                if let loop = mainLoop { g_main_loop_quit(loop) }
            }
        }

        private var quitting = false
        private var terminationSource: (any DispatchSourceSignal)?

        /// Whether the GMainLoop is running, which is what any deferred close
        /// or quit needs: the work it waits on is scheduled onto that loop.
        static var isLoopRunning: Bool {
            guard let loop = shared.mainLoop else { return false }
            return g_main_loop_is_running(loop) != 0
        }

        /// SIGTERM — a session ending, `systemd` stopping a unit, `kill` — goes
        /// through the same quit as Ctrl+Q, with reason `.system`, instead of
        /// ending the process where it stands. Delivered on the main queue,
        /// which the GMainLoop drains.
        func installTerminationHandler() {
            signal(SIGTERM, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.quit(exitCode: 0, reason: .system) }
            }
            source.resume()
            terminationSource = source
        }

        func windowDidClose(_ id: WindowID) {
            windows.removeValue(forKey: id)
            // Linux convention: closing the last window terminates the
            // app (unlike Mac, where the menu bar lingers).
            if windows.isEmpty {
                // Flush any debounced window geometry before the loop tears
                // down — the async `.didClose` handler may not get to run.
                WindowStateStore.shared.flushNow()
                quit(exitCode: pendingExitCode ?? 0)
            }
        }

        // MARK: - Lifecycle hooks called by GTKAppRuntime

        func installMainLoop() {
            mainLoop = g_main_loop_new(nil, gboolean(0))
        }

        func runMainLoop() {
            guard let loop = mainLoop else { return }
            g_main_loop_run(loop)
            g_main_loop_unref(loop)
            mainLoop = nil
        }
    }
#endif
