import SwiftUI
import UIKit

struct BoardCanvas: UIViewRepresentable {
    @ObservedObject var session: BoardSession
    let openPhoto: (String) -> Void

    func makeUIView(context: Context) -> BoardCanvasView {
        let v = BoardCanvasView(session)
        session.canvas = v
        return v
    }
    func updateUIView(_ v: BoardCanvasView, context: Context) {
        v.openPhoto = openPhoto
        v.sync()
    }
    static func dismantleUIView(_ v: BoardCanvasView, coordinator: ()) { v.stop() }
}

/// The endless canvas.
///
/// One finger: on an item moves it, on empty canvas pans (in multi-select: selects by box).
/// Two fingers: always pan and zoom, whatever the tool. Tap selects, double tap opens a photo
/// or edits text, touch-and-hold adds to the selection (and drags on), on empty canvas it
/// starts a selection box. Trackpad scroll and pinch work as two fingers do.
final class BoardCanvasView: UIView, UIGestureRecognizerDelegate, UITextViewDelegate, UIDropInteractionDelegate {
    var openPhoto: (String) -> Void = { _ in }

    private let s: BoardSession
    private var cam = BoardCamera() { didSet { if cam != oldValue { cameraMoved() } } }
    private var placed = false              // the first camera is set
    private let grid = CAShapeLayer()
    private let world = CALayer()
    private let dropFrame = CAShapeLayer()
    private let outline = CAShapeLayer()
    private let handles = CAShapeLayer()
    private let guideLines = CAShapeLayer()
    private let sketch = CAShapeLayer()     // the box, frame, arrow or stroke being drawn
    private let mini = BoardMinimap()
    private var nodes: [String: BoardNode] = [:]
    private var order: [String] = []
    private let images = BoardImages()
    private var imagePass: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?

    private let one = UIPanGestureRecognizer()
    private let two = UIPanGestureRecognizer()
    private let pinch = UIPinchGestureRecognizer()
    private let hold = UILongPressGestureRecognizer()
    private let tap = UITapGestureRecognizer()
    private let doubleTap = UITapGestureRecognizer()

    private enum Drag {
        case none
        case pan
        case move(start: CGPoint, orig: [BoardItem], moving: Set<String>)
        case resize(corner: Int, box: CGRect, orig: [BoardItem], keep: Bool)
        case arrowEnd(first: Bool, orig: BoardItem)
        case band(start: CGPoint, base: Set<String>)
        case create(BoardKind, start: CGPoint)
        case pen([CGPoint])
    }
    private var drag = Drag.none
    private var dragSel: Set<String> = []       // the selection before the drag, to go back to
    private var finger = CGPoint.zero
    private var moved = false                   // a held item stays put until the finger really moves
    private var guides: [BoardGuide] = []
    private var target: String?                 // the frame a drop would land in
    private var glide = CGPoint.zero            // points per second
    private var link: CADisplayLink?
    private var lastTick: CFTimeInterval = 0
    private var flight: (from: BoardCamera, to: BoardCamera, start: CFTimeInterval)?

    private var editor: UITextView?
    private var editBefore: BoardState?

