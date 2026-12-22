#if DEBUG
import UIKit
import WebKit

/// Walks the visible window hierarchy and produces a flat list of semantic nodes.
///
/// Refs are stable: a node keeps its ref across snapshots while it stays recognisable
/// (same accessibilityIdentifier, or same type + label + position among equals).
/// Nodes that disappear are remembered (up to 50) so acting on them gives a useful error.
@MainActor
final class ViewTreeInspector {
    static let maxNodes = 100

    struct OffPage { let node: [String: Any]; let screen: String }
    struct Options { var debug = false; var sources = false }

    // Live ref -> object table, rebuilt every snapshot. Views weakly; SwiftUI AX proxies strongly,
    // because often only the AX system retains them.
    private var viewTable = NSMapTable<NSString, UIView>.strongToWeakObjects()
    private var axTable: [String: NSObject] = [:]
    private(set) var lastNodes: [String: [String: Any]] = [:]
    private(set) var lastOrder: [String] = []
    private(set) var lastScreen = ""
    private(set) var offPage: [String: OffPage] = [:]
    private var offPageOrder: [String] = []

    // Persistent ref registry.
    private var refByKey: [String: String] = [:]
    private var keyOrder: [String] = []
    private var counters: [String: Int] = [:]

    // Per-walk state.
    private struct Raw {
        let obj: NSObject
        var type: String
        var label: String
        var value: String?
        var enabled: Bool?
        var actions: [String]
        let frame: CGRect
        var extra: [String: Any] = [:]
        var prefix: String?
        var inBar = false
    }
    private var raws: [Raw] = []
    private var visited = Set<ObjectIdentifier>()
    private var leaves = Set<ObjectIdentifier>()
    private var axFrames: [(type: String, frame: CGRect)] = []
    private var screenBounds: CGRect = .zero
    private var suppressLabels = 0           // >0 inside a cell whose texts were folded into the cell node
    private var confirmStack: [String] = []  // agentConfirm inherited from ancestor views
    private var options = Options()
    private var barFrames: [CGRect] = []         // navigation/tab/tool bars: content under them is hidden
    private var barDepth = 0
    private var lastFrames: [String: CGRect] = [:]
    private var webPages: [ObjectIdentifier: WebPage] = [:]

    func object(for ref: String) -> NSObject? { viewTable.object(forKey: ref as NSString) ?? axTable[ref] }

    // MARK: - Snapshot

    /// Pages answer asynchronously, so they are read ahead of the walk. That keeps `collect` synchronous: two
    /// requests can't interleave inside it, and every caller (events, query, act) sees the same web nodes.
    func readWebPages(settle: Bool = true) async { webPages = await WebContent.readVisiblePages(settle: settle) }

    func snapshot(_ options: Options = Options()) -> [String: Any] {
        var nodes = collect(options)
        if nodes.count > Self.maxNodes {
            let more = nodes.count - Self.maxNodes
            nodes = Array(nodes.prefix(Self.maxNodes))
            nodes.append(["id": "more", "type": "more",
                          "label": "\(more) more nodes not shown; use query (labelContains / type / within)"])
        }
        var result: [String: Any] = ["screen": lastScreen, "nodes": nodes]
        let exposed = AgentBridge.shared.exposedSnapshots()
        if !exposed.isEmpty { result["exposed"] = exposed }
        return result
    }

