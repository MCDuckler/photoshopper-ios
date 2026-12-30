import Foundation

/// Feeds: a mock-up of an Instagram profile to pick and order photos for. Much simpler than a
/// board, but kept as one (`kind` "feed"), so saving, undo and other devices' changes work alike.
///
/// A post is a `frame` item: `y` = its place, `data` {ratio?, gx?}. Its photos are `photo` items
/// with the post as parent: `x` = the slide, `data` {cx?, cy?} (which part shows, 0…1). A photo
/// without a post waits in the tray.
///
/// This file is the model: a port of Lumen's `board/feed.rs` (same sums, so both show the same
/// crops), without UIKit, so it is unit-tested.
enum FeedRatio: String, CaseIterable, Identifiable {
    /// The photo's own shape, as far as Instagram allows it.
    case original
    case tall = "3:4"
    case portrait = "4:5"
    case square = "1:1"
    case wide = "1.91:1"

    /// Profile grid: three columns of 3:4 thumbnails, whatever shape the post has.
    static let thumb: CGFloat = 3 / 4
    /// The tallest and widest a post may be.
    static let tallest: CGFloat = 3 / 4
    static let widest: CGFloat = 1.91

    var id: String { rawValue }
    var label: String { self == .original ? "Original" : rawValue }

    /// Width / height of a post whose first photo has this aspect.
    func of(_ photo: CGFloat) -> CGFloat {
        switch self {
        case .original: return min(Self.widest, max(Self.tallest, photo))
        case .tall: return Self.tallest
        case .portrait: return 4 / 5
        case .square: return 1
        case .wide: return Self.widest
        }
    }
}

/// One photo of a post, or in the tray.
struct FeedShot: Equatable, Hashable, Identifiable {
    let id: String
    let photo: String
    /// Which part shows where it is cut: 0 = left or top, 0.5 = middle, 1 = right or bottom.
    var cx: CGFloat = 0.5
    var cy: CGFloat = 0.5
}

struct FeedPost: Equatable, Hashable, Identifiable {
    let id: String
    var ratio: FeedRatio = .original
    /// Which part of the post its thumbnail shows (left to right).
    var gx: CGFloat = 0.5
    var shots: [FeedShot]
}

enum FeedCrop {
    /// The part of a photo a post of ratio `r` shows, in fractions of the photo.
    static func cut(_ photo: CGFloat, _ r: CGFloat, _ cx: CGFloat, _ cy: CGFloat) -> CGRect {
        let w = min(1, r / photo), h = min(1, photo / r)
        return CGRect(x: (1 - w) * cx, y: (1 - h) * cy, width: w, height: h)
    }

    /// The part of the photo its thumbnail in the grid shows: cut out of what the post shows.
    static func thumb(_ photo: CGFloat, _ r: CGFloat, _ cx: CGFloat, _ cy: CGFloat, _ gx: CGFloat) -> CGRect {
        let a = cut(photo, r, cx, cy), b = cut(r, FeedRatio.thumb, gx, 0.5)
        return CGRect(x: a.minX + b.minX * a.width, y: a.minY + b.minY * a.height, width: b.width * a.width, height: b.height * a.height)
    }

    /// `at` after the picture was dragged by `d`, where `room` is how far it can go.
    static func pan(_ at: CGFloat, _ d: CGFloat, room: CGFloat) -> CGFloat {
        room < 1 ? at : min(1, max(0, at - d / room))
    }
}

extension BoardItems {
    // MARK: reading a feed

    private func isPost(_ id: String?) -> Bool { id.flatMap { self[$0] }?.kind == .frame }

    private var feedFrames: [BoardItem] {
        all.filter { $0.kind == .frame }.sorted { $0.y != $1.y ? $0.y < $1.y : $0.id < $1.id }
    }

    /// The posts' ids, first in the grid first.
    var feedOrder: [String] { feedFrames.map(\.id) }

    /// The photos in `post` (nil: the tray, where photos of a deleted post are too), in order.
    private func feedPhotos(_ post: String?) -> [BoardItem] {
        all.filter { $0.kind == .photo && $0.photo_id != nil && (isPost($0.parent) ? $0.parent : nil) == post }
            .sorted { $0.x != $1.x ? $0.x < $1.x : $0.id < $1.id }
    }

    private static func shot(_ it: BoardItem) -> FeedShot? {
        it.photo_id.map { FeedShot(id: it.id, photo: $0, cx: frac(it, "cx"), cy: frac(it, "cy")) }
    }

    private static func frac(_ it: BoardItem, _ key: String) -> CGFloat {
        min(1, max(0, CGFloat(it.data[key]?.double ?? 0.5)))
    }

    /// The posts, first in the grid first. Photos `shows` refuses (deleted ones) are left out,
    /// and posts with none left.
    func feedPosts(_ shows: (String) -> Bool = { _ in true }) -> [FeedPost] {
        var inside: [String: [BoardItem]] = [:]
        for it in all where it.kind == .photo { if let p = it.parent { inside[p, default: []].append(it) } }
        return feedFrames.compactMap { f in
            let shots = (inside[f.id] ?? []).sorted { $0.x != $1.x ? $0.x < $1.x : $0.id < $1.id }
                .compactMap(Self.shot).filter { shows($0.photo) }
            guard !shots.isEmpty else { return nil }
            return FeedPost(id: f.id, ratio: f.data["ratio"]?.string.flatMap(FeedRatio.init) ?? .original, gx: Self.frac(f, "gx"), shots: shots)
        }
    }

