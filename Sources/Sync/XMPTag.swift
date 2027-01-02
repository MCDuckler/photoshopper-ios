import Foundation

struct XMPTag: Equatable {
    let id: String, hash: String, variant: String

    /// Pulls photoshopper:id / :hash / :variant out of the embedded XMP packet
    /// (first 64 KB of the JPEG is enough — the server writes it right after SOI).
    static func read(_ data: Data) -> XMPTag? {
        let head = data.prefix(65536)
        guard let s = String(data: head, encoding: .isoLatin1), s.contains("photoshopper:id=") else { return nil }
        func attr(_ name: String) -> String? {
            guard let r = s.range(of: "photoshopper:\(name)=\"") else { return nil }
            let rest = s[r.upperBound...]
            guard let end = rest.firstIndex(of: "\"") else { return nil }
            return String(rest[..<end])
        }
        guard let id = attr("id"), let hash = attr("hash") else { return nil }
        return XMPTag(id: id, hash: hash, variant: attr("variant") ?? "full")
    }
}
