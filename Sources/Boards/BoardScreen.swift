import SwiftUI
import UIKit

/// A board, full screen: the canvas, the tray of photos not on it yet, and either the tools or
/// what can be done with the selection.
struct BoardScreen: View {
    @EnvironmentObject var app: AppModel
    @StateObject private var s: BoardSession
    @StateObject private var viewerLib = LibraryModel(fixed: true)
    @ObservedObject private var outbox = BoardOutbox.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var viewer: ViewerTarget?
    @State private var contents = false
    @State private var showTray = UserDefaults.standard.object(forKey: "boardTray") as? Bool ?? true
    @State private var traySel: Set<String> = []
    @State private var pickSource = false
    @State private var naming = false
    @State private var newName = ""
    @State private var confirmOrder = false
    @State private var confirmRemove = false
    @State private var share: ShareBatch?
    @State private var addToAlbum: AddTarget?
    @State private var frameAlbums: FrameAlbums?

    struct AddTarget: Identifiable { let id = UUID(); let photos: [String] }

    init(_ target: BoardTarget) { _s = StateObject(wrappedValue: BoardSession(target)) }

    var body: some View {
        NavigationStack {
            sheets
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(.visible, for: .navigationBar)
                .toolbar { toolbar }
        }
        .task {
            await s.open()
            await LibraryStore.shared.open()
        }
        .onDisappear { s.saveCache(); Task { await BoardOutbox.shared.flush() } }
        .onChange(of: s.gone) { _, g in if g { dismiss() } }
        .onChange(of: s.tool) { _, _ in s.canvas?.endEditing(true) }
    }

    // MARK: layout (in pieces: one long chain is too much for the type checker)

    private var stage: some View {
        VStack(spacing: 0) {
            BoardCanvas(session: s, openPhoto: open)
                .overlay { empty }
                .overlay(alignment: .top) { busy }
                .toast($s.toast, bottom: 16)
            if s.editing == nil {
                if showTray && s.sel.isEmpty { tray }
                Hairline()
                if s.sel.isEmpty { tools } else { SelectionBar(s: s, open: open) { addToAlbum = AddTarget(photos: $0) } }
            }
        }
        .ignoresSafeArea(.keyboard)
        .background(keys)
    }

    private var sheets: some View {
        dialogs
            .fullScreenCover(item: $viewer) { t in
                PhotoViewer(lib: viewerLib, index: t.id) { s.toast = $0 }.environmentObject(app)
            }
            .sheet(isPresented: $contents) { BoardContents(s: s) }
            .sheet(item: $frameAlbums) { p in FrameAlbumsSheet(plan: p) { Task { await s.makeFrameAlbums(p) } } }
            .sheet(item: $share) { b in ShareSheet(items: b.urls).ignoresSafeArea() }
            .sheet(isPresented: $pickSource) { TraySourceSheet { id in Task { await s.setTraySource(id); setTray(true) } } }
            .sheet(item: $addToAlbum) { t in AlbumPicker(photoIDs: t.photos) { s.toast = $0 }.environmentObject(app) }
    }

