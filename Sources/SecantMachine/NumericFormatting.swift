import Foundation

package func hex(_ value: UInt64) -> String {
    String(format: "0x%llx", value)
}

package func hex32(_ value: UInt32) -> String {
    String(format: "0x%08x", value)
}

package func alignUp(_ value: UInt64, _ alignment: UInt64) -> UInt64 {
    precondition(alignment != 0)
    return (value &+ (alignment &- 1)) & ~(alignment &- 1)
}
