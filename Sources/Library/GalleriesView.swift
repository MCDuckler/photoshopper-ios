import SwiftUI

struct GalleryTarget: Decodable, Identifiable, Hashable {
    let id: Int
    let slug: String
    let title: String?
    let album_id: Int
    let album_name: String?
    let full_res: Bool
    let auto_sync: Bool
    let last_sync_at: Double?
    let album_count: Int?
    let live_count: Int?
    let url: String?

    var name: String { title ?? album_name ?? slug }
}

struct PublishJob: Decodable, Hashable {
    let target_id: Int?
    let state: String?
    let total: Int?
    let done: Int?
    let error: String?
    var running: Bool { state == "running" || state == "queued" }
}

private struct Items<T: Decodable>: Decodable { let items: [T] }

extension API {
    /// Photos changed since each gallery's last sync (server caches 60 s).
    func galleryChanges() async throws -> [Int: Int] {
        struct G: Decodable { let id: Int; let changed: Int? }
        let (d, _) = try await send(request("/api/activity/galleries", timeout: 60))
        return Dictionary(try JSONDecoder().decode([G].self, from: d).compactMap { g in g.changed.map { (g.id, $0) } },
                          uniquingKeysWith: { a, _ in a })
    }

    /// Galleries whose latest sync (last 24 h) failed, with the error.
    func failedSyncs() async throws -> [Int: String] {
        struct F: Decodable { let target_id: Int; let error: String? }
        struct A: Decodable { let publish_failed: [F]? }
        let (d, _) = try await send(request("/api/activity"))
        let a = try JSONDecoder().decode(A.self, from: d)
        return Dictionary((a.publish_failed ?? []).map { ($0.target_id, $0.error ?? "") }, uniquingKeysWith: { a, _ in a })
    }

    func galleries() async throws -> [GalleryTarget] {
        let (d, _) = try await send(request("/api/publish/targets"))
        return try JSONDecoder().decode(Items<GalleryTarget>.self, from: d).items
    }

    func publishJobs() async throws -> [PublishJob] {
        let (d, _) = try await send(request("/api/publish/status"))
        struct S: Decodable { let configured: Bool?; let jobs: [PublishJob]? }
        return try JSONDecoder().decode(S.self, from: d).jobs ?? []
    }

    /// nil when the server couldn't be asked (offline, cancelled): that says nothing about R2.
    func publishConfigured() async -> Bool? {
        guard let r = try? await send(request("/api/publish/status")) else { return nil }
        struct S: Decodable { let configured: Bool? }
        return (try? JSONDecoder().decode(S.self, from: r.0))?.configured
    }

    func publish(albumID: Int, title: String, fullRes: Bool, autoSync: Bool) async throws -> GalleryTarget {
        let body: JSONValue = ["album_id": .number(Double(albumID)), "title": .string(title), "full_res": .bool(fullRes), "auto_sync": .bool(autoSync)]
        let (d, _) = try await send(request("/api/publish/targets", method: "POST", body: body.data))
        return try JSONDecoder().decode(GalleryTarget.self, from: d)
    }

    func updateGallery(_ id: Int, fullRes: Bool? = nil, autoSync: Bool? = nil) async throws {
        var o: [String: JSONValue] = [:]
        if let fullRes { o["full_res"] = .bool(fullRes) }
        if let autoSync { o["auto_sync"] = .bool(autoSync) }
        _ = try await send(request("/api/publish/targets/\(id)", method: "PATCH", body: JSONValue.object(o).data))
    }

    func syncGallery(_ id: Int) async throws {
        _ = try await send(request("/api/publish/targets/\(id)/sync", method: "POST", body: Data("{}".utf8)))
    }

    func unpublish(_ id: Int) async throws {
        _ = try await send(request("/api/publish/targets/\(id)?purge=true", method: "DELETE", timeout: 120))
    }

    func reissueLink(_ id: Int) async throws {
        _ = try await send(request("/api/publish/targets/\(id)/refresh_link", method: "POST", body: Data("{}".utf8)))
    }

    func galleryQR(_ id: Int) -> URLRequest {
        var r = request("/api/publish/targets/\(id)/qr.png")
        r.cachePolicy = .reloadIgnoringLocalCacheData
        return r
    }

    func renameAlbum(_ id: Int, to name: String) async throws {
        _ = try await send(request("/api/albums/\(id)", method: "PATCH", body: JSONValue.object(["name": .string(name)]).data))
    }

    func deleteAlbum(_ id: Int) async throws {
        _ = try await send(request("/api/albums/\(id)", method: "DELETE", timeout: 60))
    }
}

