import SwiftUI
import UIKit

/// The app's colours in the mock-up, light and dark.
enum FeedInk {
    private static func both(_ light: UInt32, _ dark: UInt32) -> Color {
        func c(_ h: UInt32) -> UIColor {
            UIColor(red: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1)
        }
        return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? c(dark) : c(light) })
    }
    static let bg = both(0xffffff, 0x000000)
    static let text = both(0x0c1014, 0xf5f5f5)
    static let dim = both(0x6a717a, 0xa8a8a8)
    static let hair = both(0xdbdfe4, 0x262626)
    static let button = both(0xf0f2f5, 0x25282e)
}

/// Part of a photo, filling the view. The view has to have the part's shape.
struct FeedPicture: View {
    let photo: PhotoItem?
    let api: API?
    let cut: CGRect
    /// The big version too, over the small one.
    var sharp = false

    var body: some View {
        GeometryReader { g in
            let w = g.size.width / max(0.01, cut.width), h = g.size.height / max(0.01, cut.height)
            ZStack {
                RemoteImage(request: photo.flatMap { api?.thumb($0) })
                if sharp { RemoteImage(request: photo.flatMap { api?.preview($0) }, placeholder: false) }
            }
            .frame(width: w, height: h)
            .offset(x: -cut.minX * w, y: -cut.minY * h)
        }
        .clipped()
        .allowsHitTesting(false)
    }
}

extension FeedPost {
    func aspect(_ photos: [String: PhotoItem]) -> CGFloat { ratio.of(shots.first.flatMap { photos[$0.photo]?.aspect } ?? 1.5) }

    func cut(_ s: FeedShot, _ photos: [String: PhotoItem]) -> CGRect {
        FeedCrop.cut(photos[s.photo]?.aspect ?? 1.5, aspect(photos), s.cx, s.cy)
    }

    /// What the grid shows of the first photo.
    func thumbCut(_ photos: [String: PhotoItem]) -> CGRect {
        guard let s = shots.first else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        return FeedCrop.thumb(photos[s.photo]?.aspect ?? 1.5, aspect(photos), s.cx, s.cy, gx)
    }
}

/// The account's picture: the first letter, or its first post.
struct FeedFace: View {
    let name: String
    let size: CGFloat

    var body: some View {
        Circle().fill(FeedInk.button)
            .overlay { Text(name.trimmingCharacters(in: .whitespaces).prefix(1).uppercased()).font(.system(size: size * 0.42)).foregroundStyle(FeedInk.dim) }
            .frame(width: size, height: size)
    }
}

/// The profile above the grid.
struct FeedProfile: View {
    static let height: CGFloat = 240
    let name: String
    let posts: Int
    let rename: () -> Void
    let add: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button(action: rename) {
                    HStack(spacing: 6) {
                        Text(Feed.handle(name)).font(.system(size: 22, weight: .bold)).lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 12, weight: .semibold))
                    }
                }
                .accessibilityLabel("Rename the feed")
                Spacer()
                Button(action: add) { Image(systemName: "plus").font(.system(size: 22, weight: .medium)).frame(width: 40, height: 44) }
                    .accessibilityLabel("Photos from an album")
                Image(systemName: "line.3.horizontal").font(.system(size: 21, weight: .medium)).accessibilityHidden(true)
            }
            .frame(height: 44)
            .padding(.horizontal, 16)
            HStack(spacing: 22) {
                FeedFace(name: name, size: 80)
                VStack(alignment: .leading, spacing: 8) {
                    Text(name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    HStack {
                        number(posts.formatted(), posts == 1 ? "post" : "posts")
                        Spacer(minLength: 4)
                        number("1,024", "followers")
                        Spacer(minLength: 4)
                        number("256", "following")
                    }
                }
            }
            .frame(height: 104)
            .padding(.horizontal, 16)
            HStack(spacing: 6) { button("Edit profile"); button("Share profile") }
                .frame(height: 48, alignment: .top)
                .padding(.horizontal, 16)
                .accessibilityHidden(true)
            HStack(spacing: 0) {
                tab("squareshape.split.3x3", on: true)
                tab("play.square")
                tab("arrow.2.squarepath")
                tab("person.crop.square")
            }
            .frame(height: 44)
            .accessibilityHidden(true)
        }
        .buttonStyle(.plain)
        .foregroundStyle(FeedInk.text)
        .frame(height: Self.height)
        .background(FeedInk.bg)
    }

    private func number(_ n: String, _ what: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(n).font(.system(size: 15, weight: .semibold))
            Text(what).font(.system(size: 13)).lineLimit(1)
        }
    }

    private func button(_ t: String) -> some View {
        Text(t).font(.system(size: 14, weight: .semibold)).frame(maxWidth: .infinity).frame(height: 34)
            .background(FeedInk.button, in: RoundedRectangle(cornerRadius: 9))
    }

    private func tab(_ symbol: String, on: Bool = false) -> some View {
        Image(systemName: symbol).font(.system(size: 20)).foregroundStyle(on ? FeedInk.text : FeedInk.dim)
            .frame(maxWidth: .infinity).frame(height: 44)
            .overlay(alignment: .bottom) { if on { Rectangle().fill(FeedInk.text).frame(width: 62, height: 1.5) } }
    }
}

