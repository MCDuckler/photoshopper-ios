import SwiftUI
import UniformTypeIdentifiers

/// A source to review, for navigation.
struct ImportTarget: Identifiable, Hashable {
    let source: ImportSource
    var id: ObjectIdentifier { ObjectIdentifier(source) }
    static func == (a: ImportTarget, b: ImportTarget) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

/// Import ▸ where from, and what is importing.
struct ImportHubView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject private var engine = ImportEngine.shared
    @ObservedObject private var cams = CameraBrowser.shared
    @Environment(\.dismiss) private var dismiss
    @State private var picking = false
    @State private var target: ImportTarget?
    @State private var openBatch: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(cams.sources, id: \.self) { s in
                        Button { target = ImportTarget(source: s) } label: {
                            Label(s.title, systemImage: s.symbol)
                        }
                    }
                    if cams.sources.isEmpty {
                        Theme.meta(cams.denied
                            ? "Access to cards and cameras is off: Settings › Privacy › Files and Folders / Photoshopper3000."
                            : "Plug in an SD card reader or the camera (USB-C or Lightning). It shows up here.")
                    }
                } header: { Text("Card reader & camera") }
                Section {
                    Button { picking = true } label: { Label("Choose a folder or files…", systemImage: "folder") }
                } footer: {
                    Text("Anything Files can open: the SD card, a USB drive, iCloud Drive, a network share. Only .ARW files are imported.")
                }
                if !engine.batches.isEmpty {
                    Section("Imports") {
                        ForEach(engine.batches) { b in
                            NavigationLink(value: b.id) { ImportBatchRow(batch: b) }
                        }
                    }
                }
            }
            .navigationTitle("Import")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.folder, UTType(filenameExtension: "arw") ?? .item],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result, !urls.isEmpty { target = ImportTarget(source: FilesSource(urls: urls)) }
            }
            .navigationDestination(item: $target) { t in
                ImportReviewView(source: t.source) { bid in
                    target = nil
                    openBatch = bid
                }
            }
            .navigationDestination(for: String.self) { bid in ImportBatchView(batchID: bid) }
            .navigationDestination(item: $openBatch) { bid in ImportBatchView(batchID: bid) }
            .task { await cams.requestAndStart() }
        }
    }
}

