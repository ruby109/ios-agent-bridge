#if DEBUG
import UIKit
import ObjectiveC

/// Change log of what happened on screen: from the person at the Simulator, the agent, and the app itself.
///
/// Sources of truth:
///  - `UIApplication.sendEvent` / `sendAction` hooks (touches, presses, target-action) and text
///    notifications schedule a debounced re-snapshot; the diff becomes `person` events.
///  - `/act` diffs before/after and records `agent` events.
///  - What changes without input (a load finishing) is an `app` event. Nothing announces those, so they are
///    found by looking: before each step, on each snapshot, and repeatedly while someone waits for events.
/// Served by `GET /events?since=<seq>&wait=<s>` and `AgentBridge.shared.subscribe { }`.
@MainActor
final class EventHub {
    private(set) var seq = 0
    private var log: [[String: Any]] = []
    private var subscribers: [UUID: ([String: Any]) -> Void] = [:]
    private var baseline: (screen: String, nodes: [String: [String: Any]], order: [String])?
    private var pendingObserve: DispatchWorkItem?
    /// The person did something since the last observation, so what changed is their doing.
    private var personActed = false
    private var touching = false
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
    }

    func subscribe(_ handler: @escaping ([String: Any]) -> Void) -> () -> Void {
        let id = UUID()
        subscribers[id] = handler
        return { [weak self] in MainActor.assumeIsolated { _ = self?.subscribers.removeValue(forKey: id) } }
    }

    /// Events after `since`. Waits up to `wait` seconds for one after `seen`, the last event the caller already
    /// knows the outcome of, then until the screen stops changing (2 s at most).
    func events(since: Int, wait: TimeInterval, seen: Int) async -> [String: Any] {
        let deadline = Date().addingTimeInterval(min(wait, 60))
        var firstChange: Date?
        while wait > 0, Date() < deadline {
            let before = seq
            await lookForChanges()
            if seq > seen {
                let first = firstChange ?? Date()
                firstChange = first
                if seq == before || Date().timeIntervalSince(first) > 2 { break }
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        let events = log.filter { ($0["seq"] as? Int ?? 0) > since }
        return ["events": events, "last": seq]
    }

    // MARK: - Observing

    /// Called from hooks on any person interaction; re-snapshots once things calm down.
    func personActivity() {
        guard !agentActing else { return }
        personActed = true
        pendingObserve?.cancel()
        let work = DispatchWorkItem {
            Task { @MainActor in
                await self.inspector?.readWebPages(settle: false)
                if !self.agentActing { self.observe(source: "person") }
            }
        }
        pendingObserve = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Records what changed by itself. Leaves the screen alone while the person or the agent is in the middle of something.
    func lookForChanges() async {
        guard !agentActing, !touching, pendingObserve == nil else { return }
        await inspector?.readWebPages(settle: false)
        if !agentActing, !touching, pendingObserve == nil { observe(source: "person") }
    }

    /// Snapshot, diff against the last observation, and record what changed.
    /// `person` means "not the agent": it is recorded as `app` when the person hasn't touched anything.
    func observe(source: String) {
        guard let inspector else { return }
        let source = source == "person" && !personActed ? "app" : source
        personActed = false
        pendingObserve?.cancel()
        pendingObserve = nil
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
            touching = event.allTouches?.contains { $0.phase != .ended && $0.phase != .cancelled } ?? false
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
