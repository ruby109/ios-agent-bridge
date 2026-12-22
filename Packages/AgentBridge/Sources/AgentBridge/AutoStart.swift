#if DEBUG
import UIKit

/// Entry point for the injected-dylib build (approach B). The C constructor in
/// `Injection/constructor.c` calls this before `main`, so UIKit isn't up yet:
/// we only register for didFinishLaunching and start the bridge from there.
///
/// Environment (pass with `SIMCTL_CHILD_` prefix through simctl):
///   AGENT_BRIDGE_PORT=8765      listening port
///   AGENT_BRIDGE_DISABLE=1      load but don't start
///   AGENT_BRIDGE_IN_APP_WEB_AUTH=1   show ASWebAuthenticationSession pages in an in-app web view
@_cdecl("agentbridge_autostart")
public func agentbridge_autostart() {
    let env = ProcessInfo.processInfo.environment
    if env["AGENT_BRIDGE_DISABLE"] == "1" { return }
    let port = UInt16(env["AGENT_BRIDGE_PORT"] ?? "") ?? 8765
    // Fires once per process; start() ignores repeat calls anyway.
    _ = NotificationCenter.default.addObserver(
        forName: UIApplication.didFinishLaunchingNotification, object: nil, queue: .main
    ) { _ in
        MainActor.assumeIsolated {
            print("[AgentBridge] injected into \(Bundle.main.bundleIdentifier ?? "?")")
            AgentBridge.shared.start(port: port, inAppWebAuth: env["AGENT_BRIDGE_IN_APP_WEB_AUTH"] == "1")
        }
    }
}
#endif
