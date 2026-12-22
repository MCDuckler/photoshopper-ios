import Foundation
import Photos
import ImageIO

enum PhotosError: LocalizedError {
    case noAccess, noAlbum, failed(String)
    var errorDescription: String? {
        switch self {
        case .noAccess: return "No Photos access"
        case .noAlbum: return "Album could not be created"
        case .failed(let m): return m
        }
    }
}

/// All PhotoKit work. Assets land in the user's library (→ iCloud Photos) and
/// in one album.
struct PhotosWriter: PhotoSink {
    /// Full access only: with "Selected Photos" iOS hides albums and anything not picked.
    func authorize() async -> Bool {
        var s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if s == .notDetermined { s = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
        return s == .authorized
    }

    /// Hidden photos still exist: without this, hiding one would bring in a second copy.
    private var everything: PHFetchOptions {
        let o = PHFetchOptions()
        o.includeHiddenAssets = true
        return o
    }

    func albumID(named name: String) async throws -> String {
        let opts = PHFetchOptions()
        opts.predicate = NSPredicate(format: "title = %@", name)
        if let c = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: opts).firstObject {
            return c.localIdentifier
        }
        var id: String?
        try await PHPhotoLibrary.shared().performChanges {
            id = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: name).placeholderForCreatedAssetCollection.localIdentifier
        }
        guard let id else { throw PhotosError.noAlbum }
        return id
    }

    func add(_ file: URL, created: Date?, filename: String, toAlbum albumID: String, willCreate: @escaping @Sendable (String) -> Void) async throws -> String {
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject else { throw PhotosError.noAlbum }
        var newID: String?
        let stem = (filename as NSString).deletingPathExtension
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            let o = PHAssetResourceCreationOptions()
            o.originalFilename = stem + "-edit.jpg"
            req.addResource(with: .photo, fileURL: file, options: o)
            if let created { req.creationDate = created }
            if let ph = req.placeholderForCreatedAsset {
                newID = ph.localIdentifier
                willCreate(ph.localIdentifier)
                PHAssetCollectionChangeRequest(for: album)?.addAssets([ph] as NSArray)
            }
        }
        guard let newID else { throw PhotosError.failed("asset not created") }
        return newID
    }

    func existing(_ ids: Set<String>) async -> Set<String> {
        guard !ids.isEmpty else { return [] }
        let r = PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: everything)
        var out = Set<String>()
        r.enumerateObjects { a, _, _ in out.insert(a.localIdentifier) }
        return out
    }

    /// iOS asks the user once for the whole batch.
    func delete(_ ids: [String]) async -> Bool {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: everything)
        guard assets.count > 0 else { return true }
        do {
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
            return true
        } catch { return false }
    }

    /// Rebuild the index from the album: every Photoshopper export carries an
    /// XMP packet with its photo id and recipe hash.
    func rescan(albumID: String, into store: SyncStore, progress: @escaping (Int, Int) -> Void) async -> Int {
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject else { return 0 }
        let assets = PHAsset.fetchAssets(in: album, options: everything)
        var list: [PHAsset] = []
        assets.enumerateObjects { a, _, _ in list.append(a) }
        var found = 0
        let skip = Set(store.trash().map(\.assetID))
        for (i, a) in list.enumerated() {
            if Task.isCancelled { break }
            progress(i + 1, list.count)
            guard !skip.contains(a.localIdentifier), let head = await firstBytes(a), let tag = XMPTag.read(head) else { continue }
            store.commit(SyncedRow(photoID: tag.id, recipeHash: tag.hash, variant: tag.variant,
                                   assetID: a.localIdentifier, bytes: 0, syncedAt: a.creationDate ?? Date()))
            found += 1
        }
        return found
    }

    /// The start of the original file, where the XMP tag is. Stops there, so a photo that
    /// only lives in iCloud isn't downloaded whole.
    private func firstBytes(_ a: PHAsset) async -> Data? {
        guard let r = PHAssetResource.assetResources(for: a).first(where: { $0.type == .photo }) else { return nil }
        let o = PHAssetResourceRequestOptions()
        o.isNetworkAccessAllowed = true
        let box = HeadBox()
        return await withCheckedContinuation { cont in
            box.cont = cont
            let id = PHAssetResourceManager.default().requestData(for: r, options: o) { d in
                if box.take(d) { PHAssetResourceManager.default().cancelDataRequest(box.request) }
            } completionHandler: { _ in box.finish() }
            box.request = id
        }
    }
}

/// Collects the first 64 KB of a resource and answers exactly once.
private final class HeadBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var id: PHAssetResourceDataRequestID = PHInvalidAssetResourceDataRequestID
    var cont: CheckedContinuation<Data?, Never>?

    var request: PHAssetResourceDataRequestID {
        get { lock.lock(); defer { lock.unlock() }; return id }
        set { lock.lock(); defer { lock.unlock() }; id = newValue }
    }

    func take(_ d: Data) -> Bool {
        lock.lock()
        if data.count < 65536 { data.append(d) }
        let full = data.count >= 65536
        lock.unlock()
        if full { finish() }
        return full
    }

    func finish() {
        lock.lock()
        let c = cont
        cont = nil
        let d = data
        lock.unlock()
        c?.resume(returning: d.isEmpty ? nil : d)
    }
}

struct XMPTag {
    let id: String, hash: String, variant: String

    /// Pulls photoshopper:id / :hash / :variant out of the embedded XMP packet
    /// (first 64 KB of the JPEG is enough — the server writes it right after SOI).
    static func read(_ data: Data) -> XMPTag? {
        let head = data.prefix(65536)
        guard let s = String(data: head, encoding: .isoLatin1), s.contains("photoshopper:id=") else { return nil }
        func attr(_ name: String) -> String? {
            guard let r = s.range(of: "photoshopper:\(name)=\"") else { return nil }
            let rest = s[r.upperBound...]
            guard let end = rest.firstIndex(of: "\"") else { return nil }
            return String(rest[..<end])
        }
        guard let id = attr("id"), let hash = attr("hash") else { return nil }
        return XMPTag(id: id, hash: hash, variant: attr("variant") ?? "full")
    }
}
