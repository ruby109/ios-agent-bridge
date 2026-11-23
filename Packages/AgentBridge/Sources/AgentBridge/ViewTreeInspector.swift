#if DEBUG
import UIKit

/// Walks the visible window hierarchy and produces a flat list of semantic nodes.
/// Every node id maps back to a live object (UIView or accessibility element) for /act.
@MainActor
final class ViewTreeInspector {
    /// id -> UIView, weak so we never keep dismissed screens alive.
    private(set) var viewTable = NSMapTable<NSString, UIView>.strongToWeakObjects()
    /// id -> SwiftUI / custom accessibility element. These proxies are often only
    /// retained by the AX system, so we hold them strongly until the next snapshot.
    private(set) var axTable: [String: NSObject] = [:]

    private var counters: [String: Int] = [:]
    private var visited = Set<ObjectIdentifier>()
    private var nodes: [[String: Any]] = []
    private var screenBounds: CGRect = .zero
    /// >0 while walking inside a cell whose texts were already folded into the cell label.
    private var suppressLabels = 0

    func object(for id: String) -> NSObject? { viewTable.object(forKey: id as NSString) ?? axTable[id] }

    /// Frames of nodes that came from the accessibility tree; used to drop the UIKit
    /// platform views SwiftUI renders underneath (e.g. the UISwitch behind a Toggle).
    private var axFrames: [(type: String, frame: CGRect)] = []
    private var debug = false
    private var leaves = Set<ObjectIdentifier>()

    func snapshot(debug: Bool = false) -> [String: Any] {
        self.debug = debug
        axFrames = []
        leaves = []
        viewTable = .strongToWeakObjects()
        axTable = [:]
        counters = [:]
        visited = []
        nodes = []

        let windows = Self.visibleWindows()
        screenBounds = windows.first?.screen.bounds ?? UIScreen.main.bounds
        for window in windows {
            // When something is presented modally, the content underneath is not reachable by the user.
            if let modal = Self.topmostPresented(in: window) {
                walk(view: modal.presentationController?.containerView ?? modal.view)
            } else {
                walk(view: window)
            }
        }

        // Reading order (top-to-bottom, left-to-right); assign generated ids in that order.
        func origin(_ n: [String: Any]) -> CGPoint { (n[Self.frameKey] as? NSValue)?.cgRectValue.origin ?? .zero }
        let ordered = nodes.enumerated().sorted { a, b in
            let pa = origin(a.element), pb = origin(b.element)
            if abs(pa.y - pb.y) > 4 { return pa.y < pb.y }
            if pa.x != pb.x { return pa.x < pb.x }
            return a.offset < b.offset
        }.map { $0.element }
        nodes = renumber(ordered)

        var result: [String: Any] = ["screen": Self.screenName(), "nodes": nodes]
        let exposed = AgentBridge.shared.exposedSnapshots()
        if !exposed.isEmpty { result["exposed"] = exposed }
        return result
    }

    // MARK: - Windows / screen name

    static func visibleWindows() -> [UIWindow] {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return (scene?.windows ?? [])
            .filter { !$0.isHidden && $0.alpha > 0.01 && !NSStringFromClass(type(of: $0)).contains("Keyboard") }
            .sorted { $0.windowLevel.rawValue < $1.windowLevel.rawValue }
    }

    static func keyWindow() -> UIWindow? {
        let windows = visibleWindows()
        return windows.first { $0.isKeyWindow } ?? windows.last
    }

    static func topViewController() -> UIViewController? { topViewController(keyWindow()?.rootViewController) }

    static func topViewController(_ root: UIViewController?) -> UIViewController? {
        guard let root else { return nil }
        if let presented = root.presentedViewController, !presented.isBeingDismissed { return topViewController(presented) }
        if let nav = root as? UINavigationController { return topViewController(nav.visibleViewController ?? nav) }
        if let tab = root as? UITabBarController, let sel = tab.selectedViewController { return topViewController(sel) }
        return root
    }

    static func topmostPresented(in window: UIWindow) -> UIViewController? {
        var top: UIViewController?
        var cur = window.rootViewController?.presentedViewController
        while let vc = cur, !vc.isBeingDismissed { top = vc; cur = vc.presentedViewController }
        return top
    }

    static func screenName() -> String {
        guard let vc = topViewController() else { return "unknown" }
        if let title = vc.title ?? vc.navigationItem.title, !title.isEmpty {
            return "\(Self.cleanClassName(vc)) (\(title))"
        }
        return cleanClassName(vc)
    }

