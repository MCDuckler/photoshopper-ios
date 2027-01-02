import Foundation

/// One photo of the phone set, as `GET /api/sync/set` lists it.
struct SyncItem: Codable, Identifiable, Hashable {
    let id: String
    let variant: String
    let filename: String?
    let capture_dt: String?
    let rating: Int
    let w: Int?
    let h: Int?
    let recipe_hash: String
    let rendered: Bool
    let available: Bool
    let full_available: Bool
    /// Liked in the library. Filled in by `LiveRemote`; nil: not known.
    var favorite: Bool? = nil

    var name: String { filename ?? id }
    /// What it is called in Photos.
    var exportName: String { Self.exportName(name) }
    static func exportName(_ name: String) -> String { (name as NSString).deletingPathExtension + "-edit.jpg" }
    /// What to ask the server for: without the RAW only a web-size copy can be made.
    var askVariant: String { full_available ? variant : "web" }

    /// EXIF "YYYY:MM:DD HH:MM:SS" → Date, so the asset sorts at the shoot.
    var captureDate: Date? {
        guard let s = capture_dt, s.count >= 19 else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f.date(from: String(s.prefix(19)))
    }
}

struct SyncSet: Decodable { let head: Int; let count: Int; var items: [SyncItem] }

enum APIError: LocalizedError {
    case status(Int, String)
    case stale(String)
    /// The remote gate turned the device token down.
    case gate
    var errorDescription: String? {
        switch self {
        case .status(let c, let m): return "HTTP \(c): \(m)"
        case .stale: return "Edit changed on the server"
        case .gate: return "The remote device token was refused"
        }
    }
}

struct SyncCounts: Codable, Equatable {
    var selected = 0
    var inPhotos = 0
    var waiting = 0
    var failed = 0
    /// Selected, but the server has neither the RAW nor a preview to render from.
    var unavailable = 0
    /// In Photos, but an older look: the new one may only replace it when iOS can ask.
    /// Optional: a status saved by an older version doesn't have it.
    var outdated: Int? = 0
}

/// Where a run is right now.
struct SyncProgress: Equatable {
    enum Phase: Equatable { case checking, rendering, downloading, saving, retrying(Int), scanning, tidying }
    var phase: Phase = .checking
    /// 1-based position and total of this run; 0 while the list isn't known yet.
    var index = 0
    var total = 0
    var name = ""
    var photoID: String?
    var got: Int64 = 0
    var expected: Int64 = 0

    /// Overall 0…1. The download is most of a photo's time, saving the last bit.
    var fraction: Double {
        guard total > 0 else { return 0 }
        if phase == .tidying { return 1 }
        var part = 0.0
        switch phase {
        case .downloading: part = expected > 0 ? 0.9 * min(1, Double(got) / Double(expected)) : 0
        case .saving: part = 0.95
        case .scanning: part = 1
        default: break
        }
        return min(1, (Double(max(0, index - 1)) + part) / Double(total))
    }
}

/// How the last run ended.
struct SyncOutcome: Codable, Equatable {
    enum Kind: String, Codable {
        case never, upToDate
        /// Photos are left (failed ones waiting for their retry, or time ran out).
        case incomplete
        case offline, interrupted
        /// Needs the user: Photos access, storage, token.
        case blocked
    }
    var kind: Kind = .never
    var message = ""
    /// Worth trying again without being asked.
    var resumes: Bool { kind == .incomplete || kind == .offline || kind == .interrupted }
}

struct SyncFailure: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var error: String
    var count: Int
    var at: Date

    /// 2 min, 8 min, 32 min, … at most 6 h between automatic tries. Never gives up for good.
    var nextTry: Date { at.addingTimeInterval(min(6 * 3600, 120 * pow(4, Double(min(count, 8) - 1)))) }
}

/// What an error means for the run. Only `.photo` counts against the photo itself.
enum SyncTrouble: Equatable {
    case cancelled, network, stale
    case blocked(String)
    case photo(String)

    static func of(_ error: Error) -> SyncTrouble {
        if error is CancellationError { return .cancelled }
        if let e = error as? URLError { return e.code == .cancelled ? .cancelled : .network }
        if let e = error as? APIError {
            switch e {
            case .stale: return .stale
            case .gate: return .blocked("The remote device token was refused. Set a new one in Settings.")
            case .status(401, _), .status(403, _): return .blocked("The server refused this phone. Pair it again in Settings.")
            case .status(let c, _) where [0, 408, 425, 429, 502, 503, 504].contains(c): return .network
            case .status: return .photo(e.localizedDescription)
            }
        }
        let n = error as NSError
        if n.domain == "PHPhotosErrorDomain" {
            switch n.code {
            case 3305: return .blocked("Not enough storage on this phone.")
            case 3310, 3311: return .blocked("Photos access was turned off.")
            default: return .photo("Photos refused it (\(n.code)): \(n.localizedDescription)")
            }
        }
        if (n.domain == NSCocoaErrorDomain && n.code == 640) || (n.domain == NSPOSIXErrorDomain && n.code == 28) {
            return .blocked("Not enough storage on this phone.")
        }
        return .photo(n.localizedDescription)
    }
}

/// The diff between what the server wants on the phone and what is there.
struct SyncPlan {
    var todo: [SyncItem] = []
    /// Deselected or replaced copies still in Photos that are wanted again: no download needed.
    var restore: [SyncedRow] = []
    /// Rows whose photo is no longer selected.
    var dropped: [SyncedRow] = []

    static func satisfied(_ row: SyncedRow, _ item: SyncItem) -> Bool {
        row.recipeHash == item.recipe_hash && (row.variant == item.variant || !item.full_available)
    }

    static func make(items: [SyncItem], have: [String: SyncedRow], trash: [SyncedRow], alive: Set<String>,
                     failures: [String: SyncFailure], declined: [String: String] = [:], unsure: Set<String> = [],
                     force: Bool, now: Date = Date()) -> SyncPlan {
        var p = SyncPlan()
        let spare = Dictionary(trash.filter { alive.contains($0.assetID) }.map { ($0.photoID + $0.recipeHash, $0) },
                               uniquingKeysWith: { a, _ in a })
        for item in items where item.available {
            if let row = have[item.id], alive.contains(row.assetID), satisfied(row, item) { continue }
            if let old = spare[item.id + item.recipe_hash], satisfied(old, item) { p.restore.append(old); continue }
            // may be there already, or the user wants to keep the old look
            if unsure.contains(item.id) || declined[item.id] == item.recipe_hash { continue }
            if !force, let f = failures[item.id], f.nextTry > now { continue }
            p.todo.append(item)
        }
        // Rendered ones first: those only need downloading.
        p.todo.sort { ($0.rendered ? 0 : 1, $0.capture_dt ?? "", $0.id) < ($1.rendered ? 0 : 1, $1.capture_dt ?? "", $1.id) }
        let wanted = Set(items.map(\.id))
        p.dropped = have.values.filter { !wanted.contains($0.photoID) }
        return p
    }
}
