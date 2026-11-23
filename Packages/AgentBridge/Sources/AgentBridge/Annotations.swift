import UIKit
import SwiftUI
#if DEBUG
import Accessibility
#endif

// Agent annotations. The public API exists in every configuration so app code needs no
// `#if DEBUG`; in Release builds everything here is a no-op.
//
// SwiftUI annotations are stored as accessibility custom content under `agent.*` keys, so an
// app that does NOT link AgentBridge (dylib injection) can opt in with plain SwiftUI:
//     .accessibilityCustomContent(Text(verbatim: "agent.confirm"), Text(verbatim: "Deletes the account"))

public enum AgentKey {
    public static let confirm = "agent.confirm"   // a person must approve agent actions on this element
    public static let hidden = "agent.hidden"     // leave out of snapshot / query entirely
    public static let secret = "agent.secret"     // report the value as "[redacted]"
    public static let source = "agent.source"     // "File.swift:42", shown with ?sources=1
}

// MARK: - UIKit

public extension UIView {
    /// When set, agent actions on this view (or inside it) need a person's approval; the text says what happens.
    var agentConfirm: String? {
        get { annotation(AgentKey.confirm) as? String }
        set { setAnnotation(AgentKey.confirm, newValue) }
    }
    /// Exclude this view and its subtree from the agent's view.
    var agentHidden: Bool {
        get { annotation(AgentKey.hidden) as? Bool ?? false }
        set { setAnnotation(AgentKey.hidden, newValue ? true : nil) }
    }
    /// Report this view's value as "[redacted]".
    var agentSecret: Bool {
        get { annotation(AgentKey.secret) as? Bool ?? false }
        set { setAnnotation(AgentKey.secret, newValue ? true : nil) }
    }
    /// Record where this view is created, e.g. `button.agentMarkSource()`.
    @discardableResult
    func agentMarkSource(file: String = #fileID, line: Int = #line) -> Self {
        setAnnotation(AgentKey.source, "\(file):\(line)")
        return self
    }
    var agentSource: String? { annotation(AgentKey.source) as? String }

    private func annotation(_ key: String) -> Any? {
        #if DEBUG
        return AnnotationStore.get(self, key)
        #else
        return nil
        #endif
    }
    private func setAnnotation(_ key: String, _ value: Any?) {
        #if DEBUG
        AnnotationStore.set(self, key, value)
        #endif
    }
}

/// UIKit views with behaviour that isn't a standard control (gesture-driven views, canvases...)
/// can expose named actions. `value` is the `value` field of the /act request.
public protocol AgentActionable: AnyObject {
    var agentActionNames: [String] { get }
    func agentPerform(_ action: String, value: Any?) throws
}

// MARK: - SwiftUI

public extension View {
    /// Agent actions on this element need a person's approval.
    func agentConfirm(_ text: String, file: String = #fileID, line: Int = #line) -> some View {
        modifier(AgentContent(pairs: [(AgentKey.confirm, text), (AgentKey.source, "\(file):\(line)")]))
    }
    func agentHidden() -> some View { modifier(AgentContent(pairs: [(AgentKey.hidden, "1")])) }
    func agentSecret() -> some View { modifier(AgentContent(pairs: [(AgentKey.secret, "1")])) }
    func agentSource(file: String = #fileID, line: Int = #line) -> some View {
        modifier(AgentContent(pairs: [(AgentKey.source, "\(file):\(line)")]))
    }
    /// A named action the agent can call: `/act {"targetId":…, "action":"rate", "value":"4"}`.
    /// Implemented as an accessibility custom action, so VoiceOver users get it too in Debug builds.
    func agentAction(_ name: String, perform: @escaping (_ value: String?) -> Void) -> some View {
        modifier(AgentActionModifier(name: name, perform: perform))
    }
}

struct AgentContent: ViewModifier {
    let pairs: [(String, String)]
    func body(content: Content) -> some View {
        #if DEBUG
        pairs.reduce(AnyView(content)) { view, pair in
            AnyView(view.accessibilityCustomContent(Text(verbatim: pair.0), Text(verbatim: pair.1)))
        }
        #else
        content
        #endif
    }
}

struct AgentActionModifier: ViewModifier {
    let name: String
    let perform: (String?) -> Void
    func body(content: Content) -> some View {
        #if DEBUG
        content.accessibilityAction(named: Text(verbatim: name)) { perform(AgentActionContext.value) }
        #else
        content
        #endif
    }
}

/// The `value` of the /act request currently being performed (read by `agentAction` handlers).
public enum AgentActionContext {
    nonisolated(unsafe) public internal(set) static var value: String?
}

#if DEBUG
import ObjectiveC

enum AnnotationStore {
    private static var keys: [String: UnsafeRawPointer] = [:]
    private static func key(_ name: String) -> UnsafeRawPointer {
        if let k = keys[name] { return k }
        let k = UnsafeRawPointer(UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1))
        keys[name] = k
        return k
    }
    static func get(_ obj: AnyObject, _ name: String) -> Any? { objc_getAssociatedObject(obj, key(name)) }
    static func set(_ obj: AnyObject, _ name: String, _ value: Any?) {
        objc_setAssociatedObject(obj, key(name), value, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
}

/// Reads annotations from a UIView (associated objects) or an accessibility element (custom content).
struct Annotations {
    var confirm: String?
    var hidden = false
    var secret = false
    var source: String?

    static func of(_ obj: NSObject) -> Annotations {
        var a = Annotations()
        if let v = obj as? UIView {
            a.confirm = v.agentConfirm
            a.hidden = v.agentHidden
            a.secret = v.agentSecret
            a.source = v.agentSource
        }
        // SwiftUI's AX nodes implement the getter without formally conforming to AXCustomContentProvider.
        let sel = NSSelectorFromString("accessibilityCustomContent")
        if obj.responds(to: sel), let content = obj.value(forKey: "accessibilityCustomContent") as? [AXCustomContent] {
            for c in content {
                switch c.label {
                case AgentKey.confirm: a.confirm = c.value
                case AgentKey.hidden: a.hidden = true
                case AgentKey.secret: a.secret = true
                case AgentKey.source: a.source = a.source ?? c.value
                default: break
                }
            }
        }
        return a
    }
}
#endif