    private static func cleanClassName(_ obj: AnyObject) -> String {
        let name = String(describing: type(of: obj))
        // UIHostingController<ModifiedContent<...>> -> UIHostingController<Root>
        if let lt = name.firstIndex(of: "<") {
            let inner = name[name.index(after: lt)...].prefix { $0 != "<" && $0 != "," && $0 != ">" }
            return "\(name[..<lt])<\(inner)>"
        }
        return name
    }

    // MARK: - UIView walk

    private func walk(view: UIView) {
        guard !view.isHidden, view.alpha > 0.01 else { return }
        guard visited.insert(ObjectIdentifier(view)).inserted else { return }
        if view.window != nil, !view.bounds.isEmpty || view is UIWindow {
            let frame = view.convert(view.bounds, to: nil)
            if !frame.intersects(screenBounds) { return }
        }

        if emitKnownView(view) { leaves.insert(ObjectIdentifier(view)); return }   // leaf: don't descend

        // SwiftUI hosting views & custom containers expose semantics only via accessibility.
        if view.isAccessibilityElement, Self.isMeaningful(view) {
            emitAX(view)          // VoiceOver treats it as one element; so do we
            leaves.insert(ObjectIdentifier(view))
            return
        }
        // UIKit tables/collections mirror every cell as an AX proxy; the cells themselves are walked below.
        let mirrorsCells = view is UITableView
            || (view is UICollectionView && !NSStringFromClass(type(of: view)).contains("SwiftUI"))
        if !mirrorsCells, Self.isAccessibilityContainer(view) {
            // Only synthetic elements (SwiftUI nodes, bar-button proxies) need the AX path;
            // real subviews are reached below with UIKit-specific handling.
            for el in Self.accessibilityChildren(of: view) where !(el is UIView) { walk(element: el) }
        }
        for sub in view.subviews { walk(view: sub) }
    }

    /// Returns true when the view was emitted as a leaf node.
    private func emitKnownView(_ view: UIView) -> Bool {
        switch view {
        case let tf as UITextField:
            emit(view, type: "textField",
                 label: tf.accessibilityLabel ?? tf.placeholder ?? "",
                 value: tf.isSecureTextEntry && !(tf.text ?? "").isEmpty ? "[redacted]" : (tf.text ?? ""),
                 enabled: tf.isEnabled, actions: ["setText", "clear", "tap"])
            return true
        case let tv as UITextView where tv.isEditable:
            emit(view, type: "textView", label: tv.accessibilityLabel ?? "",
                 value: tv.isSecureTextEntry ? "[redacted]" : tv.text,
                 enabled: true, actions: ["setText", "clear"])
            return true
        case let sw as UISwitch:
            emit(view, type: "switch", label: sw.accessibilityLabel ?? Self.siblingLabel(of: sw) ?? "",
                 value: sw.isOn ? "on" : "off", enabled: sw.isEnabled, actions: ["toggle"])
            return true
        case let sl as UISlider:
            emit(view, type: "slider", label: sl.accessibilityLabel ?? "", value: String(format: "%g", sl.value),
                 enabled: sl.isEnabled, actions: ["setValue"])
            return true
        case let seg as UISegmentedControl:
            let titles = (0..<seg.numberOfSegments).map { seg.titleForSegment(at: $0) ?? "\($0)" }
            emit(view, type: "segmented", label: titles.joined(separator: "|"),
                 value: seg.selectedSegmentIndex >= 0 ? titles[seg.selectedSegmentIndex] : nil,
                 enabled: seg.isEnabled, actions: ["select"])
            return true
        case let btn as UIButton:
            emit(view, type: "button", label: Self.label(for: btn), value: nil,
                 enabled: btn.isEnabled, actions: ["tap"])
            return true
        case let ctl as UIControl where NSStringFromClass(type(of: ctl)).contains("TitleControl"):
            let title = Self.label(for: ctl)
            if !title.isEmpty { emit(view, type: "header", label: title, value: nil, enabled: nil, actions: []) }
            return true
        case let ctl as UIControl:
            // Bar button items, steppers, custom controls...
            let label = Self.label(for: ctl)
            if label.isEmpty && ctl.subviews.isEmpty { return true }
            emit(view, type: "button", label: label, value: nil, enabled: ctl.isEnabled, actions: ["tap"])
            return true
        case let label as UILabel:
            if suppressLabels > 0 { return true }
            if let text = label.text, !text.isEmpty { emit(view, type: "text", label: text, value: nil, enabled: nil, actions: []) }
            return true
        case let cell as UITableViewCell:
            if let table = Self.enclosingTable(of: cell), table.indexPath(for: cell) == nil { return true } // recycled/stale
            emitCell(cell, text: Self.texts(in: cell.contentView))
            suppressLabels += 1
            cell.contentView.subviews.forEach { walk(view: $0) }
            if let acc = cell.accessoryView { walk(view: acc) }
            suppressLabels -= 1
            return true
        case let cell as UICollectionViewCell:
            // SwiftUI List rows are collection view cells; their semantics come from the AX path.
            if NSStringFromClass(type(of: cell)).contains("SwiftUI") || Self.texts(in: cell.contentView).isEmpty { return false }
            emitCell(cell, text: Self.texts(in: cell.contentView))
            suppressLabels += 1
            cell.contentView.subviews.forEach { walk(view: $0) }
            suppressLabels -= 1
            return true
        case let scroll as UIScrollView where !(scroll is UITextView):
            let canScroll = scroll.contentSize.height > scroll.bounds.height + 1 || scroll.contentSize.width > scroll.bounds.width + 1
            if canScroll && scroll.isScrollEnabled {
                emit(view, type: "scroll", label: scroll.accessibilityLabel ?? "", value: nil, enabled: nil,
                     actions: ["scrollDown", "scrollUp"], prefix: "scroll")
            }
            return false // keep walking content
        default:
            return false
        }
    }

