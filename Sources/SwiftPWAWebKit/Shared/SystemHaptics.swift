#if os(iOS)
    import CoreHaptics
    import Foundation
    import SwiftPWACore

    /// `Haptics` over Core Haptics, which plays on iPhone. An iPad and the
    /// simulator have no hardware for it and stay still.
    public final class SystemHaptics: Haptics, @unchecked Sendable {
        /// Every call to the engine is made here, which is what makes the state
        /// below safe — and starting the engine blocks for long enough to drop
        /// frames on the main thread.
        private let queue = DispatchQueue(label: "swift-pwa.haptics", qos: .userInteractive)
        private var engine: CHHapticEngine?
        private var player: (any CHHapticPatternPlayer)?

        public init() {}

        public func vibrate(_ pulses: [HapticPulse]) async throws {
            guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                queue.async {
                    continuation.resume(with: Result { try self.play(pulses) })
                }
            }
        }

        private func play(_ pulses: [HapticPulse]) throws {
            // Failing to stop means it has already finished.
            try? player?.stop(atTime: CHHapticTimeImmediate)
            player = nil
            guard !pulses.isEmpty else { return }

            let pattern = try CHHapticPattern(events: pulses.map(Self.event), parameters: [])
            guard let current = engine else {
                try start(pattern, on: makeEngine())
                return
            }
            do {
                try start(pattern, on: current)
            } catch {
                // The system can take an engine away (a media services reset),
                // so an old one gets one replacement. A new one that fails is
                // a real error.
                try start(pattern, on: makeEngine())
            }
        }

        private func makeEngine() throws -> CHHapticEngine {
            let engine = try CHHapticEngine()
            // Haptics only: without this the engine joins the app's audio
            // session, and a tick could interrupt what the page is playing.
            engine.playsHapticsOnly = true
            // Stops the engine when it's idle. `start()` before every pattern
            // brings it back, as it does after the app was in the background.
            engine.isAutoShutdownEnabled = true
            self.engine = engine
            return engine
        }

        private func start(_ pattern: CHHapticPattern, on engine: CHHapticEngine) throws {
            try engine.start()
            let player = try engine.makePlayer(with: pattern)
            try player.start(atTime: CHHapticTimeImmediate)
            self.player = player
        }

        /// A tap for a short pulse and a buzz for a longer one. The web API has
        /// no strength, but on a phone's motor a shorter pulse is a lighter one,
        /// and pages are written to that — so a tap's intensity follows its
        /// length.
        private static func event(for pulse: HapticPulse) -> CHHapticEvent {
            guard pulse.isTap else {
                return CHHapticEvent(
                    eventType: .hapticContinuous,
                    parameters: [],
                    relativeTime: pulse.start,
                    duration: pulse.duration
                )
            }
            let strength = Float(0.4 + 0.6 * pulse.duration / HapticPulse.tapLimit)
            return CHHapticEvent(
                eventType: .hapticTransient,
                parameters: [CHHapticEventParameter(parameterID: .hapticIntensity, value: strength)],
                relativeTime: pulse.start
            )
        }
    }

#elseif os(macOS)
    import AppKit
    import SwiftPWACore

    /// `Haptics` over a Force Touch trackpad, felt only while a finger is on it.
    /// AppKit offers taps and nothing longer, so each pulse is one tap at its
    /// start, whatever its length.
    public final class SystemHaptics: Haptics, @unchecked Sendable {
        private let lock = NSLock()
        private var playing: Task<Void, any Error>?

        public init() {}

        public func vibrate(_ pulses: [HapticPulse]) async throws {
            lock.withLock {
                playing?.cancel()
                playing = pulses.isEmpty ? nil : Task { @MainActor in
                    var elapsed = 0.0
                    for pulse in pulses {
                        // Throws when a later pattern cancels this one.
                        try await Task.sleep(for: .seconds(pulse.start - elapsed))
                        elapsed = pulse.start
                        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                    }
                }
            }
        }
    }
#endif
