import UIKit

/// One item's layers, in world units (the canvas scales the world as a whole).
@MainActor
final class BoardNode {
    let root = CALayer()
    private(set) var item: BoardItem
    private var rating = 0
    private var dark = false
    private var shape: CAShapeLayer?
    private var text: CATextLayer?
    private var stars: CATextLayer?
    /// Which picture is showing.
    var imageKey: String?

    init(_ it: BoardItem) {
        item = it
        root.contentsGravity = .resizeAspectFill
        root.minificationFilter = .trilinear
    }

    /// The title's size and strip: readable from far out, never smaller than at 100 %.
    static func titleSize(_ zoom: CGFloat) -> CGFloat { min(260, max(15, 14 / zoom)) }
    static func titleH(_ zoom: CGFloat) -> CGFloat { titleSize(zoom) * 1.8 }

    func update(_ it: BoardItem, photo: PhotoItem?, dark: Bool, zoom: CGFloat, scale: CGFloat) {
        let same = root.superlayer != nil && it == item && dark == self.dark && (photo?.rating ?? 0) == rating
        guard !same else { return }
        item = it
        self.dark = dark
        rating = photo?.rating ?? 0
        root.transform = CATransform3DIdentity
        root.bounds = CGRect(x: 0, y: 0, width: it.w, height: it.h)
        root.position = CGPoint(x: it.x + it.w / 2, y: it.y + it.h / 2)
        if it.rot != 0 { root.transform = CATransform3DMakeRotation(it.rot * .pi / 180, 0, 0, 1) }

        switch it.kind {
        case .photo:
            root.backgroundColor = UIColor.gray.withAlphaComponent(0.25).cgColor
            root.masksToBounds = true
            root.contentsRect = it.crop ?? CGRect(x: 0, y: 0, width: 1, height: 1)
            root.opacity = rating < 0 ? 0.35 : 1
            drawStars()
        case .frame:
            root.backgroundColor = (dark ? UIColor.white : UIColor.black).withAlphaComponent(dark ? 0.06 : 0.035).cgColor
            root.borderColor = (dark ? UIColor.white : UIColor.black).withAlphaComponent(0.22).cgColor
            root.cornerRadius = 6
        case .note:
            root.backgroundColor = (UIColor(board: it.colorHex) ?? .systemYellow).cgColor
            root.cornerRadius = 4
            write(it.text, size: 18, color: UIColor(board: "#1d1d1f") ?? .black, in: root.bounds.insetBy(dx: 10, dy: 10))
        case .text:
            write(it.text, size: it.fontSize, color: ink, in: root.bounds)
        case .shape:
            let c = UIColor(board: it.colorHex) ?? .systemBlue
            let r = root.bounds.insetBy(dx: 1, dy: 1)
            let p = it.data["shape"]?.string == "ellipse" ? CGPath(ellipseIn: r, transform: nil)
                : CGPath(roundedRect: r, cornerWidth: min(6, r.width / 2), cornerHeight: min(6, r.height / 2), transform: nil)
            line(p, c, width: 2, fill: c.withAlphaComponent(0.16))
        case .arrow:
            guard let (a, b) = it.arrow else { break }
            line(Self.arrowPath(CGPoint(x: a.x - it.x, y: a.y - it.y), CGPoint(x: b.x - it.x, y: b.y - it.y)), ink, width: 2.5, fill: nil)
        case .pen:
            line(Self.polyline(it.penPoints), UIColor(board: it.colorHex) ?? .systemPink, width: CGFloat(it.data["width"]?.double ?? 3), fill: nil)
        }
        zoomed(zoom, scale: scale)
    }

    /// Black ink turns light on a dark board, as on the desktop.
    private var ink: UIColor {
        guard let c = item.colorHex, let u = UIColor(board: c), !(dark && c == BoardPalette.ink[0].hex) else { return dark ? UIColor(white: 0.96, alpha: 1) : UIColor(white: 0.11, alpha: 1) }
        return u
    }

    /// Text is re-rasterised for the zoom it's seen at; frame titles keep a readable size.
    func zoomed(_ zoom: CGFloat, scale: CGFloat, settle: Bool = true) {
        if item.kind == .frame {
            root.borderWidth = max(1, 1 / zoom)
            let size = Self.titleSize(zoom), h = Self.titleH(zoom)
            write(item.text.isEmpty ? "Frame" : item.text, size: size, color: dark ? .lightGray : .darkGray,
                  in: CGRect(x: 0, y: -h * 0.85, width: max(item.w, size * 3), height: h * 0.85), weight: .bold, wrap: false)
        }
        guard settle else { return }
        let s = min(scale * 8, max(0.5, zoom * scale))
        for l in [text, stars] { if let l, l.contentsScale != s { l.contentsScale = s } }
        if let shape, shape.contentsScale != s { shape.contentsScale = s }
    }

    func hideText(_ hidden: Bool) { text?.isHidden = hidden }

    private func write(_ s: String, size: CGFloat, color: UIColor, in r: CGRect, weight: UIFont.Weight = .regular, wrap: Bool = true) {
        let l: CATextLayer
        if let text { l = text } else {
            l = CATextLayer()
            l.contentsScale = 2
            root.addSublayer(l)
            text = l
        }
        l.isWrapped = wrap
        l.truncationMode = wrap ? .none : .end
        l.string = NSAttributedString(string: s, attributes: [.font: Self.font(size, weight), .foregroundColor: color])
        l.frame = r
    }

    static func font(_ size: CGFloat, _ weight: UIFont.Weight = .regular) -> UIFont { .systemFont(ofSize: size, weight: weight) }

    private func drawStars() {
        guard rating > 0 else { stars?.removeFromSuperlayer(); stars = nil; return }
        let l = stars ?? CATextLayer()
        if stars == nil {
            l.contentsScale = 2
            l.shadowColor = UIColor.black.cgColor
            l.shadowOpacity = 0.7
            l.shadowRadius = 1.5
            l.shadowOffset = .zero
            root.addSublayer(l)
            stars = l
        }
        let size = max(10, min(item.w, item.h) * 0.09)
        l.string = NSAttributedString(string: String(repeating: "★", count: rating), attributes: [.font: Self.font(size), .foregroundColor: UIColor.white])
        l.frame = CGRect(x: size * 0.4, y: item.h - size * 1.6, width: item.w - size * 0.8, height: size * 1.4)
    }

    private func line(_ path: CGPath, _ color: UIColor, width: CGFloat, fill: UIColor?) {
        let l = shape ?? CAShapeLayer()
        if shape == nil {
            root.addSublayer(l)
            shape = l
        }
        l.frame = root.bounds
        l.path = path
        l.lineWidth = width
        l.lineCap = .round
        l.lineJoin = .round
        l.strokeColor = color.cgColor
        l.fillColor = fill?.cgColor
    }

    static func polyline(_ pts: [CGPoint]) -> CGPath {
        let p = CGMutablePath()
        if let f = pts.first {
            p.move(to: f)
            for q in pts.dropFirst() { p.addLine(to: q) }
        }
        return p
    }

    static func arrowPath(_ a: CGPoint, _ b: CGPoint, head: CGFloat = 14) -> CGPath {
        let p = CGMutablePath()
        p.move(to: a)
        p.addLine(to: b)
        let t = atan2(b.y - a.y, b.x - a.x)
        for s in [CGFloat(2.6), -2.6] {
            p.move(to: b)
            p.addLine(to: CGPoint(x: b.x + head * CoreGraphics.cos(t + s), y: b.y + head * CoreGraphics.sin(t + s)))
        }
        return p
    }
}