    init(_ session: BoardSession) {
        s = session
        super.init(frame: .zero)
        clipsToBounds = true
        isMultipleTouchEnabled = true
        for l in [grid, world, dropFrame, outline, handles, guideLines, sketch] as [CALayer] { layer.addSublayer(l) }
        world.anchorPoint = .zero
        world.position = .zero
        outline.fillColor = nil
        outline.lineWidth = 2
        handles.lineWidth = 1.5
        guideLines.lineWidth = 1
        dropFrame.lineWidth = 2
        sketch.lineWidth = 1.5
        mini.jump = { [weak self] p in self?.centre(on: p) }
        addSubview(mini)
        images.onReady = { [weak self] in self?.loadImages(soon: true) }

        one.maximumNumberOfTouches = 1
        two.minimumNumberOfTouches = 2
        two.allowedScrollTypesMask = .all
        hold.minimumPressDuration = 0.35
        doubleTap.numberOfTapsRequired = 2
        one.addTarget(self, action: #selector(onOne))
        two.addTarget(self, action: #selector(onTwo))
        pinch.addTarget(self, action: #selector(onPinch))
        hold.addTarget(self, action: #selector(onHold))
        tap.addTarget(self, action: #selector(onTap))
        doubleTap.addTarget(self, action: #selector(onDoubleTap))
        for g in [one, two, pinch, hold, tap, doubleTap] as [UIGestureRecognizer] {
            g.delegate = self
            addGestureRecognizer(g)
        }
        addInteraction(UIDropInteraction(delegate: self))
        paint()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (v: BoardCanvasView, _: UITraitCollection) in v.paint(); v.sync() }
        NotificationCenter.default.addObserver(self, selector: #selector(keyboard(_:)), name: UIResponder.keyboardWillShowNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Leaving the board: the display link holds the view, so it has to go.
    func stop() {
        endEditing(true)
        saveCamera()
        link?.invalidate()
        link = nil
        imagePass?.cancel()
        settleTask?.cancel()
    }

    private var dark: Bool { traitCollection.userInterfaceStyle == .dark }
    private var scale: CGFloat { max(2, traitCollection.displayScale) }

    private func quietly(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    private func paint() {
        backgroundColor = dark ? UIColor(white: 0.09, alpha: 1) : UIColor(white: 0.985, alpha: 1)
        grid.fillColor = (dark ? UIColor.white : UIColor.black).withAlphaComponent(0.14).cgColor
        grid.strokeColor = nil
        outline.strokeColor = UIColor.p3kRed.cgColor
        handles.fillColor = UIColor.white.cgColor
        handles.strokeColor = UIColor.p3kRed.cgColor
        guideLines.strokeColor = UIColor.systemOrange.cgColor
        dropFrame.fillColor = UIColor.p3kRed.withAlphaComponent(0.06).cgColor
        dropFrame.strokeColor = UIColor.p3kRed.cgColor
        sketch.strokeColor = UIColor.p3kRed.cgColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = min(150, bounds.width * 0.3)
        mini.frame = CGRect(x: bounds.maxX - w - 10, y: bounds.maxY - w * 0.7 - 10, width: w, height: w * 0.7)
        if !placed, bounds.width > 0, !s.items.all.isEmpty { showStart() }
        cameraMoved()
    }

    // MARK: drawing

    /// Brings the layers in line with the session.
    func sync() {
        quietly {
            let items = s.items.all
            var alive = Set<String>()
            for it in items {
                alive.insert(it.id)
                let node: BoardNode
                if let n = nodes[it.id], n.item.kind == it.kind { node = n } else {
                    nodes[it.id]?.root.removeFromSuperlayer()
                    node = BoardNode(it)
                    nodes[it.id] = node
                    order = []
                }
                node.update(it, photo: it.photo_id.flatMap { s.photos[$0] }, dark: dark, zoom: cam.zoom, scale: scale)
                if it.id == s.editing { node.hideText(true) }
            }
            for (id, n) in nodes where !alive.contains(id) {
                n.root.removeFromSuperlayer()
                nodes[id] = nil
            }
            let ids = items.map(\.id)
            if ids != order {
                world.sublayers = ids.compactMap { nodes[$0]?.root }
                order = ids
            }
            drawGrid()
            drawOverlay()
        }
        drawMinimap()
        loadImages()
    }

    /// Only what's under the finger moved.
    private func syncMoving(_ ids: some Sequence<String>) {
        quietly {
            for id in ids {
                guard let it = s.items[id], let n = nodes[id] else { continue }
                n.update(it, photo: it.photo_id.flatMap { s.photos[$0] }, dark: dark, zoom: cam.zoom, scale: scale)
            }
            drawOverlay()
        }
    }

    private func cameraMoved() {
        guard bounds.width > 0 else { return }
        quietly {
            world.setAffineTransform(CGAffineTransform(a: cam.zoom, b: 0, c: 0, d: cam.zoom, tx: -cam.x * cam.zoom, ty: -cam.y * cam.zoom))
            for n in nodes.values where n.item.kind == .frame { n.zoomed(cam.zoom, scale: scale, settle: false) }
            drawGrid()
            drawOverlay()
        }
        placeEditor()
        drawMinimap()
        loadImages(soon: true)
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            if !Task.isCancelled { self?.settled() }
        }
    }

    private func settled() {
        quietly { for n in nodes.values { n.zoomed(cam.zoom, scale: scale) } }
        loadImages()
        saveCamera()
    }

    private func drawGrid() {
        guard s.bg != "plain", bounds.width > 0 else { grid.path = nil; return }
        // the spacing doubles as you zoom out, so there are never more than a few hundred
        var step: CGFloat = 24
        while step * cam.zoom < 20 { step *= 2 }
        while step * cam.zoom > 56 { step /= 2 }
        let p = CGMutablePath()
        let v = cam.visible(bounds.size)
        var xs: [CGFloat] = [], ys: [CGFloat] = []
        var x = (v.minX / step).rounded(.up) * step
        while x <= v.maxX { xs.append((x - cam.x) * cam.zoom); x += step }
        var y = (v.minY / step).rounded(.up) * step
        while y <= v.maxY { ys.append((y - cam.y) * cam.zoom); y += step }
        if s.bg == "grid" {
            for x in xs { p.addRect(CGRect(x: x, y: 0, width: 0.5, height: bounds.height)) }
            for y in ys { p.addRect(CGRect(x: 0, y: y, width: bounds.width, height: 0.5)) }
        } else {
            for y in ys { for x in xs { p.addRect(CGRect(x: x - 0.8, y: y - 0.8, width: 1.6, height: 1.6)) } }
        }
        grid.path = p
    }

    /// The box around the selection, unless there's nothing to resize.
    private var box: CGRect? { s.editing == nil ? s.items.bounds(s.sel) : nil }

    private var singleArrow: BoardItem? {
        guard s.sel.count == 1, let id = s.sel.first, let it = s.items[id], it.kind == .arrow else { return nil }
        return it
    }

    private var handlePoints: [CGPoint] {
        if case .move = drag { return [] }
        if let a = singleArrow?.arrow { return [cam.toScreen(a.0), cam.toScreen(a.1)] }
        guard let b = box.map({ cam.toScreen($0) }) else { return [] }
        return [CGPoint(x: b.minX, y: b.minY), CGPoint(x: b.maxX, y: b.minY), CGPoint(x: b.maxX, y: b.maxY), CGPoint(x: b.minX, y: b.maxY)]
    }

    private func drawOverlay() {
        let sel = CGMutablePath()
        for id in s.sel {
            guard let it = s.items[id], it.kind != .arrow else { continue }
            sel.addRect(cam.toScreen(it.rect).insetBy(dx: -1, dy: -1))
        }
        if s.sel.count > 1, let b = box { sel.addRect(cam.toScreen(b).insetBy(dx: -5, dy: -5)) }
        outline.path = sel
        let h = CGMutablePath()
        for p in handlePoints { h.addEllipse(in: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)) }
        handles.path = h
        let g = CGMutablePath()
        for l in guides {
            let a = cam.toScreen(l.vertical ? CGPoint(x: l.v, y: l.a) : CGPoint(x: l.a, y: l.v))
            let b = cam.toScreen(l.vertical ? CGPoint(x: l.v, y: l.b) : CGPoint(x: l.b, y: l.v))
            g.move(to: a)
            g.addLine(to: b)
        }
        guideLines.path = g
        dropFrame.path = target.flatMap { s.items[$0] }.map { CGPath(rect: cam.toScreen($0.rect), transform: nil) }
        drawSketch()
    }

    private func drawSketch() {
        sketch.fillColor = UIColor.p3kRed.withAlphaComponent(0.1).cgColor
        sketch.lineWidth = 1.5
        let p = cam.toWorld(finger)
        switch drag {
        case .band(let a, _): sketch.path = CGPath(rect: cam.toScreen(boardSpan(a, p)), transform: nil)
        case .create(.arrow, let a):
            sketch.fillColor = nil
            sketch.path = BoardNode.arrowPath(cam.toScreen(a), finger)
        case .create(_, let a):
            let r = cam.toScreen(boardSpan(a, p))
            sketch.path = CGPath(rect: r, transform: nil)
        case .pen(let pts):
            sketch.fillColor = nil
            sketch.lineWidth = 3
            sketch.path = BoardNode.polyline(pts.map { cam.toScreen($0) })
        default: sketch.path = nil
        }
    }

    private func drawMinimap() {
        let all = s.items.bounds()
        let v = cam.visible(bounds.size)
        mini.isHidden = !s.minimap || s.editing != nil || all == nil || all.map { v.contains($0) } ?? true
        if let all, !mini.isHidden { mini.show(s.items.all, bounds: all.union(v), view: v, dark: dark) }
    }

    // MARK: pictures

    private func loadImages(soon: Bool = false) {
        guard soon else { return fillImages() }
        guard imagePass == nil else { return }
        imagePass = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 90_000_000)
            guard let self else { return }
            self.imagePass = nil
            if !Task.isCancelled { self.fillImages() }
        }
    }

    private func fillImages() {
        guard bounds.width > 0 else { return }
        let v = cam.visible(bounds.size)
        let near = v.insetBy(dx: -v.width * 0.4, dy: -v.height * 0.4)
        let far = v.insetBy(dx: -v.width * 1.5, dy: -v.height * 1.5)
        images.begin()
        quietly {
            // on screen first, then the margin around it
            var margin: [BoardNode] = []
            for n in nodes.values where n.item.kind == .photo {
                if n.item.rect.intersects(v) { show(n) }
                else if n.item.rect.intersects(near) { margin.append(n) }
                else if n.imageKey != nil, !n.item.rect.intersects(far) {
                    n.root.contents = nil
                    n.imageKey = nil
                }
            }
            for n in margin { show(n) }
        }
        images.pump()
    }

    private func show(_ n: BoardNode) {
        guard let p = n.item.photo_id.flatMap({ s.photos[$0] }) else { return }
        let crop = n.item.crop.map { max($0.width, $0.height) } ?? 1
        let px = max(n.item.w, n.item.h) * cam.zoom * scale / max(0.1, crop)
        guard let got = images.image(p, px: px, api: s.api), got.key != n.imageKey else { return }
        n.root.contents = got.image.cgImage
        n.imageKey = got.key
    }

    // MARK: the camera

    private var cameraKey: String { "boardCamera-" + s.target.key }

    private func saveCamera() {
        guard placed, let d = try? JSONEncoder().encode(cam) else { return }
        UserDefaults.standard.set(d, forKey: cameraKey)
    }

    /// Where this phone last looked, or everything. (The desktop's camera is its own: a view
    /// made for a big screen shows a corner on a small one.)
    func showStart() {
        guard bounds.width > 0, !placed else { return }
        placed = true
        if let d = UserDefaults.standard.data(forKey: cameraKey), let c = try? JSONDecoder().decode(BoardCamera.self, from: d), c.zoom > 0,
           s.items.all.isEmpty || s.items.all.contains(where: { $0.rect.intersects(c.visible(bounds.size)) }) {
            cam = c
        } else {
            showAll(animated: false)
        }
    }

    func showAll(animated: Bool) { show(s.items.bounds() ?? CGRect(x: 0, y: 0, width: 600, height: 600), animated: animated) }

    func show(_ r: CGRect?, animated: Bool, max top: CGFloat = 1, onlyIfHidden: Bool = false) {
        guard let r, bounds.width > 0 else { return }
        if onlyIfHidden, cam.visible(bounds.size).contains(r) { return }
        placed = true
        // room for the outer frame titles
        fly(to: .fit(r, in: bounds.inset(by: UIEdgeInsets(top: 40, left: 20, bottom: 24, right: 20)), max: top), animated: animated)
    }

    func reveal(_ id: String) {
        guard let it = s.items[id] else { return }
        let room = bounds.insetBy(dx: bounds.width * 0.15, dy: bounds.height * 0.15)
        fly(to: .fit(it.rect, in: room, max: 1), animated: true)
    }

    private func centre(on p: CGPoint) {
        halt()
        cam.x = p.x - bounds.width / 2 / cam.zoom
        cam.y = p.y - bounds.height / 2 / cam.zoom
    }

    /// The world point in the middle of the view.
    var middle: CGPoint { cam.toWorld(CGPoint(x: bounds.midX, y: bounds.midY)) }

    private func fly(to c: BoardCamera, animated: Bool) {
        halt()
        guard animated, !UIAccessibility.isReduceMotionEnabled else { cam = c; return }
        flight = (cam, c, CACurrentMediaTime())
        run()
    }

    private func halt() {
        flight = nil
        glide = .zero
    }

    private func run() {
        guard link == nil else { return }
        lastTick = CACurrentMediaTime()
        let l = CADisplayLink(target: self, selector: #selector(tick))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        let dt = CGFloat(min(0.05, now - lastTick))
        lastTick = now
        var busy = false
        if let f = flight {
            let t = CGFloat(min(1, (now - f.start) / 0.32))
            let e = 1 - (1 - t) * (1 - t) * (1 - t)
            // zoom moves evenly on a log scale; the middle of the view travels in a line
            let z = f.from.zoom * pow(f.to.zoom / f.from.zoom, e)
            let half = CGPoint(x: bounds.width / 2, y: bounds.height / 2)
            let a = f.from.toWorld(half), b = f.to.toWorld(half)
            cam = t >= 1 ? f.to : BoardCamera(x: a.x + (b.x - a.x) * e - half.x / z, y: a.y + (b.y - a.y) * e - half.y / z, zoom: z)
            if t >= 1 { flight = nil } else { busy = true }
        } else if abs(glide.x) + abs(glide.y) > 12 {
            cam = BoardCamera(x: cam.x - glide.x * dt / cam.zoom, y: cam.y - glide.y * dt / cam.zoom, zoom: cam.zoom)
            let k = pow(0.035, dt)
            glide = CGPoint(x: glide.x * k, y: glide.y * k)
            busy = true
        }
        // a drag near the edge moves the view along
        let push = edgePush
        if push != .zero {
            cam = BoardCamera(x: cam.x + push.x * dt / cam.zoom, y: cam.y + push.y * dt / cam.zoom, zoom: cam.zoom)
            dragMoved()
            busy = true
        }
        if !busy, !dragsAlongEdges {
            link?.invalidate()
            link = nil
        }
    }

    private var dragsAlongEdges: Bool {
        switch drag {
        case .move, .band, .create, .resize: return true
        default: return false
        }
    }

    private var edgePush: CGPoint {
        guard dragsAlongEdges else { return .zero }
        func push(_ v: CGFloat, _ size: CGFloat) -> CGFloat {
            let zone: CGFloat = 40
            if v < zone { return -(zone - max(0, v)) / zone * 700 }
            if v > size - zone { return (zone - max(0, size - v)) / zone * 700 }
            return 0
        }
        return CGPoint(x: push(finger.x, bounds.width), y: push(finger.y, bounds.height))
    }

    // MARK: touches

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool {
        let pair = [g, o]
        // the first tap selects at once, without waiting whether a second one comes
        return pair.allSatisfy { $0 === two || $0 === pinch } || pair.allSatisfy { $0 === tap || $0 === doubleTap }
    }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        // resting the pen before a stroke isn't a touch-and-hold
        g === hold ? s.tool == .select : true
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let v = touch.view else { return true }
        return !(v.isDescendant(of: mini) || (editor.map { v.isDescendant(of: $0) } ?? false))
    }

    private func hit(_ p: CGPoint) -> BoardItem? {
        s.items.hit(cam.toWorld(p), edge: 10 / cam.zoom, titleH: BoardNode.titleH(cam.zoom))
    }

    private func handle(at p: CGPoint) -> Int? {
        let pts = handlePoints
        guard let i = pts.indices.min(by: { hypot(pts[$0].x - p.x, pts[$0].y - p.y) < hypot(pts[$1].x - p.x, pts[$1].y - p.y) }) else { return nil }
        // small things keep a middle to grab: the handles reach less far in
        let b = box.map { cam.toScreen($0) } ?? .zero
        let reach = min(22, max(9, min(b.width, b.height) * 0.3))
        return hypot(pts[i].x - p.x, pts[i].y - p.y) < (singleArrow == nil ? reach : 22) ? i : nil
    }

    private func beginMove(at p: CGPoint) {
        let ids = s.items.withChildren(s.sel)
        s.holding = ids
        moved = false
        drag = .move(start: cam.toWorld(p), orig: s.items.all.filter { ids.contains($0.id) }, moving: ids)
    }

    private func beginDrag(at p: CGPoint) {
        endEditing(true)
        dragSel = s.sel
        let w = cam.toWorld(p)
        switch s.tool {
        case .frame: drag = .create(.frame, start: w)
        case .shape: drag = .create(.shape, start: w)
        case .arrow: drag = .create(.arrow, start: w)
        case .pen: drag = .pen([w])
        case .note, .text: drag = .pan
        case .select:
            if let i = handle(at: p) {
                let ids = s.items.withChildren(s.sel)
                s.holding = ids
                if let a = singleArrow { drag = .arrowEnd(first: i == 0, orig: a); return run() }
                let keep = s.selected.count > 1 || s.selected.contains { $0.kind == .photo || $0.kind == .text }
                drag = .resize(corner: i, box: box ?? .zero, orig: s.items.all.filter { ids.contains($0.id) }, keep: keep)
            } else if let it = hit(p), s.sel.contains(it.id) || it.kind == .frame || max(it.w, it.h) * cam.zoom > 22 {
                // from far out, where photos are specks, a drag pans instead of nudging one
                if !s.sel.contains(it.id) { s.sel = s.multi ? s.sel.union([it.id]) : [it.id] }
                beginMove(at: p)
            } else if s.multi {
                drag = .band(start: w, base: s.sel)
            } else {
                drag = .pan
            }
        }
        if dragsAlongEdges { run() }
    }

    private func dragMoved() {
        let w = cam.toWorld(finger)
        switch drag {
        case .none, .pan: break
        case .move(let start, let orig, let moving):
            if !moved {
                let from = cam.toScreen(start)
                guard hypot(finger.x - from.x, finger.y - from.y) > 8 else { return }
                moved = true
            }
            var dx = w.x - start.x, dy = w.y - start.y
            let old = guides
            guides = []
            let mine = orig.filter { s.sel.contains($0.id) }
            if s.snapping, let first = mine.first {
                let b = mine.reduce(first.rect) { $0.union($1.rect) }.offsetBy(dx: dx, dy: dy)
                let near = cam.visible(bounds.size).union(b)
                let others = s.items.all.filter { !moving.contains($0.id) && $0.kind != .pen && $0.kind != .arrow && $0.rect.intersects(near) }.prefix(400).map(\.rect)
                let r = boardSnap(b, to: Array(others), tol: 7 / cam.zoom)
                dx += r.dx
                dy += r.dy
                guides = r.guides
            }
            if !guides.isEmpty, guides.map(\.v) != old.map(\.v) { Haptics.tick() }
            s.setLive(orig.map { var it = $0; it.translate(dx, dy); return it })
            // the frame that would take it
            let lead = mine.first { $0.kind != .frame }.flatMap { s.items[$0.id] }
            target = lead.flatMap { s.items.frame(at: $0.rect, skip: moving) }
            if let t = target, lead?.parent == t { target = nil }
            syncMoving(moving)
        case .resize(let corner, let box, let orig, let keep):
            let n = boardResize(box, corner: corner, to: w, keepAspect: keep)
            // a frame alone changes its own size, not what's in it
            let solo = s.sel.count == 1 ? orig.first { $0.id == s.sel.first && $0.kind == .frame } : nil
            s.setLive((solo.map { [$0] } ?? orig).map { $0.scaled(from: box, to: n) })
            syncMoving(orig.map(\.id))
        case .arrowEnd(let first, let orig):
            guard let (a, b) = orig.arrow else { return }
            var it = orig
            it.setArrow(first ? w : a, first ? b : w)
            s.setLive([it])
            syncMoving([it.id])
        case .band(let start, let base):
            let now = base.union(s.items.touching(boardSpan(start, w)))
            if now != s.sel { s.sel = now }
            quietly { drawOverlay() }
        case .create: quietly { drawOverlay() }
        case .pen(var pts):
            if let l = pts.last, hypot(l.x - w.x, l.y - w.y) * cam.zoom > 2 {
                pts.append(w)
                drag = .pen(pts)
            }
            quietly { drawOverlay() }
        }
    }

    private func dragEnded(cancelled: Bool) {
        let d = drag
        let w = cam.toWorld(finger)
        drag = .none
        guides = []
        target = nil
        s.holding = []
        if cancelled {
            switch d {
            case .move(_, let orig, _), .resize(_, _, let orig, _): s.setLive(orig)
            case .arrowEnd(_, let orig): s.setLive([orig])
            default: break
            }
            s.sel = dragSel.filter { s.items[$0] != nil }
            return s.commit([])
        }
        switch d {
        case .none, .pan: break
        case .move(_, let orig, let moving):
            // what moved into (or out of) a frame joins it
            for id in s.sel {
                guard var it = s.items[id], it.kind != .frame else { continue }
                it.parent = s.items.frame(at: it.rect, skip: moving)
                s.setLive([it])
            }
            s.commit(orig.map { BoardState(id: $0.id, item: $0) })
        case .resize(_, _, let orig, _): s.commit(orig.map { BoardState(id: $0.id, item: $0) })
        case .arrowEnd(_, let orig): s.commit([BoardState(id: orig.id, item: orig)])
        case .band:
            if s.sel.isEmpty { s.multi = false }
            s.commit([])
        case .create(let k, let a):
            let small = hypot(a.x - w.x, a.y - w.y) * cam.zoom < 8
            s.create(k, from: a, to: w, tap: small)
        case .pen(let pts): s.draw(pts, width: 3 / max(0.25, cam.zoom))
        }
        quietly { drawOverlay() }
    }

    @objc private func onOne(_ g: UIPanGestureRecognizer) {
        finger = g.location(in: self)
        switch g.state {
        case .began:
            halt()
            let t = g.translation(in: self)
            let start = CGPoint(x: finger.x - t.x, y: finger.y - t.y)
            beginDrag(at: start)
            if case .pan = drag { g.setTranslation(.zero, in: self) } else { dragMoved() }
        case .changed:
            if case .pan = drag {
                let t = g.translation(in: self)
                g.setTranslation(.zero, in: self)
                cam = BoardCamera(x: cam.x - t.x / cam.zoom, y: cam.y - t.y / cam.zoom, zoom: cam.zoom)
            } else { dragMoved() }
        case .ended:
            if case .pan = drag { throwCamera(g.velocity(in: self)) }
            dragEnded(cancelled: false)
        case .cancelled, .failed: dragEnded(cancelled: true)
        default: break
        }
    }

    private func throwCamera(_ v: CGPoint) {
        guard hypot(v.x, v.y) > 120, !UIAccessibility.isReduceMotionEnabled else { return }
        glide = v
        run()
    }

    /// A second finger came down: the drag was meant as a zoom.
    private func giveUpOne() {
        for g in [one, hold] as [UIGestureRecognizer] where g.state == .began || g.state == .changed {
            g.isEnabled = false
            g.isEnabled = true
        }
    }

    @objc private func onTwo(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            halt()
            giveUpOne()
            fallthrough
        case .changed:
            let t = g.translation(in: self)
            g.setTranslation(.zero, in: self)
            cam = BoardCamera(x: cam.x - t.x / cam.zoom, y: cam.y - t.y / cam.zoom, zoom: cam.zoom)
        case .ended: if pinch.state != .changed { throwCamera(g.velocity(in: self)) }
        default: break
        }
    }

    @objc private func onPinch(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            halt()
            giveUpOne()
        case .changed:
            var c = cam
            c.zoom(by: g.scale, at: g.location(in: self))
            g.scale = 1
            cam = c
        default: break
        }
    }

    @objc private func onHold(_ g: UILongPressGestureRecognizer) {
        finger = g.location(in: self)
        switch g.state {
        case .began:
            guard s.tool == .select else { return }
            halt()
            endEditing(true)
            dragSel = s.sel
            Haptics.lift()
            if let it = hit(finger) {
                if !s.sel.contains(it.id) { s.sel.insert(it.id) }
                s.multi = s.sel.count > 1
                beginMove(at: finger)
            } else {
                s.multi = true
                drag = .band(start: cam.toWorld(finger), base: s.sel)
            }
            quietly { drawOverlay() }
            run()
        case .changed: dragMoved()
        case .ended:
            if case .none = drag { return }
            dragEnded(cancelled: false)
        case .cancelled, .failed:
            if case .none = drag { return }
            dragEnded(cancelled: true)
        default: break
        }
    }

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        let p = g.location(in: self), w = cam.toWorld(p)
        halt()
        if editor != nil { endEditing(true); return }
        switch s.tool {
        case .note: return s.startText(.note, at: w)
        case .text: return s.startText(.text, at: w)
        case .frame: return s.create(.frame, from: w, to: w, tap: true)
        case .shape: return s.create(.shape, from: w, to: w, tap: true)
        case .arrow: return s.create(.arrow, from: w, to: w, tap: true)
        case .pen: return
        case .select: break
        }
        if let it = hit(p) {
            if s.multi { s.toggle(it.id) } else { s.sel = [it.id] }
            Haptics.tick()
        } else if !s.multi {
            s.sel = []
        }
    }

    @objc private func onDoubleTap(_ g: UITapGestureRecognizer) {
        guard s.tool == .select, !s.multi, editor == nil else { return }
        let p = g.location(in: self)
        guard let it = hit(p) else {
            // empty canvas: everything, or back in here
            if let all = s.items.bounds(), cam.visible(bounds.size).contains(all) {
                var c = cam
                c.zoom(by: max(1, min(1, cam.zoom * 4) / cam.zoom), at: p)
                fly(to: c, animated: true)
            } else { showAll(animated: true) }
            return
        }
        s.sel = [it.id]
        if it.kind == .photo, let id = it.photo_id { openPhoto(id) } else if it.kind.editable { edit(it.id) }
    }

    // MARK: typing

    /// Types right on the board. `new`: the item isn't saved yet (an empty one just goes away).
    func edit(_ id: String, new: Bool = false) {
        endEditing(true)
        guard let it = s.items[id], it.kind.editable, bounds.width > 0 else { return }
        sync()
        editBefore = BoardState(id: id, item: new ? nil : it)
        s.holding = [id]
        s.editing = id
        s.sel = [id]
        // readable, and above the keyboard
        let size: CGFloat = it.kind == .note ? 18 : it.kind == .text ? it.fontSize : BoardNode.titleSize(1)
        let z = it.kind == .frame ? max(cam.zoom, min(0.6, bounds.width / it.w * 0.9)) : max(cam.zoom, 16 / size)
        if !cam.visible(bounds.size).insetBy(dx: 10, dy: 10).contains(it.rect) || z > cam.zoom || cam.toScreen(it.rect).maxY > bounds.height * 0.45 {
            let top = it.kind == .frame ? 70 : min(60, bounds.height * 0.1)
            let x = it.w * z < bounds.width - 40 ? it.rect.midX - bounds.width / 2 / z : it.x - 20 / z
            fly(to: BoardCamera(x: x, y: it.y - top / z, zoom: z), animated: true)
        }
        let t = UITextView()
        t.backgroundColor = .clear
        t.textContainerInset = .zero
        t.textContainer.lineFragmentPadding = 0
        t.isScrollEnabled = it.kind == .note
        t.text = it.text
        t.tintColor = .p3kRed
        t.textColor = it.kind == .note ? UIColor(white: 0.11, alpha: 1) : (it.kind == .text ? (UIColor(board: it.colorHex) ?? .label) : .label)
        t.delegate = self
        t.returnKeyType = it.kind == .frame ? .done : .default
        let bar = UIToolbar(frame: CGRect(x: 0, y: 0, width: bounds.width, height: 44))
        bar.items = [UIBarButtonItem(systemItem: .flexibleSpace), UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(doneTyping))]
        t.inputAccessoryView = bar
        addSubview(t)
        editor = t
        quietly { nodes[id]?.hideText(true); drawOverlay() }
        placeEditor()
        t.becomeFirstResponder()
        if it.kind == .frame { t.selectAll(nil) }
    }