/// Albums published to the web gallery: share the link, show the QR, keep in sync.
struct GalleriesView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject private var albums = AlbumStore.shared
    var query = ""
    @Binding var add: AddRequest?
    @State private var targets: [GalleryTarget] = []
    @State private var jobs: [Int: PublishJob] = [:]
    @State private var changed: [Int: Int] = [:]
    @State private var failed: [Int: String] = [:]
    @State private var configured = true
    @State private var loading = false
    @State private var error: String?
    @State private var qr: GalleryTarget?
    @State private var publishing: Album?
    @State private var choosing = false
    @State private var unpublishing: GalleryTarget?
    @State private var reissuing: GalleryTarget?
    @State private var toast: String?

    var body: some View {
        List {
            if !configured {
                Section { Text("Publishing is not set up on the server (R2 credentials in server/.env).").foregroundStyle(.secondary) }
            }
            if let error { Section { Text(error).foregroundStyle(Theme.red) } }
            Section {
                ForEach(shown) { t in row(t) }
                if targets.isEmpty && !loading { Text("Nothing published yet.").foregroundStyle(.secondary) }
            } footer: {
                Text("A published album stays in step with its photos: re-edits re-upload themselves.")
            }
        }
        .listStyle(.plain)
        .onChange(of: add, initial: true) { _, a in
            guard case .gallery(let album) = a else { return }
            add = nil
            if let album { publishing = album } else if configured { choosing = true }
        }
        // Its own task: SwiftUI cancels a refresh's task when the list redraws mid-way,
        // which cancelled these requests and left half-loaded state behind.
        .refreshable { await Task { await load() }.value }
        .task { await load() }
        .toast($toast)
        .sheet(item: $qr) { t in QRSheet(target: t).environmentObject(app) }
        .sheet(item: $publishing) { a in PublishSheet(album: a) { t in targets.insert(t, at: 0); toast = "Publishing \(t.name)…"; Task { try? await Task.sleep(nanoseconds: 1_500_000_000); await load() } }.environmentObject(app) }
        .sheet(isPresented: $choosing) {
            TraySourceSheet(title: "Publish which album?", none: false, without: Set(targets.map(\.album_id))) { id in
                guard let a = albums.albums.first(where: { $0.id == id }) else { return }
                // the next sheet only comes once this one is gone
                Task { try? await Task.sleep(nanoseconds: 500_000_000); publishing = a }
            }
        }
        .confirmationDialog("Unpublish?", isPresented: Binding(get: { unpublishing != nil }, set: { if !$0 { unpublishing = nil } }), titleVisibility: .visible) {
            Button("Unpublish and Delete Online Copies", role: .destructive) {
                if let t = unpublishing { Task { await run("Unpublished") { try await $0.unpublish(t.id) } } }
            }
        } message: { Text("The link stops working at once. The album and photos here are untouched.") }
        .confirmationDialog("Issue a new link?", isPresented: Binding(get: { reissuing != nil }, set: { if !$0 { reissuing = nil } }), titleVisibility: .visible) {
            Button("New Link", role: .destructive) {
                if let t = reissuing { Task { await run("New link on its way") { try await $0.reissueLink(t.id) } } }
            }
        } message: { Text("The old link stops working — how you take back a link sent to the wrong person.") }
    }

    private var shown: [GalleryTarget] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? targets : targets.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    private func row(_ t: GalleryTarget) -> some View {
        let job = jobs[t.id]
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "globe").foregroundStyle(Theme.red)
                Text(t.name).font(.headline)
                Spacer()
                if job?.running == true { ProgressView().controlSize(.small) }
            }
            Text(status(t, job)).font(.footnote).foregroundStyle(.secondary)
            if job?.running != true, let n = changed[t.id], n > 0 {
                Button { Task { await run("Sync started") { try await $0.syncGallery(t.id) } } } label: {
                    Label("\(n) changed since the last sync · Sync now", systemImage: "arrow.triangle.2.circlepath")
                        .font(.footnote.weight(.medium))
                }
                .buttonStyle(.borderless)
            }
            if job?.running != true, let f = failed[t.id] {
                Button { Task { await run("Sync started") { try await $0.syncGallery(t.id) } } } label: {
                    Label("Last sync failed\(f.isEmpty ? "" : ": " + f) · Retry", systemImage: "exclamationmark.triangle")
                        .font(.footnote.weight(.medium)).foregroundStyle(Theme.red)
                }
                .buttonStyle(.borderless)
            }
            if let u = t.url, let url = URL(string: u) {
                HStack(spacing: 18) {
                    ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
                    Button { UIPasteboard.general.url = url; toast = "Link copied" } label: { Label("Copy", systemImage: "link") }
                    Button { qr = t } label: { Label("QR", systemImage: "qrcode") }
                    Link(destination: url) { Label("Open", systemImage: "safari") }
                }
                .labelStyle(.iconOnly)
                .font(.system(size: 18))
                .buttonStyle(.borderless)
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button { app.albumsPath.append(.place(.album(t.album_id, t.album_name ?? t.name))) } label: { Label("Show Its Photos", systemImage: "photo.on.rectangle") }
            Button { Task { await run("Sync started") { try await $0.syncGallery(t.id) } } } label: { Label("Sync Now", systemImage: "arrow.triangle.2.circlepath") }
            Button { Task { await run(t.full_res ? "Web size only" : "Full resolution offered") { try await $0.updateGallery(t.id, fullRes: !t.full_res) } } } label: {
                Label(t.full_res ? "Stop Offering Full Resolution" : "Offer Full-Resolution Downloads", systemImage: "arrow.down.circle")
            }
            Button { Task { await run(t.auto_sync ? "Manual sync" : "Keeps itself in sync") { try await $0.updateGallery(t.id, autoSync: !t.auto_sync) } } } label: {
                Label(t.auto_sync ? "Stop Syncing Automatically" : "Keep in Sync Automatically", systemImage: "clock.arrow.circlepath")
            }
            Button { reissuing = t } label: { Label("Issue New Link…", systemImage: "arrow.clockwise") }
            Button(role: .destructive) { unpublishing = t } label: { Label("Unpublish…", systemImage: "trash") }
        }
        .swipeActions {
            Button(role: .destructive) { unpublishing = t } label: { Label("Unpublish", systemImage: "trash") }
            Button { Task { await run("Sync started") { try await $0.syncGallery(t.id) } } } label: { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }.tint(.gray)
        }
    }

    private func status(_ t: GalleryTarget, _ job: PublishJob?) -> String {
        if let job, job.running { return "Syncing \(job.done ?? 0) of \(job.total ?? 0)…" }
        var parts = ["\(t.live_count ?? 0) of \(t.album_count ?? 0) online"]
        if t.full_res { parts.append("full-res") }
        if t.auto_sync { parts.append("auto") }
        if let at = t.last_sync_at { parts.append(Date(timeIntervalSince1970: at).formatted(.relative(presentation: .named))) }
        if let e = job?.error, !e.isEmpty { parts.append("error: \(e)") }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        guard let api = app.api else { return }
        loading = true
        defer { loading = false }
        if let c = await api.publishConfigured() { configured = c }
        do {
            targets = try await api.galleries()
            error = nil
        } catch { self.error = error.localizedDescription }
        if let js = try? await api.publishJobs() {
            var m: [Int: PublishJob] = [:]
            for j in js { if let id = j.target_id { m[id] = j } }
            jobs = m
        }
        await albums.load(api)
        if let g = try? await api.galleryChanges() { changed = g }
        if let f = try? await api.failedSyncs() { failed = f }
    }

    private func run(_ done: String, _ work: (API) async throws -> Void) async {
        guard let api = app.api else { return }
        do { try await work(api); toast = done; Haptics.success() } catch { toast = error.localizedDescription }
        await load()
    }
}

