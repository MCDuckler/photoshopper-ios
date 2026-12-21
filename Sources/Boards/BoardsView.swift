import SwiftUI

/// The Boards tab: free boards, and the albums that have one.
struct BoardsView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject private var store = BoardStore.shared
    @State private var naming = false
    @State private var newName = ""
    @State private var renaming: BoardInfo?
    @State private var deleting: BoardInfo?
    @State private var pickAlbum = false
    @State private var toast: String?

    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 260), spacing: 14)]

    var body: some View {
        NavigationStack {
            dialogs
                .navigationTitle("Boards")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button { newName = ""; naming = true } label: { Label("New Board…", systemImage: "plus") }
                            Button { pickAlbum = true } label: { Label("Board of an Album…", systemImage: "rectangle.stack") }
                        } label: { Image(systemName: "plus") }
                            .accessibilityLabel("New board")
                    }
                }
        }
        .task { await store.load(app.api) }
    }

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !store.free.isEmpty { section("Boards", store.free) }
                if !store.ofAlbums.isEmpty { section("Album boards", store.ofAlbums) }
            }
            .padding(16)
        }
        .refreshable { await store.load(app.api) }
        .overlay { if store.boards.isEmpty { empty } }
        .toast($toast)
    }

    private var dialogs: some View {
        list
            .alert("New board", isPresented: $naming) {
                TextField("Name", text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Create") { let n = newName; Task { await create(n) } }
            }
            .alert("Rename board", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Rename") { if let b = renaming { let n = newName; Task { await store.rename(b, n, api: app.api) } } }
            }
            .confirmationDialog("Delete board?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                Button("Delete Board", role: .destructive) { if let b = deleting { Task { await store.delete(b, api: app.api) } } }
            } message: { Text(deleting?.album_id == nil ? "The photos stay in the library." : "The arrangement goes; the album and its photos stay.") }
            .sheet(isPresented: $pickAlbum) {
                TraySourceSheet { id in
                    guard let a = AlbumStore.shared.albums.first(where: { $0.id == id }) else { return }
                    app.show(.album(a.id, a.name), afterSheet: true)
                }
            }
    }

    private var empty: some View {
        VStack(spacing: 12) {
            if let e = store.error { Theme.meta(e).multilineTextAlignment(.center) }
            else if !store.loaded { ProgressView() }
            else {
                Star().fill(Theme.red).frame(width: 18, height: 18)
                Theme.meta("Lay photos out, sort them by hand, and turn the result into an album order.").multilineTextAlignment(.center)
                Button("New Board") { newName = ""; naming = true }.buttonStyle(.bordered).tint(Theme.red)
            }
        }
        .padding(40)
    }

    private func section(_ title: String, _ boards: [BoardInfo]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Theme.label(title)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 18) {
                ForEach(boards) { b in card(b) }
            }
        }
        .padding(.bottom, 12)
    }

    private func card(_ b: BoardInfo) -> some View {
        Button { app.show(b.target) } label: {
            VStack(alignment: .leading, spacing: 6) {
                RemoteImage(request: b.cover_id.flatMap { id in app.api?.imageRequest("/api/photos/\(id)/thumb?size=512") })
                    .aspectRatio(1.4, contentMode: .fit)
                Text(b.name).font(.custom("Helvetica Neue", size: 14).weight(.bold)).lineLimit(1)
                Theme.meta("\(b.photos ?? 0) photo\(b.photos == 1 ? "" : "s")")
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if b.album_id == nil { Button { newName = b.name; renaming = b } label: { Label("Rename…", systemImage: "pencil") } }
            Button(role: .destructive) { deleting = b } label: { Label("Delete…", systemImage: "trash") }
        }
    }

    private func create(_ name: String) async {
        do {
            let b = try await store.create(name, api: app.api)
            app.show(.board(b.id, b.name))
        } catch { toast = error.localizedDescription }
    }
}

/// Puts photos on a free board, or a new one.
struct BoardPicker: View {
    let photoIDs: [String]
    var onDone: (String) -> Void = { _ in }
    @EnvironmentObject var app: AppModel
    @ObservedObject private var store = BoardStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if let error { Text(error).foregroundStyle(Theme.red).font(.footnote) }
                Button { add(nil) } label: { Label("New Board", systemImage: "plus").foregroundStyle(Theme.red) }
                ForEach(store.free) { b in
                    Button { add(b) } label: {
                        HStack { Text(b.name).foregroundStyle(.primary); Spacer(); Text("\(b.photos ?? 0)").foregroundStyle(.secondary).monospacedDigit() }
                    }
                }
            }
            .disabled(busy)
            .overlay { if busy { ProgressView() } }
            .navigationTitle(photoIDs.count == 1 ? "Add to Board" : "Add \(photoIDs.count) to Board")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .task { await store.load(app.api) }
    }

    private func add(_ b: BoardInfo?) {
        busy = true
        Task {
            do {
                let msg = try await store.add(photoIDs, to: b, api: app.api)
                Haptics.success()
                onDone(msg)
                dismiss()
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}
