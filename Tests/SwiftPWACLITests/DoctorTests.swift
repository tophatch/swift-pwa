import ArgumentParser
import Foundation
@testable import SwiftPWACLISupport
import Testing

@Suite("swift-pwa doctor")
struct DoctorTests {
    @Test("parses an explicit --target")
    func parsesTarget() throws {
        let cmd = try Doctor.parse(["--target", "ios"])
        #expect(cmd.target == .ios)
    }

    @Test("defaults --target to nil (resolved to the host at run time)")
    func defaultsToHost() throws {
        let cmd = try Doctor.parse([])
        #expect(cmd.target == nil)
    }

    @Test("reads the generated-shell version stamp")
    func readsStamp() {
        let stamped = "// swift-pwa-generated: v1.2.3\nimport SwiftPWA\n"
        #expect(Doctor.stampedVersion(in: stamped) == "1.2.3")
    }

    @Test("tolerates a stamp without the leading v")
    func stampWithoutV() {
        #expect(Doctor.stampedVersion(in: "// swift-pwa-generated: 0.9.0\n") == "0.9.0")
    }

    @Test("returns nil for an unstamped source")
    func noStamp() {
        #expect(Doctor.stampedVersion(in: "import SwiftPWA\nstruct App {}\n") == nil)
    }
}

/// The JDK check has to judge the JDK Gradle will run on. Android Studio's
/// bundled runtime moves ahead of the Gradle version the generated project
/// pins, and a check that only asked "is there a JDK" passed a machine whose
/// every build failed.
@Suite("swift-pwa doctor — Gradle's JDK")
struct DoctorJDKTests {
    private static let jbr = "/Applications/Android Studio.app/Contents/jbr/Contents/Home"
    private static let brew17 = "/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home"
    private static let nothing: (origin: String, major: Int?) = ("on PATH", nil)

    private static func discovered(_ path: String) -> AndroidToolchain.JavaResolution {
        .discovered(AndroidToolchain.Found(path: path, envVar: nil))
    }

    @Test("fails when the only JDK is newer than Gradle runs on, and says to install 17")
    func onlyTooNew() {
        let check = Doctor.jdkCheck(java: Self.discovered(Self.jbr), ambient: Self.nothing, installed: (Self.jbr, 28))
        #expect(!check.ok)
        #expect(check.required)
        #expect(check.detail.contains("JDK 28"))
        #expect(check.detail.contains(Self.jbr))
        #expect(check.fix?.contains("openjdk@17") == true)
    }

    @Test("passes every JDK in Gradle's range, wherever it came from", arguments: [17, 21, 25, 27])
    func inRange(major: Int) {
        #expect(Doctor.jdkCheck(java: Self.discovered("/jdk"), ambient: Self.nothing, installed: ("/jdk", major)).ok)
        #expect(Doctor.jdkCheck(java: .ambient, ambient: ("on PATH", major), installed: nil).ok)
    }

    @Test("judges the ambient JDK, not a better one installed beside it")
    func ambientShadowsInstalled() {
        let check = Doctor.jdkCheck(java: .ambient, ambient: ("on PATH", 28), installed: (Self.brew17, 17))
        #expect(!check.ok)
        #expect(check.detail.contains("on PATH"))
        // 17 is there already, so the fix is to point at it, not install it.
        #expect(check.fix?.contains("JAVA_HOME=\"\(Self.brew17)\"") == true)
        #expect(check.fix?.contains("brew install") == false)
    }

    @Test("an ambient JDK outside the range asks for JAVA_HOME as well as an install", arguments: [8, 11, 28, 30])
    func ambientUnsupported(major: Int) {
        let check = Doctor.jdkCheck(java: .ambient, ambient: ("$JAVA_HOME (/jdk)", major), installed: (Self.jbr, 28))
        #expect(!check.ok)
        #expect(check.detail.contains("$JAVA_HOME (/jdk)"))
        #expect(check.fix?.contains("set JAVA_HOME") == true)
    }

    @Test("a JDK whose version can't be read passes")
    func unknownVersion() {
        #expect(Doctor.jdkCheck(java: .ambient, ambient: Self.nothing, installed: nil).ok)
        #expect(Doctor.jdkCheck(java: Self.discovered("/jdk"), ambient: Self.nothing, installed: ("/jdk", nil)).ok)
    }

