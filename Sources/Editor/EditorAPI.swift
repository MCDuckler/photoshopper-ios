import Foundation
import UIKit

struct LutInfo: Decodable, Identifiable, Hashable {
    let name: String
    let folder: String?
    var id: String { name }
    var label: String {
        let last = name.split(separator: "/").last.map(String.init) ?? name
        return last.replacingOccurrences(of: ".png", with: "", options: [.caseInsensitive, .anchored, .backwards])
    }
}

struct OverlayInfo: Decodable, Identifiable, Hashable {
    let name: String
    var id: String { name }
    var label: String { name.replacingOccurrences(of: ".png", with: "", options: [.caseInsensitive, .backwards]) }
}

struct Preset: Decodable, Identifiable, Hashable {
    let id: Int
    let name: String
    let shape: String?
    let color: String?
    let recipe: JSONValue
    let linked_count: Int?
}

struct AutoJob: Decodable {
    struct One: Decodable { let id: String; let recipe: JSONValue? }
    let id: String
    let state: String
    let done: Int?
    let errored: Int?
    let error: String?
    let items: [One]?
}

struct Histogram: Decodable, Equatable {
    let bins: Int
    let r: [Double]
    let g: [Double]
    let b: [Double]
    let luma: [Double]
    let clipped_high_pct: Double?
    let clipped_low_pct: Double?
}

struct Exif: Decodable {
    let filename: String?
    let exif: [String: String?]
}

private struct Items<T: Decodable>: Decodable { let items: [T] }

extension API {
    private func body(_ obj: Any) -> Data { (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8) }

    /// Saved recipe + preset link, or nil when the photo has never been edited.
    func edit(_ id: String) async throws -> (recipe: JSONValue, presetID: Int?)? {
        do {
            let (d, _) = try await send(request("/api/photos/\(id)/edit"))
            struct R: Decodable { let recipe: JSONValue; let preset_id: Int? }
            let r = try JSONDecoder().decode(R.self, from: d)
            return (r.recipe, r.preset_id)
        } catch APIError.status(404, _) { return nil }
    }

    func putEdit(_ id: String, recipe: JSONValue, presetID: Int?) async throws -> Double {
        let q = presetID.map { "?preset_id=\($0)" } ?? ""
        let (d, _) = try await send(request("/api/photos/\(id)/edit\(q)", method: "PUT", body: recipe.data, timeout: 20))
        struct R: Decodable { let updated_at: Double? }
        return (try? JSONDecoder().decode(R.self, from: d))?.updated_at ?? Date().timeIntervalSince1970
    }

    func deleteEdit(_ id: String) async throws {
        _ = try await send(request("/api/photos/\(id)/edit", method: "DELETE", timeout: 20))
    }

    func previewEdit(_ id: String, recipe: JSONValue, longEdge: Int) async throws -> UIImage {
        let (d, _) = try await send(request("/api/photos/\(id)/preview_edit?long_edge=\(longEdge)", method: "POST", body: recipe.data, timeout: 60))
        guard let img = UIImage(data: d) else { throw APIError.status(0, "bad image") }
        return await img.byPreparingForDisplay() ?? img
    }

    func prepare(_ id: String) async {
        _ = try? await send(request("/api/photos/\(id)/prepare", method: "POST", body: Data("{}".utf8)))
    }

    /// What Auto sets on the photo as it is edited now. Without `tones` only the exposure is
    /// worked out, to suit the other sliders as they are.
    func auto(_ id: String, recipe: JSONValue, lightOnly: Bool, tones: Bool) async throws -> AutoSays {
        let (d, _) = try await send(request("/api/photos/\(id)/\(lightOnly ? "auto_tone" : "auto")?tones=\(tones)", method: "POST", body: recipe.data, timeout: 40))
        struct R: Decodable { let suggestion: [String: JSONValue]?; let lean: Double? }
        let r = try JSONDecoder().decode(R.self, from: d)
        return AutoSays(values: (r.suggestion ?? [:]).compactMapValues(\.double), lean: r.lean ?? 0)
    }

    func autoTaste() async throws -> AutoTaste {
        try JSONDecoder().decode(AutoTaste.self, from: await send(request("/api/auto/taste")).0)
    }