    @objc private func doneTyping() { endEditing(true) }

    private func placeEditor() {
        guard let t = editor, let id = s.editing, let it = s.items[id] else { return }
        let r = cam.toScreen(it.rect), z = cam.zoom
        switch it.kind {
        case .note:
            t.font = BoardNode.font(18 * z)
            t.frame = r.insetBy(dx: 10 * z, dy: 10 * z)
        case .frame:
            let size = BoardNode.titleSize(z) * z
            t.font = BoardNode.font(size, .bold)
            t.frame = CGRect(x: r.minX, y: r.minY - size * 1.55, width: max(180, r.width), height: size * 1.5)
        default:
            t.font = BoardNode.font(it.fontSize * z)
            let need = measure(t.text, it.fontSize)
            t.frame = CGRect(x: r.minX, y: r.minY, width: max(r.width, (need.width + it.fontSize) * z), height: max(r.height, need.height * z + 4))
        }
    }

    /// What a text item needs: as wide as its longest line, at most about a page.
    private func measure(_ text: String, _ size: CGFloat) -> CGSize {
        let r = ((text.isEmpty ? " " : text) as NSString).boundingRect(with: CGSize(width: size * 30, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: BoardNode.font(size)], context: nil)
        return CGSize(width: r.width.rounded(.up) + 2, height: r.height.rounded(.up) + 2)
    }

