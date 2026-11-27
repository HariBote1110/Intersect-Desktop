// Big-endian builders and a reader for the TPM 2.0 commands the engine tests use.
// Command codes and handles are from the TCG TPM 2.0 specification (Part 2).

enum TPMCommand {
    /// TPM_ALG_SHA256.
    static let sha256: UInt16 = 0x000B
    /// TPM_RH_OWNER.
    static let ownerHandle: UInt32 = 0x4000_0001
    /// TPM_RS_PW: a password session with an empty password.
    static let passwordSession: UInt32 = 0x4000_0009

    private static let tagNoSessions: UInt16 = 0x8001
    private static let tagSessions: UInt16 = 0x8002

    static func startupClear() -> [UInt8] {
        command(code: 0x0000_0144, handles: [], parameters: be16(0x0000))
    }

    static func getRandom(count: UInt16) -> [UInt8] {
        command(code: 0x0000_017B, handles: [], parameters: be16(count))
    }

    /// TPM_CAP_PCRS, one property, starting from property 0.
    static func getCapabilityPCRs() -> [UInt8] {
        var parameters: [UInt8] = be32(5)
        parameters += be32(0)
        parameters += be32(1)
        return command(code: 0x0000_017A, handles: [], parameters: parameters)
    }

    static func pcrExtend(pcr: UInt32, hashAlg: UInt16, digest: [UInt8]) -> [UInt8] {
        // TPML_DIGEST_VALUES: count, then one TPMT_HA.
        var parameters: [UInt8] = be32(1)
        parameters += be16(hashAlg)
        parameters += digest
        return sessionCommand(code: 0x0000_0182, handles: [pcr], parameters: parameters)
    }

    static func pcrRead(pcr: UInt32, hashAlg: UInt16) -> [UInt8] {
        // TPML_PCR_SELECTION: count, then one TPMS_PCR_SELECTION with a 3-byte bitmap.
        var parameters: [UInt8] = be32(1)
        parameters += be16(hashAlg)
        parameters.append(3)
        parameters += pcrBitmap(pcr)
        return command(code: 0x0000_017E, handles: [], parameters: parameters)
    }

    /// An ordinary NV index, owner-writable and owner-readable, with an empty owner auth.
    static func nvDefineSpace(index: UInt32, size: UInt16) -> [UInt8] {
        let owner_write_and_read: UInt32 = (1 << 1) | (1 << 17)  // TPMA_NV_OWNERWRITE | OWNERREAD
        // TPMS_NV_PUBLIC: nvIndex, nameAlg, attributes, authPolicy (empty), dataSize.
        var publicArea: [UInt8] = be32(index)
        publicArea += be16(sha256)
        publicArea += be32(owner_write_and_read)
        publicArea += be16(0)
        publicArea += be16(size)
        // Parameters: the empty auth (TPM2B_AUTH), then TPM2B_NV_PUBLIC.
        var parameters: [UInt8] = be16(0)
        parameters += be16(UInt16(publicArea.count))
        parameters += publicArea
        return sessionCommand(code: 0x0000_012A, handles: [ownerHandle], parameters: parameters)
    }

    static func nvWrite(index: UInt32, offset: UInt16, data: [UInt8]) -> [UInt8] {
        var parameters: [UInt8] = be16(UInt16(data.count))
        parameters += data
        parameters += be16(offset)
        return sessionCommand(code: 0x0000_0137, handles: [ownerHandle, index], parameters: parameters)
    }

    static func nvRead(index: UInt32, offset: UInt16, size: UInt16) -> [UInt8] {
        var parameters: [UInt8] = be16(size)
        parameters += be16(offset)
        return sessionCommand(code: 0x0000_014E, handles: [ownerHandle, index], parameters: parameters)
    }

    // MARK: - Packing

    private static func command(code: UInt32, handles: [UInt32], parameters: [UInt8]) -> [UInt8] {
        pack(tag: tagNoSessions, code: code, handles: handles, authArea: [], parameters: parameters)
    }

    /// A command with one password session (empty nonce, no attributes, empty HMAC).
    private static func sessionCommand(code: UInt32, handles: [UInt32], parameters: [UInt8]) -> [UInt8] {
        var session: [UInt8] = be32(passwordSession)
        session += be16(0)  // nonce size
        session.append(0)   // session attributes
        session += be16(0)  // HMAC size
        var authArea: [UInt8] = be32(UInt32(session.count))
        authArea += session
        return pack(tag: tagSessions, code: code, handles: handles, authArea: authArea, parameters: parameters)
    }

    private static func pack(
        tag: UInt16, code: UInt32, handles: [UInt32], authArea: [UInt8], parameters: [UInt8]
    ) -> [UInt8] {
        var body: [UInt8] = []
        for handle in handles {
            body += be32(handle)
        }
        body += authArea
        body += parameters
        var packed: [UInt8] = be16(tag)
        packed += be32(UInt32(10 + body.count))  // header: tag, size, code
        packed += be32(code)
        packed += body
        return packed
    }

    /// A 3-byte PCR bitmap with only `pcr` set.
    private static func pcrBitmap(_ pcr: UInt32) -> [UInt8] {
        var bitmap: [UInt8] = [0, 0, 0]
        bitmap[Int(pcr / 8)] = UInt8(1 << (pcr % 8))
        return bitmap
    }

    static func be16(_ value: UInt16) -> [UInt8] {
        [UInt8(value >> 8), UInt8(value & 0xff)]
    }

    static func be32(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8((value >> 16) & 0xff), UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
    }
}

/// A TPM response: header (tag, size, responseCode), then parameters.
struct TPMResponse {
    let bytes: [UInt8]

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var responseCode: UInt32 {
        guard bytes.count >= 10 else { return .max }
        return readBE32(at: 6)
    }

    /// Parameters after the header. For a TPM_ST_SESSIONS response, the 4-byte
    /// parameterSize is skipped and only the parameter bytes are returned.
    var parameters: [UInt8] {
        guard bytes.count >= 10 else { return [] }
        if readBE16(at: 0) == 0x8002 {
            guard bytes.count >= 14 else { return [] }
            let size = Int(readBE32(at: 10))
            return Array(bytes[14..<min(bytes.count, 14 + size)])
        }
        return Array(bytes[10...])
    }

    /// For a TPM_CAP_PCRS response (TPMS_CAPABILITY_DATA holding a TPML_PCR_SELECTION):
    /// the hash algorithm of each bank.
    var pcrSelectionHashes: [UInt16] {
        let p = parameters
        // moreData (1 byte), capability (4 bytes), then the selection count.
        guard p.count >= 9 else { return [] }
        let count = Int(UInt32(p[5]) << 24 | UInt32(p[6]) << 16 | UInt32(p[7]) << 8 | UInt32(p[8]))
        var hashes: [UInt16] = []
        var offset = 9
        for _ in 0..<count {
            guard offset + 3 <= p.count else { break }
            hashes.append(UInt16(p[offset]) << 8 | UInt16(p[offset + 1]))
            offset += 3 + Int(p[offset + 2])
        }
        return hashes
    }

    private func readBE16(at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    private func readBE32(at offset: Int) -> UInt32 {
        UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }
}
