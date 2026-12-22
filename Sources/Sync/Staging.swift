import Foundation

/// A rendered file on disk, on its way into Photos.
struct StagedExport: Codable {
    let item: SyncItem
    let recipeHash: String
    let bytes: Int
}

/// Downloads land here first (from the app or from iOS's background transfer), so a photo
/// that made it to the phone is never fetched twice, whatever happens before Photos has it.
struct Staging: Sendable {
    let dir: URL

    static let shared = Staging(dir: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("exports", isDirectory: true))

    private func stem(_ i: SyncItem) -> String { "\(i.id).\(i.recipe_hash.prefix(16)).\(i.askVariant)" }
    func file(_ i: SyncItem) -> URL { dir.appendingPathComponent(stem(i) + ".jpg") }
    private func info(_ i: SyncItem) -> URL { dir.appendingPathComponent(stem(i) + ".json") }

    /// Takes over a finished download; refuses anything that isn't a whole JPEG.
    @discardableResult
    func adopt(_ tmp: URL, item: SyncItem, recipeHash: String, expected: Int64) throws -> StagedExport {
        let fm = FileManager.default
        let size = ((try? fm.attributesOfItem(atPath: tmp.path))?[.size] as? NSNumber)?.int64Value ?? 0
        let head: Data
        do {
            let h = try FileHandle(forReadingFrom: tmp)
            defer { try? h.close() }
            head = try h.read(upToCount: 2) ?? Data()
        }
        guard head == Data([0xFF, 0xD8]), expected <= 0 || size == expected else {
            try? fm.removeItem(at: tmp)
            throw URLError(.networkConnectionLost)   // cut short: fetch it again
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let s = StagedExport(item: item, recipeHash: recipeHash, bytes: Int(size))
        try? fm.removeItem(at: info(item))
        try? fm.removeItem(at: file(item))
        try fm.moveItem(at: tmp, to: file(item))
        try JSONEncoder().encode(s).write(to: info(item), options: .atomic)   // last: marks it complete
        return s
    }

    func get(_ i: SyncItem) -> StagedExport? {
        guard FileManager.default.fileExists(atPath: file(i).path), let d = try? Data(contentsOf: info(i)) else { return nil }
        return try? JSONDecoder().decode(StagedExport.self, from: d)
    }

    func all() -> [StagedExport] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.sorted().compactMap {
            guard let d = try? Data(contentsOf: dir.appendingPathComponent($0)),
                  let s = try? JSONDecoder().decode(StagedExport.self, from: d) else { return nil }
            return get(s.item)
        }
    }

    func remove(_ i: SyncItem) {
        try? FileManager.default.removeItem(at: info(i))
        try? FileManager.default.removeItem(at: file(i))
    }

    /// Drops files of photos that were deselected or edited again since.
    func keepOnly(_ items: [SyncItem]) {
        let keep = Set(items.map(stem))
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        where !keep.contains((name as NSString).deletingPathExtension) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }
}
