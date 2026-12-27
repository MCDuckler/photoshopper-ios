import SwiftUI
import UIKit

/// Go to a time in the grid ("2026:06"), or to its top (""). A new value each time.
struct GridJump: Equatable { let key: String; let n = UUID() }

/// Where the grid stands: the day at its top. Written while scrolling, so nothing observes it.
final class GridSpot { var key: String? }

/// The library's grid. Every row's place is known before it is drawn (`GridLayout`), so a list of
/// any length scrolls the same, and only the photos on screen exist as views.
struct PhotoGrid: UIViewRepresentable {
    /// What is being looked at. Each place keeps where it was scrolled to.
    struct Place: Hashable { let scope: Scope; let sort: SortOrder; let search: LibrarySearch }

    let lib: LibraryModel
    let api: API?
    let order: Int
    let revision: Int
    let place: Place
    let selecting: Bool
    let selected: Set<String>
    let phone: Set<String>
    let rowHeight: CGFloat
    /// What the bars cover.
    let insets: UIEdgeInsets
    var jump: GridJump?
    var spot: GridSpot?
    /// Scrolls along above the photos, this high.
    var lead: (view: AnyView, height: CGFloat)?
    let open: (String) -> Void
    let refresh: () async -> Void

    func makeUIView(context: Context) -> PhotoGridView { PhotoGridView(frame: .zero) }
    func updateUIView(_ v: PhotoGridView, context: Context) { v.show(self) }
}

final class PhotoGridView: UIView, UICollectionViewDataSource, UICollectionViewDelegate, UICollectionViewDataSourcePrefetching {
    private let layout = TimeRowsLayout()
    private let list: UICollectionView
    private let puller = UIRefreshControl()
    private var now: PhotoGrid?
    private var items: [PhotoItem] = []
    private var runs: [(String, Int)] = []
    private var rowHeight: CGFloat = 120
    private var width: CGFloat = 0
    private var insets = UIEdgeInsets.zero
    /// The photo at the top of each place left behind, and how far it was from the top.
    private static var left: [PhotoGrid.Place: Anchor] = [:]
    private let scrubber = DateScrubber()
    private var leadView: (UIView & UIContentView)?
    /// To do once the width is known.
    private var waiting: Aim?
    private enum Aim { case anchor(Anchor), time(String) }
    private var ahead: [URL: Task<Void, Never>] = [:]
    private var pinch: (height: CGFloat, id: String, y: CGFloat)?

    private struct Anchor { let id: String; let y: CGFloat }

