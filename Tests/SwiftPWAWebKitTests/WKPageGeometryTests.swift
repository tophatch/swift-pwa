#if canImport(WebKit) && os(macOS)
    import Foundation
    @testable import SwiftPWAWebKit
    import Testing
    import WebKit

    /// The bar-region and corner-radius custom properties (#359) in a real
    /// WebKit page. macOS
    /// has no bar regions of its own, so this covers the defaults every
    /// platform gets and the push an iOS window makes; what UIKit reports is
    /// checked on a device by `Scripts/verify-ios-bar-regions.sh`.
    @Suite("Page geometry")
    @MainActor
    struct WKPageGeometryTests {
        /// Per edge: its start inset, end inset and extent, as the properties name them.
        private static let edges = [
            ("top", "left", "right", "height"), ("bottom", "left", "right", "height"),
            ("left", "top", "bottom", "width"), ("right", "top", "bottom", "width")
        ]

        private static let names = edges.flatMap { edge, start, end, extent in
            ["offset", start, end, extent, "split-offset", "split-\(extent)", "gap-\(start)", "gap-\(end)"]
                .map { "--swiftpwa-bar-\(edge)-\($0)" }
        }

        /// Every property for `regions`, as bridge.js declares them; `nil` for
        /// the defaults. None of these carry a split, so each split bar is the
        /// whole bar with a zero-width gap at the middle.
        private static func expected(_ regions: BarRegions?) -> [String: String] {
            var values: [String: String] = [:]
            for (edge, start, end, extent) in edges {
                let region = regions.map { regions in
                    [("top", regions.top), ("bottom", regions.bottom), ("left", regions.left), ("right", regions.right)]
                        .first { $0.0 == edge }!.1
                }
                func px(_ value: Double) -> String { "\(value.formatted(.number.grouping(.never)))px" }
                let prefix = "--swiftpwa-bar-\(edge)-"
                values[prefix + "offset"] = region.map { px($0.offset) } ?? "env(safe-area-inset-\(edge))"
                values[prefix + start] = region.map { px($0.start) } ?? "env(safe-area-inset-\(start))"
                values[prefix + end] = region.map { px($0.end) } ?? "env(safe-area-inset-\(end))"
                values[prefix + extent] = region.map { px($0.extent) } ?? "0px"
                values[prefix + "split-offset"] = values[prefix + "offset"]
                values[prefix + "split-\(extent)"] = values[prefix + extent]
                values[prefix + "gap-\(start)"] = "50%"
                values[prefix + "gap-\(end)"] = "50%"
            }
            return values
        }

        /// Distinct numbers in every slot, so a start/end or edge mix-up shows.
        private static let duo = BarRegions(
            top: .init(offset: 24, start: 16, end: 144, extent: 48),
            bottom: .init(offset: 25, start: 17, end: 18, extent: 49),
            left: .init(offset: 2, start: 30, end: 31, extent: 0),
            right: .init(offset: 20, start: 92, end: 40, extent: 44)
        )

        private func load(_ adapter: WKWebViewAdapter, marker: String, htmlAttributes: String = "") async throws {
            adapter.webView.loadHTMLString(
                "<!doctype html><html \(htmlAttributes)><head></head><body>\(marker)</body></html>",
                baseURL: nil
            )
            var loaded = false
            for _ in 0 ..< 200 where !loaded {
                let state = "document.readyState === 'complete' && document.body?.textContent === '\(marker)'"
                loaded = await (try? adapter.webView.evaluateJavaScript(state) as? Bool) == true
                if !loaded { try await Task.sleep(for: .milliseconds(50)) }
            }
            try #require(loaded, "the test page never loaded")
        }

        private func properties(_ adapter: WKWebViewAdapter) async throws -> [String: String] {
            let script = """
            const s = getComputedStyle(document.documentElement);
            return JSON.stringify(Object.fromEntries(names.map((n) => [n, s.getPropertyValue(n).trim()])));
            """
            let json = try #require(try await adapter.webView.callAsyncJavaScript(
                script, arguments: ["names": Self.names], contentWorld: .page
            ) as? String)
            return try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
        }

        /// What the page reads with no regions sent. A custom property holding
        /// `env()` resolves it when its value is computed, and every inset on
        /// the Mac is 0 — so ``declared(_:)`` checks the tokens themselves.
        private static let defaults = Dictionary(uniqueKeysWithValues: names.map {
            ($0, $0.contains("-gap-") ? "50%" : "0px")
        })

        private static let declaredDefaults = expected(nil)

        /// The values the runtime's own sheet declares, before resolution.
        private func declared(_ adapter: WKWebViewAdapter) async throws -> [String: String] {
            let script = """
            const rule = document.adoptedStyleSheets.flatMap((s) => [...s.cssRules])
              .find((r) => r.style && r.style.getPropertyValue(names[0]) !== '');
            return JSON.stringify(Object.fromEntries(names.map((n) => [n, rule.style.getPropertyValue(n).trim()])));
            """
            let json = try #require(try await adapter.webView.callAsyncJavaScript(
                script, arguments: ["names": Self.names], contentWorld: .page
            ) as? String)
            return try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
        }

        private static let duoProperties = expected(duo)

        @Test("a page with no bar regions reads the safe-area insets through every property")
        func defaults() async throws {
            let adapter = try WKWebViewAdapter()
            try await load(adapter, marker: "a")
            let props = try await properties(adapter)
            #expect(props == Self.defaults)
            let declared = try await declared(adapter)
            #expect(declared == Self.declaredDefaults)
        }

        @Test("regions reach the open document, and every document after it from its start")
        func pushAndPersist() async throws {
            let adapter = try WKWebViewAdapter()
            try await load(adapter, marker: "a")
            adapter.setGeometry(PageGeometry(bars: Self.duo))
            var live: [String: String] = [:]
            for _ in 0 ..< 100 where live != Self.duoProperties {
                live = try await properties(adapter)
                if live != Self.duoProperties { try await Task.sleep(for: .milliseconds(20)) }
            }
            #expect(live == Self.duoProperties)

            // A new document has them before any push could arrive: its first
            // script reads them.
            adapter.webView.loadHTMLString("""
            <!doctype html><html><head><script>
            window.__atStart = getComputedStyle(document.documentElement)
              .getPropertyValue('--swiftpwa-bar-top-right').trim();
            </script></head><body>b</body></html>
            """, baseURL: nil)
            var atStart: String?
            for _ in 0 ..< 200 where atStart == nil {
                atStart = try? await adapter.webView.evaluateJavaScript(
                    "document.body?.textContent === 'b' ? window.__atStart : null"
                ) as? String
                if atStart == nil { try await Task.sleep(for: .milliseconds(50)) }
            }
            #expect(atStart == "144px")
            #expect(try await properties(adapter) == Self.duoProperties)
        }

        @Test("going back to no regions restores the defaults, here and in later documents")
        func reset() async throws {
            let adapter = try WKWebViewAdapter()
            try await load(adapter, marker: "a")
            adapter.setGeometry(PageGeometry(bars: Self.duo))
            adapter.setGeometry(nil)
            try await load(adapter, marker: "b")
            let declared = try await declared(adapter)
            #expect(declared == Self.declaredDefaults)
            #expect(adapter.webView.configuration.userContentController.userScripts.count == 1)
        }

        @Test("the page's own root style and its own adopted sheets still apply")
        func pageStylesSurvive() async throws {
            let adapter = try WKWebViewAdapter()
            try await load(adapter, marker: "a", htmlAttributes: #"style="--mine: 7px""#)
            let mine = try await adapter.webView.evaluateJavaScript(
                "getComputedStyle(document.documentElement).getPropertyValue('--mine').trim()"
            ) as? String
            #expect(mine == "7px")

            // A page that assigns adoptedStyleSheets outright drops the
            // defaults' sheet; the next update puts it back beside the page's.
            _ = try await adapter.webView.callAsyncJavaScript("""
            const own = new CSSStyleSheet();
            own.replaceSync(':root { --theirs: 3px }');
            document.adoptedStyleSheets = [own];
            """, contentWorld: .page)
            adapter.setGeometry(PageGeometry(bars: Self.duo))
            var props: [String: String] = [:]
            for _ in 0 ..< 100 where props != Self.duoProperties {
                props = try await properties(adapter)
                if props != Self.duoProperties { try await Task.sleep(for: .milliseconds(20)) }
            }
            #expect(props == Self.duoProperties)
            let theirs = try await adapter.webView.evaluateJavaScript(
                "getComputedStyle(document.documentElement).getPropertyValue('--theirs').trim()"
            ) as? String
            #expect(theirs == "3px")
        }

        /// The properties after bridge.js gets cutouts, which Android
        /// calls while immersive, reduced to the ones that aren't 0px or a
        /// middle gap.
        private func fromCutouts(_ cutouts: String) async throws -> [String: String] {
            let adapter = try WKWebViewAdapter()
            try await load(adapter, marker: "a")
            _ = try await adapter.webView.evaluateJavaScript("__SWIFT_PWA__.__setGeometry({cutouts: \(cutouts)}); 0")
            return try await properties(adapter).filter { $0.value != "0px" && $0.value != "50%" }
        }

        @Test("a cutout in the middle of an edge puts the whole bar below it, and splits the bar around it")
        func cutoutInTheMiddle() async throws {
            // A Galaxy Z Fold8's cover screen: a camera hole at the top centre.
            let props = try await fromCutouts(
                "{width: 475, height: 751, top: [224, 0, 251, 39.5], bottom: null, left: null, right: null}"
            )
            #expect(props == [
                "--swiftpwa-bar-top-offset": "39.5px",
                "--swiftpwa-bar-top-split-height": "39.5px",
                "--swiftpwa-bar-top-gap-left": "224px",
                "--swiftpwa-bar-top-gap-right": "224px"
            ])
        }

        @Test("a cutout in the outer quarter leaves the bar beside it, and out of the neighbouring bar's way")
        func cutoutInACorner() async throws {
            let props = try await fromCutouts(
                "{width: 932, height: 704, top: [880, 0, 932, 52], bottom: null, left: null, right: null}"
            )
            #expect(props == [
                "--swiftpwa-bar-top-right": "52px",
                "--swiftpwa-bar-top-height": "52px",
                "--swiftpwa-bar-top-split-height": "52px",
                "--swiftpwa-bar-right-top": "52px"
            ])
        }

        @Test("a side cutout near the bottom shortens the side bar from its bottom end only")
        func cutoutOnASide() async throws {
            let props = try await fromCutouts(
                "{width: 932, height: 704, top: null, bottom: null, left: [0, 600, 40, 640], right: null}"
            )
            #expect(props == [
                "--swiftpwa-bar-left-bottom": "104px",
                "--swiftpwa-bar-left-width": "40px",
                "--swiftpwa-bar-left-split-width": "40px"
            ])
        }

        @Test("no cutouts restores the env() defaults")
        func noCutouts() async throws {
            let adapter = try WKWebViewAdapter()
            try await load(adapter, marker: "a")
            _ = try await adapter.webView.evaluateJavaScript("""
            __SWIFT_PWA__.__setGeometry({cutouts: {width: 400, height: 800, top: [150, 0, 250, 40],
                                                   bottom: null, left: null, right: null}});
            __SWIFT_PWA__.__setGeometry(null); 0
            """)
            #expect(try await declared(adapter) == Self.declaredDefaults)
        }

        private static let cornerNames = ["top-left", "top-right", "bottom-right", "bottom-left"]
            .map { "--swiftpwa-corner-\($0)-radius" }

        private func corners(_ adapter: WKWebViewAdapter) async throws -> [String] {
            let script = """
            const s = getComputedStyle(document.documentElement);
            return names.map((n) => s.getPropertyValue(n).trim()).join(' ');
            """
            return try #require(try await adapter.webView.callAsyncJavaScript(
                script, arguments: ["names": Self.cornerNames], contentWorld: .page
            ) as? String).split(separator: " ").map(String.init)
        }

        @Test("corner radii default to 0px, follow a push, and leave the bars at their defaults")
        func cornerRadii() async throws {
            let adapter = try WKWebViewAdapter()
            try await load(adapter, marker: "a")
            #expect(try await corners(adapter) == ["0px", "0px", "0px", "0px"])
            adapter.setGeometry(PageGeometry(corners: CornerRadii(
                topLeft: 0,
                topRight: 0,
                bottomRight: 26,
                bottomLeft: 26
            )))
            var radii: [String] = []
            for _ in 0 ..< 100 where radii != ["0px", "0px", "26px", "26px"] {
                radii = try await corners(adapter)
                if radii != ["0px", "0px", "26px", "26px"] { try await Task.sleep(for: .milliseconds(20)) }
            }
            #expect(radii == ["0px", "0px", "26px", "26px"])
            #expect(try await declared(adapter) == Self.declaredDefaults)
        }

        @Test("a geometry with nothing in it is no geometry: no extra script")
        func emptyGeometry() async throws {
            let adapter = try WKWebViewAdapter()
            try await load(adapter, marker: "a")
            adapter.setGeometry(PageGeometry())
            #expect(adapter.geometry == nil)
            #expect(adapter.webView.configuration.userContentController.userScripts.count == 1)
        }

        /// The macOS corner probe in a real titled window, as `MacWindow` installs
        /// it. Only on macOS 27 with the macOS 27 SDK (Swift 6.4): before that
        /// AppKit has no concentric corners and the probe compiles out, which is
        /// also why CI's macOS 15 runners never reach this.
        @Test(
            "on macOS 27 the corner probe reads the window's radius at the bottom, none under the title bar",
            .enabled(if: ProcessInfo.processInfo.isOperatingSystemAtLeast(
                OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
            ))
        )
        func macCornerProbe() async throws {
            #if compiler(>=6.4)
                let adapter = try WKWebViewAdapter()
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 480, height: 360),
                    styleMask: [.titled, .closable, .resizable],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = adapter.webView
                var reported: CornerRadii?
                CornerRadii.installProbe(over: adapter.webView) { reported = $0 }
                window.orderFront(nil)
                defer { window.orderOut(nil) }
                for _ in 0 ..< 150 where (reported?.bottomLeft ?? 0) == 0 {
                    try await Task.sleep(for: .milliseconds(20))
                }
                let radii = try #require(reported, "the probe never reported")
                // Top and bottom must differ, or the probe could be reporting
                // one constant whatever the window looks like.
                #expect(radii.topLeft == 0 && radii.topRight == 0)
                #expect(radii.bottomLeft > 0 && radii.bottomRight == radii.bottomLeft)
            #endif
        }

        @Test("the push script names every edge, side and corner bridge.js reads")
        func script() {
            let corners = CornerRadii(topLeft: 1, topRight: 2, bottomRight: 3, bottomLeft: 4)
            #expect(PageGeometry.script(PageGeometry(bars: Self.duo, corners: corners))
                == "globalThis.__SWIFT_PWA__ && globalThis.__SWIFT_PWA__"
                + ".__setGeometry({bars:{top:{offset:24.0,start:16.0,end:144.0,extent:48.0},"
                + "bottom:{offset:25.0,start:17.0,end:18.0,extent:49.0},"
                + "left:{offset:2.0,start:30.0,end:31.0,extent:0.0},"
                + "right:{offset:20.0,start:92.0,end:40.0,extent:44.0}},"
                + "corners:{topLeft:1.0,topRight:2.0,bottomRight:3.0,bottomLeft:4.0}});")
            #expect(PageGeometry.script(nil) == "globalThis.__SWIFT_PWA__ && globalThis.__SWIFT_PWA__"
                + ".__setGeometry(null);")
        }
    }
#endif
