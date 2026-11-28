/// A data register named by a load or store: a general register (31 is XZR for data),
/// or a SIMD&FP register whose access size gives the S, D or Q view.
public enum ISV0DataRegister: Equatable, Sendable {
    case general(index: Int, width: Int)
    case simd(index: Int)
}

/// One load or store that an ISV=0 abort left to the hypervisor to emulate.
public struct ISV0Transfer: Equatable, Sendable {
    public enum Addressing: Equatable, Sendable {
        case offset
        case preIndex
        case postIndex
    }

    /// The instruction's mnemonic, lower case, for logs ("ldp", "ldrsh", "ldursb").
    public var opcode: String
    public var isLoad: Bool
    /// One entry per element; a pair has two.
    public var registers: [ISV0DataRegister]
    /// Bytes per element: 1, 2, 4, 8 or 16 (a Q register is two 8-byte accesses).
    public var elementBytes: Int
    /// Loads only: sign-extend the element to this width (32 or 64), else zero-extend.
    public var signExtendTo: Int?
    /// Base register number; 31 is the stack pointer.
    public var base: Int
    /// Byte offset from the base (pre- and post-index forms use it as the update).
    public var offset: Int64
    public var addressing: Addressing

    public init(opcode: String, isLoad: Bool, registers: [ISV0DataRegister], elementBytes: Int,
                signExtendTo: Int?, base: Int, offset: Int64, addressing: Addressing) {
        self.opcode = opcode
        self.isLoad = isLoad
        self.registers = registers
        self.elementBytes = elementBytes
        self.signExtendTo = signExtendTo
        self.base = base
        self.offset = offset
        self.addressing = addressing
    }

    /// A short description for logs, for example "ldp w1, w2, [sp, #8]".
    public var summary: String {
        let names = registers.map { register -> String in
            switch register {
            case .general(let index, let width):
                if index == 31 { return width == 64 ? "xzr" : "wzr" }
                return "\(width == 64 ? "x" : "w")\(index)"
            case .simd(let index):
                switch elementBytes {
                case 1: return "b\(index)"
                case 2: return "h\(index)"
                case 4: return "s\(index)"
                case 8: return "d\(index)"
                default: return "q\(index)"
                }
            }
        }.joined(separator: ", ")
        let baseName = base == 31 ? "sp" : "x\(base)"
        let immediate = offset == 0 ? "" : ", #\(offset)"
        switch addressing {
        case .offset: return "\(opcode) \(names), [\(baseName)\(immediate)]"
        case .preIndex: return "\(opcode) \(names), [\(baseName)\(immediate)]!"
        case .postIndex: return "\(opcode) \(names), [\(baseName)], #\(offset)"
        }
    }
}

public enum ISV0Instruction: Equatable, Sendable {
    case transfer(ISV0Transfer)
    /// A form outside the supported set; the word is kept for the log.
    case unsupported(UInt32)
}

/// Decodes the load/store forms that compilers emit for device registers: LDP/STP and
/// LDPSW, and LDR/STR (immediate: unsigned offset, pre-index, post-index, unscaled) with
/// the sign-extending LDRS* forms, each in its general and SIMD&FP (B, H, S, D, Q) variant.
/// Everything else, including register-offset, literal, exclusive and non-temporal forms,
/// is `unsupported`.
public enum ISV0Decoder {
    public static func decode(_ word: UInt32) -> ISV0Instruction {
        if let transfer = decodePair(word) ?? decodeSingle(word) {
            return .transfer(transfer)
        }
        return .unsupported(word)
    }

    // MARK: - Load/store register pair

    private static func decodePair(_ word: UInt32) -> ISV0Transfer? {
        guard (word >> 27) & 0x7 == 0b101 else { return nil }
        let opc = (word >> 30) & 0x3
        let simd = (word >> 26) & 0x1 == 1
        let isLoad = (word >> 22) & 0x1 == 1
        let rt = Int(word & 0x1f)
        let rt2 = Int((word >> 10) & 0x1f)
        let rn = Int((word >> 5) & 0x1f)
        let imm7 = signExtend(UInt64((word >> 15) & 0x7f), bits: 7)

        let addressing: ISV0Transfer.Addressing
        switch (word >> 23) & 0x7 {
        case 0b001: addressing = .postIndex
        case 0b010: addressing = .offset
        case 0b011: addressing = .preIndex
        default: return nil  // non-temporal pairs and unallocated encodings
        }

        let elementBytes: Int
        let signExtendTo: Int?
        let opcode: String
        let scale: Int
        if simd {
            // opc 00 = S, 01 = D, 10 = Q; 11 is unallocated.
            switch opc {
            case 0b00: elementBytes = 4
            case 0b01: elementBytes = 8
            case 0b10: elementBytes = 16
            default: return nil
            }
            signExtendTo = nil
            opcode = isLoad ? "ldp" : "stp"
            scale = log2Bytes(elementBytes)
        } else {
            switch (opc, isLoad) {
            case (0b00, _):
                elementBytes = 4
                signExtendTo = nil
                opcode = isLoad ? "ldp" : "stp"
            case (0b10, _):
                elementBytes = 8
                signExtendTo = nil
                opcode = isLoad ? "ldp" : "stp"
            case (0b01, true):
                // LDPSW: two words, each sign-extended into an X register.
                elementBytes = 4
                signExtendTo = 64
                opcode = "ldpsw"
            default:
                return nil
            }
            scale = log2Bytes(elementBytes)
        }

        let registers: [ISV0DataRegister]
        if simd {
            registers = [.simd(index: rt), .simd(index: rt2)]
        } else {
            let width = (elementBytes == 8 || signExtendTo == 64) ? 64 : 32
            registers = [.general(index: rt, width: width), .general(index: rt2, width: width)]
            // Writeback loads whose destination is the base register are CONSTRAINED UNPREDICTABLE.
            if isLoad, addressing != .offset, rn != 31, rt == rn || rt2 == rn {
                return nil
            }
        }

        return ISV0Transfer(
            opcode: opcode, isLoad: isLoad, registers: registers, elementBytes: elementBytes,
            signExtendTo: signExtendTo, base: rn, offset: imm7 << Int64(scale), addressing: addressing)
    }

