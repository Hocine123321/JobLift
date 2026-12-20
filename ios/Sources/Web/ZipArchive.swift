import Foundation
import Compression

enum ZipArchiveError: Error, Equatable {
    case invalid(String)
    case unsafePath(String)
    case symlink(String)
    case tooManyEntries(Int)
    case tooLarge(UInt64)
    case unsupported(String)
    case crcMismatch(String)

    var jobFailure: JobFailure {
        switch self {
        case .invalid(let message):
            return JobFailure(code: "ZIP_INVALID", message: message, retryable: false)
        case .unsafePath(let message):
            return JobFailure(code: "ZIP_UNSAFE_PATH", message: message, retryable: false)
        case .symlink(let message):
            return JobFailure(code: "ZIP_SYMLINK", message: message, retryable: false)
        case .tooManyEntries(let count):
            return JobFailure(
                code: "ZIP_TOO_MANY_ENTRIES",
                message: "The ZIP archive has \(count) entries; at most \(ZipArchive.maxEntries) are supported.",
                retryable: false
            )
        case .tooLarge(let bytes):
            return JobFailure(
                code: "ZIP_TOO_LARGE",
                message: "The ZIP archive unpacks to more than \(ZipArchive.maxUnpackedBytes / (1024 * 1024)) MiB (\(bytes) bytes).",
                retryable: false
            )
        case .unsupported(let message):
            return JobFailure(code: "ZIP_UNSUPPORTED", message: message, retryable: false)
        case .crcMismatch(let message):
            return JobFailure(code: "ZIP_CRC_MISMATCH", message: message, retryable: false)
        }
    }
}

enum ZipArchive {
    static let maxEntries = 20_000
    static let maxUnpackedBytes: UInt64 = 512 * 1024 * 1024
    static let maxNameLength = 4096

    /// Same rules the PC applies: relative paths with plain components only.
    static func validateEntryName(_ name: String) throws {
        guard !name.isEmpty else {
            throw ZipArchiveError.unsafePath("A ZIP entry has an empty name.")
        }
        guard name.count <= maxNameLength else {
            throw ZipArchiveError.invalid("A ZIP entry name is too long.")
        }
        guard !name.contains("\0") else {
            throw ZipArchiveError.unsafePath("ZIP entry \(name) contains a NUL byte.")
        }
        guard !name.contains("\\") else {
            throw ZipArchiveError.unsafePath("ZIP entry \(name) contains a backslash.")
        }
        guard !name.hasPrefix("/") else {
            throw ZipArchiveError.unsafePath("ZIP entry \(name) is an absolute path.")
        }
        let characters = Array(name)
        if characters.count >= 2, characters[1] == ":" {
            throw ZipArchiveError.unsafePath("ZIP entry \(name) has a drive prefix.")
        }
        let trimmed = name.hasSuffix("/") ? String(name.dropLast()) : name
        guard !trimmed.isEmpty else {
            throw ZipArchiveError.unsafePath("ZIP entry \(name) has an unsafe path.")
        }
        for part in trimmed.split(separator: "/", omittingEmptySubsequences: false) {
            if part.isEmpty || part == "." || part == ".." {
                throw ZipArchiveError.unsafePath("ZIP entry \(name) has an unsafe path component.")
            }
        }
    }
}

