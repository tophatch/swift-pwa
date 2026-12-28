import Foundation

/// The device's vibration hardware.
///
/// This is the native half of the **W3C Vibration API**, not a new surface.
/// Chromium ships `navigator.vibrate`, so Android and Windows already have it;
/// WebKit has none, so on Apple and Linux `bridge.js` fills the web API and
/// routes it here. An adopting app writes the one standard line everywhere:
///
/// ```js
/// navigator.vibrate(10);   // a light tick
/// ```
public protocol Haptics: AnyObject, Sendable {
    /// Play `pulses`, replacing whatever is playing. An empty array stops it.
    ///
    /// Returns once playback has started. Hardware that can't vibrate is not an
    /// error: the web API has no way to report it, and a tick nobody feels
    /// isn't worth a rejected promise.
    func vibrate(_ pulses: [HapticPulse]) async throws
}

/// One stretch of vibration in a pattern, in seconds from the pattern's start.
public struct HapticPulse: Sendable, Equatable {
    public var start: TimeInterval
    public var duration: TimeInterval

    public init(start: TimeInterval, duration: TimeInterval) {
        self.start = start
        self.duration = duration
    }

    /// The longest pulse that reads as a single tap rather than a buzz.
    /// Backends play one this short as the platform's own tap.
    public static let tapLimit: TimeInterval = 0.03

    public var isTap: Bool {
        duration <= Self.tapLimit
    }

    /// Chromium's limits, so a pattern is cut short in the same place on every
    /// platform (`vibration_controller.cc`).
    static let maxEntries = 99
    static let maxMilliseconds = 10000

    /// Decode a web vibration pattern: milliseconds, alternately on and off,
    /// starting with on.
    public static func pulses(fromPattern pattern: [Int]) -> [HapticPulse] {
        var pulses: [HapticPulse] = []
        var elapsed = 0
        for (index, entry) in pattern.prefix(maxEntries).enumerated() {
            let milliseconds = min(max(entry, 0), maxMilliseconds)
            if index.isMultiple(of: 2), milliseconds > 0 {
                pulses.append(HapticPulse(
                    start: Double(elapsed) / 1000,
                    duration: Double(milliseconds) / 1000
                ))
            }
            elapsed += milliseconds
        }
        return pulses
    }
}

/// `Haptics` for a platform with nothing to vibrate. It makes the standard call
/// safe to write without a branch, as it is in desktop Chromium.
public final class NoHaptics: Haptics {
    public init() {}
    public func vibrate(_: [HapticPulse]) async throws {}
}

// MARK: - DTOs (used by `HapticsPlugin`)

public struct VibrateArgs: Sendable, Codable, Equatable {
    /// Milliseconds, alternately on and off, starting with on.
    public var pattern: [Int]
    public init(pattern: [Int]) { self.pattern = pattern }
}
