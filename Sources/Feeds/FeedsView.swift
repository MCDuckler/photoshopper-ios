import SwiftUI

/// Feeds in the Albums tab, each as its first nine posts.
struct FeedsView: View {
    var query = ""
    @Binding var add: AddRequest?
    @EnvironmentObject var app: AppModel
    @ObservedObject private var store = FeedStore.shared
    @State private var naming = false
    @State private var newName = ""
    @State private var renaming: BoardInfo?
    @State private var deleting: BoardInfo?
    @State private var toast: String?

    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 260), spacing: 14, alignment: .top)]

    var body: some View {
        dialogs
            .task { await store.load(app.api) }
            .onChange(of: add) { _, a in
                guard a == .feed else { return }
                add = nil
                newName = ""
                naming = true
            }
    }

    private var found: [BoardInfo] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? store.feeds : store.feeds.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    private var list: some View {
        ScrollView {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 18) {
                ForEach(found) { f in card(f) }
            }
            .padding(16)
            if found.isEmpty && !store.feeds.isEmpty { Theme.meta("No feed is called that.").padding(40) }
        }
        .refreshable { await store.load(app.api) }
        .overlay { if store.feeds.isEmpty { empty } }
        .toast($toast)
    }

    private var dialogs: some View {
        list
            .alert("New Instagram feed", isPresented: $naming) {
                TextField("Account name", text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Create") { let n = newName; Task { await create(n) } }
            }
            .alert("Rename feed", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Rename") { if let f = renaming { let n = newName; Task { await store.rename(f, n, api: app.api) } } }
            }
            .confirmationDialog("Delete feed?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                Button("Delete Feed", role: .destructive) { if let f = deleting { Task { await store.delete(f, api: app.api) } } }
            } message: { Text("The photos stay in the library.") }
    }

    private var empty: some View {
        VStack(spacing: 12) {
            if let e = store.error { Theme.meta(e).multilineTextAlignment(.center) }
            else if !store.loaded { ProgressView() }
            else {
                Star().fill(Theme.red).frame(width: 18, height: 18)
                Theme.meta("Try out an Instagram profile: pick photos, put them in order, see the grid and the posts.").multilineTextAlignment(.center)
                Button("New Feed") { newName = ""; naming = true }.buttonStyle(.bordered).tint(Theme.red)
            }
        }
        .padding(40)
    }

    private func card(_ f: BoardInfo) -> some View {
        let n = f.posts ?? 0
        return Button { app.show(.feed(f.id, f.name)) } label: {
            VStack(alignment: .leading, spacing: 6) {
                FeedCover(ids: f.cover_ids ?? [])
                Text(f.name).font(.custom("Helvetica Neue", size: 14).weight(.bold)).lineLimit(1)
                Theme.meta("\(n) post\(n == 1 ? "" : "s")")
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(f.name), \(n) posts")
        .accessibilityAddTraits(.isButton)
        .contextMenu {
            Button { newName = f.name; renaming = f } label: { Label("Rename…", systemImage: "pencil") }
            Button(role: .destructive) { deleting = f } label: { Label("Delete…", systemImage: "trash") }
        }
    }

    private func create(_ name: String) async {
        do {
            let f = try await store.create(name, api: app.api)
            app.show(.feed(f.id, f.name))
        } catch { toast = error.localizedDescription }
    }
}

/// The first nine posts, small.
struct FeedCover: View {
    let ids: [String]
    @EnvironmentObject var app: AppModel

    var body: some View {
        VStack(spacing: 1) {
            ForEach(0..<3, id: \.self) { row in
                HStack(spacing: 1) { ForEach(0..<3, id: \.self) { col in cell(row * 3 + col) } }
            }
        }
        .aspectRatio(FeedRatio.thumb, contentMode: .fit)
    }

    private func cell(_ i: Int) -> some View {
        Color.primary.opacity(0.06)
            .overlay { if i < ids.count { RemoteImage(request: app.api?.imageRequest("/api/photos/\(ids[i])/thumb?size=512")) } }
            .clipped()
    }
}

/// Puts photos in a feed, or a new one.
struct FeedPicker: View {
    let photoIDs: [String]
    var onDone: (String) -> Void = { _ in }
    @EnvironmentObject var app: AppModel
    @ObservedObject private var store = FeedStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if let error { Text(error).foregroundStyle(Theme.red).font(.footnote) }
                Button { add(nil) } label: { Label("New Feed", systemImage: "plus").foregroundStyle(Theme.red) }
                ForEach(store.feeds) { f in
                    Button { add(f) } label: {
                        HStack { Text(f.name).foregroundStyle(.primary); Spacer(); Text("\(f.photos ?? 0)").foregroundStyle(.secondary).monospacedDigit() }
                    }
                }
            }
            .disabled(busy)
            .overlay { if busy { ProgressView() } }
            .navigationTitle(photoIDs.count == 1 ? "Add to Feed" : "Add \(photoIDs.count) to Feed")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .task { await store.load(app.api) }
    }

    private func add(_ f: BoardInfo?) {
        busy = true
        Task {
            do {
                let msg = try await store.add(photoIDs, to: f, api: app.api)
                Haptics.success()
                onDone(msg)
                dismiss()
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}
