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
        registry.register(
            "__haptics.vibrate",
            typed: { (args: VibrateArgs, _) async throws -> EmptyResult in
                try await haptics.vibrate(HapticPulse.pulses(fromPattern: args.pattern))
                return EmptyResult()
            }
        )
    }
}
