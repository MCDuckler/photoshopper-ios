import SwiftUI

struct DenoiseInfo: Decodable {
    struct Clone: Decodable { let id: String; let filename: String }
    let source_id: String
    let iso: Int?
    let megapixels: Double?
    let recommendation: String?
    let estimates: [String: Double]?
    let clone: Clone?
}

struct DenoiseModel: Decodable, Identifiable { let key: String; let label: String; let desc: String; let ready: Bool?; var id: String { key } }
struct DenoiseServer: Decodable { let available: Bool; let reason: String?; let default_model: String?; let models: [DenoiseModel] }

struct DenoiseJob: Decodable, Identifiable {
    let id: String
    let photo_id: String
    let filename: String?
    let state: String
    let progress: Double
    let error: String?
    let remaining_seconds: Double?
    var finished: Bool { ["done", "error", "cancelled"].contains(state) }
}

extension API {
    private func body(_ o: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: o)) ?? Data("{}".utf8) }

    func denoiseServer() async throws -> DenoiseServer {
        let (d, _) = try await send(request("/api/denoise"))
        return try JSONDecoder().decode(DenoiseServer.self, from: d)
    }

    func denoiseInfo(_ id: String) async throws -> DenoiseInfo {
        let (d, _) = try await send(request("/api/photos/\(id)/denoise"))
        return try JSONDecoder().decode(DenoiseInfo.self, from: d)
    }

    /// Before / after crops (1:1 pixels around cx, cy), through the photo's edit and film.
    func denoisePreview(_ id: String, model: String, cx: Double, cy: Double) async throws -> (UIImage, UIImage) {
        struct P: Decodable { let before: String; let after: String }
        let (d, _) = try await send(request("/api/photos/\(id)/denoise/preview", method: "POST",
                                            body: body(["model": model, "cx": cx, "cy": cy]), timeout: 150))
        let p = try JSONDecoder().decode(P.self, from: d)
        func img(_ s: String) -> UIImage? {
            guard let comma = s.firstIndex(of: ",") else { return nil }
            return Data(base64Encoded: String(s[s.index(after: comma)...])).flatMap(UIImage.init(data:))
        }
        guard let a = img(p.before), let b = img(p.after) else { throw APIError.status(0, "bad preview") }
        return (a, b)
    }

    func denoiseSubmit(_ ids: [String], model: String, amount: Double, replaceInAlbums: Bool) async throws -> [DenoiseJob] {
        struct R: Decodable { let jobs: [DenoiseJob] }
        let (d, _) = try await send(request("/api/denoise", method: "POST",
                                            body: body(["photo_ids": ids, "model": model, "amount": amount,
                                                        "replace_in_albums": replaceInAlbums]), timeout: 60))
        return try JSONDecoder().decode(R.self, from: d).jobs
    }

    func denoiseJobs() async throws -> [DenoiseJob] {
        struct R: Decodable { let jobs: [DenoiseJob] }
        let (d, _) = try await send(request("/api/denoise/jobs"))
        return try JSONDecoder().decode(R.self, from: d).jobs
    }

    func denoiseRemoveClone(_ id: String) async throws {
        _ = try await send(request("/api/photos/\(id)/denoise", method: "DELETE"))
    }
}

/// AI denoise (RawForge on the server) for one photo or a selection: model, a loupe of
/// before/after at 1:1 (tap to move it, hold to see before), then a job per photo that
/// makes a `-NR.dng` clone next to the original.
struct DenoiseSheet: View {
    @EnvironmentObject var app: AppModel
    let ids: [String]
    let done: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var server: DenoiseServer?
    @State private var info: DenoiseInfo?
    @State private var model = "standard"
    @State private var amount = 1.0
    @State private var replaceInAlbums = true
    @State private var loupe: (UIImage, UIImage)?
    @State private var loupeBusy = false
    @State private var showBefore = false
    @State private var point = CGPoint(x: 0.5, y: 0.5)
    @State private var jobs: [DenoiseJob] = []
    @State private var error: String?
    @State private var submitting = false

    private var id: String { ids.first ?? "" }

