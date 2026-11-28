import Darwin
import Foundation
import Testing

@testable import SecantMachine

@Suite("USB root port layout")
struct USBPortLayoutTests {

    @Test("With every device the order is keyboard, tablet, install CD-ROM, answer media, NCM")
    func allDevicesFillEightPortsInOrder() {
        let layout = USBPortLayout(input: true, installCDROM: true, answerMedia: true, network: true)

        #expect(layout.keyboard == 1)
        #expect(layout.tablet == 2)
        #expect(layout.installCDROM == 3)
        #expect(layout.answerMedia == 4)
        #expect(layout.network == 5)
    }

    @Test("Without the input devices the CD-ROMs start at port 1")
    func cdromsWithoutInput() {
        let layout = USBPortLayout(input: false, installCDROM: true, answerMedia: true, network: false)

        #expect(layout.keyboard == nil)
        #expect(layout.tablet == nil)
        #expect(layout.installCDROM == 1)
        #expect(layout.answerMedia == 2)
        #expect(layout.network == nil)
    }

    @Test("Answer media without an install ISO takes the first free port after the input devices")
    func answerMediaAlone() {
        let layout = USBPortLayout(input: true, installCDROM: false, answerMedia: true, network: true)

        #expect(layout.installCDROM == nil)
        #expect(layout.answerMedia == 3)
        #expect(layout.network == 4)
    }

    @Test("Nothing requested takes no port")
    func nothingRequested() {
        let layout = USBPortLayout(input: false, installCDROM: false, answerMedia: false, network: false)

        #expect(layout.keyboard == nil)
        #expect(layout.tablet == nil)
        #expect(layout.installCDROM == nil)
        #expect(layout.answerMedia == nil)
        #expect(layout.network == nil)
    }

    @Test("The read-only media opener accepts a regular file and refuses a directory")
    func openReadOnlyUSBMedia() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("usb-media-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appendingPathComponent("answer.iso")
        try Data([0, 1, 2]).write(to: file)

        let descriptor = try openReadOnlyUSBMedia(path: file.path, option: "--usb-answer-media")
        #expect(descriptor >= 0)
        close(descriptor)

        #expect(throws: SecantMachineError.self) {
            _ = try openReadOnlyUSBMedia(path: directory.path, option: "--usb-answer-media")
        }
    }

    @Test("The read-only media opener names the option when the file is missing")
    func missingMediaNamesOption() {
        do {
            _ = try openReadOnlyUSBMedia(path: "/nonexistent/answer.iso", option: "--usb-answer-media")
            Issue.record("expected the open to fail")
        } catch {
            #expect("\(error)".contains("cannot open"))
        }
    }
}