/// A post in the grid.
struct FeedThumb: View {
    let post: FeedPost
    let photos: [String: PhotoItem]
    let api: API?
    let selecting: Bool
    let selected: Bool

    var body: some View {
        FeedPicture(photo: post.shots.first.flatMap { photos[$0.photo] }, api: api, cut: post.thumbCut(photos))
            .overlay(alignment: .topTrailing) {
                if post.shots.count > 1 {
                    Image(systemName: "square.fill.on.square.fill").font(.system(size: 13)).foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.4), radius: 2).padding(7)
                }
            }
            .overlay(alignment: .topLeading) {
                if selecting {
                    Star().fill(selected ? Theme.red : Color.clear)
                        .overlay(Star().stroke(selected ? Theme.red : .white, lineWidth: 1.4))
                        .frame(width: 20, height: 20).shadow(color: .black.opacity(0.4), radius: 1).padding(6)
                }
            }
            .overlay { if selected { Rectangle().strokeBorder(Theme.red, lineWidth: 3) } }
    }
}

/// One entry of a post's menu, for SwiftUI and UIKit alike.
struct FeedAction: Identifiable {
    let title: String
    let symbol: String
    var on = false
    var destructive = false
    var children: [FeedAction] = []
    var run: () -> Void = {}
    var id: String { title }

    @MainActor var element: UIMenuElement {
        if !children.isEmpty { return UIMenu(title: title, image: UIImage(systemName: symbol), children: children.map(\.element)) }
        return UIAction(title: title, image: symbol.isEmpty ? nil : UIImage(systemName: symbol), attributes: destructive ? .destructive : [], state: on ? .on : .off) { _ in run() }
    }
}

/// Cells follow the width (turned phone, iPad windows).
private final class FeedCollection: UICollectionView {
    private var laidOut: CGFloat = 0

    override func layoutSubviews() {
        if bounds.width != laidOut {
            laidOut = bounds.width
            collectionViewLayout.invalidateLayout()
        }
        super.layoutSubviews()
    }
}

/// The profile grid. UIKit's collection view, because it has the system's drag and drop: hold a
/// post and move it, the others make room, and the grid scrolls at its edges.
struct FeedGrid: UIViewRepresentable {
    let posts: [FeedPost]
    let photos: [String: PhotoItem]
    let api: API?
    let selecting: Bool
    let selected: Set<String>
    let profile: FeedProfile
    let tap: (String) -> Void
    let menu: (FeedPost) -> [[FeedAction]]
    /// Puts posts, or photos of the tray, before a post (nil: last). Gives the posts after it.
    let drop: ([String], String?) -> [FeedPost]

    static let dragPrefix = "p3k-feed:"
    static let gap: CGFloat = 1

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UICollectionView {
        let layout = UICollectionViewFlowLayout()
        layout.minimumLineSpacing = Self.gap
        layout.minimumInteritemSpacing = Self.gap
        let v = FeedCollection(frame: .zero, collectionViewLayout: layout)
        v.backgroundColor = .clear
        v.alwaysBounceVertical = true
        // off by default on the iPhone
        v.dragInteractionEnabled = true
        v.delegate = context.coordinator
        v.dragDelegate = context.coordinator
        v.dropDelegate = context.coordinator
        context.coordinator.attach(v)
        return v
    }

