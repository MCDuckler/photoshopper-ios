import Foundation
import Photos

/// Tells when a synced photo is liked or unliked in Photos while the app runs. (Likes given
/// while it doesn't are found by the next sync.)
final class PhotosWatch: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    static let shared = PhotosWatch()
    private let lock = NSLock()
    private var on = false
    private var check: Task<Void, Never>?

    /// Once Photos may be read; before that, watching would make iOS ask.
    func start() {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
        lock.lock(); defer { lock.unlock() }
        guard !on else { return }
        on = true
        PHPhotoLibrary.shared().register(self)
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        lock.lock(); defer { lock.unlock() }
        check?.cancel()
        check = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            let rows = SyncStore.shared.all().values
            let now = await PhotosWriter().look(Set(rows.map(\.assetID)))
            let changed = rows.contains { r in
                guard let was = r.liked, let mine = now[r.assetID] else { return false }
                return mine != was
            }
            if changed { await MainActor.run { SyncController.shared.request(.live) } }
        }
    }
}