    private var dialogs: some View {
        stage
            .alert("Rename board", isPresented: $naming) {
                TextField("Name", text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Rename") { let n = newName; Task { await s.rename(n) } }
            }
            .confirmationDialog("Use the board's order for the album?", isPresented: $confirmOrder, titleVisibility: .visible) {
                Button("Set Album Order") { Task { await s.applyOrder() } }
            } message: { Text(orderText) }
            .confirmationDialog("Take \(s.unplaced.count) photos out of the album?", isPresented: $confirmRemove, titleVisibility: .visible) {
                Button("Remove \(s.unplaced.count) from Album", role: .destructive) { s.removeUnplaced() }
            } message: { Text("Everything still in the tray leaves the album. The photos stay in the library.") }
    }

    private var orderText: String {
        var t = "Photos follow the board: row by row, left to right, one frame after the other."
        let n = s.unplaced.count
        if n > 0 { t += " \(n) not on the board come at the end." }
        let live = AlbumStore.shared.albums.first { $0.id == s.albumID }?.published ?? 0
        if live > 0 { t += " This album has a published gallery, which changes with it." }
        return t
    }

    @ViewBuilder private var empty: some View {
        if s.items.all.isEmpty {
            VStack(spacing: 10) {
                if s.loading { ProgressView() } else {
                    Star().fill(Theme.red).frame(width: 18, height: 18)
                    if !s.unplaced.isEmpty {
                        Theme.meta("Drag photos up from the tray, or")
                        Button("Place All \(s.unplaced.count)") { s.placeAll() }.buttonStyle(.bordered).tint(Theme.red)
                    } else if s.albumID == nil {
                        Theme.meta("An empty board.")
                        Button("Photos from an Album…") { pickSource = true }.buttonStyle(.bordered).tint(Theme.red)
                    } else {
                        Theme.meta("This album has no photos yet.")
                    }
                }
            }
        }
    }

    @ViewBuilder private var busy: some View {
        if let w = s.working {
            HStack(spacing: 8) { ProgressView(); Theme.meta(w) }
                .padding(.horizontal, 14).padding(.vertical, 9).background(.bar).padding(.top, 10)
        }
    }

    /// Opens the viewer on the board's photos, in the order the board reads.
    private func open(_ photo: String) {
        let list = s.photosInOrder
        guard let i = list.firstIndex(where: { $0.id == photo }) else { return }
        viewerLib.show(list)
        viewer = ViewerTarget(id: i)
    }

    private func setTray(_ on: Bool) {
        withAnimation(.easeOut(duration: 0.2)) { showTray = on }
        UserDefaults.standard.set(on, forKey: "boardTray")
    }

    // MARK: toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Close") { s.canvas?.endEditing(true); dismiss() }
                .font(.custom("Helvetica Neue", size: 13).weight(.medium))
        }
        ToolbarItem(placement: .principal) {
            VStack(spacing: 1) {
                Text(s.name.uppercased()).font(.custom("Helvetica Neue", size: 12).weight(.bold)).tracking(1.4).lineLimit(1)
                Text(subtitle).font(.custom("Helvetica Neue", size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button { s.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }.disabled(!s.canUndo)
                Button { s.redo() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }.disabled(!s.canRedo)
            } label: { Image(systemName: "arrow.uturn.backward") } primaryAction: { s.undo() }
                .disabled(!s.canUndo && !s.canRedo)
                .accessibilityLabel("Undo")
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu { boardMenu } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("Board")
        }
    }

    private var subtitle: String {
        let n = s.items.photoIDs.count
        var t = "\(n) photo\(n == 1 ? "" : "s")"
        if s.albumID != nil, !s.unplaced.isEmpty { t += " · \(s.unplaced.count) in tray" }
        if outbox.pending > 0, app.route == .offline { t += " · not sent yet" }
        return t
    }

    @ViewBuilder private var boardMenu: some View {
        Section {
            Button { s.canvas?.showAll(animated: true) } label: { Label("Show Everything", systemImage: "arrow.up.left.and.down.right.magnifyingglass") }
            Button { contents = true } label: { Label("Contents & Find…", systemImage: "list.bullet.indent") }
        }
        Section {
            SortMenu(s: s)
            ArrangeMenu(s: s)
            Button { s.selectAll() } label: { Label("Select All", systemImage: "checkmark.circle") }
        }
        if s.albumID != nil { albumMenu }
        Section {
            Button { Task { frameAlbums = await s.planFrameAlbums() } } label: { Label("Albums from Frames…", systemImage: "rectangle.stack.badge.plus") }
            Menu {
                Button("Picture (PNG)") { export("png") }
                Button("Picture (JPEG)") { export("jpg") }
                Button("PDF") { export("pdf") }
            } label: { Label("Share Board", systemImage: "square.and.arrow.up") }
        }
        Section {
            Menu {
                Picker("Background", selection: Binding(get: { s.bg }, set: { s.setBackground($0) })) {
                    Text("Plain").tag("plain")
                    Text("Dots").tag("dots")
                    Text("Grid").tag("grid")
                }
                Toggle("Snap to Neighbours", isOn: $s.snapping)
                Toggle("Overview", isOn: $s.minimap)
                Toggle("Tray", isOn: Binding(get: { showTray }, set: { setTray($0) }))
            } label: { Label("View", systemImage: "eye") }
            if s.albumID == nil {
                Button { pickSource = true } label: { Label("Tray: Photos from Album…", systemImage: "tray") }
                Button { newName = s.name; naming = true } label: { Label("Rename…", systemImage: "pencil") }
            }
        }
    }

    @ViewBuilder private var albumMenu: some View {
        Section("Album") {
            Button { confirmOrder = true } label: { Label("Set Album Order from Board…", systemImage: "arrow.up.arrow.down") }
                .disabled(s.items.photoIDs.isEmpty)
            if s.orderMode == "manual" {
                Button { Task { await s.useDateOrder() } } label: { Label("Back to Date Order", systemImage: "calendar") }
            }
            Button(role: .destructive) { confirmRemove = true } label: { Label("Remove Unplaced from Album…", systemImage: "minus.circle") }
                .disabled(s.unplaced.isEmpty || s.items.photoIDs.isEmpty)
        }
    }

    private func export(_ format: String) {
        Task { if let u = await s.export(format, dark: scheme == .dark) { share = ShareBatch(urls: [u]) } }
    }

    // MARK: tools

    private var tools: some View {
        HStack(spacing: 0) {
            ForEach(BoardTool.allCases) { t in
                Button { s.tool = s.tool == t ? .select : t } label: {
                    VStack(spacing: 3) {
                        Image(systemName: t.symbol).font(.system(size: 18)).frame(height: 22)
                        Text(t.label).font(.custom("Helvetica Neue", size: 9))
                    }
                    .foregroundStyle(s.tool == t ? Theme.red : .primary)
                    .frame(maxWidth: .infinity).padding(.vertical, 7).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(t.label)
                .accessibilityAddTraits(s.tool == t ? .isSelected : [])
            }
        }
        .frame(maxWidth: 560).frame(maxWidth: .infinity)
        .background(.bar)
    }

    // MARK: tray

    @ViewBuilder private var tray: some View {
        let waiting = s.unplaced
        if !waiting.isEmpty {
            Hairline()
            VStack(spacing: 6) {
                HStack(spacing: 14) {
                    Theme.label(traySel.isEmpty ? "Not on the board · \(waiting.count)" : "\(traySel.count) picked")
                    Spacer()
                    if !traySel.isEmpty {
                        Button("Clear") { traySel = [] }
                        Button("Place") { place(waiting) }.foregroundStyle(Theme.red)
                    } else {
                        Button("Place All") { s.placeAll() }.foregroundStyle(Theme.red)
                    }
                    Button { setTray(false) } label: { Image(systemName: "chevron.down") }.accessibilityLabel("Hide the tray")
                }
                .font(.custom("Helvetica Neue", size: 13).weight(.medium))
                .padding(.horizontal, 14)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 4) {
                        ForEach(waiting) { p in trayCell(p) }
                    }
                    .padding(.horizontal, 14)
                }
                .frame(height: 74)
            }
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    private func trayCell(_ p: PhotoItem) -> some View {
        let on = traySel.contains(p.id)
        return PhotoCell(item: p, api: app.api, onPhone: false, selecting: on, selected: on)
            .frame(width: 74 * min(2, max(0.5, p.aspect)), height: 74)
            .contentShape(Rectangle())
            .onTapGesture {
                Haptics.tick()
                if on { traySel.remove(p.id) } else { traySel.insert(p.id) }
            }
            .onDrag {
                let ids = on ? s.unplaced.map(\.id).filter { traySel.contains($0) } : [p.id]
                DispatchQueue.main.async { traySel = [] }
                return NSItemProvider(object: (BoardCanvasView.dragPrefix + ids.joined(separator: ",")) as NSString)
            }
            .accessibilityLabel(p.filename ?? "Photo")
            .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func place(_ waiting: [PhotoItem]) {
        s.place(waiting.map(\.id).filter { traySel.contains($0) }, at: s.canvas?.middle ?? s.items.freeSpot, centred: true)
        traySel = []
    }

    // MARK: keyboard (iPad)

    private var keys: some View {
        ZStack {
            key("Undo", "z", .command) { s.undo() }
            key("Redo", "z", [.command, .shift]) { s.redo() }
            key("Select All", "a", .command) { s.selectAll() }
            key("Duplicate", "d", .command) { s.duplicate() }
            key("Group", "g", .command) { s.group() }
            key("Find", "f", .command) { contents = true }
            key("Show Everything", "0", .command) { s.canvas?.showAll(animated: true) }
            key("Delete", .delete, []) { s.deleteSelection() }
            key("Clear Selection", .escape, []) { s.clearSelection() }
        }
        .opacity(0)
        .disabled(s.editing != nil)
        .accessibilityHidden(true)
    }

    private func key(_ title: String, _ k: KeyEquivalent, _ mods: EventModifiers, _ go: @escaping () -> Void) -> some View {
        Button(title, action: go).keyboardShortcut(k, modifiers: mods)
    }
}

// MARK: - Menus

struct SortMenu: View {
    @ObservedObject var s: BoardSession
    var body: some View {
        Menu {
            ForEach(BoardSortKey.allCases, id: \.self) { k in Button(k.label) { Task { await s.sort(by: k) } } }
        } label: { Label("Sort into Frames", systemImage: "square.grid.3x1.below.line.grid.1x2") }
    }
}

struct ArrangeMenu: View {
    @ObservedObject var s: BoardSession
    var body: some View {
        Menu {
            Button { s.arrange(.grid) } label: { Label("Grid", systemImage: "square.grid.2x2") }
            Button { s.arrange(.rows) } label: { Label("Rows", systemImage: "rectangle.grid.1x2") }
            Button { s.arrange(.pile) } label: { Label("Pile", systemImage: "square.stack") }
            Divider()
            Button { s.arrange(.rows, by: .date) } label: { Label("By Date", systemImage: "calendar") }
            Button { s.arrange(.rows, by: .rating) } label: { Label("By Rating", systemImage: "star") }
            if s.sel.count > 1 {
                Menu("Align") {
                    ForEach(BoardAlign.allCases, id: \.self) { a in Button { s.align(a) } label: { Label(a.label, systemImage: a.symbol) } }
                }
            }
        } label: { Label("Arrange", systemImage: "square.grid.2x2") }
    }
}

/// What can be done with the selection; scrolls sideways where it doesn't fit.
struct SelectionBar: View {
    @ObservedObject var s: BoardSession
    let open: (String) -> Void
    let addToAlbum: ([String]) -> Void

    var body: some View {
        let sel = s.selected
        let photos = sel.compactMap(\.photo_id)
        HStack(spacing: 0) {
            Button { s.clearSelection() } label: { icon("xmark", "\(sel.count) selected") }
                .buttonStyle(.plain)
            Rectangle().fill(Theme.hair).frame(width: 1, height: 30)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    Button { s.multi.toggle() } label: { icon(s.multi ? "checkmark.circle.fill" : "checkmark.circle", "Add More", on: s.multi) }
                    if !photos.isEmpty { photoButtons(photos) }
                    if sel.count == 1, let it = sel.first, it.kind.editable {
                        Button { s.canvas?.edit(it.id) } label: { icon("pencil", it.kind == .frame ? "Title" : "Edit") }
                    }
                    Menu { ArrangeMenu(s: s); if !photos.isEmpty { SortMenu(s: s) } } label: { icon("square.grid.2x2", "Arrange") }
                    colours(sel)
                    grouping(sel)
                    Menu { order(photos) } label: { icon("square.3.layers.3d", "Order") }
                    Button { s.duplicate() } label: { icon("plus.square.on.square", "Duplicate") }
                    Button { s.deleteSelection() } label: { icon("trash", s.albumID != nil && !photos.isEmpty ? "To Tray" : "Delete") }
                }
                .buttonStyle(.plain)
            }
        }
        .background(.bar)
    }

    @ViewBuilder private func photoButtons(_ photos: [String]) -> some View {
        if photos.count == 1 { Button { open(photos[0]) } label: { icon("arrow.up.left.and.arrow.down.right", "Open") } }
        Menu {
            ForEach((1...5).reversed(), id: \.self) { n in Button(String(repeating: "★", count: n)) { s.rate(n) } }
            Button("Clear rating") { s.rate(0) }
            Button("Reject", role: .destructive) { s.rate(-1) }
        } label: { icon("star", "Rate") }
        Button { addToAlbum(photos) } label: { icon("rectangle.stack.badge.plus", "Album") }
    }

    @ViewBuilder private func colours(_ sel: [BoardItem]) -> some View {
        let tinted = sel.filter { $0.kind != .photo && $0.kind != .frame }
        if !tinted.isEmpty {
            Menu {
                ForEach(tinted.contains { $0.kind != .note } ? BoardPalette.ink : BoardPalette.notes) { c in
                    Button(c.name) { s.recolour(c.hex) }
                }
                if tinted.contains(where: { $0.kind == .shape }) {
                    Divider()
                    Button { s.setShape("rect") } label: { Label("Rectangle", systemImage: "rectangle") }
                    Button { s.setShape("ellipse") } label: { Label("Ellipse", systemImage: "circle") }
                }
            } label: { icon("paintpalette", "Colour") }
        }
    }

    @ViewBuilder private func grouping(_ sel: [BoardItem]) -> some View {
        if sel.contains(where: { $0.kind == .frame }) {
            Button { s.ungroup() } label: { icon("rectangle.on.rectangle.slash", "Ungroup") }
        } else {
            Button { s.group() } label: { icon("rectangle.dashed", "Frame") }
        }
    }

    @ViewBuilder private func order(_ photos: [String]) -> some View {
        Button { s.restack(.front) } label: { Label("Bring to Front", systemImage: "square.3.layers.3d.top.filled") }
        Button { s.restack(.forward) } label: { Label("Bring Forward", systemImage: "chevron.up") }
        Button { s.restack(.backward) } label: { Label("Send Backward", systemImage: "chevron.down") }
        Button { s.restack(.back) } label: { Label("Send to Back", systemImage: "square.3.layers.3d.bottom.filled") }
        if !photos.isEmpty {
            Divider()
            Button { s.resetSize() } label: { Label("Original Size & Crop", systemImage: "arrow.counterclockwise") }
        }
    }

    private func icon(_ name: String, _ label: String, on: Bool = false) -> some View {
        VStack(spacing: 3) {
            Image(systemName: name).font(.system(size: 18)).frame(height: 22)
            Text(label).font(.custom("Helvetica Neue", size: 9)).lineLimit(1)
        }
        .foregroundStyle(on ? Theme.red : .primary)
        .frame(minWidth: 62).padding(.vertical, 7).contentShape(Rectangle())
    }
}

// MARK: - Contents and find

/// Everything on the board in reading order, frames with what they hold; search finds names,
/// captions, keywords, cameras and text. Tap to go there.
struct BoardContents: View {
    @ObservedObject var s: BoardSession
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var rows: [BoardItem] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let all = s.items.readingOrder().compactMap { s.items[$0] }
        return q.isEmpty ? all : all.filter { s.matches($0, q) }
    }

