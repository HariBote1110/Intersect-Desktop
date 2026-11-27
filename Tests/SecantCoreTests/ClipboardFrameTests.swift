import Foundation
import Testing

@testable import SecantCore

@Suite("Clipboard frames: one line per message on the clipboard port")
struct ClipboardFrameTests {
    @Test("A text is written as T, a space, base64 of its UTF-8 bytes and a newline")
    func encodingFormat() throws {
        let encoded = try #require(ClipboardFrame.encode("abc"))
        #expect(encoded == Data("T YWJj\n".utf8))
    }

    @Test("Japanese text with newlines survives an encode and decode round trip")
    func roundTrip() throws {
        let text = "Secant クリップボード\n二行目\tタブ 123"
        let encoded = try #require(ClipboardFrame.encode(text))
        var decoder = ClipboardFrame.Decoder()

        #expect(decoder.append(encoded) == [text])
    }

    @Test("A line split across chunks is decoded once it is complete")
    func partialLinesAcrossChunks() throws {
        let encoded = try #require(ClipboardFrame.encode("from guest 456"))
        var decoder = ClipboardFrame.Decoder()
        var results: [String] = []

        for byte in encoded {
            results += decoder.append(Data([byte]))
        }

        #expect(results == ["from guest 456"])
    }

    @Test("Unknown lines and lines with invalid base64 are ignored")
    func unknownLinesIgnored() throws {
        let valid = try #require(ClipboardFrame.encode("ok"))
        var decoder = ClipboardFrame.Decoder()
        let input = Data("X something\n".utf8) + Data("T !!!not base64!!!\n".utf8) + valid

        #expect(decoder.append(input) == ["ok"])
    }

    @Test("A line longer than the limit is dropped and the next line still decodes")
    func overlongLineDropped() throws {
        var decoder = ClipboardFrame.Decoder(maximumLineLength: 16)
        let long = Data(("T " + String(repeating: "A", count: 64) + "\n").utf8)
        let short = try #require(ClipboardFrame.encode("hi"))

        #expect(decoder.append(long + short) == ["hi"])
    }

    @Test("Text too large for one line is refused by the encoder")
    func encoderRefusesOverlong() {
        let text = String(repeating: "x", count: ClipboardFrame.maximumLineLength)
        #expect(ClipboardFrame.encode(text) == nil)
    }
}
