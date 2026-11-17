import Darwin
import Foundation

/// Inspect only an owned private clone, never a live disk. `noload` must not hide a journal
/// requiring recovery. Non-journaled running snapshots may retain the mounted-state flag,
/// but are accepted only after the native freeze/copy/thaw RPC has completed.
func validateDiffExt4Snapshot(_ path: String, frozen: Bool) throws {
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    var bytes = [UInt8](repeating: 0, count: 1024)
    let count = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 1024) }
    guard count == bytes.count else { throw APIError(502, "truncated ext4 diff snapshot superblock") }
    try validateDiffExt4Superblock(bytes, frozen: frozen)
}

func validateDiffExt4Superblock(_ bytes: [UInt8], frozen: Bool) throws {
    guard bytes.count == 1024 else { throw APIError(502, "invalid ext4 diff superblock length") }
    func word(_ offset: Int) -> UInt16 { UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8 }
    func long(_ offset: Int) -> UInt32 { UInt32(word(offset)) | UInt32(word(offset + 2)) << 16 }
    guard word(56) == 0xEF53 else { throw APIError(502, "invalid ext4 diff snapshot magic") }
    let state = word(58)
    let journaled = long(92) & 0x4 != 0  // EXT4_FEATURE_COMPAT_HAS_JOURNAL
    let needsRecovery = long(96) & 0x4 != 0  // EXT4_FEATURE_INCOMPAT_RECOVER
    guard !needsRecovery, state & 0x2 == 0,
        state & 0x1 != 0 || (frozen && !journaled)
    else {
        throw conflict(
            "filesystem diff requires a clean ext4 snapshot without pending recovery; the target disk is unchanged")
    }
}