    func feedTray(_ shows: (String) -> Bool = { _ in true }) -> [FeedShot] {
        feedPhotos(nil).compactMap(Self.shot).filter { shows($0.photo) }
    }

    /// `ids` (posts and tray photos) in the order they are read.
    func feedInOrder(_ ids: Set<String>) -> [String] {
        (feedOrder + feedPhotos(nil).map(\.id)).filter(ids.contains)
    }

    /// The photos of these posts and tray photos, in the order they are read.
    func feedPhotoIDs(_ ids: Set<String>) -> [String] {
        feedInOrder(ids).flatMap { id in isPost(id) ? feedPhotos(id) : self[id].map { [$0] } ?? [] }.compactMap(\.photo_id)
    }

    // MARK: changing it

    /// Posts get their places from `order`; ones without photos go.
    private mutating func feedSettle(_ order: [String]) {
        let empty = Set(feedOrder.filter { feedPhotos($0).isEmpty })
        for id in empty { self[id] = nil }
        for (i, id) in order.filter({ !empty.contains($0) }).enumerated() { self[id]?.y = CGFloat(i) }
    }

    private static let unit = CGRect(x: 0, y: 0, width: 1, height: 1)

    private mutating func feedNewPost() -> String {
        let it = BoardItem(kind: .frame, rect: Self.unit, z: 0)
        self[it.id] = it
        return it.id
    }

    /// Fills a post with these photo items, in this order.
    private mutating func feedFill(_ post: String, _ items: [String]) {
        for (i, id) in items.enumerated() {
            self[id]?.parent = post
            self[id]?.x = CGFloat(i)
        }
    }

    private var feedTrayEnd: CGFloat { feedPhotos(nil).last.map { $0.x + 1 } ?? 0 }

    /// New photos wait in the tray. Ones the feed has already are left where they are.
    @discardableResult
    mutating func feedAdd(_ photos: [String]) -> [String] {
        var on = photoIDs, x = feedTrayEnd, out: [String] = []
        for p in photos where on.insert(p).inserted {
            let it = BoardItem(kind: .photo, photo: p, rect: CGRect(x: x, y: 0, width: 1, height: 1), z: 0)
            self[it.id] = it
            out.append(it.id)
            x += 1
        }
        return out
    }

    /// Moves posts, and photos from the tray (each a post of its own), to before post `before`
    /// (nil: to the end), in the order given. Returns them as posts.
    @discardableResult
    mutating func feedPlace(_ ids: [String], before: String? = nil) -> [String] {
        var order = feedOrder, put: [String] = []
        for id in ids where self[id] != nil {
            if isPost(id) { put.append(id); continue }
            let p = feedNewPost()
            feedFill(p, [id])
            put.append(p)
        }
        // a post that moves can't be the mark: the next one that stays is
        let mark = before.flatMap { order.firstIndex(of: $0) }.flatMap { i in order[i...].first { !put.contains($0) } }
        order.removeAll(where: put.contains)
        order.insert(contentsOf: put, at: mark.flatMap { order.firstIndex(of: $0) } ?? order.count)
        feedSettle(order)
        return put
    }

    /// Makes one post with several photos of these posts and tray photos. It stays where the
    /// first post was, and keeps its shape.
    @discardableResult
    mutating func feedCarousel(_ ids: Set<String>) -> String? {
        let list = feedInOrder(ids)
        guard list.count > 1 else { return nil }
        var order = feedOrder
        let shots = list.flatMap { isPost($0) ? feedPhotos($0).map(\.id) : [$0] }
        let post: String
        if let p = list.first(where: { isPost($0) }) { post = p } else { post = feedNewPost(); order.append(post) }
        feedFill(post, shots)
        feedSettle(order)
        return post
    }

    /// A post for each photo of this one, side by side.
    @discardableResult
    mutating func feedSplit(_ post: String) -> [String] {
        let shots = feedPhotos(post).map(\.id)
        var order = feedOrder
        guard shots.count > 1, let at = order.firstIndex(of: post), let data = self[post]?.data else { return [] }
        var out = [post]
        for s in shots.dropFirst() {
            let p = feedNewPost()
            self[p]?.data = data
            feedFill(p, [s])
            out.append(p)
        }
        order.insert(contentsOf: out.dropFirst(), at: at + 1)
        feedSettle(order)
        return out
    }

    /// Posts go back to the tray, photos in the tray leave the feed.
    mutating func feedTakeOff(_ ids: Set<String>) {
        let order = feedOrder
        var x = feedTrayEnd
        for id in feedInOrder(ids) {
            guard isPost(id) else { self[id] = nil; continue }
            for s in feedPhotos(id).map(\.id) {
                self[s]?.parent = nil
                self[s]?.x = x
                x += 1
            }
        }
        feedSettle(order)
    }

    /// One photo of a post goes back to the tray.
    mutating func feedTakeOut(_ item: String) {
        let order = feedOrder, x = feedTrayEnd
        self[item]?.parent = nil
        self[item]?.x = x
        feedSettle(order)
    }

    /// Moves a photo of a post to slide `to`; the first one is what the grid shows.
    mutating func feedSlide(_ item: String, to: Int) {
        guard let post = self[item]?.parent else { return }
        var s = feedPhotos(post).map(\.id).filter { $0 != item }
        s.insert(item, at: min(max(0, to), s.count))
        feedFill(post, s)
    }
}

enum Feed {
    /// The feed's name as an account name.
    static func handle(_ name: String) -> String {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines).drop { $0 == "@" }.lowercased()
        let s = String(t.map { $0.isWhitespace ? "_" : $0 }.filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" })
        return s.isEmpty ? "feed" : s
    }
}
