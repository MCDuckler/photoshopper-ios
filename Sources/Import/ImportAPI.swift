import Foundation

/// `/api/import*` on the server (photo-edit routes/imports.py).
struct ImportFileView: Decodable, Hashable {
    let fid: String
    let name: String
    let size: Int64
    let fp: String
    let status: String          // pending · done · duplicate · skipped · failed
    let received: Int64?
    let photo_id: String?
    let error: String?
}

struct ImportSessionView: Decodable {
    let id: String
    let folder: String?
    let state: String
    let album_name: String?
    let files: [ImportFileView]
}

struct ImportCheck: Decodable {
    let in_library: [String: String]
    let free_bytes: Int64
    let reserve_bytes: Int64
}

struct ImportVerify: Decodable {
    struct Item: Decodable { let fp: String; let verified: Bool; let photo_id: String? }
    let items: [Item]
}

/// What the server says when a chunk lands at the wrong offset (409) — resume from `received`.
struct ImportConflict: Decodable { let detail: String?; let received: Int64? }

extension API {
    private func json(_ obj: Any) -> Data { (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8) }

    static func manifest(_ c: ImportCandidate) -> [String: Any] {
        var o: [String: Any] = ["name": c.name, "size": c.size, "fp": c.fp ?? ""]
        if let d = c.captureDT { o["capture_dt"] = d }
        if let m = c.mtime { o["mtime"] = m }
        return o
    }

    func importCheck(_ cs: [ImportCandidate]) async throws -> ImportCheck {
        var found: [String: String] = [:]
        var last: ImportCheck?
        let withFP = cs.filter { $0.fp != nil }
        for start in stride(from: 0, to: max(withFP.count, 1), by: 500) {
            let part = withFP.isEmpty ? [] : Array(withFP[start..<min(start + 500, withFP.count)])
            let (d, _) = try await send(request("/api/import/check", method: "POST",
                                                body: json(["files": part.map(API.manifest)]), timeout: 120))
            let c = try JSONDecoder().decode(ImportCheck.self, from: d)
            found.merge(c.in_library) { a, _ in a }
            last = c
        }
        return ImportCheck(in_library: found, free_bytes: last?.free_bytes ?? 0, reserve_bytes: last?.reserve_bytes ?? 0)
    }

    func importCreate(_ cs: [ImportCandidate], label: String?, folder: String?, albumID: Int?, newAlbum: String?) async throws -> ImportSessionView {
        var o: [String: Any] = ["files": cs.map(API.manifest)]
        if let label, !label.isEmpty { o["label"] = label }
        if let folder { o["folder"] = folder }
        if let albumID { o["album_id"] = albumID }
        if let newAlbum, !newAlbum.isEmpty { o["new_album"] = newAlbum }
        let (d, _) = try await send(request("/api/import/sessions", method: "POST", body: json(o), timeout: 120))
        return try JSONDecoder().decode(ImportSessionView.self, from: d)
    }

    func importSession(_ sid: String) async throws -> ImportSessionView {
        let (d, _) = try await send(request("/api/import/sessions/\(sid)", timeout: 30))
        return try JSONDecoder().decode(ImportSessionView.self, from: d)
    }

    func importRetry(_ sid: String, _ fid: String) async throws -> ImportFileView {
        let (d, _) = try await send(request("/api/import/sessions/\(sid)/files/\(fid)/retry", method: "POST", body: Data("{}".utf8)))
        return try JSONDecoder().decode(ImportFileView.self, from: d)
    }

    func importClose(_ sid: String) async throws {
        _ = try await send(request("/api/import/sessions/\(sid)/close", method: "POST", body: Data("{}".utf8), timeout: 60))
    }

    func importVerify(_ items: [(fp: String, size: Int64, sha256: String)]) async throws -> ImportVerify {
        let body = json(["items": items.map { ["fp": $0.fp, "size": $0.size, "sha256": $0.sha256] }])
        let (d, _) = try await send(request("/api/import/verify", method: "POST", body: body, timeout: 600))
        return try JSONDecoder().decode(ImportVerify.self, from: d)
    }

    /// One chunk PUT, for the background upload session (body comes from a file).
    func importChunkRequest(_ sid: String, _ fid: String, offset: Int64, cellular: Bool) -> URLRequest {
        var r = request("/api/import/sessions/\(sid)/files/\(fid)?offset=\(offset)", method: "PUT", timeout: 300)
        r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        r.allowsCellularAccess = cellular
        r.allowsExpensiveNetworkAccess = cellular
        r.allowsConstrainedNetworkAccess = cellular
        return r
    }
}