    /// Walk the screen and return every node (untruncated), updating the ref tables.
    @discardableResult
    func collect(_ options: Options = Options()) -> [[String: Any]] {
        self.options = options
        raws = []; visited = []; leaves = []; axFrames = []; suppressLabels = 0; confirmStack = []
        barFrames = []; barDepth = 0

        // WebKit puts a Previous/Next/Done bar above the keyboard; its "Next" would shadow the page's own button.
        for web in WebContent.visibleWebViews() {
            for content in web.scrollView.subviews { if let bar = content.inputAccessoryView { visited.insert(ObjectIdentifier(bar)) } }
        }

        let windows = Self.visibleWindows()
        screenBounds = windows.first?.screen.bounds ?? UIScreen.main.bounds
        // The status bar area: content scrolled under it can't be tapped either.
        if let top = windows.last?.safeAreaInsets.top, top > 0 {
            barFrames.append(CGRect(x: screenBounds.minX, y: screenBounds.minY, width: screenBounds.width, height: top))
        }
        for window in windows {
            // When something is presented modally, the content underneath is not reachable by the user.
            if let modal = Self.topmostPresented(in: window) {
                walk(view: modal.presentationController?.containerView ?? modal.view)
            } else {
                walk(view: window)
            }
        }

        // Content scrolled under a (translucent) bar can't be tapped by the user; leave it out.
        let visible = raws.filter { r in
            r.inBar || r.type == "scroll" || !barFrames.contains { $0.contains(CGPoint(x: r.frame.midX, y: r.frame.midY)) }
        }
        // Reading order: top-to-bottom, then left-to-right.
        let ordered = visible.enumerated().sorted { a, b in
            let pa = a.element.frame.origin, pb = b.element.frame.origin
            if abs(pa.y - pb.y) > 4 { return pa.y < pb.y }
            if pa.x != pb.x { return pa.x < pb.x }
            return a.offset < b.offset
        }.map(\.element)

        let screen = Self.screenName()
        let newView = NSMapTable<NSString, UIView>.strongToWeakObjects()
        var newAX: [String: NSObject] = [:]
        var occurrences: [String: Int] = [:]
        var usedRefs = Set<String>()
        var nodes: [[String: Any]] = []

        // Pass 1: refs known by key (identifier, or type + label + occurrence).
        var keys: [String] = []
        var refs: [String?] = []
        for raw in ordered {
            let ident = Self.accessibilityIdentifier(of: raw.obj) ?? ""
            let base = ident.isEmpty ? "\(raw.type)|\(raw.label)" : "#\(ident)"
            let occ = occurrences[base, default: 0]
            occurrences[base] = occ + 1
            let key = "\(base)|\(occ)"
            keys.append(key)
            if let ref = refByKey[key], !usedRefs.contains(ref) { usedRefs.insert(ref); refs.append(ref) } else { refs.append(nil) }
        }
        // Pass 2: a node whose label changed in place ("Rating: 0" -> "Rating: 4") keeps the ref of the node
        // it replaced: same type, same position, same label once numbers are ignored. Skipped on bulk churn
        // (scrolling), where a different row can land in the same spot.
        let unmatched = refs.indices.filter { refs[$0] == nil }
        let vanished = lastOrder.filter { !usedRefs.contains($0) }
        if unmatched.count <= 4, !vanished.isEmpty {
            for i in unmatched {
                let raw = ordered[i]
                guard Self.accessibilityIdentifier(of: raw.obj) == nil else { continue }
                let shape = Self.numberless(raw.label)
                if let ref = vanished.first(where: { ref in
                    guard !usedRefs.contains(ref), let old = lastNodes[ref], let f = lastFrames[ref],
                          old["type"] as? String == raw.type,
                          Self.numberless(old["label"] as? String ?? "") == shape else { return false }
                    return abs(f.minY - raw.frame.minY) < 3 && abs(f.height - raw.frame.height) < 3
                        && (abs(f.minX - raw.frame.minX) < 3 || abs(f.midX - raw.frame.midX) < 3)
                }) {
                    refs[i] = ref
                    usedRefs.insert(ref)
                    remember(key: keys[i], ref: ref)
                }
            }
        }
        var frames: [String: CGRect] = [:]
        for (i, raw) in ordered.enumerated() {
            var ref = refs[i] ?? ""
            if ref.isEmpty {
                let ident = Self.accessibilityIdentifier(of: raw.obj) ?? ""
                let occ = Int(keys[i].split(separator: "|").last ?? "0") ?? 0
                ref = newRef(ident: ident, occ: occ, prefix: raw.prefix ?? Self.prefixes[raw.type] ?? raw.type, used: usedRefs)
                remember(key: keys[i], ref: ref)
                usedRefs.insert(ref)
            }
            frames[ref] = raw.frame
            if let v = raw.obj as? UIView { newView.setObject(v, forKey: ref as NSString) } else { newAX[ref] = raw.obj }

            var node: [String: Any] = ["id": ref, "type": raw.type, "label": raw.label]
            if let value = raw.value, !value.isEmpty { node["value"] = value }
            if let enabled = raw.enabled { node["isEnabled"] = enabled }
            if !raw.actions.isEmpty { node["actions"] = raw.actions }
            for (k, v) in raw.extra { node[k] = v }
            if options.debug {
                node["class"] = NSStringFromClass(type(of: raw.obj))
                let f = raw.frame
                node["frame"] = [f.minX, f.minY, f.width, f.height].map { Int($0.rounded()) }
            }
            nodes.append(node)
        }

        // Remember nodes that left the screen so acting on them explains what happened.
        for ref in lastOrder where !usedRefs.contains(ref) {
            guard let old = lastNodes[ref] else { continue }
            if offPage[ref] == nil { offPageOrder.append(ref) }
            offPage[ref] = OffPage(node: old, screen: lastScreen)
        }
        for ref in usedRefs where offPage[ref] != nil {
            offPage[ref] = nil
            offPageOrder.removeAll { $0 == ref }
        }
        while offPageOrder.count > 50 { offPage[offPageOrder.removeFirst()] = nil }

        viewTable = newView
        axTable = newAX
        lastNodes = Dictionary(nodes.map { ($0["id"] as! String, $0) }, uniquingKeysWith: { a, _ in a })
        lastOrder = nodes.map { $0["id"] as! String }
        lastScreen = screen
        lastFrames = frames
        return nodes
    }

