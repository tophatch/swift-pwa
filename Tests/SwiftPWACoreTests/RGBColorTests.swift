@testable import SwiftPWACore
import Testing

@Suite("RGBColor")
struct RGBColorTests {
    @Test("parses #RRGGBB")
    func sixDigit() throws {
        let c = try #require(RGBColor(hex: "#F4F7F5"))
        #expect(c.bytes == (0xF4, 0xF7, 0xF5))
    }

    @Test("parses without a leading #")
    func noHash() throws {
        let c = try #require(RGBColor(hex: "FF8000"))
        #expect(c.bytes == (0xFF, 0x80, 0x00))
    }

    @Test("expands #RGB shorthand")
    func shorthand() throws {
        let c = try #require(RGBColor(hex: "#0AF"))
        #expect(c.bytes == (0x00, 0xAA, 0xFF))
    }

    @Test("black and white map to 0 and 1")
    func extremes() throws {
        #expect(try #require(RGBColor(hex: "#000000")).red == 0.0)
        let white = try #require(RGBColor(hex: "#ffffff"))
        #expect(white.red == 1.0 && white.green == 1.0 && white.blue == 1.0)
    }

    @Test("a colour is light where black contrasts with it more than white", arguments: [
        ("#FFFFFF", true), ("#FDE68A", true), ("#F97316", true),
        // Mid-tones the gamma-encoded average calls dark: 7.3:1 for black on
        // the green against 2.9:1 for white.
        ("#00B100", true), ("#1E88E5", true),
        ("#2563EB", false), ("#1E3A8A", false), ("#000000", false)
    ])
    func light(hex: String, expected: Bool) throws {
        #expect(try #require(RGBColor(hex: hex)).isLight == expected)
    }

    @Test(
        "rejects malformed input",
        arguments: ["", "#", "#12", "#12345", "#1234567", "ZZZZZZ", "#GGG", "rebeccapurple"]
    )
    func rejects(_ bad: String) {
        #expect(RGBColor(hex: bad) == nil)
    }
}
