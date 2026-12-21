#if DEBUG
import UIKit

/// App-defined tools for setting up test conditions: debug location, API mocks, feature flags.
/// The agent calls them by name with arguments checked against a JSON Schema, instead of
/// navigating a debug menu. Keep business flows on the UI (`/act`), where they are exercised
/// the way a person would; tools are for what a person would set in the debug menu.
///
///     AgentBridge.shared.registerTool(
///         "set_debug_location",
///         description: "Override the device location. enabled=false clears it.",
///         parameters: [
///             .boolean("enabled", "true to override, false to clear", required: true),
///             .number("latitude", "required when enabled", min: -90, max: 90),
///             .number("longitude", "required when enabled", min: -180, max: 180),
///         ]
///     ) { args in
///         guard args.bool("enabled") == true else { DebugLocation.clear(); return DebugLocation.state }
///         DebugLocation.apply(try args.require("latitude"), try args.require("longitude"))
///         return DebugLocation.state
///     }
///
/// Served by `GET /tools` and `POST /tools/call {name, arguments, instanceId}`.
public struct AgentTool {
    public let name: String
    public let description: String
    public let parameters: [AgentToolParameter]
    /// Read-only tools skip the instance check, locks and the foreground rule.
    public let readOnly: Bool
    let handler: @MainActor (AgentToolArguments) async throws -> Any

    var inputSchema: [String: Any] {
        var props: [String: Any] = [:]
        for p in parameters { props[p.name] = p.schema }
        return ["type": "object", "properties": props,
                "required": parameters.filter(\.required).map(\.name),
                "additionalProperties": false]
    }

    var listing: [String: Any] {
        ["name": name, "description": description, "inputSchema": inputSchema, "readOnly": readOnly]
    }
}

/// One argument of an `AgentTool`. The same definition produces the JSON Schema the agent sees
/// and the checks the bridge runs before the handler, so the two can't drift apart.
public struct AgentToolParameter {
    public enum Kind: Equatable { case string, number, integer, boolean, oneOf([String]) }
    public let name: String
    public let kind: Kind
    public let description: String
    public let required: Bool
    public let minimum: Double?
    public let maximum: Double?

    public static func string(_ name: String, _ description: String, required: Bool = false) -> Self {
        Self(name: name, kind: .string, description: description, required: required, minimum: nil, maximum: nil)
    }
    public static func number(_ name: String, _ description: String, required: Bool = false,
                              min: Double? = nil, max: Double? = nil) -> Self {
        Self(name: name, kind: .number, description: description, required: required, minimum: min, maximum: max)
    }
    public static func integer(_ name: String, _ description: String, required: Bool = false,
                               min: Int? = nil, max: Int? = nil) -> Self {
        Self(name: name, kind: .integer, description: description, required: required,
             minimum: min.map(Double.init), maximum: max.map(Double.init))
    }
    public static func boolean(_ name: String, _ description: String, required: Bool = false) -> Self {
        Self(name: name, kind: .boolean, description: description, required: required, minimum: nil, maximum: nil)
    }
    public static func oneOf(_ name: String, _ values: [String], _ description: String, required: Bool = false) -> Self {
        Self(name: name, kind: .oneOf(values), description: description, required: required, minimum: nil, maximum: nil)
    }

    var schema: [String: Any] {
        var s: [String: Any] = ["description": description]
        switch kind {
        case .string: s["type"] = "string"
        case .number: s["type"] = "number"
        case .integer: s["type"] = "integer"
        case .boolean: s["type"] = "boolean"
        case .oneOf(let values): s["type"] = "string"; s["enum"] = values
        }
        if let minimum { s["minimum"] = minimum }
        if let maximum { s["maximum"] = maximum }
        return s
    }

