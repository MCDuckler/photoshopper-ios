import Foundation
import CryptoKit

/// The server's import fingerprint (photo-edit `importer.fingerprint_parts`): sha256 of
/// "p3kfp1" + the size as u64 little-endian + the first and last 256 KiB (the whole file
/// when it is 512 KiB or smaller), first 32 hex digits. Must match byte for byte, or the
/// server can't tell what is already in the library.
enum ImportFingerprint {
    static let chunk: Int64 = 256 * 1024
    static let magic = Data("p3kfp1".utf8)

    static func make(size: Int64, head: Data, tail: Data) -> String {
        var h = SHA256()
        h.update(data: magic)
        var le = UInt64(size).littleEndian
        withUnsafeBytes(of: &le) { h.update(bufferPointer: $0) }
        h.update(data: head)
        h.update(data: tail)
        return String(hex(h.finalize()).prefix(32))
    }

    /// Byte ranges a source reads for the fingerprint: (offset, length) pairs.
    static func ranges(size: Int64) -> [(Int64, Int64)] {
        let zero: Int64 = 0
        return size <= 2 * chunk ? [(zero, size)] : [(zero, chunk), (size - chunk, chunk)]
    }

    /// From the parts `ranges(size:)` asked for, in order.
    static func make(size: Int64, parts: [Data]) -> String {
        make(size: size, head: parts.first ?? Data(), tail: parts.count > 1 ? parts[1] : Data())
    }

    static func of(url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        let size = Int64(try fh.seekToEnd())
        var parts: [Data] = []
        for (off, len) in ranges(size: size) {
            try fh.seek(toOffset: UInt64(off))
            parts.append(try fh.read(upToCount: Int(len)) ?? Data())
        }
        return make(size: size, parts: parts)
    }

    static func hex<D: Sequence>(_ d: D) -> String where D.Element == UInt8 {
        d.map { String(format: "%02x", $0) }.joined()
    }
}

/// Streaming sha256 + copy, for staging a card file (the hash later proves the server's
/// copy is identical before anything is deleted from the card).
enum StreamHash {
    static func copy(from src: URL, to dest: URL, progress: ((Int64) -> Void)? = nil) throws -> String {
        let input = try FileHandle(forReadingFrom: src)
        defer { try? input.close() }
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let output = try FileHandle(forWritingTo: dest)
        defer { try? output.close() }
        var h = SHA256()
        var done: Int64 = 0
        while true {
            let block = try autoreleasepool { try input.read(upToCount: 4 << 20) ?? Data() }
            if block.isEmpty { break }
            h.update(data: block)
            try output.write(contentsOf: block)
            done += Int64(block.count)
            progress?(done)
        }
        return ImportFingerprint.hex(h.finalize())
    }

    static func sha256(of url: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var h = SHA256()
        while true {
            let block = try autoreleasepool { try input.read(upToCount: 4 << 20) ?? Data() }
            if block.isEmpty { break }
            h.update(data: block)
        }
        return ImportFingerprint.hex(h.finalize())
    }
}