    var body: some View {
        NavigationStack {
            Form {
                if let server, !server.available {
                    Section { Text("Denoise isn't available on the server: \(server.reason ?? "unknown")").foregroundStyle(Theme.red) }
                } else if !jobs.isEmpty {
                    progressSection
                } else {
                    if let info {
                        Section {
                            LabeledContent("ISO", value: info.iso.map(String.init) ?? "—")
                            if let r = info.recommendation { LabeledContent("Worth it", value: Self.recommendation(r)) }
                            if let c = info.clone {
                                Text("Already denoised (\(c.filename)). Running it again replaces that copy.").font(.footnote).foregroundStyle(.secondary)
                                Button("Remove the Denoised Copy", role: .destructive) { Task { await removeClone() } }
                            }
                        } header: { Text(ids.count > 1 ? "First of \(ids.count) photos" : "This photo") }
                    }
                    Section("Model") {
                        Picker("Model", selection: $model) {
                            ForEach(server?.models ?? []) { m in
                                Text(m.label + estimate(m.key)).tag(m.key)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                        .onChange(of: model) { _, _ in Task { await preview() } }
                    }
                    Section {
                        loupeView
                    } header: { Text("Loupe · tap the photo to move, hold to compare") }
                    Section {
                        HStack {
                            Text("Amount")
                            Slider(value: $amount, in: 0...1)
                            Text("\(Int(amount * 100)) %").monospacedDigit().frame(width: 48, alignment: .trailing)
                        }
                        Toggle("Use the denoised copy in albums", isOn: $replaceInAlbums)
                    }
                }
                if let error { Section { Text(error).foregroundStyle(Theme.red) } }
            }
            .navigationTitle("Denoise")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button(jobs.isEmpty ? "Cancel" : "Close") { dismiss() } }
                if jobs.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(submitting ? "Starting…" : ids.count > 1 ? "Denoise \(ids.count)" : "Denoise") { Task { await submit() } }
                            .disabled(submitting || server?.available != true)
                    }
                }
            }
            .task { await load() }
        }
        .presentationDetents([.large])
    }

    // MARK: pieces

    private func estimate(_ key: String) -> String {
        guard let s = info?.estimates?[key] else { return "" }
        let total = s * Double(ids.count)
        return total < 90 ? " · ~\(Int(total)) s" : " · ~\(Int((total / 60).rounded())) min"
    }

    static func recommendation(_ r: String) -> String {
        switch r {
        case "strong": return "Yes, a lot"
        case "useful": return "Yes"
        case "mild": return "A little"
        default: return "Hardly (low ISO)"
        }
    }

    @ViewBuilder private var loupeView: some View {
        VStack(spacing: 8) {
            GeometryReader { g in
                ZStack {
                    RemoteImage(request: app.api?.thumbByID(id), fill: false)
                    // where the loupe looks
                    Rectangle().stroke(Theme.red, lineWidth: 2)
                        .frame(width: 26, height: 26)
                        .position(x: point.x * g.size.width, y: point.y * g.size.height)
                }
                .contentShape(Rectangle())
                .onTapGesture { p in
                    point = CGPoint(x: min(1, max(0, p.x / g.size.width)), y: min(1, max(0, p.y / g.size.height)))
                    Task { await preview() }
                }
            }
            .frame(height: 160)
            ZStack {
                if let loupe {
                    Image(uiImage: showBefore ? loupe.0 : loupe.1).resizable().scaledToFit()
                        .overlay(alignment: .topLeading) {
                            Text(showBefore ? "BEFORE" : "AFTER").font(.custom("Helvetica Neue", size: 10).weight(.bold)).tracking(1.1)
                                .padding(5).background(.black.opacity(0.55)).foregroundStyle(.white).padding(6)
                        }
                } else {
                    Color.primary.opacity(0.06).frame(height: 220)
                }
                if loupeBusy { ProgressView() }
            }
            .gesture(DragGesture(minimumDistance: 0).onChanged { _ in showBefore = true }.onEnded { _ in showBefore = false })
        }
    }

    private var progressSection: some View {
        Section {
            ForEach(jobs) { j in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(j.filename ?? j.photo_id).lineLimit(1)
                        Spacer()
                        Theme.meta(stateText(j))
                    }
                    if !j.finished { ProgressView(value: j.progress).tint(Theme.red) }
                    if let e = j.error { Text(e).font(.footnote).foregroundStyle(Theme.red) }
                }
            }
        } header: { Text("Working on the server — you can close this") }
    }

    private func stateText(_ j: DenoiseJob) -> String {
        switch j.state {
        case "running":
            if let r = j.remaining_seconds { return "\(Int(j.progress * 100)) % · \(Int(r)) s left" }
            return "\(Int(j.progress * 100)) %"
        case "done": return "Done"
        case "error": return "Failed"
        case "cancelled": return "Cancelled"
        default: return "Waiting"
        }
    }

    // MARK: actions

    private func load() async {
        guard let api = app.api else { return }
        do {
            async let s = api.denoiseServer()
            async let i = api.denoiseInfo(id)
            server = try await s
            info = try? await i
            if let d = server?.default_model { model = d }
            await preview()
        } catch { self.error = error.localizedDescription }
    }

    private func preview() async {
        guard let api = app.api, server?.available == true else { return }
        loupeBusy = true
        defer { loupeBusy = false }
        do { loupe = try await api.denoisePreview(id, model: model, cx: point.x, cy: point.y) }
        catch { self.error = error.localizedDescription }
    }

    private func submit() async {
        guard let api = app.api else { return }
        submitting = true
        defer { submitting = false }
        do {
            jobs = try await api.denoiseSubmit(ids, model: model, amount: amount, replaceInAlbums: replaceInAlbums)
            done(ids.count > 1 ? "Denoising \(ids.count) photos" : "Denoising")
            await follow()
        } catch { self.error = error.localizedDescription }
    }

    /// Poll while the sheet is open; the jobs carry on on the server either way.
    private func follow() async {
        guard let api = app.api else { return }
        let mine = Set(jobs.map(\.id))
        while !Task.isCancelled, jobs.contains(where: { !$0.finished }) {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if let all = try? await api.denoiseJobs() {
                let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                jobs = jobs.map { byID[$0.id] ?? $0 }.filter { mine.contains($0.id) }
            }
        }
        if !jobs.isEmpty, jobs.allSatisfy(\.finished) {
            let ok = jobs.filter { $0.state == "done" }.count
            done("\(ok) denoised")
            NotificationCenter.default.post(name: .p3kImported, object: nil)   // clones are new photos
        }
    }

    private func removeClone() async {
        guard let api = app.api, let c = info?.clone else { return }
        do {
            try await api.denoiseRemoveClone(c.id)
            info = try? await api.denoiseInfo(id)
            done("Denoised copy removed")
        } catch { self.error = error.localizedDescription }
    }
}

extension API {
    /// A thumbnail by id alone (no edit info at hand): the plain RAW thumb.
    func thumbByID(_ id: String) -> URLRequest { imageRequest("/api/photos/\(id)/thumb?size=512") }
}
