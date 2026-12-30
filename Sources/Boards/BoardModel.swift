import Foundation

/// Boards: an endless canvas to lay photos out on and sort them by hand. P3K keeps them
/// (`/api/boards`), so the phone, the iPad and Lumen Photos all show the same arrangement.
///
/// This file is the model: items, geometry, hit testing, reading order, auto layouts and
/// merging. It is a port of Lumen's `board/mod.rs` (same numbers, so both sides lay out the
/// same) and has no UIKit in it, so it is unit-tested.
enum BoardMetrics {
    /// Long edge of a photo dropped onto a board (world units = points at 100 %).
    static let photoEdge: CGFloat = 240
    static let gap: CGFloat = 16
    /// Room above a frame's top edge for its title.
    static let framePad: CGFloat = 28
    static let minZoom: CGFloat = 0.02
    static let maxZoom: CGFloat = 8
}

enum BoardKind: String, Codable {
    case photo, frame, text, note, arrow, shape, pen

    var label: String {
        switch self {
        case .photo: return "Photo"
        case .frame: return "Frame"
        case .text: return "Text"
        case .note: return "Note"
        case .arrow: return "Arrow"
        case .shape: return "Shape"
        case .pen: return "Drawing"
        }
    }
    var editable: Bool { self == .frame || self == .text || self == .note }
}

func boardSpan(_ a: CGPoint, _ b: CGPoint) -> CGRect {
    CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
}

/// One thing on a board. Geometry in world units; `data` holds what the kind needs:
/// photo `{crop?: [x0,y0,x1,y1]}`, frame `{title}`, text `{text, size, color}`, note
/// `{text, color}`, shape `{shape: rect|ellipse, color}`, arrow `{pts: [[x,y],[x,y]], color}`
/// (absolute points), pen `{pts: [[x,y]…], color, width}` (relative to x, y).
struct BoardItem: Codable, Equatable, Identifiable {
    var id: String
    var kind: BoardKind
    var photo_id: String?
    var x: CGFloat
    var y: CGFloat
    var w: CGFloat
    var h: CGFloat
    var rot: CGFloat
    var z: CGFloat
    var parent: String?
    var data: JSONValue

    init(id: String = BoardItem.newID(), kind: BoardKind, photo: String? = nil, rect: CGRect, z: CGFloat,
         parent: String? = nil, data: JSONValue = .object([:])) {
        self.id = id
        self.kind = kind
        self.photo_id = photo
        self.x = rect.minX
        self.y = rect.minY
        self.w = max(1, rect.width)
        self.h = max(1, rect.height)
        self.rot = 0
        self.z = z
        self.parent = parent
        self.data = data
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(BoardKind.self, forKey: .kind)
        photo_id = try c.decodeIfPresent(String.self, forKey: .photo_id)
        x = try c.decodeIfPresent(CGFloat.self, forKey: .x) ?? 0
        y = try c.decodeIfPresent(CGFloat.self, forKey: .y) ?? 0
        w = try c.decodeIfPresent(CGFloat.self, forKey: .w) ?? 1
        h = try c.decodeIfPresent(CGFloat.self, forKey: .h) ?? 1
        rot = try c.decodeIfPresent(CGFloat.self, forKey: .rot) ?? 0
        z = try c.decodeIfPresent(CGFloat.self, forKey: .z) ?? 0
        parent = try c.decodeIfPresent(String.self, forKey: .parent)
        data = try c.decodeIfPresent(JSONValue.self, forKey: .data) ?? .object([:])
        if data.object == nil { data = .object([:]) }
    }

    /// What the server takes: `[A-Za-z0-9_-]`.
    static func newID() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

    var rect: CGRect {
        get { CGRect(x: x, y: y, width: w, height: h) }
        set { x = newValue.minX; y = newValue.minY; w = max(1, newValue.width); h = max(1, newValue.height) }
    }

    var text: String {
        get { data[kind == .frame ? "title" : "text"]?.string ?? "" }
        set { data[kind == .frame ? "title" : "text"] = .string(newValue) }
    }

    var colorHex: String? { data["color"]?.string }
    var fontSize: CGFloat { CGFloat(data["size"]?.double ?? 28) }

