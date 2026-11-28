#if canImport(WebKit) && (os(macOS) || os(iOS))
    import Foundation
    import SwiftPWACore
    import WebKit

    /// What the platform says about the window's shape (#359), for the
    /// `--swiftpwa-bar-*` and `--swiftpwa-corner-*` custom properties
    /// `bridge.js` keeps on the page's root. Either part is `nil` where this
    /// platform version has no source for it; the page then keeps the defaults
    /// (`env(safe-area-inset-*)` for the bars, 0px for the corners).
    struct PageGeometry: Equatable {
        var bars: BarRegions?
        var corners: CornerRadii?

        /// The call into `bridge.js` that applies `geometry`, or puts the
        /// defaults back for `nil`.
        static func script(_ geometry: PageGeometry?) -> String {
            let argument = geometry.map { geometry in
                "{bars:\(geometry.bars?.argument ?? "null"),corners:\(geometry.corners?.argument ?? "null")}"
            } ?? "null"
            return "globalThis.__SWIFT_PWA__ && globalThis.__SWIFT_PWA__.__setGeometry(\(argument));"
        }
    }

    /// Where the page's own bars can sit clear of system UI, in points, on
    /// each of the four edges: the bar's offset from that edge, its insets at
    /// either end along the edge, and the system's bar extent there.
    ///
    /// `start` and `end` run left to right on the top and bottom edges and top
    /// to bottom on the side ones; `bridge.js` turns them into the physical
    /// property names (`-left` / `-right` / `-height` for the top and bottom
    /// bars, `-top` / `-bottom` / `-width` for the side ones). Only iOS has a
    /// source for it (UIKit's bar layout regions).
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

        fileprivate var argument: String {
            func edge(_ edge: Edge) -> String {
                "{offset:\(edge.offset),start:\(edge.start),end:\(edge.end),extent:\(edge.extent)}"
            }
            return "{top:\(edge(top)),bottom:\(edge(bottom)),left:\(edge(left)),right:\(edge(right))}"
        }
    }

    /// The radius, in points, of the screen or window corner that rounds each
    /// of the page's corners — 0 for a corner of the page that isn't one of
    /// the window's, such as the top corners under a title bar.
    struct CornerRadii: Equatable {
        var topLeft: Double
        var topRight: Double
        var bottomRight: Double
        var bottomLeft: Double

        fileprivate var argument: String {
            "{topLeft:\(topLeft),topRight:\(topRight),bottomRight:\(bottomRight),bottomLeft:\(bottomLeft)}"
        }
    }

    extension WKWebViewAdapter {
        /// Sends the geometry to the current document and to every later one.
        /// The later ones get it from a document-start script beside
        /// `bridge.js`, so a new document lays its bars out in the right place
        /// on its first paint instead of moving them once a push arrives.
        ///
        /// `WKUserContentController` can't remove one script, so a change
        /// replaces the set: `bridge.js`, then the geometry.
        @MainActor
        func setGeometry(_ geometry: PageGeometry?) {
            let geometry = geometry?.bars == nil && geometry?.corners == nil ? nil : geometry
            guard geometry != self.geometry else { return }
            self.geometry = geometry
            let script = PageGeometry.script(geometry)
            let controller = webView.configuration.userContentController
            controller.removeAllUserScripts()
            controller.addUserScript(bridgeUserScript)
            if geometry != nil {
                controller.addUserScript(WKUserScript(
                    source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true
                ))
            }
            webView.evaluateJavaScript(script) { _, error in
                if let error {
                    RuntimeDiagnostics.emit("swift-pwa: couldn't send the window geometry to the page: \(error)")
                }
            }
        }
    }
#endif