    /// "Rating: 4" -> "Rating: #", so labels that only differ in numbers compare equal.
    static func numberless(_ s: String) -> String {
        s.replacingOccurrences(of: "[0-9]+([.,][0-9]+)*", with: "#", options: .regularExpression)
    }

    private func newRef(ident: String, occ: Int, prefix: String, used: Set<String>) -> String {
        if !ident.isEmpty {
            var n = occ
            var candidate = n == 0 ? ident : "\(ident)_\(n)"
            while used.contains(candidate) { n += 1; candidate = "\(ident)_\(n)" }
            return candidate
        }
        var candidate: String
        repeat {
            let n = counters[prefix, default: 0]
            counters[prefix] = n + 1
            candidate = "\(prefix)_\(n)"
        } while used.contains(candidate)
        return candidate
    }

    private func remember(key: String, ref: String) {
        if refByKey[key] == nil { keyOrder.append(key) }
        refByKey[key] = ref
        while keyOrder.count > 500 { refByKey[keyOrder.removeFirst()] = nil }
    }

    // MARK: - Query

    func query(id: String?, type: String?, labelContains: String?, within: String?, includeOffPage: Bool) -> [String: Any] {
        let nodes = collect(options)
        var pool = nodes
        var container: [String: Any]?
        if let within, !within.isEmpty {
            guard let (cref, cobj) = resolveContainer(within, nodes: nodes) else {
                return ["error": "no list or container matching '\(within)' on screen"]
            }
            var c = lastNodes[cref] ?? ["id": cref]
            if let total = Self.totalItems(of: cobj) { c["totalItems"] = total }
            container = c
            pool = nodes.filter { n in
                guard let ref = n["id"] as? String, ref != cref, let obj = object(for: ref) else { return false }
                return Self.isInside(obj, cobj)
            }
        }
        let needle = labelContains?.lowercased()
        var matches = pool.filter { n in
            if let id, n["id"] as? String != id { return false }
            if let type, n["type"] as? String != type { return false }
            if let needle, !needle.isEmpty {
                let items = (n["items"] as? [String])?.joined(separator: " ") ?? ""
                let hay = "\(n["label"] as? String ?? "") \(n["value"] as? String ?? "") \(items)".lowercased()
                if !hay.contains(needle) { return false }
            }
            return true
        }
        if includeOffPage {
            for ref in offPageOrder.reversed() {
                guard let o = offPage[ref] else { continue }
                var n = o.node
                if let id, ref != id { continue }
                if let type, n["type"] as? String != type { continue }
                if let needle, !(n["label"] as? String ?? "").lowercased().contains(needle) { continue }
                n["offPage"] = true
                n["lastSeenOn"] = o.screen
                n["actions"] = nil
                matches.append(n)
            }
        }
        var out: [String: Any] = ["nodes": Array(matches.prefix(Self.maxNodes))]
        if matches.count > Self.maxNodes { out["more"] = matches.count - Self.maxNodes }
        if let container { out["container"] = container }
        return out
    }

    private func resolveContainer(_ key: String, nodes: [[String: Any]]) -> (String, NSObject)? {
        if let obj = object(for: key) { return (key, obj) }
        let containerTypes: Set<String> = ["scroll", "cell", "segmented", "picker", "webview"]
        let k = key.lowercased()
        for n in nodes where containerTypes.contains(n["type"] as? String ?? "") {
            if (n["label"] as? String ?? "").lowercased() == k, let ref = n["id"] as? String, let obj = object(for: ref) {
                return (ref, obj)
            }
        }
        return nil
    }