    /// The photo was left `by` stops from Auto's rule.
    func autoLearn(film: Bool, by: Double) async throws -> AutoTaste {
        let b: JSONValue = ["film": .bool(film), "by": .number(by)]
        return try JSONDecoder().decode(AutoTaste.self, from: await send(request("/api/auto/taste", method: "POST", body: b.data)).0)
    }

    func autoForget() async throws -> AutoTaste {
        try JSONDecoder().decode(AutoTaste.self, from: await send(request("/api/auto/taste", method: "DELETE")).0)
    }

    /// Auto on many photos, those of a series together, or their look and light like `like`'s.
    /// A job: it works the recipes out and saves nothing.
    func autoMany(_ ids: [String], lightOnly: Bool, like: String?) async throws -> AutoJob {
        let b: JSONValue = ["photo_ids": .array(ids.map { .string($0) }), "light_only": .bool(lightOnly), "match": like.map { .string($0) } ?? .null]
        return try JSONDecoder().decode(AutoJob.self, from: await send(request("/api/auto", method: "POST", body: b.data, timeout: 40)).0)
    }

    func autoJob(_ id: String) async throws -> AutoJob {
        try JSONDecoder().decode(AutoJob.self, from: await send(request("/api/auto/\(id)")).0)
    }

    func autoCancel(_ id: String) async {
        _ = try? await send(request("/api/auto/\(id)/cancel", method: "POST", body: Data("{}".utf8)))
    }

    private func urlSafe(_ recipe: JSONValue) -> String {
        recipe.data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    func histogram(_ id: String, recipe: JSONValue) async throws -> Histogram {
        let (d, _) = try await send(request("/api/photos/\(id)/histogram?bins=64&recipe=\(urlSafe(recipe))", timeout: 30))
        return try JSONDecoder().decode(Histogram.self, from: d)
    }

    func exif(_ id: String) async throws -> Exif {
        let (d, _) = try await send(request("/api/photos/\(id)/exif"))
        return try JSONDecoder().decode(Exif.self, from: d)
    }

    func luts() async throws -> [LutInfo] {
        let (d, _) = try await send(request("/api/luts", timeout: 30))
        return try JSONDecoder().decode(Items<LutInfo>.self, from: d).items
    }

    func favoriteLuts() async throws -> Set<String> {
        let (d, _) = try await send(request("/api/collections"))
        struct C: Decodable { let kind: String?; let members: [String]? }
        let cs = try JSONDecoder().decode(Items<C>.self, from: d).items
        return Set(cs.first { $0.kind == "favorites" }?.members ?? [])
    }

    func setFavorite(_ lut: String, _ on: Bool) async throws {
        if on {
            _ = try await send(request("/api/favorites", method: "POST", body: body(["lut_name": lut])))
        } else {
            let q = lut.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+/"))) ?? lut
            _ = try await send(request("/api/favorites?lut_name=\(q)", method: "DELETE"))
        }
    }

    func overlays(_ kind: String) async throws -> [OverlayInfo] {
        let (d, _) = try await send(request("/api/overlays/\(kind)"))
        return try JSONDecoder().decode(Items<OverlayInfo>.self, from: d).items
    }

    func presets() async throws -> [Preset] {
        let (d, _) = try await send(request("/api/presets"))
        return try JSONDecoder().decode(Items<Preset>.self, from: d).items
    }

    func createPreset(name: String, recipe: JSONValue) async throws -> Preset {
        let payload: JSONValue = ["name": .string(name), "recipe": recipe]
        let (d, _) = try await send(request("/api/presets", method: "POST", body: payload.data))
        return try JSONDecoder().decode(Preset.self, from: d)
    }

    func updatePreset(_ id: Int, name: String? = nil, recipe: JSONValue? = nil) async throws {
        var o: [String: JSONValue] = [:]
        if let name { o["name"] = .string(name) }
        if let recipe { o["recipe"] = recipe }
        _ = try await send(request("/api/presets/\(id)", method: "PATCH", body: JSONValue.object(o).data))
    }

    func deletePreset(_ id: Int) async throws {
        _ = try await send(request("/api/presets/\(id)", method: "DELETE"))
    }

    /// Full render of `recipe` (web = 2048 px). Returns the JPEG and the server's file name.
    func render(_ id: String, recipe: JSONValue, web: Bool) async throws -> (Data, String) {
        try await render(id, recipe: recipe, longEdge: web ? 2048 : nil, quality: 92)
    }

    /// The same at any size; without one, as the recipe says.
    func render(_ id: String, recipe: JSONValue, longEdge: Int?, quality: Int) async throws -> (Data, String) {
        var r = recipe
        if let longEdge {
            var ex = r["export"]?.object ?? [:]
            ex["long_edge"] = .number(Double(longEdge))
            ex["quality"] = .number(Double(quality))
            r["export"] = .object(ex)
        }
        let (d, http) = try await send(request("/api/photos/\(id)/render", method: "POST", body: r.data, timeout: 300))
        var name = "photo.jpg"
        if let cd = http.value(forHTTPHeaderField: "Content-Disposition"),
           let a = cd.range(of: "filename=\""), let b = cd[a.upperBound...].firstIndex(of: "\"") {
            name = String(cd[a.upperBound..<b])
        }
        return (d, name)
    }

    /// One request for a whole selection: preset / merge (paste) / clear.
    func batchEdits(_ ids: [String], mode: String, presetID: Int? = nil, recipe: JSONValue? = nil, fields: [String]? = nil) async throws {
        var o: [String: JSONValue] = ["photo_ids": .array(ids.map { .string($0) }), "mode": .string(mode)]
        if let presetID { o["preset_id"] = .number(Double(presetID)) }
        if let recipe { o["recipe"] = recipe }
        if let fields { o["fields"] = .array(fields.map { .string($0) }) }
        _ = try await send(request("/api/edits/batch", method: "POST", body: JSONValue.object(o).data, timeout: 120))
    }

    func lutSwatch(_ photoID: String, lut: String) -> URLRequest {
        let q = lut.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? lut
        return imageRequest("/api/photos/\(photoID)/lut_preview?lut=\(q)&size=128")
    }

    func overlayImage(_ kind: String, _ name: String) -> URLRequest {
        let q = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? name
        return imageRequest("/api/overlays/\(kind)/\(q)")
    }

    func lutImage(_ name: String) -> URLRequest {
        let q = name.split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? String($0) }.joined(separator: "/")
        return imageRequest("/api/luts/\(q)")
    }