    override init(frame: CGRect) {
        list = UICollectionView(frame: frame, collectionViewLayout: layout)
        super.init(frame: frame)
        list.backgroundColor = .systemBackground
        list.contentInsetAdjustmentBehavior = .never
        list.alwaysBounceVertical = true
        list.dataSource = self
        list.delegate = self
        list.prefetchDataSource = self
        list.register(PhotoTile.self, forCellWithReuseIdentifier: "photo")
        list.register(RunHeader.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader, withReuseIdentifier: "run")
        puller.addTarget(self, action: #selector(pulled), for: .valueChanged)
        list.refreshControl = puller
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
        hold.minimumPressDuration = 0.35
        list.addGestureRecognizer(hold)
        list.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
        addSubview(list)
        addSubview(scrubber)
        scrubber.moved = { [weak self] f in self?.scrub(to: f) }
        scrubber.ended = { [weak self] in self?.redress() }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        if list.frame != bounds { list.frame = bounds }
        fit()
        placeScrubber()
    }

    /// Off screen, maybe for good: the place is remembered for the next grid that shows it.
    override func willMove(toWindow new: UIWindow?) {
        super.willMove(toWindow: new)
        if new == nil, let now { remember(now.place) }
    }

    private func remember(_ p: PhotoGrid.Place) {
        if p.search.isEmpty, width > 0 { Self.left[p] = atTop ? nil : anchor }
    }

    // MARK: what to show

    func show(_ g: PhotoGrid) {
        let old = now
        now = g
        cover(g.insets)
        if old == nil { rowHeight = g.rowHeight }
        if old?.place != g.place {
            if let old { remember(old.place) }
            fill(g, at: Self.left[g.place], fresh: true)
        } else if old?.order != g.order || old?.lead?.height != g.lead?.height {
            fill(g, at: atTop ? nil : anchor, fresh: false)
        } else if old?.revision != g.revision || old?.selecting != g.selecting || old?.selected != g.selected || old?.phone != g.phone {
            items = g.lib.items
            redress()
        }
        showLead(g)
        if let j = g.jump, j != old?.jump { aim(.time(j.key)) }
        if pinch == nil, rowHeight != g.rowHeight { rowHeight = g.rowHeight; relay(keeping: anchor) }
        fit()
        placeScrubber()
    }

    private func redress() {
        for path in list.indexPathsForVisibleItems { if let c = list.cellForItem(at: path) as? PhotoTile { dress(c, path) } }
    }

    private func showLead(_ g: PhotoGrid) {
        guard let lead = g.lead, lead.height > 0 else {
            leadView?.removeFromSuperview()
            leadView = nil
            return
        }
        let c = UIHostingConfiguration { lead.view }.margins(.all, 0)
        if let v = leadView { v.configuration = c } else {
            let v = c.makeContentView()
            v.backgroundColor = .clear
            list.addSubview(v)
            leadView = v
        }
        leadView?.frame = CGRect(x: insets.left, y: 0, width: max(0, bounds.width - insets.left - insets.right), height: lead.height)
    }

    /// Scrolls there, now or as soon as there is a width to lay out for.
    private func aim(_ a: Aim) {
        guard width > 0, !layout.grid.sections.isEmpty else { waiting = a; return }
        waiting = nil
        switch a {
        case .anchor(let a):
            if let y = offset(for: a, before: items) { list.contentOffset = CGPoint(x: 0, y: y) }
        case .time(let key):
            var y = -insets.top
            if !key.isEmpty, let s = layout.grid.section(for: key) { y += layout.grid.sections[s].top }
            list.contentOffset = CGPoint(x: 0, y: min(highest, max(-insets.top, y)))
        }
        follow()
    }

    // MARK: the scrubber

    private var topKey: String? {
        guard !layout.grid.sections.isEmpty else { return nil }
        let y = list.contentOffset.y + insets.top + 1
        let s = layout.grid.sections(from: y, to: y)
        return layout.grid.sections[min(s.lowerBound, layout.grid.sections.count - 1)].key
    }

    /// Worth it from four screens on, and only where the photos are in time.
    private var scrubs: Bool { (now?.lib.byTime ?? false) && layout.grid.height > bounds.height * 4 && bounds.height > 0 }

    private func placeScrubber() {
        scrubber.isHidden = !scrubs
        list.showsVerticalScrollIndicator = !scrubs
        guard scrubs else { return }
        let f = CGRect(x: bounds.width - insets.right - 220, y: insets.top + layout.grid.header + 6, width: 220,
                       height: max(1, bounds.height - insets.top - insets.bottom - layout.grid.header - 14))
        if scrubber.frame != f { scrubber.frame = f }
        scrubber.show(years: layout.grid.years(track: scrubber.track, scroll: highest + insets.top))
        follow()
    }

    private func follow() {
        let key = topKey
        now?.spot?.key = key
        guard scrubs else { return }
        let room = max(1, highest + insets.top)
        scrubber.follow((list.contentOffset.y + insets.top) / room, title: key.map { Period.name(String($0.prefix(Period.month))) } ?? "")
    }

    private func scrub(to f: CGFloat) {
        list.setContentOffset(CGPoint(x: 0, y: -insets.top + f * (highest + insets.top)), animated: false)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        follow()
        if scrubs, list.isDragging || list.isDecelerating || scrubber.dragging { scrubber.wake() }
    }

    private func fill(_ g: PhotoGrid, at a: Anchor?, fresh: Bool) {
        let before = items
        items = g.lib.items
        runs = g.lib.runs
        layout.grid = grid()
        list.reloadData()
        waiting = nil
        if width <= 0 { if let a { waiting = .anchor(a) }; return }
        if let a, let y = offset(for: a, before: before) { list.contentOffset = CGPoint(x: 0, y: y) }
        else if fresh || (a != nil && list.contentOffset.y > highest) { list.contentOffset = CGPoint(x: 0, y: a == nil ? -insets.top : highest) }
    }

    private func grid() -> GridLayout {
        GridLayout(aspects: items.map(\.aspect), keys: runs, width: width, target: rowHeight, lead: now?.lead?.height ?? 0)
    }

    /// New width (turned round): the same photo stays on top.
    private func fit() {
        let w = bounds.width - insets.left - insets.right
        guard w != width, w > 0 else { return }
        let a = atTop ? nil : anchor
        width = w
        relay(keeping: a)
        if let waiting { aim(waiting) }
    }

    /// The same photos in other rows.
    private func relay(keeping a: Anchor?) {
        let was = layout.grid.sections.count
        layout.grid = grid()
        if layout.grid.sections.count != was { list.reloadData() } else { layout.invalidateLayout() }
        if let a, let y = offset(for: a, before: items) { list.contentOffset = CGPoint(x: 0, y: y) }
    }

    private func cover(_ new: UIEdgeInsets) {
        guard new != insets else { return }
        let top = atTop
        // by the difference: the refresh control adds its own while it turns
        list.contentInset.top += new.top - insets.top
        list.contentInset.bottom += new.bottom - insets.bottom
        insets = new
        list.verticalScrollIndicatorInsets = UIEdgeInsets(top: new.top, left: 0, bottom: new.bottom, right: 0)
        layout.top = new.top
        layout.side = new.left
        layout.invalidateLayout()
        if top, !list.isDragging { list.contentOffset = CGPoint(x: 0, y: -list.contentInset.top) }
    }

    // MARK: staying in place

    private var atTop: Bool { list.contentOffset.y <= 1 - insets.top }
    private var highest: CGFloat { max(-insets.top, layout.grid.height + insets.bottom - bounds.height) }

    /// The first photo below the pinned heading.
    private var anchor: Anchor? {
        let y = list.contentOffset.y + insets.top + layout.grid.header
        guard let i = layout.grid.item(at: y), items.indices.contains(i) else { return nil }
        return Anchor(id: items[i].id, y: layout.grid.frame(i).minY - list.contentOffset.y)
    }

    /// Where to scroll so `a` is where it was; if it has gone, the next one that is still here.
    private func offset(for a: Anchor, before: [PhotoItem]) -> CGFloat? {
        var at = items.firstIndex { $0.id == a.id }
        if at == nil, let was = before.firstIndex(where: { $0.id == a.id }) {
            let here = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
            at = before[was...].lazy.compactMap { here[$0.id] }.first ?? before[..<was].reversed().lazy.compactMap { here[$0.id] }.first
        }
        guard let at, at < layout.grid.count else { return nil }
        return min(highest, max(-insets.top, layout.grid.frame(at).minY - a.y))
    }

    // MARK: cells

    private func index(_ p: IndexPath) -> Int { layout.grid.sections[p.section].items.lowerBound + p.item }

    private func dress(_ c: PhotoTile, _ path: IndexPath) {
        let i = index(path)
        guard let now, items.indices.contains(i) else { return }
        let p = items[i]
        c.show(p, now.api?.thumb(p), onPhone: now.phone.contains(p.id), selecting: now.selecting, selected: now.selected.contains(p.id),
               passing: scrubber.dragging)
    }

    func numberOfSections(in collectionView: UICollectionView) -> Int { layout.grid.sections.count }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { layout.grid.sections[section].items.count }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let c = collectionView.dequeueReusableCell(withReuseIdentifier: "photo", for: indexPath)
        if let c = c as? PhotoTile { dress(c, indexPath) }
        return c
    }