    private static func point(_ v: JSONValue) -> CGPoint? {
        guard let a = v.array, a.count >= 2, let x = a[0].double, let y = a[1].double else { return nil }
        return CGPoint(x: x, y: y)
    }
    static func json(_ p: CGPoint) -> JSONValue { .array([.number(Double(p.x)), .number(Double(p.y))]) }

    /// Arrow end points (world).
    var arrow: (CGPoint, CGPoint)? {
        guard let p = data["pts"]?.array, p.count >= 2, let a = Self.point(p[0]), let b = Self.point(p[1]) else { return nil }
        return (a, b)
    }

    /// New end points; the item's rect follows them.
    mutating func setArrow(_ a: CGPoint, _ b: CGPoint) {
        data["pts"] = .array([Self.json(a), Self.json(b)])
        rect = boardSpan(a, b)
    }

    /// Pen stroke points, relative to the item's corner.
    var penPoints: [CGPoint] { (data["pts"]?.array ?? []).compactMap(Self.point) }

    /// The photo's visible part (fractions of the image), if cropped on the board.
    var crop: CGRect? {
        guard let c = data["crop"]?.array?.compactMap(\.double), c.count == 4, c[2] > c[0], c[3] > c[1] else { return nil }
        return CGRect(x: c[0], y: c[1], width: c[2] - c[0], height: c[3] - c[1])
    }

    /// Moves the item; arrows carry their absolute points along.
    mutating func translate(_ dx: CGFloat, _ dy: CGFloat) {
        x += dx
        y += dy
        if kind == .arrow, let (a, b) = arrow {
            data["pts"] = .array([Self.json(CGPoint(x: a.x + dx, y: a.y + dy)), Self.json(CGPoint(x: b.x + dx, y: b.y + dy))])
        }
    }

    /// This item after its surrounding box `from` became `to` (resizing a selection).
    func scaled(from b: CGRect, to n: CGRect) -> BoardItem {
        let kx = n.width / max(1, b.width), ky = n.height / max(1, b.height)
        func map(_ p: CGPoint) -> CGPoint { CGPoint(x: n.minX + (p.x - b.minX) * kx, y: n.minY + (p.y - b.minY) * ky) }
        var it = self
        let o = map(CGPoint(x: x, y: y))
        it.rect = CGRect(x: o.x, y: o.y, width: w * kx, height: h * ky)
        switch kind {
        case .text: it.data["size"] = .number(Double(min(800, max(6, fontSize * ky))))
        case .pen: it.data["pts"] = .array(penPoints.map { Self.json(CGPoint(x: $0.x * kx, y: $0.y * ky)) })
        case .arrow: if let (a, c) = arrow { it.data["pts"] = .array([Self.json(map(a)), Self.json(map(c))]) }
        default: break
        }
        return it
    }

    static func fitEdge(_ aspect: CGFloat, _ edge: CGFloat) -> CGSize {
        let a = aspect.isFinite && aspect > 0 ? aspect : 1.5
        return a >= 1 ? CGSize(width: edge, height: edge / a) : CGSize(width: edge * a, height: edge)
    }

    static func photo(_ id: String, rect: CGRect, z: CGFloat, parent: String? = nil) -> BoardItem {
        BoardItem(kind: .photo, photo: id, rect: rect, z: z, parent: parent)
    }
}

/// Top-left world point of the view and the zoom (screen points per world unit).
struct BoardCamera: Codable, Equatable {
    var x: CGFloat = -40
    var y: CGFloat = -40
    var zoom: CGFloat = 1

    func toScreen(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - x) * zoom, y: (p.y - y) * zoom) }
    func toWorld(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x / zoom + x, y: p.y / zoom + y) }
    func toScreen(_ r: CGRect) -> CGRect {
        CGRect(origin: toScreen(r.origin), size: CGSize(width: r.width * zoom, height: r.height * zoom))
    }
    func visible(_ size: CGSize) -> CGRect { CGRect(x: x, y: y, width: size.width / zoom, height: size.height / zoom) }

    /// Zoom by `factor` keeping the world point under screen point `at` in place.
    mutating func zoom(by factor: CGFloat, at p: CGPoint) {
        let w = toWorld(p)
        zoom = min(BoardMetrics.maxZoom, max(BoardMetrics.minZoom, zoom * factor))
        x = w.x - p.x / zoom
        y = w.y - p.y / zoom
    }

    /// A camera showing `r` whole in `area` of the view.
    static func fit(_ r: CGRect, in area: CGRect, max top: CGFloat = 1) -> BoardCamera {
        let vw = max(10, area.width), vh = max(10, area.height)
        let z = min(top, max(BoardMetrics.minZoom, min(vw / max(1, r.width), vh / max(1, r.height))))
        return BoardCamera(x: r.midX - area.midX / z, y: r.midY - area.midY / z, zoom: z)
    }
}

