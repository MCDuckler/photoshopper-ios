import Foundation
import Combine

/// What the Albums, To Sort and Search tabs show of the library: album cards, folders, days to
/// sort, months. Worked out off the main thread a moment after a change, so a burst of ratings
/// costs nothing while it lasts.
@MainActor
final class LibraryShelf: ObservableObject {
    static let shared = LibraryShelf()

    @Published private(set) var albums: [AlbumCard] = []
    @Published private(set) var folders = FolderTree()
    @Published private(set) var days: [SortDay] = []
    @Published private(set) var months: [Period] = []
    @Published private(set) var ready = false

    /// Photos nobody has rated yet.
    var unrated: Int { days.reduce(0) { $0 + $1.left } }

    private var bag: Set<AnyCancellable> = []
    private var working: Task<Void, Never>?

    private init() {
        LibraryStore.shared.changed.sink { [weak self] in self?.later() }.store(in: &bag)
        later()
    }

    private func later() {
        working?.cancel()
        working = Task { [weak self] in
            if self?.ready == true { try? await Task.sleep(nanoseconds: 250_000_000) }
            guard !Task.isCancelled, LibraryStore.shared.copy.complete else { return }
            let copy = LibraryStore.shared.copy
            let new = await Task.detached(priority: .userInitiated) {
                (copy.albumCards(), copy.folderTree(), copy.sortDays(), copy.monthsSeen())
            }.value
            guard !Task.isCancelled, let self else { return }
            // only what differs: each of these redraws a screen
            if self.albums != new.0 { self.albums = new.0 }
            if self.folders != new.1 { self.folders = new.1 }
            if self.days != new.2 { self.days = new.2 }
            if self.months != new.3 { self.months = new.3 }
            self.ready = true
        }
    }
}