    func collectionView(_ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String, at indexPath: IndexPath) -> UICollectionReusableView {
        let h = collectionView.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: "run", for: indexPath)
        if let h = h as? RunHeader, let now {
            let s = layout.grid.sections[indexPath.section]
            h.show(now.lib.heading(s.key), s.items.count, side: insets.left + 12)
        }
        return h
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        let i = index(indexPath)
        guard let now, items.indices.contains(i) else { return }
        if now.selecting { now.lib.toggle(items[i].id) } else { now.open(items[i].id) }
    }

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard let api = now?.api, !scrubber.dragging else { return }
        for path in indexPaths {
            let i = index(path)
            guard items.indices.contains(i) else { continue }
            let r = api.thumb(items[i])
            guard let url = r.url, ahead[url] == nil, ImageLoader.shared.cached(r) == nil else { continue }
            ahead[url] = Task { [weak self] in
                _ = await ImageLoader.shared.image(r)
                if !Task.isCancelled { self?.ahead[url] = nil }
            }
        }
    }

    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        guard let api = now?.api else { return }
        for path in indexPaths where path.section < layout.grid.sections.count {
            let i = index(path)
            guard items.indices.contains(i), let url = api.thumb(items[i]).url else { continue }
            ahead.removeValue(forKey: url)?.cancel()
        }
    }

    // MARK: gestures

    @objc private func pulled() {
        guard let now else { return puller.endRefreshing() }
        Task { [weak self] in
            await now.refresh()
            self?.puller.endRefreshing()
        }
    }

    @objc private func held(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let now, let i = photo(at: g.location(in: list)) else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        now.lib.toggle(items[i].id)
    }

    private func photo(at p: CGPoint) -> Int? {
        guard let i = layout.grid.item(at: CGPoint(x: p.x - insets.left, y: p.y)), items.indices.contains(i) else { return nil }
        return i
    }

    /// Larger or smaller photos; the one under the fingers stays there.
    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            let p = g.location(in: list)
            guard let i = photo(at: p) ?? layout.grid.item(at: p.y), items.indices.contains(i) else { return }
            pinch = (rowHeight, items[i].id, layout.grid.frame(i).minY - list.contentOffset.y)
        case .changed:
            guard let pinch else { return }
            // in steps: every one lays out the whole list
            let h = (min(320, max(70, pinch.height * g.scale)) / 4).rounded() * 4
            guard h != rowHeight else { return }
            rowHeight = h
            relay(keeping: Anchor(id: pinch.id, y: pinch.y))
        case .ended, .cancelled, .failed:
            guard pinch != nil else { return }
            pinch = nil
            now?.lib.rowHeight = rowHeight
        default: break
        }
    }
}