/// A board as the server sends it.
struct BoardDoc: Codable {
    let id: Int
    var name: String
    var album_id: Int?
    var bg: String?
    var camera: BoardCamera?
    var version: Int?
    var items: [BoardItem]
    /// "board" or "feed" (older servers leave it out).
    var kind: String?
}

/// A row of the boards list.
struct BoardInfo: Codable, Identifiable, Hashable {
    let id: Int
    var name: String
    var album_id: Int?
    var updated_at: Double?
    var photos: Int?
    var cover_id: String?
    // of a feed (`FeedModel`)
    var kind: String?
    var posts: Int?
    var cover_ids: [String]?
}

// MARK: - The open board's items

/// Draw order = `z`, then id.
struct BoardItems {
    private(set) var all: [BoardItem] = []
    private var index: [String: Int] = [:]

    init(_ items: [BoardItem] = []) {
        all = items
        resort()
    }

    private static func before(_ a: BoardItem, _ b: BoardItem) -> Bool { a.z != b.z ? a.z < b.z : a.id < b.id }

    mutating func resort() {
        all.sort(by: Self.before)
        reindex()
    }

    private mutating func reindex() {
        index = [:]
        index.reserveCapacity(all.count)
        for (i, it) in all.enumerated() { index[it.id] = i }
    }

    /// Reading gives nil for an unknown id; setting nil deletes, setting an item adds or
    /// replaces it (draw order kept).
    subscript(id: String) -> BoardItem? {
        get { index[id].map { all[$0] } }
        set {
            switch (index[id], newValue) {
            case (let i?, let it?):
                let moved = all[i].z != it.z
                all[i] = it
                if moved { resort() }
            case (let i?, nil):
                all.remove(at: i)
                reindex()
            case (nil, let it?):
                let at = all.firstIndex { !Self.before($0, it) } ?? all.count
                all.insert(it, at: at)
                if at == all.count - 1 { index[it.id] = at } else { reindex() }
            case (nil, nil): break
            }
        }
    }

    var topZ: CGFloat { all.reduce(0) { max($0, $1.z) } }
    var bottomZ: CGFloat { all.reduce(0) { min($0, $1.z) } }
    var photoIDs: Set<String> { Set(all.compactMap(\.photo_id)) }

    /// The strip above a frame that selects it. `titleH` in world units.
    static func titleRect(_ r: CGRect, titleH: CGFloat) -> CGRect {
        CGRect(x: r.minX, y: r.minY - titleH, width: max(titleH * 3, min(r.width, titleH * 12)), height: titleH)
    }

    /// What's under world point `p`, topmost first. Frames only count by their title strip
    /// or their edge, so a drag inside a frame gets what's in it instead.
    func hit(_ p: CGPoint, edge: CGFloat, titleH: CGFloat) -> BoardItem? {
        all.last { it in
            switch it.kind {
            case .frame:
                let r = it.rect
                if Self.titleRect(r, titleH: titleH).contains(p) { return true }
                let inner = r.insetBy(dx: min(edge, r.width / 2), dy: min(edge, r.height / 2))
                return r.insetBy(dx: -edge, dy: -edge).contains(p) && !inner.contains(p)
            case .arrow:
                guard let (a, b) = it.arrow else { return false }
                return boardDistance(p, a, b) <= max(edge, 4)
            case .pen:
                guard it.rect.insetBy(dx: -edge, dy: -edge).contains(p) else { return false }
                let q = CGPoint(x: p.x - it.x, y: p.y - it.y), pts = it.penPoints
                if pts.count == 1 { return boardDistance(q, pts[0], pts[0]) <= max(edge, 4) }
                return zip(pts, pts.dropFirst()).contains { boardDistance(q, $0, $1) <= max(edge, 4) }
            default:
                return it.rect.contains(p)
            }
        }
    }

