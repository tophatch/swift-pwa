#if canImport(WebKit) && os(macOS)
    import Foundation
    @testable import SwiftPWAWebKit
    import Testing
    import WebKit

    /// The bar-region custom properties (#359) in a real WebKit page. macOS
    /// has no bar regions of its own, so this covers the defaults every
    /// platform gets and the push an iOS window makes; what UIKit reports is
    /// checked on a device by `Scripts/verify-ios-bar-regions.sh`.
    @Suite("Bar regions")
    @MainActor
    struct WKBarRegionsTests {
        private static let names = ["top", "bottom"].flatMap { edge in
            ["offset", "left", "right", "height"].map { "--swiftpwa-bar-\(edge)-\($0)" }
        }

        private static let duo = BarRegions(
            top: .init(offset: 24, left: 16, right: 144, height: 48),
            bottom: .init(offset: 24, left: 16, right: 16, height: 48)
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
        private static let defaults = Dictionary(uniqueKeysWithValues: names.map { ($0, "0px") })

        private static let declaredDefaults: [String: String] = [
            "--swiftpwa-bar-top-offset": "env(safe-area-inset-top)",
            "--swiftpwa-bar-top-left": "env(safe-area-inset-left)",
            "--swiftpwa-bar-top-right": "env(safe-area-inset-right)",
            "--swiftpwa-bar-top-height": "0px",
            "--swiftpwa-bar-bottom-offset": "env(safe-area-inset-bottom)",
            "--swiftpwa-bar-bottom-left": "env(safe-area-inset-left)",
            "--swiftpwa-bar-bottom-right": "env(safe-area-inset-right)",
            "--swiftpwa-bar-bottom-height": "0px"
        ]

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

        private static let duoProperties: [String: String] = [
            "--swiftpwa-bar-top-offset": "24px",
            "--swiftpwa-bar-top-left": "16px",
            "--swiftpwa-bar-top-right": "144px",
            "--swiftpwa-bar-top-height": "48px",
            "--swiftpwa-bar-bottom-offset": "24px",
            "--swiftpwa-bar-bottom-left": "16px",
            "--swiftpwa-bar-bottom-right": "16px",
            "--swiftpwa-bar-bottom-height": "48px"
        ]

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
            adapter.setBarRegions(Self.duo)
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
            adapter.setBarRegions(Self.duo)
            adapter.setBarRegions(nil)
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
            adapter.setBarRegions(Self.duo)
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

        @Test("the push script names every edge and side bridge.js reads")
        func script() {
            #expect(BarRegions.script(Self.duo) == "globalThis.__SWIFT_PWA__ && globalThis.__SWIFT_PWA__"
                + ".__setBarRegions({top:{offset:24.0,left:16.0,right:144.0,height:48.0},"
                + "bottom:{offset:24.0,left:16.0,right:16.0,height:48.0}});")
            #expect(BarRegions.script(nil) == "globalThis.__SWIFT_PWA__ && globalThis.__SWIFT_PWA__"
                + ".__setBarRegions(null);")
        }
    }
#endif
