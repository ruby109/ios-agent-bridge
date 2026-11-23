#if DEBUG
import UIKit

struct ActionError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

@MainActor
enum ActionExecutor {
    static func perform(_ action: String, on target: NSObject, value: Any?) throws {
        switch (action, target) {
        case ("setText", let tf as UITextField): try setText(tf, string(value))
        case ("setText", let tv as UITextView): tv.text = string(value); tv.delegate?.textViewDidChange?(tv)
            NotificationCenter.default.post(name: UITextView.textDidChangeNotification, object: tv)
        case ("clear", let tf as UITextField): try setText(tf, "")
        case ("clear", let tv as UITextView): tv.text = ""; tv.delegate?.textViewDidChange?(tv)

        case ("toggle", let sw as UISwitch):
            sw.setOn(!sw.isOn, animated: false)
            sw.sendActions(for: .valueChanged)
        case ("toggle", _), ("tap", _), ("activate", _):
            try tap(target)

        case ("setValue", let sl as UISlider):
            guard let v = Double(string(value)) else { throw ActionError("setValue needs a numeric value") }
            sl.setValue(Float(v), animated: false)
            sl.sendActions(for: .valueChanged)
        case ("select", let seg as UISegmentedControl):
            let s = string(value)
            let idx = Int(s) ?? (0..<seg.numberOfSegments).first { seg.titleForSegment(at: $0) == s }
            guard let idx, idx >= 0, idx < seg.numberOfSegments else { throw ActionError("no segment '\(s)'") }
            seg.selectedSegmentIndex = idx
            seg.sendActions(for: .valueChanged)
        case ("increment", _): target.accessibilityIncrement()
        case ("decrement", _): target.accessibilityDecrement()

        case ("scrollDown", let sv as UIScrollView): scroll(sv, by: 0.8)
        case ("scrollUp", let sv as UIScrollView): scroll(sv, by: -0.8)

        default:
            throw ActionError("action '\(action)' not supported on \(type(of: target))")
        }
    }

    private static func string(_ v: Any?) -> String {
        switch v {
        case nil, is NSNull: return ""
        case let s as String: return s
        default: return "\(v!)"
        }
    }

    private static func tap(_ target: NSObject) throws {
        switch target {
        case let sw as UISwitch:
            sw.setOn(!sw.isOn, animated: false); sw.sendActions(for: .valueChanged)
        case let tf as UITextField:
            tf.becomeFirstResponder()
        case let cell as UITableViewCell:
            guard let table = enclosing(UITableView.self, of: cell), let ip = table.indexPath(for: cell) else {
                throw ActionError("cell not in a table")
            }
            if table.delegate?.tableView?(table, willSelectRowAt: ip) == nil,
               table.delegate?.responds(to: #selector(UITableViewDelegate.tableView(_:willSelectRowAt:))) == true { return }
            table.selectRow(at: ip, animated: false, scrollPosition: .none)
            table.delegate?.tableView?(table, didSelectRowAt: ip)
        case let cell as UICollectionViewCell:
            guard let cv = enclosing(UICollectionView.self, of: cell), let ip = cv.indexPath(for: cell) else {
                throw ActionError("cell not in a collection view")
            }
            if !cell.accessibilityActivate() {
                cv.selectItem(at: ip, animated: false, scrollPosition: [])
                cv.delegate?.collectionView?(cv, didSelectItemAt: ip)
            }
        case let ctl as UIControl:
            guard ctl.isEnabled else { throw ActionError("control is disabled") }
            let events = ctl.allControlEvents
            if events.contains(.touchUpInside) {
                ctl.sendActions(for: .touchUpInside)
            } else if events.contains(.primaryActionTriggered) {
                ctl.sendActions(for: .primaryActionTriggered)
            } else if !ctl.accessibilityActivate() {
                // e.g. navigation bar buttons whose handlers are wired internally
                ctl.sendActions(for: .touchUpInside)
            }
        default:
            if target.accessibilityActivate() { return }
            // The system back button's AX proxy refuses activation; pop the visible nav stack instead.
            if NSStringFromClass(type(of: target)).contains("BackButton"),
               let nav = ViewTreeInspector.topViewController()?.navigationController, nav.viewControllers.count > 1 {
                nav.popViewController(animated: true)
                return
            }
            throw ActionError("element did not accept activation")
        }
    }

    private static func setText(_ tf: UITextField, _ text: String) throws {
        guard tf.isEnabled else { throw ActionError("text field is disabled") }
        tf.becomeFirstResponder()
        // Going through UITextInput keeps delegates, SwiftUI bindings and editingChanged in sync.
        if let range = tf.textRange(from: tf.beginningOfDocument, to: tf.endOfDocument) {
            tf.replace(range, withText: text)
        }
        if tf.text != text {
            tf.text = text
            tf.sendActions(for: .editingChanged)
            NotificationCenter.default.post(name: UITextField.textDidChangeNotification, object: tf)
        }
    }

    private static func scroll(_ sv: UIScrollView, by fraction: CGFloat) {
        let vertical = sv.contentSize.height > sv.bounds.height
        var off = sv.contentOffset
        let inset = sv.adjustedContentInset
        if vertical {
            off.y += sv.bounds.height * fraction
            off.y = max(-inset.top, min(off.y, sv.contentSize.height - sv.bounds.height + inset.bottom))
        } else {
            off.x += sv.bounds.width * fraction
            off.x = max(-inset.left, min(off.x, sv.contentSize.width - sv.bounds.width + inset.right))
        }
        sv.setContentOffset(off, animated: false)
    }

    private static func enclosing<T: UIView>(_ type: T.Type, of view: UIView) -> T? {
        var v = view.superview
        while let cur = v { if let t = cur as? T { return t }; v = cur.superview }
        return nil
    }

    /// Wait for the run loop + transitions to settle before re-snapshotting.
    static func settle() async {
        try? await Task.sleep(nanoseconds: 150_000_000)
        for _ in 0..<12 {
            guard isTransitioning() else { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private static func isTransitioning() -> Bool {
        var vc = ViewTreeInspector.keyWindow()?.rootViewController
        while let cur = vc {
            if cur.transitionCoordinator != nil || cur.isBeingPresented || cur.isBeingDismissed { return true }
            if let nav = cur as? UINavigationController, nav.transitionCoordinator != nil { return true }
            vc = cur.presentedViewController
                ?? (cur as? UINavigationController)?.topViewController
                ?? (cur as? UITabBarController)?.selectedViewController
        }
        return false
    }
}
#endif
