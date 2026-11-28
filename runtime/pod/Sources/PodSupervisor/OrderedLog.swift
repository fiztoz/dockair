import Foundation

/// Keeps complete Docker log records in arrival order. The 4-byte trailer lets
/// the gateway use the same backwards tail scan as its disk-backed journals.
final class OrderedLog: @unchecked Sendable {
    private let lock = NSLock()
    private let limit = 512 * 1024
    private var bytes = Data()
    private var start = 0
    private var discarded = 0

    func append(_ data: Data, stream: UInt8) {
        lock.withLock {
            for offset in stride(from: 0, to: data.count, by: 32 * 1024) {
                let count = min(32 * 1024, data.count - offset)
                let begin = data.startIndex + offset
                var length = UInt32(count).bigEndian
                bytes.append(contentsOf: [stream, 0, 0, 0])
                withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }
                bytes.append(contentsOf: data[begin..<(begin + count)])
                withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }
                while bytes.count - start > limit {
                    let size = bytes[(start + 4)..<(start + 8)].reduce(0) { $0 * 256 + Int($1) }
                    discarded += size
                    start += size + 12
                }
                if start >= limit {
                    bytes = Data(bytes.dropFirst(start))
                    start = 0
                }
            }
        }
    }

    var snapshot: (Data, Int) { lock.withLock { (Data(bytes.dropFirst(start)), discarded) } }
}
