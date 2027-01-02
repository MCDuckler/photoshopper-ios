import SwiftUI

/// What the Albums tab lists.
enum AlbumsPart: Hashable { case albums, boards, feeds, folders, galleries }

/// Where the Albums and Search tabs can go from their first screen.
enum PlaceRoute: Hashable { case place(Scope), folder(String), people }

/// What the + in the Albums tab asks of the list below it.
enum AddRequest: Equatable { case album, board, albumBoard, feed, gallery(Album?) }

/// The Albums tab: albums, boards, feeds, folders and galleries, all searched by one field.
struct AlbumsView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject private var shelf = LibraryShelf.shared
    @State private var query = ""
    @State private var add: AddRequest?

    var body: some View {
        NavigationStack(path: $app.albumsPath) {
            list
                .safeAreaInset(edge: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        ScreenHeader(title: "Albums", sub: sub) { plus }
                        SearchField(prompt: prompt, text: $query)
                        UnderlineTabs(items: [(.albums, "Albums"), (.boards, "Boards"), (.feeds, "Feeds"), (.folders, "Folders"), (.galleries, "Galleries")], selection: $app.albumsPart)
                    }
                    .background(.bar)
                }
                .scrollDismissesKeyboard(.immediately)
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: PlaceRoute.self) { PlaceScreen(route: $0) }
        }
        .onChange(of: app.albumsPart) { _, _ in query = "" }
    }

    @ViewBuilder private var list: some View {
        switch app.albumsPart {
        case .albums: AlbumShelves(query: query, add: $add)
        case .boards: BoardsView(query: query, add: $add)
        case .feeds: FeedsView(query: query, add: $add)
        case .folders: FolderList(path: "", query: query)
        case .galleries: GalleriesView(query: query, add: $add)
        }
    }

    private var sub: String {
        let n = shelf.albums.filter { $0.count > 0 }.count
        return shelf.ready ? "\(n) with RAW photos" : "Loading…"
    }

    private var prompt: String {
        switch app.albumsPart {
        case .albums: return "Search albums"
        case .boards: return "Search boards"
        case .feeds: return "Search feeds"
        case .folders: return "Search folders"
        case .galleries: return "Search galleries"
        }
    }

    @ViewBuilder private var plus: some View {
        switch app.albumsPart {
        case .albums: Button { add = .album } label: { Image(systemName: "plus") }.accessibilityLabel("New album")
        case .boards:
            Menu {
                Button { add = .board } label: { Label("New Board…", systemImage: "plus") }
                Button { add = .albumBoard } label: { Label("Board of an Album…", systemImage: "rectangle.stack") }
            } label: { Image(systemName: "plus") }.accessibilityLabel("New board")
        case .feeds: Button { add = .feed } label: { Image(systemName: "plus") }.accessibilityLabel("New feed")
        case .galleries: Button { add = .gallery(nil) } label: { Image(systemName: "plus") }.accessibilityLabel("Publish an album")
        case .folders: EmptyView()
        }
    }
}

struct PlaceScreen: View {
    let route: PlaceRoute
    var body: some View {
        switch route {
        case .place(let s): PlaceView(s)
        case .people: PeopleView()
        case .folder(let p):
            FolderList(path: p)
                .navigationTitle(LibraryShelf.shared.folders[p]?.name ?? p)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
        }
    }
}

/// Albums with covers: pinned, then by year.
struct AlbumShelves: View {
    let query: String
    @Binding var add: AddRequest?
    @EnvironmentObject var app: AppModel
    @ObservedObject private var shelf = LibraryShelf.shared
    @ObservedObject private var store = LibraryStore.shared
    @State private var naming = false
    @State private var newName = ""
    @State private var renaming: Album?
    @State private var deleting: Album?
    @State private var toast: String?

