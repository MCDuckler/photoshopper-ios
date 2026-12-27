import Foundation
import CoreGraphics

/// How an exported photo sits on its page: the page's shape, the photo whole or filling it, and
/// what shows around it. The photo's own edit stays as it is.
struct Frame: Codable, Equatable {
    enum Shape: String, Codable, CaseIterable, Identifiable {
        case original, story, tall, portrait, square, wide, screen
        var id: String { rawValue }
    }
    enum Fit: String, Codable { case whole, fill, turned }
    enum Back: String, Codable, CaseIterable { case black, white, color, blur }

    var shape = Shape.story
    var fit = Fit.whole
    var back = Back.black
    /// Of the page's short side, on every side.
    var border: Double = 0
    /// Original shape only: every pixel instead of 2048.
    var full = false

    static let mostBorder = 0.2

    /// The finished JPEG as the server makes it, nothing added.
    var plain: Bool { shape == .original && border <= 0 }

    /// Instagram's sizes; `screen` is this phone's, in pixels.
    func page(photo: CGSize, screen: CGSize) -> CGSize {
        switch shape {
        case .original:
            let b = (border * min(photo.width, photo.height)).rounded() * 2
            return CGSize(width: photo.width + b, height: photo.height + b)
        case .story: return CGSize(width: 1080, height: 1920)
        case .tall: return CGSize(width: 1080, height: 1440)
        case .portrait: return CGSize(width: 1080, height: 1350)
        case .square: return CGSize(width: 1080, height: 1080)
        case .wide: return CGSize(width: 1920, height: 1080)
        case .screen: return screen
        }
    }

    /// Where everything goes, in the page's pixels from its top left.
    struct Place: Equatable {
        let page: CGSize
        /// Inside the border; the photo is cut off at its edges.
        let hole: CGRect
        let photo: CGRect
        /// A quarter turn clockwise, so that turning the phone to the left sets it upright.
        let turned: Bool

        /// Nothing around the photo shows.
        var covers: Bool { photo.insetBy(dx: -0.5, dy: -0.5).contains(CGRect(origin: .zero, size: page)) && hole.size == page }
        /// The long edge the photo is drawn at.
        var longEdge: Int { Int(max(photo.width, photo.height).rounded(.up)) }
    }

    /// Lying across the page: turning it would show it larger.
    func lies(across photo: CGSize, screen: CGSize) -> Bool {
        let p = page(photo: photo, screen: screen)
        return shape != .original && (p.width - p.height) * (photo.width - photo.height) < 0
    }

    /// `at`: which part of a photo that is cut off shows, or where in the free room it lies
    /// (0 = left or top, 0.5 = middle, 1 = right or bottom).
    func place(photo: CGSize, at: CGPoint = CGPoint(x: 0.5, y: 0.5), screen: CGSize) -> Place {
        let page = page(photo: photo, screen: screen)
        let b = shape == .original ? (page.width - photo.width) / 2 : (border * min(page.width, page.height)).rounded()
        let hole = CGRect(x: b, y: b, width: page.width - 2 * b, height: page.height - 2 * b)
        let turned = fit == .turned && lies(across: photo, screen: screen)
        let own = turned ? CGSize(width: photo.height, height: photo.width) : photo
        guard shape != .original, own.width > 0, own.height > 0 else { return Place(page: page, hole: hole, photo: hole, turned: false) }
        let across = hole.width / own.width, down = hole.height / own.height
        let k = fit == .fill ? max(across, down) : min(across, down)
        let size = CGSize(width: own.width * k, height: own.height * k)
        let o = CGPoint(x: hole.minX + (hole.width - size.width) * at.x, y: hole.minY + (hole.height - size.height) * at.y)
        return Place(page: page, hole: hole, photo: CGRect(origin: o, size: size), turned: turned)
    }

    /// `at` after dragging the photo by `by` page pixels. It catches in the middle.
    static func drag(_ at: CGPoint, by: CGSize, in p: Place) -> CGPoint {
        func one(_ v: CGFloat, _ d: CGFloat, _ room: CGFloat) -> CGFloat {
            guard abs(room) > 1 else { return 0.5 }
            let to = min(1, max(0, v + d / room))
            return abs(to - 0.5) * abs(room) < p.page.width * 0.012 ? 0.5 : to
        }
        return CGPoint(x: one(at.x, by.width, p.hole.width - p.photo.width), y: one(at.y, by.height, p.hole.height - p.photo.height))
    }
}