    private func emitCell(_ cell: UIView, text: [String]) {
        let label = cell.accessibilityLabel ?? text.joined(separator: " · ")
        emit(cell, type: "cell", label: label, value: cell.accessibilityValue, enabled: nil, actions: ["tap"])
    }

    // MARK: - Accessibility element walk (SwiftUI)

    private func walk(element: NSObject) {
        if let view = element as? UIView {
            // Reached via an accessibility container, so the parent chain was not checked.
            var cur = view.superview
            while let c = cur {
                if c.isHidden || c.alpha < 0.01 || c is UIControl || leaves.contains(ObjectIdentifier(c)) { return }
                cur = c.superview
            }
            walk(view: view)
            return
        }
        guard !element.accessibilityElementsHidden else { return }
        if element.isAccessibilityElement {
            let frame = element.accessibilityFrame
            if frame.isEmpty || !frame.intersects(screenBounds) { return }
            emitAX(element)
            return
        }
        for child in Self.accessibilityChildren(of: element) { walk(element: child) }
    }

    private func emitAX(_ el: NSObject) {
        let traits = el.accessibilityTraits
        let label = el.accessibilityLabel ?? ""
        let value = el.accessibilityValue
        let enabled = !traits.contains(.notEnabled)
        let type: String
        var actions: [String] = []
        if traits.contains(Self.toggleTrait) {
            type = "switch"; actions = ["toggle"]
        } else if traits.contains(.adjustable) {
            type = "slider"; actions = ["increment", "decrement"]
        } else if traits.contains(.button) || traits.contains(.link) {
            type = traits.contains(.link) ? "link" : "button"; actions = ["tap"]
        } else if traits.contains(.searchField) {
            type = "textField"; actions = ["tap"]
        } else if traits.contains(.header) {
            type = "header"
        } else if traits.contains(.image) {
            type = "image"
        } else {
            type = "text"
        }
        if label.isEmpty && (value ?? "").isEmpty && actions.isEmpty { return }
        if actions.isEmpty && suppressLabels > 0 { return }   // already folded into the cell label
        let shownValue: String? = type == "switch" ? (value == "1" ? "on" : value == "0" ? "off" : value) : value
        emit(el, type: type, label: label, value: shownValue, enabled: actions.isEmpty ? nil : enabled, actions: actions)
    }

    // MARK: - Node emission

    private func emit(_ obj: NSObject, type: String, label: String, value: String?, enabled: Bool?,
                      actions: [String], prefix: String? = nil) {
        var id = Self.accessibilityIdentifier(of: obj) ?? ""
        var generatedPrefix: String?
        if id.isEmpty || object(for: id) != nil {
            let p = prefix ?? Self.prefixes[type] ?? type
            let n = counters[p, default: 0]
            counters[p] = n + 1
            id = "~\(p)_\(n)"
            generatedPrefix = p
        }
        if let view = obj as? UIView {
            if label.isEmpty, view.window != nil {
                let center = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
                if axFrames.contains(where: { $0.type == type && $0.frame.contains(center) }) { return }
            }
            viewTable.setObject(view, forKey: id as NSString)
        } else {
            axTable[id] = obj
            axFrames.append((type, obj.accessibilityFrame))
        }

        var node: [String: Any] = ["id": id, "type": type, "label": label]
        let f = (obj as? UIView).map { $0.convert($0.bounds, to: nil) } ?? obj.accessibilityFrame
        node[Self.frameKey] = NSValue(cgRect: f)
        if let value, !value.isEmpty { node["value"] = value }
        if let enabled { node["isEnabled"] = enabled }
        if !actions.isEmpty { node["actions"] = actions }
        if let generatedPrefix { node["_gen"] = generatedPrefix }
        if debug {
            node["class"] = NSStringFromClass(Swift.type(of: obj))
            node["frame"] = [f.minX, f.minY, f.width, f.height].map { Int($0.rounded()) }
        }
        nodes.append(node)
    }

