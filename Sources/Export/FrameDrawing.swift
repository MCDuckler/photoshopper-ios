import UIKit
import CoreImage

/// What fills the page around a photo, made from it once.
struct Backdrop {
    /// The photo's average color.
    let color: CGColor
    /// The photo, small and out of focus.
    let blur: CGImage?

    init(_ photo: CGImage) {
        func small(_ w: Int, _ h: Int) -> CGImage? {
            let c = CGContext.page(w, h)
            c?.interpolationQuality = .medium
            c?.draw(photo, in: CGRect(x: 0, y: 0, width: w, height: h))
            return c?.makeImage()
        }
        let k = 96 / CGFloat(max(photo.width, photo.height, 1))
        let s = small(max(1, Int(CGFloat(photo.width) * k)), max(1, Int(CGFloat(photo.height) * k)))
        if let s {
            let i = CIImage(cgImage: s)
            blur = CIContext().createCGImage(i.clampedToExtent().applyingGaussianBlur(sigma: 6), from: i.extent)
        } else { blur = nil }
        var sum = [0.0, 0.0, 0.0], n = 0.0
        if let s, let d = s.dataProvider?.data as Data? {
            for y in 0..<s.height {
                for x in 0..<s.width {
                    let at = y * s.bytesPerRow + x * 4
                    for c in 0..<3 { sum[c] += Double(d[at + c]) }
                    n += 1
                }
            }
        }
        let m = sum.map { CGFloat($0 / max(n, 1) / 255) }
        color = CGColor(srgbRed: m[0], green: m[1], blue: m[2], alpha: 1)
    }
}

extension UIImage {
    /// As Core Graphics takes it, also when it was decoded for the display only.
    var drawn: CGImage? { cgImage ?? preparingForDrawing() }

    private func preparingForDrawing() -> CGImage? {
        let f = UIGraphicsImageRendererFormat()
        f.scale = scale
        return UIGraphicsImageRenderer(size: size, format: f).image { _ in draw(at: .zero) }.cgImage
    }
}

extension CGContext {
    /// An empty sRGB page.
    static func page(_ w: Int, _ h: Int) -> CGContext? {
        CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    }

    /// An image upright in a context whose y goes down.
    fileprivate func upright(_ i: CGImage, in r: CGRect, turned: Bool = false) {
        saveGState()
        translateBy(x: r.midX, y: r.midY)
        if turned { rotate(by: .pi / 2) }
        scaleBy(x: 1, y: -1)
        let s = turned ? CGSize(width: r.height, height: r.width) : r.size
        draw(i, in: CGRect(x: -s.width / 2, y: -s.height / 2, width: s.width, height: s.height))
        restoreGState()
    }
}

extension Frame {
    /// Draws the page. The preview and the file both come from here; y goes down.
    func paint(_ photo: CGImage, _ place: Place, _ behind: Backdrop, in c: CGContext) {
        let page = CGRect(origin: .zero, size: place.page)
        c.interpolationQuality = .high
        switch back {
        case .black: c.setFillColor(CGColor(gray: 0, alpha: 1)); c.fill(page)
        case .white: c.setFillColor(CGColor(gray: 1, alpha: 1)); c.fill(page)
        case .color: c.setFillColor(behind.color); c.fill(page)
        case .blur:
            c.setFillColor(behind.color)
            c.fill(page)
            if let b = behind.blur {
                let k = max(page.width / CGFloat(b.width), page.height / CGFloat(b.height))
                let s = CGSize(width: CGFloat(b.width) * k, height: CGFloat(b.height) * k)
                c.saveGState()
                c.clip(to: page)
                c.upright(b, in: CGRect(x: page.midX - s.width / 2, y: page.midY - s.height / 2, width: s.width, height: s.height))
                c.restoreGState()
            }
            c.setFillColor(CGColor(gray: 0, alpha: 0.25))
            c.fill(page)
        }
        c.saveGState()
        c.clip(to: place.hole)
        c.upright(photo, in: place.photo, turned: place.turned)
        c.restoreGState()
    }

    /// The finished page.
    func draw(_ photo: CGImage, at: CGPoint, screen: CGSize) -> CGImage? {
        let p = place(photo: CGSize(width: photo.width, height: photo.height), at: at, screen: screen)
        guard let c = CGContext.page(Int(p.page.width), Int(p.page.height)) else { return nil }
        c.translateBy(x: 0, y: p.page.height)
        c.scaleBy(x: 1, y: -1)
        paint(photo, p, Backdrop(photo), in: c)
        return c.makeImage()
    }
}