    var body: some View {
        list
            .toast($toast)
            .onChange(of: add) { _, a in if a == .album { add = nil; newName = query; naming = true } }
            .alert("New album", isPresented: $naming) {
                TextField("Name", text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Create") { let n = newName; Task { await create(n) } }
            }
            .alert("Rename album", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Rename") { if let a = renaming { let n = newName; Task { await change("Renamed") { try await $0.renameAlbum(a.id, to: n) } } } }
            }
            .confirmationDialog("Delete album?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                Button("Delete Album", role: .destructive) { if let a = deleting { Task { await change("Deleted") { try await $0.deleteAlbum(a.id) } } } }
            } message: { Text("The photos stay in the library. A published gallery of this album goes offline.") }
    }

    private var list: some View {
        let shelves = AlbumShelf.shelves(shelf.albums, search: query)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if query.isEmpty {
                    places
                    PeopleStrip { app.albumsPath.append($0) }
                }
                ForEach(shelves) { s in
                    HStack(spacing: 10) {
                        Theme.label(s.title)
                        Theme.meta("\(s.cards.count)")
                    }
                    .frame(height: 38)
                    LazyVGrid(columns: columns(s), alignment: .leading, spacing: 14) {
                        ForEach(s.cards) { c in card(c, wide: s.title == "Pinned") }
                    }
                    .padding(.bottom, 10)
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 20)
        }
        // what a search finds starts at the top, wherever the list stood
        .id(query.isEmpty)
        .refreshable { await store.sync(verify: true) }
        .overlay {
            if shelves.isEmpty {
                if !shelf.ready { ProgressView() }
                else { Theme.meta(query.isEmpty ? "No albums yet." : "No album is called that.") }
            }
        }
    }

    private func columns(_ s: AlbumShelf) -> [GridItem] {
        [GridItem(.adaptive(minimum: s.title == "Pinned" ? 150 : 104, maximum: 260), spacing: 12, alignment: .top)]
    }

