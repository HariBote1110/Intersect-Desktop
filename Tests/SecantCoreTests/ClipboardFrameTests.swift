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

    @Test("PNG image frames encode as I <base64> and round trip through appendMessages")
    func imageRoundTrip() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02, 0x03])
        let encoded = try #require(ClipboardFrame.encodeImage(png))
        #expect(encoded.starts(with: Data("I ".utf8)))
        #expect(encoded.last == 0x0A)

        var decoder = ClipboardFrame.Decoder()
        #expect(decoder.appendMessages(encoded) == [.image(png)])
    }

    @Test("Empty image payload is rejected")
    func emptyImageRejected() {
        #expect(ClipboardFrame.encodeImage(Data()) == nil)
        var decoder = ClipboardFrame.Decoder()
        #expect(decoder.appendMessages(Data("I \n".utf8)).isEmpty)
    }

    @Test("File transfer frames (FB, FD, FE) round trip cleanly")
    func fileTransferRoundTrip() throws {
        let payload = Data("hello windows desktop!".utf8)
        let begin = try #require(ClipboardFrame.encode(.fileBegin(id: "f1", name: "folder/notes.txt", size: UInt64(payload.count))))
        let chunk = try #require(ClipboardFrame.encode(.fileChunk(id: "f1", data: payload)))
        let end = try #require(ClipboardFrame.encode(.fileEnd(id: "f1")))

        var decoder = ClipboardFrame.Decoder()
        let messages = decoder.appendMessages(begin + chunk + end)
        #expect(messages == [
            .fileBegin(id: "f1", name: "folder/notes.txt", size: UInt64(payload.count)),
            .fileChunk(id: "f1", data: payload),
            .fileEnd(id: "f1"),
        ])
    }

    @Test("Path traversal and absolute paths are rejected in file transfer frames")
    func unsafeFilePathsRejected() {
        for bad in ["", "/etc/passwd", "../secret.txt", "a/../b.txt", "dir\\file.txt", "C:file.txt", "."] {
            #expect(ClipboardFrame.sanitizedRelativePath(bad) == nil)
            #expect(ClipboardFrame.encode(.fileBegin(id: "f1", name: bad, size: 10)) == nil)
        }
    }

    @Test("Legacy append(_:) returns only text messages when mixed with images and files")
    func legacyAppendFiltersTextOnly() throws {
        let text = try #require(ClipboardFrame.encode("hello"))
        let image = try #require(ClipboardFrame.encodeImage(Data([1, 2, 3, 4])))
        let end = try #require(ClipboardFrame.encode(.fileEnd(id: "f1")))

        var decoder = ClipboardFrame.Decoder()
        #expect(decoder.append(image + text + end) == ["hello"])
    }
}
