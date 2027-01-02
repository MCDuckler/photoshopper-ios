import SwiftUI
import Combine

enum BoardTool: String, CaseIterable, Identifiable {
    case select, note, text, frame, shape, arrow, pen
    var id: String { rawValue }
    var label: String {
        switch self {
        case .select: return "Select"
        case .note: return "Note"
        case .text: return "Text"
        case .frame: return "Frame"
        case .shape: return "Shape"
        case .arrow: return "Arrow"
        case .pen: return "Draw"
        }
    }
    var symbol: String {
        switch self {
        case .select: return "hand.point.up.left"
        case .note: return "note.text"
        case .text: return "textformat"
        case .frame: return "rectangle.dashed"
        case .shape: return "square.on.circle"
        case .arrow: return "arrow.up.right"
        case .pen: return "scribble"
        }
    }
}

/// The colours Lumen offers, so a board looks chosen from one set.
struct BoardInk: Identifiable {
    let name: String
    let hex: String
    var id: String { hex }
}

enum BoardPalette {
    static let notes = [BoardInk(name: "Yellow", hex: "#ffd60a"), BoardInk(name: "Orange", hex: "#ff9f0a"), BoardInk(name: "Pink", hex: "#ff6482"),
                        BoardInk(name: "Green", hex: "#30d158"), BoardInk(name: "Blue", hex: "#64d2ff"), BoardInk(name: "Purple", hex: "#bf5af2")]
    static let ink = [BoardInk(name: "Black", hex: "#1d1d1f"), BoardInk(name: "Red", hex: "#ff375f"), BoardInk(name: "Blue", hex: "#0a84ff"),
                      BoardInk(name: "Green", hex: "#30d158"), BoardInk(name: "Orange", hex: "#ff9f0a"), BoardInk(name: "White", hex: "#ffffff")]
}

/// An item before or after a change (nil = not there).
struct BoardState: Codable { let id: String; let item: BoardItem? }

/// An album a frame would make (`album` nil) or add to, with the photos it doesn't have yet.
struct FrameAlbum: Identifiable {
    let title: String
    let album: Album?
    let photos: [String]
    var id: String { title }
}

struct FrameAlbums: Identifiable { let id = UUID(); let jobs: [FrameAlbum] }

/// The open board: its items and photos, the selection, undo, and every action on them.
/// Changes show at once, go to `BoardOutbox`, and other devices' changes fold in live.
@MainActor
final class BoardSession: ObservableObject {
    let target: BoardTarget

    @Published private(set) var boardID: Int?
    @Published private(set) var name: String
    @Published private(set) var bg = "dots"
    /// Bumped whenever the canvas has something new to draw.
    @Published private(set) var rev = 0
    @Published var sel: Set<String> = []
    @Published var tool: BoardTool = .select
    /// Taps add to the selection and a drag on the empty canvas selects by box.
    @Published var multi = false
    @Published var snapping = UserDefaults.standard.object(forKey: "boardSnap") as? Bool ?? true {
        didSet { UserDefaults.standard.set(snapping, forKey: "boardSnap") }
    }
    @Published var minimap = UserDefaults.standard.object(forKey: "boardMinimap") as? Bool ?? true {
        didSet { UserDefaults.standard.set(minimap, forKey: "boardMinimap") }
    }
    @Published var editing: String?
    @Published private(set) var loading = true
    @Published private(set) var working: String?
    @Published private(set) var gone = false
    @Published var toast: String?
    /// Whose unplaced photos the tray shows: the board's album, or one picked for a free board.
    @Published private(set) var traySource: Int?
    @Published private(set) var members: [String] = []
    @Published private(set) var orderMode: String?
    @Published private var undos: [[BoardState]] = []
    @Published private var redos: [[BoardState]] = []

    private(set) var items = BoardItems()
    private(set) var photos: [String: PhotoItem] = [:]
    /// Items under the finger or being typed in: a reload leaves them alone.
    var holding: Set<String> = []
    weak var canvas: BoardCanvasView?

    private var stamps: [String: Double] = [:]
    private var reloading = false
    private var reloadAgain = false
    private var bag: Set<AnyCancellable> = []

