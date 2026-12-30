import SwiftUI

/// One photo on the wall: swipe to browse, rate, toggle "on the phone".
struct PhotoViewer: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var lib: LibraryModel
    @State private var index: Int
    /// The list as it was when this opened: photos rated out of the filter or added meanwhile
    /// don't move the one on screen.
    @State private var ids: [String]
    let flash: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var drag: CGSize = .zero
    @State private var zoom: CGFloat = 1
    @State private var busy = false
    @State private var albumFor: PickerTarget?
    @State private var editing: EditorTarget?
    @State private var info: PickerTarget?
    @State private var denoise: PickerTarget?
    @State private var boardFor: PickerTarget?
    @State private var feedFor: PickerTarget?
    @State private var export: ExportTarget?
    @State private var said: String?

    init(lib: LibraryModel, index: Int, flash: @escaping (String) -> Void) {
        self.lib = lib
        self.flash = flash
        _index = State(initialValue: index)
        _ids = State(initialValue: lib.items.map(\.id))
    }

    private var item: PhotoItem? { ids.indices.contains(index) ? lib.photo(ids[index]) : nil }

    /// The photo was deleted, hidden or restored: on to its neighbour.
    private func settle(_ id: String) {
        if let p = lib.photo(id), lib.belongs(p) { return }
        guard let i = ids.firstIndex(of: id) else { return }
        ids.remove(at: i)
        if index >= ids.count { index = max(0, ids.count - 1) }
        if ids.isEmpty { dismiss() }
    }

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()
            if let item {
                VStack(spacing: 0) {
                    header(item)
                    Spacer(minLength: 8)
                    RemoteImage(request: app.api?.preview(item), fill: false)
                        .background(Color.white)
                        .padding(10)
                        .background(Color.white)
                        .shadow(color: .black.opacity(0.15), radius: 10, y: 2)
                        .aspectRatio(item.aspect, contentMode: .fit)
                        .scaleEffect(zoom)
                        .offset(x: drag.width, y: max(0, drag.height))
                        .padding(.horizontal, 16)
                        .gesture(swipe)
                        .simultaneousGesture(MagnificationGesture().onChanged { zoom = max(1, min(4, $0)) }.onEnded { _ in withAnimation { zoom = 1 } })
                        .onTapGesture(count: 2) { withAnimation { zoom = zoom > 1 ? 1 : 2.5 } }
                    Spacer(minLength: 8)
                    footer(item)
                }
                .onAppear { prefetch() }
                .onChange(of: index) { _, _ in prefetch() }
                .sheet(item: $info) { t in PhotoInfoSheet(lib: lib, id: t.id).environmentObject(app) }
                .sheet(item: $denoise) { t in DenoiseSheet(ids: [t.id]) { flash($0) }.environmentObject(app) }
                .sheet(item: $boardFor) { t in BoardPicker(photoIDs: [t.id]) { flash($0) }.environmentObject(app) }
                .sheet(item: $feedFor) { t in FeedPicker(photoIDs: [t.id]) { flash($0) }.environmentObject(app) }
                .sheet(item: $albumFor) { t in AlbumPicker(photoIDs: [t.id]) { flash($0) }.environmentObject(app) }
                .fullScreenCover(item: $export) { t in
                    if let api = app.api { ExportScreen(api: api, photos: t.photos) { said = $0 } }
                }
                .fullScreenCover(item: $editing) { t in
                    if let api = app.api { EditorView(api: api, items: t.items, index: t.index).environmentObject(app) }
                }
            }
        }
        .toast($said, bottom: 130)
        // the photo left this list (hidden, deleted, here or elsewhere): next one, or close
        .onChange(of: lib.revision) { _, _ in if ids.indices.contains(index) { settle(ids[index]) } }
    }

    private func header(_ p: PhotoItem) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text((p.filename ?? "").uppercased()).font(.custom("Helvetica Neue", size: 12).weight(.bold)).tracking(1.2)
                Text([p.captureDate?.formatted(date: .abbreviated, time: .shortened), p.camera, "\(index + 1) / \(ids.count)"].compactMap { $0 }.joined(separator: "  ·  "))
                    .font(.custom("Helvetica Neue", size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button { exportNow(p) } label: { Image(systemName: "square.and.arrow.up") }
                .accessibilityLabel("Export")
                .padding(.trailing, 14)
            Button { edit(p) } label: { Image(systemName: "slider.horizontal.3") }
                .accessibilityLabel("Edit")
                .padding(.trailing, 14)
            Button { Task { await favorite(p) } } label: {
                Image(systemName: p.isFavorite ? "heart.fill" : "heart").foregroundStyle(p.isFavorite ? Theme.red : .primary)
            }
            .accessibilityLabel(p.isFavorite ? "Unfavourite" : "Favourite")
            .padding(.trailing, 14)
            Menu {
                Button { info = PickerTarget(id: p.id) } label: { Label("Info", systemImage: "info.circle") }
                Button { albumFor = PickerTarget(id: p.id) } label: { Label("Add to Album…", systemImage: "rectangle.stack.badge.plus") }
                Button { boardFor = PickerTarget(id: p.id) } label: { Label("Add to Board…", systemImage: "square.on.square.dashed") }
                Button { feedFor = PickerTarget(id: p.id) } label: { Label("Add to Instagram Feed…", systemImage: "square.grid.3x3") }
                Button { denoise = PickerTarget(id: p.id) } label: { Label("Denoise…", systemImage: "wand.and.stars") }
                if lib.scope == .deleted {
                    Button { Task { if await lib.restore([p.id], api: app.api) { flash("Restored"); settle(p.id) } } } label: {
                        Label("Restore", systemImage: "arrow.uturn.backward")
                    }
                } else {
                    Button { Task { if await lib.setFlags([p.id], hidden: !(p.hidden ?? false), api: app.api) { flash(p.hidden == true ? "Unhidden" : "Hidden"); settle(p.id) } } } label: {
                        Label(p.hidden == true ? "Unhide" : "Hide", systemImage: p.hidden == true ? "eye" : "eye.slash")
                    }
                    Button(role: .destructive) { Task { await trash(p) } } label: { Label("Delete", systemImage: "trash") }
                }
            } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("More")
                .padding(.trailing, 14)
            Button("Close") { dismiss() }.font(.custom("Helvetica Neue", size: 13).weight(.medium))
        }
        .padding(.horizontal, 20).padding(.top, 12)
    }

    private func footer(_ p: PhotoItem) -> some View {
        let onPhone = lib.phoneIDs.contains(p.id)
        return VStack(spacing: 14) {
            HStack(spacing: 14) {
                Button { rate(p, p.rating == -1 ? 0 : -1) } label: {
                    Image(systemName: "xmark").font(.system(size: 17, weight: .semibold)).foregroundStyle(p.rating == -1 ? Theme.red : .secondary)
                }
                ForEach(1...5, id: \.self) { n in
                    Button { rate(p, p.rating == n ? 0 : n) } label: {
                        Image(systemName: p.rating >= n ? "star.fill" : "star").font(.system(size: 19)).foregroundStyle(p.rating >= n ? Theme.red : .secondary)
                    }
                }
            }
            Button { Task { await togglePhone(p, onPhone) } } label: {
                PhoneStateLabel(id: p.id, selected: onPhone)
                .frame(maxWidth: .infinity).padding(.vertical, 13)
                .foregroundStyle(onPhone ? Theme.red : .white)
                .background(onPhone ? Color.clear : Theme.red)
                .overlay(Rectangle().stroke(Theme.red, lineWidth: 1))
            }
            .disabled(busy)
        }
        .padding(.horizontal, 20).padding(.bottom, 16)
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { v in if zoom == 1 { drag = v.translation } }
            .onEnded { v in
                defer { withAnimation(.spring(response: 0.25)) { drag = .zero } }
                guard zoom == 1 else { return }
                if v.translation.height > 140 && abs(v.translation.width) < 80 { dismiss(); return }
                if v.translation.width < -70, index < ids.count - 1 { index += 1 }
                else if v.translation.width > 70, index > 0 { index -= 1 }
            }
    }

    private func prefetch() {
        guard let api = app.api else { return }
        for j in [index + 1, index - 1, index + 2] where ids.indices.contains(j) {
            if let p = lib.photo(ids[j]) { ImageLoader.shared.prefetch(api.preview(p)) }
        }
    }

    private func exportNow(_ p: PhotoItem) {
        guard let api = app.api else { return }
        export = ExportTarget(photos: [ExportPhoto(id: p.id) { await ImageLoader.shared.image(api.preview(p)) }])
    }

    private func edit(_ p: PhotoItem) {
        let all = ids.compactMap { lib.photo($0) }
        editing = EditorTarget(items: all, index: all.firstIndex { $0.id == p.id } ?? 0)
    }

    private func favorite(_ p: PhotoItem) async {
        UISelectionFeedbackGenerator().selectionChanged()
        _ = await lib.setFlags([p.id], favorite: !p.isFavorite, api: app.api)
        settle(p.id)
    }

    private func trash(_ p: PhotoItem) async {
        switch await lib.trash([p.id], api: app.api) {
        case .done: flash("Moved to Recently Deleted"); settle(p.id)
        case .published: flash("In a published gallery: delete it from the Library selection to confirm")
        case .failed: flash(lib.error ?? "Delete failed")
        }
    }

    private func rate(_ p: PhotoItem, _ r: Int) {
        UISelectionFeedbackGenerator().selectionChanged()
        Outbox.shared.rate([p.id], r)
    }

    private func togglePhone(_ p: PhotoItem, _ onPhone: Bool) async {
        busy = true
        defer { busy = false }
        let ok = onPhone ? await lib.removeFromPhone([p.id], api: app.api) : await lib.addToPhone([p.id], variant: "full", api: app.api)
        if ok {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }
}
