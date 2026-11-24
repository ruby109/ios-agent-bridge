#if DEBUG
import UIKit
import ObjectiveC

/// Change log of what happened on screen, from the person at the Simulator and from the agent.
///
/// Sources of truth:
///  - `UIApplication.sendEvent` / `sendAction` hooks (touches, presses, target-action) and text
///    notifications schedule a debounced re-snapshot; the diff becomes `person` events.
///  - `/act` diffs before/after and records `agent` events.
/// Served by `GET /events?since=<seq>&wait=<s>` and `AgentBridge.shared.subscribe { }`.
@MainActor
final class EventHub {
    private(set) var seq = 0
    private var log: [[String: Any]] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var subscribers: [UUID: ([String: Any]) -> Void] = [:]
    private var baseline: (screen: String, nodes: [String: [String: Any]], order: [String])?
    private var pendingObserve: DispatchWorkItem?
    /// True while /act runs, so the actions it triggers aren't attributed to the person.
    var agentActing = false
    private weak var inspector: ViewTreeInspector?

    func attach(_ inspector: ViewTreeInspector) {
        self.inspector = inspector
        installHooks()
        for name in [UITextField.textDidChangeNotification, UITextView.textDidChangeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { AgentBridge.shared.events.personActivity() }
            }
        }
        DispatchQueue.main.async { self.observe(source: "person") }   // initial baseline
    }

    // MARK: - Recording

    func record(source: String, kind: String, ref: String? = nil, type: String? = nil, label: String? = nil,
                key: String? = nil, value: Any? = nil, previous: Any? = nil) {
        seq += 1
        var e: [String: Any] = ["seq": seq, "source": source, "kind": kind,
                                "time": ISO8601DateFormatter().string(from: Date())]
        if let ref { e["ref"] = ref }
        if let type { e["type"] = type }
        if let label, !label.isEmpty { e["label"] = label }
        if let key { e["key"] = key }
        if let value { e["value"] = value }
        if let previous { e["previous"] = previous }
        log.append(e)
        if log.count > 500 { log.removeFirst(log.count - 500) }
        subscribers.values.forEach { $0(e) }
        let w = waiters; waiters = []
        w.forEach { $0.resume() }
    }

    func subscribe(_ handler: @escaping ([String: Any]) -> Void) -> () -> Void {
        let id = UUID()
        subscribers[id] = handler
        return { [weak self] in MainActor.assumeIsolated { _ = self?.subscribers.removeValue(forKey: id) } }
    }

    /// Events after `since`; waits up to `wait` seconds for the first one.
    func events(since: Int, wait: TimeInterval) async -> [String: Any] {
        if wait > 0, !log.contains(where: { ($0["seq"] as? Int ?? 0) > since }) {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                waiters.append(cont)
                // Timeout: wake every waiter (each re-checks the log and may return empty; clients re-poll).
                DispatchQueue.main.asyncAfter(deadline: .now() + min(wait, 60)) {
                    MainActor.assumeIsolated {
                        let w = self.waiters; self.waiters = []
                        w.forEach { $0.resume() }
                    }
                }
            }
        }
        let events = log.filter { ($0["seq"] as? Int ?? 0) > since }
        return ["events": events, "last": seq]
    }

    // MARK: - Observing

    /// Called from hooks on any person interaction; re-snapshots once things calm down.
    func personActivity() {
        guard !agentActing else { return }
        pendingObserve?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { self.observe(source: "person") } }
        pendingObserve = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Snapshot, diff against the last observation, and record what changed.
    func observe(source: String) {
        guard let inspector else { return }
        pendingObserve?.cancel()
        let nodes = inspector.collect()
        let screen = inspector.lastScreen
        let byRef = Dictionary(nodes.map { ($0["id"] as! String, $0) }, uniquingKeysWith: { a, _ in a })
        let order = nodes.map { $0["id"] as! String }
        defer { baseline = (screen, byRef, order) }
        guard let base = baseline else { return }

        if base.screen != screen {
            record(source: source, kind: "screen", value: screen, previous: base.screen)
            return
        }
        for ref in order {
            guard let new = byRef[ref], let old = base.nodes[ref] else { continue }
            for key in ["label", "value", "isEnabled"] {
                let nv = new[key].map { "\($0)" }, ov = old[key].map { "\($0)" }
                if nv != ov {
                    record(source: source, kind: "change", ref: ref, type: new["type"] as? String,
                           label: new["label"] as? String, key: key, value: new[key] ?? NSNull(), previous: old[key] ?? NSNull())
                }
            }
        }
        // Appeared / gone: report text-like nodes individually; bulk churn (scrolling) as one event.
        let appeared = order.filter { base.nodes[$0] == nil }
        let gone = base.order.filter { byRef[$0] == nil }
        if appeared.count + gone.count > 6 {
            record(source: source, kind: "content", value: "\(appeared.count) appeared, \(gone.count) gone")
        } else {
            for ref in appeared {
                let n = byRef[ref]!
                record(source: source, kind: "appeared", ref: ref, type: n["type"] as? String, label: n["label"] as? String,
                       value: n["value"])
            }
            for ref in gone {
                let n = base.nodes[ref]!
                record(source: source, kind: "gone", ref: ref, type: n["type"] as? String, label: n["label"] as? String)
            }
        }
    }

    // MARK: - Hooks

    private static var hooksInstalled = false

    private func installHooks() {
        guard !Self.hooksInstalled else { return }
        Self.hooksInstalled = true
        swap(UIApplication.self, #selector(UIApplication.sendEvent(_:)), #selector(UIApplication.agentBridge_sendEvent(_:)))
        swap(UIApplication.self, #selector(UIApplication.sendAction(_:to:from:for:)),
             #selector(UIApplication.agentBridge_sendAction(_:to:from:for:)))
    }

    private func swap(_ cls: AnyClass, _ a: Selector, _ b: Selector) {
        guard let ma = class_getInstanceMethod(cls, a), let mb = class_getInstanceMethod(cls, b) else { return }
        method_exchangeImplementations(ma, mb)
    }

    fileprivate func sawEvent(_ event: UIEvent) {
        switch event.type {
        case .touches:
            if event.allTouches?.contains(where: { $0.phase == .ended }) == true { personActivity() }
        case .presses:
            personActivity()
        default:
            break
        }
    }

    fileprivate func sawAction(_ action: Selector, target: Any?, sender: Any?) {
        guard !agentActing, let target else { return }
        let t: AnyClass = type(of: target as AnyObject)
        let cls = String(describing: t)
        if ViewTreeInspector.isFrameworkType(t) || cls.hasPrefix("_") { return }   // UIKit / SwiftUI internals
        var label: String?
        if let ctl = sender as? UIControl { label = ViewTreeInspector.label(for: ctl) }
        record(source: "person", kind: "action", label: label, key: "handler", value: "\(cls).\(action)")
    }
}

extension UIApplication {
    @objc dynamic func agentBridge_sendEvent(_ event: UIEvent) {
        agentBridge_sendEvent(event)   // original implementation (swapped)
        MainActor.assumeIsolated { AgentBridge.shared.events.sawEvent(event) }
    }

    @objc dynamic func agentBridge_sendAction(_ action: Selector, to target: Any?, from sender: Any?, for event: UIEvent?) -> Bool {
        MainActor.assumeIsolated { AgentBridge.shared.events.sawAction(action, target: target, sender: sender) }
        return agentBridge_sendAction(action, to: target, from: sender, for: event)
    }
}
#endif