/// Rows from `GridLayout`, and the current day's heading held under the top bar.
final class TimeRowsLayout: UICollectionViewLayout {
    var grid = GridLayout(aspects: [], keys: [], width: 0, target: 0)
    /// Covered by the bar above.
    var top: CGFloat = 0
    /// Left of the safe area.
    var side: CGFloat = 0

    override var collectionViewContentSize: CGSize { CGSize(width: collectionView?.bounds.width ?? 0, height: grid.height) }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        var out: [UICollectionViewLayoutAttributes] = []
        // a heading can be held far below where its day begins, so by what is on screen too
        let y = (collectionView?.contentOffset.y ?? 0) + top
        for s in grid.sections(from: min(rect.minY, y), to: rect.maxY) {
            let h = heading(s)
            if h.frame.intersects(rect) { out.append(h) }
            let first = grid.sections[s].items.lowerBound, own = grid.sections[s].rows
            for r in grid.rows(from: rect.minY, to: rect.maxY).clamped(to: own) {
                for i in grid.rows[r].items { out.append(tile(i, IndexPath(item: i - first, section: s))) }
            }
        }
        return out
    }

    override func layoutAttributesForItem(at p: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard p.section < grid.sections.count, p.item < grid.sections[p.section].items.count else { return nil }
        return tile(grid.sections[p.section].items.lowerBound + p.item, p)
    }

    override func layoutAttributesForSupplementaryView(ofKind kind: String, at p: IndexPath) -> UICollectionViewLayoutAttributes? {
        p.section < grid.sections.count ? heading(p.section) : nil
    }

    private func tile(_ i: Int, _ p: IndexPath) -> UICollectionViewLayoutAttributes {
        let a = UICollectionViewLayoutAttributes(forCellWith: p)
        a.frame = grid.frame(i).offsetBy(dx: side, dy: 0)
        return a
    }

    private func heading(_ s: Int) -> UICollectionViewLayoutAttributes {
        let a = UICollectionViewLayoutAttributes(forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader, with: IndexPath(item: 0, section: s))
        let sec = grid.sections[s]
        let held = (collectionView?.contentOffset.y ?? 0) + top
        a.frame = CGRect(x: 0, y: max(sec.top, min(held, sec.bottom - grid.header)), width: collectionView?.bounds.width ?? 0, height: grid.header)
        a.zIndex = 10
        return a
    }

    // Scrolling only moves the headings.
    override func shouldInvalidateLayout(forBoundsChange new: CGRect) -> Bool { true }

    override func invalidationContext(forBoundsChange new: CGRect) -> UICollectionViewLayoutInvalidationContext {
        let c = super.invalidationContext(forBoundsChange: new)
        let near = grid.sections(from: new.minY, to: new.maxY)
        c.invalidateSupplementaryElements(ofKind: UICollectionView.elementKindSectionHeader, at: near.map { IndexPath(item: 0, section: $0) })
        return c
    }
}

final class RunHeader: UICollectionReusableView {
    private let label = UILabel()
    private var side: CGFloat = 12

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor.systemBackground.withAlphaComponent(0.94)
        isAccessibilityElement = true
        accessibilityTraits = .header
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ title: String, _ count: Int, side: CGFloat) {
        let bold = UIFont(name: "HelveticaNeue-Bold", size: 11) ?? .boldSystemFont(ofSize: 11)
        let plain = UIFont(name: "HelveticaNeue", size: 11) ?? .systemFont(ofSize: 11)
        let t = NSMutableAttributedString(string: title, attributes: [.font: bold, .kern: 1.6, .foregroundColor: UIColor.label])
        t.append(NSAttributedString(string: "   " + count.formatted(), attributes: [.font: plain, .foregroundColor: UIColor.secondaryLabel]))
        label.attributedText = t
        accessibilityLabel = "\(title), \(count) photos"
        self.side = side
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = CGRect(x: side, y: 0, width: max(0, bounds.width - side * 2), height: bounds.height)
    }
}

