#if canImport(UIKit)
import UIKit

/// Handles around a selected object, like Canva's: the four corners resize (pictures keep their
/// proportions; Shift on a hardware keyboard frees them) and the four pills on the sides stretch
/// the object in one direction only, so a picture can be distorted as much as wanted.
@MainActor final class SelectionHandles: UIView {
    enum Edge: Int { case top = 4, right, bottom, left }
    /// A corner was dragged by (dx, dy): left/top say which corner; the last value, whether it ended.
    var onResize: ((CGFloat, CGFloat, Bool, Bool, Bool) -> Void)?
    /// A side was dragged by (dx, dy).
    var onStretch: ((CGFloat, CGFloat, Edge, Bool) -> Void)?
    /// Shift was held during the last corner drag: the proportions are free.
    private(set) var freeAspect = false
    private var handles: [UIView] = []
    /// Crop mode: same corners, different look and meaning (trim instead of scale); no side pills.
    var cropping = false {
        didSet {
            layer.borderColor = (cropping ? UIColor.label : UIColor.systemBlue).cgColor
            layer.borderWidth = cropping ? 2 : 1
            for handle in handles {
                handle.backgroundColor = cropping ? .label : .systemBlue
                if handle.tag < 4 {
                    handle.layer.cornerRadius = cropping ? 3 : 7
                    handle.accessibilityLabel = "\(cropping ? "Recortar" : "Redimensionar") canto \(handle.tag + 1)"
                    handle.accessibilityIdentifier = "\(cropping ? "crop" : "resize")-handle-\(handle.tag)"
                } else {
                    handle.isHidden = cropping
                }
            }
        }
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.borderColor = UIColor.systemBlue.cgColor; layer.borderWidth = 1
        let sides = ["em cima", "à direita", "embaixo", "à esquerda"]
        for i in 0..<8 {
            let handle = UIView(); handle.tag = i; handle.backgroundColor = .systemBlue
            handle.layer.cornerRadius = i < 4 ? 7 : 4; handle.layer.borderColor = UIColor.white.cgColor; handle.layer.borderWidth = 2
            handle.layer.shadowColor = UIColor.black.cgColor; handle.layer.shadowOpacity = 0.18; handle.layer.shadowRadius = 2; handle.layer.shadowOffset = CGSize(width: 0, height: 1)
            handle.accessibilityLabel = i < 4 ? "Redimensionar canto \(i + 1)" : "Esticar \(sides[i - 4])"
            handle.isAccessibilityElement = true
            handle.accessibilityIdentifier = i < 4 ? "resize-handle-\(i)" : "stretch-handle-\(i - 4)"
            handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(drag(_:))))
            addSubview(handle); handles.append(handle)
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        for handle in handles {
            let i = handle.tag
            switch i {
            case 0..<4:
                handle.frame = CGRect(x: (i % 2 == 0 ? 0 : bounds.width) - 14, y: (i < 2 ? 0 : bounds.height) - 14, width: 28, height: 28)
            case Edge.top.rawValue, Edge.bottom.rawValue:
                // Pills along the edge; hidden on objects too small to hold them beside the corners.
                handle.frame = CGRect(x: bounds.midX - 12, y: (i == Edge.top.rawValue ? 0 : bounds.height) - 4, width: 24, height: 8)
                handle.isHidden = cropping || bounds.width < 64
            default:
                handle.frame = CGRect(x: (i == Edge.left.rawValue ? 0 : bounds.width) - 4, y: bounds.midY - 12, width: 8, height: 24)
                handle.isHidden = cropping || bounds.height < 64
            }
        }
    }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // Corners first (they win where a corner and a pill are close), then the pills, whose
        // touch area is wider than they look.
        for handle in handles where handle.tag < 4 && handle.frame.insetBy(dx: -8, dy: -8).contains(point) { return handle }
        for handle in handles where handle.tag >= 4 && !handle.isHidden && handle.frame.insetBy(dx: -12, dy: -12).contains(point) { return handle }
        return nil
    }
    @objc private func drag(_ gesture: UIPanGestureRecognizer) {
        guard let handle = gesture.view else { return }
        let d = gesture.translation(in: self)
        if handle.tag >= 4, let edge = Edge(rawValue: handle.tag) {
            if gesture.state == .changed || gesture.state == .ended { onStretch?(d.x, d.y, edge, gesture.state == .ended) }
            if gesture.state == .cancelled { onStretch?(0, 0, edge, true) }
            return
        }
        freeAspect = gesture.modifierFlags.contains(.shift)
        if gesture.state == .changed || gesture.state == .ended { onResize?(d.x, d.y, handle.tag % 2 == 0, handle.tag < 2, gesture.state == .ended) }
        if gesture.state == .cancelled { onResize?(0, 0, false, false, true) }
    }
}
#endif
