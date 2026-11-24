#if DEBUG
import UIKit

/// Entry point. In your app: `#if DEBUG AgentBridge.shared.start() #endif`
@MainActor
public final class AgentBridge {
    public static let shared = AgentBridge()

    /// Decides whether each agent step may run. Default: run ordinary steps, ask the person at the
    /// Simulator for steps marked `agentConfirm` (or destructive). `nil`: confirm-steps always fail.
    public var allow: AgentAllowHandler? = AgentBridge.askPerson
    /// How long a step may wait in `allow` (e.g. for the person) before it counts as refused.
    public var allowTimeout: TimeInterval = 300

    private var server: BridgeServer?
    private let inspector = ViewTreeInspector()
    let events = EventHub()
    private var exposed: [String: AgentExposable] = [:]
    private var actQueue: Task<Void, Never>?

    private init() {}

    /// - Parameter hooks: install UIApplication sendEvent/sendAction hooks so person interactions
    ///   show up in `/events`. Disable if they clash with other swizzling in your app.
    public func start(port: UInt16 = 8765, hooks: Bool = true) {
        guard server == nil else { return }
        Self.enableAccessibilityRuntime()
        let server = BridgeServer { method, path, body in
            await AgentBridge.shared.handle(method: method, path: path, body: body)
        }
        do { try server.start(port: port); self.server = server }
        catch { print("[AgentBridge] failed to start: \(error)") }
        if hooks { events.attach(inspector) }
    }

