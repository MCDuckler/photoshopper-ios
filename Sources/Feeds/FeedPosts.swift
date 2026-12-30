import SwiftUI

/// The posts one under the other, as one scrolls through a profile, opened at one of them.
struct FeedPosts: View {
    let posts: [FeedPost]
    let photos: [String: PhotoItem]
    let api: API?
    let name: String
    let start: String
    let back: () -> Void
    let menu: (FeedPost, FeedShot) -> [[FeedAction]]

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                VStack(spacing: 0) {
                    Text(Feed.handle(name)).font(.system(size: 11, weight: .semibold)).foregroundStyle(FeedInk.dim).lineLimit(1)
                    Text("Posts").font(.system(size: 16, weight: .bold))
                }
                HStack {
                    Button(action: back) { Image(systemName: "chevron.left").font(.system(size: 20, weight: .semibold)).frame(width: 44, height: 44) }
                        .accessibilityLabel("Back to the grid")
                    Spacer()
                }
            }
            .frame(height: 44)
            .overlay(alignment: .bottom) { Rectangle().fill(FeedInk.hair).frame(height: 0.5) }
            GeometryReader { g in list(g.size.width) }
        }
        .buttonStyle(.plain)
        .foregroundStyle(FeedInk.text)
        .background(FeedInk.bg)
    }

    private func list(_ width: CGFloat) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(posts) { p in
                        FeedPostView(post: p, photos: photos, api: api, name: name, width: width) { menu(p, $0) }.id(p.id)
                    }
                }
            }
            .task {
                scroll.scrollTo(start, anchor: .top)
                // once more when the posts around it have their real heights
                try? await Task.sleep(nanoseconds: 60_000_000)
                scroll.scrollTo(start, anchor: .top)
            }
        }
    }
}

struct FeedPostView: View {
    let post: FeedPost
    let photos: [String: PhotoItem]
    let api: API?
    let name: String
    let width: CGFloat
    let menu: (FeedShot) -> [[FeedAction]]
    @State private var slide: String?

    private var at: Int { post.shots.firstIndex { $0.id == slide } ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            head
            pictures
            if post.shots.count > 1 { dots }
            icons
            HStack(spacing: 6) {
                Text(Feed.handle(name)).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Capsule().fill(FeedInk.button).frame(width: 130, height: 8)
            }
            .padding(.horizontal, 12)
            Text("2 days ago").font(.system(size: 12)).foregroundStyle(FeedInk.dim)
                .padding(.horizontal, 12).padding(.top, 4).padding(.bottom, 14)
        }
    }

    private var head: some View {
        HStack(spacing: 10) {
            FeedFace(name: name, size: 32)
            Text(Feed.handle(name)).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            Spacer()
            Menu {
                FeedMenu(groups: post.shots.indices.contains(at) ? menu(post.shots[at]) : [])
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 16, weight: .semibold)).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Change this post")
        }
        .padding(.leading, 12)
        .frame(height: 52)
    }

    private func picture(_ s: FeedShot) -> some View {
        FeedPicture(photo: photos[s.photo], api: api, cut: post.cut(s, photos), sharp: true)
    }

    @ViewBuilder private var pictures: some View {
        let h = (width / post.aspect(photos)).rounded()
        if post.shots.count == 1 {
            picture(post.shots[0]).frame(width: width, height: h)
        } else {
            TabView(selection: Binding(get: { post.shots[at].id }, set: { slide = $0 })) {
                ForEach(post.shots) { s in picture(s).frame(width: width, height: h).contentShape(Rectangle()).tag(s.id) }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(width: width, height: h)
            .overlay(alignment: .topTrailing) {
                Text("\(at + 1)/\(post.shots.count)").font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Color.black.opacity(0.6), in: Capsule()).padding(12)
            }
        }
    }

    private var dots: some View {
        HStack(spacing: 4) {
            ForEach(Array(post.shots.enumerated()), id: \.element.id) { i, _ in
                Circle().fill(i == at ? Color(uiColor: .systemBlue) : FeedInk.hair).frame(width: 6, height: 6)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 20, alignment: .bottom)
        .accessibilityHidden(true)
    }

    private var icons: some View {
        HStack(spacing: 14) {
            count("heart", "128")
            count("message", "12", flip: true)
            count("arrow.2.squarepath", "3")
            count("paperplane", "8")
            Spacer()
            Image(systemName: "bookmark").font(.system(size: 21))
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .accessibilityHidden(true)
    }

    private func count(_ symbol: String, _ n: String, flip: Bool = false) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 21)).scaleEffect(x: flip ? -1 : 1, y: 1)
            Text(n).font(.system(size: 13, weight: .semibold))
        }
    }
}

/// `FeedAction`s in a SwiftUI menu.
struct FeedMenu: View {
    let groups: [[FeedAction]]

