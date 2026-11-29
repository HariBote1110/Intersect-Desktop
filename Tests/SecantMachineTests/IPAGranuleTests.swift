import Foundation
import Hypervisor
import Testing

@testable import SecantCore
@testable import SecantMachine

@Suite("IPA granule")
struct IPAGranuleTests {
    @Test("In 3D mode the granule is set to 4 KiB and the blob map granule is 4 KiB")
    func threeDSetsFourKiB() {
        var requested: [hv_ipa_granule_t] = []
        var lines: [String] = []
        let granule = chooseBlobMapGranule(
            threeD: true,
            setGranule: { requested.append($0); return HV_SUCCESS },
            log: { lines.append($0) })

        #expect(granule == BlobMapGranule.fourKiB)
        #expect(requested.count == 1)
        #expect(requested.first == HV_IPA_GRANULE_4KB)
        #expect(lines.count == 1)
        #expect(lines.first?.contains("4 KiB") == true)
    }

    @Test("If setting the 4 KiB granule fails, the blob map granule falls back to 16 KiB and the failure is logged")
    func failedSetFallsBack() {
        var lines: [String] = []
        let granule = chooseBlobMapGranule(
            threeD: true,
            setGranule: { _ in HV_ERROR },
            log: { lines.append($0) })

        #expect(granule == BlobMapGranule.sixteenKiB)
        #expect(lines.count == 1)
        #expect(lines.first?.contains("16 KiB") == true)
        #expect(lines.first?.contains("fail") == true)
    }

    @Test("Without the granule API (macOS before 26) the blob map granule is 16 KiB and the failure is logged")
    func unavailableFallsBack() {
        var lines: [String] = []
        let granule = chooseBlobMapGranule(threeD: true, setGranule: nil, log: { lines.append($0) })

        #expect(granule == BlobMapGranule.sixteenKiB)
        #expect(lines.count == 1)
        #expect(lines.first?.contains("16 KiB") == true)
    }

    @Test("Outside 3D mode the granule is left alone: no call, no log, 16 KiB")
    func twoDLeavesGranuleAlone() {
        var requested: [hv_ipa_granule_t] = []
        var lines: [String] = []
        let granule = chooseBlobMapGranule(
            threeD: false,
            setGranule: { requested.append($0); return HV_SUCCESS },
            log: { lines.append($0) })

        #expect(granule == BlobMapGranule.sixteenKiB)
        #expect(requested.isEmpty)
        #expect(lines.isEmpty)
    }
}
