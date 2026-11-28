#if canImport(WebKit) && (os(macOS) || os(iOS))
    import Foundation
    import SwiftPWACore
    import WebKit

    /// Where the page's own bars can sit clear of system UI (#359), in points,
    /// on each of the four edges: the bar's offset from that edge, its insets
    /// at either end along the edge, and the system's bar extent there.
    ///
    /// `start` and `end` run left to right on the top and bottom edges and top
    /// to bottom on the side ones; `bridge.js` turns them into the physical
    /// `--swiftpwa-bar-*` custom properties (`-left` / `-right` / `-height`
    /// for the top and bottom bars, `-top` / `-bottom` / `-width` for the side
    /// ones). Only iOS has a source for it (UIKit's bar layout regions);
    /// everywhere else the properties keep their `env(safe-area-inset-*)`
    /// defaults.
    struct BarRegions: Equatable {
        struct Edge: Equatable {
            var offset: Double
            var start: Double
            var end: Double
            var extent: Double
        }

        var top: Edge
        var bottom: Edge
        var left: Edge
        var right: Edge

        /// The call into `bridge.js` that applies `regions`, or puts the
        /// defaults back for `nil`.
        static func script(_ regions: BarRegions?) -> String {
            func edge(_ edge: Edge) -> String {
                "{offset:\(edge.offset),start:\(edge.start),end:\(edge.end),extent:\(edge.extent)}"
            }
            let argument = regions.map {
                "{top:\(edge($0.top)),bottom:\(edge($0.bottom)),left:\(edge($0.left)),right:\(edge($0.right))}"
            } ?? "null"
            return "globalThis.__SWIFT_PWA__ && globalThis.__SWIFT_PWA__.__setBarRegions(\(argument));"
        }
    }

    extension WKWebViewAdapter {
        /// Sends the bar regions to the current document and to every later
        /// one. The later ones get them from a document-start script beside
        /// `bridge.js`, so a new document lays its bars out in the right place
        /// on its first paint instead of moving them once a push arrives.
        ///
        /// `WKUserContentController` can't remove one script, so a change
        /// replaces the set: `bridge.js`, then the regions.
        @MainActor
        func setBarRegions(_ regions: BarRegions?) {
            guard regions != barRegions else { return }
            barRegions = regions
            let script = BarRegions.script(regions)
            let controller = webView.configuration.userContentController
            controller.removeAllUserScripts()
            controller.addUserScript(bridgeUserScript)
            if regions != nil {
                controller.addUserScript(WKUserScript(
                    source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true
                ))
            }
            webView.evaluateJavaScript(script) { _, error in
                if let error {
                    RuntimeDiagnostics.emit("swift-pwa: couldn't send the bar regions to the page: \(error)")
                }
            }
        }
    }
#endif
