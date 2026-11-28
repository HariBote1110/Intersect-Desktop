/// What the emulator needs from the vCPU and the machine. The hypervisor-backed
/// implementation lives in SecantMachine; tests supply a fake one.
public protocol ISV0Environment: AnyObject {
    /// Stage-1 translation of a guest virtual address to an IPA.
    func translate(_ va: UInt64) -> Result<UInt64, Stage1TranslationFault>
    /// The 32-bit instruction word at an IPA, or nil when it cannot be read.
    func fetchWord(ipa: UInt64) -> UInt32?
    /// X0..X30 (index 0...30).
    func generalRegister(_ index: Int) throws -> UInt64
    func setGeneralRegister(_ index: Int, _ value: UInt64) throws
    /// The stack pointer that the current exception level uses (base register 31).
    func stackPointer() throws -> UInt64
    func setStackPointer(_ value: UInt64) throws
    /// The low and high 64 bits of V0..V31.
    func simdRegister(_ index: Int) throws -> (low: UInt64, high: UInt64)
    func setSIMDRegister(_ index: Int, low: UInt64, high: UInt64) throws
    /// One access of `width` bytes (1, 2, 4 or 8) through the same device dispatch an
    /// ISV=1 abort uses. Returns the value read; `value` is the data for a write.
    /// `register` is the data register's number, for the diagnostics.
    func deviceAccess(ipa: UInt64, width: Int, isWrite: Bool, value: UInt64, register: Int) throws -> UInt64
}

/// Why an ISV=0 access could not be emulated. None of these has changed machine state.
public enum ISV0EmulationFailure: Error, Equatable, Sendable {
    case instructionUnreadable(ipa: UInt64)
    case unsupported(UInt32)
    case translationFailed(va: UInt64, fault: Stage1TranslationFault)
    /// The first access does not land on the page the abort reported.
    case faultAddressMismatch(expected: UInt64, actual: UInt64)
}

/// A successfully emulated instruction.
public struct ISV0Emulation: Equatable, Sendable {
    public var transfer: ISV0Transfer
    /// The IPA of the first element, for the log.
    public var firstIPA: UInt64
}

/// Emulates the load or store that an ISV=0 data abort stopped, against an `ISV0Environment`.
///
/// Every element's address is translated before the first access, so a failure leaves the
/// machine untouched. Then the accesses run in address order, and the registers, the base
/// writeback and the program counter are updated only after the accesses succeed.
public enum ISV0Emulator {
    public static func emulate(pc: UInt64, faultAddress: UInt64,
                               environment env: ISV0Environment) throws -> ISV0Emulation {
        let pcIPA: UInt64
        switch env.translate(pc) {
        case .success(let ipa): pcIPA = ipa
        case .failure(let fault): throw ISV0EmulationFailure.translationFailed(va: pc, fault: fault)
        }
        guard let word = env.fetchWord(ipa: pcIPA) else {
            throw ISV0EmulationFailure.instructionUnreadable(ipa: pcIPA)
        }
        guard case .transfer(let transfer) = ISV0Decoder.decode(word) else {
            throw ISV0EmulationFailure.unsupported(word)
        }

        let baseValue = transfer.base == 31 ? try env.stackPointer() : try env.generalRegister(transfer.base)
        let updated = baseValue &+ UInt64(bitPattern: transfer.offset)
        let start = transfer.addressing == .postIndex ? baseValue : updated

        // An element of Q is two 8-byte pieces; every other element is one piece.
        let pieceBytes = min(transfer.elementBytes, 8)
        let piecesPerElement = transfer.elementBytes / pieceBytes

        struct Piece {
            let element: Int
            let index: Int   // piece number within the element
            let ipa: UInt64
        }
        var pieces: [Piece] = []
        for element in transfer.registers.indices {
            for index in 0..<piecesPerElement {
                let va = start &+ UInt64(element * transfer.elementBytes + index * pieceBytes)
                switch env.translate(va) {
                case .success(let ipa):
                    pieces.append(Piece(element: element, index: index, ipa: ipa))
                case .failure(let fault):
                    throw ISV0EmulationFailure.translationFailed(va: va, fault: fault)
                }
            }
        }
        let firstIPA = pieces[0].ipa
        guard firstIPA & ~0xfff == faultAddress & ~0xfff else {
            throw ISV0EmulationFailure.faultAddressMismatch(expected: faultAddress, actual: firstIPA)
        }

        let valueMask: UInt64 = pieceBytes == 8 ? UInt64.max : (UInt64(1) << (8 * UInt64(pieceBytes))) - 1
        var loaded: [[UInt64]] = Array(repeating: Array(repeating: 0, count: piecesPerElement),
                                       count: transfer.registers.count)
        for piece in pieces {
            let number = registerNumber(transfer.registers[piece.element])
            if transfer.isLoad {
                let raw = try env.deviceAccess(ipa: piece.ipa, width: pieceBytes, isWrite: false,
                                               value: 0, register: number)
                loaded[piece.element][piece.index] = raw & valueMask
            } else {
                let value = try storeValue(transfer.registers[piece.element], piece: piece.index,
                                           environment: env) & valueMask
                _ = try env.deviceAccess(ipa: piece.ipa, width: pieceBytes, isWrite: true,
                                         value: value, register: number)
            }
        }

        if transfer.isLoad {
            for (element, register) in transfer.registers.enumerated() {
                try writeLoaded(register, pieces: loaded[element], transfer: transfer, environment: env)
            }
        }

        if transfer.addressing != .offset {
            if transfer.base == 31 {
                try env.setStackPointer(updated)
            } else {
                try env.setGeneralRegister(transfer.base, updated)
            }
        }
        return ISV0Emulation(transfer: transfer, firstIPA: firstIPA)
    }

    // MARK: - Helpers

    private static func registerNumber(_ register: ISV0DataRegister) -> Int {
        switch register {
        case .general(let index, _): return index
        case .simd(let index): return index
        }
    }

    /// The data for one piece of a store. XZR stores zero.
    private static func storeValue(_ register: ISV0DataRegister, piece: Int,
                                   environment env: ISV0Environment) throws -> UInt64 {
        switch register {
        case .general(let index, _):
            return index == 31 ? 0 : try env.generalRegister(index)
        case .simd(let index):
            let value = try env.simdRegister(index)
            return piece == 0 ? value.low : value.high
        }
    }

    /// Writes one loaded element into its register. A scalar SIMD load clears the rest of the
    /// vector register; a W destination is zero-extended to X; XZR discards the value.
    private static func writeLoaded(_ register: ISV0DataRegister, pieces: [UInt64],
                                    transfer: ISV0Transfer, environment env: ISV0Environment) throws {
        switch register {
        case .general(let index, let width):
            guard index != 31 else { return }
            var value = pieces[0]
            if let target = transfer.signExtendTo {
                value = signExtended(value, fromBytes: transfer.elementBytes, toBits: target)
            }
            if width == 32 {
                value &= 0xffff_ffff
            }
            try env.setGeneralRegister(index, value)
        case .simd(let index):
            let high = pieces.count > 1 ? pieces[1] : 0
            try env.setSIMDRegister(index, low: pieces[0], high: high)
        }
    }

    private static func signExtended(_ raw: UInt64, fromBytes: Int, toBits: Int) -> UInt64 {
        let shift = UInt64(64 - 8 * fromBytes)
        let value = UInt64(bitPattern: Int64(bitPattern: raw << shift) >> Int64(shift))
        return toBits == 32 ? value & 0xffff_ffff : value
    }
}