    /// Items touched by a rubber band (frames only when entirely inside).
    func touching(_ r: CGRect) -> Set<String> {
        Set(all.filter { $0.kind == .frame ? r.contains($0.rect) : r.intersects($0.rect) }.map(\.id))
    }

    func bounds(_ ids: Set<String>? = nil) -> CGRect? {
        var out: CGRect?
        for it in all where ids?.contains(it.id) ?? true { out = out?.union(it.rect) ?? it.rect }
        return out
    }

    func children(_ frame: String) -> [String] { all.filter { $0.parent == frame }.map(\.id) }

    /// Everything that moves with `ids`: the items and, for frames, what they hold (deep).
    func withChildren(_ ids: Set<String>) -> Set<String> {
        var out = Set<String>()
        var stack = Array(ids)
        while let id = stack.popLast() {
            guard let it = self[id], out.insert(id).inserted else { continue }
            if it.kind == .frame { stack += children(id) }
        }
        return out
    }

    /// The topmost frame that holds `r`'s centre (none of `skip`).
    func frame(at r: CGRect, skip: Set<String> = []) -> String? {
        let c = CGPoint(x: r.midX, y: r.midY)
        return all.last { $0.kind == .frame && !skip.contains($0.id) && $0.rect.contains(c) && $0.w * $0.h > r.width * r.height }?.id
    }

    // MARK: reading order

    /// Items in reading order: rows top to bottom (items whose middles overlap in height share
    /// a row), left to right in a row; a frame reads as one block, its contents right there.
    /// Frames are included, arrows and drawings are not.
    func readingOrder() -> [String] {
        var byParent: [String: [BoardItem]] = [:]
        var top: [BoardItem] = []
        for it in all where it.kind != .arrow && it.kind != .pen {
            // what lost its frame reads at the top level
            if let p = it.parent, p != it.id, self[p]?.kind == .frame { byParent[p, default: []].append(it) } else { top.append(it) }
        }
        var out: [String] = []
        var seen = Set<String>()
        func level(_ items: [BoardItem]) {
            for row in Self.rows(items) {
                for it in row where seen.insert(it.id).inserted {
                    out.append(it.id)
                    if it.kind == .frame { level(byParent[it.id] ?? []) }
                }
            }
        }
        level(top)
        return out
    }

    /// Frames with a title and photos (deep, in reading order, each once), only `ids` if given.
    /// Frames of the same name count as one.
    func titledFrames(_ ids: Set<String>? = nil) -> [(title: String, photos: [String])] {
        let order = readingOrder()
        var out: [(title: String, photos: [String])] = []
        for id in order {
            guard ids?.contains(id) ?? true, let f = self[id], f.kind == .frame else { continue }
            let title = f.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let inside = withChildren([id])
            let photos = order.filter { inside.contains($0) }.compactMap { self[$0]?.photo_id }
            if title.isEmpty || photos.isEmpty { continue }
            let at = out.firstIndex { $0.title.lowercased() == title.lowercased() } ?? out.count
            if at == out.count { out.append((title, [])) }
            for p in photos where !out[at].photos.contains(p) { out[at].photos.append(p) }
        }
        return out
    }

    private static func rows(_ items: [BoardItem]) -> [[BoardItem]] {
        var rows: [(top: CGFloat, bottom: CGFloat, items: [BoardItem])] = []
        for it in items.sorted(by: { $0.y != $1.y ? $0.y < $1.y : $0.x < $1.x }) {
            let t = it.y + it.h * 0.25, b = it.y + it.h * 0.75
            if let last = rows.last, t <= last.bottom, b >= last.top {
                rows[rows.count - 1] = (min(last.top, t), max(last.bottom, b), last.items + [it])
            } else {
                rows.append((t, b, [it]))
            }
        }
        return rows.map { $0.items.sorted { $0.x < $1.x } }
    }

    /// Where new things go: below everything there is.
    var freeSpot: CGPoint {
        guard let b = bounds() else { return .zero }
        return CGPoint(x: b.minX, y: b.maxY + BoardMetrics.framePad + BoardMetrics.gap * 3)
    }

    /// Folds a server copy in: items with writes still on their way keep the local state,
    /// everything else takes the server's.
    func merged(with server: [BoardItem], pending: Set<String>) -> BoardItems {
        BoardItems(server.filter { !pending.contains($0.id) } + all.filter { pending.contains($0.id) })
    }
}