struct ImportBatchRow: View {
    let batch: ImportBatch

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(batch.folder ?? batch.label ?? batch.sourceTitle).font(.custom("Helvetica Neue", size: 14).weight(.medium)).lineLimit(1)
                Spacer()
                Theme.meta(stateText)
            }
            if batch.state == .running || batch.state == .paused {
                ProgressView(value: batch.progress).tint(Theme.red)
            }
            Theme.meta(summary)
        }
        .padding(.vertical, 2)
    }

    private var stateText: String {
        switch batch.state {
        case .running: return "\(Int(batch.progress * 100)) %"
        case .paused: return "Paused"
        case .finished: return "Done"
        case .cancelled: return "Cancelled"
        }
    }

    private var summary: String {
        var parts = ["\(batch.count(.done)) of \(batch.items.count - batch.count(.duplicate) - batch.count(.skipped)) imported"]
        if batch.count(.duplicate) > 0 { parts.append("\(batch.count(.duplicate)) already there") }
        if batch.count(.failed) > 0 { parts.append("\(batch.count(.failed)) failed") }
        if let c = batch.cleared { parts.append("\(c) cleared from the card") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Review

/// What's on the source: new photos pre-selected, ones already in the library dimmed.
struct ImportReviewView: View {
    let source: ImportSource
    let onStarted: (String) -> Void
    @EnvironmentObject var app: AppModel
    @State private var items: [ImportCandidate] = []
    @State private var selected: Set<String> = []
    @State private var phase = "Reading…"
    @State private var ready = false
    @State private var failed: String?
    @State private var free: Int64 = 0
    @State private var reserve: Int64 = 0
    @State private var label = ""
    @State private var albums: [Album] = []
    @State private var albumID: Int?
    @State private var newAlbum = ""
    @State private var makeAlbum = false
    @State private var cellular = Settings.importCellular
    @State private var starting = false

    private var days: [(String, [ImportCandidate])] {
        let g = Dictionary(grouping: items, by: \.day)
        return g.keys.sorted(by: >).map { ($0, g[$0]!.sorted { ($0.captureDT ?? $0.name) < ($1.captureDT ?? $1.name) }) }
    }
    private var chosen: [ImportCandidate] { items.filter { selected.contains($0.id) } }
    private var chosenBytes: Int64 { chosen.reduce(0) { $0 + $1.size } }
    private var fits: Bool { free == 0 || chosenBytes + reserve < free }

    var body: some View {
        ScrollView {
            if let failed {
                Theme.meta(failed).padding(30)
            } else if !ready {
                VStack(spacing: 12) { ProgressView(); Theme.meta(phase) }.padding(60)
            } else if items.isEmpty {
                Theme.meta("No .ARW files here.").padding(60)
            } else {
                LazyVStack(alignment: .leading, spacing: 14, pinnedViews: [.sectionHeaders]) {
                    ForEach(days, id: \.0) { day, list in
                        Section {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 4)], spacing: 4) {
                                ForEach(list) { c in cell(c) }
                            }
                        } header: { dayHeader(day, list) }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 220)
            }
        }
        .navigationTitle(source.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if ready {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Select new") { selected = Set(items.filter { !$0.inLibrary }.map(\.id)) }
                        Button("Select all") { selected = Set(items.map(\.id)) }
                        Button("Select none") { selected.removeAll() }
                    } label: { Image(systemName: "checkmark.circle") }
                }
            }
        }
        .safeAreaInset(edge: .bottom) { if ready && !items.isEmpty { footer } }
        .task { await load() }
    }

    private func dayHeader(_ day: String, _ list: [ImportCandidate]) -> some View {
        let fresh = list.filter { !$0.inLibrary }
        let all = !fresh.isEmpty && fresh.allSatisfy { selected.contains($0.id) }
        return HStack {
            Theme.label(day)
            Theme.meta("\(list.count) · \(fresh.count) new")
            Spacer()
            if !fresh.isEmpty {
                Button(all ? "Deselect" : "Select") {
                    if all { for c in fresh { selected.remove(c.id) } } else { for c in fresh { selected.insert(c.id) } }
                }
                .font(.custom("Helvetica Neue", size: 12).weight(.medium))
            }
        }
        .padding(.vertical, 6)
        .background(.bar)
    }

    private func cell(_ c: ImportCandidate) -> some View {
        let on = selected.contains(c.id)
        return Button {
            if on { selected.remove(c.id) } else { selected.insert(c.id) }
        } label: {
            SourceThumb(source: source, candidate: c)
                .aspectRatio(1, contentMode: .fill)
                .opacity(c.inLibrary && !on ? 0.35 : 1)
                .overlay(alignment: .topTrailing) {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 18)).foregroundStyle(on ? Theme.red : .white)
                        .shadow(radius: 2).padding(4)
                }
                .overlay(alignment: .bottomLeading) {
                    if c.inLibrary {
                        Text("IN LIBRARY").font(.custom("Helvetica Neue", size: 8).weight(.bold)).tracking(0.8)
                            .padding(.horizontal, 4).padding(.vertical, 2)
                            .background(.black.opacity(0.6)).foregroundStyle(.white).padding(4)
                    }
                }
        }
        .buttonStyle(.plain)
    }

    private var footer: some View {
        VStack(spacing: 10) {
            TextField("Batch name (folder: date + name)", text: $label).textFieldStyle(.roundedBorder)
            HStack {
                Menu {
                    Button("No album") { albumID = nil; makeAlbum = false }
                    Button("New album…") { albumID = nil; makeAlbum = true; if newAlbum.isEmpty { newAlbum = label } }
                    Divider()
                    ForEach(albums) { a in Button(a.name) { albumID = a.id; makeAlbum = false } }
                } label: {
                    Label(albumTitle, systemImage: "rectangle.stack.badge.plus").font(.custom("Helvetica Neue", size: 13))
                }
                Spacer()
                if !(app.api?.onLAN ?? true) {
                    Toggle("Cellular", isOn: $cellular).fixedSize().font(.custom("Helvetica Neue", size: 13))
                }
            }
            if makeAlbum {
                TextField("New album name", text: $newAlbum).textFieldStyle(.roundedBorder)
            }
            if !fits { Theme.meta("Not enough space on the server for this batch.") }
            TextButton(title: starting ? "Starting…" : "Import \(chosen.count) · \(ByteCountFormatter.string(fromByteCount: chosenBytes, countStyle: .file))", primary: true) {
                Task { await start() }
            }
            .disabled(chosen.isEmpty || starting || !fits)
        }
        .padding(14)
        .background(.regularMaterial)
    }

    private var albumTitle: String {
        if let id = albumID, let a = albums.first(where: { $0.id == id }) { return a.name }
        return makeAlbum ? "New album" : "No album"
    }

    private func load() async {
        guard items.isEmpty, let api = app.api else { return }
        do {
            var list = try await source.scan { n in phase = "Found \(n) ARW files…" }
            for i in list.indices {
                if i % 10 == 0 { phase = "Checking \(i + 1) of \(list.count)…" }
                list[i].fp = try? await source.fingerprint(list[i])
            }
            phase = "Asking the server…"
            let check = try await api.importCheck(list)
            for i in list.indices { list[i].inLibrary = list[i].fp.map { check.in_library[$0] != nil } ?? false }
            free = check.free_bytes
            reserve = check.reserve_bytes
            items = list.filter { $0.fp != nil }
            selected = Set(items.filter { !$0.inLibrary }.map(\.id))
            ImportEngine.shared.register(source, items)
            albums = (try? await api.albums()) ?? []
            ready = true
        } catch {
            failed = error.localizedDescription
        }
    }

    private func start() async {
        starting = true
        defer { starting = false }
        Settings.importCellular = cellular
        do {
            let bid = try await ImportEngine.shared.begin(
                source: source, candidates: chosen, label: label.trimmingCharacters(in: .whitespaces), folder: nil,
                albumID: albumID, newAlbum: makeAlbum && !newAlbum.isEmpty ? newAlbum : nil, cellular: cellular)
            onStarted(bid)
        } catch {
            failed = error.localizedDescription
        }
    }
}

