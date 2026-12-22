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
    private var port: UInt16 = 8765
    private var lifecycleObservers: [NSObjectProtocol] = []
    private let inspector = ViewTreeInspector()
    let events = EventHub()
    private var exposed: [String: AgentExposable] = [:]
    private let tools = ToolRegistry()
    private var actQueue: Task<Void, Never>?

    /// Changes on every launch. Write calls (`/tools/call`, and `/act` when it is sent) must carry the
    /// id the agent last saw, so a call meant for a run that has since restarted is refused instead of
    /// applied to fresh state. It identifies a run; it is not a credential.
    public let instanceId = String(UUID().uuidString.prefix(8)).lowercased()
    /// Host headers accepted besides 127.0.0.1 / localhost / [::1] (e.g. a forwarding proxy's name).
    /// Set before `start()`.
    public var allowedHosts: Set<String> = []

    private init() {}

    /// - Parameter hooks: install UIApplication sendEvent/sendAction hooks so person interactions
    ///   show up in `/events`. Disable if they clash with other swizzling in your app.
    /// - Parameter inAppWebAuth: replace ASWebAuthenticationSession's system sheet with an in-app web view
    ///   that the bridge can drive (see `InAppAuthSession`).
    public func start(port: UInt16 = 8765, hooks: Bool = true, inAppWebAuth: Bool = false) {
        guard server == nil, lifecycleObservers.isEmpty else { return }
        self.port = port
        if inAppWebAuth { InAppAuthSession.install() }
        Self.enableAccessibilityRuntime()
        listen()
        // Foreground only: a backgrounded app is suspended by iOS and would leave requests hanging.
        // Closing the port makes them fail at once instead, and nothing changes the app while it is away.
        let nc = NotificationCenter.default
        lifecycleObservers = [
            nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { AgentBridge.shared.server?.stop(); AgentBridge.shared.server = nil }
            },
            nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { AgentBridge.shared.listen() }
            },
        ]
        if hooks { events.attach(inspector) }
    }

    private func listen() {
        guard server == nil else { return }
        let server = BridgeServer(
            extraHosts: allowedHosts,
            handler: { method, path, body in await AgentBridge.shared.handle(method: method, path: path, body: body) })
        do { try server.start(port: port); self.server = server }
        catch { print("[AgentBridge] failed to start: \(error)") }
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

    public func stop() {
        server?.stop(); server = nil
        lifecycleObservers.forEach(NotificationCenter.default.removeObserver)
        lifecycleObservers = []
    }

    public func expose(_ name: String, _ object: AgentExposable) { exposed[name] = object }
    public func unexpose(_ name: String) { exposed[name] = nil }

    // MARK: - Tools

    /// Register an app tool (see `AgentTool`). Registering the same name again replaces it.
    public func registerTool(_ name: String, description: String, parameters: [AgentToolParameter] = [],
                             readOnly: Bool = false,
                             handler: @escaping @MainActor (AgentToolArguments) async throws -> Any) {
        tools.add(AgentTool(name: name, description: description, parameters: parameters,
                            readOnly: readOnly, handler: handler))
    }
    public func unregisterTool(_ name: String) { tools.remove(name) }

    /// Refuse write tools while the returned lock is alive, e.g. while the person edits the same
    /// settings in the debug menu. `tools: nil` covers every write tool.
    ///
    ///     override func viewWillAppear(_ a: Bool) { super.viewWillAppear(a); lock = AgentBridge.shared.lockTools("Debug menu is open") }
    ///     override func viewWillDisappear(_ a: Bool) { super.viewWillDisappear(a); lock = nil }
    public func lockTools(_ reason: String, tools names: [String]? = nil) -> AgentToolLock {
        tools.lock(reason, tools: names)
    }

    /// For handlers that `await` before writing (e.g. load a list, then save): throws if the app went
    /// to the background or a lock appeared in the meantime.
    public func ensureWritable(_ tool: String) throws {
        if let why = writeRefusal(tool) { throw AgentToolError(why) }
    }

    private var inBackground: Bool { UIApplication.shared.applicationState == .background }

    private func writeRefusal(_ tool: String) -> String? {
        if inBackground { return "the app is in the background; bring it to the foreground first" }
        if let reason = tools.lockReason(for: tool) { return "\(tool) is locked: \(reason)" }
        return nil
    }

    private func staleInstance(_ sent: Any?) -> [String: Any]? {
        guard let sent = sent as? String, sent != instanceId else { return nil }
        return ["ok": false, "code": "stale_instance", "instanceId": instanceId,
                "error": "the app restarted since instance \(sent) (now \(instanceId)); its state was reset. "
                    + "Check the current state before retrying."]
    }

    private func callTool(_ req: [String: Any]) async -> (Int, [String: Any]) {
        guard let name = req["name"] as? String else {
            return (400, ["ok": false, "code": "bad_request", "error": "name is required"])
        }
        guard let tool = tools.tools[name] else {
            let names = tools.listing.compactMap { $0["name"] as? String }
            return (404, ["ok": false, "code": "unknown_tool",
                          "error": "no tool '\(name)'; tools: \(names.isEmpty ? "none" : names.joined(separator: ", "))"])
        }
        let args = req["arguments"] as? [String: Any] ?? [:]
        if req["arguments"] != nil, !(req["arguments"] is [String: Any]) {
            return (400, ["ok": false, "code": "bad_arguments", "error": "arguments must be a JSON object"])
        }
        let problems = ToolRegistry.validate(args, for: tool)
        if !problems.isEmpty {
            return (400, ["ok": false, "code": "bad_arguments", "error": problems.joined(separator: "; ")])
        }
        if !tool.readOnly {
            guard req["instanceId"] is String else {
                return (400, ["ok": false, "code": "bad_request", "instanceId": instanceId,
                              "error": "instanceId is required for \(name); get it from GET /tools or /health"])
            }
            if let stale = staleInstance(req["instanceId"]) { return (409, stale) }
        }
        // Serialized with /act: a tool call never lands in the middle of a UI step.
        let out = await enqueue { [self] () -> (Int, [String: Any]) in
            if !tool.readOnly, let why = writeRefusal(name) {
                return (409, ["ok": false, "code": inBackground ? "background" : "locked", "error": why])
            }
            if tool.readOnly {
                do { return (200, ["ok": true, "result": Self.jsonSafe(try await tool.handler(AgentToolArguments(raw: args)))]) }
                catch { return (200, ["ok": false, "code": "failed", "error": "\(error)"]) }
            }
            events.observe(source: "person")
            events.agentActing = true
            defer { events.agentActing = false }
            var result: (Int, [String: Any])
            do { result = (200, ["ok": true, "result": Self.jsonSafe(try await tool.handler(AgentToolArguments(raw: args)))]) }
            catch { result = (200, ["ok": false, "code": "failed", "error": "\(error)"]) }
            events.record(source: "agent", kind: "tool", label: name, value: args,
                          previous: result.1["ok"] as? Bool == true ? nil : result.1["error"])
            await ActionExecutor.settle()
            await inspector.readWebPages()
            events.observe(source: "agent")
            return result
        }
        var body = out.1
        body["instanceId"] = instanceId
        return (out.0, body)
    }

    private static func jsonSafe(_ value: Any) -> Any {
        if value is () { return NSNull() }
        return JSONSerialization.isValidJSONObject([value]) ? value : "\(value)"
    }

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
            await inspector.readWebPages()
            await events.lookForChanges()
            var s = inspector.snapshot(options)
            s["instanceId"] = instanceId
            s["eventSeq"] = events.seq
            return (200, s)

        case ("GET", "/tools"):
            return (200, ["instanceId": instanceId, "bundleId": Bundle.main.bundleIdentifier ?? "", "eventSeq": events.seq,
                          "tools": tools.listing])

        case ("POST", "/tools/call"):
            guard let req = json else { return (400, ["ok": false, "code": "bad_request", "error": "body must be a JSON object"]) }
            return await callTool(req)

        case ("POST", "/query"), ("GET", "/query"):
            guard let q = json else { return (400, ["error": "body must be a JSON object"]) }
            await inspector.readWebPages()
            let r = inspector.query(id: q["id"] as? String, type: q["type"] as? String,
                                    labelContains: q["labelContains"] as? String, within: q["within"] as? String,
                                    includeOffPage: q["offPage"] as? Bool ?? false)
            return (r["error"] == nil ? 200 : 400, r)

        case ("POST", "/act"):
            guard let req = json, let targetId = req["targetId"] as? String, let action = req["action"] as? String else {
                return (400, ["ok": false, "error": "targetId and action are required"])
            }
            if let stale = staleInstance(req["instanceId"]) { return (409, stale) }
            if inBackground {
                return (409, ["ok": false, "code": "background", "error": "the app is in the background; bring it to the foreground first"])
            }
            return (200, await enqueue { [self] in await act(targetId: targetId, action: action, value: req["value"]) })

        case ("GET", "/events"):
            let since = Int(param("since") ?? "") ?? 0
            let wait = TimeInterval(param("wait") ?? "") ?? 0
            return (200, await events.events(since: since, wait: wait, seen: Int(param("seen") ?? "") ?? since))

        case ("GET", "/html"):
            return (200, ["pages": await WebContent.html()])

        case ("GET", "/health"):
            return (200, ["ok": true, "instanceId": instanceId, "bundleId": Bundle.main.bundleIdentifier ?? "",
                          "foreground": !inBackground])

        default:
            return (404, ["error": "unknown route \(method) \(path)"])
        }
    }

    // MARK: - Act

    /// /act and tool calls run strictly one after another (a step may be waiting for a person).
    private func enqueue<T>(_ work: @escaping @MainActor () async -> T) async -> T {
        let previous = actQueue
        let task = Task { () -> T in
            await previous?.value
            return await work()
        }
        actQueue = Task { _ = await task.value }
        return await task.value
    }

    private func act(targetId: String, action: String, value: Any?) async -> [String: Any] {
        // Anything the person did before this call is theirs, not the agent's.
        await inspector.readWebPages(settle: false)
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
                        try await ActionExecutor.perform(action, on: target, value: value)
                    }
                } catch let e { error = "\(e)" }
            }
        }
        await ActionExecutor.settle()
        await inspector.readWebPages()
        events.observe(source: "agent")
        var out: [String: Any] = ["ok": error == nil, "snapshot": inspector.snapshot()]
        out["error"] = error ?? NSNull()
        out["eventSeq"] = events.seq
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
        // `submit` works on any field of a web form; listing it on each one would only cost tokens.
        if !actions.contains(action), !(action == "submit" && target is WebElement) {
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