    var body: some View {
        let rows = rows
        NavigationStack {
            List(rows) { it in
                Button { go([it.id]) } label: { row(it) }
            }
            .listStyle(.plain)
            .overlay { if rows.isEmpty { Theme.meta(query.isEmpty ? "Nothing on the board yet." : "Nothing found.") } }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Name, caption, keyword, text…")
            .navigationTitle("Contents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    if !query.isEmpty, !rows.isEmpty { Button("Select \(rows.count)") { go(Set(rows.map(\.id))) } }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func go(_ ids: Set<String>) {
        s.sel = ids
        s.multi = ids.count > 1
        dismiss()
        if ids.count == 1, let id = ids.first { s.canvas?.reveal(id) } else { s.canvas?.show(s.items.bounds(ids), animated: true) }
    }

    private func row(_ it: BoardItem) -> some View {
        HStack(spacing: 10) {
            if let p = it.photo_id.flatMap({ s.photos[$0] }) {
                RemoteImage(request: s.api?.thumb(p)).frame(width: 44, height: 32)
            } else {
                Image(systemName: it.kind == .frame ? "rectangle.dashed" : it.kind == .note ? "note.text" : it.kind == .shape ? "square.on.circle" : "textformat")
                    .foregroundStyle(Theme.red).frame(width: 44, height: 24)
            }
            Text(s.label(it)).font(.custom("Helvetica Neue", size: 14).weight(it.kind == .frame ? .bold : .regular)).lineLimit(1)
            Spacer()
            if it.kind == .frame { Text("\(s.items.children(it.id).count)").foregroundStyle(.secondary).monospacedDigit() }
            if let r = it.photo_id.flatMap({ s.photos[$0]?.rating }), r > 0 {
                Text(String(repeating: "★", count: r)).font(.system(size: 9)).foregroundStyle(.secondary)
            }
        }
        .padding(.leading, it.parent != nil && query.isEmpty ? 18 : 0)
        .contentShape(Rectangle())
    }
}

/// What the frames would become, before it happens.
struct FrameAlbumsSheet: View {
    let plan: FrameAlbums
    let make: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                let new = plan.jobs.filter { $0.album == nil }, old = plan.jobs.filter { $0.album != nil }
                if !new.isEmpty { Section("New albums") { ForEach(new) { row($0) } } }
                if !old.isEmpty { Section("Added to albums that exist") { ForEach(old) { row($0) } } }
            }
            .navigationTitle("Albums from Frames")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { Button("Make Albums") { make(); dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ j: FrameAlbum) -> some View {
        let n = j.photos.count
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(j.album?.name ?? j.title).lineLimit(1)
                Spacer()
                Text(n == 0 ? "has them all" : "\(j.album == nil ? "" : "+")\(n)").foregroundStyle(.secondary)
            }
            if (j.album?.published ?? 0) > 0, n > 0 {
                Text("Published: its online gallery gets them too").font(.custom("Helvetica Neue", size: 12)).foregroundStyle(Theme.red)
            }
        }
    }
}

/// Pick one album: whose photos wait in a board's tray, whose board to make, which to publish.
struct TraySourceSheet: View {
    var title = "Photos from Album"
    /// "None" can be picked too.
    var none = true
    /// Left out.
    var without: Set<Int> = []
    let pick: (Int?) -> Void
    @ObservedObject private var albums = AlbumStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List {
                if none && query.isEmpty { Button("None") { pick(nil); dismiss() } }
                ForEach(albums.ordered.filter { !without.contains($0.id) && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }) { a in
                    Button { pick(a.id); dismiss() } label: {
                        HStack { Text(a.name).foregroundStyle(.primary); Spacer(); Text(albums.count(a)).foregroundStyle(.secondary).monospacedDigit() }
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Albums")
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Close") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .task { await albums.load(AppModel.shared.api) }
    }
}
