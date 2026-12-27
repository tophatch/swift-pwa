import Foundation
@testable import SwiftPWACLISupport
import Testing

/// The driver handshake parse, and where a driven build's own output goes.
@Suite("drive launch plumbing")
struct DriveLaunchTests {
    /// Driving an iOS target needs `xcrun` and usbmuxd, so those paths — and
    /// the option validation guarding them — only exist on macOS.
    static var isMacOS: Bool {
        #if os(macOS)
            true
        #else
            false
        #endif
    }

    @Test("SWIFT_PWA_WEB_DATA reaches a simulator or device launch when it's set, and only then")
    func forwardsWebData() {
        var environment = ["SWIFT_PWA_DRIVE": "0"]
        LaunchedApp.forwardWebData(into: &environment, from: ["SWIFT_PWA_WEB_DATA": "ephemeral", "HOME": "/x"])
        #expect(environment == ["SWIFT_PWA_DRIVE": "0", "SWIFT_PWA_WEB_DATA": "ephemeral"])

        var untouched = ["SWIFT_PWA_DRIVE": "0"]
        LaunchedApp.forwardWebData(into: &untouched, from: ["HOME": "/x"])
        #expect(untouched == ["SWIFT_PWA_DRIVE": "0"])
    }

    @Test("parses the announcement line")
    func parsesAnnouncement() throws {
        let parsed = try #require(
            HandshakeReader.parse("swift-pwa driver listening port=51234 token=deadbeef")
        )
        #expect(parsed.port == 51234)
        #expect(parsed.token == "deadbeef")
    }

    /// The iOS Simulator relays the app's stdout through a PTY, so the line
    /// arrives CRLF-terminated. A token carrying a trailing `\r` connects fine
    /// and then has every frame refused — "missing or incorrect token" — which
    /// reads like a driver bug rather than a line-ending one.
    @Test("tolerates the CRLF the simulator's console relay adds")
    func parsesCRLFLine() throws {
        let parsed = try #require(
            HandshakeReader.parse("swift-pwa driver listening port=51234 token=deadbeef\r")
        )
        #expect(parsed.token == "deadbeef")
        #expect(parsed.port == 51234)
    }

    @Test("ignores anything that isn't the announcement")
    func ignoresOtherOutput() {
        #expect(HandshakeReader.parse("some app log line") == nil)
        #expect(HandshakeReader.parse("swift-pwa driver listening port=51234") == nil)
    }

    /// `--timeout` was capped at 60s here, so raising it did nothing (it still
    /// has to end, and an app that died shouldn't cost the whole wait).
    @Test("the port wait ends at the announcement, the limit, or the app's exit")
    func handshakeWaitEndings() {
        let announced = HandshakeReader()
        announced.consume(Data("swift-pwa driver listening port=51234 token=deadbeef\n".utf8))
        #expect(announced.wait(seconds: 30, while: { true })?.port == 51234)
        // Announced and then exited: the announcement still counts.
        let brief = HandshakeReader()
        brief.consume(Data("swift-pwa driver listening port=51235 token=deadbeef\n".utf8))
        #expect(brief.wait(seconds: 30, while: { false })?.port == 51235)

        let clock = ContinuousClock()
        var result: HandshakeReader.Announcement?
        let limited = clock.measure { result = HandshakeReader().wait(seconds: 0.6, while: { true }) }
        #expect(result == nil)
        #expect(limited >= .seconds(0.6))
        let exited = clock.measure { result = HandshakeReader().wait(seconds: 600, while: { false }) }
        #expect(result == nil)
        #expect(exited < .seconds(60))
    }

    @Test("silence is told apart from an app that ran without a driver")
    func handshakeReportsOutput() {
        let reader = HandshakeReader()
        #expect(!reader.receivesOutput(within: 0))
        reader.consume(Data("com.example.app: 4242".utf8)) // no newline: how simctl's line can arrive
        #expect(reader.receivesOutput(within: 0))

        let silent = SimulatorControl.launchFailure(appStarted: false, exited: false, udid: "U", timeout: 300)
        #expect(silent.contains("didn't start the app"))
        #expect(silent.contains("300s"))
        #expect(!silent.contains("--configuration release"))
        let driverless = SimulatorControl.launchFailure(appStarted: true, exited: false, udid: "U", timeout: 300)
        #expect(driverless.contains("--configuration release"))
        let died = SimulatorControl.launchFailure(appStarted: true, exited: true, udid: "U", timeout: 300)
        #expect(died.contains("the app exited"))
        #expect(!died.contains("--configuration release"))
    }

    /// Dictionary order differs between processes, so this can pass by luck
    /// with a couple of runtimes; eight leave it about one chance in 40,000.
    @Test("simulators are listed newest iOS first, whatever order the JSON decodes to")
    func simulatorOrder() throws {
        let versions = ["18-5", "18-6", "26-0", "26-1", "26-2", "26-10", "27-0", "9-3"]
        var runtimes: [String: Any] = ["com.apple.CoreSimulator.SimRuntime.watchOS-99-0": [
            ["udid": "W", "name": "Watch", "state": "Shutdown"]
        ]]
        for version in versions {
            runtimes["com.apple.CoreSimulator.SimRuntime.iOS-\(version)"] = [
                ["udid": "\(version)-a", "name": "iPhone Pro", "state": "Shutdown"],
                ["udid": "\(version)-b", "name": "iPhone Air", "state": "Booted"]
            ]
        }
        let json = try String(decoding: JSONSerialization.data(withJSONObject: ["devices": runtimes]), as: UTF8.self)
        let expected = ["27-0", "26-10", "26-2", "26-1", "26-0", "18-6", "18-5", "9-3"]
        #expect(SimulatorControl.devices(fromSimctlJSON: json).map(\.udid) == expected
            .flatMap { ["\($0)-a", "\($0)-b"] })
        #expect(SimulatorControl.devices(fromSimctlJSON: "not json").isEmpty)
    }

    /// A verb's result is the only thing allowed on stdout, so the build's own
    /// chatter goes to stderr — the same reason the app's output does. (Asserted
    /// by identity, not by file descriptor: `FileHandle.fileDescriptor` is
    /// unavailable on Windows, and the test targets compile there.)
    @Test("build progress never goes to stdout")
    func progressSinkAvoidsStdout() {
        #expect(LaunchedApp.progressSink === FileHandle.standardError)
    }

    /// `--target ios` means the *device* now, and the simulator is the one you
    /// ask for. Before device driving existed the two were the same thing, so a
    /// regression here would silently send a device run to the simulator (or the
    /// reverse) rather than failing.
    ///
    /// macOS-only because it goes through `parse`, which runs `validate()` —
    /// and validation refuses both iOS targets off-macOS, which is correct:
    /// neither `xcrun` nor usbmuxd exists there.
    @Test("--target ios picks the device, --simulator picks the simulator", .enabled(if: isMacOS))
    func iosTargetResolution() throws {
        let device = try DriveInfo.parse(["--target", "ios"])
        #expect(device.options.runsOnDevice)
        #expect(!device.options.runsOnSimulator)

        let simulator = try DriveInfo.parse(["--target", "ios", "--simulator"])
        #expect(simulator.options.runsOnSimulator)
        #expect(!simulator.options.runsOnDevice)

        let bare = try DriveInfo.parse(["--simulator"])
        #expect(bare.options.runsOnSimulator)
        #expect(!bare.options.runsOnDevice)

        let host = try DriveInfo.parse([])
        #expect(!host.options.runsOnDevice)
        #expect(!host.options.runsOnSimulator)
    }

    /// `--background` is a property of a *launch*, and the two ways to ask for
    /// something it can't do are refused rather than accepted and ignored.
    ///
    /// iOS is the interesting one: a backgrounded app there is a *suspended*
    /// app, and a verb sent to a suspended app doesn't fail — it queues in the
    /// listen backlog and answers when the app comes forward. Accepting the
    /// flag would turn that into a run that looks like a hang.
    @Test("--background is refused where it can't work", .enabled(if: isMacOS))
    func backgroundIsRefusedWhereItCannotWork() throws {
        #expect(try DriveInfo.parse(["--background"]).options.background)
        #expect(throws: (any Error).self) { try DriveInfo.parse(["--background", "--simulator"]) }
        #expect(throws: (any Error).self) { try DriveInfo.parse(["--background", "--target", "ios"]) }
        // An app that's already running was launched with (or without) the
        // environment variable; the flag can't reach back and change that.
        #expect(throws: (any Error).self) {
            try DriveInfo.parse(["--background", "--attach", "51234", "--token", "deadbeef"])
        }
    }

    /// Every target but the host's own and iOS used to fall through to
    /// building and driving the host app, answering for the wrong platform
    /// without a word (#323).
    @Test("a target drive can't reach is refused, not run on the host", .enabled(if: isMacOS))
    func unreachableTargetIsRefused() throws {
        for target in ["android", "linux", "windows"] {
            #expect(throws: (any Error).self, "\(target)") { try DriveInfo.parse(["--target", target]) }
        }
        #expect(try DriveInfo.parse(["--target", "macos"]).options.target == .macos)
    }

    @Test("a normal run asks for nothing")
    func backgroundIsOffByDefault() throws {
        #expect(try !(DriveInfo.parse([]).options.background))
    }
}

