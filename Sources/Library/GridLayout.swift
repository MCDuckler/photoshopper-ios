import Foundation

/// Where every photo of a list goes: rows of one height, filled to the width, under a heading
/// per day. Worked out once for the whole list, so any place in it can be shown at once.
struct GridLayout {
    struct Section { let key: String; let items: Range<Int>; let rows: Range<Int>; let top: CGFloat; let bottom: CGFloat }
    struct Row { let items: Range<Int>; let y: CGFloat; let height: CGFloat }

    private(set) var sections: [Section] = []
    private(set) var rows: [Row] = []
    /// Left edge and width of every photo.
    private(set) var x: [CGFloat] = []
    private(set) var w: [CGFloat] = []
    private(set) var rowOf: [Int32] = []
    private(set) var height: CGFloat = 0
    let header: CGFloat
    let gap: CGFloat

    var count: Int { x.count }

    /// `keys`: runs of photos under one heading, in order: (key, how many). `lead`: room above it all.
    init(aspects: [CGFloat], keys: [(String, Int)], width: CGFloat, target: CGFloat, gap: CGFloat = 6, side: CGFloat = 12, header: CGFloat = 36, lead: CGFloat = 0) {
        self.header = header
        self.gap = gap
        height = lead
        guard width > side * 2 + 20, !aspects.isEmpty else { return }
        let room = width - side * 2
        x.reserveCapacity(aspects.count)
        w.reserveCapacity(aspects.count)
        rowOf.reserveCapacity(aspects.count)
        var y = lead, i = 0
        for (key, n) in keys {
            let first = i, firstRow = rows.count, top = y, end = min(aspects.count, i + n)
            y += header
            while i < end {
                // take photos until the row is full at the wanted height
                let start = i
                var sum: CGFloat = 0
                while i < end {
                    sum += Self.sane(aspects[i])
                    i += 1
                    if sum * target + CGFloat(i - start - 1) * gap >= room { break }
                }
                let space = room - CGFloat(i - start - 1) * gap
                let full = sum * target >= space
                let h = floor(full ? space / sum : min(space / sum, target * 1.3))
                var left = side
                for k in start..<i {
                    let wide = floor(Self.sane(aspects[k]) * h)
                    x.append(left)
                    // whole points: the last one takes what rounding left over
                    w.append(full && k == i - 1 ? side + room - left : wide)
                    rowOf.append(Int32(rows.count))
                    left += wide + gap
                }
                rows.append(Row(items: start..<i, y: y, height: h))
                y += h + gap
            }
            sections.append(Section(key: key, items: first..<end, rows: firstRow..<rows.count, top: top, bottom: y))
        }
        height = y
    }

    /// Panoramas and broken sizes must not make a row of nothing.
    private static func sane(_ a: CGFloat) -> CGFloat { a.isFinite ? min(5, max(0.25, a)) : 1.5 }

    func frame(_ i: Int) -> CGRect {
        let r = rows[Int(rowOf[i])]
        return CGRect(x: x[i], y: r.y, width: w[i], height: r.height)
    }

    /// Rows that touch `from...to`.
    func rows(from: CGFloat, to: CGFloat) -> Range<Int> {
        let a = Self.first(rows.count) { rows[$0].y + rows[$0].height >= from }
        let b = Self.first(rows.count) { rows[$0].y > to }
        return a..<max(a, b)
    }

    func sections(from: CGFloat, to: CGFloat) -> Range<Int> {
        let a = Self.first(sections.count) { sections[$0].bottom >= from }
        let b = Self.first(sections.count) { sections[$0].top > to }
        return a..<max(a, b)
    }

    func section(of item: Int) -> Int { max(0, Self.first(sections.count) { sections[$0].items.upperBound > item }) }

    /// The first photo that isn't above `y`.
    func item(at y: CGFloat) -> Int? {
        let r = Self.first(rows.count) { rows[$0].y + rows[$0].height > y }
        return r < rows.count ? rows[r].items.lowerBound : rows.last?.items.lowerBound
    }

    /// The first heading of a time ("2026", "2026:06"), or the nearest one there is.
    func section(for key: String) -> Int? {
        if let i = sections.firstIndex(where: { $0.key.hasPrefix(key) }) { return i }
        guard let a = sections.first?.key, let b = sections.last(where: { !$0.key.isEmpty })?.key else { return nil }
        let newestFirst = a >= b
        return sections.firstIndex { !$0.key.isEmpty && (newestFirst ? $0.key < key : $0.key > key) } ?? sections.count - 1
    }

    /// Years beside the scrubber: where on a track of `track` points each begins, no two closer
    /// than `apart`. `scroll`: how far the list scrolls.
    func years(track: CGFloat, scroll: CGFloat, apart: CGFloat = 24) -> [(year: String, y: CGFloat)] {
        guard scroll > 0 else { return [] }
        var out: [(year: String, y: CGFloat)] = []
        var last = ""
        for s in sections where !s.key.isEmpty && !s.key.hasPrefix(last.isEmpty ? "-" : last) {
            last = String(s.key.prefix(4))
            let y = min(1, s.top / scroll) * track
            if let o = out.last, y - o.y < apart { continue }
            out.append((last, y))
        }
        return out
    }

    /// The photo under a point, if any.
    func item(at p: CGPoint) -> Int? {
        let r = Self.first(rows.count) { rows[$0].y + rows[$0].height > p.y }
        guard r < rows.count, rows[r].y <= p.y else { return nil }
        return rows[r].items.first { p.x >= x[$0] && p.x < x[$0] + w[$0] }
    }

    /// The first index for which `ok` holds; it must hold for all after it.
    private static func first(_ n: Int, _ ok: (Int) -> Bool) -> Int {
        var lo = 0, hi = n
        while lo < hi {
            let mid = (lo + hi) / 2
            if ok(mid) { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }
}
