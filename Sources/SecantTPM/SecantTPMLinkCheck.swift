import SecantTPMCore

// Temporary: proves that the xcframework links. Replaced by TPMEngine.
public func secantTPMNVImageSize() -> Int {
    Int(secant_tpm_nv_size())
}