    private static func isInside(_ obj: NSObject, _ container: NSObject) -> Bool {
        if let v = obj as? UIView, let c = container as? UIView { return v.isDescendant(of: c) }
        let f = (obj as? UIView).map { $0.convert($0.bounds, to: nil) } ?? obj.accessibilityFrame
        let cf = (container as? UIView).map { $0.convert($0.bounds, to: nil) } ?? container.accessibilityFrame
        return cf.contains(CGPoint(x: f.midX, y: f.midY))
    }

    static func totalItems(of obj: NSObject) -> Int? {
        if let t = obj as? UITableView { return (0..<t.numberOfSections).reduce(0) { $0 + t.numberOfRows(inSection: $1) } }
        if let c = obj as? UICollectionView { return (0..<c.numberOfSections).reduce(0) { $0 + c.numberOfItems(inSection: $1) } }
        return nil
    }

    // MARK: - Windows / screen name

    static func visibleWindows() -> [UIWindow] {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return (scene?.windows ?? [])
            .filter { !$0.isHidden && $0.alpha > 0.01 && !($0 is AgentConfirmWindow)
                && !NSStringFromClass(type(of: $0)).contains("Keyboard") }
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
        guard !view.isHidden, view.alpha > 0.01, !view.agentHidden else { return }
        guard visited.insert(ObjectIdentifier(view)).inserted else { return }
        if view.window != nil, !view.bounds.isEmpty || view is UIWindow {
            let frame = view.convert(view.bounds, to: nil)
            if !frame.intersects(screenBounds) { return }
        }
        let isBar = view is UINavigationBar || view is UITabBar || view is UIToolbar
        if isBar {
            // A top bar hides everything from the screen edge down (status bar included); a bottom bar, down to the edge.
            let f = view.convert(view.bounds, to: nil)
            barFrames.append(f.midY < screenBounds.midY
                ? CGRect(x: f.minX, y: screenBounds.minY, width: f.width, height: f.maxY - screenBounds.minY)
                : CGRect(x: f.minX, y: f.minY, width: f.width, height: screenBounds.maxY - f.minY))
            barDepth += 1
        }
        defer { if isBar { barDepth -= 1 } }
        let pushedConfirm = view.agentConfirm != nil
        if let c = view.agentConfirm { confirmStack.append(c) }
        defer { if pushedConfirm { confirmStack.removeLast() } }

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
        case let web as WKWebView:
            emitWebPage(web)
            return true
        case let tf as UITextField:
            let secret = tf.isSecureTextEntry || tf.textContentType.map { Self.secretContentTypes.contains($0) } == true
            emit(view, type: "textField", label: tf.accessibilityLabel ?? tf.placeholder ?? "",
                 value: tf.text ?? "", secretByDefault: secret,
                 enabled: tf.isEnabled, actions: ["setText", "clear", "tap"])
            return true
        case let tv as UITextView where tv.isEditable:
            emit(view, type: "textView", label: tv.accessibilityLabel ?? "", value: tv.text,
                 secretByDefault: tv.isSecureTextEntry, enabled: true, actions: ["setText", "clear"])
            return true
        case let sw as UISwitch:
            emit(view, type: "switch", label: sw.accessibilityLabel ?? Self.siblingLabel(of: sw) ?? "",
                 value: sw.isOn ? "on" : "off", enabled: sw.isEnabled, actions: ["toggle"])
            return true
        case let sl as UISlider:
            emit(view, type: "slider", label: sl.accessibilityLabel ?? Self.siblingLabel(of: sl) ?? "",
                 value: String(format: "%g", sl.value), enabled: sl.isEnabled, actions: ["setValue"],
                 extra: ["min": sl.minimumValue, "max": sl.maximumValue])
            return true
        case let seg as UISegmentedControl:
            let titles = (0..<seg.numberOfSegments).map { seg.titleForSegment(at: $0) ?? "\($0)" }
            emit(view, type: "segmented", label: seg.accessibilityLabel ?? Self.siblingLabel(of: seg) ?? "",
                 value: seg.selectedSegmentIndex >= 0 ? titles[seg.selectedSegmentIndex] : nil,
                 enabled: seg.isEnabled, actions: ["select"], extra: ["items": titles])
            return true
        case let picker as UIPickerView:
            let items = Self.pickerItems(picker)
            let sel = picker.numberOfComponents > 0 ? picker.selectedRow(inComponent: 0) : -1
            emit(view, type: "picker", label: picker.accessibilityLabel ?? Self.siblingLabel(of: picker) ?? "",
                 value: sel >= 0 && sel < items.count ? items[sel] : nil, enabled: true, actions: ["select"],
                 extra: ["items": items])
            return true
        case let btn as UIButton:
            let label = Self.label(for: btn)
            emit(view, type: "button", label: label, value: nil, enabled: btn.isEnabled, actions: ["tap"],
                 defaultConfirm: btn.role == .destructive ? "“\(label)” is a destructive action" : nil)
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
            if let table = Self.enclosing(UITableView.self, of: cell), table.indexPath(for: cell) == nil { return true } // recycled
            emitCell(cell, texts: Self.texts(in: cell.contentView))
            suppressLabels += 1
            cell.contentView.subviews.forEach { walk(view: $0) }
            if let acc = cell.accessoryView { walk(view: acc) }
            suppressLabels -= 1
            return true
        case let cell as UICollectionViewCell:
            // SwiftUI List rows are collection view cells; their semantics come from the AX path.
            if NSStringFromClass(type(of: cell)).contains("SwiftUI") || Self.texts(in: cell.contentView).isEmpty { return false }
            emitCell(cell, texts: Self.texts(in: cell.contentView))
            suppressLabels += 1
            cell.contentView.subviews.forEach { walk(view: $0) }
            suppressLabels -= 1
            return true
        case let scroll as UIScrollView where !(scroll is UITextView):
            let canScroll = scroll.contentSize.height > scroll.bounds.height + 1 || scroll.contentSize.width > scroll.bounds.width + 1
            if canScroll && scroll.isScrollEnabled {
                var actions = ["scrollDown", "scrollUp"]
                var extra: [String: Any] = [:]
                if let total = Self.totalItems(of: scroll) { actions.append("scrollTo"); extra["totalItems"] = total }
                emit(view, type: "scroll", label: scroll.accessibilityLabel ?? "", value: nil, enabled: nil,
                     actions: actions, prefix: "scroll", extra: extra)
            }
            return false // keep walking content
        default:
            if let actionable = view as? AgentActionable {
                let label = view.accessibilityLabel ?? Self.texts(in: view).joined(separator: " ")
                emit(view, type: "control", label: label, value: view.accessibilityValue, enabled: true,
                     actions: actionable.agentActionNames)
                return true
            }
            return false
        }
    }

    private func emitWebPage(_ web: WKWebView) {
        let page = webPages[ObjectIdentifier(web)] ?? .unavailable
        let state = !page.isAvailable ? "not responding" : web.isLoading ? "\(page.location) (loading)" : page.location
        emit(web, type: "webview", label: page.title, value: state, enabled: nil, actions: [], prefix: "web")

        let scroll = web.scrollView
        if scroll.contentSize.height > scroll.bounds.height + 1 || scroll.contentSize.width > scroll.bounds.width + 1 {
            emit(scroll, type: "scroll", label: "", value: nil, enabled: nil, actions: ["scrollDown", "scrollUp"], prefix: "scroll")
        }
        let origin = web.convert(web.bounds.origin, to: nil)
        let inset = scroll.adjustedContentInset
        for n in page.nodes {
            guard let type = n["type"] as? String, let r = n["rect"] as? [Double], r.count == 4 else { continue }
            let zoom = scroll.zoomScale
            let frame = CGRect(x: origin.x + inset.left + r[0] * zoom, y: origin.y + inset.top + r[1] * zoom,
                               width: r[2] * zoom, height: r[3] * zoom)
            let el = WebElement(webView: web, document: page.document, key: n["key"] as? Int ?? 0, frame: frame)
            el.accessibilityIdentifier = n["id"] as? String
            emit(el, type: type, label: n["label"] as? String ?? "", value: n["value"] as? String,
                 enabled: n["enabled"] as? Bool, actions: n["actions"] as? [String] ?? [],
                 extra: (n["items"] as? [String]).map { ["items": $0] } ?? [:])
        }
    }

    private func emitCell(_ cell: UIView, texts: [String]) {
        // First text names the row; the rest (subtitle, detail) is state, so refs survive state changes.
        // (With the AX runtime on, UIKit reports "" rather than nil for unset cell label/value.)
        func nonEmpty(_ s: String?) -> String? { s?.isEmpty == false ? s : nil }
        let label = texts.first ?? nonEmpty(cell.accessibilityLabel) ?? ""
        let rest = nonEmpty(texts.dropFirst().joined(separator: " · "))
        emit(cell, type: "cell", label: label, value: rest ?? nonEmpty(cell.accessibilityValue),
             enabled: nil, actions: ["tap"])
    }

    // MARK: - Accessibility element walk (SwiftUI)

    private func walk(element: NSObject) {
        if let view = element as? UIView {
            // Reached via an accessibility container, so the parent chain was not checked.
            var cur = view.superview
            while let c = cur {
                if c.isHidden || c.alpha < 0.01 || c.agentHidden || c is UIControl || leaves.contains(ObjectIdentifier(c)) { return }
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
        if Annotations.of(element).hidden { return }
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
        let hasCustom = !Self.customActionNames(el).isEmpty
        if label.isEmpty && (value ?? "").isEmpty && actions.isEmpty && !hasCustom { return }
        if actions.isEmpty && !hasCustom && suppressLabels > 0 { return }   // already folded into the cell label
        let shownValue: String? = type == "switch" ? (value == "1" ? "on" : value == "0" ? "off" : value) : value
        emit(el, type: type, label: label, value: shownValue,
             enabled: actions.isEmpty && !hasCustom ? nil : enabled,
             actions: actions, defaultConfirm: Self.destructiveAlertConfirm(el, label: label))
    }

    // MARK: - Node emission

    private func emit(_ obj: NSObject, type: String, label: String, value: String?, secretByDefault: Bool = false,
                      enabled: Bool?, actions: [String], prefix: String? = nil, extra: [String: Any] = [:],
                      defaultConfirm: String? = nil) {
        let ann = Annotations.of(obj)
        if ann.hidden { return }
        let frame = (obj as? UIView).map { $0.convert($0.bounds, to: nil) } ?? obj.accessibilityFrame
        if obj is UIView {
            // The UIKit view behind a SwiftUI control (e.g. UISwitch behind Toggle) duplicates its AX node.
            if label.isEmpty {
                let center = CGPoint(x: frame.midX, y: frame.midY)
                if axFrames.contains(where: { $0.type == type && $0.frame.contains(center) }) { return }
            }
        } else if !(obj is WebElement) {
            axFrames.append((type, frame))
        }

        var actions = actions
        for custom in Self.customActionNames(obj) where !actions.contains(custom) { actions.append(custom) }

        var extra = extra
        let shownValue = (ann.secret || secretByDefault) && !(value ?? "").isEmpty ? "[redacted]" : value
        if let confirm = ann.confirm ?? confirmStack.last ?? defaultConfirm, !actions.isEmpty { extra["confirm"] = confirm }
        if options.sources || options.debug {
            if let source = ann.source { extra["source"] = source }
            if let handler = Self.handler(of: obj) { extra["handler"] = handler }
        }
        raws.append(Raw(obj: obj, type: type, label: label, value: shownValue, enabled: enabled,
                        actions: actions, frame: frame, extra: extra, prefix: prefix, inBar: barDepth > 0))
    }

    private static let prefixes = ["button": "btn", "textField": "input", "textView": "input", "switch": "switch",
                                   "slider": "slider", "segmented": "seg", "picker": "picker", "text": "txt",
                                   "cell": "cell", "header": "hdr", "image": "img", "link": "link", "control": "ctl"]

    // MARK: - Helpers

    private static let toggleTrait: UIAccessibilityTraits = {
        if #available(iOS 17.0, *) { return .toggleButton }
        return UIAccessibilityTraits(rawValue: 1 << 53)
    }()

    private static let secretContentTypes: Set<UITextContentType> = {
        var s: Set<UITextContentType> = [.password, .newPassword, .oneTimeCode, .creditCardNumber]
        if #available(iOS 17.0, *) { s.insert(.creditCardSecurityCode) }
        return s
    }()

    /// Accessibility custom actions (swipe actions, SwiftUI .accessibilityAction / .agentAction) and AgentActionable names.
    static func customActionNames(_ obj: NSObject) -> [String] {
        var names = (obj.accessibilityCustomActions ?? []).map(\.name).filter { !$0.isEmpty }
        if let cell = obj as? UITableViewCell {
            names += swipeActions(for: cell).compactMap(\.title).filter { !names.contains($0) }
        }
        if let a = obj as? AgentActionable { names += a.agentActionNames }
        return names
    }

    /// UIAlertController actions with .destructive style need a person by default.
    static func destructiveAlertConfirm(_ el: NSObject, label: String) -> String? {
        guard NSStringFromClass(type(of: el)).contains("AlertControllerActionView"),
              el.responds(to: NSSelectorFromString("action")),
              let action = el.value(forKey: "action") as? UIAlertAction, action.style == .destructive else { return nil }
        return "“\(label)” is a destructive alert action"
    }

    /// Where a control's behaviour lives: target-action pairs, or a list's selection delegate.
    static func handler(of obj: NSObject) -> String? {
        if let ctl = obj as? UIControl {
            var out: [String] = []
            for target in ctl.allTargets {
                let base = (target as AnyHashable).base   // allTargets boxes targets in AnyHashable
                let cls = String(describing: type(of: base))
                if cls.hasPrefix("_") || isFrameworkType(type(of: base)) { continue }
                for ev: UIControl.Event in [.touchUpInside, .valueChanged, .primaryActionTriggered, .editingChanged] {
                    for sel in ctl.actions(forTarget: target, forControlEvent: ev) ?? [] where !out.contains("\(cls).\(sel)") {
                        out.append("\(cls).\(sel)")
                    }
                }
            }
            return out.isEmpty ? nil : out.joined(separator: ", ")
        }
        if let cell = obj as? UITableViewCell, let table = enclosing(UITableView.self, of: cell), let d = table.delegate,
           d.responds(to: #selector(UITableViewDelegate.tableView(_:didSelectRowAt:))) {
            return "\(type(of: d)).tableView(_:didSelectRowAt:)"
        }
        if let cell = obj as? UICollectionViewCell, let cv = enclosing(UICollectionView.self, of: cell), let d = cv.delegate,
           d.responds(to: #selector(UICollectionViewDelegate.collectionView(_:didSelectItemAt:))) {
            return "\(type(of: d)).collectionView(_:didSelectItemAt:)"
        }
        return nil
    }

    /// True for classes that live in Apple's UI frameworks rather than the app.
    static func isFrameworkType(_ t: Any.Type) -> Bool {
        if let cls = t as? AnyClass {
            let image = Bundle(for: cls).bundlePath
            if image.hasPrefix("/System/") || image.contains("/RuntimeRoot/System/") { return true }
        }
        let module = String(reflecting: t).split(separator: ".").first.map(String.init) ?? ""
        return ["SwiftUI", "UIKitCore", "UIKit", "SwiftUICore"].contains(module)
    }

    /// Swipe actions a table delegate offers for a cell (trailing first), via the public UIContextualAction API.
    static func swipeActions(for cell: UITableViewCell) -> [UIContextualAction] {
        guard let table = enclosing(UITableView.self, of: cell), let ip = table.indexPath(for: cell),
              let d = table.delegate else { return [] }
        let trailing = d.tableView?(table, trailingSwipeActionsConfigurationForRowAt: ip)?.actions ?? []
        let leading = d.tableView?(table, leadingSwipeActionsConfigurationForRowAt: ip)?.actions ?? []
        return trailing + leading
    }

    static func pickerItems(_ picker: UIPickerView) -> [String] {
        guard picker.numberOfComponents > 0 else { return [] }
        let rows = min(picker.numberOfRows(inComponent: 0), 50)
        return (0..<rows).map { row in
            picker.delegate?.pickerView?(picker, titleForRow: row, forComponent: 0)
                ?? picker.delegate?.pickerView?(picker, attributedTitleForRow: row, forComponent: 0)?.string
                ?? "\(row)"
        }
    }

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

    static func enclosing<T: UIView>(_ type: T.Type, of view: UIView) -> T? {
        var v = view.superview
        while let cur = v { if let t = cur as? T { return t }; v = cur.superview }
        return nil
    }

    static func accessibilityIdentifier(of obj: NSObject) -> String? {
        if let v = obj as? UIView { return v.accessibilityIdentifier }
        if let el = obj as? WebElement { return el.accessibilityIdentifier }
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

    /// A control without its own label usually sits next to a UILabel in the same row.
    static func siblingLabel(of view: UIView) -> String? {
        guard let parent = view.superview else { return nil }
        return parent.subviews.compactMap { ($0 as? UILabel)?.text }.first { !$0.isEmpty }
    }
}
#endif
