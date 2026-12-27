import SwiftUI

/// Auto on a selection, and matching photos to one of them. The engine works the recipes out,
/// photos of a series together; they are saved from here, and one undo takes all of them back.
@MainActor
final class BatchAuto: ObservableObject {
    static let shared = BatchAuto()

    /// A saved edit as it was: nil = none.
    private struct Old { let id: String; let edit: (recipe: JSONValue, presetID: Int?)?; let new: JSONValue }

    /// What is going on, or how it went.
    @Published private(set) var says: String?
    @Published private(set) var running = false
    @Published private var olds: [Old] = []
    var canUndo: Bool { !running && !olds.isEmpty }
    /// Undoing runs through.
    @Published private(set) var canStop = false
    /// Asked to stop. What is being saved is finished first, so that undo knows all of it.
    @Published private(set) var stopping = false
    private var hide: Task<Void, Never>?

    private static func photos(_ n: Int) -> String { n == 1 ? "1 photo" : "\(n) photos" }

    /// `like`: the photo the others get their look from.
    func start(_ ids: [String], lightOnly: Bool = false, like: String? = nil, api: API) {
        let ids = ids.filter { $0 != like }
        guard !running, !ids.isEmpty else { return }
        canStop = true
        begin(like == nil ? "Adjusting \(Self.photos(ids.count))…" : "Matching \(Self.photos(ids.count))…")
        Task { await run(ids, lightOnly: lightOnly, like: like, api: api) }
    }

    func stop() { stopping = true }

    func dismiss() { guard !running else { return }; hide?.cancel(); says = nil; olds = [] }

    private func begin(_ s: String) {
        hide?.cancel()
        running = true
        stopping = false
        olds = []
        says = s
    }

    private func end(_ s: String, good: Bool = true) {
        running = false
        says = s
        if good { Haptics.success() } else { Haptics.warn() }
        hide?.cancel()
        hide = Task {
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            if !Task.isCancelled { dismiss() }
        }
    }

    private func run(_ ids: [String], lightOnly: Bool, like: String?, api: API) async {
        var left = 0
        do {
            var job = try await api.autoMany(ids, lightOnly: lightOnly, like: like)
            var missed = 0
            while job.state == "running" || job.state == "pending" {
                if stopping {
                    let id = job.id
                    Task { await api.autoCancel(id) }
                    return end("Stopped, nothing changed", good: false)
                }
                says = "\(like == nil ? "Adjusting" : "Matching")… \(job.done ?? 0) of \(ids.count)"
                try? await Task.sleep(nanoseconds: 400_000_000)
                do { job = try await api.autoJob(job.id); missed = 0 }
                catch {
                    // the engine may be busy, or the way to it changing
                    missed += 1
                    if missed > 15 { throw error }
                }
            }
            guard job.state == "done" else { return end("Auto didn't work: \(job.error ?? job.state)", good: false) }
            left = job.errored ?? 0
            let new = (job.items ?? []).compactMap { i in i.recipe.map { (id: i.id, recipe: $0) } }
            says = "Saving…"
            let failed = await save(new, api: api)
            let rest = left > 0 ? "; \(Self.photos(left)) couldn't be read" : ""
            if let failed { return end("Stopped after \(Self.photos(olds.count)): \(failed)", good: false) }
            if olds.isEmpty { return end("Nothing to change" + rest) }
            end((like == nil ? "Adjusted " : "Matched ") + Self.photos(olds.count) + rest)
        } catch {
            end("Auto didn't work: \(error.localizedDescription)", good: false)
        }
    }

    /// Saves four at a time; an error ends it, what was saved is in `olds`.
    private func save(_ new: [(id: String, recipe: JSONValue)], api: API) async -> String? {
        for from in stride(from: 0, to: new.count, by: 4) {
            if stopping { return "you stopped it" }
            let four = new[from..<min(from + 4, new.count)]
            let went = await withTaskGroup(of: Result<Old?, Error>.self, returning: [Result<Old?, Error>].self) { g in
                for n in four { g.addTask { await Self.save(n.id, n.recipe, api: api) } }
                var all: [Result<Old?, Error>] = []
                for await r in g { all.append(r) }
                return all
            }
            var failed: String?
            for r in went {
                switch r {
                case .success(let o): if let o { olds.append(o) }
                case .failure(let e): failed = e.localizedDescription
                }
            }
            if let failed { return failed }
        }
        return nil
    }

