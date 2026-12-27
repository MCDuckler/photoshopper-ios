import CoreGraphics

/// Where each card of Years or Months stands. All heights are known, so a date is found exactly.
struct CardStack: Equatable {
    static let gap: CGFloat = 6, heading: CGFloat = 36

    /// The upper edge of each card, its year's heading included.
    let tops: [CGFloat]
    /// Whether a card starts a new year and carries its heading.
    let headed: [Bool]
    let card: CGFloat

    init(keys: [String], card: CGFloat, headings: Bool) {
        self.card = card
        var y: CGFloat = 0
        var tops: [CGFloat] = [], headed: [Bool] = []
        for (i, k) in keys.enumerated() {
            let h = headings && (i == 0 || keys[i - 1].prefix(4) != k.prefix(4))
            tops.append(y)
            headed.append(h)
            y += (h ? Self.heading : 0) + card + Self.gap
        }
        self.tops = tops
        self.headed = headed
    }

    func height(_ i: Int) -> CGFloat { (headed[i] ? Self.heading : 0) + card }

    /// The card at the top when the list is scrolled by `y`: the first with at least half of it in sight.
    func index(at y: CGFloat) -> Int {
        var lo = 0, hi = tops.count
        while lo < hi {
            let m = (lo + hi) / 2
            if tops[m] + height(m) / 2 < y { lo = m + 1 } else { hi = m }
        }
        return max(0, min(lo, tops.count - 1))
    }
}
