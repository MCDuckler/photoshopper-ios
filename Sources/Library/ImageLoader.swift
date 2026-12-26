import UIKit
import SwiftUI

/// Memory cache of decoded images over a large one on disk. Pictures are filed by their path on
/// the server, not its address: what was seen at home is there on the road, and without any
/// connection.
final class ImageLoader: @unchecked Sendable {
    static let shared = ImageLoader()
    private let memory = NSCache<NSString, UIImage>()
    private let disk = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 1024 * 1024 * 1024)
    private let session: URLSession

    private init() {
        memory.totalCostLimit = 256 * 1024 * 1024
        let c = URLSessionConfiguration.default
        c.urlCache = nil
        c.httpMaximumConnectionsPerHost = 6
        session = URLSession(configuration: c)
    }

    private static func key(_ r: URLRequest) -> String? {
        guard let u = r.url, let c = URLComponents(url: u, resolvingAgainstBaseURL: true) else { return nil }
        return c.percentEncodedPath + (c.percentEncodedQuery.map { "?" + $0 } ?? "")
    }

    private static func filed(_ key: String) -> URLRequest? { URL(string: "https://library.p3k" + key).map { URLRequest(url: $0) } }

    func cached(_ r: URLRequest) -> UIImage? {
        guard let k = Self.key(r) else { return nil }
        return memory.object(forKey: k as NSString)
    }

    func image(_ r: URLRequest) async -> UIImage? {
        guard let k = Self.key(r) else { return nil }
        if let i = memory.object(forKey: k as NSString) { return i }
        let t = join(k, r)
        return await withTaskCancellationHandler { await t.value } onCancel: { self.leave(k, t) }
    }

    // One load per picture, however many wait for it; it stops when the last one has gone.
    private struct Load { let task: Task<UIImage?, Never>; var waiting: Int }
    private var loads: [String: Load] = [:]
    private let lock = NSLock()

    private func join(_ k: String, _ r: URLRequest) -> Task<UIImage?, Never> {
        lock.lock()
        defer { lock.unlock() }
        if let l = loads[k] { loads[k]?.waiting += 1; return l.task }
        let t = Task.detached(priority: .userInitiated) {
            let img = await self.load(r, k)
            // a cancelled load was taken off the list already, and another may have begun
            if !Task.isCancelled { self.done(k) }
            return img
        }
        loads[k] = Load(task: t, waiting: 1)
        return t
    }

    private func done(_ k: String) { lock.lock(); loads[k] = nil; lock.unlock() }

    private func leave(_ k: String, _ t: Task<UIImage?, Never>) {
        lock.lock()
        defer { lock.unlock() }
        guard let l = loads[k], l.task == t else { return }
        if l.waiting > 1 { loads[k]?.waiting -= 1 } else { loads[k] = nil; t.cancel() }
    }

    private func load(_ r: URLRequest, _ k: String) async -> UIImage? {
        guard let d = await data(r), !Task.isCancelled, let img = UIImage(data: d) else { return nil }
        let ready = await img.byPreparingForDisplay() ?? img
        // what it takes decoded: 4 bytes a pixel
        let pixels = ready.size.width * ready.scale * ready.size.height * ready.scale
        memory.setObject(ready, forKey: k as NSString, cost: Int(pixels) * 4)
        return ready
    }

    /// The bytes as they came (16-bit PNGs must not be decoded to 8 bits).
    func data(_ r: URLRequest) async -> Data? {
        guard let k = Self.key(r), let file = Self.filed(k) else { return nil }
        if let c = disk.cachedResponse(for: file) { return c.data }
        guard let (d, resp) = try? await session.data(for: r), let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        // the server says which addresses always give the same picture
        if Self.lasts(http), let u = file.url,
           let keep = HTTPURLResponse(url: u, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Cache-Control": "max-age=31536000"]) {
            disk.storeCachedResponse(CachedURLResponse(response: keep, data: d, userInfo: nil, storagePolicy: .allowed), for: file)
        }
        return d
    }

    private static func lasts(_ r: HTTPURLResponse) -> Bool {
        guard let c = r.value(forHTTPHeaderField: "Cache-Control"), let a = c.range(of: "max-age=") else { return false }
        return (Int(c[a.upperBound...].prefix { $0.isNumber }) ?? 0) >= 86400
    }

    func prefetch(_ r: URLRequest) { Task.detached(priority: .utility) { _ = await self.image(r) } }
}

struct RemoteImage: View {
    let request: URLRequest?
    var fill = true
    /// Grey box while loading; off when this image sits over a low-res stand-in.
    var placeholder = true
    @State private var img: UIImage?

    init(request: URLRequest?, fill: Bool = true, placeholder: Bool = true) {
        self.request = request
        self.fill = fill
        self.placeholder = placeholder
        // Straight from memory on first render, so a promoted deck card never flashes.
        _img = State(initialValue: request.flatMap { ImageLoader.shared.cached($0) })
    }

    var body: some View {
        ZStack {
            if placeholder { Color.primary.opacity(0.06) }
            if let img {
                Image(uiImage: img).resizable()
                    .aspectRatio(contentMode: fill ? .fill : .fit)
                    .transition(.opacity)
            }
        }
        .clipped()
        .task(id: request?.url) {
            guard let request else { img = nil; return }
            if let c = ImageLoader.shared.cached(request) { img = c; return }
            img = nil
            let loaded = await ImageLoader.shared.image(request)
            withAnimation(.easeOut(duration: 0.15)) { img = loaded }
        }
    }
}
