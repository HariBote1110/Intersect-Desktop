import Foundation

/// Inspects the first bytes of a disk image.
public enum DiskContents {
    /// The bytes read from the start of the image. Enough for the MBR signature and the GPT header.
    private static let headerLength = 1024

    /// True when the image has neither an MBR boot signature nor a GPT header, so it holds no
    /// operating system. A file shorter than 512 bytes counts as blank. A missing or unreadable
    /// file returns false, so an I/O error never blocks a start.
    public static func looksBlank(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: headerLength) else { return false }

        let bytes = [UInt8](head)
        if bytes.count < 512 { return true }

        let hasMBRSignature = bytes[510] == 0x55 && bytes[511] == 0xAA
        let hasGPTHeader = bytes.count >= 520
            && Array(bytes[512..<520]) == Array("EFI PART".utf8)
        return !hasMBRSignature && !hasGPTHeader
    }
}