enum CRC32 {
    private static let table: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for index in 0..<256 {
            var value = UInt32(index)
            for _ in 0..<8 {
                value = (value & 1) == 1 ? 0xEDB88320 ^ (value >> 1) : value >> 1
            }
            table[index] = value
        }
        return table
    }()

    static func checksum(_ data: Data, seed: UInt32 = 0) -> UInt32 {
        var crc = seed ^ 0xFFFFFFFF
        data.withUnsafeBytes { raw in
            for byte in raw.bindMemory(to: UInt8.self) {
                crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFFFFFF
    }
}

struct ZipEntry {
    let name: String
    let data: Data
}

/// Builds a plain (stored) ZIP archive. Used for the screenshots a person
/// captures in the live viewer.
enum ZipWriter {
    static func write(entries: [ZipEntry], to destination: URL) throws {
        guard entries.count <= ZipArchive.maxEntries else {
            throw ZipArchiveError.tooManyEntries(entries.count)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        guard fm.createFile(atPath: destination.path, contents: nil) else {
            throw ZipArchiveError.invalid("Could not create the ZIP output file.")
        }
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        let (dosTime, dosDate) = dosDateTime(Date())
        var offset: UInt64 = 0
        var central = Data()
        for entry in entries {
            try ZipArchive.validateEntryName(entry.name)
            let nameData = Data(entry.name.utf8)
            guard nameData.count <= Int(UInt16.max) else {
                throw ZipArchiveError.invalid("ZIP entry name is too long.")
            }
            let data = entry.data
            guard data.count <= Int(UInt32.max) else {
                throw ZipArchiveError.tooLarge(UInt64(data.count))
            }
            let crc = CRC32.checksum(data)
            let size = UInt32(data.count)
            var local = Data()
            local.appendLE(UInt32(0x04034b50))
            local.appendLE(UInt16(20))
            local.appendLE(UInt16(0x0800))
            local.appendLE(UInt16(0))
            local.appendLE(dosTime)
            local.appendLE(dosDate)
            local.appendLE(crc)
            local.appendLE(size)
            local.appendLE(size)
            local.appendLE(UInt16(nameData.count))
            local.appendLE(UInt16(0))
            local.append(nameData)
            try handle.write(contentsOf: local)
            try handle.write(contentsOf: data)

            var record = Data()
            record.appendLE(UInt32(0x02014b50))
            record.appendLE(UInt16(0x0314))
            record.appendLE(UInt16(20))
            record.appendLE(UInt16(0x0800))
            record.appendLE(UInt16(0))
            record.appendLE(dosTime)
            record.appendLE(dosDate)
            record.appendLE(crc)
            record.appendLE(size)
            record.appendLE(size)
            record.appendLE(UInt16(nameData.count))
            record.appendLE(UInt16(0))
            record.appendLE(UInt16(0))
            record.appendLE(UInt16(0))
            record.appendLE(UInt16(0))
            record.appendLE(UInt32(0o100644) << 16)
            record.appendLE(UInt32(offset))
            record.append(nameData)
            central.append(record)
            offset += UInt64(local.count) + UInt64(data.count)
        }
        let centralOffset = offset
        try handle.write(contentsOf: central)
        var eocd = Data()
        eocd.appendLE(UInt32(0x06054b50))
        eocd.appendLE(UInt16(0))
        eocd.appendLE(UInt16(0))
        eocd.appendLE(UInt16(entries.count))
        eocd.appendLE(UInt16(entries.count))
        eocd.appendLE(UInt32(central.count))
        eocd.appendLE(UInt32(centralOffset))
        eocd.appendLE(UInt16(0))
        try handle.write(contentsOf: eocd)
        try handle.synchronize()
    }

    private static func dosDateTime(_ date: Date) -> (time: UInt16, date: UInt16) {
        let parts = Calendar(identifier: .gregorian).dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: date
        )
        let year = max(1980, min(2107, parts.year ?? 2020))
        let month = max(1, min(12, parts.month ?? 1))
        let day = max(1, min(31, parts.day ?? 1))
        let hour = max(0, min(23, parts.hour ?? 0))
        let minute = max(0, min(59, parts.minute ?? 0))
        let second = max(0, min(59, parts.second ?? 0)) / 2
        let time = UInt16((hour << 11) | (minute << 5) | second)
        let dayWord = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (time, dayWord)
    }
}

/// Extracts a site ZIP into a directory. Only plain relative paths are
/// accepted; absolute paths, `..`, backslashes, symlinks, encrypted entries and
/// ZIP64 archives are rejected before anything is written outside the folder.
enum ZipExtractor {
    private struct Entry {
        let name: String
        let method: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let isDirectory: Bool
    }

    static func extract(zipURL: URL, to destination: URL) throws -> [String] {
        let fm = FileManager.default
        let handle = try FileHandle(forReadingFrom: zipURL)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        let entries = try readCentralDirectory(handle: handle, fileSize: fileSize)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let root = destination.standardizedFileURL
        for entry in entries {
            let target = root.appendingPathComponent(entry.name)
            let standardized = target.standardizedFileURL.path
            guard standardized.hasPrefix(root.path + "/") else {
                throw ZipArchiveError.unsafePath("ZIP entry \(entry.name) escapes the site directory.")
            }
            if entry.isDirectory {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: target.path) {
                try? fm.removeItem(at: target)
            }
            guard fm.createFile(atPath: target.path, contents: nil) else {
                throw ZipArchiveError.invalid("Could not create \(entry.name) in the site directory.")
            }
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }

            try handle.seek(toOffset: entry.localHeaderOffset)
            let localHeader = try readExactly(handle, count: 30)
            guard localHeader.readUInt32(at: 0) == 0x04034b50 else {
                throw ZipArchiveError.invalid("ZIP entry \(entry.name) has an invalid local header.")
            }
            let nameLength = UInt64(localHeader.readUInt16(at: 26))
            let extraLength = UInt64(localHeader.readUInt16(at: 28))
            let dataStart = entry.localHeaderOffset + 30 + nameLength + extraLength
            guard dataStart <= fileSize, entry.compressedSize <= fileSize - dataStart else {
                throw ZipArchiveError.invalid("ZIP entry \(entry.name) is truncated.")
            }
            try handle.seek(toOffset: dataStart)

            let crc: UInt32
            let written: UInt64
            switch entry.method {
            case 0:
                guard entry.compressedSize == entry.uncompressedSize else {
                    throw ZipArchiveError.invalid("Stored ZIP entry \(entry.name) has mismatched sizes.")
                }
                (crc, written) = try copyStored(
                    handle: handle,
                    to: output,
                    count: entry.compressedSize
                )
            case 8:
                (crc, written) = try inflate(
                    handle: handle,
                    to: output,
                    compressedSize: entry.compressedSize,
                    expectedSize: entry.uncompressedSize
                )
            default:
                throw ZipArchiveError.unsupported("ZIP compression method \(entry.method) is not supported.")
            }
            try output.synchronize()
            guard written == entry.uncompressedSize else {
                throw ZipArchiveError.invalid(
                    "ZIP entry \(entry.name) unpacked to \(written) bytes instead of \(entry.uncompressedSize)."
                )
            }
            guard crc == entry.crc32 else {
                throw ZipArchiveError.crcMismatch("ZIP entry \(entry.name) failed its CRC check.")
            }
        }
        return entries.filter { !$0.isDirectory }.map(\.name)
    }

    private static func readCentralDirectory(handle: FileHandle, fileSize: UInt64) throws -> [Entry] {
        guard fileSize >= 22 else {
            throw ZipArchiveError.invalid("The ZIP archive is too small.")
        }
        let tailSize = Int(min(fileSize, 66_000))
        try handle.seek(toOffset: fileSize - UInt64(tailSize))
        let tail = try readExactly(handle, count: tailSize)
        guard let eocdIndex = findEOCD(in: tail) else {
            throw ZipArchiveError.invalid("The ZIP archive has no end-of-central-directory record.")
        }
        let eocd = tail.subdata(in: eocdIndex..<tail.count)
        guard eocd.count >= 22 else {
            throw ZipArchiveError.invalid("The ZIP archive is truncated.")
        }
        let diskNumber = eocd.readUInt16(at: 4)
        let centralDisk = eocd.readUInt16(at: 6)
        let entriesOnDisk = eocd.readUInt16(at: 8)
        let totalEntries = eocd.readUInt16(at: 10)
        let centralSize = UInt64(eocd.readUInt32(at: 12))
        let centralOffset = UInt64(eocd.readUInt32(at: 16))
        guard diskNumber == 0, centralDisk == 0, entriesOnDisk == totalEntries else {
            throw ZipArchiveError.unsupported("Multi-disk ZIP archives are not supported.")
        }
        if totalEntries == 0xFFFF || centralSize == 0xFFFFFFFF || centralOffset == 0xFFFFFFFF {
            throw ZipArchiveError.unsupported("ZIP64 archives are not supported.")
        }
        guard Int(totalEntries) <= ZipArchive.maxEntries else {
            throw ZipArchiveError.tooManyEntries(Int(totalEntries))
        }
        guard centralOffset <= fileSize,
              centralSize <= fileSize - centralOffset,
              centralSize <= 64 * 1024 * 1024 else {
            throw ZipArchiveError.invalid("The ZIP central directory is out of range.")
        }
        try handle.seek(toOffset: centralOffset)
        let central = try readExactly(handle, count: Int(centralSize))
        var entries: [Entry] = []
        var cursor = 0
        var totalUnpacked: UInt64 = 0
        for _ in 0..<Int(totalEntries) {
            guard cursor + 46 <= central.count else {
                throw ZipArchiveError.invalid("The ZIP central directory is truncated.")
            }
            guard central.readUInt32(at: cursor) == 0x02014b50 else {
                throw ZipArchiveError.invalid("The ZIP central directory has a bad entry signature.")
            }
            let flags = central.readUInt16(at: cursor + 8)
            let method = central.readUInt16(at: cursor + 10)
            let crc = central.readUInt32(at: cursor + 16)
            let compressedSize = UInt64(central.readUInt32(at: cursor + 20))
            let uncompressedSize = UInt64(central.readUInt32(at: cursor + 24))
            let nameLength = Int(central.readUInt16(at: cursor + 28))
            let extraLength = Int(central.readUInt16(at: cursor + 30))
            let commentLength = Int(central.readUInt16(at: cursor + 32))
            let externalAttributes = central.readUInt32(at: cursor + 38)
            let localOffset = UInt64(central.readUInt32(at: cursor + 42))
            let recordLength = 46 + nameLength + extraLength + commentLength
            guard cursor + recordLength <= central.count else {
                throw ZipArchiveError.invalid("The ZIP central directory is truncated.")
            }
            let nameData = central.subdata(in: (cursor + 46)..<(cursor + 46 + nameLength))
            guard let name = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1) else {
                throw ZipArchiveError.invalid("A ZIP entry name is not valid text.")
            }
            cursor += recordLength
            if flags & 0x1 != 0 {
                throw ZipArchiveError.unsupported("Encrypted ZIP entries are not supported.")
            }
            if compressedSize == 0xFFFFFFFF || uncompressedSize == 0xFFFFFFFF || localOffset == 0xFFFFFFFF {
                throw ZipArchiveError.unsupported("ZIP64 entries are not supported.")
            }
            if method != 0 && method != 8 {
                throw ZipArchiveError.unsupported("ZIP compression method \(method) is not supported.")
            }
            let mode = (externalAttributes >> 16) & 0xFFFF
            if mode & 0xF000 == 0xA000 {
                throw ZipArchiveError.symlink("ZIP entry \(name) is a symbolic link.")
            }
            try ZipArchive.validateEntryName(name)
            totalUnpacked += uncompressedSize
            guard totalUnpacked <= ZipArchive.maxUnpackedBytes else {
                throw ZipArchiveError.tooLarge(totalUnpacked)
            }
            guard localOffset < fileSize else {
                throw ZipArchiveError.invalid("ZIP entry \(name) points outside the archive.")
            }
            entries.append(Entry(
                name: name,
                method: method,
                crc32: crc,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                localHeaderOffset: localOffset,
                isDirectory: name.hasSuffix("/")
            ))
        }
        return entries
    }

    private static func findEOCD(in data: Data) -> Int? {
        guard data.count >= 22 else { return nil }
        var index = data.count - 22
        let minimum = max(0, data.count - 22 - 0xFFFF)
        while index >= minimum {
            if data.readUInt32(at: index) == 0x06054b50 {
                return index
            }
            index -= 1
        }
        return nil
    }

    private static func readExactly(_ handle: FileHandle, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        guard let data = try handle.read(upToCount: count), data.count == count else {
            throw ZipArchiveError.invalid("The ZIP archive is truncated.")
        }
        return data
    }

    private static func copyStored(
        handle: FileHandle,
        to output: FileHandle,
        count: UInt64
    ) throws -> (UInt32, UInt64) {
        let chunkSize = 256 * 1024
        var remaining = count
        var crc: UInt32 = 0
        var written: UInt64 = 0
        while remaining > 0 {
            let want = Int(min(UInt64(chunkSize), remaining))
            guard let chunk = try handle.read(upToCount: want), chunk.count == want else {
                throw ZipArchiveError.invalid("A stored ZIP entry ends early.")
            }
            try output.write(contentsOf: chunk)
            crc = CRC32.checksum(chunk, seed: crc)
            written += UInt64(chunk.count)
            remaining -= UInt64(chunk.count)
        }
        return (crc, written)
    }

    private static func inflate(
        handle: FileHandle,
        to output: FileHandle,
        compressedSize: UInt64,
        expectedSize: UInt64
    ) throws -> (UInt32, UInt64) {
        let inputChunk = 64 * 1024
        let outputChunk = 256 * 1024
        let inputBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: inputChunk)
        let outputBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: outputChunk)
        defer {
            inputBuffer.deallocate()
            outputBuffer.deallocate()
        }
        let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummy.deallocate() }
        var stream = compression_stream(
            dst_ptr: dummy,
            dst_size: 0,
            src_ptr: UnsafePointer(dummy),
            src_size: 0,
            state: nil
        )
        let initialized = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
        guard initialized == COMPRESSION_STATUS_OK else {
            throw ZipArchiveError.unsupported("Could not start the ZIP decompressor.")
        }
        defer { compression_stream_destroy(&stream) }

        var remaining = compressedSize
        var inputDone = remaining == 0
        var crc: UInt32 = 0
        var written: UInt64 = 0
        var emptyFinalizes = 0
        while true {
            if stream.src_size == 0 && !inputDone {
                let want = Int(min(UInt64(inputChunk), remaining))
                guard let chunk = try handle.read(upToCount: want), chunk.count == want else {
                    throw ZipArchiveError.invalid("A ZIP entry's compressed data ends early.")
                }
                remaining -= UInt64(want)
                chunk.copyBytes(to: inputBuffer, count: want)
                stream.src_ptr = UnsafePointer(inputBuffer)
                stream.src_size = want
                if remaining == 0 {
                    inputDone = true
                }
            }
            stream.dst_ptr = outputBuffer
            stream.dst_size = outputChunk
            let flush = inputDone && stream.src_size == 0
                ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
                : 0
            let status = compression_stream_process(&stream, flush)
            let produced = outputChunk - stream.dst_size
            if produced > 0 {
                let chunk = Data(bytes: outputBuffer, count: produced)
                try output.write(contentsOf: chunk)
                crc = CRC32.checksum(chunk, seed: crc)
                written += UInt64(produced)
                if written > expectedSize {
                    throw ZipArchiveError.invalid("A ZIP entry inflates beyond its declared size.")
                }
            }
            if status == COMPRESSION_STATUS_END {
                break
            }
            if status != COMPRESSION_STATUS_OK {
                throw ZipArchiveError.invalid("Could not decompress a ZIP entry.")
            }
            if inputDone && stream.src_size == 0 && produced == 0 {
                emptyFinalizes += 1
                if emptyFinalizes >= 2 {
                    break
                }
            } else {
                emptyFinalizes = 0
            }
        }
        return (crc, written)
    }
}

private extension Data {
    func readUInt16(at offset: Int) -> UInt16 {
        let base = startIndex + offset
        return UInt16(self[base]) | (UInt16(self[base + 1]) << 8)
    }

    func readUInt32(at offset: Int) -> UInt32 {
        let base = startIndex + offset
        return UInt32(self[base])
            | (UInt32(self[base + 1]) << 8)
            | (UInt32(self[base + 2]) << 16)
            | (UInt32(self[base + 3]) << 24)
    }

    mutating func appendLE(_ value: UInt16) {
        append(UInt8(truncatingIfNeeded: value))
        append(UInt8(truncatingIfNeeded: value >> 8))
    }

    mutating func appendLE(_ value: UInt32) {
        append(UInt8(truncatingIfNeeded: value))
        append(UInt8(truncatingIfNeeded: value >> 8))
        append(UInt8(truncatingIfNeeded: value >> 16))
        append(UInt8(truncatingIfNeeded: value >> 24))
    }
}
