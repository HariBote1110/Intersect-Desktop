import Testing

@testable import SecantCore

/// Runs the ISV=0 emulator against a fake register file and a fake bus, so the
/// instruction semantics are checked without Hypervisor.framework.
@Suite("ISV=0 instruction emulation")
struct ISV0EmulatorTests {

    private final class FakeEnvironment: ISV0Environment {
        var words: [UInt64: UInt32] = [:]
        var general: [Int: UInt64] = [:]
        var stackPointerValue: UInt64 = 0
        var simd: [Int: (low: UInt64, high: UInt64)] = [:]
        /// Translation as a closure; the default is the identity mapping.
        var translation: (UInt64) -> Result<UInt64, Stage1TranslationFault> = { .success($0) }
        /// Each device access, in order: address, width, write flag, value, register.
        var accesses: [(ipa: UInt64, width: Int, isWrite: Bool, value: UInt64, register: Int)] = []
        /// What the bus returns for a read.
        var deviceRead: (UInt64, Int) -> UInt64 = { _, _ in 0 }

        func translate(_ va: UInt64) -> Result<UInt64, Stage1TranslationFault> {
            translation(va)
        }

        func fetchWord(ipa: UInt64) -> UInt32? {
            words[ipa]
        }

        func generalRegister(_ index: Int) throws -> UInt64 {
            general[index] ?? 0
        }

        func setGeneralRegister(_ index: Int, _ value: UInt64) throws {
            general[index] = value
        }

        func stackPointer() throws -> UInt64 {
            stackPointerValue
        }

        func setStackPointer(_ value: UInt64) throws {
            stackPointerValue = value
        }

        func simdRegister(_ index: Int) throws -> (low: UInt64, high: UInt64) {
            simd[index] ?? (0, 0)
        }

        func setSIMDRegister(_ index: Int, low: UInt64, high: UInt64) throws {
            simd[index] = (low, high)
        }

        func deviceAccess(ipa: UInt64, width: Int, isWrite: Bool, value: UInt64, register: Int) throws -> UInt64 {
            accesses.append((ipa, width, isWrite, value, register))
            return isWrite ? 0 : deviceRead(ipa, width)
        }
    }

    private static let pc: UInt64 = 0x1000

    private func environment(_ word: UInt32) -> FakeEnvironment {
        let env = FakeEnvironment()
        env.words[Self.pc] = word
        return env
    }

    @Test("ldp w1, w2, [x0, #0x58] reads CTRL_CMD_SIZE and CTRL_CMD_LADDR from the TPM CRB")
    func tpmCommandSizeAndAddress() throws {
        let base: UInt64 = 0x0C00_0000
        let tpm = TPMCRBDevice(base: base, executor: { $0 })
        let env = environment(0x294b_0801)  // ldp w1, w2, [x0, #0x58]
        env.general[0] = base
        env.deviceRead = { ipa, width in
            tpm.read(offset: ipa - base, width: width)
        }
        let emulation = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: base + 0x58, environment: env)

