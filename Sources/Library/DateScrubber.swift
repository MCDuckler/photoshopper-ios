import UIKit

/// The handle on the grid's right edge: drag it through years of photos. It comes with scrolling
/// and goes a moment later; only the handle itself takes touches.
final class DateScrubber: UIView {
    /// 0 at the top of the list, 1 at its end.
    var moved: (CGFloat) -> Void = { _ in }
    var ended: () -> Void = {}
    private(set) var dragging = false

    private let handle = UIView()
    private let bubble = UILabel()
    private var marks: [UILabel] = []
    private var years: [(year: String, y: CGFloat)] = []
    private var at: CGFloat = 0
    private var grab: CGFloat = 0
    private var hiding: Task<Void, Never>?
    private var title = ""

    static let size = CGSize(width: 26, height: 52)
    /// The walkthrough is slower than a finger and asks for longer.
    private static let stay: UInt64 = UserDefaults.standard.bool(forKey: "slowHands") ? 15_000_000_000 : 1_600_000_000
    private static let red = UIColor(red: 0xE4 / 255, green: 0, blue: 0x2B / 255, alpha: 1)

    override init(frame: CGRect) {
        super.init(frame: frame)
        handle.backgroundColor = Self.red
        handle.layer.cornerRadius = 10
        handle.layer.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        for i in 0..<3 {
            let line = UIView(frame: CGRect(x: 8, y: 20 + CGFloat(i) * 5, width: 10, height: 1.5))
            line.backgroundColor = .white
            handle.addSubview(line)
        }
        bubble.font = UIFont(name: "HelveticaNeue-Bold", size: 14) ?? .boldSystemFont(ofSize: 14)
        bubble.textColor = .systemBackground
        bubble.backgroundColor = .label
        bubble.textAlignment = .center
        bubble.layer.cornerRadius = 17
        bubble.clipsToBounds = true
        bubble.alpha = 0
        addSubview(bubble)
        addSubview(handle)
        // no waiting: the finger is on the handle, so it's meant
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 0
        handle.addGestureRecognizer(press)
        alpha = 0
        isAccessibilityElement = true
        accessibilityLabel = "Date"
        accessibilityTraits = .adjustable
        accessibilityIdentifier = "scrubber"
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Track the handle's middle can move on.
    var track: CGFloat { max(1, bounds.height - Self.size.height) }

    func show(years: [(year: String, y: CGFloat)]) {
        self.years = years
        while marks.count < years.count {
            let l = UILabel()
            l.font = UIFont(name: "HelveticaNeue-Bold", size: 11) ?? .boldSystemFont(ofSize: 11)
            l.textAlignment = .center
            l.textColor = .label
            l.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.9)
            l.layer.cornerRadius = 8
            l.clipsToBounds = true
            insertSubview(l, at: 0)
            marks.append(l)
        }
        for (i, l) in marks.enumerated() {
            l.isHidden = i >= years.count
            if i < years.count { l.text = years[i].year }
        }
        setNeedsLayout()
    }

    /// The list stands at `fraction`, in the month `title`.
    func follow(_ fraction: CGFloat, title: String) {
        at = min(1, max(0, fraction))
        if title != self.title {
            self.title = title
            bubble.text = title
            accessibilityValue = title
        }
        setNeedsLayout()
    }

    /// Visible while the list moves, and a moment after.
    func wake() {
        if alpha < 1 { UIView.animate(withDuration: 0.15) { self.alpha = 1 } }
        hiding?.cancel()
        guard !dragging else { return }
        hiding = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.stay)
            guard !Task.isCancelled else { return }
            UIView.animate(withDuration: 0.3) { self?.alpha = 0 }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let mid = Self.size.height / 2
        handle.frame = CGRect(x: bounds.width - Self.size.width, y: at * track, width: Self.size.width, height: Self.size.height)
        for (i, y) in years.enumerated() where i < marks.count {
            marks[i].frame = CGRect(x: bounds.width - 46, y: y.y + mid - 8, width: 36, height: 16)
            // the handle and its bubble cover what they pass
            marks[i].alpha = abs(y.y - at * track) < 28 ? 0 : 1
        }
        let w = bubble.intrinsicContentSize.width + 30
        bubble.frame = CGRect(x: handle.frame.minX - w - 8, y: handle.frame.midY - 17, width: w, height: 34)
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        alpha > 0.1 && handle.frame.insetBy(dx: -14, dy: -8).contains(point)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        self.point(inside: point, with: event) ? handle : nil
    }

    @objc private func pressed(_ g: UILongPressGestureRecognizer) {
        let y = g.location(in: self).y
        switch g.state {
        case .began:
            dragging = true
            grab = y - at * track
            hiding?.cancel()
            UISelectionFeedbackGenerator().selectionChanged()
            UIView.animate(withDuration: 0.15) { self.bubble.alpha = 1 }
        case .changed:
            let was = title
            moved(min(1, max(0, (y - grab) / track)))
            if title != was { UISelectionFeedbackGenerator().selectionChanged() }
        case .ended, .cancelled, .failed:
            dragging = false
            UIView.animate(withDuration: 0.2) { self.bubble.alpha = 0 }
            ended()
            wake()
        default: break
        }
    }

    // VoiceOver: a tenth of the way per swipe
    override func accessibilityIncrement() { moved(min(1, at + 0.1)); ended() }
    override func accessibilityDecrement() { moved(max(0, at - 0.1)); ended() }
}
