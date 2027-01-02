import SwiftUI
import Photos

struct ShareBatch: Identifiable { let id = UUID(); let urls: [URL] }

struct BoardPick: Identifiable { let id = UUID(); let photos: [String] }

struct ViewerTarget: Identifiable { let id: Int }

/// A place's photos: the grid, the viewer over it, and all that is done to selected photos.
/// Whoever shows it brings the bars above.
struct PhotoPane: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var lib: LibraryModel
    var jump: GridJump? = nil
    var spot: GridSpot? = nil
    /// Something floats over the lower edge, this high.
    var below: CGFloat = 0
    var lead: (view: AnyView, height: CGFloat)? = nil
    /// Says something else when there is nothing (Search has hits above the photos).
    var quiet = false
    @State private var viewer: ViewerTarget?
    @State private var toast: String?
    @State private var showAlbumPicker = false
    @State private var presets: [Preset] = []
    @State private var exporting: String?
    @State private var shareFiles: ShareBatch?
    @State private var confirmClear = false
    @State private var confirmPublished: [String]?
    @State private var confirmDeleteNow = false
    @State private var adjustingDates: [String]?
    @State private var denoising: [String]?
    @State private var boardPick: BoardPick?
    @State private var feedPick: BoardPick?
    @State private var export: ExportTarget?
    @State private var matching: BoardPick?
    @ObservedObject private var films = FilmCatalog.shared
    @ObservedObject private var store = LibraryStore.shared

    var body: some View {
        filing
            .toast($toast, bottom: lib.selecting ? 130 : 20 + below)
            .task { await films.load(app.api) }
            .task(id: lib.selecting) {
                guard lib.selecting, presets.isEmpty, let p = try? await app.api?.presets() else { return }
                presets = p
            }
            .toolbar(lib.selecting ? .hidden : .visible, for: .tabBar)
    }

    // the bars above and below count as safe area here, so the grid knows what covers it
    private var grid: some View {
        GeometryReader { geo in
            PhotoGrid(lib: lib, api: app.api, order: lib.order, revision: lib.revision,
                      place: .init(scope: lib.scope, sort: lib.sort, search: lib.search),
                      selecting: lib.selecting, selected: lib.selected, phone: lib.phoneIDs, rowHeight: lib.rowHeight,
                      insets: UIEdgeInsets(top: geo.safeAreaInsets.top, left: geo.safeAreaInsets.leading,
                                           bottom: geo.safeAreaInsets.bottom + (lib.selecting ? 0 : below), right: geo.safeAreaInsets.trailing),
                      jump: jump, spot: spot, lead: lead,
                      open: { id in if let i = lib.items.firstIndex(where: { $0.id == id }) { viewer = ViewerTarget(id: i) } },
                      refresh: { await store.sync(verify: true) })
                .ignoresSafeArea()
        }
        .overlay { overlayState }
        .overlay(alignment: .bottom) { BatchAutoBar().padding(.bottom, 12 + (lib.selecting ? 0 : below)) }
        .safeAreaInset(edge: .bottom) { if lib.selecting { selectionBar } }
    }

    private var asking: some View {
        grid
            .confirmationDialog("Some of these are in a published gallery",
                                isPresented: Binding(get: { confirmPublished != nil }, set: { if !$0 { confirmPublished = nil } }),
                                titleVisibility: .visible) {
                Button("Delete Anyway", role: .destructive) {
                    let ids = ordered(lib.selected)
                    Task { await trash(ids, force: true) }
                }
            } message: { Text("\(confirmPublished?.count ?? 0) of them are online. They stay in the gallery's catalogue, but their files go to Recently Deleted.") }
            .confirmationDialog("Delete now?", isPresented: $confirmDeleteNow, titleVisibility: .visible) {
                Button("Delete \(lib.selected.count) Now", role: .destructive) {
                    let ids = ordered(lib.selected)
                    Task { if await lib.deleteNow(ids, api: app.api) { finished("\(ids.count) deleted") } }
                }
            } message: { Text("They leave the library. The files stay in the computer's trash until it's emptied.") }
            .confirmationDialog("Reset edits?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Reset \(lib.selected.count) Photos", role: .destructive) { Task { await batch(mode: "clear", done: "back to original") } }
            } message: { Text("Removes every adjustment from the selected photos.") }
    }

    private var filing: some View {
        asking
            .sheet(item: $shareFiles) { b in ShareSheet(items: b.urls).ignoresSafeArea() }
            .sheet(isPresented: Binding(get: { adjustingDates != nil }, set: { if !$0 { adjustingDates = nil } })) {
                AdjustDateSheet(lib: lib, ids: adjustingDates ?? []) { finished($0) }.environmentObject(app)
            }
            .sheet(isPresented: Binding(get: { denoising != nil }, set: { if !$0 { denoising = nil } })) {
                DenoiseSheet(ids: denoising ?? []) { flash($0) }.environmentObject(app)
            }
            .sheet(item: $boardPick) { b in
                BoardPicker(photoIDs: b.photos) { msg in flash(msg); lib.endSelection() }.environmentObject(app)
            }
            .sheet(item: $feedPick) { b in
                FeedPicker(photoIDs: b.photos) { msg in flash(msg); lib.endSelection() }.environmentObject(app)
            }
            .sheet(isPresented: $showAlbumPicker) {
                AlbumPicker(photoIDs: ordered(lib.selected)) { msg in flash(msg); lib.endSelection() }
                    .environmentObject(app)
            }
            .sheet(item: $matching) { t in
                MatchSheet(photos: t.photos.compactMap { lib.photo($0) }) { id in auto(t.photos, like: id) }.environmentObject(app)
            }
            .fullScreenCover(item: $export) { t in
                if let api = app.api { ExportScreen(api: api, photos: t.photos) { finished($0) } }
            }
            .fullScreenCover(item: $viewer) { t in
                PhotoViewer(lib: lib, index: t.id) { msg in flash(msg) }
                    .environmentObject(app)
            }
    }

    // MARK: state

    @ViewBuilder private var overlayState: some View {
        if lib.items.isEmpty && !quiet {
            VStack(spacing: 12) {
                if store.state == .ready {
                    Star().fill(Theme.red).frame(width: 18, height: 18)
                    Theme.meta(lib.filtered ? "No photo here matches the filter." : "No RAW photos here.")
                    if lib.filtered { TextButton(title: "Clear Filter") { lib.clearFilter() } }
                } else if let e = store.error {
                    Theme.meta(e).multilineTextAlignment(.center)
                    TextButton(title: "Try Again") { Task { await app.probe(); await store.sync(verify: true) } }
                } else {
                    ProgressView()
                }
            }.padding(40)
        }
    }

    // MARK: selection

    private var selectionBar: some View {
        VStack(spacing: 10) {
            HStack {
                Text(lib.selected.isEmpty ? "TAP PHOTOS TO SELECT" : "\(lib.selected.count) SELECTED")
                    .font(.custom("Helvetica Neue", size: 11).weight(.bold)).tracking(1.4)
                Spacer()
                Button("All") { lib.selected = Set(lib.items.map(\.id)) }
                Button("None") { lib.selected.removeAll() }
            }
            .font(.custom("Helvetica Neue", size: 13))
            HStack(spacing: 0) {
                Menu {
                    Button { showAlbumPicker = true } label: { Label("Add to Album…", systemImage: "rectangle.stack.badge.plus") }
                    Button { boardPick = BoardPick(photos: ordered(lib.selected)) } label: { Label("Add to Board…", systemImage: "square.on.square.dashed") }
                    Button { feedPick = BoardPick(photos: ordered(lib.selected)) } label: { Label("Add to Instagram Feed…", systemImage: "square.grid.3x3") }
                    if case .album(let aid, let aname) = lib.scope {
                        Button(role: .destructive) { removeFromAlbum(aid, aname) } label: { Label("Remove from \(aname)", systemImage: "minus.circle") }
                    }
                } label: { BarLabel(title: "Album", icon: "rectangle.stack.badge.plus") }
                Menu {
                    Button { exportFramed() } label: { Label("For Story, Post…", systemImage: "aspectratio") }
                    Button { Task { await exportSelection(share: true) } } label: { Label("Share (web size)…", systemImage: "square.and.arrow.up") }
                    Button { Task { await exportSelection(share: false) } } label: { Label("Save to Photos (full)", systemImage: "square.and.arrow.down") }
                } label: { BarLabel(title: "Export", icon: "square.and.arrow.up") }
                    .disabled(exporting != nil)
                Menu {
                    ForEach((1...5).reversed(), id: \.self) { n in
                        Button(String(repeating: "★", count: n)) { rateSelection(n) }
                    }
                    Button("Clear rating") { rateSelection(0) }
                    Button("Reject", role: .destructive) { rateSelection(-1) }
                } label: { BarLabel(title: "Rate", icon: "star") }
                Menu {
                    Menu {
                        Button { auto(ordered(lib.selected)) } label: { Label("Auto", systemImage: "wand.and.stars") }
                        Button { auto(ordered(lib.selected), lightOnly: true) } label: { Label("Light Only", systemImage: "sun.max") }
                    } label: { Label("Auto", systemImage: "wand.and.stars") }
                    Button { matching = BoardPick(photos: ordered(lib.selected)) } label: { Label("Match to One Photo…", systemImage: "equal.square") }
                        .disabled(lib.selected.count < 2)
                    Divider()
                    Button { Task { await batchPaste() } } label: { Label("Paste Edits", systemImage: "doc.on.clipboard") }
                        .disabled(EditClipboard.value == nil)
                    Menu {
                        ForEach(presets) { p in Button(p.name) { Task { await batch(mode: "preset", presetID: p.id, done: "\(p.name) applied") } } }
                    } label: { Label("Apply Preset", systemImage: "square.stack.3d.down.right") }
                    Menu {
                        ForEach(films.stocks) { s in
                            Button(s.label) {
                                Task { await batch(mode: "merge", recipe: .object(["film": .object(FilmSpec.fresh(stock: s.id))]),
                                                   fields: ["film"], done: "Film: \(s.label)") }
                            }
                        }
                        Divider()
                        Button("Remove Film") {
                            Task { await batch(mode: "merge", recipe: .object(["film": .null]), fields: ["film"], done: "Film removed") }
                        }
                    } label: { Label("Film", systemImage: "film") }
                    Button(role: .destructive) { confirmClear = true } label: { Label("Reset Edits", systemImage: "arrow.counterclockwise") }
                } label: { BarLabel(title: "Edits", icon: "slider.horizontal.3") }
                Menu { moreMenu } label: { BarLabel(title: "More", icon: "ellipsis.circle") }
            }
            .disabled(lib.selected.isEmpty)
            HStack(spacing: 10) {
                Menu {
                    Button("Full quality") { Task { await add("full") } }
                    Button("Web size (2048 px)") { Task { await add("web") } }
                } label: {
                    Text("SYNC TO PHONE").font(.custom("Helvetica Neue", size: 12).weight(.bold)).tracking(1.2)
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                        .background(Theme.red).foregroundStyle(.white)
                }
                .disabled(lib.selected.isEmpty)
                Button { Task { await remove() } } label: {
                    Text("REMOVE").font(.custom("Helvetica Neue", size: 12).weight(.medium)).tracking(1.2)
                        .padding(.vertical, 12).padding(.horizontal, 14)
                        .overlay(Rectangle().stroke(Theme.red, lineWidth: 1))
                        .foregroundStyle(Theme.red)
                }
                .disabled(lib.selected.isEmpty)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) { Hairline() }
    }

    private func ordered(_ ids: Set<String>) -> [String] { lib.items.map(\.id).filter { ids.contains($0) } }

    private func removeFromAlbum(_ id: Int, _ name: String) {
        let ids = ordered(lib.selected)
        if let a = AlbumStore.shared.albums.first(where: { $0.id == id }) { AlbumStore.shared.remove(a, ids) }
        else { Outbox.shared.albumRemove(id, ids) }
        flash("\(ids.count) removed from \(name)")
        lib.endSelection()
    }

    private func auto(_ ids: [String], lightOnly: Bool = false, like: String? = nil) {
        guard let api = app.api else { return }
        guard !BatchAuto.shared.running else { flash("Still adjusting"); return }
        BatchAuto.shared.start(ids, lightOnly: lightOnly, like: like, api: api)
        lib.endSelection()
    }

    private func exportFramed() {
        guard let api = app.api else { return }
        let ids = ordered(lib.selected)
        if ids.count > 200 { flash("The first 200 of \(ids.count)") }
        export = ExportTarget(photos: ids.prefix(200).compactMap { lib.photo($0) }.map { p in ExportPhoto(id: p.id) { await ImageLoader.shared.image(api.preview(p)) } })
    }

    /// Render each selected photo with its edit, then share the files or add them to Photos.
    private func exportSelection(share: Bool) async {
        guard let api = app.api else { return }
        let ids = Array(ordered(lib.selected).prefix(share ? 40 : 200))
        guard !ids.isEmpty else { return }
        var urls: [URL] = []
        var saved = 0
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if !share {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else { flash("No permission to add photos"); return }
        }
        for (i, id) in ids.enumerated() {
            exporting = "Rendering \(i + 1) of \(ids.count)…"
            flash(exporting ?? "")
            do {
                let saved0 = try await api.edit(id)
                let recipe = Recipe(server: saved0?.recipe).json
                let (data, name) = try await api.render(id, recipe: recipe, web: share)
                if share {
                    let u = dir.appendingPathComponent(name)
                    try data.write(to: u, options: .atomic)
                    urls.append(u)
                } else {
                    try await PHPhotoLibrary.shared().performChanges {
                        PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
                    }
                    saved += 1
                }
            } catch { flash("\(id): \(error.localizedDescription)") }
        }
        exporting = nil
        if share { if !urls.isEmpty { shareFiles = ShareBatch(urls: urls) } }
        else { flash("\(saved) saved to Photos"); UINotificationFeedbackGenerator().notificationOccurred(.success) }
        lib.endSelection()
    }

    @ViewBuilder private var moreMenu: some View {
        let ids = ordered(lib.selected)
        if lib.scope == .deleted {
            Button { Task { if await lib.restore(ids, api: app.api) { finished("\(ids.count) restored") } } } label: {
                Label("Restore", systemImage: "arrow.uturn.backward")
            }
            Button(role: .destructive) { confirmDeleteNow = true } label: { Label("Delete Now…", systemImage: "trash.slash") }
        } else {
            Button { lib.setFlags(ids, favorite: true); finished("\(ids.count) favourited") } label: {
                Label("Favourite", systemImage: "heart")
            }
            Button { lib.setFlags(ids, favorite: false); finished("\(ids.count) unfavourited") } label: {
                Label("Unfavourite", systemImage: "heart.slash")
            }
            if lib.scope == .hidden {
                Button { lib.setFlags(ids, hidden: false); finished("\(ids.count) unhidden") } label: {
                    Label("Unhide", systemImage: "eye")
                }
            } else {
                Button { lib.setFlags(ids, hidden: true); finished("\(ids.count) hidden") } label: {
                    Label("Hide", systemImage: "eye.slash")
                }
            }
            if case .person(let id, _) = lib.scope {
                Button { Task { await notThem(id, ids) } } label: { Label("Not \(PeopleStore.shared.name(id))", systemImage: "person.slash") }
            }
            Button { adjustingDates = ids } label: { Label("Adjust Date & Time…", systemImage: "calendar.badge.clock") }
            Button { denoising = ids } label: { Label("Denoise…", systemImage: "wand.and.stars") }
            Button(role: .destructive) { Task { await trash(ids, force: false) } } label: { Label("Delete", systemImage: "trash") }
        }
    }

    private func notThem(_ id: Int, _ ids: [String]) async {
        let name = PeopleStore.shared.name(id)
        do {
            try await PeopleStore.shared.notThem(id, ids)
            finished("\(ids.count) taken from \(name)")
        } catch { flash(error.localizedDescription) }
    }

    private func finished(_ msg: String) {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        flash(msg)
        lib.endSelection()
    }

    private func trash(_ ids: [String], force: Bool) async {
        switch await lib.trash(ids, force: force, api: app.api) {
        case .done: finished("\(ids.count) moved to Recently Deleted")
        case .published(let p): confirmPublished = p.isEmpty ? ids : p
        case .failed: flash(lib.error ?? "Delete failed")
        }
    }

    private func batchPaste() async {
        guard let clip = EditClipboard.value else { return }
        await batch(mode: "merge", recipe: Recipe(server: .object(clip)).json, fields: Array(clip.keys), done: "Edits pasted")
    }

    private func batch(mode: String, presetID: Int? = nil, recipe: JSONValue? = nil, fields: [String]? = nil, done: String) async {
        guard let api = app.api else { return }
        let ids = ordered(lib.selected)
        do {
            try await api.batchEdits(ids, mode: mode, presetID: presetID, recipe: recipe, fields: fields)
            let now = Date().timeIntervalSince1970
            for id in ids { Outbox.shared.announce(.edited(id, mode != "clear", now)) }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            flash("\(ids.count) · \(done)")
            lib.endSelection()
        } catch { flash(error.localizedDescription) }
    }

    private func rateSelection(_ r: Int) {
        let ids = ordered(lib.selected)
        Outbox.shared.rate(ids, r)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        flash(r == -1 ? "\(ids.count) rejected" : r == 0 ? "\(ids.count) cleared" : "\(ids.count) rated " + String(repeating: "★", count: r))
        lib.endSelection()
    }

    private func add(_ variant: String) async {
        let ids = ordered(lib.selected)
        if await lib.addToPhone(ids, variant: variant, api: app.api) {
            flash("\(ids.count) added — syncing")
            lib.endSelection()
        } else if let e = lib.error { flash(e) }
    }

    private func remove() async {
        let ids = ordered(lib.selected)
        if await lib.removeFromPhone(ids, api: app.api) {
            flash("\(ids.count) removed — syncing")
            lib.endSelection()
        } else if let e = lib.error { flash(e) }
    }

    private func flash(_ s: String) { toast = s }
}

/// An action of the selection bar: its name under its icon, five of them side by side on the
/// smallest iPhone.
private struct BarLabel: View {
    let title: String
    let icon: String

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 18)).frame(height: 22)
            Text(title).font(.custom("Helvetica Neue", size: 11).weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity).contentShape(Rectangle())
    }
}
