/// The EL1 translation controls the walker reads: SCTLR_EL1, TTBR0_EL1, TTBR1_EL1, TCR_EL1.
public struct Stage1Registers: Equatable, Sendable {
    public var sctlr: UInt64
    public var ttbr0: UInt64
    public var ttbr1: UInt64
    public var tcr: UInt64

    public init(sctlr: UInt64, ttbr0: UInt64, ttbr1: UInt64, tcr: UInt64) {
        self.sctlr = sctlr
        self.ttbr0 = ttbr0
        self.ttbr1 = ttbr1
        self.tcr = tcr
    }
}

/// Why a stage-1 walk did not produce an address.
public enum Stage1TranslationFault: Error, Equatable, Sendable {
    /// The address bits above the VA size are not the sign extension the region needs.
    case noncanonicalAddress
    /// TTBR0 or TTBR1 walks are disabled by TCR_EL1.EPD0 or EPD1.
    case walkDisabled
    /// The granule or VA size is outside what the walker supports.
    case unsupportedConfiguration
    /// A table entry could not be read from memory at this level.
    case walkFailed(level: Int)
    /// The entry at this level is not a valid table, block or page descriptor.
    case invalidDescriptor(level: Int)
}

/// Stage-1 translation for EL1 (ARM ARM, D8 "The AArch64 virtual memory system architecture").
///
/// A pure function over a closure that reads one 64-bit descriptor at an IPA, so the
/// walk can run against synthetic tables in tests. Table addresses are IPAs, which is how
/// the guest's tables are read from guest RAM. Output addresses are limited to 48 bits.
public enum Stage1Walker {
    /// Translates `va` with the MMU on or off. Returns the IPA.
    public static func translate(_ va: UInt64, registers: Stage1Registers,
                                 readDescriptor: (UInt64) -> UInt64?) -> Result<UInt64, Stage1TranslationFault> {
        // SCTLR_EL1.M clear: stage 1 is off and the IPA is the VA.
        guard registers.sctlr & 1 == 1 else { return .success(va) }

        let upper = (va >> 55) & 1 == 1
        let size: UInt64
        let granuleCode: UInt64
        let base: UInt64
        let disabled: Bool
        if upper {
            // TTBR1: T1SZ at [21:16], TG1 at [31:30] (01 = 16 KiB, 10 = 4 KiB, 11 = 64 KiB).
            size = (registers.tcr >> 16) & 0x3f
            granuleCode = (registers.tcr >> 30) & 0x3
            base = registers.ttbr1
            disabled = (registers.tcr >> 23) & 1 == 1
        } else {
            // TTBR0: T0SZ at [5:0], TG0 at [15:14] (00 = 4 KiB, 01 = 64 KiB, 10 = 16 KiB).
            size = registers.tcr & 0x3f
            granuleCode = (registers.tcr >> 14) & 0x3
            base = registers.ttbr0
            disabled = (registers.tcr >> 7) & 1 == 1
        }
        if disabled { return .failure(.walkDisabled) }

        let pageShift: UInt64
        switch (upper, granuleCode) {
        case (false, 0), (true, 2): pageShift = 12
        case (false, 2), (true, 1): pageShift = 14
        case (false, 1), (true, 3): pageShift = 16
        default: return .failure(.unsupportedConfiguration)
        }

        let vaBits = 64 - size
        guard vaBits <= 48, vaBits > pageShift else { return .failure(.unsupportedConfiguration) }

        // The bits above the VA size must all equal the region's sign: zero for TTBR0, one for TTBR1.
        let high = va >> vaBits
        let expectedHigh: UInt64 = upper ? (UInt64.max >> vaBits) : 0
        guard high == expectedHigh else { return .failure(.noncanonicalAddress) }

        let stride = pageShift - 3
        let levels = (vaBits - pageShift + stride - 1) / stride
        let startLevel = 4 - Int(levels)
        guard startLevel >= 0 else { return .failure(.unsupportedConfiguration) }

        let outputMask: UInt64 = 0x0000_FFFF_FFFF_FFFF & ~((UInt64(1) << pageShift) - 1)
        var table = base & 0x0000_FFFF_FFFF_FFFE  // drop CnP and the reserved bit 0
        var level = startLevel
        while true {
            let shift = pageShift + stride * UInt64(3 - level)
            // The start level may have fewer index bits than a full table, so cap the index
            // at the bits the VA size covers.
            let indexBits = min(stride, vaBits - shift)
            let index = (va >> shift) & ((UInt64(1) << indexBits) - 1)
            guard let descriptor = readDescriptor(table + index * 8) else {
                return .failure(.walkFailed(level: level))
            }
            guard descriptor & 1 == 1 else { return .failure(.invalidDescriptor(level: level)) }

            if level == 3 {
                guard descriptor & 2 == 2 else { return .failure(.invalidDescriptor(level: level)) }
                return .success((descriptor & outputMask) | (va & ((UInt64(1) << pageShift) - 1)))
            }
            if descriptor & 2 == 2 {
                table = descriptor & outputMask
                level += 1
                continue
            }
            // Block descriptor: not allowed at level 0.
            guard level > 0 else { return .failure(.invalidDescriptor(level: level)) }
            let blockMask = ~((UInt64(1) << shift) - 1) & 0x0000_FFFF_FFFF_FFFF
            return .success((descriptor & blockMask) | (va & ((UInt64(1) << shift) - 1)))
        }
    }
}
