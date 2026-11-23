#if DEBUG
import Foundation

/// White-box extension point: expose app state (TCA Store, view models, SwiftUI state machines)
/// directly to the agent instead of having it reverse-engineer the UI.
///
///     AgentBridge.shared.expose("cart", cartStore)
///
/// `GET /snapshot` then includes `"exposed": {"cart": <agentSnapshot()>}` and
/// `POST /act {"targetId":"cart","action":"addItem","value":{...}}` calls `agentAct`.
public protocol AgentExposable {
    func agentSnapshot() -> [String: Any]
    func agentAct(_ action: String, payload: [String: Any]?) async throws
}
#endif