    /// What isn't an album but is looked for here.
    private var places: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Chip(title: "Favourites", icon: "heart.fill") { go(.favorites) }
                Chip(title: "On the Phone", icon: "iphone") { go(.phone) }
                Chip(title: "Hidden", icon: "eye.slash") { Task { if await Unlock.hidden() { go(.hidden) } } }
                Chip(title: "Recently Deleted", icon: "trash") { go(.deleted) }
            }
            .padding(.horizontal, 12)
        }
        .padding(.horizontal, -12)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    private func go(_ s: Scope) { app.albumsPath.append(.place(s)) }

    private func card(_ c: AlbumCard, wide: Bool) -> some View {
        Button { go(.album(c.id, c.album.name)) } label: {
            VStack(alignment: .leading, spacing: 2) {
                Color.primary.opacity(0.06)
                    .aspectRatio(wide ? 1.5 : 4 / 3, contentMode: .fit)
                    .overlay {
                        if let p = c.cover { RemoteImage(request: app.api?.thumb(p)) }
                        else { Image(systemName: "photo.on.rectangle").foregroundStyle(.secondary) }
                    }
                    .clipped()
                    .padding(.bottom, 4)
                Text(c.album.name).font(.custom("Helvetica Neue", size: 14).weight(.bold)).lineLimit(1)
                HStack(spacing: 4) {
                    Text(c.count.formatted()).monospacedDigit()
                    if (c.album.published ?? 0) > 0 { Image(systemName: "globe").font(.system(size: 10)) }
                }
                .font(.custom("Helvetica Neue", size: 12)).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(c.album.name), \(c.count) photos" + ((c.album.published ?? 0) > 0 ? ", published" : ""))
        .accessibilityAddTraits(.isButton)
        .contextMenu { menu(c.album) }
    }

    @ViewBuilder private func menu(_ a: Album) -> some View {
        let pinned = a.pinned == true
        Button { Task { await change(pinned ? "Unpinned" : "Pinned") { try await $0.pinAlbum(a.id, !pinned) } } } label: {
            Label(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin")
        }
        Button { app.startReview(ReviewRequest(scope: .album(a.id, a.name), filter: .unrated)) } label: { Label("Sort Its Photos", systemImage: "tray.full") }
        Button { app.show(.album(a.id, a.name)) } label: { Label("Arrange on the Board", systemImage: "square.on.square.dashed") }
        if (a.published ?? 0) == 0 {
            Button { app.albumsPart = .galleries; add = .gallery(a) } label: { Label("Publish as Gallery…", systemImage: "globe") }
        }
        Button { newName = a.name; renaming = a } label: { Label("Rename…", systemImage: "pencil") }
        Button(role: .destructive) { deleting = a } label: { Label("Delete…", systemImage: "trash") }
    }

    private func create(_ name: String) async {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        do {
            _ = try await AlbumStore.shared.create(n, api: app.api)
            toast = "\(n) created"
            await AlbumStore.shared.load(app.api)
        } catch { toast = error.localizedDescription }
    }

    private func change(_ done: String, _ work: (API) async throws -> Void) async {
        guard let api = app.api else { return }
        do {
            try await work(api)
            await AlbumStore.shared.load(api)
            toast = done
            Haptics.success()
        } catch { toast = error.localizedDescription }
    }
}

/// The folders in one, to go into, and all its photos.
struct FolderList: View {
    let path: String
    var query = ""
    @EnvironmentObject var app: AppModel
    @ObservedObject private var shelf = LibraryShelf.shared

    var body: some View {
        let tree = shelf.folders
        let found = query.trimmingCharacters(in: .whitespaces).isEmpty ? tree.children(of: path) : tree.search(query)
        ScrollView {
            LazyVStack(spacing: 0) {
                if query.isEmpty, let f = tree[path] {
                    NavigationLink(value: PlaceRoute.place(.folder(path))) {
                        row(f, title: "All Photos in \(f.name)", sub: f.own > 0 && f.own < f.count ? "\(f.own.formatted()) of them right here" : nil, deeper: false)
                    }
                }
                ForEach(found) { f in
                    let deeper = !tree.children(of: f.path).isEmpty
                    NavigationLink(value: deeper ? PlaceRoute.folder(f.path) : PlaceRoute.place(.folder(f.path))) {
                        row(f, title: f.name, sub: query.isEmpty ? nil : f.path, deeper: deeper)
                    }
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.bottom, 20)
        }
        .refreshable { await LibraryStore.shared.sync(verify: true) }
        .overlay {
            if !shelf.ready { ProgressView() }
            else if found.isEmpty, tree[path] == nil || !query.isEmpty { Theme.meta(query.isEmpty ? "No folders with RAW photos." : "No folder is called that.") }
        }
    }

    private func row(_ f: FolderNode, title: String, sub: String?, deeper: Bool) -> some View {
        ListRow(cover: app.api?.thumb(f.cover), title: title, sub: sub, count: f.count, icon: deeper ? "folder" : nil)
    }
}

/// A small picture, a name and a number, in lists of places.
struct ListRow: View {
    let cover: URLRequest?
    /// Instead of a picture.
    var symbol: String? = nil
    let title: String
    var sub: String? = nil
    let count: Int
    var icon: String? = nil
    /// A face.
    var round = false

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let symbol { ZStack { Color.primary.opacity(0.07); Image(systemName: symbol).font(.system(size: 15)) } }
                else { RemoteImage(request: cover) }
            }
            .frame(width: 40, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: round ? 20 : 0))
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    if let icon { Image(systemName: icon).font(.system(size: 11)).foregroundStyle(.secondary) }
                    Text(title).font(.custom("Helvetica Neue", size: 15)).lineLimit(1)
                }
                if let sub { Text(sub).font(.custom("Helvetica Neue", size: 11)).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 8)
            Text(count.formatted()).font(.custom("Helvetica Neue", size: 13)).foregroundStyle(.secondary).monospacedDigit()
            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
        }
        .frame(height: 52)
        .contentShape(Rectangle())
    }
}

extension API {
    func pinAlbum(_ id: Int, _ on: Bool) async throws {
        _ = try await send(request("/api/albums/\(id)", method: "PATCH", body: JSONValue.object(["pinned": .bool(on)]).data))
    }
}