    func textView(_ t: UITextView, shouldChangeTextIn range: NSRange, replacementText r: String) -> Bool {
        guard let id = s.editing, s.items[id]?.kind == .frame, r.contains("\n") else { return true }
        endEditing(true)
        return false
    }

    func textViewDidChange(_ t: UITextView) { placeEditor() }

    func textViewDidEndEditing(_ t: UITextView) {
        guard t === editor, let before = editBefore, let it = s.items[before.id] else { return }
        editor = nil
        editBefore = nil
        t.removeFromSuperview()
        s.holding = []
        s.editing = nil
        nodes[it.id]?.hideText(false)
        s.finishText(before, t.text, size: it.kind == .text ? measure(t.text, it.fontSize) : nil)
    }

    /// The keyboard covers the lower half: bring what's being typed above it.
    @objc private func keyboard(_ n: Notification) {
        guard editor != nil, let id = s.editing, let it = s.items[id],
              let k = (n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        let top = convert(k, from: nil).minY - 12
        let c = flight?.to ?? cam
        let low = c.toScreen(it.kind == .frame ? CGRect(x: it.x, y: it.y, width: 1, height: 1) : it.rect).maxY
        if low > top, top > 80 { fly(to: BoardCamera(x: c.x, y: c.y + min(low - top, max(0, c.toScreen(it.rect).minY - 40)) / c.zoom, zoom: c.zoom), animated: true) }
    }

    // MARK: photos dragged in from the tray

    static let dragPrefix = "p3k-photos:"

    func dropInteraction(_ i: UIDropInteraction, canHandle d: UIDropSession) -> Bool { d.canLoadObjects(ofClass: NSString.self) }

    func dropInteraction(_ i: UIDropInteraction, sessionDidUpdate d: UIDropSession) -> UIDropProposal {
        let p = cam.toWorld(d.location(in: self))
        let t = s.items.frame(at: CGRect(x: p.x, y: p.y, width: 1, height: 1))
        if t != target {
            target = t
            if t != nil { Haptics.tick() }
            quietly { drawOverlay() }
        }
        return UIDropProposal(operation: .copy)
    }

    func dropInteraction(_ i: UIDropInteraction, sessionDidEnd d: UIDropSession) { clearTarget() }
    func dropInteraction(_ i: UIDropInteraction, sessionDidExit d: UIDropSession) { clearTarget() }

    private func clearTarget() {
        target = nil
        quietly { drawOverlay() }
    }

    func dropInteraction(_ i: UIDropInteraction, performDrop d: UIDropSession) {
        let p = cam.toWorld(d.location(in: self))
        _ = d.loadObjects(ofClass: NSString.self) { [weak self] found in
            guard let text = (found.first as? NSString).map({ $0 as String }), text.hasPrefix(Self.dragPrefix) else { return }
            self?.s.place(text.dropFirst(Self.dragPrefix.count).split(separator: ",").map(String.init), at: p, centred: true)
        }
    }
}

/// The whole board in a corner, with where you are; touch or drag to go there.
final class BoardMinimap: UIView {
    var jump: (CGPoint) -> Void = { _ in }
    private let marks = CAShapeLayer()
    private let frames = CAShapeLayer()
    private let port = CAShapeLayer()
    private var area = CGRect.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.borderWidth = 1
        clipsToBounds = true
        for l in [frames, marks, port] { layer.addSublayer(l) }
        port.lineWidth = 1.5
        let g = UILongPressGestureRecognizer(target: self, action: #selector(go))
        g.minimumPressDuration = 0
        addGestureRecognizer(g)
        isAccessibilityElement = true
        accessibilityLabel = "Overview of the board"
    }
    required init?(coder: NSCoder) { fatalError() }

