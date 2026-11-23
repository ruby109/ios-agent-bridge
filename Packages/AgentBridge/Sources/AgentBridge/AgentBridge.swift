#if DEBUG
import UIKit

/// Entry point. In your app: `#if DEBUG AgentBridge.shared.start() #endif`
@MainActor
public final class AgentBridge {
    public static let shared = AgentBridge()

    private var server: BridgeServer?
    private let inspector = ViewTreeInspector()
    private var exposed: [String: AgentExposable] = [:]

    private init() {}

    public func start(port: UInt16 = 8765) {
        guard server == nil else { return }
        Self.enableAccessibilityRuntime()
        let server = BridgeServer { method, path, body in
            await AgentBridge.shared.handle(method: method, path: path, body: body)
        }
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

    public func stop() { server?.stop(); server = nil }

    public func expose(_ name: String, _ object: AgentExposable) { exposed[name] = object }
    public func unexpose(_ name: String) { exposed[name] = nil }

    func exposedSnapshots() -> [String: Any] { exposed.mapValues { $0.agentSnapshot() } }

    // MARK: - Routing

    private func handle(method: String, path rawPath: String, body: Data) async -> (status: Int, json: Any) {
        let comps = URLComponents(string: rawPath)
        let path = comps?.path ?? rawPath
        let debug = comps?.queryItems?.contains { $0.name == "debug" && $0.value != "0" } ?? false
        let json = (try? JSONSerialization.jsonObject(with: body.isEmpty ? Data("{}".utf8) : body)) as? [String: Any]
        switch (method, path) {
        case ("GET", "/snapshot"), ("POST", "/snapshot"):
            return (200, inspector.snapshot(debug: debug))

        case ("POST", "/query"), ("GET", "/query"):
            guard let q = json else { return (400, ["error": "body must be a JSON object"]) }
            return (200, ["nodes": query(q)])

        case ("POST", "/act"):
            guard let req = json, let targetId = req["targetId"] as? String, let action = req["action"] as? String else {
                return (400, ["ok": false, "error": "targetId and action are required"])
            }
            return (200, await act(targetId: targetId, action: action, value: req["value"]))

        case ("GET", "/health"):
            return (200, ["ok": true])

        default:
            return (404, ["error": "unknown route \(method) \(path)"])
        }
    }

    private func query(_ q: [String: Any]) -> [[String: Any]] {
        let nodes = inspector.snapshot()["nodes"] as? [[String: Any]] ?? []
        let id = q["id"] as? String
        let type = q["type"] as? String
        let needle = (q["labelContains"] as? String)?.lowercased()
        return nodes.filter { n in
            if let id, n["id"] as? String != id { return false }
            if let type, n["type"] as? String != type { return false }
            if let needle, !needle.isEmpty {
                let hay = "\(n["label"] as? String ?? "") \(n["value"] as? String ?? "")".lowercased()
                if !hay.contains(needle) { return false }
            }
            return true
        }
    }

    private func act(targetId: String, action: String, value: Any?) async -> [String: Any] {
        var error: String?
        if let exposedObj = exposed[targetId] {
            do { try await exposedObj.agentAct(action, payload: value as? [String: Any] ?? (value.map { ["value": $0] })) }
            catch { return ["ok": false, "error": "\(error)", "snapshot": inspector.snapshot()] }
        } else {
            // Ids are reassigned on every snapshot; refresh once if the id is unknown or stale.
            var target = inspector.object(for: targetId)
            if target == nil { _ = inspector.snapshot(); target = inspector.object(for: targetId) }
            guard let target else {
                return ["ok": false, "error": "no node with id '\(targetId)'. Call snapshot to get fresh ids.",
                        "snapshot": inspector.snapshot()]
            }
            do { try ActionExecutor.perform(action, on: target, value: value) }
            catch let e { error = "\(e)" }
        }
        await ActionExecutor.settle()
        var out: [String: Any] = ["ok": error == nil, "snapshot": inspector.snapshot()]
        out["error"] = error ?? NSNull()
        return out
    }
}
#endif
