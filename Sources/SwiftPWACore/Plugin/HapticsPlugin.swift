import Foundation

/// Built-in plugin backing the **`navigator.vibrate` fill** in `bridge.js` on
/// the platforms whose engine doesn't ship the web API.
///
/// Registered eagerly by those backends, never opt-in, for the reason
/// ``AudioSessionPlugin`` gives: an adopter shouldn't have to install a plugin
/// to make a *standard API* work. Android and Windows don't register it, because
/// Chromium has its own `navigator.vibrate` and the fill never installs there.
///
/// `__haptics.vibrate` is runtime-internal, and its shape is free to change with
/// the fill that calls it.
public struct HapticsPlugin: Plugin {
    public static let pluginName = "__haptics"

    private let haptics: any Haptics

    public init(_ haptics: any Haptics) {
        self.haptics = haptics
    }

    public func register(into registry: CommandRegistry, app _: any AppContext) {
        let haptics = haptics
        let player = Player()
        registry.register(
            "__haptics.vibrate",
            typed: { (args: VibrateArgs, ctx) async throws -> EmptyResult in
                let pulses = HapticPulse.pulses(fromPattern: args.pattern)
                if player.accepts(pulses, from: ctx.caller) {
                    try await haptics.vibrate(pulses)
                }
                return EmptyResult()
            }
        )
    }

    /// Whose pattern is playing. Every window shares the hardware, and a page
    /// sends a stop when it's hidden, so a stop only counts from the window that
    /// started the pattern.
    private final class Player: @unchecked Sendable {
        private let lock = NSLock()
        private var caller: CommandCaller?

        func accepts(_ pulses: [HapticPulse], from caller: CommandCaller) -> Bool {
            lock.withLock {
                guard pulses.isEmpty else {
                    self.caller = caller
                    return true
                }
                return self.caller == nil || self.caller == caller
            }
        }
    }
}