    var albumID: Int? { if case .album(let id, _) = target { return id }; return nil }
    var api: API? { AppModel.shared.api }
    var canUndo: Bool { !undos.isEmpty }
    var canRedo: Bool { !redos.isEmpty }
    var selected: [BoardItem] { items.all.filter { sel.contains($0.id) } }

    init(_ target: BoardTarget) {
        self.target = target
        self.name = target.title
        if case .album(let id, _) = target { traySource = id }
        Outbox.shared.changes.sink { [weak self] c in self?.apply(c) }.store(in: &bag)
        LiveEvents.shared.batches.sink { [weak self] b in Task { await self?.live(b) } }.store(in: &bag)
        BoardOutbox.shared.answers.sink { [weak self] a in
            guard let self, a.board == self.boardID else { return }
            if let p = a.problem { self.toast = p }
            Task { await self.reload() }
        }.store(in: &bag)
    }

    // MARK: loading

    private struct Cache: Codable { var doc: BoardDoc; var photos: [PhotoItem]; var members: [String]; var orderMode: String? }

    private var cacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("boards/\(target.key).json")
    }

    /// The last known copy first (so a board opens at once, and offline), then the server's.
    func open() async {
        if let d = try? Data(contentsOf: cacheURL), let c = try? JSONDecoder().decode(Cache.self, from: d) {
            photos = Dictionary(c.photos.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            members = c.members
            orderMode = c.orderMode
            take(c.doc, stamps: [:])
            if !items.all.isEmpty { canvas?.showStart() }
        }
        await reload(first: true)
        canvas?.showStart()
        loading = false
    }

    func saveCache() {
        guard let boardID else { return }
        let c = Cache(doc: BoardDoc(id: boardID, name: name, album_id: albumID, bg: bg, camera: nil, version: nil, items: items.all),
                      photos: Array(photos.values), members: members, orderMode: orderMode)
        try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(c).write(to: cacheURL, options: .atomic)
    }

    func reload(first: Bool = false) async {
        guard let api else { return }
        if reloading { reloadAgain = true; return }
        reloading = true
        defer { reloading = false }
        repeat {
            reloadAgain = false
            do {
                let data = try await api.boardData(target)
                let doc = try JSONDecoder().decode(BoardDoc.self, from: data)
                struct Stamps: Decodable { struct One: Decodable { let id: String; let updated_at: Double? }; let items: [One] }
                let st = try JSONDecoder().decode(Stamps.self, from: data).items
                if let src = traySource {
                    let o = try await api.albumOrder(src)
                    members = o.members
                    if albumID != nil { orderMode = o.order_mode }
                }
                try await loadPhotos(Array(Set(doc.items.compactMap(\.photo_id)).union(members).subtracting(photos.keys)))
                take(doc, stamps: Dictionary(st.map { ($0.id, $0.updated_at ?? 0) }, uniquingKeysWith: max))
                saveCache()
            } catch APIError.status(404, _) {
                gone = true
                return
            } catch {
                if first && items.all.isEmpty { toast = error.localizedDescription }
                return
            }
        } while reloadAgain
    }

    func loadPhotos(_ ids: [String]) async throws {
        guard let api, !ids.isEmpty else { return }
        for p in try await api.items(ids) { photos[p.id] = p }
    }

    private func take(_ doc: BoardDoc, stamps new: [String: Double]) {
        boardID = doc.id
        if !doc.name.isEmpty { name = doc.name }
        bg = doc.bg ?? "dots"
        // what's still on its way out stays as it is here (also after a restart)
        let waiting = BoardOutbox.shared.writes(doc.id)
        var local = items
        for w in waiting where !holding.contains(w.id) { local[w.id] = w.item }
        items = local.merged(with: doc.items, pending: Set(waiting.map(\.id)).union(holding))
        stamps.merge(new) { max($0, $1) }
        sel = sel.filter { items[$0] != nil }
        rev += 1
    }

    /// Other devices' changes.
    private func live(_ b: LiveBatch) async {
        if let id = boardID, b.boardsGone.contains(id) { gone = true; return }
        let mine = boardID.map(b.boards.contains) ?? false
        let album = traySource.map(b.albums.contains) ?? false
        if b.resync || mine || album { await reload() }
        let known = b.ids.filter { photos[$0] != nil }
        guard !known.isEmpty else { return }
        try? await loadPhotos(Array(known))
        rev += 1
    }

    private func apply(_ c: LocalChange) {
        switch c {
        case .rating(let ids, let r): for id in ids { photos[id]?.rating = r }
        case .flags(let ids, let f, let h):
            for id in ids { if let f { photos[id]?.favorite = f }; if let h { photos[id]?.hidden = h } }
        case .edited(let id, let has, let at):
            photos[id]?.has_edit = has
            photos[id]?.edited_at = has ? at : nil
        case .album(let id, let ids, let added):
            guard id == traySource else { return }
            if added { members += ids.filter { !members.contains($0) } } else { members.removeAll { ids.contains($0) } }
        }
        rev += 1
    }

    // MARK: changing things

    func states(_ ids: some Sequence<String>) -> [BoardState] { ids.map { BoardState(id: $0, item: items[$0]) } }

    /// Runs a change to these items as one undoable step.
    func change(_ ids: some Sequence<String>, _ body: (inout BoardItems) -> Void) {
        let before = states(Array(Set(ids)))
        body(&items)
        commit(before)
    }

    /// The canvas edits items while a finger moves and commits once at the end.
    func setLive(_ list: [BoardItem]) { for it in list { items[it.id] = it } }

    func commit(_ before: [BoardState]) {
        let changed = before.filter { items[$0.id] != $0.item }
        if !changed.isEmpty {
            undos.append(changed)
            if undos.count > 100 { undos.removeFirst() }
            redos = []
            send(changed.map(\.id))
        }
        rev += 1
    }

    private func send(_ ids: [String]) {
        guard let boardID else { return }
        let now = Date().timeIntervalSince1970
        let w = ids.map { id -> BoardWrite in
            // a phone clock running behind must not lose against what it just showed
            let ts = max(now, (stamps[id] ?? 0) + 0.001)
            stamps[id] = ts
            return BoardWrite(id: id, item: items[id], ts: ts)
        }
        BoardOutbox.shared.add(boardID, w)
    }

    func undo() { step(from: \.undos, to: \.redos) }
    func redo() { step(from: \.redos, to: \.undos) }

    private func step(from: ReferenceWritableKeyPath<BoardSession, [[BoardState]]>, to: ReferenceWritableKeyPath<BoardSession, [[BoardState]]>) {
        canvas?.endEditing(true)
        guard let last = self[keyPath: from].popLast() else { return }
        let inverse = states(last.map(\.id))
        for s in last { items[s.id] = s.item }
        self[keyPath: to].append(inverse)
        send(last.map(\.id))
        sel = sel.filter { items[$0] != nil }
        rev += 1
        Haptics.tick()
    }

    // MARK: adding

    /// Photos of the tray's album that aren't on the board, oldest first.
    var unplaced: [PhotoItem] {
        let on = items.photoIDs
        return members.filter { !on.contains($0) }.compactMap { photos[$0] }.filter { $0.deleted_at == nil }
            .sorted { ($0.capture_dt ?? "", $0.id) < ($1.capture_dt ?? "", $1.id) }
    }

    /// Lays photos out as a grid with its top-left corner at `at`, or centred on it.
    func place(_ ids: [String], at p: CGPoint, centred: Bool = false, select: Bool = true) {
        let on = items.photoIDs
        let list = ids.filter { albumID == nil || !on.contains($0) }.map { BoardAspect(id: $0, aspect: photos[$0]?.aspect ?? 1.5) }
        guard !list.isEmpty else { return }
        let edge = BoardMetrics.photoEdge
        var placed = BoardLayout.arrange(list, origin: p, width: BoardLayout.naturalWidth(list.count, edge: edge, ratio: 1.8), edge: edge, .grid)
        if centred {
            var b = placed[0].rect
            for q in placed { b = b.union(q.rect) }
            for i in placed.indices { placed[i].rect = placed[i].rect.offsetBy(dx: p.x - b.midX, dy: p.y - b.midY) }
        }
        var z = items.topZ
        let new = placed.map { q -> BoardItem in
            z += 1
            return .photo(q.id, rect: q.rect, z: z, parent: items.frame(at: q.rect))
        }
        insert(new, select: select)
    }

    func placeAll() {
        let ids = unplaced.map(\.id)
        guard !ids.isEmpty else { return }
        place(ids, at: items.freeSpot, select: false)
        canvas?.show(items.bounds(), animated: true)
    }

    private func insert(_ new: [BoardItem], select: Bool = true) {
        change(new.map(\.id)) { m in for it in new { m[it.id] = it } }
        if select { sel = Set(new.map(\.id)) }
    }

    /// What a tool draws from `a` to `b` (a tap gives the usual size).
    func create(_ kind: BoardKind, from a: CGPoint, to b: CGPoint, tap: Bool) {
        var r = boardSpan(a, b)
        switch kind {
        case .arrow:
            var it = BoardItem(kind: .arrow, rect: r, z: items.topZ + 1, data: ["color": .string(BoardPalette.ink[0].hex)])
            it.setArrow(a, tap ? CGPoint(x: a.x + 160, y: a.y) : b)
            insert([it])
        case .shape:
            if tap { r = CGRect(x: a.x - 80, y: a.y - 60, width: 160, height: 120) }
            insert([BoardItem(kind: .shape, rect: r, z: items.topZ + 1, data: ["shape": "rect", "color": .string(BoardPalette.ink[2].hex)])])
        case .frame:
            if tap { r = CGRect(x: a.x, y: a.y, width: 640, height: 420) }
            frame(around: r, title: "Frame", taking: Set(items.all.filter { $0.kind != .frame && $0.parent == nil && r.contains($0.rect) }.map(\.id)))
        default: break
        }
        tool = .select
    }

    private func frame(around r: CGRect, title: String, taking ids: Set<String>) {
        let f = BoardItem(kind: .frame, rect: r, z: items.bottomZ - 1, data: ["title": .string(title)])
        change(ids.union([f.id])) { m in
            m[f.id] = f
            for id in ids { m[id]?.parent = f.id }
        }
        sel = [f.id]
        multi = false
        canvas?.edit(f.id)
    }

    func draw(_ pts: [CGPoint], width: CGFloat) {
        guard pts.count > 1 else { return }
        var r = CGRect(origin: pts[0], size: .zero)
        for p in pts { r = r.union(CGRect(origin: p, size: .zero)) }
        let rel = pts.map { BoardItem.json(CGPoint(x: (($0.x - r.minX) * 10).rounded() / 10, y: (($0.y - r.minY) * 10).rounded() / 10)) }
        insert([BoardItem(kind: .pen, rect: r, z: items.topZ + 1, data: ["pts": .array(rel), "color": .string(BoardPalette.ink[1].hex), "width": .number(Double(width))])],
               select: false)
    }

    /// A note or text at `p`, ready to type in. Nothing is saved until something was typed.
    func startText(_ kind: BoardKind, at p: CGPoint) {
        let note = kind == .note
        let r = note ? CGRect(x: p.x - 90, y: p.y - 90, width: 180, height: 180) : CGRect(x: p.x, y: p.y - 18, width: 200, height: 38)
        let it = BoardItem(kind: kind, rect: r, z: items.topZ + 1, parent: items.frame(at: CGRect(x: p.x, y: p.y, width: 1, height: 1)),
                           data: note ? ["text": "", "color": .string(BoardPalette.notes[0].hex)] : ["text": "", "size": 28])
        items[it.id] = it
        sel = [it.id]
        tool = .select
        rev += 1
        canvas?.edit(it.id, new: true)
    }

    /// Typing ended. `size` is what a text needs now (nil keeps the box).
    func finishText(_ before: BoardState, _ text: String, size: CGSize?) {
        guard var it = items[before.id] else { return }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty && it.kind != .frame {
            items[it.id] = nil
            sel.remove(it.id)
        } else {
            it.text = t
            if let size { it.w = max(1, size.width); it.h = max(1, size.height) }
            items[it.id] = it
        }
        commit([before])
    }

    // MARK: the selection

    func toggle(_ id: String) {
        if sel.contains(id) { sel.remove(id) } else { sel.insert(id) }
        if sel.isEmpty { multi = false }
        rev += 1
    }

    func selectAll() {
        sel = Set(items.all.filter { $0.kind != .frame }.map(\.id))
        multi = true
        rev += 1
    }

    func clearSelection() {
        sel = []
        multi = false
        rev += 1
    }

    func deleteSelection() {
        guard !sel.isEmpty else { return }
        // a frame goes alone; what was in it stays where it is
        let ids = sel
        let kids = ids.flatMap { items.children($0) }.filter { !ids.contains($0) }
        let n = selected.filter { $0.kind == .photo }.count
        change(ids.union(kids)) { m in
            for k in kids { m[k]?.parent = nil }
            for id in ids { m[id] = nil }
        }
        sel = []
        Haptics.tick()
        if n > 0, albumID != nil { toast = "\(n) back in the tray, still in the album" }
    }

    func duplicate() {
        var z = items.topZ
        let new = selected.filter { $0.kind != .photo || albumID == nil }.map { old -> BoardItem in
            var it = old
            z += 1
            it.id = BoardItem.newID()
            it.z = z
            it.translate(24, 24)
            return it
        }
        if new.isEmpty { toast = "A photo is on an album's board once" } else { insert(new) }
    }

    func group() {
        guard let b = items.bounds(sel) else { return }
        let g = BoardMetrics.gap
        frame(around: b.insetBy(dx: -g, dy: -g), title: "Group", taking: Set(selected.filter { $0.kind != .frame }.map(\.id)))
    }

    func ungroup() {
        let frames = selected.filter { $0.kind == .frame }.map(\.id)
        let kids = Set(frames.flatMap { items.children($0) })
        guard !frames.isEmpty else { return }
        change(kids.union(frames)) { m in
            for k in kids { m[k]?.parent = nil }
            for f in frames { m[f] = nil }
        }
        sel = kids
    }

    enum Stack { case front, forward, backward, back }

    func restack(_ how: Stack) {
        let ids = selected.map(\.id)    // in draw order
        let top = items.topZ, bottom = items.bottomZ
        change(ids) { m in
            for (n, id) in ids.enumerated() {
                guard var it = m[id] else { continue }
                switch how {
                case .front: it.z = top + 1 + CGFloat(n)
                case .back: it.z = bottom - CGFloat(ids.count - n)
                case .forward: it.z += 1.5
                case .backward: it.z -= 1.5
                }
                m[id] = it
            }
        }
    }

    func recolour(_ hex: String) {
        change(sel) { m in
            for id in self.sel where m[id]?.kind != .photo && m[id]?.kind != .frame { m[id]?.data["color"] = .string(hex) }
        }
    }

    func setShape(_ shape: String) {
        change(sel) { m in for id in self.sel where m[id]?.kind == .shape { m[id]?.data["shape"] = .string(shape) } }
    }

    /// Photos back to their usual size and full picture.
    func resetSize() {
        change(sel) { m in
            for id in self.sel {
                guard var it = m[id], it.kind == .photo else { continue }
                let s = BoardItem.fitEdge(it.photo_id.flatMap { self.photos[$0]?.aspect } ?? it.w / it.h, BoardMetrics.photoEdge)
                it.w = s.width
                it.h = s.height
                it.data["crop"] = nil
                m[id] = it
            }
        }
    }

    func align(_ how: BoardAlign) {
        let rects = selected.map { BoardPlaced(id: $0.id, rect: $0.rect) }
        guard rects.count > 1 else { return }
        change(items.withChildren(sel)) { m in
            for (old, new) in zip(rects, how.apply(rects)) {
                for id in m.withChildren([old.id]) { m[id]?.translate(new.rect.minX - old.rect.minX, new.rect.minY - old.rect.minY) }
            }
        }
    }

    func rate(_ r: Int) {
        let ids = selected.compactMap(\.photo_id)
        guard !ids.isEmpty else { return }
        Outbox.shared.rate(ids, r)
        Haptics.tick()
    }

    // MARK: layouts

    enum Order { case asIs, date, rating }

    /// Tidies the selected photos, a selected frame's photos, or (nothing selected) the loose ones.
    func arrange(_ how: BoardLayout, by order: Order = .asIs) {
        let frame = sel.count == 1 ? selected.first(where: { $0.kind == .frame }) : nil
        let targets: [BoardItem]
        if let frame { targets = items.all.filter { $0.parent == frame.id && $0.kind == .photo } }
        else if !sel.isEmpty { targets = selected.filter { $0.kind == .photo } }
        else { targets = items.all.filter { $0.kind == .photo && $0.parent == nil } }
        guard !targets.isEmpty, let bounds = items.bounds(Set(targets.map(\.id))) else {
            toast = "No loose photos to arrange"
            return
        }
        let pos = Dictionary(items.readingOrder().enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        func date(_ i: BoardItem) -> String { i.photo_id.flatMap { photos[$0]?.capture_dt } ?? "" }
        func stars(_ i: BoardItem) -> Int { i.photo_id.flatMap { photos[$0]?.rating } ?? 0 }
        func before(_ a: BoardItem, _ b: BoardItem) -> Bool {
            switch order {
            case .rating where stars(a) != stars(b): return stars(a) > stars(b)
            case .rating, .date: if date(a) != date(b) { return date(a) < date(b) }
            case .asIs: break
            }
            return (pos[a.id] ?? 0) < (pos[b.id] ?? 0)
        }
        let list = targets.sorted(by: before)
        let gap = BoardMetrics.gap
        let mean = list.reduce(0) { $0 + max($1.w, $1.h) } / CGFloat(list.count)
        let edge = min(800, max(80, mean))
        let area = frame?.rect ?? bounds
        let width = frame == nil ? BoardLayout.naturalWidth(list.count, edge: edge, ratio: 1.6) : max(edge, area.width - 2 * gap)
        let origin = frame == nil ? area.origin : CGPoint(x: area.minX + gap, y: area.minY + gap)
        let placed = BoardLayout.arrange(list.map { BoardAspect(id: $0.id, aspect: $0.w / max(1, $0.h)) }, origin: origin, width: width, edge: edge, how)
        var z = items.topZ
        change(targets.map(\.id) + (frame.map { [$0.id] } ?? [])) { m in
            for p in placed {
                guard var it = m[p.id] else { continue }
                it.rect = p.rect
                if how == .pile { z += 1; it.z = z }
                m[p.id] = it
            }
            // the frame grows (or shrinks) around what it holds
            if let frame, var f = m[frame.id] {
                f.w = (placed.map(\.rect.maxX).max() ?? f.w) - f.x + gap
                f.h = (placed.map(\.rect.maxY).max() ?? f.h) - f.y + gap
                m[f.id] = f
            }
        }
        if frame == nil { canvas?.show(items.bounds(Set(targets.map(\.id))), animated: true, onlyIfHidden: true) }
    }

    /// Splits photos into one titled frame per group. Nothing selected: the unplaced and the
    /// loose photos; none of those either: everything, regrouped.
    func sort(by key: BoardSortKey) async {
        let waiting = sel.isEmpty ? unplaced : []
        var regroup = false
        var old = selected.filter { $0.kind == .photo }
        if sel.isEmpty {
            old = items.all.filter { $0.kind == .photo && $0.parent == nil }
            if old.isEmpty && waiting.isEmpty {
                regroup = true
                old = items.all.filter { $0.kind == .photo }
            }
        }
        // the unplaced join as new items, in the same undo step
        var z = items.topZ
        let edge = BoardMetrics.photoEdge
        let new = waiting.map { p -> BoardItem in
            z += 1
            return .photo(p.id, rect: CGRect(origin: items.freeSpot, size: BoardItem.fitEdge(p.aspect, edge)), z: z)
        }
        let work = old + new
        guard !work.isEmpty else { toast = "No photos to sort"; return }

        var facts: [BoardPhotoFacts] = []
        for id in Set(work.compactMap(\.photo_id)) {
            let p = photos[id]
            facts.append(BoardPhotoFacts(id: id, rating: p?.rating ?? 0, date: p?.capture_dt, camera: p?.camera, lens: p?.lens, filename: p?.filename))
        }
        if key == .colour {
            working = "Looking at the colours…"
            let bins = await BoardImages.colours(facts.map(\.id), photos: photos, api: api)
            for i in facts.indices { facts[i].colour = bins[facts[i].id] }
            working = nil
        }
        let titles = key.groups(facts)
        let dates = Dictionary(facts.map { ($0.id, $0.date ?? "") }, uniquingKeysWith: { a, _ in a })
        var buckets: [String: (title: String, items: [BoardItem])] = [:]
        // items may have moved on while the colours loaded
        for it in work.compactMap({ items[$0.id] ?? (new.contains($0) ? $0 : nil) }) {
            guard let g = it.photo_id.flatMap({ titles[$0] }) else { continue }
            buckets[g.key, default: (g.title, [])].items.append(it)
        }
        let groups = buckets.sorted { $0.key < $1.key }.map { _, g in
            (title: g.title, items: g.items.sorted { (dates[$0.photo_id ?? ""] ?? "", $0.id) < (dates[$1.photo_id ?? ""] ?? "", $1.id) }
                .map { BoardAspect(id: $0.id, aspect: $0.w / max(1, $0.h)) })
        }
        let ids = Set(work.map(\.id))
        let origin = items.bounds(Set(old.map(\.id)))?.origin ?? items.freeSpot
        let laid = BoardLayout.groups(groups, origin: origin, edge: edge, maxRow: 5200)
        guard var total = laid.first?.frame else { return }
        for g in laid { total = total.union(g.frame) }

        // what's in the way moves below the new frames
        let pad = BoardMetrics.framePad
        let oldFrames = regroup ? items.all.filter { $0.kind == .frame }.map(\.id) : []
        let blocking = items.all.filter { !ids.contains($0.id) && $0.parent == nil && !oldFrames.contains($0.id) && $0.rect.intersects(total.insetBy(dx: -pad, dy: -pad)) }
        let pushed = items.withChildren(Set(blocking.map(\.id))).subtracting(ids)
        let dy = total.maxY + pad * 3 - (blocking.map(\.y).min() ?? 0)
        var bottom = items.bottomZ
        let frames = laid.map { g -> BoardItem in
            bottom -= 1
            return BoardItem(kind: .frame, rect: g.frame, z: bottom, data: ["title": .string(g.title)])
        }
        change(ids.union(pushed).union(oldFrames).union(frames.map(\.id))) { m in
            for id in pushed { m[id]?.translate(0, dy) }
            for it in new { m[it.id] = it }
            for (g, f) in zip(laid, frames) {
                m[f.id] = f
                for p in g.items {
                    m[p.id]?.rect = p.rect
                    m[p.id]?.parent = f.id
                }
            }
            // a regroup empties the old frames: they go (notes or text in them keep theirs)
            for f in oldFrames where m.children(f).isEmpty { m[f] = nil }
        }
        sel = []
        rev += 1
        canvas?.show(total, animated: true)
        Haptics.success()
        toast = "\(frames.count) group\(frames.count == 1 ? "" : "s") by \(key.label.lowercased())"
    }

    // MARK: the album

    /// The board's photos in reading order (each once), for the viewer and the album order.
    var photosInOrder: [PhotoItem] {
        var seen = Set<String>()
        return items.readingOrder().compactMap { items[$0]?.photo_id }.filter { seen.insert($0).inserted }.compactMap { photos[$0] }.filter { $0.deleted_at == nil }
    }

    func applyOrder() async {
        guard let api, let album = albumID else { return }
        let ids = photosInOrder.map(\.id)
        guard !ids.isEmpty else { return }
        do {
            await BoardOutbox.shared.flush()
            let o = try await api.setAlbumOrder(album, ids)
            took(o, album)
            let n = unplaced.count
            toast = n == 0 ? "Album order set (\(ids.count))" : "Album order set; \(n) unplaced follow at the end"
            Haptics.success()
        } catch { toast = error.localizedDescription }
    }

    func useDateOrder() async {
        guard let api, let album = albumID else { return }
        do {
            took(try await api.setAlbumOrderMode(album, "date"), album)
            toast = "The album is in date order again"
        } catch { toast = error.localizedDescription }
    }

    private func took(_ o: AlbumOrder, _ album: Int) {
        orderMode = o.order_mode
        members = o.members
        AlbumStore.shared.setOrder(album, o.order_mode, members: o.members)
    }

    /// What making albums from the titled frames (or the selected ones) would do. Nothing
    /// happens yet: a frame named like an existing album adds to it, so this is shown first.
    func planFrameAlbums() async -> FrameAlbums? {
        guard let api else { return nil }
        let chosen = Set(selected.filter { $0.kind == .frame }.map(\.id))
        let frames = items.titledFrames(chosen.isEmpty ? nil : chosen)
        guard !frames.isEmpty else { toast = "Name a frame with photos in it first"; return nil }
        working = "Looking at the albums…"
        defer { working = nil }
        do {
            let albums = try await api.albums()
            var jobs: [FrameAlbum] = []
            for f in frames {
                guard let a = albums.first(where: { $0.name.lowercased() == f.title.lowercased() }) else {
                    jobs.append(FrameAlbum(title: f.title, album: nil, photos: f.photos))
                    continue
                }
                let have = Set(try await api.albumOrder(a.id).members)
                jobs.append(FrameAlbum(title: f.title, album: a, photos: f.photos.filter { !have.contains($0) }))
            }
            if jobs.allSatisfy(\.photos.isEmpty) { toast = "The albums already have every photo in these frames"; return nil }
            return FrameAlbums(jobs: jobs)
        } catch {
            toast = error.localizedDescription
            return nil
        }
    }

    func makeFrameAlbums(_ plan: FrameAlbums) async {
        working = "Making albums…"
        defer { working = nil }
        let jobs = plan.jobs.filter { !$0.photos.isEmpty }
        do {
            for j in jobs {
                let a: Album
                if let have = j.album { a = have } else { a = try await AlbumStore.shared.create(j.title, api: api) }
                AlbumStore.shared.add(a, j.photos)
            }
            let new = jobs.filter { $0.album == nil }.count, grown = jobs.count - new
            toast = [new > 0 ? "\(new) new album\(new == 1 ? "" : "s")" : nil, grown > 0 ? "\(grown) added to" : nil].compactMap { $0 }.joined(separator: ", ")
            Haptics.success()
        } catch { toast = error.localizedDescription }
    }

    /// Takes everything that isn't on the board out of the album (the files stay).
    func removeUnplaced() {
        guard let album = albumID else { return }
        let ids = unplaced.map(\.id)
        guard !ids.isEmpty else { return }
        if let a = AlbumStore.shared.albums.first(where: { $0.id == album }) { AlbumStore.shared.remove(a, ids) }
        else { Outbox.shared.albumRemove(album, ids) }
        toast = "\(ids.count) taken out of the album"
    }

    func setTraySource(_ album: Int?) async {
        guard albumID == nil else { return }
        traySource = album
        members = []
        guard let api, let album else { return }
        do {
            let o = try await api.albumOrder(album)
            try await loadPhotos(o.members.filter { photos[$0] == nil })
            if traySource == album { members = o.members }
        } catch { toast = error.localizedDescription }
    }

    // MARK: the board itself

    func setBackground(_ v: String) {
        bg = v
        rev += 1
        guard let api, let boardID else { return }
        Task { do { try await api.patchBoard(boardID, bg: v) } catch { toast = error.localizedDescription } }
    }

    func rename(_ n: String) async {
        let t = n.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let api, let boardID, albumID == nil, !t.isEmpty else { return }
        do {
            try await api.patchBoard(boardID, name: t)
            name = t
            if case .feed = target { await FeedStore.shared.load(api) } else { await BoardStore.shared.load(api) }
        } catch { toast = error.localizedDescription }
    }

    /// The board (or the one selected frame) as a picture, ready to share.
    func export(_ format: String, dark: Bool) async -> URL? {
        guard let api, let boardID else { return nil }
        working = "Drawing the board…"
        defer { working = nil }
        await BoardOutbox.shared.flush()
        let frame = sel.count == 1 ? selected.first(where: { $0.kind == .frame }) : nil
        do {
            let d = try await api.exportBoard(boardID, format: format, frame: frame?.id, dark: dark)
            let title = [name, frame?.text].compactMap { $0 }.joined(separator: " – ")
            let safe = title.components(separatedBy: CharacterSet(charactersIn: "/\\:\n")).joined(separator: "-")
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("board-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let u = dir.appendingPathComponent("\(safe).\(format)")
            try d.write(to: u, options: .atomic)
            return u
        } catch {
            toast = error.localizedDescription
            return nil
        }
    }

    /// What the contents list calls an item.
    func label(_ it: BoardItem) -> String {
        if it.kind == .photo { return it.photo_id.flatMap { photos[$0]?.filename } ?? "Photo" }
        let t = it.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? it.kind.label : t
    }

    func matches(_ it: BoardItem, _ query: String) -> Bool {
        var s = LibrarySearch()
        s.text = query
        if let p = it.photo_id.flatMap({ photos[$0] }), s.matcher()(p) { return true }
        return label(it).localizedCaseInsensitiveContains(query)
    }
}
