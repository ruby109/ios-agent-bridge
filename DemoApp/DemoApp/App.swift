import UIKit
import SwiftUI
#if DEBUG && !NO_AGENT_BRIDGE
import AgentBridge
#endif

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        #if DEBUG && !NO_AGENT_BRIDGE
        AgentBridge.shared.start(port: 8765, inAppWebAuth: ProcessInfo.processInfo.arguments.contains("-session"))
        AgentBridge.shared.expose("session", Session.shared)
        DebugTools.register()
        #endif
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = SceneDelegate.self
        return config
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let ws = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: ws)
        let args = ProcessInfo.processInfo.arguments
        let root = args.contains("-web") ? WebLoginViewController() : args.contains("-session") ? AuthSessionViewController() : LoginViewController()
        window.rootViewController = UINavigationController(rootViewController: root)
        window.makeKeyAndVisible()
        self.window = window
    }
}

/// Tiny app state exposed to the agent via AgentExposable.
final class Session: ObservableObject {
    static let shared = Session()
    @Published var email = ""
    @Published var loginCount = 0
}

#if DEBUG && !NO_AGENT_BRIDGE
extension Session: AgentExposable {
    func agentSnapshot() -> [String: Any] { ["email": email, "loginCount": loginCount] }
    func agentAct(_ action: String, payload: [String: Any]?) async throws {
        if action == "reset" { await MainActor.run { email = ""; loginCount = 0 } }
    }
}
#endif