func boardDistance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
    let dx = b.x - a.x, dy = b.y - a.y
    let len2 = dx * dx + dy * dy
    let t = len2 <= .ulpOfOne ? 0 : min(1, max(0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
    return hypot(p.x - a.x - t * dx, p.y - a.y - t * dy)
}

// MARK: - Layouts

struct BoardPlaced: Equatable { let id: String; var rect: CGRect }
struct BoardAspect: Equatable { let id: String; let aspect: CGFloat }

enum BoardLayout {
    /// Same-size cells / rows of equal height (like the library) / one stack of prints.
    case grid, rows, pile

    /// Places the items from `origin`, `width` wide. Same order in and out.
    static func arrange(_ items: [BoardAspect], origin: CGPoint, width: CGFloat, edge: CGFloat, _ how: BoardLayout) -> [BoardPlaced] {
        let gap = BoardMetrics.gap
        var out: [BoardPlaced] = []
        switch how {
        case .grid:
            let cell = edge + gap
            let cols = max(1, Int(((width + gap) / cell).rounded(.down)))
            for (i, it) in items.enumerated() {
                let s = BoardItem.fitEdge(it.aspect, edge)
                out.append(BoardPlaced(id: it.id, rect: CGRect(
                    x: origin.x + CGFloat(i % cols) * cell + (edge - s.width) / 2,
                    y: origin.y + CGFloat(i / cols) * cell + (edge - s.height) / 2, width: s.width, height: s.height)))
            }
        case .rows:
            let rowH = edge * 0.75
            var y = origin.y
            var row: [BoardAspect] = []
            var rowW: CGFloat = 0
            func flush(last: Bool) {
                guard !row.isEmpty else { return }
                let sum = row.reduce(0) { $0 + $1.aspect * rowH }
                let gaps = gap * CGFloat(row.count - 1)
                // a short last row keeps its natural height instead of blowing up
                let k = last && sum + gaps < width ? 1 : (width - gaps) / sum
                let h = rowH * k
                var x = origin.x
                for it in row {
                    out.append(BoardPlaced(id: it.id, rect: CGRect(x: x, y: y, width: it.aspect * h, height: h)))
                    x += it.aspect * h + gap
                }
                y += h + gap
                row = []
                rowW = 0
            }
            for it in items {
                let a = it.aspect.isFinite && it.aspect > 0 ? it.aspect : 1.5
                row.append(BoardAspect(id: it.id, aspect: a))
                rowW += a * rowH + gap
                if rowW - gap >= width { flush(last: false) }
            }
            flush(last: true)
        case .pile:
            for (i, it) in items.enumerated() {
                let s = BoardItem.fitEdge(it.aspect, edge)
                let k = Double(i % 12)
                let dx = CGFloat(sin(k * 1.7) * 10 + k * 3), dy = CGFloat(cos(k * 2.3) * 8 + k * 2)
                out.append(BoardPlaced(id: it.id, rect: CGRect(x: origin.x + dx + (edge - s.width) / 2,
                                                              y: origin.y + dy + (edge - s.height) / 2, width: s.width, height: s.height)))
            }
        }
        return out
    }

    /// A width for `n` photos so the grid comes out roughly `ratio` (w/h) shaped.
    static func naturalWidth(_ n: Int, edge: CGFloat, ratio: CGFloat) -> CGFloat {
        let cols = max(1, (CGFloat(n) * ratio).squareRoot().rounded(.up))
        return cols * (edge + BoardMetrics.gap) - BoardMetrics.gap
    }

    struct Group { let title: String; let frame: CGRect; let items: [BoardPlaced] }

    /// Lays each group into a frame of its own, frames side by side in rows.
    static func groups(_ groups: [(title: String, items: [BoardAspect])], origin: CGPoint, edge: CGFloat, maxRow: CGFloat) -> [Group] {
        let gap = BoardMetrics.gap
        var out: [Group] = []
        var x = origin.x, y = origin.y, rowH: CGFloat = 0
        for g in groups where !g.items.isEmpty {
            let placed = arrange(g.items, origin: .zero, width: min(maxRow, naturalWidth(g.items.count, edge: edge, ratio: 1.6)), edge: edge, .grid)
            let right = placed.map(\.rect.maxX).max() ?? 0, bottom = placed.map(\.rect.maxY).max() ?? 0
            let fw = max(right, edge) + 2 * gap, fh = bottom + 2 * gap
            if x > origin.x, x + fw > origin.x + maxRow {
                x = origin.x
                y += rowH + BoardMetrics.framePad + gap * 2
                rowH = 0
            }
            out.append(Group(title: g.title, frame: CGRect(x: x, y: y, width: fw, height: fh),
                             items: placed.map { BoardPlaced(id: $0.id, rect: $0.rect.offsetBy(dx: x + gap, dy: y + gap)) }))
            x += fw + gap * 3
            rowH = max(rowH, fh)
        }
        return out
    }
}

// MARK: - Snapping and aligning

/// A guide line: vertical (x = v) or horizontal (y = v), from `a` to `b` along it.
struct BoardGuide: Equatable { let vertical: Bool; let v: CGFloat; let a: CGFloat; let b: CGFloat }

/// Snaps a moving rect to the edges and centres of `others` within `tol` (world units).
func boardSnap(_ moving: CGRect, to others: [CGRect], tol: CGFloat) -> (dx: CGFloat, dy: CGFloat, guides: [BoardGuide]) {
    func xs(_ r: CGRect) -> [CGFloat] { [r.minX, r.midX, r.maxX] }
    func ys(_ r: CGRect) -> [CGFloat] { [r.minY, r.midY, r.maxY] }
    func best(_ lines: (CGRect) -> [CGFloat]) -> (d: CGFloat, line: CGFloat)? {
        let mine = lines(moving)
        var found: (d: CGFloat, line: CGFloat)?
        for o in others {
            for line in lines(o) {
                for m in mine where abs(line - m) <= tol && abs(line - m) < abs(found?.d ?? .infinity) { found = (line - m, line) }
            }
        }
        return found
    }
    let bx = best(xs), by = best(ys)
    let dx = bx?.d ?? 0, dy = by?.d ?? 0
    let moved = moving.offsetBy(dx: dx, dy: dy)
    var guides: [BoardGuide] = []
    if let line = bx?.line {
        let hits = others.filter { o in xs(o).contains { abs($0 - line) < 0.5 } } + [moved]
        guides.append(BoardGuide(vertical: true, v: line, a: hits.map(\.minY).min() ?? 0, b: hits.map(\.maxY).max() ?? 0))
    }
    if let line = by?.line {
        let hits = others.filter { o in ys(o).contains { abs($0 - line) < 0.5 } } + [moved]
        guides.append(BoardGuide(vertical: false, v: line, a: hits.map(\.minX).min() ?? 0, b: hits.map(\.maxX).max() ?? 0))
    }
    return (dx, dy, guides)
}

enum BoardAlign: CaseIterable {
    case left, centerX, right, top, centerY, bottom, spreadX, spreadY

    var label: String {
        switch self {
        case .left: return "Align Left"
        case .centerX: return "Align Centres"
        case .right: return "Align Right"
        case .top: return "Align Top"
        case .centerY: return "Align Middles"
        case .bottom: return "Align Bottom"
        case .spreadX: return "Distribute Across"
        case .spreadY: return "Distribute Down"
        }
    }
    var symbol: String {
        switch self {
        case .left: return "align.horizontal.left"
        case .centerX: return "align.horizontal.center"
        case .right: return "align.horizontal.right"
        case .top: return "align.vertical.top"
        case .centerY: return "align.vertical.center"
        case .bottom: return "align.vertical.bottom"
        case .spreadX: return "distribute.horizontal.center"
        case .spreadY: return "distribute.vertical.center"
        }
    }

    /// Where each rect goes (same order), moved only.
    func apply(_ rects: [BoardPlaced]) -> [BoardPlaced] {
        guard var b = rects.first?.rect else { return [] }
        for r in rects { b = b.union(r.rect) }
        var out = rects
        for i in out.indices {
            let r = out[i].rect
            switch self {
            case .left: out[i].rect.origin.x = b.minX
            case .centerX: out[i].rect.origin.x = b.midX - r.width / 2
            case .right: out[i].rect.origin.x = b.maxX - r.width
            case .top: out[i].rect.origin.y = b.minY
            case .centerY: out[i].rect.origin.y = b.midY - r.height / 2
            case .bottom: out[i].rect.origin.y = b.maxY - r.height
            case .spreadX, .spreadY: break
            }
        }
        guard self == .spreadX || self == .spreadY, rects.count > 2 else { return out }
        let across = self == .spreadX
        let order = rects.indices.sorted { across ? rects[$0].rect.minX < rects[$1].rect.minX : rects[$0].rect.minY < rects[$1].rect.minY }
        let total = rects.reduce(0) { $0 + (across ? $1.rect.width : $1.rect.height) }
        let gap = ((across ? b.width : b.height) - total) / CGFloat(rects.count - 1)
        var at = across ? b.minX : b.minY
        for i in order {
            if across { out[i].rect.origin.x = at; at += rects[i].rect.width + gap }
            else { out[i].rect.origin.y = at; at += rects[i].rect.height + gap }
        }
        return out
    }
}

/// Resizing by a corner (0 = top left, clockwise): the box after the finger is at `p`; the
/// opposite corner stays put.
func boardResize(_ b: CGRect, corner: Int, to p: CGPoint, keepAspect: Bool) -> CGRect {
    let anchor = [CGPoint(x: b.maxX, y: b.maxY), CGPoint(x: b.minX, y: b.maxY), CGPoint(x: b.minX, y: b.minY), CGPoint(x: b.maxX, y: b.minY)][corner & 3]
    let left = corner == 0 || corner == 3, up = corner == 0 || corner == 1
    var w = max(8, left ? anchor.x - p.x : p.x - anchor.x), h = max(8, up ? anchor.y - p.y : p.y - anchor.y)
    if keepAspect {
        let k = max(w / max(1, b.width), h / max(1, b.height))
        w = b.width * k
        h = b.height * k
    }
    return CGRect(x: left ? anchor.x - w : anchor.x, y: up ? anchor.y - h : anchor.y, width: w, height: h)
}

// MARK: - Sorting into groups

/// What a grouping needs to know about a photo.
struct BoardPhotoFacts {
    let id: String
    var rating = 0
    var date: String?       // EXIF "yyyy:MM:dd HH:mm:ss"
    var camera: String?
    var lens: String?
    var filename: String?
    var colour: Int?        // BoardColour bin
}

enum BoardSortKey: CaseIterable {
    case rating, day, month, camera, lens, burst, colour

    var label: String {
        switch self {
        case .rating: return "Rating"
        case .day: return "Day"
        case .month: return "Month"
        case .camera: return "Camera"
        case .lens: return "Lens"
        case .burst: return "Burst"
        case .colour: return "Colour"
        }
    }

    /// Photo id → (sort key, group title).
    func groups(_ photos: [BoardPhotoFacts]) -> [String: (key: String, title: String)] {
        var out: [String: (key: String, title: String)] = [:]
        if self == .burst {
            for p in photos { out[p.id] = ("~", "Singles") }
            let sorted = photos.sorted { ($0.date ?? "", $0.filename ?? "") < ($1.date ?? "", $1.filename ?? "") }
            for run in BoardSortKey.bursts(sorted) {
                let d = sorted[run.lowerBound].date ?? ""
                for p in sorted[run] { out[p.id] = ("0" + d, "Burst " + String(d.dropFirst(11).prefix(8))) }
            }
            return out
        }
        for p in photos { out[p.id] = one(p) }
        return out
    }

    private func one(_ p: BoardPhotoFacts) -> (key: String, title: String) {
        switch self {
        case .rating:
            let t = p.rating < 0 ? "Rejected" : p.rating == 0 ? "Unrated" : String(repeating: "★", count: p.rating)
            return (String(format: "%02d", 10 - p.rating), t)
        case .day, .month:
            let k = String((p.date ?? "").prefix(self == .day ? 10 : 7))
            return (k, BoardSortKey.dateTitle(k))
        case .camera:
            let c = p.camera.flatMap { $0.isEmpty ? nil : $0 } ?? "Unknown Camera"
            return (c, c)
        case .lens:
            let l = p.lens.flatMap { $0.isEmpty ? nil : $0 } ?? "Unknown Lens"
            return (l, l)
        case .colour, .burst:
            guard let c = p.colour else { return ("~", "Not Loaded Yet") }
            return ("\(c)", BoardColour.names[c])
        }
    }

    static func dateTitle(_ key: String) -> String {
        let n = key.split(separator: ":").compactMap { Int($0) }
        let months = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
        guard n.count >= 2, (1...12).contains(n[1]) else { return "No Date" }
        return n.count >= 3 ? "\(n[2]) \(months[n[1] - 1]) \(n[0])" : "\(months[n[1] - 1]) \(n[0])"
    }

    /// Seconds on a running clock, good enough to compare neighbours.
    static func seconds(_ d: String?) -> Int? {
        let n = (d ?? "").prefix(19).split(whereSeparator: { $0 == ":" || $0 == " " }).compactMap { Int($0) }
        guard n.count == 6 else { return nil }
        return ((n[0] * 372 + n[1] * 31 + n[2]) * 24 + n[3]) * 3600 + n[4] * 60 + n[5]
    }

    /// Runs of at least three frames from one camera, each at most a second after the last.
    static func bursts(_ p: [BoardPhotoFacts]) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var start = 0
        for i in 1..<(p.count + 1) where !p.isEmpty {
            var joined = false
            if i < p.count, p[i].camera != nil, p[i].camera == p[i - 1].camera, let a = seconds(p[i - 1].date), let b = seconds(p[i].date) { joined = (0...1).contains(b - a) }
            if !joined {
                if i - start >= 3 { out.append(start..<i) }
                start = i
            }
        }
        return out
    }
}

