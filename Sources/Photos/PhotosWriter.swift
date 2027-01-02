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

    /// By the id it had last time, so renaming the album in Photos doesn't start a second one.
    func albumID(named name: String) async throws -> String {
        let key = "photosAlbums"
        var ids = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        if let id = ids[name], album(id) != nil { return id }
        var id = albums(named: name).first?.localIdentifier
        if id == nil {
            try await PHPhotoLibrary.shared().performChanges {
                id = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: name).placeholderForCreatedAssetCollection.localIdentifier
            }
        }
        guard let id else { throw PhotosError.noAlbum }
        ids[name] = id
        UserDefaults.standard.set(ids, forKey: key)
        return id
    }

    private func album(_ id: String) -> PHAssetCollection? {
        PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
    }

    private func albums(named name: String) -> [PHAssetCollection] {
        let opts = PHFetchOptions()
        opts.predicate = NSPredicate(format: "title = %@", name)
        return list(PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: opts))
    }

    private func list<T: AnyObject>(_ r: PHFetchResult<T>) -> [T] {
        var out: [T] = []
        r.enumerateObjects { o, _, _ in out.append(o) }
        return out
    }

    private func assets(_ ids: [String]) -> [PHAsset] {
        ids.isEmpty ? [] : list(PHAsset.fetchAssets(withLocalIdentifiers: ids, options: everything))
    }

    // MARK: adding and replacing

    /// Inside a change block: the new asset, its id told before Photos commits it.
    private func create(_ file: URL, created: Date?, filename: String, liked: Bool, hidden: Bool = false) -> PHObjectPlaceholder? {
        let req = PHAssetCreationRequest.forAsset()
        let o = PHAssetResourceCreationOptions()
        o.originalFilename = SyncItem.exportName(filename)
        req.addResource(with: .photo, fileURL: file, options: o)
        if let created { req.creationDate = created }
        if liked { req.isFavorite = true }
        if hidden { req.isHidden = true }
        return req.placeholderForCreatedAsset
    }

    func add(_ file: URL, created: Date?, filename: String, liked: Bool, toAlbum albumID: String, willCreate: @escaping @Sendable (String) -> Void) async throws -> String {
        guard let album = album(albumID) else { throw PhotosError.noAlbum }
        var newID: String?
        try await PHPhotoLibrary.shared().performChanges {
            guard let ph = create(file, created: created, filename: filename, liked: liked) else { return }
            newID = ph.localIdentifier
            willCreate(ph.localIdentifier)
            PHAssetCollectionChangeRequest(for: album)?.addAssets([ph] as NSArray)
        }
        guard let newID else { throw PhotosError.failed("asset not created") }
        return newID
    }

    /// The user's albums this photo is in.
    private func albums(of a: PHAsset) -> [PHAssetCollection] {
        list(PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil)).filter { $0.canPerform(.addContent) }
    }

    func swap(_ new: [Replacement], deleting also: [String], album albumID: String,
              willCreate: @escaping @Sendable (_ photo: String, _ asset: String) -> Void) async throws -> [String: String]? {
        let old = Dictionary(assets(new.map(\.old)).map { ($0.localIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
        var filed: [String: (album: PHAssetCollection, photos: [String])] = [:]     // by album: which photos go in
        if !new.isEmpty {
            guard let main = album(albumID) else { throw PhotosError.noAlbum }
            filed[albumID] = (main, new.map(\.photoID))
            for r in new {
                guard let o = old[r.old] else { continue }
                for c in albums(of: o) where c.localIdentifier != albumID {
                    filed[c.localIdentifier, default: (c, [])].photos.append(r.photoID)
                }
            }
        }
        let gone = Array(old.values) + assets(also), files = Array(filed.values)
        guard !new.isEmpty || !gone.isEmpty else { return [:] }
        var ids: [String: String] = [:]
        do {
            try await PHPhotoLibrary.shared().performChanges {
                var made: [String: PHObjectPlaceholder] = [:]
                for r in new {
                    let o = old[r.old]
                    guard let ph = create(r.file, created: r.created, filename: r.filename, liked: o?.isFavorite ?? false, hidden: o?.isHidden ?? false) else { continue }
                    made[r.photoID] = ph
                    ids[r.photoID] = ph.localIdentifier
                    willCreate(r.photoID, ph.localIdentifier)
                }
                for f in files {
                    PHAssetCollectionChangeRequest(for: f.album)?.addAssets(f.photos.compactMap { made[$0] } as NSArray)
                }
                if !gone.isEmpty { PHAssetChangeRequest.deleteAssets(gone as NSArray) }
            }
        } catch let e as NSError where e.domain == PHPhotosErrorDomain && e.code == PHPhotosError.Code.userCancelled.rawValue {
            return nil
        }
        return ids
    }

    // MARK: looking

    func look(_ ids: Set<String>) async -> [String: Bool] {
        Dictionary(assets(Array(ids)).map { ($0.localIdentifier, $0.isFavorite) }, uniquingKeysWith: { a, _ in a })
    }

    func like(_ ids: [String], _ on: Bool) async throws {
        let list = assets(ids).filter { $0.isFavorite != on }
        guard !list.isEmpty else { return }
        try await PHPhotoLibrary.shared().performChanges {
            for a in list { PHAssetChangeRequest(for: a).isFavorite = on }
        }
    }

    func merge(_ spare: String, into kept: String) async {
        guard let s = assets([spare]).first, let k = assets([kept]).first else { return }
        let have = Set(albums(of: k).map(\.localIdentifier))
        let more = albums(of: s).filter { !have.contains($0.localIdentifier) }
        let like = s.isFavorite && !k.isFavorite
        guard like || !more.isEmpty else { return }
        try? await PHPhotoLibrary.shared().performChanges {
            if like { PHAssetChangeRequest(for: k).isFavorite = true }
            for c in more { PHAssetCollectionChangeRequest(for: c)?.addAssets([k] as NSArray) }
        }
    }

    private func found(_ a: PHAsset) -> FoundAsset {
        let r = PHAssetResource.assetResources(for: a)
        return FoundAsset(id: a.localIdentifier, filename: r.first { $0.type == .photo }?.originalFilename ?? "", adjusted: a.hasAdjustments)
    }

    func unknown(inAlbum id: String, named name: String, except known: Set<String>) async -> [FoundAsset] {
        var seen = known, out: [FoundAsset] = []
        for c in [album(id)].compactMap({ $0 }) + albums(named: name) {
            for a in list(PHAsset.fetchAssets(in: c, options: everything)) where a.mediaType == .image && seen.insert(a.localIdentifier).inserted {
                out.append(found(a))
            }
        }
        return out
    }

    func taken(_ at: Date, except known: Set<String>) async -> [FoundAsset] {
        let o = everything
        o.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate <= %@", at.addingTimeInterval(-1) as NSDate, at.addingTimeInterval(1) as NSDate)
        return list(PHAsset.fetchAssets(with: .image, options: o)).filter { !known.contains($0.localIdentifier) }.map(found)
    }

    /// Every Photoshopper export carries an XMP packet with its photo id and recipe hash.
    func tag(_ id: String) async -> TagRead {
        guard let a = assets([id]).first else { return .none }
        guard PHAssetResource.assetResources(for: a).contains(where: { $0.type == .photo }) else { return .none }
        guard let head = await firstBytes(a) else { return .unreadable }
        return XMPTag.read(head).map { .tag($0) } ?? .none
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
            } completionHandler: { e in box.finish(cutShort: e != nil) }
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

    /// `cutShort`: a start without a tag in it says nothing then.
    func finish(cutShort: Bool = false) {
        lock.lock()
        let c = cont
        cont = nil
        let d = data
        lock.unlock()
        c?.resume(returning: d.isEmpty || (cutShort && XMPTag.read(d) == nil) ? nil : d)
    }
}