/// A thumbnail straight from the source (embedded JPEG of the ARW).
struct SourceThumb: View {
    let source: ImportSource
    let candidate: ImportCandidate
    @State private var img: UIImage?

    var body: some View {
        GeometryReader { g in
            ZStack {
                Color.primary.opacity(0.06)
                if let img { Image(uiImage: img).resizable().scaledToFill().frame(width: g.size.width, height: g.size.height) }
            }
        }
        .clipped()
        .task(id: candidate.id) { img = await source.thumbnail(candidate) }
    }
}

// MARK: - One batch

struct ImportBatchView: View {
    let batchID: String
    @ObservedObject private var engine = ImportEngine.shared
    @State private var confirmClear = false
    @State private var confirmCancel = false
    @State private var clearing: String?
    @State private var message: String?

    var body: some View {
        if let b = engine.batch(batchID) {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        if let f = b.folder { Text(f).font(.custom("Helvetica Neue", size: 17).weight(.bold)) }
                        ProgressView(value: b.progress).tint(Theme.red)
                        Theme.meta("\(ByteCountFormatter.string(fromByteCount: b.sentBytes, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: b.totalBytes, countStyle: .file))" + (b.albumName.map { " · album \($0)" } ?? ""))
                        if b.unstaged > 0 && b.state == .running {
                            Theme.meta(engine.hasSource(b) ? "Copying from \(b.sourceTitle) — keep it connected (\(b.unstaged) to go)."
                                                            : "Reconnect \(b.sourceTitle) to copy the remaining \(b.unstaged).")
                        } else if b.state == .running {
                            Theme.meta("Everything is copied: the card can be removed. Uploads continue in the background.")
                        }
                        if let e = b.error { Text(e).foregroundStyle(Theme.red).font(.custom("Helvetica Neue", size: 12)) }
                        if let message { Theme.meta(message) }
                        if let clearing { Theme.meta(clearing) }
                    }
                }
                Section {
                    switch b.state {
                    case .running: Button("Pause") { engine.pause(b.id) }
                    case .paused: Button("Resume") { engine.resume(b.id) }
                    default: EmptyView()
                    }
                    if b.count(.failed) > 0 {
                        Button("Retry \(b.count(.failed)) failed") { Task { await engine.retryFailed(b.id) } }
                    }
                    if let folder = b.folder, b.count(.done) > 0 {
                        Button("Show in Library") {
                            AppModel.shared.libraryScope = .folder(folder)
                            AppModel.shared.tab = .library
                        }
                    }
                    if b.state == .finished && engine.hasSource(b) && (engine.source(b)?.canDelete ?? false) && b.cleared == nil {
                        Button("Clear imported photos from \(b.sourceTitle)…", role: .destructive) { confirmClear = true }
                            .disabled(clearing != nil)
                    }
                    if b.state == .running || b.state == .paused {
                        Button("Cancel import", role: .destructive) { confirmCancel = true }
                    } else {
                        Button("Remove from list") { engine.remove(b.id) }
                    }
                }
                Section("Files") {
                    ForEach(b.items) { it in
                        HStack {
                            Image(systemName: icon(it.state)).foregroundStyle(it.state == .failed ? Theme.red : .secondary).frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(it.name).font(.custom("Helvetica Neue", size: 13))
                                if let e = it.error { Theme.meta(e) }
                            }
                            Spacer()
                            if it.state == .uploading {
                                Theme.meta("\(Int(Double(it.sent) / Double(max(it.size, 1)) * 100)) %")
                            } else {
                                Theme.meta(label(it.state))
                            }
                        }
                    }
                }
            }
            .navigationTitle(b.sourceTitle)
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog("Delete from \(b.sourceTitle)?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Delete verified photos", role: .destructive) { Task { await clear(b) } }
            } message: {
                Text("Only photos the server holds byte for byte (checked with a full checksum) are deleted. Everything else stays on the card.")
            }
            .confirmationDialog("Cancel this import?", isPresented: $confirmCancel, titleVisibility: .visible) {
                Button("Cancel import", role: .destructive) { Task { await engine.cancel(b.id) } }
            } message: { Text("Photos already imported stay in the library.") }
        } else {
            Theme.meta("This import is gone.")
        }
    }

    private func clear(_ b: ImportBatch) async {
        clearing = "Checking…"
        do {
            let r = try await engine.clearCard(b.id) { s in clearing = s }
            message = "Deleted \(r.deleted) from the card" + (r.kept > 0 ? ", kept \(r.kept) that couldn't be verified" : "") + "."
        } catch { message = error.localizedDescription }
        clearing = nil
    }

    private func icon(_ s: ImportItemState) -> String {
        switch s {
        case .waiting: return "clock"
        case .staging: return "arrow.down.doc"
        case .staged: return "tray.full"
        case .uploading: return "arrow.up.circle"
        case .done: return "checkmark.circle.fill"
        case .duplicate, .skipped: return "equal.circle"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private func label(_ s: ImportItemState) -> String {
        switch s {
        case .waiting: return "Waiting"
        case .staging: return "Copying"
        case .staged: return "Queued"
        case .uploading: return "Uploading"
        case .done: return "Done"
        case .duplicate: return "Already there"
        case .skipped: return "Skipped"
        case .failed: return "Failed"
        }
    }
}
