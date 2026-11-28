#if os(iOS)
    import SwiftPWACore
    import UIKit

    /// The view controller every iOS window hosts its web view in. It sends
    /// the page its bar regions (#359) after each layout pass, which is where
    /// rotation, folding, a window resize and a safe-area change all land.
    final class WebViewController: UIViewController {
        private let adapter: WKWebViewAdapter

        init(adapter: WKWebViewAdapter) {
            self.adapter = adapter
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("init(coder:) is not used")
        }

        override func loadView() {
            view = adapter.webView
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            // Before the view is in a window UIKit has no system UI to place
            // it against, and every region reads as the whole edge.
            guard view.window != nil else { return }
            adapter.setBarRegions(BarRegions.read(from: view))
        }
    }

    extension BarRegions {
        /// UIKit's bar layout regions for each of `view`'s edges, at the
        /// system's own bar extent, or `nil` where this iOS, or the SDK this
        /// was built with, has none.
        ///
        /// The default-extent `bar(onEdge:)` rather than the 27.1 form that
        /// takes one: the offset depends on the extent asked for. On an iPhone
        /// Duo UIKit centres a top bar on a line 48pt in from the edge, never
        /// closer to it than 24pt — 26 for a 44pt bar, 24 for 48pt or more —
        /// while the side insets stay put. The page gets the region at the
        /// system extent and centres a thinner bar in it, which lands where
        /// UIKit would have put that bar.
        ///
        /// Swift can't test the SDK version, so the compiler stands in for it:
        /// Swift 6.4.2 ships in Xcode 27.2, beside the iOS 27.2 SDK. An older
        /// SDK builds this as `nil`, and the page keeps its `env()` defaults.
        @MainActor
        static func read(from view: UIView) -> BarRegions? {
            #if compiler(>=6.4.2)
                if #available(iOS 27.2, *) {
                    let size = view.bounds.size
                    func region(_ edge: UIRectEdge) -> UIEdgeInsets {
                        view.edgeInsets(for: .bar(onEdge: edge))
                    }
                    let top = region(.top), bottom = region(.bottom)
                    let left = region(.left), right = region(.right)
                    return BarRegions(
                        top: Edge(
                            offset: top.top,
                            start: top.left,
                            end: top.right,
                            extent: size.height - top.top - top.bottom
                        ),
                        bottom: Edge(
                            offset: bottom.bottom,
                            start: bottom.left,
                            end: bottom.right,
                            extent: size.height - bottom.top - bottom.bottom
                        ),
                        left: Edge(
                            offset: left.left,
                            start: left.top,
                            end: left.bottom,
                            extent: size.width - left.left - left.right
                        ),
                        right: Edge(
                            offset: right.right,
                            start: right.top,
                            end: right.bottom,
                            extent: size.width - right.left - right.right
                        )
                    )
                }
            #endif
            return nil
        }
    }
#endif