    func updateUIView(_ v: UICollectionView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.show(posts)
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDelegateFlowLayout, UICollectionViewDragDelegate, UICollectionViewDropDelegate {
        enum Cell: Hashable { case profile, post(String) }

        var parent: FeedGrid
        private var posts: [FeedPost] = []
        private var data: UICollectionViewDiffableDataSource<Int, Cell>?

        init(_ parent: FeedGrid) { self.parent = parent }

        func attach(_ v: UICollectionView) {
            let cell = UICollectionView.CellRegistration<UICollectionViewCell, Cell> { [weak self] c, _, what in
                guard let self else { return }
                self.fill(c, what)
            }
            data = UICollectionViewDiffableDataSource(collectionView: v) { v, at, what in
                v.dequeueConfiguredReusableCell(using: cell, for: at, item: what)
            }
        }

        private func fill(_ c: UICollectionViewCell, _ what: Cell) {
            switch what {
            case .profile:
                let p = parent.profile
                c.contentConfiguration = UIHostingConfiguration { p }.margins(.all, 0)
                c.isAccessibilityElement = false
            case .post(let id):
                guard let i = posts.firstIndex(where: { $0.id == id }) else { return }
                let post = posts[i], on = parent.selected.contains(id)
                let thumb = FeedThumb(post: post, photos: parent.photos, api: parent.api, selecting: parent.selecting, selected: on)
                c.contentConfiguration = UIHostingConfiguration { thumb }.margins(.all, 0)
                c.isAccessibilityElement = true
                c.accessibilityLabel = "Post \(i + 1)" + (post.shots.count > 1 ? ", \(post.shots.count) photos" : "")
                c.accessibilityTraits = on ? [.button, .selected] : .button
                c.accessibilityIdentifier = "post"
            }
        }

        func show(_ new: [FeedPost]) {
            guard let data else { return }
            let first = data.snapshot().numberOfItems == 0
            posts = new
            var s = NSDiffableDataSourceSnapshot<Int, Cell>()
            s.appendSections([0, 1])
            s.appendItems([.profile], toSection: 0)
            s.appendItems(new.map { .post($0.id) }, toSection: 1)
            let had = Set(data.snapshot().itemIdentifiers)
            // a crop, a mark or the count may differ even where the order doesn't
            s.reconfigureItems(s.itemIdentifiers.filter(had.contains))
            data.apply(s, animatingDifferences: !first)
        }

        private func post(at i: IndexPath) -> FeedPost? {
            guard case .post(let id)? = data?.itemIdentifier(for: i) else { return nil }
            return posts.first { $0.id == id }
        }

        // MARK: layout

        func collectionView(_ v: UICollectionView, layout: UICollectionViewLayout, sizeForItemAt i: IndexPath) -> CGSize {
            let w = v.bounds.width
            guard i.section == 1 else { return CGSize(width: w, height: FeedProfile.height) }
            // whole pixels, so that three always fit
            let px = max(1, v.traitCollection.displayScale)
            let c = max(1, ((w - 2 * FeedGrid.gap) / 3 * px).rounded(.down) / px)
            return CGSize(width: c, height: (c / FeedRatio.thumb * px).rounded() / px)
        }

        // MARK: tapping

        func collectionView(_ v: UICollectionView, shouldSelectItemAt i: IndexPath) -> Bool {
            if let p = post(at: i) { parent.tap(p.id) }
            return false
        }

        func collectionView(_ v: UICollectionView, contextMenuConfigurationForItemsAt at: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
            guard !parent.selecting, let i = at.first, let p = post(at: i) else { return nil }
            let groups = parent.menu(p)
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
                UIMenu(children: groups.map { UIMenu(options: .displayInline, children: $0.map(\.element)) })
            }
        }

        // MARK: dragging

        func collectionView(_ v: UICollectionView, itemsForBeginning session: UIDragSession, at i: IndexPath) -> [UIDragItem] {
            guard let p = post(at: i) else { return [] }
            let many = parent.selecting && parent.selected.contains(p.id)
            let ids = many ? posts.map(\.id).filter(parent.selected.contains) : [p.id]
            // one thing under the finger, whatever number it stands for: the grid opens one gap
            let item = UIDragItem(itemProvider: NSItemProvider(object: (FeedGrid.dragPrefix + ids.joined(separator: ",")) as NSString))
            item.localObject = ids
            return [item]
        }

        func collectionView(_ v: UICollectionView, dragSessionIsRestrictedToDraggingApplication session: UIDragSession) -> Bool { true }

        func collectionView(_ v: UICollectionView, canHandle session: UIDropSession) -> Bool {
            session.localDragSession != nil && session.canLoadObjects(ofClass: NSString.self)
        }

        func collectionView(_ v: UICollectionView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath to: IndexPath?) -> UICollectionViewDropProposal {
            let how: UIDropOperation = v.hasActiveDrag ? .move : .copy
            guard to?.section == 1 else { return UICollectionViewDropProposal(operation: how, intent: .unspecified) }
            return UICollectionViewDropProposal(operation: how, intent: .insertAtDestinationIndexPath)
        }

        func collectionView(_ v: UICollectionView, performDropWith c: UICollectionViewDropCoordinator) {
            // over the profile: to the front; under the last row: to the end
            let to = c.destinationIndexPath.map { $0.section == 0 ? 0 : $0.item }
            if let one = c.items.first, let ids = one.dragItem.localObject as? [String] {
                // the place counts without the post under the finger, which left its own
                let touched = one.sourceIndexPath.flatMap { post(at: $0)?.id }
                put(ids, to, without: touched)
                if let i = data?.indexPath(for: .post(touched ?? ids[0])) { c.drop(one.dragItem, toItemAt: i) }
                return
            }
            _ = c.session.loadObjects(ofClass: NSString.self) { [weak self] got in
                guard let s = (got.first as? NSString) as String?, s.hasPrefix(FeedGrid.dragPrefix) else { return }
                self?.put(s.dropFirst(FeedGrid.dragPrefix.count).split(separator: ",").map(String.init), to)
            }
        }

        private func put(_ ids: [String], _ to: Int?, without touched: String? = nil) {
            let rest = posts.map(\.id).filter { $0 != touched }
            let before = to.flatMap { rest.indices.contains($0) ? rest[$0] : nil }
            // right away, for the picture to land in its place
            show(parent.drop(ids, before))
            Haptics.success()
        }
    }
}
