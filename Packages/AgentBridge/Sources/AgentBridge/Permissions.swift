#if DEBUG
import UIKit

/// One resolved agent action, passed to `AgentBridge.allow` before it runs.
public struct AgentStep: Sendable {
    public let ref: String
    public let type: String
    public let label: String
    public let action: String
    public let value: String?
    /// Set when the element (or an ancestor) is marked with `agentConfirm`, or is destructive by default.
    public let confirm: String?
}

public typealias AgentAllowHandler = @MainActor (AgentStep) async -> Bool

extension AgentBridge {
    /// Default policy: run ordinary steps, and ask the person at the Simulator for steps that need confirmation.
    public static let askPerson: AgentAllowHandler = { step in
        guard let confirm = step.confirm else { return true }
        return await ConfirmPrompt.ask(step: step, reason: confirm)
    }

    /// Deny anything that needs confirmation; run everything else.
    public static let denyConfirmations: AgentAllowHandler = { step in step.confirm == nil }
}

/// Runs `allow` with a timeout. Returns nil when the step may run, or the refusal message.
@MainActor
enum PermissionGate {
    static func check(_ step: AgentStep, allow: AgentAllowHandler?, timeout: TimeInterval) async -> String? {
        guard let allow else {
            if let confirm = step.confirm {
                return "Needs a person: \(confirm). Ask them to do it in the Simulator themselves."
            }
            return nil
        }
        let allowed = await withTimeout(timeout) { await allow(step) } ?? false
        if allowed { return nil }
        if let confirm = step.confirm { return "The person said no to “\(step.label)” (\(confirm))." }
        return "The app refused \(step.action) on \(step.ref)."
    }

    private static func withTimeout(_ seconds: TimeInterval, _ body: @escaping @MainActor () async -> Bool) async -> Bool? {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool?, Never>) in
            var done = false
            func finish(_ v: Bool?) { if !done { done = true; cont.resume(returning: v) } }
            Task { @MainActor in finish(await body()) }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                MainActor.assumeIsolated {
                    if !done { ConfirmPrompt.dismissAll() }
                    finish(nil)
                }
            }
        }
    }
}

/// Window used for confirmation prompts. Never walked by the inspector and never actionable,
/// so an agent cannot approve its own request through the bridge.
final class AgentConfirmWindow: UIWindow {}

@MainActor
enum ConfirmPrompt {
    private static var windows: [AgentConfirmWindow] = []
    private static var pending: [(Bool) -> Void] = []

    static func ask(step: AgentStep, reason: String) async -> Bool {
        guard let scene = ViewTreeInspector.keyWindow()?.windowScene else { return false }
        return await withCheckedContinuation { cont in
            let window = AgentConfirmWindow(windowScene: scene)
            window.windowLevel = .alert + 1
            window.backgroundColor = .clear
            window.rootViewController = UIViewController()
            window.isHidden = false
            windows.append(window)

            var resolved = false
            let finish: (Bool) -> Void = { ok in
                guard !resolved else { return }
                resolved = true
                window.isHidden = true
                windows.removeAll { $0 === window }
                AgentBridge.shared.events.record(source: "person", kind: "confirm", ref: step.ref, type: step.type,
                                                 label: step.label, key: "decision", value: ok ? "allowed" : "denied")
                cont.resume(returning: ok)
            }
            pending.append(finish)

            let what = step.value.map { "\(step.action) “\(step.label)” = \($0)" } ?? "\(step.action) “\(step.label)”"
            let alert = UIAlertController(title: "Agent wants to \(what)", message: reason, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Deny", style: .cancel) { _ in finish(false) })
            alert.addAction(UIAlertAction(title: "Allow", style: .default) { _ in finish(true) })
            window.rootViewController?.present(alert, animated: true)
        }
    }

    static func dismissAll() {
        let all = pending
        pending = []
        all.forEach { $0(false) }
    }

    static func isPromptView(_ view: UIView) -> Bool { view.window is AgentConfirmWindow }
}
#endif
