import SwiftUI
import Photos

/// A photo to export: how to get its picture for the preview, and its recipe if that is newer
/// than the saved one.
struct ExportPhoto: Identifiable {
    let id: String
    var recipe: JSONValue?
    let picture: () async -> UIImage?
}

struct ExportTarget: Identifiable { let id = UUID(); let photos: [ExportPhoto] }

/// Export for a story, a post, a phone screen or as it is: pick the shape, how the photo sits in
/// it and what goes around, then save or share. One choice for all photos, kept for next time.
struct ExportScreen: View {
    let api: API
    let photos: [ExportPhoto]
    /// Says how it went, after closing.
    let done: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage("exportFrame") private var kept = Data()
    @State private var frame = Frame()
    @State private var index = 0
    @State private var picture: CGImage?
    @State private var behind: Backdrop?
    @State private var missing = false
    /// Where each photo was dragged to.
    @State private var at: [String: CGPoint] = [:]
    @State private var from: CGPoint?
    @State private var working: String?
    @State private var work: Task<Void, Never>?
    @State private var share: ShareBatch?
    @State private var toast: String?

    private static let middle = CGPoint(x: 0.5, y: 0.5)
    private var photo: ExportPhoto { photos[index] }

    /// This device's screen, upright, in pixels.
    private static var screen: CGSize { UIScreen.main.nativeBounds.size }
    private static var device: String { UIDevice.current.userInterfaceIdiom == .pad ? "This iPad" : "This iPhone" }

    private var place: Frame.Place? {
        picture.map { frame.place(photo: CGSize(width: $0.width, height: $0.height), at: at[photo.id] ?? Self.middle, screen: Self.screen) }
    }

    var body: some View {
        VStack(spacing: 0) {
            top
            preview
            VStack(spacing: 14) {
                shapes
                sitting
                around
            }
            .padding(.vertical, 14)
            .disabled(working != nil)
            bottom
        }
        .toast($toast, bottom: 90)
        .task(id: index) { await load() }
        .onAppear { if let f = try? JSONDecoder().decode(Frame.self, from: kept) { frame = f } }
        .onChange(of: frame) { _, f in kept = (try? JSONEncoder().encode(f)) ?? Data() }
        .onDisappear { work?.cancel() }
        .sheet(item: $share) { b in ShareSheet(items: b.urls).ignoresSafeArea() }
    }

    private func load() async {
        picture = nil
        behind = nil
        missing = false
        let id = photo.id
        let got = await photo.picture()?.drawn
        guard !Task.isCancelled, id == photo.id else { return }
        guard let got else { missing = true; return }
        let b = await Task.detached { Backdrop(got) }.value
        guard !Task.isCancelled, id == photo.id else { return }
        behind = b
        picture = got
    }

    // MARK: top and picture

