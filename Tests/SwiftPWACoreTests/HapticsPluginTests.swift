import _SwiftPWATestSupport
import Foundation
@testable import SwiftPWACore
import Testing

/// The native half of the `navigator.vibrate` fill.
@Suite("HapticsPlugin")
@MainActor
struct HapticsPluginTests {
    final class MockHaptics: Haptics, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [[HapticPulse]] = []

        var calls: [[HapticPulse]] {
            lock.withLock { _calls }
        }

        func vibrate(_ pulses: [HapticPulse]) async throws {
            lock.withLock { _calls.append(pulses) }
        }
    }

    private func dispatch(_ json: String) async -> (InvocationResult, [[HapticPulse]]) {
        let app = MockAppContext()
        let haptics = MockHaptics()
        app.use(HapticsPlugin(haptics))
        let invocation = Invocation(id: 1, command: "__haptics.vibrate", payload: Data(json.utf8))
        let result = await app.registry.dispatch(
            CommandContext(invocation: invocation, caller: .agent, appContext: app)
        )
        return (result, haptics.calls)
    }

    @Test("a pattern reaches the backend as pulses")
    func playsPattern() async {
        let (result, calls) = await dispatch(#"{"pattern":[10,50,200]}"#)
        guard case .ok = result else { Issue.record("expected ok, got \(result)"); return }
        #expect(calls == [[
            HapticPulse(start: 0, duration: 0.01),
            HapticPulse(start: 0.06, duration: 0.2)
        ]])
    }

    /// Both are how the web API stops a vibration, so they have to reach the
    /// backend rather than being dropped as nothing to do.
    @Test("0 and an empty pattern reach the backend as a stop", arguments: ["[0]", "[]"])
    func stops(pattern: String) async {
        let (_, calls) = await dispatch(#"{"pattern":\#(pattern)}"#)
        #expect(calls == [[]])
    }

    /// Every window shares the hardware, and each one sends a stop as it goes
    /// hidden, whether or not what's playing is its own.
    @Test("a window's stop leaves another window's vibration playing")
    func stopBelongsToItsWindow() async {
        let app = MockAppContext()
        let haptics = MockHaptics()
        app.use(HapticsPlugin(haptics))
        let first = CommandCaller.page(WindowID()), second = CommandCaller.page(WindowID())
        func vibrate(_ pattern: String, from caller: CommandCaller) async {
            let payload = Data(#"{"pattern":\#(pattern)}"#.utf8)
            let invocation = Invocation(id: 1, command: "__haptics.vibrate", payload: payload)
            _ = await app.registry.dispatch(
                CommandContext(invocation: invocation, caller: caller, appContext: app)
            )
        }
        let tap = [HapticPulse(start: 0, duration: 0.01)], buzz = [HapticPulse(start: 0, duration: 5)]

        await vibrate("[10]", from: first)
        await vibrate("[5000]", from: second)
        await vibrate("[]", from: first)
        #expect(haptics.calls == [tap, buzz])

        await vibrate("[]", from: second)
        #expect(haptics.calls == [tap, buzz, []])
    }

    @Test("a short pulse is a tap and a long one isn't")
    func tapLimit() {
        #expect(HapticPulse(start: 0, duration: 0.01).isTap)
        #expect(HapticPulse(start: 0, duration: 0.03).isTap)
        #expect(!HapticPulse(start: 0, duration: 0.031).isTap)
    }

    @Test("a trailing pause plays nothing")
    func trailingPause() {
        #expect(HapticPulse.pulses(fromPattern: [20, 500]) == [HapticPulse(start: 0, duration: 0.02)])
    }

    @Test("a pattern is cut to Chromium's limits")
    func limits() {
        #expect(HapticPulse.pulses(fromPattern: [4_294_967_295]) == [HapticPulse(start: 0, duration: 10)])
        // 99 entries, on and off by turns, is 50 pulses.
        #expect(HapticPulse.pulses(fromPattern: Array(repeating: 1, count: 500)).count == 50)
    }
}

/// The fill's text, asserted against `bridge.js` rather than a copy.
@Suite("navigator.vibrate fill")
struct VibrateFillTests {
    private var bridge: String {
        (try? BridgeScript.source()) ?? ""
    }

    @Test("it only installs where the engine lacks the API")
    func onlyWhenAbsent() {
        #expect(bridge.contains(#"!("vibrate" in navigator)"#))
    }

    @Test("it calls the command the plugin registers")
    func commandNameAgrees() {
        #expect(bridge.contains(#"invoke("__haptics.vibrate""#))
    }
}