struct PublishSheet: View {
    @EnvironmentObject var app: AppModel
    let album: Album
    let done: (GalleryTarget) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var fullRes = true
    @State private var autoSync = true
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("Title", text: $title) } footer: { Text("\(album.count) photos. Everything in the album is published.") }
                Section {
                    Toggle("Offer full-resolution downloads", isOn: $fullRes)
                    Toggle("Keep in sync automatically", isOn: $autoSync)
                }
                if let error { Text(error).foregroundStyle(Theme.red) }
            }
            .tint(Theme.red)
            .navigationTitle("Publish “\(album.name)”")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Publish") { Task { await publish() } }.bold().disabled(busy)
                }
            }
        }
        .presentationDetents([.medium])
        .onAppear { if title.isEmpty { title = album.name } }
    }

    private func publish() async {
        guard let api = app.api else { return }
        busy = true
        defer { busy = false }
        do {
            let t = try await api.publish(albumID: album.id, title: title.isEmpty ? album.name : title, fullRes: fullRes, autoSync: autoSync)
            try? await api.syncGallery(t.id)
            done(t)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct QRSheet: View {
    @EnvironmentObject var app: AppModel
    let target: GalleryTarget
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                RemoteImage(request: app.api?.galleryQR(target.id), fill: false, placeholder: false)
                    .frame(width: 260, height: 260)
                    .padding(12)
                    .background(Color.white)
                if let u = target.url { Text(u).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled).multilineTextAlignment(.center) }
                if let u = target.url, let url = URL(string: u) {
                    ShareLink(item: url) { Label("Share Link", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.borderedProminent).tint(Theme.red)
                }
            }
            .padding()
            .navigationTitle(target.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}
