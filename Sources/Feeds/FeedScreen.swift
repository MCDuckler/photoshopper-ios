import SwiftUI

/// A feed, full screen: the profile grid as Instagram shows it, or the posts to scroll through,
/// over the photos not placed yet.
struct FeedScreen: View {
    @EnvironmentObject var app: AppModel
    @StateObject private var s: BoardSession
    @StateObject private var viewerLib = LibraryModel(fixed: true)
    @ObservedObject private var outbox = BoardOutbox.shared
    @Environment(\.dismiss) private var dismiss
    /// The post the scrolling view opened at; nil: the grid.
    @State private var reading: String?
    @State private var selecting = false
    @State private var showTray = true
    @State private var pickAlbum = false
    @State private var naming = false
    @State private var newName = ""
    @State private var crop: CropTarget?
    @State private var addToAlbum: AddTarget?
    @State private var viewer: ViewerTarget?

    struct CropTarget: Identifiable { let post: String; let shot: String; var id: String { post } }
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
    }

    // MARK: layout

    private var stage: some View {
        let posts = s.feedPosts, tray = s.feedTray
        return VStack(spacing: 0) {
            phone(posts, tray)
                .toast($s.toast, bottom: 16)
            if !s.sel.isEmpty { Hairline(); bar(posts, tray) }
            if showTray || !tray.isEmpty { strip(tray) }
        }
        .background(Color(uiColor: .secondarySystemBackground))
    }

    /// As wide as a phone, also on the iPad.
    private func phone(_ posts: [FeedPost], _ tray: [FeedShot]) -> some View {
        ZStack {
            grid(posts, tray)
            if let at = reading {
                FeedPosts(posts: posts, photos: s.photos, api: app.api, name: s.name, start: at, back: { show(nil) }) { p, x in actions(p, x) }
                    .transition(.move(edge: .trailing))
            }
        }
        .frame(maxWidth: 440, maxHeight: .infinity)
        .background(FeedInk.bg)
        .clipped()
    }

    private func grid(_ posts: [FeedPost], _ tray: [FeedShot]) -> some View {
        let profile = FeedProfile(name: s.name, posts: posts.count, rename: { newName = s.name; naming = true }, add: { pickAlbum = true })
        return FeedGrid(posts: posts, photos: s.photos, api: app.api, selecting: selecting, selected: s.sel, profile: profile,
                        tap: { id in if selecting { mark(id) } else { show(id) } },
                        menu: { p in actions(p, nil) },
                        drop: { ids, before in
                            s.feedChange { $0.feedPlace(ids, before: before) }
                            endSelection()
                            return s.feedPosts
                        })
            .overlay(alignment: .top) { empty(posts, tray).padding(.top, FeedProfile.height + 50) }
    }

    @ViewBuilder private func empty(_ posts: [FeedPost], _ tray: [FeedShot]) -> some View {
        if posts.isEmpty {
            VStack(spacing: 10) {
                if s.loading { ProgressView() }
                else if tray.isEmpty {
                    Theme.meta("Nothing here yet.")
                    Button("Photos from an Album…") { pickAlbum = true }.buttonStyle(.bordered).tint(Theme.red)
                } else {
                    Theme.meta("Hold a photo and drag it up here, or")
                    Button("Place All \(tray.count)") { place(tray.map(\.id)) }.buttonStyle(.bordered).tint(Theme.red)
                }
            }
        }
    }

    private var sheets: some View {
        dialogs
            .fullScreenCover(item: $viewer) { t in
                PhotoViewer(lib: viewerLib, index: t.id) { s.toast = $0 }.environmentObject(app)
            }
            .sheet(item: $crop) { c in FeedCropSheet(s: s, id: c.post, shot: c.shot) }
            .sheet(item: $addToAlbum) { t in AlbumPicker(photoIDs: t.photos) { s.toast = $0 }.environmentObject(app) }
    }

    private var dialogs: some View {
        stage
            .alert("Rename feed", isPresented: $naming) {
                TextField("Name", text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Rename") { let n = newName; Task { await s.rename(n) } }
            }
            .sheet(isPresented: $pickAlbum) {
                TraySourceSheet(title: "Photos from an Album", none: false) { id in
                    guard let id else { return }
                    showTray = true
                    Task { await s.feedAdd(album: id) }
                }
            }
    }

    // MARK: toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Close") { dismiss() }.font(.custom("Helvetica Neue", size: 13).weight(.medium))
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
            Menu { feedMenu } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("Feed")
        }
    }

    private var subtitle: String {
        let n = s.feedPosts.count, waiting = s.feedTray.count
        var t = "\(n) post\(n == 1 ? "" : "s")"
        if waiting > 0 { t += " · \(waiting) not placed" }
        if outbox.pending > 0, app.route == .offline { t += " · not sent yet" }
        return t
    }

    @ViewBuilder private var feedMenu: some View {
        Section {
            Button { show(nil); selecting = true } label: { Label("Select Posts", systemImage: "checkmark.circle") }
            Button { pickAlbum = true } label: { Label("Photos from an Album…", systemImage: "rectangle.stack") }
            Toggle(isOn: $showTray) { Label("Photos Not Placed", systemImage: "tray") }
        }
        Section {
            Menu {
                ForEach(FeedRatio.allCases) { r in
                    Button(r.label) { s.feedShape(r, Set(s.feedPosts.map(\.id))) }
                }
            } label: { Label("Shape of All Posts", systemImage: "aspectratio") }
            Button { newName = s.name; naming = true } label: { Label("Rename…", systemImage: "pencil") }
        }
    }

    // MARK: doing things

    private func show(_ post: String?) {
        withAnimation(.easeOut(duration: 0.25)) { reading = post }
        endSelection()
    }

    private func mark(_ id: String) {
        Haptics.tick()
        if s.sel.contains(id) { s.sel.remove(id) } else { s.sel.insert(id) }
    }

    private func endSelection() {
        selecting = false
        s.sel = []
    }

    private func place(_ ids: [String]) {
        s.feedChange { $0.feedPlace(ids) }
        endSelection()
        Haptics.success()
    }

    private func takeOff(_ ids: Set<String>) {
        s.feedChange { $0.feedTakeOff(ids) }
        endSelection()
        Haptics.tick()
        if s.feedPosts.isEmpty { reading = nil }
    }

    /// What a post's menu offers. `shot`: the photo of it that shows (in the scrolling view).
    private func actions(_ p: FeedPost, _ shot: FeedShot?) -> [[FeedAction]] {
        let one = shot ?? p.shots[0]
        var look = [FeedAction(title: "Shape", symbol: "aspectratio", children: FeedRatio.allCases.map { r in
            FeedAction(title: r.label, symbol: "", on: r == p.ratio) { s.feedShape(r, [p.id]) }
        })]
        look.append(FeedAction(title: "Crop…", symbol: "crop") { crop = CropTarget(post: p.id, shot: one.id) })
        look.append(FeedAction(title: "View Photo", symbol: "arrow.up.left.and.arrow.down.right") { view(one.photo) })
        var out = [look]
        if p.shots.count > 1 {
            var several: [FeedAction] = []
            if let shot, let i = p.shots.firstIndex(of: shot) {
                if i > 0 {
                    several.append(FeedAction(title: "Show This Photo First", symbol: "arrow.left.to.line") { s.feedChange { $0.feedSlide(shot.id, to: 0) } })
                    several.append(FeedAction(title: "Move Photo Left", symbol: "arrow.left") { s.feedChange { $0.feedSlide(shot.id, to: i - 1) } })
                }
                if i + 1 < p.shots.count {
                    several.append(FeedAction(title: "Move Photo Right", symbol: "arrow.right") { s.feedChange { $0.feedSlide(shot.id, to: i + 1) } })
                }
                several.append(FeedAction(title: "Take This Photo Out", symbol: "minus.circle") { s.feedChange { $0.feedTakeOut(shot.id) } })
            }
            several.append(FeedAction(title: "Split into Single Posts", symbol: "square.split.2x1") { s.feedChange { $0.feedSplit(p.id) } })
            out.append(several)
        }
        var rest = [FeedAction(title: "Add to Album…", symbol: "rectangle.stack.badge.plus") { addToAlbum = AddTarget(photos: p.shots.map(\.photo)) }]
        if shot == nil { rest.insert(FeedAction(title: "Select", symbol: "checkmark.circle") { selecting = true; mark(p.id) }, at: 0) }
        out.append(rest)
        out.append([FeedAction(title: "Back to Not Placed", symbol: "tray.and.arrow.down", destructive: true) { takeOff([p.id]) }])
        return out
    }

    /// The photo itself, whole, among all of the feed's.
    private func view(_ photo: String) {
        let list = (s.feedPosts.flatMap(\.shots) + s.feedTray).compactMap { s.photos[$0.photo] }
        guard let i = list.firstIndex(where: { $0.id == photo }) else { return }
        viewerLib.show(list)
        viewer = ViewerTarget(id: i)
    }

    // MARK: what is picked

    private func bar(_ posts: [FeedPost], _ tray: [FeedShot]) -> some View {
        let picked = posts.filter { s.sel.contains($0.id) }
        let loose = tray.map(\.id).filter(s.sel.contains)
        return HStack(spacing: 0) {
            Button { endSelection() } label: { icon("xmark", "\(s.sel.count) picked") }
            Rectangle().fill(Theme.hair).frame(width: 1, height: 30)
            if !loose.isEmpty { Button { place(loose) } label: { icon("arrow.up.square", "Place") } }
            if s.sel.count > 1 {
                Button { s.feedChange { $0.feedCarousel(s.sel) }; endSelection(); Haptics.success() } label: { icon("square.fill.on.square.fill", "One Post") }
            }
            if !picked.isEmpty {
                Menu {
                    ForEach(FeedRatio.allCases) { r in Button(r.label) { s.feedShape(r, s.sel) } }
                } label: { icon("aspectratio", "Shape") }
            }
            Button { addToAlbum = AddTarget(photos: s.items.feedPhotoIDs(s.sel)) } label: { icon("rectangle.stack.badge.plus", "Album") }
            Button { takeOff(s.sel) } label: { icon(picked.isEmpty ? "trash" : "tray.and.arrow.down", picked.isEmpty ? "Remove" : "Not Placed") }
        }
        .buttonStyle(.plain)
        .background(.bar)
    }

    private func icon(_ name: String, _ label: String) -> some View {
        VStack(spacing: 3) {
            Image(systemName: name).font(.system(size: 18)).frame(height: 22)
            Text(label).font(.custom("Helvetica Neue", size: 9)).lineLimit(1)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 7).contentShape(Rectangle())
    }

    // MARK: photos not placed

    @ViewBuilder private func strip(_ tray: [FeedShot]) -> some View {
        Hairline()
        VStack(spacing: 6) {
            HStack(spacing: 16) {
                Theme.label(tray.isEmpty ? "All placed" : "Not placed · \(tray.count)")
                Spacer()
                Button("Add…") { pickAlbum = true }.accessibilityLabel("Add photos from an album")
                if !tray.isEmpty {
                    Button("Place All") { place(tray.map(\.id)) }.foregroundStyle(Theme.red)
                    Button { withAnimation(.easeOut(duration: 0.2)) { showTray.toggle() } } label: { Image(systemName: showTray ? "chevron.down" : "chevron.up") }
                        .accessibilityLabel(showTray ? "Hide the photos" : "Show the photos")
                }
            }
            .font(.custom("Helvetica Neue", size: 13).weight(.medium))
            .padding(.horizontal, 14)
            if showTray, !tray.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 4) { ForEach(tray) { x in cell(x, tray) } }.padding(.horizontal, 14)
                }
                .frame(height: 74)
            }
        }
        .padding(.vertical, 8)
        .background(.bar)
    }

    @ViewBuilder private func cell(_ x: FeedShot, _ tray: [FeedShot]) -> some View {
        if let p = s.photos[x.photo] {
            let on = s.sel.contains(x.id)
            PhotoCell(item: p, api: app.api, onPhone: false, selecting: on, selected: on)
                .frame(width: 74 * min(2, max(0.5, p.aspect)), height: 74)
                .contentShape(Rectangle())
                .onTapGesture {
                    // picking photos for the grid: it has to be in sight
                    if reading != nil { withAnimation(.easeOut(duration: 0.25)) { reading = nil } }
                    mark(x.id)
                    selecting = !s.sel.isEmpty
                }
                .onDrag {
                    let ids = on ? tray.map(\.id).filter(s.sel.contains) : [x.id]
                    return NSItemProvider(object: (FeedGrid.dragPrefix + ids.joined(separator: ",")) as NSString)
                }
                .accessibilityLabel(p.filename ?? "Photo")
                .accessibilityIdentifier("tray photo")
                .accessibilityAddTraits(on ? .isSelected : [])
        }
    }
}