    /// The capture-sharpened display copy (what "original" shows).
    func basePreview(_ id: String) -> URLRequest { imageRequest("/api/photos/\(id)/preview") }

    /// The unsharpened render input every server render starts from: 16-bit PNG, and the
    /// 8-bit JPEG for servers that predate `/base16`.
    func base16(_ id: String) -> URLRequest { imageRequest("/api/photos/\(id)/base16") }
    func base8(_ id: String) -> URLRequest { imageRequest("/api/photos/\(id)/base") }

    /// The film stage of a film recipe: the print before the print-side sliders, uncropped.
    /// 16 bits on the home network, an 8-bit JPEG (≈1 MB instead of ≈14) when remote.
    func filmPrint(_ id: String, recipe: JSONValue) async throws -> Data {
        let fmt = onLAN ? "png16" : "jpeg"
        let (d, _) = try await send(request("/api/photos/\(id)/film_print?long_edge=2048&fmt=\(fmt)", method: "POST", body: recipe.data, timeout: 90))
        return d
    }

    /// The server is on this network (private address, .local or localhost), not behind the gate.
    var onLAN: Bool {
        if isLive { return Route.shared.kind != .remote }
        guard let h = base.host?.lowercased() else { return false }
        if h == "localhost" || h.hasSuffix(".local") { return true }
        let p = h.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        return p[0] == 10 || p[0] == 127 || (p[0] == 192 && p[1] == 168) || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 169 && p[1] == 254)
    }
}

/// The copy / paste clipboard for edits (a subset of a recipe), kept across launches.
enum EditClipboard {
    private static let key = "editClipboard"
    static var value: [String: JSONValue]? {
        get { UserDefaults.standard.data(forKey: key).flatMap(JSONValue.decode)?.object }
        set { UserDefaults.standard.set(newValue.map { JSONValue.object($0).data }, forKey: key) }
    }
}