        #expect(emulation.transfer.opcode == "ldp")
        #expect(env.general[1] == tpm.read(offset: 0x58, width: 4))
        #expect(env.general[2] == tpm.read(offset: 0x5C, width: 4))
        #expect(env.accesses.map(\.ipa) == [base + 0x58, base + 0x5C])
        #expect(env.accesses.map(\.width) == [4, 4])
        #expect(env.accesses.map(\.isWrite) == [false, false])
        #expect(env.accesses.map(\.register) == [1, 2])
        #expect(env.general[1] == 0xF80)
    }

    @Test("ldp x1, x2, [x0], #16 loads from the old base and writes the base back")
    func postIndexWritesBack() throws {
        let env = environment(0xa8c1_0801)  // ldp x1, x2, [x0], #16
        env.general[0] = 0x4000_0000
        env.deviceRead = { ipa, _ in ipa ^ 0xFF }
        _ = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: 0x4000_0000, environment: env)

        #expect(env.accesses.map(\.ipa) == [0x4000_0000, 0x4000_0008])
        #expect(env.general[1] == 0x4000_0000 ^ 0xFF)
        #expect(env.general[2] == 0x4000_0008 ^ 0xFF)
        #expect(env.general[0] == 0x4000_0010)
    }

    @Test("stp w3, w4, [x0, #8]! stores at the new base and updates it")
    func preIndexStorePairWritesBack() throws {
        let env = environment(0x2981_1003)  // stp w3, w4, [x0, #8]!
        env.general[0] = 0x4000_0000
        env.general[3] = 0x1_1111_1111
        env.general[4] = 0x2222_2222
        _ = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: 0x4000_0008, environment: env)

        #expect(env.accesses.map(\.ipa) == [0x4000_0008, 0x4000_000C])
        #expect(env.accesses.map(\.value) == [0x1111_1111, 0x2222_2222])
        #expect(env.accesses.map(\.isWrite) == [true, true])
        #expect(env.general[0] == 0x4000_0008)
    }

    @Test("ldrsh x1, [x0, #-2]! sign-extends into the whole X register and writes back")
    func signedHalfwordPreIndex() throws {
        let env = environment(0x789f_ec01)  // ldrsh x1, [x0, #-2]!
        env.general[0] = 0x4000_0010
        env.deviceRead = { _, _ in 0x8000 }
        _ = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: 0x4000_000E, environment: env)

        #expect(env.general[1] == 0xFFFF_FFFF_FFFF_8000)
        #expect(env.general[0] == 0x4000_000E)
    }

    @Test("ldrb w1 clears the upper half of X1")
    func byteLoadZeroExtendsWordDestination() throws {
        let env = environment(0x3940_0c01)  // ldrb w1, [x0, #3]
        env.general[0] = 0x4000_0000
        env.general[1] = 0xDEAD_BEEF_0000_0000
        env.deviceRead = { _, _ in 0xFFAB }
        _ = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: 0x4000_0003, environment: env)

        #expect(env.general[1] == 0xAB)
    }

    @Test("ldrsb w1 sign-extends into a 32-bit destination with the upper half cleared")
    func signedByteToWord() throws {
        let env = environment(0x38df_f001)  // ldursb w1, [x0, #-1]
        env.general[0] = 0x4000_0001
        env.deviceRead = { _, _ in 0x80 }
        _ = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: 0x4000_0000, environment: env)

        #expect(env.general[1] == 0xFFFF_FF80)
    }

    @Test("str xzr stores zero and ldr wzr performs the read but discards it")
    func zeroRegisterAsData() throws {
        let store = environment(0xf900_041f)  // str xzr, [x0, #8]
        store.general[0] = 0x4000_0000
        _ = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: 0x4000_0008, environment: store)
        #expect(store.accesses.map(\.value) == [0])

        let load = environment(0xb940_001f)  // ldr wzr, [x0]
        load.general[0] = 0x4000_0000
        load.deviceRead = { _, _ in 0x55 }
        _ = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: 0x4000_0000, environment: load)
        #expect(load.accesses.count == 1)
        #expect(load.general[31] == nil)
    }

    @Test("a base of register 31 is the stack pointer, not x31")
    func stackPointerBase() throws {
        let env = environment(0x2941_0be1)  // ldp w1, w2, [sp, #8]
        env.stackPointerValue = 0x4000_0100
        env.deviceRead = { ipa, _ in ipa }
        _ = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: 0x4000_0108, environment: env)

        #expect(env.accesses.map(\.ipa) == [0x4000_0108, 0x4000_010C])
        #expect(env.general[1] == 0x4000_0108)
    }

    @Test("stp x29, x30, [sp, #-16]! writes back the stack pointer")
    func stackPointerWriteback() throws {
        let env = environment(0xa9bf_7bfd)  // stp x29, x30, [sp, #-16]!
        env.stackPointerValue = 0x4000_0100
        env.general[29] = 0xF00D
        env.general[30] = 0xBEEF
        _ = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: 0x4000_00F0, environment: env)

        #expect(env.accesses.map(\.ipa) == [0x4000_00F0, 0x4000_00F8])
        #expect(env.accesses.map(\.value) == [0xF00D, 0xBEEF])
        #expect(env.stackPointerValue == 0x4000_00F0)
    }

    @Test("ldp q0, q1, [x0] reads four 64-bit pieces in order")
    func loadPairQuadword() throws {
        let env = environment(0xad40_0400)  // ldp q0, q1, [x0]
        env.general[0] = 0x4000_0000
        env.deviceRead = { ipa, _ in ipa &+ 0x100 }
        _ = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: 0x4000_0000, environment: env)

        #expect(env.accesses.map(\.ipa) == [0x4000_0000, 0x4000_0008, 0x4000_0010, 0x4000_0018])
        #expect(env.accesses.map(\.width) == [8, 8, 8, 8])
        #expect(env.simd[0]?.low == 0x4000_0100)
        #expect(env.simd[0]?.high == 0x4000_0108)
        #expect(env.simd[1]?.low == 0x4000_0110)
        #expect(env.simd[1]?.high == 0x4000_0118)
    }

    @Test("ldr s0, [x0, #4] writes the scalar and clears the rest of the vector register")
    func loadScalarClearsUpperVectorHalf() throws {
        let env = environment(0xbd40_0400)  // ldr s0, [x0, #4]
        env.general[0] = 0x4000_0000
        env.simd[0] = (0x1111, 0x2222)
        env.deviceRead = { _, _ in 0xFFFF_FFFF_0BAD_F00D }
        _ = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: 0x4000_0004, environment: env)

        #expect(env.simd[0]?.low == 0x0BAD_F00D)
        #expect(env.simd[0]?.high == 0)
    }

    @Test("stp d0, d1, [x0, #-16]! stores the scalar low halves")
    func storePairDoubleword() throws {
        let env = environment(0x6dbf_0400)  // stp d0, d1, [x0, #-16]!
        env.general[0] = 0x4000_0020
        env.simd[0] = (0x11, 0xAAAA)
        env.simd[1] = (0x22, 0xBBBB)
        _ = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: 0x4000_0010, environment: env)

        #expect(env.accesses.map(\.value) == [0x11, 0x22])
        #expect(env.general[0] == 0x4000_0010)
    }

    @Test("an unsupported form is reported with its word and no access is made")
    func unsupportedFormFails() {
        let env = environment(0xf862_6801)  // ldr x1, [x0, x2]
        #expect(throws: ISV0EmulationFailure.unsupported(0xf862_6801)) {
            _ = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: 0x4000_0000, environment: env)
        }
        #expect(env.accesses.isEmpty)
    }

    @Test("a failed translation of the PC is reported and nothing is accessed")
    func fetchTranslationFailure() {
        let env = environment(0x294b_0801)
        env.translation = { _ in .failure(.walkFailed(level: 2)) }
        #expect(throws: ISV0EmulationFailure.translationFailed(
            va: Self.pc, fault: .walkFailed(level: 2))) {
            _ = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: 0x4000_0000, environment: env)
        }
        #expect(env.accesses.isEmpty)
    }

    @Test("an unreadable instruction word is reported")
    func unreadableInstruction() {
        let env = FakeEnvironment()
        #expect(throws: ISV0EmulationFailure.instructionUnreadable(ipa: Self.pc)) {
            _ = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: 0x4000_0000, environment: env)
        }
    }

    @Test("when the second element cannot be translated no access happens at all")
    func allElementsTranslatedBeforeAccess() {
        let env = environment(0x294b_0801)  // ldp w1, w2, [x0, #0x58]
        env.general[0] = 0x0C00_0000
        env.translation = { va in
            va == 0x0C00_005C ? .failure(.noncanonicalAddress) : .success(va)
        }
        #expect(throws: ISV0EmulationFailure.translationFailed(
            va: 0x0C00_005C, fault: .noncanonicalAddress)) {
            _ = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: 0x0C00_0058, environment: env)
        }
        #expect(env.accesses.isEmpty)
    }

    @Test("an access whose IPA is not on the faulting page is refused")
    func faultAddressMismatch() {
        let env = environment(0x294b_0801)
        env.general[0] = 0x0C00_0000
        #expect(throws: ISV0EmulationFailure.faultAddressMismatch(
            expected: 0x0D00_0058, actual: 0x0C00_0058)) {
            _ = try ISV0Emulator.emulate(pc: Self.pc, faultAddress: 0x0D00_0058, environment: env)
        }
        #expect(env.accesses.isEmpty)
    }
}