    private static let frameKey = "_frame"

    /// Generated ids (btn_3...) follow reading order so they stay stable across identical screens.
    private func renumber(_ ordered: [[String: Any]]) -> [[String: Any]] {
        var counts: [String: Int] = [:]
        let newView = NSMapTable<NSString, UIView>.strongToWeakObjects()
        var newAX: [String: NSObject] = [:]
        let out: [[String: Any]] = ordered.map { n in
            var n = n
            n[Self.frameKey] = nil
            let old = n["id"] as! String
            let obj = object(for: old)
            var id = old
            if let gen = n["_gen"] as? String {
                n["_gen"] = nil
                let k = counts[gen, default: 0]; counts[gen] = k + 1
                id = "\(gen)_\(k)"
            }
            n["id"] = id
            if let v = obj as? UIView { newView.setObject(v, forKey: id as NSString) } else if let o = obj { newAX[id] = o }
            return n
        }
        viewTable = newView
        axTable = newAX
        return out
    }

    private static let prefixes = ["button": "btn", "textField": "input", "textView": "input", "switch": "switch",
                                   "slider": "slider", "segmented": "seg", "text": "txt", "cell": "cell",
                                   "header": "hdr", "image": "img", "link": "link"]

    // MARK: - Helpers

    private static let toggleTrait: UIAccessibilityTraits = {
        if #available(iOS 17.0, *) { return .toggleButton }
        return UIAccessibilityTraits(rawValue: 1 << 53)
    }()

    static func isAccessibilityContainer(_ obj: NSObject) -> Bool {
        if obj.isAccessibilityElement { return false }
        if let els = obj.accessibilityElements, !els.isEmpty { return true }
        let count = obj.accessibilityElementCount()
        return count != NSNotFound && count > 0
    }

    static func accessibilityChildren(of obj: NSObject) -> [NSObject] {
        if let els = obj.accessibilityElements as? [NSObject], !els.isEmpty { return els }
        let count = obj.accessibilityElementCount()
        guard count != NSNotFound, count > 0 else { return [] }
        return (0..<count).compactMap { obj.accessibilityElement(at: $0) as? NSObject }
    }

    static func enclosingTable(of view: UIView) -> UITableView? {
        var v = view.superview
        while let cur = v { if let t = cur as? UITableView { return t }; v = cur.superview }
        return nil
    }

    static func accessibilityIdentifier(of obj: NSObject) -> String? {
        if let v = obj as? UIView { return v.accessibilityIdentifier }
        let sel = NSSelectorFromString("accessibilityIdentifier")
        guard obj.responds(to: sel) else { return nil }
        return obj.value(forKey: "accessibilityIdentifier") as? String
    }

    private static func isMeaningful(_ view: UIView) -> Bool {
        !(view.accessibilityLabel ?? "").isEmpty || !(view.accessibilityValue ?? "").isEmpty
    }

    static func label(for control: UIControl) -> String {
        if let l = control.accessibilityLabel, !l.isEmpty { return l }
        if let b = control as? UIButton {
            if let t = b.currentTitle ?? b.titleLabel?.text ?? b.configuration?.title, !t.isEmpty { return t }
            if let img = b.currentImage ?? b.configuration?.image, let l = img.accessibilityLabel { return l }
        }
        return texts(in: control).joined(separator: " ")
    }

    static func texts(in view: UIView) -> [String] {
        var out: [String] = []
        func rec(_ v: UIView) {
            guard !v.isHidden, v.alpha > 0.01 else { return }
            if let l = v as? UILabel, let t = l.text, !t.isEmpty { out.append(t); return }
            v.subviews.forEach(rec)
        }
        rec(view)
        return out
    }

    /// A UISwitch without its own label usually sits next to a UILabel in the same row.
    static func siblingLabel(of view: UIView) -> String? {
        guard let parent = view.superview else { return nil }
        return parent.subviews.compactMap { ($0 as? UILabel)?.text }.first { !$0.isEmpty }
    }
}
#endif