enum BoardColour {
    static let names = ["Red", "Orange", "Yellow", "Green", "Teal", "Blue", "Purple", "Pink", "Black & White / Muted"]

    /// The hue most saturated pixels share (RGBA bytes), or the last bin when little is saturated.
    static func bin(rgba: [UInt8]) -> Int {
        var votes = [Double](repeating: 0, count: 8)
        var satSum = 0.0, n = 0.0
        for i in stride(from: 0, to: rgba.count - 3, by: 4) {
            let r = Double(rgba[i]) / 255, g = Double(rgba[i + 1]) / 255, b = Double(rgba[i + 2]) / 255
            let mx = max(r, g, b), mn = min(r, g, b), d = mx - mn
            let s = mx > 0 ? d / mx : 0
            n += 1
            satSum += s
            if s < 0.25 || mx < 0.15 { continue }
            var h = mx == r ? (g - b) / d : mx == g ? (b - r) / d + 2 : (r - g) / d + 4
            if h < 0 { h += 6 }
            h *= 60
            let bin = h < 15 || h >= 340 ? 0 : h < 40 ? 1 : h < 70 ? 2 : h < 160 ? 3 : h < 195 ? 4 : h < 255 ? 5 : h < 290 ? 6 : 7
            votes[bin] += s * mx
        }
        if n == 0 || satSum / n < 0.12 { return 8 }
        return votes.indices.max { votes[$0] < votes[$1] } ?? 8
    }
}

