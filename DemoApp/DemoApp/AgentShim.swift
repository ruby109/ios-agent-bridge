#if NO_AGENT_BRIDGE
import SwiftUI

// DemoAppPlain doesn't link AgentBridge. These shims use the raw `agent.*` accessibility custom
// content convention the injected bridge reads, proving annotations work without linking.
extension View {
    func agentConfirm(_ text: String) -> some View {
        accessibilityCustomContent(Text(verbatim: "agent.confirm"), Text(verbatim: text))
    }
    func agentHidden() -> some View { accessibilityCustomContent(Text(verbatim: "agent.hidden"), Text(verbatim: "1")) }
    func agentSource(file: String = #fileID, line: Int = #line) -> some View {
        accessibilityCustomContent(Text(verbatim: "agent.source"), Text(verbatim: "\(file):\(line)"))
    }
    func agentAction(_ name: String, perform: @escaping (String?) -> Void) -> some View {
        accessibilityAction(named: Text(verbatim: name)) { perform(nil) }   // no value channel without the module
    }
}
#endif
