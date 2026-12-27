#if os(Windows)
    import CWebView2Shim
    import Foundation
    import SwiftPWACore
    import WinSDK

    /// Win32 + WebView2 implementation of `Window`.
    ///
    /// Lifecycle:
    ///
    ///  1. `CreateWindowExW` — owned HWND with our class.
    ///  2. `WebView2Adapter.attach` — async; spins up a controller,
    ///     wires the bridge user-script, subscribes to web messages,
    ///     and registers a `pwa://` resource interceptor for bundled
    ///     content. We pump messages until it reports ready, mirroring
    ///     the WebKitGTK adapter's synchronous-feel API.
    ///  3. `BridgeRuntime.start` — once the adapter is ready, the
    ///     bridge can pump frames into the registry.
    ///
    /// Threading: `Window` requires `@MainActor`. We're created from
    /// the `configure` closure which runs on the UI thread, so the
    /// init runs there. Win32 messages dispatched into `wndProc` also
    /// fire on the UI thread (DispatchMessageW invokes synchronously).
    @MainActor
    public final class Win32Window: Window {
        public let id = WindowID()
        public let webView: any PWAWebView

        private let hwnd: HWND

        /// Internal accessor for sibling backend code (e.g. `SystemDialog`)
        /// that needs to parent a Win32 dialog onto this window.
        var nativeHwnd: HWND {
            hwnd
        }
        private let adapter: WebView2Adapter
        private let bridge: BridgeRuntime
        private weak var app: WindowsAppContext?
        private var titleStorage: String
        // `Foundation.UUID` because the WinSDK overlay re-exports a
        // `UUID` typealias for `_GUIDDef`; bare `UUID` is ambiguous.
        private var continuations: [Foundation.UUID: AsyncStream<WindowEvent>.Continuation] = [:]
        private var lastSize: Size = .zero
        private var lastPosition: Point = .zero
        /// What `setFullscreen` asked for — the state `isFullscreen` reports.
        private var fullscreen = false
        /// The page's `requestFullscreen()`, which takes the window with it.
        private var elementFullscreen = false
        private var frameIsFullscreen = false
        private var savedPlacement: WINDOWPLACEMENT?
        private var savedStyle: LONG_PTR = 0
        /// The page's departure, started by the first of a close or a quit to
        /// reach this window; the other one awaits the same work.
        private var preparation: Task<Void, Never>?
        private var closeRequested = false
        private var didEmitWillClose = false

        // Window class atom — registered lazily on first window. The
        // class holds the wndProc that routes messages back into Swift.
        // `nonisolated(unsafe)` because the static var is mutable
        // global state guarded by the "always called from the UI
        // thread during init" invariant.
        private nonisolated(unsafe) static var classAtom: ATOM = 0
        private static let className: [WCHAR] = "SwiftPWAWindow".utf16.map { WCHAR($0) } + [0]

        public init(
            config: WindowConfig,
            app: WindowsAppContext,
            environment: OpaquePointer
        ) throws {
            Self.registerClassIfNeeded()
            titleStorage = config.title

            // Style: standard overlapped window plus `WS_CLIPCHILDREN`.
            // Without `WS_CLIPCHILDREN`, the parent's WM_ERASEBKGND
            // paints `hbrBackground` (system white) over the entire
            // client area — including where the WebView2 child HWND
            // is rendering — so the page is correctly loaded but
            // invisible. Setting the flag tells GDI to skip the
            // child rectangles. Microsoft's WebView2 samples all
            // do this.
            //
            // Resizable maps to the presence of `WS_THICKFRAME` +
            // `WS_MAXIMIZEBOX`.
            var style = DWORD(WS_OVERLAPPEDWINDOW) | DWORD(WS_CLIPCHILDREN)
            if !config.resizable {
                style &= ~DWORD(WS_THICKFRAME | WS_MAXIMIZEBOX)
            }

            let titleW = config.title.utf16.map { WCHAR($0) } + [0]
            // Initial size: convert from DIPs (the unit the cross-
            // platform `WindowConfig` uses) to physical pixels, against
            // the primary monitor's DPI. Per-Monitor V2 awareness means
            // the OS will reset us to the actual monitor's DPI as soon
            // as the window is positioned, raising `WM_DPICHANGED` if
            // they differ — `handle(...)` accepts the OS-suggested
            // rect from there.
            let initialDpi = primaryMonitorDpi()
            let initialW = Int32((config.size.width * Double(initialDpi) / 96.0).rounded())
            let initialH = Int32((config.size.height * Double(initialDpi) / 96.0).rounded())
            // A remembered / explicit initial position (DIPs → physical px);
            // otherwise let the OS place the window. `WM_DPICHANGED` still
            // reconciles the size/position if the target monitor's DPI differs.
            let initialX: Int32
            let initialY: Int32
            if DriverBackground.isRequested {
                // A backgrounded driven run: off screen, so a suite that
                // launches one app per test file doesn't take over the
                // machine. Windows places a window wherever it's asked —
                // there's no constraining to a monitor, unlike AppKit, and no
                // clamping by a window manager, unlike GTK.
                let parked = DriverBackground.parkedOrigin
                initialX = Int32((parked.x * Double(initialDpi) / 96.0).rounded())
                initialY = Int32((parked.y * Double(initialDpi) / 96.0).rounded())
                lastPosition = parked
            } else if let origin = config.origin {
                initialX = Int32((origin.x * Double(initialDpi) / 96.0).rounded())
                initialY = Int32((origin.y * Double(initialDpi) / 96.0).rounded())
                lastPosition = origin
            } else {
                initialX = Int32(CW_USEDEFAULT)
                initialY = Int32(CW_USEDEFAULT)
            }
            let hwndOpt: HWND? = titleW.withUnsafeBufferPointer { titlePtr in
                Self.className.withUnsafeBufferPointer { classPtr in
                    CreateWindowExW(
                        // `WS_EX_TOOLWINDOW` for a backgrounded driven run:
                        // no taskbar button and no Alt+Tab entry, the Windows
                        // counterpart of taking macOS's `.accessory` policy.
                        // A suite launching one app per test file shouldn't
                        // leave thirty-seven buttons in the taskbar for the
                        // length of the run.
                        DriverBackground.isRequested ? DWORD(WS_EX_TOOLWINDOW) : 0,
                        classPtr.baseAddress,
                        titlePtr.baseAddress,
                        style,
                        initialX, initialY,
                        initialW, initialH,
                        nil, nil,
                        GetModuleHandleW(nil),
                        nil
                    )
                }
            }
            guard let hwnd = hwndOpt else {
                throw BridgeError(
                    code: BridgeError.handler,
                    message: "CreateWindowExW failed (\(GetLastError()))"
                )
            }
            self.hwnd = hwnd
            self.app = app

            let adapter = try WebView2Adapter(
                environment: environment,
                parent: hwnd,
                content: config.content,
                backgroundColor: config.backgroundColor,
                sharedProvider: app.assetProvider,
                permissions: app.permissions,
                externalURLs: app.externalURLs
            )
            self.adapter = adapter
            webView = adapter

            bridge = BridgeRuntime(
                webView: adapter,
                registry: app.registry,
                windowID: id,
                app: app
            )

            // Stash a back-reference on the HWND so wndProc can find
            // us. Must run after every stored property is initialized
            // — `Unmanaged.passUnretained(self)` counts as a `self`
            // use that the compiler refuses on a partially-initialized
            // instance. We use GWLP_USERDATA; SetWindowLongPtr returns
            // the previous value (0 here).
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            _ = SetWindowLongPtrW(hwnd, GWLP_USERDATA, LONG_PTR(Int(bitPattern: selfPtr)))

            // Pump the message loop until the WebView2 controller is
            // ready. The adapter posts back to MainThread when its
            // async creation chain completes.
            adapter.pumpUntilReady()
            adapter.observeElementFullscreen { [weak self] on in
                self?.elementFullscreen = on
                self?.updateFullscreenFrame()
            }
            // A finger on the touch screen, for selection-handle drags the
            // page can't see (`selection.subscribe`).
            RawTouchScreen.shared.start()
            bridge.start()
            adapter.load(config.content)
            adapter.fitTo(client: clientRect())

            lastSize = config.size
            if config.fullscreen { setFullscreen(true) }
            if config.visibleOnLaunch { showAndActivate() }
        }

        // MARK: - Win32 message routing

        private static func registerClassIfNeeded() {
            guard classAtom == 0 else { return }
            var wc = WNDCLASSEXW()
            wc.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.size)
            wc.style = UINT(CS_HREDRAW | CS_VREDRAW)
            wc.lpfnWndProc = swiftPWAWndProc
            wc.hInstance = GetModuleHandleW(nil)
            wc.hCursor = LoadCursorW(nil, IDC_ARROW_W)
            // No background brush. WebView2 renders via DirectComposition
            // (not GDI), so its visual sits on top of the HWND surface;
            // an `hbrBackground = COLOR_WINDOW+1` would paint white over
            // the same pixels every WM_ERASEBKGND. Leaving the brush
            // null means GDI doesn't erase the background — there's a
            // brief moment between `ShowWindow` and the first WebView2
            // paint where uninitialized pixels could show, but in
            // practice the controller is already live by the time we
            // show the window.
            wc.hbrBackground = nil
            classAtom = className.withUnsafeBufferPointer { name in
                wc.lpszClassName = name.baseAddress
                return RegisterClassExW(&wc)
            }
            if classAtom == 0 {
                fatalError("swift-pwa: RegisterClassExW failed (\(GetLastError()))")
            }
        }

        /// Called by `swiftPWAWndProc` once it has resolved the back-ref.
        /// Returns `true` to indicate the message was handled and no
        /// further processing is needed; `false` to fall through to
        /// `DefWindowProcW`.
        @discardableResult
        func handle(message: UINT, wParam: WPARAM, lParam: LPARAM) -> Bool {
            switch Int32(message) {
            case WM_SIZE:
                // LOWORD/HIWORD of lParam are the new client extents in
                // *physical* pixels. Convert to DIPs before exposing
                // them on the cross-platform `Size` API.
                let scale = dpiScale()
                let packed = packedWords(lParam)
                let w = Double(LOWORD(packed)) / scale
                let h = Double(HIWORD(packed)) / scale
                let size = Size(width: w, height: h)
                if size != lastSize {
                    lastSize = size
                    emit(.didResize(size))
                }
                adapter.fitTo(client: clientRect())
                return true
            case WM_MOVE:
                // **Signed** shorts, unlike `WM_SIZE`'s extents: a window on a
                // monitor left of or above the primary one has negative
                // coordinates, and reading them unsigned reported -100 as
                // 65436. Found by parking a window off screen for a
                // backgrounded driven run, but it is the ordinary
                // multi-monitor case that meets it.
                let scale = dpiScale()
                let packed = packedWords(lParam)
                let x = Double(Int16(bitPattern: LOWORD(packed))) / scale
                let y = Double(Int16(bitPattern: HIWORD(packed))) / scale
                let pos = Point(x: x, y: y)
                if pos != lastPosition {
                    lastPosition = pos
                    emit(.didMove(pos))
                }
                return true
            case WM_DPICHANGED:
                // Per-Monitor V2 contract: the OS supplies the suggested
                // new window rect (in physical pixels) via lParam,
                // already factored for the new DPI. Apply it verbatim
                // — anything else and the window ends up the wrong
                // physical size for the new monitor.
                if let rect = UnsafePointer<RECT>(bitPattern: UInt(lParam))?.pointee {
                    SetWindowPos(
                        hwnd, nil,
                        rect.left, rect.top,
                        rect.right - rect.left, rect.bottom - rect.top,
                        UINT(SWP_NOZORDER | SWP_NOACTIVATE)
                    )
                }
                return true
            case WM_SETTINGCHANGE:
                // The user switched between light and dark while the app was
                // running. Windows broadcasts this for many settings, so the
                // payload string is what identifies a theme change.
                if WindowsAppearance.isColorSchemeChange(lParam: lParam) {
                    adapter.applyBackgroundForCurrentAppearance()
                }
                return false
            case WM_SETFOCUS:
                // Forward focus into the web content, or the window is
                // focused and the page isn't — see `WebView2Adapter.takeFocus`.
                (webView as? WebView2Adapter)?.takeFocus()
                emit(.didFocus)
                return true
            case WM_KILLFOCUS:
                // The counterpart to the case above. Without it `didFocus`
                // arrived and nothing ever said it had ended, so an app that
                // does something on becoming active — re-reading a folder,
                // re-locking — could never undo it (#214).
                emit(.didBlur)
                return true
            case WM_CLOSE:
                // The close button, Alt+F4 and `window.close` all arrive here.
                // The window goes once the page has finished and the app's
                // `beforeClose` handlers have run (#281).
                requestClose()
                return true
            case WM_QUERYENDSESSION:
                // Nothing here vetoes a logoff or shutdown; the flush happens
                // in WM_ENDSESSION, once the session is really ending.
                return false
            case WM_ENDSESSION:
                if wParam != 0 { app?.endSession() }
                return true
            case WM_DESTROY:
                emit(.didClose)
                cleanupAfterClose()
                return true
            case WM_KEYDOWN, WM_SYSKEYDOWN:
                let ctrlDown = (GetKeyState(VK_CONTROL) & Int16(bitPattern: 0x8000)) != 0
                let altDown = (GetKeyState(VK_MENU) & Int16(bitPattern: 0x8000)) != 0
                // Ctrl+Q quit accelerator, matching Linux.
                if Int32(wParam) == 0x51 /* 'Q' */, ctrlDown {
                    app?.quit(exitCode: 0)
                    return true
                }
                // Ctrl+Alt+J — open WebView2 DevTools. Mirrors Chrome
                // / Edge's Cmd+Opt+J on macOS; cross-platform binding
                // on the other backends is a v0.3 follow-up.
                if Int32(wParam) == 0x4A /* 'J' */, ctrlDown, altDown {
                    adapter.openDevTools()
                    return true
                }
                return false
            default:
                return false
            }
        }

        private func requestClose() {
            guard !closeRequested else { return }
            closeRequested = true
            let deadline = ContinuousClock.now + CloseBudget.window
            Task { @MainActor [weak self] in
                guard let self else { return }
                await prepareToClose(until: deadline)
                await CloseHandlers.shared.run(.window(id), until: deadline)
                // WM_DESTROY emits `didClose` and cleans up.
                DestroyWindow(hwnd)
            }
        }

        public func prepareToClose(until deadline: ContinuousClock.Instant) async {
            if preparation == nil {
                emitWillCloseOnce()
                ShowWindow(hwnd, SW_HIDE)
                preparation = Task { @MainActor [bridge, adapter] in
                    await bridge.letDocumentFinish(until: deadline) {
                        adapter.load(.remote(Closing.departureURL))
                    }
                }
            }
            await preparation?.value
        }

        private func emitWillCloseOnce() {
            guard !didEmitWillClose else { return }
            didEmitWillClose = true
            emit(.willClose)
        }

        private func cleanupAfterClose() {
            emitWillCloseOnce()
            for c in continuations.values { c.finish() }
            continuations.removeAll()
            bridge.stop()
            adapter.detach()
            app?.windowDidClose(id)
        }

        private func clientRect() -> RECT {
            var r = RECT()
            GetClientRect(hwnd, &r)
            return r
        }

        private func showAndActivate() {
            // `SW_SHOWNOACTIVATE` for a backgrounded run: the window still has
            // to be shown — WebView2 stops rendering a hidden one — but
            // stealing the foreground is the thing the mode exists to avoid.
            ShowWindow(hwnd, DriverBackground.isRequested ? SW_SHOWNOACTIVATE : SW_SHOW)
            UpdateWindow(hwnd)
        }

        // MARK: - Window protocol

        public func eventStream() -> AsyncStream<WindowEvent> {
            // `Foundation.UUID()` because the Win32 SDK exports its
            // own `UUID` typealias (the `_GUIDDef` struct), and Swift
            // can't disambiguate from `UUID()`.
            let key = Foundation.UUID()
            return AsyncStream { continuation in
                self.continuations[key] = continuation
                continuation.onTermination = { @Sendable _ in
                    Task { @MainActor in self.continuations.removeValue(forKey: key) }
                }
            }
        }

        func emit(_ event: WindowEvent) {
            for c in continuations.values { c.yield(event) }
        }

        public func setTitle(_ title: String) {
            titleStorage = title
            let w = title.utf16.map { WCHAR($0) } + [0]
            w.withUnsafeBufferPointer { ptr in
                _ = SetWindowTextW(hwnd, ptr.baseAddress)
            }
        }
        public func title() -> String { titleStorage }

        public func setSize(_ size: Size, animated _: Bool) {
            // SetWindowPos takes physical pixels; convert from DIPs.
            // SWP_NOMOVE/SWP_NOZORDER preserves position and z-order
            // while resizing.
            let scale = dpiScale()
            SetWindowPos(
                hwnd, nil,
                0, 0,
                Int32((size.width * scale).rounded()),
                Int32((size.height * scale).rounded()),
                UINT(SWP_NOMOVE | SWP_NOZORDER)
            )
        }
        public func size() -> Size {
            var r = RECT()
            GetWindowRect(hwnd, &r)
            let scale = dpiScale()
            return Size(
                width: Double(r.right - r.left) / scale,
                height: Double(r.bottom - r.top) / scale
            )
        }

        public func setPosition(_ point: Point) {
            let scale = dpiScale()
            SetWindowPos(
                hwnd, nil,
                Int32((point.x * scale).rounded()),
                Int32((point.y * scale).rounded()),
                0, 0,
                UINT(SWP_NOSIZE | SWP_NOZORDER)
            )
        }
        public func position() -> Point {
            var r = RECT()
            GetWindowRect(hwnd, &r)
            let scale = dpiScale()
            return Point(x: Double(r.left) / scale, y: Double(r.top) / scale)
        }

        // MARK: - DPI

        /// Logical-to-physical pixel ratio for this window's current
        /// monitor. Always at least 1.0; clamps to 96-DPI when
        /// `GetDpiForWindow` returns 0 (Windows 8.1 / earlier).
        private func dpiScale() -> Double {
            let raw = GetDpiForWindow(hwnd)
            return raw > 0 ? Double(raw) / 96.0 : 1.0
        }

        public func focus() {
            // In a backgrounded run, show without raising: a page calling
            // `window.focus` wants to be rendered, not to take the user's
            // screen away from them mid-run.
            guard !DriverBackground.isRequested else {
                ShowWindow(hwnd, SW_SHOWNOACTIVATE)
                emit(.didFocus)
                return
            }
            SetForegroundWindow(hwnd)
            emit(.didFocus)
        }
        public func minimize() {
            ShowWindow(hwnd, SW_MINIMIZE)
            emit(.didMinimize)
        }
        public func maximize() {
            ShowWindow(hwnd, SW_MAXIMIZE)
        }

        public func setFullscreen(_ on: Bool) {
            if on == fullscreen { return }
            fullscreen = on
            updateFullscreenFrame()
            emit(on ? .didEnterFullscreen : .didExitFullscreen)
        }

        /// Fullscreen while the app or the page asks for it, so a video
        /// leaving fullscreen doesn't take the app out of its own.
        private func updateFullscreenFrame() {
            let on = fullscreen || elementFullscreen
            if on == frameIsFullscreen { return }
            frameIsFullscreen = on
            if on {
                // Standard "fake fullscreen" recipe: stash the current
                // placement + style, drop chrome, resize to monitor.
                var placement = WINDOWPLACEMENT()
                placement.length = UINT(MemoryLayout<WINDOWPLACEMENT>.size)
                GetWindowPlacement(hwnd, &placement)
                savedPlacement = placement
                savedStyle = GetWindowLongPtrW(hwnd, GWL_STYLE)

                let monitor = MonitorFromWindow(hwnd, DWORD(MONITOR_DEFAULTTOPRIMARY))
                var info = MONITORINFO()
                info.cbSize = DWORD(MemoryLayout<MONITORINFO>.size)
                GetMonitorInfoW(monitor, &info)
                _ = SetWindowLongPtrW(
                    hwnd, GWL_STYLE,
                    savedStyle & ~LONG_PTR(WS_OVERLAPPEDWINDOW)
                )
                SetWindowPos(
                    hwnd, HWND_TOP,
                    info.rcMonitor.left, info.rcMonitor.top,
                    info.rcMonitor.right - info.rcMonitor.left,
                    info.rcMonitor.bottom - info.rcMonitor.top,
                    UINT(SWP_NOOWNERZORDER | SWP_FRAMECHANGED)
                )
            } else {
                _ = SetWindowLongPtrW(hwnd, GWL_STYLE, savedStyle)
                if var placement = savedPlacement {
                    SetWindowPlacement(hwnd, &placement)
                }
                SetWindowPos(
                    hwnd, nil, 0, 0, 0, 0,
                    UINT(
                        SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER
                            | SWP_NOOWNERZORDER | SWP_FRAMECHANGED
                    )
                )
            }
        }
        public func isFullscreen() -> Bool { fullscreen }

        /// Minimized is the only part Win32 will tell us: there is no occlusion
        /// query short of DWM tricks, so a window that merely *might* be covered
        /// reports `unknown` rather than claiming to be visible.
        public func visibility() -> WindowVisibility {
            // `== false` rather than a bare condition or `.boolValue`: Win32's
            // `BOOL` arrives as `WindowsBool` in some import configurations and as
            // `Bool` in others, and comparing against a literal compiles either
            // way. (Can't be built on a Mac, so it's CI that finds out.)
            IsIconic(hwnd) == false ? .unknown : .hidden
        }

        public func close() {
            // Sending WM_CLOSE goes through the same path as the user
            // clicking the close button: emits .willClose, destroys
            // the HWND, then WM_DESTROY emits .didClose and cleans up.
            SendMessageW(hwnd, UINT(WM_CLOSE), 0, 0)
        }
    }

    // MARK: - WndProc

    /// `@convention(c)` window procedure. Looks up the back-ref via
    /// `GWLP_USERDATA` and forwards to `Win32Window.handle`.
    let swiftPWAWndProc: WNDPROC = { hwnd, msg, wParam, lParam in
        guard let hwnd else { return 0 }
        let raw = GetWindowLongPtrW(hwnd, GWLP_USERDATA)
        if raw != 0 {
            let opaque = UnsafeMutableRawPointer(bitPattern: UInt(bitPattern: Int(raw)))
            if let opaque {
                let win = Unmanaged<Win32Window>.fromOpaque(opaque).takeUnretainedValue()
                let handled = MainActor.assumeIsolated {
                    win.handle(message: msg, wParam: wParam, lParam: lParam)
                }
                if handled { return 0 }
            }
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam)
    }

    // MARK: - LOWORD / HIWORD helpers

    //
    // The Win32 macros aren't imported into Swift. They're trivial
    // bit-twiddles, so just spell them out.

    /// The 32 bits `LOWORD` / `HIWORD` unpack, taken from an `LPARAM`.
    ///
    /// `Int32(lParam)` **traps** here — measured: a window moved to
    /// (-32000, -32000) packs a negative `y` into the high word, which makes
    /// the 32-bit value 0x8300_8300, which is 2,197,817,600 as the `Int`
    /// `LPARAM` really is, which is past `Int32.max`. The app died in
    /// `Integers.swift: Not enough bits to represent the passed value`, inside
    /// its own window procedure, on a plain window move. Truncation is what the
    /// Win32 macros do and what the message means.
    @inline(__always)
    func packedWords(_ lParam: LPARAM) -> DWORD {
        DWORD(bitPattern: Int32(truncatingIfNeeded: lParam))
    }

    @inline(__always)
    func LOWORD(_ v: DWORD) -> UInt16 { UInt16(v & 0xFFFF) }

    @inline(__always)
    func HIWORD(_ v: DWORD) -> UInt16 { UInt16((v >> 16) & 0xFFFF) }

    // MARK: - Primary monitor DPI

    /// DPI of the primary monitor, used to size the window before its
    /// HWND exists (so we can't yet call `GetDpiForWindow`). Per-Monitor
    /// V2 awareness means every secondary monitor may report a different
    /// DPI; the OS sends `WM_DPICHANGED` once the window is positioned
    /// on its real monitor, and `handle(...)` re-applies the suggested
    /// rect from there.
    func primaryMonitorDpi() -> UINT {
        // `GetDpiForSystem` returns the DPI of the primary monitor for
        // a Per-Monitor-V2 process. Available on Win10 1607+; falls
        // back to 96 below that.
        let dpi = GetDpiForSystem()
        return dpi > 0 ? dpi : 96
    }
#endif
