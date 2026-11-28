#if os(macOS)
    import AppKit
    import SwiftPWACore

    extension CornerRadii {
        /// Lays an inert view over `page` whose corners are concentric with
        /// the window's, and reports its effective radii whenever AppKit says
        /// they changed: the window's own radius at the page's bottom corners,
        /// and next to nothing at its top corners while a title bar sits above
        /// them. Nothing before macOS 27, which has no concentric corners, and
        /// nothing from an SDK older than the macOS 27 one (Swift 6.4).
        @MainActor
        static func installProbe(over page: NSView, onChange: @escaping @MainActor (CornerRadii) -> Void) {
            #if compiler(>=6.4)
                if #available(macOS 27, *) {
                    let probe = CornerProbeView(frame: page.bounds)
                    probe.autoresizingMask = [.width, .height]
                    probe.onChange = { radii in
                        onChange(CornerRadii(
                            topLeft: radii.topLeft, topRight: radii.topRight,
                            bottomRight: radii.bottomRight, bottomLeft: radii.bottomLeft
                        ))
                    }
                    page.addSubview(probe)
                }
            #endif
        }
    }

    #if compiler(>=6.4)
        /// Draws nothing and takes no events; it exists for its corners.
        @available(macOS 27, *)
        private final class CornerProbeView: NSView {
            var onChange: ((NSViewCornerRadii) -> Void)?

            override var cornerConfiguration: NSViewCornerConfiguration? {
                .corners(radius: .containerConcentric)
            }

            override func viewDidChangeEffectiveCornerRadii() {
                super.viewDidChangeEffectiveCornerRadii()
                report()
            }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                report()
            }

            override func hitTest(_: NSPoint) -> NSView? {
                nil
            }

            private func report() {
                guard window != nil, let radii = effectiveCornerRadii else { return }
                onChange?(radii)
            }
        }
    #endif
#endif
