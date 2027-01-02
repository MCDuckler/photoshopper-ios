import SwiftUI

/// A face, round.
struct FaceImage: View {
    @EnvironmentObject var app: AppModel
    let face: Int?
    let size: CGFloat

    var body: some View {
        ZStack {
            Color.primary.opacity(0.07)
            Image(systemName: "person.fill").font(.system(size: size * 0.4)).foregroundStyle(.secondary)
            if let face { RemoteImage(request: app.api?.face(face), placeholder: false) }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

/// On top of the albums: the people with the most photos, and the way to all of them.
struct PeopleStrip: View {
    let go: (PlaceRoute) -> Void
    @ObservedObject private var people = PeopleStore.shared
    @ObservedObject private var store = LibraryStore.shared

    var body: some View {
        let shown = people.shown
        if !shown.isEmpty || people.progress.busy {
            VStack(alignment: .leading, spacing: 0) {
                Button { go(.people) } label: {
                    HStack(spacing: 10) {
                        Theme.label("People")
                        if !shown.isEmpty { Theme.meta(shown.count.formatted()) }
                        Spacer(minLength: 0)
                        Theme.meta("All")
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    }
                    .frame(height: 38)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("All people")
                if shown.isEmpty {
                    if let l = people.progress.line { Theme.meta(l).padding(.bottom, 12) }
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(shown.prefix(24)) { p in
                                Button { go(.place(.person(p.id, p.name ?? "This Person"))) } label: {
                                    VStack(spacing: 5) {
                                        FaceImage(face: p.cover, size: 64)
                                        Text(p.name ?? " ").font(.custom("Helvetica Neue", size: 12)).lineLimit(1)
                                    }
                                    .frame(width: 70)
                                }
                                .buttonStyle(.plain)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(p.name ?? "Somebody without a name")
                                .accessibilityAddTraits(.isButton)
                            }
                        }
                        .padding(.horizontal, 12)
                    }
                    .frame(height: 86)
                    .padding(.horizontal, -12)
                    .padding(.bottom, 8)
                }
            }
        }
    }
}

/// Everyone: those with a name, then those who still need one.
struct PeopleView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject private var people = PeopleStore.shared
    @ObservedObject private var store = LibraryStore.shared
    @State private var naming: Person?
    @State private var all = false
    @State private var hiddenToo = false
    @State private var working = false
    @State private var toast: String?

    /// People without a name shown at once.
    private static let some = 60

    var body: some View {
        let list = people.people.filter { (hiddenToo || !$0.hidden) && people.count($0) > 0 }
        let named = list.filter { $0.name != nil }, new = list.filter { $0.name == nil }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let l = people.progress.line { progress(l) }
                question
                if !named.isEmpty {
                    heading("People", named.count)
                    grid(named)
                }
                if !new.isEmpty {
                    heading("Who is this?", new.count)
                    grid(all ? new : Array(new.prefix(Self.some)))
                    if !all, new.count > Self.some {
                        Chip(title: "Show \(new.count - Self.some) more") { all = true }
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 20)
        }
        .overlay {
            if list.isEmpty {
                Theme.meta(people.progress.busy ? "The first people show up after a few hundred photos."
                           : people.progress.on ? "Nobody is on three photos or more yet." : "Turn on People in Photos on the computer.")
                    .multilineTextAlignment(.center).padding(40)
            }
        }
        .navigationTitle("People")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if people.undoable != nil {
                        Button { run("Undone") { try await people.undo() } } label: { Label("Undo Last Change", systemImage: "arrow.uturn.backward") }
                    }
                    Toggle("Show Hidden People", isOn: $hiddenToo)
                } label: { Image(systemName: "ellipsis") }
                    .accessibilityLabel("More")
            }
        }
        .toast($toast)
        .sheet(item: $naming) { p in NamePersonSheet(person: p) { _ in Haptics.success() } }
        .refreshable { await people.load(); await people.loadPairs() }
        .task {
            await people.load()
            await people.loadPairs()
            // how far it is, while this is open
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { return }
                guard people.progress.busy else { continue }
                await people.load()
                if !people.progress.busy { await people.loadPairs() }
            }
        }
    }

    private func heading(_ s: String, _ n: Int) -> some View {
        HStack(spacing: 10) { Theme.label(s); Theme.meta(n.formatted()) }.frame(height: 42)
    }

    private func progress(_ s: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Theme.meta(s)
            if people.progress.busy {
                ProgressView(value: Double(people.progress.done), total: Double(max(1, people.progress.total))).tint(Theme.red)
            }
        }
        .padding(.top, 12)
    }

    private func grid(_ list: [Person]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 100, maximum: 150), spacing: 10, alignment: .top)], spacing: 16) {
            ForEach(list) { p in card(p) }
        }
        .padding(.bottom, 10)
    }

    private func card(_ p: Person) -> some View {
        VStack(spacing: 3) {
            Button { app.albumsPath.append(.place(.person(p.id, p.name ?? "This Person"))) } label: {
                FaceImage(face: p.cover, size: 92).opacity(p.hidden ? 0.45 : 1)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Photos of \(p.name ?? "somebody without a name")")
            .padding(.bottom, 3)
            Button { naming = p } label: {
                Text(p.name ?? "Add name").font(.custom("Helvetica Neue", size: 14).weight(.bold)).lineLimit(1)
                    .foregroundStyle(p.name == nil ? Theme.red : .primary)
                    .frame(maxWidth: .infinity).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Text(people.count(p).formatted()).font(.custom("Helvetica Neue", size: 12)).foregroundStyle(.secondary).monospacedDigit()
        }
        .contextMenu {
            Button { naming = p } label: { Label(p.name == nil ? "Add Name…" : "Change Name…", systemImage: "person.text.rectangle") }
            Button { run(p.hidden ? "Shown again" : "Hidden") { try await people.hide(p.id, !p.hidden) } } label: {
                Label(p.hidden ? "Show Again" : "Hide", systemImage: p.hidden ? "eye" : "eye.slash")
            }
        }
    }

    // MARK: one or two?

    @ViewBuilder private var question: some View {
        if let q = People.question(people.pairs, people.people, count: { people.count($0) }) {
            VStack(spacing: 12) {
                Text("Is this the same person?").font(.custom("Helvetica Neue", size: 16).weight(.bold))
                HStack(alignment: .top, spacing: 28) { asked(q.a); asked(q.b) }
                HStack(spacing: 10) {
                    answer("No", filled: false) { run(nil) { try await people.apart(q.pair) } }
                    answer("Same person", filled: true) {
                        let s = People.stays(q.a, q.b)
                        run("They are one person now") { try await people.merge(s.from, into: s.into) }
                    }
                }
                .disabled(working)
            }
            .padding(14)
            .frame(maxWidth: 460)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .frame(maxWidth: .infinity)
            .padding(.top, 12)
        }
    }

    private func asked(_ p: Person) -> some View {
        Button { app.albumsPath.append(.place(.person(p.id, p.name ?? "This Person"))) } label: {
            VStack(spacing: 5) {
                FaceImage(face: p.cover, size: 88)
                Theme.meta(p.name ?? "\(people.count(p).formatted()) photos")
            }
        }
        .buttonStyle(.plain)
    }

    private func answer(_ s: String, filled: Bool, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Text(s).font(.custom("Helvetica Neue", size: 14).weight(.bold))
                .frame(maxWidth: .infinity).padding(.vertical, 11)
                .foregroundStyle(filled ? Color.white : Color.primary)
                .background(filled ? Theme.red : Color.primary.opacity(0.07), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func run(_ done: String?, _ work: @escaping () async throws -> Void) {
        guard !working else { return }
        working = true
        Task {
            defer { working = false }
            do { try await work(); Haptics.tick(); if let done { toast = done } } catch { toast = error.localizedDescription }
        }
    }
}

/// Gives somebody a name, or says who of the others they are.
struct NamePersonSheet: View {
    let person: Person
    /// Who it is now (another one after "same person").
    let done: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var people = PeopleStore.shared
    @State private var text: String
    @State private var taken: Int?
    @State private var working = false
    @State private var error: String?
    @FocusState private var typing: Bool

    init(person: Person, done: @escaping (Int) -> Void) {
        self.person = person
        self.done = done
        _text = State(initialValue: person.name ?? "")
    }

    private var name: String { text.trimmingCharacters(in: .whitespaces) }

    private var others: [Person] {
        let rest = people.people.filter { $0.id != person.id && $0.name != nil && !$0.hidden }
        return name.isEmpty || name == person.name ? rest : People.search(name, rest)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 14) {
                        FaceImage(face: person.cover, size: 96)
                        TextField("Name", text: $text)
                            .font(.custom("Helvetica Neue", size: 18))
                            .multilineTextAlignment(.center)
                            .textInputAutocapitalization(.words).autocorrectionDisabled()
                            .submitLabel(.done)
                            .focused($typing)
                            .onSubmit(save)
                    }
                    .frame(maxWidth: .infinity)
                    if let error { Text(error).foregroundStyle(Theme.red) }
                }
                if !others.isEmpty {
                    Section("Or is it one of these?") {
                        ForEach(others.prefix(30)) { p in
                            Button { same(p.id) } label: {
                                HStack(spacing: 12) {
                                    FaceImage(face: p.cover, size: 36)
                                    Text(p.name ?? "")
                                    Spacer(minLength: 0)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .disabled(working)
            .navigationTitle(person.name == nil ? "Who Is This?" : "Name")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { Button("Done", action: save).disabled(working) }
            }
            .onAppear { typing = person.name == nil }
            .confirmationDialog("There is a \(name) already. Is it the same person?", isPresented: Binding(get: { taken != nil }, set: { if !$0 { taken = nil } }), titleVisibility: .visible) {
                Button("Same Person") { if let t = taken { same(t) } }
                Button("Two People Called \(name)") { rename(anyway: true) }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func save() {
        if name == (person.name ?? "") { dismiss() } else { rename(anyway: false) }
    }

    private func rename(anyway: Bool) {
        work {
            switch try await people.rename(person.id, name, anyway: anyway) {
            case .done: return person.id
            case .taken(let by): taken = by; return nil
            }
        }
    }

    private func same(_ other: Int) { work { try await people.merge(person.id, into: other); return other } }

    /// `f` says who it is now; nil: there is a question first.
    private func work(_ f: @escaping () async throws -> Int?) {
        guard !working else { return }
        working = true
        error = nil
        Task {
            defer { working = false }
            do { if let now = try await f() { done(now); dismiss() } } catch { self.error = error.localizedDescription }
        }
    }
}
