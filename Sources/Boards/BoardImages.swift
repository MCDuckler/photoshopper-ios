import UIKit
import ImageIO

/// Pictures for the canvas, decoded no larger than they show. A board can hold a thousand
/// photos; at 512 px each they wouldn't fit in memory, so far-out views use small ones.
@MainActor
final class BoardImages {
    var onReady: (() -> Void)?

    private struct Job { let key: String; let request: URLRequest; let px: Int }
    private let memory = NSCache<NSString, UIImage>()
    private var waiting: [Job] = []
    private var active: Set<String> = []
    private var failed: Set<String> = []
    private static let sizes = [160, 512, 2048]

    init() { memory.totalCostLimit = 160 * 1024 * 1024 }

    /// Starts a new round of wishes; what the last one still waited for is off screen by now.
    func begin() { waiting.removeAll() }
    func retryFailed() { failed.removeAll() }

    /// The best picture there is right now for showing `p` at `px` pixels; loads the right
    /// one if it isn't here. The key changes when a better one arrives.
    func image(_ p: PhotoItem, px: CGFloat, api: API?) -> (key: String, image: UIImage)? {
        let want = Self.sizes.first { CGFloat($0) >= px * 0.8 } ?? Self.sizes[Self.sizes.count - 1]
        let version = p.has_edit ? Int(p.edited_at ?? 0) : 0
        func key(_ s: Int) -> String { "\(p.id)|\(version)|\(s)" }
        let k = key(want)
        if let i = memory.object(forKey: k as NSString) { return (k, i) }
        if let api, !active.contains(k), !failed.contains(k) {
            waiting.append(Job(key: k, request: want > 512 ? api.preview(p) : api.thumb(p), px: want))
        }
        for s in Self.sizes.reversed() where s != want {
            if let i = memory.object(forKey: key(s) as NSString) { return (key(s), i) }
        }
        return nil
    }

    func pump() {
        while active.count < 6, !waiting.isEmpty {
            let job = waiting.removeFirst()
            guard active.insert(job.key).inserted else { continue }
            Task { [weak self] in
                let img = await Self.load(job.request, px: job.px)
                guard let self else { return }
                self.active.remove(job.key)
                if let img {
                    let cost = Int(img.size.width * img.size.height * img.scale * img.scale * 4)
                    self.memory.setObject(img, forKey: job.key as NSString, cost: cost)
                } else {
                    self.failed.insert(job.key)
                }
                self.onReady?()
                self.pump()
            }
        }
    }

    private nonisolated static func load(_ r: URLRequest, px: Int) async -> UIImage? {
        guard let d = await ImageLoader.shared.data(r) else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> UIImage? in
            Self.decode(d, px: px).map { UIImage(cgImage: $0) }
        }.value
    }

    private nonisolated static func decode(_ d: Data, px: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(d as CFData, nil) else { return nil }
        let o: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: px,
                                  kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, o as CFDictionary)
    }

    /// Each photo's main colour (`BoardColour` bin) from its thumbnail.
    static func colours(_ ids: [String], photos: [String: PhotoItem], api: API?) async -> [String: Int] {
        guard let api else { return [:] }
        let jobs = ids.compactMap { id in photos[id].map { (id, api.thumb($0)) } }
        var out: [String: Int] = [:]
        await withTaskGroup(of: (String, Int?).self) { group in
            var running = 0
            for (id, r) in jobs {
                if running == 6, let (done, bin) = await group.next() {
                    out[done] = bin
                    running -= 1
                }
                group.addTask { (id, await Self.colour(r)) }
                running += 1
            }
            for await (done, bin) in group { out[done] = bin }
        }
        return out
    }

    private nonisolated static func colour(_ r: URLRequest) async -> Int? {
        guard let d = await ImageLoader.shared.data(r), let img = decode(d, px: 48) else { return nil }
        var px = [UInt8](repeating: 0, count: img.width * img.height * 4)
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let c = CGContext(data: buf.baseAddress, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: img.width * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            c.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
            return true
        }
        return ok ? BoardColour.bin(rgba: px) : nil
    }
}

extension UIColor {
    /// "#rrggbb" as boards store colours.
    convenience init?(board hex: String?) {
        guard let hex, let v = UInt32(hex.drop { $0 == "#" }, radix: 16) else { return nil }
        self.init(red: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    }
    static let p3kRed = UIColor(red: 0xE4 / 255, green: 0, blue: 0x2B / 255, alpha: 1)
}
