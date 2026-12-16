import Foundation
import UIKit
import ImageIO

/// One ARW a source offers for import.
struct ImportCandidate: Identifiable, Hashable, Codable {
    /// The source's own key (a file path, a camera item's name + size).
    let id: String
    let name: String
    let size: Int64
    /// EXIF capture time, "YYYY:MM:DD HH:MM:SS" (the server's format).
    var captureDT: String?
    var mtime: Double?
    var fp: String?
    var inLibrary = false

    /// "2026-12-16" or "Unknown date", for grouping.
    var day: String {
        guard let d = captureDT, d.count >= 10 else { return "Unknown date" }
        return String(d.prefix(10)).replacingOccurrences(of: ":", with: "-")
    }
}

enum ImportSourceError: LocalizedError {
    case gone(String)
    case failed(String)
    var errorDescription: String? {
        switch self {
        case .gone(let s): return "\(s) is no longer connected"
        case .failed(let s): return s
        }
    }
}

/// Somewhere ARWs come from: a folder or files picked in Files (SD card, USB drive, iCloud
/// Drive, a share), or a card reader / camera found by ImageCaptureCore.
@MainActor
protocol ImportSource: AnyObject {
    /// Stable across launches where possible, so an unfinished batch can find it again.
    var sourceID: String { get }
    var title: String { get }
    var symbol: String { get }
    /// Can delete from the card after a verified import.
    var canDelete: Bool { get }
    func scan(progress: @escaping @MainActor (Int) -> Void) async throws -> [ImportCandidate]
    func fingerprint(_ c: ImportCandidate) async throws -> String
    func thumbnail(_ c: ImportCandidate) async -> UIImage?
    /// Copy into the app's staging folder; returns the full sha256.
    func stage(_ c: ImportCandidate, to dest: URL) async throws -> String
    func sha256(_ c: ImportCandidate) async throws -> String
    /// Delete from the card; returns how many went.
    func delete(_ cs: [ImportCandidate]) async throws -> Int
}

enum ExifDate {
    static func string(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f.string(from: d)
    }

    /// DateTimeOriginal from the file's EXIF (ImageIO reads ARW headers).
    static func read(_ url: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let s = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String) ?? (tiff?[kCGImagePropertyTIFFDateTime] as? String)
        guard let s, s.count >= 19 else { return nil }
        return String(s.prefix(19))
    }
}

// MARK: - Files

/// A folder (searched recursively) or single files picked in Files. Keeps the
/// security-scoped access open while it lives.
@MainActor
final class FilesSource: ImportSource {
    let roots: [URL]
    private nonisolated(unsafe) var scoped: [URL] = []
    private var byID: [String: URL] = [:]
    let sourceID: String
    let title: String
    let symbol = "folder"
    let canDelete = true

    init(urls: [URL]) {
        roots = urls
        for u in urls where u.startAccessingSecurityScopedResource() { scoped.append(u) }
        sourceID = "files:" + (urls.first?.path ?? "")
        if urls.count == 1 { title = urls[0].lastPathComponent } else { title = "\(urls.count) items from Files" }
    }

    deinit { for u in scoped { u.stopAccessingSecurityScopedResource() } }

    func scan(progress: @escaping @MainActor (Int) -> Void) async throws -> [ImportCandidate] {
        let roots = self.roots
        let found: [(URL, Int64, Double?)] = await Task.detached(priority: .userInitiated) {
            var out: [(URL, Int64, Double?)] = []
            let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
            func add(_ u: URL) {
                guard u.pathExtension.lowercased() == "arw",
                      let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { return }
                out.append((u, Int64(v.fileSize ?? 0), v.contentModificationDate?.timeIntervalSince1970))
            }
            for r in roots {
                if (try? r.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                    let e = FileManager.default.enumerator(at: r, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
                    while let u = e?.nextObject() as? URL { add(u) }
                } else { add(r) }
            }
            return out
        }.value
        var out: [ImportCandidate] = []
        for (i, (u, size, mtime)) in found.enumerated() {
            let date = await Task.detached { ExifDate.read(u) }.value
            let c = ImportCandidate(id: u.path, name: u.lastPathComponent, size: size, captureDT: date, mtime: mtime)
            byID[c.id] = u
            out.append(c)
            if i % 10 == 0 { progress(i + 1) }
        }
        progress(out.count)
        return out
    }

    private func url(_ c: ImportCandidate) throws -> URL {
        let u = byID[c.id] ?? URL(fileURLWithPath: c.id)
        guard FileManager.default.fileExists(atPath: u.path) else { throw ImportSourceError.gone(title) }
        return u
    }

    func fingerprint(_ c: ImportCandidate) async throws -> String {
        let u = try url(c)
        return try await Task.detached { try ImportFingerprint.of(url: u) }.value
    }

    func thumbnail(_ c: ImportCandidate) async -> UIImage? {
        guard let u = try? url(c) else { return nil }
        return await Task.detached(priority: .utility) {
            guard let src = CGImageSourceCreateWithURL(u as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                      kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 320,
                  ] as CFDictionary) else { return nil }
            return UIImage(cgImage: cg)
        }.value
    }

    func stage(_ c: ImportCandidate, to dest: URL) async throws -> String {
        let u = try url(c)
        return try await Task.detached(priority: .userInitiated) { try StreamHash.copy(from: u, to: dest) }.value
    }

    func sha256(_ c: ImportCandidate) async throws -> String {
        let u = try url(c)
        return try await Task.detached { try StreamHash.sha256(of: u) }.value
    }

    func delete(_ cs: [ImportCandidate]) async throws -> Int {
        var n = 0
        for c in cs {
            guard let u = try? url(c), u.pathExtension.lowercased() == "arw" else { continue }
            if (try? FileManager.default.removeItem(at: u)) != nil { n += 1 }
        }
        return n
    }
}
