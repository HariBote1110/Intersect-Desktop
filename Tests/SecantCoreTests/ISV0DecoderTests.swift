import Testing

@testable import SecantCore

// Every word below was assembled with `xcrun clang -target arm64-apple-macos -c` and read back
// with `xcrun llvm-objdump -d`; the assembly is kept next to each fixture. Do not hand-compute.
@Suite("ISV=0 instruction decoder")
struct ISV0DecoderTests {

    private func transfer(_ word: UInt32) -> ISV0Transfer? {
        if case .transfer(let value) = ISV0Decoder.decode(word) { return value }
        return nil
    }

    private func general(_ index: Int, _ width: Int) -> ISV0DataRegister {
        .general(index: index, width: width)
    }

    private func simd(_ index: Int) -> ISV0DataRegister {
        .simd(index: index)
    }

    @Test("ldp w1, w2, [x0, #0x58] (the TPM CRB CTRL_CMD_SIZE case)")
    func loadPairWord32Offset() {
        // ldp w1, w2, [x0, #0x58]
        #expect(transfer(0x294b_0801) == ISV0Transfer(
            opcode: "ldp", isLoad: true, registers: [general(1, 32), general(2, 32)],
            elementBytes: 4, signExtendTo: nil, base: 0, offset: 0x58, addressing: .offset))
    }

    @Test("ldp x1, x2, [x0], #16 is a post-index load pair")
    func loadPairPostIndex() {
        // ldp x1, x2, [x0], #16
        #expect(transfer(0xa8c1_0801) == ISV0Transfer(
            opcode: "ldp", isLoad: true, registers: [general(1, 64), general(2, 64)],
            elementBytes: 8, signExtendTo: nil, base: 0, offset: 16, addressing: .postIndex))
    }

    @Test("stp w3, w4, [x0, #8]! is a pre-index store pair")
    func storePairPreIndex() {
        // stp w3, w4, [x0, #8]!
        #expect(transfer(0x2981_1003) == ISV0Transfer(
            opcode: "stp", isLoad: false, registers: [general(3, 32), general(4, 32)],
            elementBytes: 4, signExtendTo: nil, base: 0, offset: 8, addressing: .preIndex))
    }

    @Test("ldpsw sign-extends two 32-bit words into X registers")
    func loadPairSignedWord() {
        // ldpsw x1, x2, [x0, #8]
        #expect(transfer(0x6941_0801) == ISV0Transfer(
            opcode: "ldpsw", isLoad: true, registers: [general(1, 64), general(2, 64)],
            elementBytes: 4, signExtendTo: 64, base: 0, offset: 8, addressing: .offset))
    }

    @Test("ldp w1, w2, [sp, #8] uses the stack pointer as base")
    func loadPairFromStackPointer() {
        // ldp w1, w2, [sp, #8]
        #expect(transfer(0x2941_0be1) == ISV0Transfer(
            opcode: "ldp", isLoad: true, registers: [general(1, 32), general(2, 32)],
            elementBytes: 4, signExtendTo: nil, base: 31, offset: 8, addressing: .offset))
    }

    @Test("ldp x0, x1, [x0] is a plain load pair whose destination overlaps the base")
    func loadPairDestinationIsBase() {
        // ldp x0, x1, [x0]
        #expect(transfer(0xa940_0400) == ISV0Transfer(
            opcode: "ldp", isLoad: true, registers: [general(0, 64), general(1, 64)],
            elementBytes: 8, signExtendTo: nil, base: 0, offset: 0, addressing: .offset))
    }

    @Test("ldp w1, w2, [x0, #-8]! with a negative offset")
    func loadPairNegativePreIndex() {
        // ldp w1, w2, [x0, #-8]!
        #expect(transfer(0x29ff_0801) == ISV0Transfer(
            opcode: "ldp", isLoad: true, registers: [general(1, 32), general(2, 32)],
            elementBytes: 4, signExtendTo: nil, base: 0, offset: -8, addressing: .preIndex))
    }

    @Test("ldr w1, [x0, #4]! is a pre-index 32-bit load")
    func loadPreIndex() {
        // ldr w1, [x0, #4]!
        #expect(transfer(0xb840_4c01) == ISV0Transfer(
            opcode: "ldr", isLoad: true, registers: [general(1, 32)],
            elementBytes: 4, signExtendTo: nil, base: 0, offset: 4, addressing: .preIndex))
    }

    @Test("strb w1, [x0], #1 is a post-index byte store")
    func storeBytePostIndex() {
        // strb w1, [x0], #1
        #expect(transfer(0x3800_1401) == ISV0Transfer(
            opcode: "strb", isLoad: false, registers: [general(1, 32)],
            elementBytes: 1, signExtendTo: nil, base: 0, offset: 1, addressing: .postIndex))
    }

    @Test("ldrsh x1, [x0, #-2]! sign-extends a halfword into an X register")
    func loadSignedHalfwordPreIndex() {
        // ldrsh x1, [x0, #-2]!
        #expect(transfer(0x789f_ec01) == ISV0Transfer(
            opcode: "ldrsh", isLoad: true, registers: [general(1, 64)],
            elementBytes: 2, signExtendTo: 64, base: 0, offset: -2, addressing: .preIndex))
    }

    @Test("ldrsb w1 sign-extends into a W register")
    func loadSignedByteToWord() {
        // ldursb w1, [x0, #-1]
        #expect(transfer(0x38df_f001) == ISV0Transfer(
            opcode: "ldursb", isLoad: true, registers: [general(1, 32)],
            elementBytes: 1, signExtendTo: 32, base: 0, offset: -1, addressing: .offset))
    }

    @Test("ldrsw x1, [x0, #4] sign-extends a word")
    func loadSignedWord() {
        // ldrsw x1, [x0, #4]
        #expect(transfer(0xb980_0401) == ISV0Transfer(
            opcode: "ldrsw", isLoad: true, registers: [general(1, 64)],
            elementBytes: 4, signExtendTo: 64, base: 0, offset: 4, addressing: .offset))
    }

    @Test("ldrb w1, [x0, #3] is an unsigned byte load")
    func loadByte() {
        // ldrb w1, [x0, #3]
        #expect(transfer(0x3940_0c01) == ISV0Transfer(
            opcode: "ldrb", isLoad: true, registers: [general(1, 32)],
            elementBytes: 1, signExtendTo: nil, base: 0, offset: 3, addressing: .offset))
    }

    @Test("ldrh w2, [x0, #6] is an unsigned halfword load")
    func loadHalfword() {
        // ldrh w2, [x0, #6]
        #expect(transfer(0x7940_0c02) == ISV0Transfer(
            opcode: "ldrh", isLoad: true, registers: [general(2, 32)],
            elementBytes: 2, signExtendTo: nil, base: 0, offset: 6, addressing: .offset))
    }

    @Test("ldur w1, [x0, #-4] is the unscaled form")
    func loadUnscaled() {
        // ldur w1, [x0, #-4]
        #expect(transfer(0xb85f_c001) == ISV0Transfer(
            opcode: "ldur", isLoad: true, registers: [general(1, 32)],
            elementBytes: 4, signExtendTo: nil, base: 0, offset: -4, addressing: .offset))
    }

    @Test("str x1, [x0, #8] is a 64-bit store")
    func storeDoubleword() {
        // str x1, [x0, #8]
        #expect(transfer(0xf900_0401) == ISV0Transfer(
            opcode: "str", isLoad: false, registers: [general(1, 64)],
            elementBytes: 8, signExtendTo: nil, base: 0, offset: 8, addressing: .offset))
    }

    @Test("ldr x1, [x0, #8]! is a 64-bit pre-index load")
    func loadDoublewordPreIndex() {
        // ldr x1, [x0, #8]!
        #expect(transfer(0xf840_8c01) == ISV0Transfer(
            opcode: "ldr", isLoad: true, registers: [general(1, 64)],
            elementBytes: 8, signExtendTo: nil, base: 0, offset: 8, addressing: .preIndex))
    }

    @Test("ldr x3, [sp, #0x20] uses the stack pointer")
    func loadFromStackPointer() {
        // ldr x3, [sp, #0x20]
        #expect(transfer(0xf940_13e3) == ISV0Transfer(
            opcode: "ldr", isLoad: true, registers: [general(3, 64)],
            elementBytes: 8, signExtendTo: nil, base: 31, offset: 0x20, addressing: .offset))
    }

    @Test("stp x29, x30, [sp, #-16]! saves the frame pointer and link register")
    func storePairFrameRecord() {
        // stp x29, x30, [sp, #-16]!
        #expect(transfer(0xa9bf_7bfd) == ISV0Transfer(
            opcode: "stp", isLoad: false, registers: [general(29, 64), general(30, 64)],
            elementBytes: 8, signExtendTo: nil, base: 31, offset: -16, addressing: .preIndex))
    }

    @Test("ldr wzr, [x0] keeps register 31 as the zero register, not the stack pointer")
    func loadIntoZeroRegister() {
        // ldr wzr, [x0]
        #expect(transfer(0xb940_001f) == ISV0Transfer(
            opcode: "ldr", isLoad: true, registers: [general(31, 32)],
            elementBytes: 4, signExtendTo: nil, base: 0, offset: 0, addressing: .offset))
    }

    @Test("str xzr, [x0, #8] stores the zero register")
    func storeZeroRegister() {
        // str xzr, [x0, #8]
        #expect(transfer(0xf900_041f) == ISV0Transfer(
            opcode: "str", isLoad: false, registers: [general(31, 64)],
            elementBytes: 8, signExtendTo: nil, base: 0, offset: 8, addressing: .offset))
    }

    @Test("ldr q0, [x0, #16] is a 128-bit SIMD load")
    func loadQuadword() {
        // ldr q0, [x0, #16]
        #expect(transfer(0x3dc0_0400) == ISV0Transfer(
            opcode: "ldr", isLoad: true, registers: [simd(0)],
            elementBytes: 16, signExtendTo: nil, base: 0, offset: 16, addressing: .offset))
    }

    @Test("ldr q2, [x0], #16 is a 128-bit post-index SIMD load")
    func loadQuadwordPostIndex() {
        // ldr q2, [x0], #16
        #expect(transfer(0x3cc1_0402) == ISV0Transfer(
            opcode: "ldr", isLoad: true, registers: [simd(2)],
            elementBytes: 16, signExtendTo: nil, base: 0, offset: 16, addressing: .postIndex))
    }

    @Test("ldr s0, [x0, #0xc] and ldr b0, [x0] are scalar SIMD loads")
    func loadScalarSIMD() {
        // ldr s0, [x0, #0xc]
        #expect(transfer(0xbd40_0c00) == ISV0Transfer(
            opcode: "ldr", isLoad: true, registers: [simd(0)],
            elementBytes: 4, signExtendTo: nil, base: 0, offset: 12, addressing: .offset))
        // ldr b0, [x0]
        #expect(transfer(0x3d40_0000) == ISV0Transfer(
            opcode: "ldr", isLoad: true, registers: [simd(0)],
            elementBytes: 1, signExtendTo: nil, base: 0, offset: 0, addressing: .offset))
    }

    @Test("str h1, [x0], #2 is a post-index halfword SIMD store")
    func storeScalarHalfwordPostIndex() {
        // str h1, [x0], #2
        #expect(transfer(0x7c00_2401) == ISV0Transfer(
            opcode: "str", isLoad: false, registers: [simd(1)],
            elementBytes: 2, signExtendTo: nil, base: 0, offset: 2, addressing: .postIndex))
    }

    @Test("ldp q0, q1, [x0] is a pair of 128-bit SIMD loads")
    func loadPairQuadword() {
        // ldp q0, q1, [x0]
        #expect(transfer(0xad40_0400) == ISV0Transfer(
            opcode: "ldp", isLoad: true, registers: [simd(0), simd(1)],
            elementBytes: 16, signExtendTo: nil, base: 0, offset: 0, addressing: .offset))
    }

    @Test("stp d0, d1, [x0, #-16]! is a pre-index pair of 64-bit SIMD stores")
    func storePairDoubleword() {
        // stp d0, d1, [x0, #-16]!
        #expect(transfer(0x6dbf_0400) == ISV0Transfer(
            opcode: "stp", isLoad: false, registers: [simd(0), simd(1)],
            elementBytes: 8, signExtendTo: nil, base: 0, offset: -16, addressing: .preIndex))
    }

    @Test("ldp q0, q1, [sp, #-32]! is a pre-index SIMD pair from the stack pointer")
    func loadPairQuadwordPreIndexFromStack() {
        // ldp q0, q1, [sp, #-0x20]!
        #expect(transfer(0xadff_07e0) == ISV0Transfer(
            opcode: "ldp", isLoad: true, registers: [simd(0), simd(1)],
            elementBytes: 16, signExtendTo: nil, base: 31, offset: -32, addressing: .preIndex))
    }

    @Test("ldr d0, [x0, #8]! is a 64-bit scalar SIMD pre-index load")
    func loadScalarDoublewordPreIndex() {
        // ldr d0, [x0, #0x8]!
        #expect(transfer(0xfc40_8c00) == ISV0Transfer(
            opcode: "ldr", isLoad: true, registers: [simd(0)],
            elementBytes: 8, signExtendTo: nil, base: 0, offset: 8, addressing: .preIndex))
    }

    @Test("forms outside the supported set are reported as unsupported with their word")
    func unsupportedForms() {
        // ldr x1, [x0, x2]  (register offset)
        #expect(ISV0Decoder.decode(0xf862_6801) == .unsupported(0xf862_6801))
        // nop
        #expect(ISV0Decoder.decode(0xd503_201f) == .unsupported(0xd503_201f))
        // ldnp w1, w2, [x0]  (non-temporal pair, no-allocate hint)
        #expect(ISV0Decoder.decode(0x2840_0801) == .unsupported(0x2840_0801))
        // ldr x1, 0xc  (literal)
        #expect(ISV0Decoder.decode(0x5800_0001) == .unsupported(0x5800_0001))
    }
}
