import Darwin
import Foundation

/// The root port each USB device takes on the xHCI controller, in attach order.
///
/// The keyboard and tablet take ports 1 and 2 when `--usb-input` is set. Then the
/// install CD-ROM, the answer media and the NCM adapter each take the next free
/// port, so a machine with all of them uses ports 1 through 5.
package struct USBPortLayout: Equatable {
    package private(set) var keyboard: Int?
    package private(set) var tablet: Int?
    package private(set) var installCDROM: Int?
    package private(set) var answerMedia: Int?
    package private(set) var network: Int?

    package init(input: Bool, installCDROM: Bool, answerMedia: Bool, network: Bool) {
        var next = 1
        func take() -> Int {
            defer { next += 1 }
            return next
        }
        if input {
            keyboard = take()
            tablet = take()
        }
        if installCDROM {
            self.installCDROM = take()
        }
        if answerMedia {
            self.answerMedia = take()
        }
        if network {
            self.network = take()
        }
    }
}

/// Opens a USB mass storage image read only and checks that it is a regular file.
///
/// The caller owns the returned descriptor. `option` names the command line flag in
/// the error message, so the same check serves `--usb-cdrom` and `--usb-answer-media`.
package func openReadOnlyUSBMedia(path: String, option: String) throws -> Int32 {
    let descriptor = open(path, O_RDONLY)
    guard descriptor >= 0 else {
        throw SecantMachineError.failed("cannot open \(path): errno \(errno)")
    }
    var status = stat()
    guard fstat(descriptor, &status) == 0 else {
        close(descriptor)
        throw SecantMachineError.failed("fstat on \(path) failed")
    }
    guard (status.st_mode & S_IFMT) == S_IFREG else {
        close(descriptor)
        throw SecantMachineError.failed("\(option) expects a regular file, \(path) is not one")
    }
    return descriptor
}