    private var top: some View {
        ZStack {
            VStack(spacing: 1) {
                Text("Export").font(.custom("Helvetica Neue", size: 16).weight(.bold))
                Text(size).font(.custom("Helvetica Neue", size: 11)).foregroundStyle(.secondary).monospacedDigit()
            }
            HStack {
                Button("Close") { dismiss() }.font(.custom("Helvetica Neue", size: 15))
                Spacer()
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private var size: String {
        if frame.shape == .original { return frame.full ? "Full size" : "2048 px" }
        let p = frame.page(photo: .zero, screen: Self.screen)
        return "\(Int(p.width)) × \(Int(p.height))"
    }

    private var preview: some View {
        GeometryReader { g in
            ZStack {
                Color.primary.opacity(0.08)
                if let picture, let behind, let place {
                    let fit = EditorView.fit(place.page.width / max(place.page.height, 1), in: CGSize(width: g.size.width - 32, height: g.size.height - 28))
                    let k = fit.width / place.page.width
                    Canvas { c, _ in
                        c.withCGContext { cg in
                            cg.scaleBy(x: k, y: k)
                            frame.paint(picture, place, behind, in: cg)
                        }
                    }
                    .frame(width: fit.width, height: fit.height)
                    .shadow(color: .black.opacity(0.2), radius: 8, y: 2)
                    .gesture(DragGesture(minimumDistance: 4)
                        .onChanged { v in
                            let start = from ?? at[photo.id] ?? Self.middle
                            from = start
                            let to = Frame.drag(start, by: CGSize(width: v.translation.width / k, height: v.translation.height / k), in: place)
                            if to == Self.middle, at[photo.id] ?? Self.middle != to { Haptics.tick() }
                            at[photo.id] = to
                        }
                        .onEnded { _ in from = nil })
                    .onTapGesture(count: 2) { withAnimation { at[photo.id] = nil } }
                    .accessibilityElement()
                    .accessibilityLabel("Preview")
                    .accessibilityIdentifier("export preview")
                } else if missing {
                    VStack(spacing: 10) {
                        Theme.meta("The photo couldn't be loaded.")
                        TextButton(title: "Try Again") { Task { await load() } }
                    }
                } else { ProgressView() }
                if photos.count > 1 {
                    HStack {
                        arrow("chevron.left", "Previous", index > 0) { index -= 1 }
                        Spacer()
                        arrow("chevron.right", "Next", index < photos.count - 1) { index += 1 }
                    }
                    .padding(.horizontal, 6)
                    Text("\(index + 1) / \(photos.count)")
                        .font(.custom("Helvetica Neue", size: 11).weight(.medium)).monospacedDigit()
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.black.opacity(0.55), in: Capsule()).foregroundStyle(.white)
                        .frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 4)
                }
            }
        }
    }

    private func arrow(_ icon: String, _ name: String, _ on: Bool, _ go: @escaping () -> Void) -> some View {
        Button { Haptics.tick(); go() } label: {
            Image(systemName: icon).font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                .frame(width: 30, height: 44).background(.black.opacity(0.35), in: Capsule())
        }
        .opacity(on ? 1 : 0).disabled(!on)
        .accessibilityLabel(name)
    }

    // MARK: choices

    private var shapes: some View {
        ScrollViewReader { r in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .bottom, spacing: 6) {
                    shape(.story, "Story", 9.0 / 16)
                    shape(.tall, "3:4", 3.0 / 4)
                    shape(.portrait, "4:5", 4.0 / 5)
                    shape(.square, "Square", 1)
                    shape(.wide, "Wide", 16.0 / 9)
                    shape(.screen, Self.device, Self.screen.width / Self.screen.height)
                    shape(.original, "As It Is", nil)
                }
                .padding(.horizontal, 12)
            }
            .onAppear { r.scrollTo(frame.shape) }
            .onChange(of: frame.shape) { _, s in withAnimation { r.scrollTo(s) } }
        }
    }

    private func shape(_ s: Frame.Shape, _ name: String, _ aspect: CGFloat?) -> some View {
        let on = frame.shape == s
        let box = EditorView.fit(aspect ?? 1.5, in: CGSize(width: 30, height: 30))
        return Button { Haptics.tick(); frame.shape = s } label: {
            VStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .strokeBorder(on ? Theme.red : Color.secondary, style: StrokeStyle(lineWidth: on ? 2 : 1.5, dash: aspect == nil ? [3, 2] : []))
                    .frame(width: box.width, height: box.height).frame(height: 30)
                Text(name).font(.custom("Helvetica Neue", size: 11).weight(on ? .bold : .regular)).lineLimit(1).fixedSize()
                    .foregroundStyle(on ? Theme.red : .primary)
            }
            .frame(minWidth: 50).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(s)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Turning only shows where it would do something; a photo that already stands isn't turned.
    private var canTurn: Bool {
        if photos.count > 1 { return frame.shape != .square }
        return picture.map { frame.lies(across: CGSize(width: $0.width, height: $0.height), screen: Self.screen) } ?? (frame.fit == .turned)
    }

    @ViewBuilder private var sitting: some View {
        if frame.shape == .original {
            Picker("Size", selection: $frame.full) {
                Text("2048 px").tag(false)
                Text("Full Size").tag(true)
            }
            .pickerStyle(.segmented).padding(.horizontal, 16)
        } else {
            Picker("Photo", selection: Binding(get: { frame.fit == .turned && !canTurn ? .whole : frame.fit }, set: { frame.fit = $0; at = [:]; Haptics.tick() })) {
                Text("Whole").tag(Frame.Fit.whole)
                Text("Fill").tag(Frame.Fit.fill)
                if canTurn { Text("Turned").tag(Frame.Fit.turned) }
            }
            .pickerStyle(.segmented).padding(.horizontal, 16)
        }
    }

    private var around: some View {
        HStack(spacing: 12) {
            ForEach(Frame.Back.allCases, id: \.self) { b in
                Button { Haptics.tick(); frame.back = b } label: {
                    swatch(b).frame(width: 28, height: 28).clipShape(Circle())
                        .overlay(Circle().stroke(Color.primary.opacity(0.25), lineWidth: 1))
                        .padding(3)
                        .overlay(Circle().stroke(frame.back == b ? Theme.red : .clear, lineWidth: 2))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(["Black", "White", "Photo's color", "Blurred photo"][Frame.Back.allCases.firstIndex(of: b)!])
                .accessibilityAddTraits(frame.back == b ? .isSelected : [])
            }
            // fills the page: nothing around it to color
            .opacity(place?.covers == true ? 0.35 : 1)
            Spacer(minLength: 4)
            Text("Border").font(.custom("Helvetica Neue", size: 12)).foregroundStyle(.secondary)
            Slider(value: $frame.border, in: 0...Frame.mostBorder, step: 0.005).tint(Theme.red).frame(maxWidth: 150)
                .accessibilityLabel("Border")
        }
        .padding(.horizontal, 16)
    }

    @ViewBuilder private func swatch(_ b: Frame.Back) -> some View {
        switch b {
        case .black: Color.black
        case .white: Color.white
        case .color: behind.map { Color(cgColor: $0.color) } ?? Color.gray
        case .blur:
            if let i = behind?.blur { Image(decorative: i, scale: 1).resizable().scaledToFill() } else { Color.gray.opacity(0.5) }
        }
    }

    // MARK: making them

    @ViewBuilder private var bottom: some View {
        Group {
            if let working {
                HStack(spacing: 12) {
                    ProgressView()
                    Text(working).font(.custom("Helvetica Neue", size: 14)).monospacedDigit()
                    Spacer()
                    TextButton(title: "Stop") { work?.cancel() }
                }
            } else {
                HStack(spacing: 10) {
                    TextButton(title: photos.count == 1 ? "Save to Photos" : "Save \(photos.count) to Photos", primary: true) { work = Task { await save() } }
                    TextButton(title: "Share…") { work = Task { await shareAll() } }
                }
            }
        }
        .frame(minHeight: 44)
        .padding(.horizontal, 16).padding(.bottom, 12)
    }

    /// One finished JPEG and its name.
    private func make(_ p: ExportPhoto) async throws -> (Data, String) {
        var recipe = p.recipe
        if recipe == nil { recipe = Recipe(server: try await api.edit(p.id)?.recipe).json }
        let r = recipe ?? Recipe.fresh.json
        let f = frame, spot = at[p.id] ?? Self.middle, screen = Self.screen
        if f.plain { return try await api.render(p.id, recipe: r, web: !f.full) }
        var edge: Int?
        if f.shape == .original { edge = f.full ? nil : 2048 } else {
            // the shape after cropping is known from the picture; then as many pixels as are drawn
            guard let s = await p.picture()?.size else { throw APIError.status(0, "The photo couldn't be loaded") }
            edge = min(8192, max(256, f.place(photo: s, at: spot, screen: screen).longEdge))
        }
        let (d, name) = try await api.render(p.id, recipe: r, longEdge: edge, quality: 95)
        let out = await Task.detached(priority: .userInitiated) { () -> Data? in
            autoreleasepool { () -> Data? in
                guard let photo = UIImage(data: d)?.drawn, let page = f.draw(photo, at: spot, screen: screen) else { return nil }
                return UIImage(cgImage: page).jpegData(compressionQuality: 0.94)
            }
        }.value
        guard let out else { throw APIError.status(0, "The picture couldn't be drawn") }
        let stem = (name as NSString).deletingPathExtension
        return (out, "\(stem)-\(f.shape == .original ? "border" : f.shape.rawValue).jpg")
    }

    /// Makes them one after the other; `keep` takes each. How many worked, and the last error.
    private func each(_ keep: (Data, String) async throws -> Void) async -> (Int, String?) {
        var n = 0, failed: String?
        for (i, p) in photos.enumerated() {
            if Task.isCancelled { break }
            working = photos.count == 1 ? "Rendering…" : "Rendering \(i + 1) of \(photos.count)…"
            do {
                let (d, name) = try await make(p)
                try Task.checkCancellation()
                try await keep(d, name)
                n += 1
            } catch { if !Task.isCancelled { failed = error.localizedDescription } }
        }
        working = nil
        return (n, failed)
    }

    private func save() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { toast = "No permission to add photos"; return }
        let (n, failed) = await each { d, _ in
            // new, so it stands first where Instagram and others show recent photos
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: d, options: nil)
            }
        }
        if n < photos.count {
            toast = failed.map { "\(n) of \(photos.count) saved: \($0)" } ?? "Stopped, \(n) saved"
            Haptics.warn()
            return
        }
        Haptics.success()
        dismiss()
        done(n == 1 ? "Saved to Photos" : "\(n) saved to Photos")
    }

    private func shareAll() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString.prefix(6))", isDirectory: true)
        var urls: [URL] = []
        let (n, failed) = await each { d, name in
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var u = dir.appendingPathComponent(name)
            // two folders may each have a DSC0001
            if FileManager.default.fileExists(atPath: u.path) { u = dir.appendingPathComponent("\(urls.count + 1)-" + name) }
            try d.write(to: u, options: .atomic)
            urls.append(u)
        }
        if n < photos.count {
            toast = failed.map { "\(n) of \(photos.count) rendered: \($0)" } ?? "Stopped"
            Haptics.warn()
        }
        if n == photos.count { share = ShareBatch(urls: urls) }
    }
}