    // MARK: - Single register load/store

    private static func decodeSingle(_ word: UInt32) -> ISV0Transfer? {
        guard (word >> 27) & 0x7 == 0b111 else { return nil }
        let size = (word >> 30) & 0x3
        let simd = (word >> 26) & 0x1 == 1
        let opc = (word >> 22) & 0x3
        let rt = Int(word & 0x1f)
        let rn = Int((word >> 5) & 0x1f)

        // Work out the access: direction, element size and extension.
        let isLoad: Bool
        let elementBytes: Int
        var signExtendTo: Int?
        if simd {
            // opc bit 1 with size 00 selects Q (opc 10 store, 11 load); otherwise it is unallocated.
            if opc & 0x2 == 0x2 {
                guard size == 0 else { return nil }
                elementBytes = 16
            } else {
                elementBytes = 1 << Int(size)
            }
            isLoad = opc & 0x1 == 1
            signExtendTo = nil
        } else {
            elementBytes = 1 << Int(size)
            switch opc {
            case 0b00:
                isLoad = false
                signExtendTo = nil
            case 0b01:
                isLoad = true
                signExtendTo = nil
            case 0b10 where size != 3:
                // LDRSB, LDRSH and LDRSW into X registers.
                isLoad = true
                signExtendTo = 64
            case 0b11 where size < 2:
                // LDRSB and LDRSH into W registers.
                isLoad = true
                signExtendTo = 32
            default:
                return nil  // PRFM, LDRSW into W, and unallocated sizes
            }
        }

        let registers: [ISV0DataRegister]
        if simd {
            registers = [.simd(index: rt)]
        } else {
            let width = (elementBytes == 8 || signExtendTo == 64) ? 64 : 32
            registers = [.general(index: rt, width: width)]
        }

        let scale = log2Bytes(elementBytes)
        switch (word >> 24) & 0x3 {
        case 0b01:
            // Unsigned 12-bit offset, scaled by the access size.
            let imm12 = Int64((word >> 10) & 0xfff)
            return ISV0Transfer(
                opcode: singleOpcode(isLoad: isLoad, elementBytes: elementBytes,
                                     signExtendTo: signExtendTo, simd: simd, unscaled: false),
                isLoad: isLoad, registers: registers, elementBytes: elementBytes,
                signExtendTo: signExtendTo, base: rn, offset: imm12 << Int64(scale), addressing: .offset)

        case 0b00:
            // Bit 21 set is the register-offset form, which is not supported.
            guard (word >> 21) & 0x1 == 0 else { return nil }
            let imm9 = signExtend(UInt64((word >> 12) & 0x1ff), bits: 9)
            let addressing: ISV0Transfer.Addressing
            let unscaled: Bool
            switch (word >> 10) & 0x3 {
            case 0b00:
                addressing = .offset
                unscaled = true
            case 0b01:
                addressing = .postIndex
                unscaled = false
            case 0b11:
                addressing = .preIndex
                unscaled = false
            default:
                return nil  // unprivileged LDTR and STTR
            }
            // A writeback load into its own base register is CONSTRAINED UNPREDICTABLE.
            if isLoad, addressing != .offset, !simd, rn != 31, rt == rn {
                return nil
            }
            return ISV0Transfer(
                opcode: singleOpcode(isLoad: isLoad, elementBytes: elementBytes,
                                     signExtendTo: signExtendTo, simd: simd, unscaled: unscaled),
                isLoad: isLoad, registers: registers, elementBytes: elementBytes,
                signExtendTo: signExtendTo, base: rn, offset: imm9, addressing: addressing)

        default:
            return nil
        }
    }

    // MARK: - Helpers

    /// The mnemonic: ldr/str with b or h for the byte and halfword forms, ldrs* for the
    /// sign-extending forms, and the ldur/stur family for the unscaled offset.
    private static func singleOpcode(isLoad: Bool, elementBytes: Int, signExtendTo: Int?,
                                     simd: Bool, unscaled: Bool) -> String {
        let base = unscaled ? (isLoad ? "ldur" : "stur") : (isLoad ? "ldr" : "str")
        if simd { return base }
        if signExtendTo != nil {
            let suffix: String
            switch elementBytes {
            case 1: suffix = "b"
            case 2: suffix = "h"
            default: suffix = "w"
            }
            return (unscaled ? "ldurs" : "ldrs") + suffix
        }
        switch elementBytes {
        case 1: return base + "b"
        case 2: return base + "h"
        default: return base
        }
    }

    private static func log2Bytes(_ bytes: Int) -> Int {
        switch bytes {
        case 1: return 0
        case 2: return 1
        case 4: return 2
        case 8: return 3
        default: return 4
        }
    }

    private static func signExtend(_ value: UInt64, bits: Int) -> Int64 {
        let shift = Int64(64 - bits)
        return (Int64(bitPattern: value) << shift) >> shift
    }
}