    var body: some View {
        ForEach(Array(groups.enumerated()), id: \.offset) { _, g in
            Section {
                ForEach(g) { a in
                    if a.children.isEmpty { button(a) } else {
                        Menu { ForEach(a.children) { c in button(c) } } label: { Label(a.title, systemImage: a.symbol) }
                    }
                }
            }
        }
    }

    @ViewBuilder private func button(_ a: FeedAction) -> some View {
        Button(role: a.destructive ? .destructive : nil, action: a.run) {
            if a.on { Label(a.title, systemImage: "checkmark") }
            else if a.symbol.isEmpty { Text(a.title) }
            else { Label(a.title, systemImage: a.symbol) }
        }
    }
}

/// One post large, to choose its shape and drag its pictures to what should show: in the post,
/// and in its thumbnail in the grid.
struct FeedCropSheet: View {
    @ObservedObject var s: BoardSession
    let id: String
    @State var shot: String
    /// The post while a finger moves a picture.
    @State private var live: FeedPost?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            GeometryReader { g in
                ScrollView {
                    if let p = live ?? s.feedPosts.first(where: { $0.id == id }) { content(p, g.size) }
                }
                // the drag belongs to the pictures
                .scrollDisabled(true)
            }
            .navigationTitle("Crop")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Middle") { middle() } }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.large])
    }

    private func content(_ p: FeedPost, _ size: CGSize) -> some View {
        let one = p.shots.first { $0.id == shot } ?? p.shots[0]
        let r = p.aspect(s.photos)
        let room = CGSize(width: size.width - 32, height: max(120, size.height - (p.shots.count > 1 ? 330 : 270)))
        let w = min(room.width, room.height * r)
        return VStack(spacing: 14) {
            Picker("Shape", selection: Binding(get: { p.ratio }, set: { s.feedShape($0, [id]) })) {
                ForEach(FeedRatio.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            FeedPicture(photo: s.photos[one.photo], api: s.api, cut: p.cut(one, s.photos), sharp: true)
                .frame(width: w, height: w / r)
                .contentShape(Rectangle())
                .gesture(move(p, one, CGSize(width: w, height: w / r)))
                .accessibilityLabel("The post")
            if p.shots.count > 1 { shots(p, one) }
            HStack(alignment: .center, spacing: 16) {
                FeedPicture(photo: s.photos[p.shots[0].photo], api: s.api, cut: p.thumbCut(s.photos))
                    .frame(width: 105, height: 140)
                    .contentShape(Rectangle())
                    .gesture(moveThumb(p, 140 * r))
                    .accessibilityLabel("The post in the grid")
                VStack(alignment: .leading, spacing: 6) {
                    Theme.label("In the grid")
                    Theme.meta("Drag either picture to choose the part that shows.")
                }
                Spacer(minLength: 0)
            }
        }
        .padding(16)
    }

    private func shots(_ p: FeedPost, _ one: FeedShot) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(p.shots) { x in
                    Button { shot = x.id } label: {
                        RemoteImage(request: s.photos[x.photo].flatMap { s.api?.thumb($0) }).frame(width: 46, height: 46)
                            .overlay { if x.id == one.id { Rectangle().strokeBorder(Theme.red, lineWidth: 2) } }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(height: 46)
    }

    private func now() -> FeedPost? { s.feedPosts.first { $0.id == id } }

    private func move(_ p: FeedPost, _ one: FeedShot, _ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { v in
                guard var n = now(), let i = n.shots.firstIndex(where: { $0.id == one.id }) else { return }
                let c = n.cut(n.shots[i], s.photos)
                n.shots[i].cx = FeedCrop.pan(n.shots[i].cx, v.translation.width, room: size.width / c.width - size.width)
                n.shots[i].cy = FeedCrop.pan(n.shots[i].cy, v.translation.height, room: size.height / c.height - size.height)
                live = n
            }
            .onEnded { _ in keep() }
    }

    /// `whole`: how wide the post is at the thumbnail's height.
    private func moveThumb(_ p: FeedPost, _ whole: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { v in
                guard var n = now() else { return }
                n.gx = FeedCrop.pan(n.gx, v.translation.width, room: whole - 105)
                live = n
            }
            .onEnded { _ in keep() }
    }

    private func keep() {
        guard let n = live else { return }
        live = nil
        s.feedChange { m in
            m[n.id]?.data["gx"] = .number(Double(n.gx))
            for x in n.shots {
                m[x.id]?.data["cx"] = .number(Double(x.cx))
                m[x.id]?.data["cy"] = .number(Double(x.cy))
            }
        }
    }

    private func middle() {
        s.feedChange { m in
            m[id]?.data["gx"] = nil
            m[shot]?.data["cx"] = nil
            m[shot]?.data["cy"] = nil
        }
    }
}