/// One photo in the grid.
final class PhotoTile: UICollectionViewCell {
    private let picture = UIImageView()
    private let stars = UILabel()
    private let mark = CAShapeLayer()
    private var badge: UIView?
    private var badgeFor: String?
    private var url: URL?
    private var photo: String?
    private var loading: Task<Void, Never>?

    private static let red = UIColor(red: 0xE4 / 255, green: 0, blue: 0x2B / 255, alpha: 1)
    private static let star = Star().path(in: CGRect(x: 0, y: 0, width: 18, height: 18)).cgPath

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.clipsToBounds = true
        contentView.backgroundColor = UIColor.label.withAlphaComponent(0.06)
        contentView.layer.borderColor = Self.red.cgColor
        picture.contentMode = .scaleAspectFill
        picture.clipsToBounds = true
        contentView.addSubview(picture)
        stars.font = .systemFont(ofSize: 8)
        stars.textColor = .white
        stars.layer.shadowColor = UIColor.black.cgColor
        stars.layer.shadowOpacity = 0.6
        stars.layer.shadowRadius = 1
        stars.layer.shadowOffset = .zero
        contentView.addSubview(stars)
        mark.path = Self.star
        mark.lineWidth = 1.4
        mark.shadowColor = UIColor.black.cgColor
        mark.shadowOpacity = 0.4
        mark.shadowRadius = 1
        mark.shadowOffset = .zero
        mark.isHidden = true
        contentView.layer.addSublayer(mark)
        isAccessibilityElement = true
        accessibilityIdentifier = "photo"
    }
    required init?(coder: NSCoder) { fatalError() }

    /// `passing`: the list is being pulled through years; only what stays a moment is loaded.
    func show(_ p: PhotoItem, _ r: URLRequest?, onPhone: Bool, selecting: Bool, selected: Bool, passing: Bool = false) {
        load(r, of: p.id, passing: passing)
        picture.alpha = p.rating < 0 ? 0.35 : 1
        stars.text = p.rating > 0 ? String(repeating: "★", count: p.rating) : nil
        // no fading of marks while cells are reused
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mark.isHidden = !selecting
        mark.fillColor = selected ? Self.red.cgColor : UIColor.clear.cgColor
        mark.strokeColor = selected ? Self.red.cgColor : UIColor.white.cgColor
        contentView.layer.borderWidth = selected ? 3 : 0
        CATransaction.commit()
        if badgeFor != (onPhone ? p.id : nil) {
            badge?.removeFromSuperview()
            badge = nil
            badgeFor = onPhone ? p.id : nil
            if onPhone {
                let b = UIHostingConfiguration { PhoneBadge(id: p.id) }.margins(.all, 0).makeContentView()
                b.isUserInteractionEnabled = false
                b.backgroundColor = .clear
                contentView.addSubview(b)
                badge = b
            }
        }
        var says = [p.filename ?? "Photo"]
        if p.rating > 0 { says.append("\(p.rating) star\(p.rating == 1 ? "" : "s")") }
        if p.rating < 0 { says.append("rejected") }
        if onPhone { says.append("on the phone") }
        accessibilityLabel = says.joined(separator: ", ")
        accessibilityTraits = selected ? [.button, .selected] : .button
        setNeedsLayout()
    }

    private func load(_ r: URLRequest?, of id: String, passing: Bool) {
        guard r?.url != url || (picture.image == nil && loading == nil) else { return }
        loading?.cancel()
        loading = nil
        url = r?.url
        let ready = r.flatMap { ImageLoader.shared.cached($0) }
        // edited just now: the picture from before stays until the new one is here
        if ready != nil || photo != id { picture.image = ready }
        photo = id
        guard let r, ready == nil else { return }
        loading = Task { [weak self] in
            if passing {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled else { return }
            }
            let img = await ImageLoader.shared.image(r)
            guard let self, !Task.isCancelled, self.url == r.url else { return }
            self.loading = nil
            guard let img else { return }
            UIView.transition(with: self.picture, duration: 0.15, options: [.transitionCrossDissolve, .allowUserInteraction]) { self.picture.image = img }
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        loading?.cancel()
        loading = nil
        url = nil
        photo = nil
        picture.image = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = contentView.bounds
        picture.frame = b
        stars.frame = CGRect(x: 4, y: b.height - 14, width: max(0, b.width - 8), height: 10)
        badge?.frame = CGRect(x: b.width - 26, y: b.height - 26, width: 26, height: 26)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mark.frame = CGRect(x: 6, y: 6, width: 18, height: 18)
        CATransaction.commit()
    }
}
