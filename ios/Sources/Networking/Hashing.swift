import Foundation
import CryptoKit

/// Streaming SHA-256 so multi-gigabyte inputs/outputs never enter memory whole.
struct SHA256Accumulator {
    private var hasher = SHA256()

    mutating func update(_ data: Data) {
        hasher.update(data: data)
    }

    mutating func update(fileAt path: URL) throws -> Int64 {
        let handle = try FileHandle(forReadingFrom: path)
        defer { try? handle.close() }
        var total: Int64 = 0
        while autoreleasepool(invoking: {
            guard let block = try? handle.read(upToCount: 4 * 1024 * 1024), !block.isEmpty else {
                return false
            }
            hasher.update(data: block)
            total += Int64(block.count)
            return true
        }) {}
        return total
    }

    func finalize() -> String {
        hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func hex(ofFileAt path: URL) throws -> (sha256: String, size: Int64) {
        var accumulator = SHA256Accumulator()
        let size = try accumulator.update(fileAt: path)
        return (accumulator.finalize(), size)
    }

    static func hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