    /// nil when `value` is acceptable, otherwise why not.
    func check(_ value: Any) -> String? {
        let isBool = (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
        switch kind {
        case .string:
            return value is String ? nil : "\(name) must be a string"
        case .oneOf(let values):
            guard let s = value as? String, values.contains(s) else {
                return "\(name) must be one of: \(values.joined(separator: ", "))"
            }
            return nil
        case .boolean:
            return isBool ? nil : "\(name) must be true or false"
        case .number, .integer:
            guard let n = value as? NSNumber, !isBool else { return "\(name) must be a number" }
            let d = n.doubleValue
            if !d.isFinite { return "\(name) must be a finite number" }
            if kind == .integer, d.rounded() != d { return "\(name) must be a whole number" }
            if let minimum, d < minimum { return "\(name) must be ≥ \(Self.format(minimum)) (got \(Self.format(d)))" }
            if let maximum, d > maximum { return "\(name) must be ≤ \(Self.format(maximum)) (got \(Self.format(d)))" }
            return nil
        }
    }

    private static func format(_ d: Double) -> String { d.rounded() == d ? String(Int(d)) : String(d) }
}

/// Arguments that passed the schema checks.
public struct AgentToolArguments {
    public let raw: [String: Any]

    public func string(_ name: String) -> String? { raw[name] as? String }
    public func bool(_ name: String) -> Bool? { (raw[name] as? NSNumber)?.boolValue }
    public func double(_ name: String) -> Double? { (raw[name] as? NSNumber)?.doubleValue }
    public func int(_ name: String) -> Int? { (raw[name] as? NSNumber)?.intValue }

    /// For arguments that are required only in some cases (e.g. latitude when enabled=true).
    public func require(_ name: String) throws -> Double {
        guard let v = double(name) else { throw AgentToolError("\(name) is required here") }
        return v
    }
    public func require(_ name: String) throws -> String {
        guard let v = string(name) else { throw AgentToolError("\(name) is required here") }
        return v
    }
}

/// Throw from a tool handler to refuse with a message the agent will read.
public struct AgentToolError: Error, CustomStringConvertible {
    public let description: String
    public init(_ message: String) { description = message }
}

/// While a lock is alive, write tools it covers are refused, e.g. while the person has the debug
/// menu open. Keep it in a property; it is released when the property is set to nil or the owner goes away.
@MainActor
public final class AgentToolLock {
    let reason: String
    let tools: Set<String>?
    init(reason: String, tools: Set<String>?) { self.reason = reason; self.tools = tools }
    func covers(_ tool: String) -> Bool { tools?.contains(tool) ?? true }
}

private final class WeakLock { weak var lock: AgentToolLock?; init(_ l: AgentToolLock) { lock = l } }

@MainActor
final class ToolRegistry {
    private(set) var tools: [String: AgentTool] = [:]
    private var order: [String] = []
    private var locks: [WeakLock] = []

    func add(_ tool: AgentTool) {
        if tools[tool.name] == nil { order.append(tool.name) }
        tools[tool.name] = tool
    }
    func remove(_ name: String) { tools[name] = nil; order.removeAll { $0 == name } }
    var listing: [[String: Any]] { order.compactMap { tools[$0]?.listing } }

    func lock(_ reason: String, tools: [String]?) -> AgentToolLock {
        let l = AgentToolLock(reason: reason, tools: tools.map(Set.init))
        locks.removeAll { $0.lock == nil }
        locks.append(WeakLock(l))
        return l
    }

    func lockReason(for tool: String) -> String? {
        locks.removeAll { $0.lock == nil }
        return locks.compactMap(\.lock).first { $0.covers(tool) }?.reason
    }

    /// Schema checks: unknown keys, missing required, types, ranges, enums. Returns every problem at once.
    static func validate(_ args: [String: Any], for tool: AgentTool) -> [String] {
        var problems: [String] = []
        let known = Dictionary(uniqueKeysWithValues: tool.parameters.map { ($0.name, $0) })
        for key in args.keys.sorted() where known[key] == nil {
            let names = tool.parameters.map(\.name).joined(separator: ", ")
            problems.append("unknown argument '\(key)' (takes: \(names.isEmpty ? "nothing" : names))")
        }
        for p in tool.parameters {
            guard let v = args[p.name], !(v is NSNull) else {
                if p.required { problems.append("\(p.name) is required") }
                continue
            }
            if let why = p.check(v) { problems.append(why) }
        }
        return problems
    }
}
#endif
