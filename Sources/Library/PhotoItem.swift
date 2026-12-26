import Foundation

/// One photo as the server lists it.
struct PhotoItem: Codable, Identifiable, Hashable {
    let id: String
    let filename: String?
    let w: Int?
    let h: Int?
    let capture_dt: String?
    var rating: Int
    var has_edit: Bool
    var edited_at: Double?
    let camera: String?
    // Lumen-era fields (older servers leave them out)
    var favorite: Bool?
    var hidden: Bool?
    var deleted_at: Double?
    /// The saved edit's film stock, if any.
    var film: String?
    let lens: String?
    let focal_mm: Double?
    let fnumber: Double?
    let exposure: String?
    let iso: Int?
    var caption: String?
    var keywords: [String]?
    /// "raw", "image", "screenshot" or "video". This app shows the RAW ones.
    var kind: String?
    /// The JPEG half of a RAW + JPEG pair names its RAW here.
    var pair_id: String?
    /// Where it lies on the computer; the copy on the phone keeps only `folder`.
    var path: String?
    /// Below the camera folder ("" = right in it); nil = in another folder of the library.
    var folder: String?

    var isFavorite: Bool { favorite ?? false }

    var aspect: CGFloat {
        guard let w, let h, w > 0, h > 0 else { return 1.5 }
        return CGFloat(w) / CGFloat(h)
    }
    var monthKey: String { capture_dt.map { String($0.prefix(7)) } ?? "" }
    var captureDate: Date? {
        guard let s = capture_dt, s.count >= 19 else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f.date(from: String(s.prefix(19)))
    }
}

struct PhotoPage: Decodable { let next_cursor: String?; let items: [PhotoItem] }
struct Album: Codable, Identifiable, Hashable {
    let id: Int
    var name: String
    /// Everything in it, JPEGs and videos too (what this app shows: `LibraryStore.count`).
    var count: Int
    let published: Int?
    /// "date", or "manual" for an order made by hand (on the album's board).
    var order_mode: String? = nil
    var pinned: Bool? = nil
    var cover_id: String? = nil
    var created_at: Double? = nil
}
struct Folder: Decodable, Identifiable, Hashable { let path: String; let count: Int; var id: String { path } }

extension PhotoItem {
    /// In `f` or a folder inside it, as the server's `folder=` means it.
    func lies(in f: String) -> Bool {
        guard let d = folder else { return false }
        return f.isEmpty || d == f || (d.hasPrefix(f) && d.dropFirst(f.count).first == "/")
    }

    /// The RAW library's photos (a RAW never is the second half of a pair).
    var isOurs: Bool { kind == "raw" && pair_id == nil }

    /// As the copy keeps it: the folder instead of the whole path.
    func kept(root: String) -> PhotoItem {
        var p = self
        if let path {
            let base = root.hasSuffix("/") ? root : root + "/"
            p.folder = path.hasPrefix(base) ? String(path.dropFirst(base.count).split(separator: "/", omittingEmptySubsequences: false).dropLast().joined(separator: "/")) : nil
            p.path = nil
        }
        if p.keywords?.isEmpty == true { p.keywords = nil }
        return p
    }

    /// Newest first, as the server sorts.
    static func newer(_ a: PhotoItem, _ b: PhotoItem) -> Bool {
        let x = a.capture_dt ?? "", y = b.capture_dt ?? ""
        return x == y ? a.id > b.id : x > y
    }
}