#if os(macOS)

    /// The usbmux relay that reaches an app's control socket on a physical iOS
    /// device. Only the pure wire encoding is unit-testable — the rest needs a
    /// cabled device — but that encoding is the part it's easy to get silently
    /// wrong.
    @Suite("usbmux wire format")
    struct USBMuxTests {
        /// usbmuxd passes the port through to the device as a network-order
        /// `sin_port` without converting it, so it has to arrive byte-swapped.
        /// Getting this wrong asks for a *different, valid-looking* port, which
        /// is refused exactly the way a not-listening app is.
        @Test("a port is byte-swapped into network order")
        func portIsByteSwapped() {
            #expect(USBMux.wirePort(56456) == 35036) // 0xDC88 → 0x88DC
            #expect(USBMux.wirePort(62078) == 32498) // lockdownd, 0xF27E → 0x7EF2
            #expect(USBMux.wirePort(0x0100) == 0x0001)
            #expect(USBMux.wirePort(0x0001) == 0x0100)
        }

        /// Driving reaches the app through the device's own loopback, which only
        /// the USB transport relays into — a Wi-Fi-paired device shows up here
        /// but can't carry a driver session, and has to be told apart.
        @Test("only a USB-attached device can carry a driver session")
        func onlyUSBCounts() {
            #expect(USBMux.Device(id: 1, serial: "UDID", connectionType: "USB").isUSB)
            #expect(!USBMux.Device(id: 1, serial: "UDID", connectionType: "Network").isUSB)
            #expect(!USBMux.Device(id: 1, serial: "UDID", connectionType: "Unknown").isUSB)
        }
    }

#endif