    /// SwiftUI (and UIKit's AX bundles) only materialise the accessibility tree when an
    /// assistive client is active. Flip the same switch XCTest/VoiceOver use, in-process.
    private static func enableAccessibilityRuntime() {
        guard let handle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW) else { return }
        typealias SetFn = @convention(c) (Int32) -> Void
        for name in ["_AXSSetAutomationEnabled", "_AXSApplicationAccessibilitySetEnabled"] {
            if let sym = dlsym(handle, name) { unsafeBitCast(sym, to: SetFn.self)(1) }
        }
    }

    public func stop() { server?.stop(); server = nil }

    public func expose(_ name: String, _ object: AgentExposable) { exposed[name] = object }
    public func unexpose(_ name: String) { exposed[name] = nil }

    /// Settled changes from the person and the agent. Returns an unsubscribe function.
    @discardableResult
    public func subscribe(_ handler: @escaping ([String: Any]) -> Void) -> () -> Void { events.subscribe(handler) }

    func exposedSnapshots() -> [String: Any] { exposed.mapValues { $0.agentSnapshot() } }

    // MARK: - Routing

    private func handle(method: String, path rawPath: String, body: Data) async -> (status: Int, json: Any) {
        let comps = URLComponents(string: rawPath)
        let path = comps?.path ?? rawPath
        func flag(_ name: String) -> Bool { comps?.queryItems?.contains { $0.name == name && $0.value != "0" } ?? false }
        func param(_ name: String) -> String? { comps?.queryItems?.first { $0.name == name }?.value }
        let json = (try? JSONSerialization.jsonObject(with: body.isEmpty ? Data("{}".utf8) : body)) as? [String: Any]
        let options = ViewTreeInspector.Options(debug: flag("debug"), sources: flag("sources") || json?["sources"] as? Bool == true)

        switch (method, path) {
        case ("GET", "/snapshot"), ("POST", "/snapshot"):
            return (200, inspector.snapshot(options))

        case ("POST", "/query"), ("GET", "/query"):
            guard let q = json else { return (400, ["error": "body must be a JSON object"]) }
            let r = inspector.query(id: q["id"] as? String, type: q["type"] as? String,
                                    labelContains: q["labelContains"] as? String, within: q["within"] as? String,
                                    includeOffPage: q["offPage"] as? Bool ?? false)
            return (r["error"] == nil ? 200 : 400, r)

        case ("POST", "/act"):
            guard let req = json, let targetId = req["targetId"] as? String, let action = req["action"] as? String else {
                return (400, ["ok": false, "error": "targetId and action are required"])
            }
            return (200, await enqueueAct(targetId: targetId, action: action, value: req["value"]))

        case ("GET", "/events"):
            let since = Int(param("since") ?? "") ?? 0
            let wait = TimeInterval(param("wait") ?? "") ?? 0
            return (200, await events.events(since: since, wait: wait))

        case ("GET", "/health"):
            return (200, ["ok": true])

        default:
            return (404, ["error": "unknown route \(method) \(path)"])
        }
    }

    // MARK: - Act

    /// /act calls run strictly one after another (a step may be waiting for a person).
    private func enqueueAct(targetId: String, action: String, value: Any?) async -> [String: Any] {
        let previous = actQueue
        let task = Task { () -> [String: Any] in
            await previous?.value
            return await act(targetId: targetId, action: action, value: value)
        }
        actQueue = Task { _ = await task.value }
        return await task.value
    }

    private func act(targetId: String, action: String, value: Any?) async -> [String: Any] {
        // Anything the person did before this call is theirs, not the agent's.
        events.observe(source: "person")
        events.agentActing = true
        defer { events.agentActing = false }

        var error: String?
        if let exposedObj = exposed[targetId] {
            do { try await exposedObj.agentAct(action, payload: value as? [String: Any] ?? (value.map { ["value": $0] })) }
            catch let e { error = "\(e)" }
        } else {
            switch resolve(targetId, action: action, value: value) {
            case .failure(let message):
                return ["ok": false, "error": message, "snapshot": inspector.snapshot()]
            case .success(let (target, step)):
                if let refusal = await PermissionGate.check(step, allow: allow, timeout: allowTimeout) {
                    return ["ok": false, "error": refusal, "snapshot": inspector.snapshot()]
                }
                do {
                    if action == "scrollTo", let sv = target as? UIScrollView, let label = value as? String, Int(label) == nil {
                        try await scrollTo(label: label, in: sv, ref: targetId)
                    } else {
                        try ActionExecutor.perform(action, on: target, value: value)
                    }
                } catch let e { error = "\(e)" }
            }
        }
        await ActionExecutor.settle()
        events.observe(source: "agent")
        var out: [String: Any] = ["ok": error == nil, "snapshot": inspector.snapshot()]
        out["error"] = error ?? NSNull()
        return out
    }

    /// `scrollTo` with a label: page through the list (from the top) until a node inside it matches, then centre it.
    /// Works for SwiftUI lists too, whose off-screen rows don't exist until scrolled to.
    private func scrollTo(label: String, in sv: UIScrollView, ref: String) async throws {
        let needle = label.lowercased()
        // Exact label first over the whole list ("Item 2" must not stop at "Item 20"), then substring.
        func find(exact: Bool) -> NSObject? {
            let nodes = (inspector.query(id: nil, type: nil, labelContains: label, within: ref, includeOffPage: false)["nodes"]
                as? [[String: Any]]) ?? []
            let hit = exact ? nodes.first { ($0["label"] as? String)?.lowercased() == needle } : nodes.first
            return (hit?["id"] as? String).flatMap { inspector.object(for: $0) }
        }
        func step() async { sv.layoutIfNeeded(); try? await Task.sleep(nanoseconds: 60_000_000) }
        for exact in [true, false] {
            if let hit = find(exact: exact) { ActionExecutor.reveal(hit, in: sv); return }
            ActionExecutor.scrollToEdge(sv, top: true); await step()
            for _ in 0..<60 {
                if let hit = find(exact: exact) { ActionExecutor.reveal(hit, in: sv); return }
                guard ActionExecutor.page(sv) else { break }   // reached the end
                await step()
            }
        }
        throw ActionError("no item matching '\(label)' in \(ref)")
    }

    private enum Resolution { case success((NSObject, AgentStep)), failure(String) }

    private func resolve(_ ref: String, action: String, value: Any?) -> Resolution {
        // Refs are stable, but the object table is only as fresh as the last walk.
        inspector.collect()
        guard let target = inspector.object(for: ref), let node = inspector.lastNodes[ref] else {
            if let gone = inspector.offPage[ref] {
                let label = gone.node["label"] as? String ?? ""
                return .failure("\(ref) “\(label)” is no longer on screen (last seen on \(gone.screen)). "
                                + "Navigate back or scroll to it, or take a new snapshot.")
            }
            return .failure("no node with id '\(ref)'. Take a snapshot for current ids.")
        }
        if let v = target as? UIView, ConfirmPrompt.isPromptView(v) { return .failure("no node with id '\(ref)'.") }
        let type = node["type"] as? String ?? "node"
        let label = node["label"] as? String ?? ""
        let actions = node["actions"] as? [String] ?? []
        if !actions.contains(action) {
            let takes = actions.isEmpty ? "it takes no actions" : "it takes: \(actions.joined(separator: ", "))"
            return .failure("\(type) \(ref) “\(label)” has no action '\(action)'; \(takes).")
        }
        if node["isEnabled"] as? Bool == false { return .failure("\(type) \(ref) “\(label)” is disabled.") }
        let shownValue: String? = value.flatMap { $0 is NSNull ? nil : "\($0)" }
        return .success((target, AgentStep(ref: ref, type: type, label: label, action: action, value: shownValue,
                                           confirm: node["confirm"] as? String)))
    }
}
#endif
