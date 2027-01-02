import SwiftUI

/// An album, a folder, the favourites …: opened from a list, so with a way back.
struct PlaceView: View {
    @EnvironmentObject var app: AppModel
    @StateObject private var lib: LibraryModel
    @ObservedObject private var store = LibraryStore.shared
    @ObservedObject private var albums = AlbumStore.shared
    @ObservedObject private var people = PeopleStore.shared
    @State private var naming: Person?
    @State private var toast: String?
    @State private var searching = false
    @FocusState private var typing: Bool

    init(_ scope: Scope) { _lib = StateObject(wrappedValue: LibraryModel(scope)) }

    var body: some View {
        PhotoPane(lib: lib)
            .safeAreaInset(edge: .top, spacing: 0) {
                if !lib.selecting {
                    VStack(spacing: 0) {
                        if searching { SearchField(prompt: "Name, caption, keyword, lens…", text: $lib.search.text, focus: $typing).padding(.top, 8) }
                        FilterChips(lib: lib)
                    }
                    .frame(maxWidth: .infinity)
                    .background(.bar)
                }
            }
            .toolbar { toolbar }
            .toolbar(.visible, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle(title)
            .navigationBarBackButtonHidden(lib.selecting)
            .task { await store.sync() }
            .toast($toast)
            .sheet(item: $naming) { p in
                // brought together with someone else: their photos show from now on
                NamePersonSheet(person: p) { now in lib.scope = .person(now, people.name(now)) }
            }
    }

    /// The album may have been renamed since.
    private var title: String {
        if case .album(let id, _) = lib.scope, let a = albums.albums.first(where: { $0.id == id }) { return a.name }
        if case .person(let id, _) = lib.scope { return people.name(id) }
        return lib.scope.title
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            VStack(spacing: 1) {
                Text(lib.selecting ? "\(lib.selected.count) selected" : title).font(.custom("Helvetica Neue", size: 15).weight(.bold)).lineLimit(1)
                Text(lib.selecting ? "Tap photos to pick them" : store.line(lib.items.count)).font(.custom("Helvetica Neue", size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        if !lib.selecting {
            ToolbarItem(placement: .topBarTrailing) { FilterMenu(lib: lib) }
            ToolbarItem(placement: .topBarTrailing) { more }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button(lib.selecting ? "Done" : "Select") { if lib.selecting { lib.endSelection() } else { lib.selecting = true } }
                .font(.custom("Helvetica Neue", size: 14).weight(.medium))
        }
    }

    private var more: some View {
        Menu {
            if lib.scope != .deleted {
                Button { app.startReview(ReviewRequest(scope: lib.scope, filter: lib.filter == .any ? .unrated : lib.filter)) } label: {
                    Label("Sort These Photos", systemImage: "tray.full")
                }
            }
            if case .album(let id, _) = lib.scope {
                Button { app.show(.album(id, title)) } label: { Label("Arrange on the Board", systemImage: "square.on.square.dashed") }
            }
            if case .person(let id, _) = lib.scope {
                if let p = people[id] {
                    Button { naming = p } label: { Label(p.name == nil ? "Add Name…" : "Change Name…", systemImage: "person.text.rectangle") }
                }
                if people.undoable != nil {
                    Button { Task { do { try await people.undo(); toast = "Undone" } catch { toast = error.localizedDescription } } } label: {
                        Label("Undo Last Change to People", systemImage: "arrow.uturn.backward")
                    }
                }
            }
            Button { searching.toggle(); if searching { typing = true } else { lib.search.text = "" } } label: {
                Label(searching ? "Close Search" : "Search Here", systemImage: "magnifyingglass")
            }
        } label: { Image(systemName: "ellipsis") }
            .accessibilityLabel("More")
    }
}
