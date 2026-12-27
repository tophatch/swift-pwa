import _SwiftPWATestSupport
import Foundation
@testable import SwiftPWACore
import Testing

@Suite("BridgeRuntime end-to-end")
@MainActor
struct BridgeRuntimeTests {
    private func setUp() async -> (MockAppContext, MockWindow, MockWebView, BridgeRuntime) {
        let app = MockAppContext()
        app.use(WindowPlugin())
        let webView = MockWebView()
        let win = MockWindow(webView: webView)
        // Manually insert into the app's window map so command resolution
        // by id works (createWindow would create its own MockWebView).
        app.attach(win)
        let bridge = BridgeRuntime(
            webView: webView,
            registry: app.registry,
            windowID: win.id,
            app: app
        )
        bridge.start()
        return (app, win, webView, bridge)
    }

    @Test("invoke window.setTitle round-trips a reply frame")
    func invokeRoundTrip() async throws {
        let (_, win, webView, bridge) = await setUp()
        defer { bridge.stop() }

        try webView.sendInvoke(
            id: 100,
            command: "window.setTitle",
            payload: SetTitleArgs(id: nil, title: "from JS")
        )

        // Wait for the reply frame to land in deliveredFrames.
        try await waitFor { webView.deliveredFrames.contains(where: { frame in
            if case let .reply(id, _, _) = frame, id == 100 { return true }
            return false
        }) }

        #expect(win.title() == "from JS")
        guard case let .reply(id, _, _) = webView.deliveredFrames.first(where: {
            if case .reply = $0 { true } else { false }
        }) else { Issue.record("expected reply"); return }
        #expect(id == 100)
    }

    @Test("invoke unknown command produces an error reply")
    func invokeUnknown() async throws {
        let (_, _, webView, bridge) = await setUp()
        defer { bridge.stop() }

        try webView.sendInvoke(id: 200, command: "no.such.command", payload: EmptyArgs())
        try await waitFor { webView.deliveredFrames.contains(where: { frame in
            if case .replyError = frame { return true }
            return false
        }) }
        guard case let .replyError(_, err, _) = webView.deliveredFrames.first(where: {
            if case .replyError = $0 { true } else { false }
        }) else { Issue.record("expected error"); return }
        #expect(err.code == BridgeError.notFound)
    }

    @Test("a reply whose bytes aren't JSON fails the call instead of never settling")
    func malformedReplyFailsTheCall() async throws {
        let (app, _, webView, bridge) = await setUp()
        defer { bridge.stop() }
        app.registry.register("raw.bad") { _ in .ok(Data("{\"a\":".utf8)) }
        app.registry.register("raw.badStream") { _ in
            .stream(AsyncThrowingStream { continuation in
                continuation.yield(Data("[1,]".utf8))
                continuation.finish()
            })
        }

        try webView.sendInvoke(id: 210, command: "raw.bad", payload: EmptyArgs())
        try webView.sendSubscribe(id: 211, command: "raw.bad", payload: EmptyArgs())
        try webView.sendSubscribe(id: 212, command: "raw.badStream", payload: EmptyArgs())
        func encodeError(_ wanted: UInt64) -> BridgeError? {
            for case let .replyError(id, err, _) in webView.deliveredFrames where id == wanted {
                return err
            }
            return nil
        }
        try await waitFor { [210, 211, 212].allSatisfy { encodeError($0) != nil } }
        for id: UInt64 in [210, 211, 212] {
            #expect(encodeError(id)?.code == BridgeError.encode)
            #expect(encodeError(id)?.message.contains("not well-formed JSON") == true)
        }
        // The one-shot subscribe failed, so it isn't also ended as if it had
        // delivered.
        #expect(!webView.deliveredFrames.contains(.end(id: 211)))
    }

    @Test("subscribe pumps events then ends on unsubscribe")
    func subscribeUnsubscribe() async throws {
        let (_, win, webView, bridge) = await setUp()
        defer { bridge.stop() }

        try webView.sendSubscribe(id: 300, command: "window.subscribe", payload: TargetOnlyArgs(id: nil))
        // Wait for the window itself to be observed, not just for the bridge to
        // hold the subscription: that comes first, and events emitted in
        // between reach nobody.
        try await waitForCondition { win.observerCount == 1 }
        #expect(bridge.hasActiveSubscription(id: 300))

        win.emit(.didFocus)
        win.emit(.didBlur)
        try await waitForCondition {
            webView.deliveredFrames.count(where: { frame in
                if case let .event(id, _, _) = frame, id == 300 { true } else { false }
            }) >= 2
        }
        // Now unsubscribe; the bridge should not deliver further events.
        webView.send(.unsubscribe(id: 300))
        try await waitForCondition { !bridge.hasActiveSubscription(id: 300) }
        let countBefore = webView.deliveredFrames.count(where: { frame in
            if case let .event(id, _, _) = frame, id == 300 { true } else { false }
        })
        win.emit(.didFocus)
        try await Task.sleep(for: .milliseconds(50))
        let countAfter = webView.deliveredFrames.count(where: { frame in
            if case let .event(id, _, _) = frame, id == 300 { true } else { false }
        })
        #expect(countAfter == countBefore)
    }
}

/// Spin until `condition()` becomes true, or the timeout elapses.
///
/// 10 seconds, not 2: these wait on work that has to cross an actor hop or a
/// task start, and on a loaded CI runner sharing a machine with ~900 other
/// tests that can take longer than a couple of seconds — which showed up as
/// `pushRaceIsBuffered` failing on GitHub while passing every time locally.
/// A generous bound costs nothing when the condition is met and only adds
/// waiting to runs that are already failing; a tight one turns a slow machine
/// into a false negative, which is the more expensive mistake.
@MainActor
func waitFor(timeout: Duration = .seconds(10), condition: () -> Bool) async throws {
    try await waitForCondition(timeout: timeout, condition)
}

@MainActor
func waitForCondition(timeout: Duration = .seconds(10), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now >= deadline {
            Issue.record("waitForCondition timed out after \(timeout)")
            return
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}