    @Test("reports no JDK at all")
    func missing() {
        let check = Doctor.jdkCheck(java: .missing, ambient: Self.nothing, installed: nil)
        #expect(!check.ok)
        #expect(check.detail == "no Java runtime found")
    }
}

/// The audio-session advisory. The pairing it checks — audio present, policy
/// absent — is the whole design: either half alone has to stay silent, or the
/// check becomes noise a developer learns to skip past.
@Suite("swift-pwa doctor — audio session policy")
struct DoctorAudioPolicyTests {
    private func project(web: [String: String]) throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("doctor-audio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("web"), withIntermediateDirectories: true
        )
        let manifest = """
        {"id":"com.example.a","name":"A","version":"1.0.0",
         "web":{"directory":"web","entry":"index.html"},
         "window":{"title":"A","width":800,"height":600,"resizable":true,"fullscreen":false}}
        """
        try manifest
            .write(to: root.appendingPathComponent("pwa.json"), atomically: true, encoding: .utf8)
        for (name, text) in web {
            let file = root.appendingPathComponent("web").appendingPathComponent(name)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        return root
    }

    @Test("audio without a declared policy is advisory, and names its evidence")
    func flagsUndeclared() throws {
        let root = try project(web: ["index.html": "<audio src='/tone.mp3'></audio>"])
        defer { try? FileManager.default.removeItem(at: root) }
        let checks = Doctor.audioPolicy(in: root)
        #expect(checks.count == 1)
        #expect(checks.first?.ok == false)
        // Advisory, never a build failure: a bundled framework that merely
        // mentions AudioContext would otherwise wedge anyone's `doctor`.
        #expect(checks.first?.required == false)
        // The file is in the message so a false positive is dismissed at a
        // glance rather than investigated.
        #expect(checks.first?.detail.contains("index.html") == true)
    }

    @Test("a declared policy passes")
    func declaredPasses() throws {
        let root = try project(web: [
            "index.html": "<audio src='/tone.mp3'></audio>",
            "app.js": "navigator.audioSession.type = 'playback';"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(Doctor.audioPolicy(in: root).first?.ok == true)
    }

    @Test("a page that makes no sound is not asked about audio at all")
    func silentAppSaysNothing() throws {
        let root = try project(web: ["index.html": "<h1>hello</h1><script>render();</script>"])
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(Doctor.audioPolicy(in: root).isEmpty)
    }

    /// `.play()` matches a video element, a Web Animations call and half the
    /// game loops in existence, so it is deliberately not a signal.
    @Test("an unrelated .play() is not mistaken for audio")
    func playAloneIsNotAudio() throws {
        let root = try project(web: ["index.html": "<script>spriteAnimation.play();</script>"])
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(Doctor.audioPolicy(in: root).isEmpty)
    }

    @Test("Web Audio counts as audio, not just media elements")
    func webAudioCounts() throws {
        let root = try project(web: ["game.js": "const ctx = new AudioContext();"])
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(Doctor.audioPolicy(in: root).first?.ok == false)
    }

    @Test("no project means no opinion")
    func noProject() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("doctor-audio-empty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(Doctor.audioPolicy(in: root).isEmpty)
    }

    // MARK: - swiftly list scanning (the non-Apple half of the toolchain match)

    @Test("matches a swiftly-installed toolchain in the SDK's release line")
    func swiftlyListMatches() {
        // Real `swiftly list` output: one toolchain per line, with optional
        // trailing markers.
        #expect(Doctor.swiftlyLine("Swift 6.4.0", isRelease: "6.4"))
        #expect(Doctor.swiftlyLine("Swift 6.4.0 (in use) (default)", isRelease: "6.4"))
        #expect(Doctor.swiftlyLine("Swift 6.4", isRelease: "6.4"))
    }

    @Test("a different release line is not a match")
    func swiftlyListRejects() {
        // `Swift 6.40` must not answer for 6.4: the SDK's prebuilt modules
        // load only in their own release, so a prefix test alone would report
        // a toolchain that can't compile against the SDK.
        #expect(!Doctor.swiftlyLine("Swift 6.40.0", isRelease: "6.4"))
        #expect(!Doctor.swiftlyLine("Swift 6.2.0 (in use) (default)", isRelease: "6.4"))
        #expect(!Doctor.swiftlyLine("Installed release toolchains", isRelease: "6.4"))
        #expect(!Doctor.swiftlyLine("", isRelease: "6.4"))
    }
}
