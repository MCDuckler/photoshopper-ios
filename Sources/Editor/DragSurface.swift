import SwiftUI
import UIKit

/// Drag layer for dials and pads that live inside a scrolling panel. A SwiftUI DragGesture
/// there either blocks the scroll or changes the value while you scroll; this one decides by
/// direction: a horizontal dial leaves vertical swipes to the scroll view, a pad takes all.
struct DragSurface: UIViewRepresentable {
    var horizontalOnly = false
    /// Finger position, and how far it moved since the drag began.
    let onDrag: (CGPoint, CGFloat) -> Void
    let onEnd: () -> Void
    var onTap: ((CGPoint) -> Void)?
    let onDoubleTap: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .clear
        v.isAccessibilityElement = false
        let c = context.coordinator
        let pan = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.pan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = c
        v.addGestureRecognizer(pan)
        let double = UITapGestureRecognizer(target: c, action: #selector(Coordinator.doubleTap(_:)))
        double.numberOfTapsRequired = 2
        v.addGestureRecognizer(double)
        if onTap != nil {
            let tap = UITapGestureRecognizer(target: c, action: #selector(Coordinator.tap(_:)))
            tap.require(toFail: double)
            v.addGestureRecognizer(tap)
        }
        return v
    }

    func updateUIView(_ v: UIView, context: Context) { context.coordinator.parent = self }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: DragSurface
        init(_ p: DragSurface) { parent = p }

        @objc func pan(_ g: UIPanGestureRecognizer) {
            switch g.state {
            case .began:
                g.setTranslation(.zero, in: g.view)     // no jump by the recognition distance
                parent.onDrag(g.location(in: g.view), 0)
            case .changed:
                parent.onDrag(g.location(in: g.view), g.translation(in: g.view).x)
            case .ended, .cancelled:
                parent.onEnd()
            default: break
            }
        }

        @objc func tap(_ g: UITapGestureRecognizer) { parent.onTap?(g.location(in: g.view)) }
        @objc func doubleTap(_ g: UITapGestureRecognizer) { parent.onDoubleTap() }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard parent.horizontalOnly, let p = g as? UIPanGestureRecognizer else { return true }
            let v = p.velocity(in: p.view)
            return abs(v.x) > abs(v.y)
        }

        /// The enclosing scroll view waits for this drag to be ruled out.
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer && other.view is UIScrollView
        }
    }
}
