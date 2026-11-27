import Darwin
import Foundation
import SecantCore

/// Opens (or creates) the variable store. A missing or empty file is filled
/// with 0xFF, which is what an erased NOR flash reads as.
package func openVariableStore(_ path: String, log: SecantLogSink) throws -> (store: VariableStore, contents: [UInt8]) {
    let descriptor = open(path, O_RDWR | O_CREAT, 0o644)
    guard descriptor >= 0 else {
        throw SecantMachineError.failed("cannot open or create \(path): errno \(errno)")
    }
    var status = stat()
    guard fstat(descriptor, &status) == 0 else {
        close(descriptor)
        throw SecantMachineError.failed("fstat on \(path) failed")
    }
    guard (status.st_mode & S_IFMT) == S_IFREG else {
        close(descriptor)
        throw SecantMachineError.failed("--vars expects a regular file, \(path) is not one")
    }
    guard UInt64(status.st_size) <= flashBankSize else {
        close(descriptor)
        throw SecantMachineError.failed("variable store \(path) is \(status.st_size) bytes; the flash bank is \(flashBankSize)")
    }

    let store = VariableStore(descriptor: descriptor, path: path, log: log)
    if status.st_size == 0 {
        let blank = [UInt8](repeating: 0xFF, count: Int(variableStoreSize))
        store.initialise(contents: blank)
        log.writeLine("[v2] vars: created \(path) with \(variableStoreSize) bytes of 0xFF")
        return (store, blank)
    }

    var contents = [UInt8](repeating: 0xFF, count: Int(status.st_size))
    var filled = 0
    while filled < contents.count {
        let result = pread(descriptor, &contents[filled], contents.count - filled, off_t(filled))
        if result < 0 {
            if errno == EINTR { continue }
            close(descriptor)
            throw SecantMachineError.failed("cannot read \(path): errno \(errno)")
        }
        if result == 0 { break }
        filled += result
    }
    log.writeLine("[v2] vars: \(path) \(contents.count) bytes"
          + " (\(contents.count % CFIFlash.blockSize == 0 ? "whole blocks" : "not a multiple of the block size"))")
    return (store, contents)
}
