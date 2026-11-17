import Foundation
import Testing

@testable import DockAirCore

@Test func containerDiffExt4RejectsUnrecoveredOrErroredSnapshotsRatherThanSuppressingJournalReplay() throws {
    var bytes = [UInt8](repeating: 0, count: 1024)
    bytes[56] = 0x53
    bytes[57] = 0xEF
    bytes[58] = 1
    try validateDiffExt4Superblock(bytes, frozen: false)
    bytes[92] = 4
    try validateDiffExt4Superblock(bytes, frozen: false)
    bytes[96] = 4
    for frozen in [false, true] {
        #expect(throws: APIError.self) { try validateDiffExt4Superblock(bytes, frozen: frozen) }
    }
    bytes[96] = 0
    bytes[58] = 3
    #expect(throws: APIError.self) { try validateDiffExt4Superblock(bytes, frozen: true) }
    bytes[58] = 0
    #expect(throws: APIError.self) { try validateDiffExt4Superblock(bytes, frozen: true) }
    bytes[92] = 0
    #expect(throws: APIError.self) { try validateDiffExt4Superblock(bytes, frozen: false) }
    try validateDiffExt4Superblock(bytes, frozen: true)
    bytes[56] = 0
    #expect(throws: APIError.self) { try validateDiffExt4Superblock(bytes, frozen: true) }
    #expect(throws: APIError.self) { try validateDiffExt4Superblock([], frozen: true) }
}