// MARK: - Sync

/// One write to send: the item's state after it (nil = deleted) and when it was made.
struct BoardWrite: Codable, Equatable {
    var id: String
    var item: BoardItem?
    var ts: Double

    /// As `POST /api/boards/{id}/ops` takes it.
    var op: JSONValue {
        if let item, let v = try? JSONEncoder().encode(item), let j = JSONValue.decode(v) {
            // absent and null parents mean the same; say it outright so a write can clear it
            var o = j.object ?? [:]
            if item.parent == nil { o["parent"] = .null }
            return .object(["op": "put", "ts": .number(ts), "item": .object(o)])
        }
        return .object(["op": "del", "ts": .number(ts), "id": .string(id)])
    }
}

/// Writes waiting per board; a newer write to an item replaces the older one.
struct BoardQueue: Codable {
    var boards: [Int: [BoardWrite]] = [:]

    var count: Int { boards.values.reduce(0) { $0 + $1.count } }

    mutating func add(_ board: Int, _ w: [BoardWrite]) {
        let ids = Set(w.map(\.id))
        boards[board] = (boards[board] ?? []).filter { !ids.contains($0.id) } + w
    }

    /// Sent: drops exactly what went (a newer write to the same item stays).
    mutating func sent(_ board: Int, _ batch: [BoardWrite]) {
        let went = Dictionary(batch.map { ($0.id, $0.ts) }, uniquingKeysWith: { a, _ in a })
        let left = (boards[board] ?? []).filter { went[$0.id] != $0.ts }
        boards[board] = left.isEmpty ? nil : left
    }
}