    private var k: CGFloat { min((bounds.width - 8) / max(1, area.width), (bounds.height - 8) / max(1, area.height)) }
    private var origin: CGPoint { CGPoint(x: bounds.midX - area.midX * k, y: bounds.midY - area.midY * k) }

    func show(_ items: [BoardItem], bounds all: CGRect, view: CGRect, dark: Bool) {
        area = all
        let k = k, o = origin
        func map(_ r: CGRect) -> CGRect { CGRect(x: r.minX * k + o.x, y: r.minY * k + o.y, width: max(1, r.width * k), height: max(1, r.height * k)) }
        let ink = dark ? UIColor.white : UIColor.black
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backgroundColor = dark ? UIColor(white: 0.13, alpha: 0.96) : UIColor(white: 1, alpha: 0.96)
        layer.borderColor = ink.withAlphaComponent(0.15).cgColor
        let m = CGMutablePath(), f = CGMutablePath()
        for it in items {
            if it.kind == .frame { f.addRect(map(it.rect)) } else if it.kind != .pen && it.kind != .arrow { m.addRect(map(it.rect)) }
        }
        marks.path = m
        marks.fillColor = ink.withAlphaComponent(0.4).cgColor
        frames.path = f
        frames.fillColor = ink.withAlphaComponent(0.1).cgColor
        port.path = CGPath(rect: map(view), transform: nil)
        port.fillColor = nil
        port.strokeColor = UIColor.p3kRed.cgColor
        CATransaction.commit()
    }

    @objc private func go(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        let p = g.location(in: self), o = origin
        jump(CGPoint(x: (p.x - o.x) / k, y: (p.y - o.y) / k))
    }
}