    /// One photo; what it had before, or nil when that was the same.
    private nonisolated static func save(_ id: String, _ recipe: JSONValue, api: API) async -> Result<Old?, Error> {
        do {
            let old = try await api.edit(id)
            if let old, Recipe(server: old.recipe) == Recipe(server: recipe) { return .success(nil) }
            let at = try await api.putEdit(id, recipe: recipe, presetID: nil)
            await Outbox.shared.announce(.edited(id, true, at))
            return .success(Old(id: id, edit: old, new: recipe))
        } catch { return .failure(error) }
    }

    /// Everything back as it was, but for photos edited again since.
    func undo(api: API) {
        guard canUndo else { return }
        let all = olds
        canStop = false
        begin("Undoing…")
        Task {
            var back = 0, kept = 0
            do {
                for o in all {
                    let now = try await api.edit(o.id)
                    guard let now, Recipe(server: now.recipe) == Recipe(server: o.new) else { kept += 1; continue }
                    if let e = o.edit {
                        let at = try await api.putEdit(o.id, recipe: e.recipe, presetID: e.presetID)
                        Outbox.shared.announce(.edited(o.id, true, at))
                    } else {
                        try await api.deleteEdit(o.id)
                        Outbox.shared.announce(.edited(o.id, false, 0))
                    }
                    back += 1
                }
                end("\(Self.photos(back)) back as before" + (kept > 0 ? "; \(kept) edited since" : ""))
            } catch {
                olds = Array(all.dropFirst(back + kept))
                end("Undid \(back) of \(all.count): \(error.localizedDescription)", good: false)
            }
        }
    }
}

/// How a run on the selection stands, with its undo. Lies over the photos' lower edge.
struct BatchAutoBar: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject private var batch = BatchAuto.shared

    var body: some View {
        Group { if let says = batch.says { bar(says) } }
            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: batch.says != nil)
    }

    private func bar(_ says: String) -> some View {
        HStack(spacing: 14) {
            if batch.running { ProgressView().controlSize(.small).tint(Color(uiColor: .systemBackground)) }
            Text(says).font(.custom("Helvetica Neue", size: 13).weight(.medium)).monospacedDigit().lineLimit(2)
            Spacer(minLength: 0)
            if batch.running {
                if batch.canStop { Button("Stop") { batch.stop() }.bold().disabled(batch.stopping) }
            } else {
                if batch.canUndo, let api = app.api { Button("Undo") { batch.undo(api: api) }.bold() }
                Button { batch.dismiss() } label: { Image(systemName: "xmark").font(.system(size: 12, weight: .bold)).padding(8).contentShape(Rectangle()).padding(-8) }
                    .accessibilityLabel("Close")
            }
        }
        .font(.custom("Helvetica Neue", size: 13))
        .buttonStyle(.plain)
        .foregroundStyle(Color(uiColor: .systemBackground))
        .padding(.horizontal, 16).frame(minHeight: 46)
        .background(Color.primary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .frame(maxWidth: 480)
        .padding(.horizontal, 12)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// Which of the selected photos the others should look like.
struct MatchSheet: View {
    let photos: [PhotoItem]
    let pick: (String) -> Void
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Theme.meta("Tap the photo that looks right. The other \(photos.count - 1) get its look, each with the exposure that suits it. Their crops stay.")
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 4)], spacing: 4) {
                        ForEach(photos) { p in
                            Button { dismiss(); pick(p.id) } label: {
                                Color.clear.aspectRatio(1, contentMode: .fit)
                                    .overlay { RemoteImage(request: app.api?.thumb(p)) }
                                    .clipped().contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(p.filename ?? "Photo")
                            .accessibilityIdentifier("match to")
                        }
                    }
                }
                .padding(12)
            }
            .navigationTitle("Match to Which Photo?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}
