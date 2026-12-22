#if DEBUG
import UIKit

struct ActionError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

@MainActor
enum ActionExecutor {
    static func perform(_ action: String, on target: NSObject, value: Any?) async throws {
        if let el = target as? WebElement {
            try await WebContent.perform(action, on: el, value: string(value))
            return
        }
        if try performCustom(action, on: target, value: value) { return }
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
        case ("select", let picker as UIPickerView):
            let s = string(value)
            let items = ViewTreeInspector.pickerItems(picker)
            let idx = Int(s) ?? items.firstIndex(of: s) ?? items.firstIndex { $0.localizedCaseInsensitiveContains(s) }
            guard let idx, idx >= 0, idx < picker.numberOfRows(inComponent: 0) else {
                throw ActionError("no row '\(s)'; items: \(items.joined(separator: ", "))")
            }
            picker.selectRow(idx, inComponent: 0, animated: false)
            picker.delegate?.pickerView?(picker, didSelectRow: idx, inComponent: 0)
        case ("scrollTo", let sv as UIScrollView):
            try scrollTo(sv, string(value))
        case ("increment", _): target.accessibilityIncrement()
        case ("decrement", _): target.accessibilityDecrement()

        case ("scrollDown", let sv as UIScrollView): scroll(sv, by: 0.8)
        case ("scrollUp", let sv as UIScrollView): scroll(sv, by: -0.8)

        default:
            throw ActionError("action '\(action)' not supported on \(type(of: target))")
        }
    }

    /// Accessibility custom actions (swipe actions, SwiftUI .accessibilityAction / .agentAction) and
    /// AgentActionable views. Built-in action names win, so a custom "tap" can't shadow the real one.
    private static let builtIns: Set<String> = ["setText", "clear", "toggle", "tap", "activate", "setValue", "select",
                                                "increment", "decrement", "scrollDown", "scrollUp", "scrollTo"]

    private static func performCustom(_ action: String, on target: NSObject, value: Any?) throws -> Bool {
        guard !builtIns.contains(action) else { return false }
        if let actionable = target as? AgentActionable, actionable.agentActionNames.contains(action) {
            try actionable.agentPerform(action, value: value)
            return true
        }
        if let cell = target as? UITableViewCell,
           let swipe = ViewTreeInspector.swipeActions(for: cell).first(where: { $0.title == action }) {
            swipe.handler(swipe, cell) { _ in }
            return true
        }
        guard let custom = (target.accessibilityCustomActions ?? []).first(where: {
            $0.name.compare(action, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }) else { return false }
        AgentActionContext.value = value.flatMap { $0 is NSNull ? nil : "\($0)" }
        defer { AgentActionContext.value = nil }
        let ok: Bool
        if let handler = custom.actionHandler {
            ok = handler(custom)
        } else if let t = custom.target as? NSObject {
            let sel = custom.selector
            ok = (t.perform(sel, with: custom)?.takeUnretainedValue() as? NSNumber)?.boolValue ?? true
        } else {
            ok = false
        }
        if !ok { throw ActionError("custom action '\(custom.name)' reported failure") }
        return true
    }

    static func scrollToEdge(_ sv: UIScrollView, top: Bool) {
        let inset = sv.adjustedContentInset
        let y = top ? -inset.top : max(-inset.top, sv.contentSize.height - sv.bounds.height + inset.bottom)
        sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: y), animated: false)
    }

    /// Scroll down by most of a page. Returns false when already at the end.
    static func page(_ sv: UIScrollView) -> Bool {
        let before = sv.contentOffset
        scroll(sv, by: 0.7)
        return sv.contentOffset != before
    }

    /// Scroll so an element sits in the middle of the scroll view's visible area.
    static func reveal(_ obj: NSObject, in sv: UIScrollView) {
        let frame = (obj as? UIView).map { $0.convert($0.bounds, to: nil) } ?? obj.accessibilityFrame
        let svFrame = sv.convert(sv.bounds, to: nil)
        let inset = sv.adjustedContentInset
        let visibleMid = svFrame.minY + inset.top + (svFrame.height - inset.top - inset.bottom) / 2
        var y = sv.contentOffset.y + (frame.midY - visibleMid)
        y = max(-inset.top, min(y, sv.contentSize.height - sv.bounds.height + inset.bottom))
        sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: y), animated: false)
    }

    /// Scroll a table/collection so the item at a (flattened) index is visible.
    private static func scrollTo(_ sv: UIScrollView, _ value: String) throws {
        guard let index = Int(value), index >= 0 else { throw ActionError("scrollTo needs an item index (0-based) or a label") }
        func indexPath(sections: Int, count: (Int) -> Int) -> IndexPath? {
            var remaining = index
            for s in 0..<sections {
                let n = count(s)
                if remaining < n { return IndexPath(item: remaining, section: s) }
                remaining -= n
            }
            return nil
        }
        if let t = sv as? UITableView {
            guard let ip = indexPath(sections: t.numberOfSections, count: t.numberOfRows) else {
                throw ActionError("index \(index) out of range") }
            t.scrollToRow(at: IndexPath(row: ip.item, section: ip.section), at: .middle, animated: false)
        } else if let c = sv as? UICollectionView {
            guard let ip = indexPath(sections: c.numberOfSections, count: c.numberOfItems) else {
                throw ActionError("index \(index) out of range") }
            c.scrollToItem(at: ip, at: .centeredVertically, animated: false)
        } else {
            throw ActionError("scrollTo only works on lists")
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
            // So do UIAlertController's buttons. The private method dismisses the alert and runs the action's handler, like a touch.
            let dismiss = NSSelectorFromString("_dismissWithAction:")
            if let alert = ViewTreeInspector.topViewController() as? UIAlertController, alert.responds(to: dismiss),
               let action = alert.actions.first(where: { $0.isEnabled && $0.title == target.accessibilityLabel }) {
                alert.perform(dismiss, with: action)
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
