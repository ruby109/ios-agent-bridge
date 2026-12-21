import UIKit
import CoreLocation
#if DEBUG && !NO_AGENT_BRIDGE
import AgentBridge
#endif

/// Debug settings a tester sets from the debug menu: a location override and canned API responses.
/// The menu and the agent tools both go through these methods, so there is one implementation.
final class DebugSettings {
    static let shared = DebugSettings()

    enum Mock: String, CaseIterable { case live, success, failure }
    static let endpoints = ["login", "items"]

    private(set) var location: CLLocationCoordinate2D?
    private(set) var mocks: [String: Mock] = [:]

    func applyLocation(_ c: CLLocationCoordinate2D) { location = c; changed() }
    func clearLocation() { location = nil; changed() }
    func setMock(_ endpoint: String, _ mock: Mock) { mocks[endpoint] = mock == .live ? nil : mock; changed() }
    func mock(for endpoint: String) -> Mock { mocks[endpoint] ?? .live }

    var state: [String: Any] {
        var loc: [String: Any] = ["enabled": location != nil]
        if let location { loc["latitude"] = location.latitude; loc["longitude"] = location.longitude }
        return ["location": loc,
                "mocks": Dictionary(uniqueKeysWithValues: Self.endpoints.map { ($0, mock(for: $0).rawValue) })]
    }

    static let didChange = Notification.Name("DebugSettingsDidChange")
    private func changed() { NotificationCenter.default.post(name: Self.didChange, object: nil) }
}

#if DEBUG && !NO_AGENT_BRIDGE
/// The debug menu as agent tools. Set-up only: business flows (log in, open an item) stay on the UI.
@MainActor
enum DebugTools {
    static let writeTools = ["set_debug_location", "set_api_mock"]

    static func register() {
        let bridge = AgentBridge.shared
        bridge.registerTool(
            "get_debug_state",
            description: "Current debug settings (location override, API mocks) and which app run they belong to.",
            readOnly: true
        ) { _ in
            DebugSettings.shared.state.merging([
                "bundle_id": Bundle.main.bundleIdentifier ?? "",
                "instance_id": bridge.instanceId,
                "simulator_udid": ProcessInfo.processInfo.environment["SIMULATOR_UDID"] ?? "",
            ]) { a, _ in a }
        }

        bridge.registerTool(
            "set_debug_location",
            description: "Override the device location (e.g. Tokyo Station 35.681, 139.767). enabled=false clears it. "
                + "Returns the location now in effect.",
            parameters: [
                .boolean("enabled", "true to override, false to clear", required: true),
                .number("latitude", "required when enabled", min: -90, max: 90),
                .number("longitude", "required when enabled", min: -180, max: 180),
            ]
        ) { args in
            if args.bool("enabled") == true {
                let c = CLLocationCoordinate2D(latitude: try args.require("latitude"), longitude: try args.require("longitude"))
                DebugSettings.shared.applyLocation(c)
            } else {
                DebugSettings.shared.clearLocation()
            }
            return DebugSettings.shared.state["location"]!
        }

        bridge.registerTool(
            "set_api_mock",
            description: "Answer an API endpoint with a canned response instead of the server. live = no mock. "
                + "login: success/failure decide whether 登录 works whatever the password.",
            parameters: [
                .oneOf("endpoint", DebugSettings.endpoints, "which endpoint", required: true),
                .oneOf("response", DebugSettings.Mock.allCases.map(\.rawValue), "canned response, or live", required: true),
            ]
        ) { args in
            let endpoint: String = try args.require("endpoint")
            DebugSettings.shared.setMock(endpoint, DebugSettings.Mock(rawValue: try args.require("response"))!)
            return DebugSettings.shared.state["mocks"]!
        }
    }
}
#endif

/// The person's debug menu. While it is open, the agent can't change the same settings underneath them.
final class DebugMenuViewController: UITableViewController {
    #if DEBUG && !NO_AGENT_BRIDGE
    private var toolLock: AgentToolLock?
    #endif
    private var observer: NSObjectProtocol?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Debug"
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "c")
        observer = NotificationCenter.default.addObserver(forName: DebugSettings.didChange, object: nil, queue: .main) {
            [weak self] _ in self?.tableView.reloadData()
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        #if DEBUG && !NO_AGENT_BRIDGE
        toolLock = AgentBridge.shared.lockTools("the debug menu is open in the app", tools: DebugTools.writeTools)
        #endif
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        #if DEBUG && !NO_AGENT_BRIDGE
        toolLock = nil
        #endif
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }
    override func tableView(_ tv: UITableView, titleForHeaderInSection s: Int) -> String? { s == 0 ? "Location" : "API mocks" }
    override func tableView(_ tv: UITableView, numberOfRowsInSection s: Int) -> Int { s == 0 ? 2 : DebugSettings.endpoints.count }

    override func tableView(_ tv: UITableView, cellForRowAt ip: IndexPath) -> UITableViewCell {
        let cell = tv.dequeueReusableCell(withIdentifier: "c", for: ip)
        var c = UIListContentConfiguration.valueCell()
        let s = DebugSettings.shared
        if ip.section == 0 {
            if ip.row == 0 {
                c.text = "Override"
                c.secondaryText = s.location.map { String(format: "%.3f, %.3f", $0.latitude, $0.longitude) } ?? "off"
            } else {
                c.text = "Use Tokyo Station"
            }
        } else {
            let e = DebugSettings.endpoints[ip.row]
            c.text = e
            c.secondaryText = s.mock(for: e).rawValue
        }
        cell.contentConfiguration = c
        return cell
    }

    override func tableView(_ tv: UITableView, didSelectRowAt ip: IndexPath) {
        tv.deselectRow(at: ip, animated: true)
        let s = DebugSettings.shared
        if ip.section == 0 {
            if ip.row == 0 { s.clearLocation() } else { s.applyLocation(.init(latitude: 35.681, longitude: 139.767)) }
        } else {
            let e = DebugSettings.endpoints[ip.row]
            let all = DebugSettings.Mock.allCases
            s.setMock(e, all[(all.firstIndex(of: s.mock(for: e))! + 1) % all.count])
        }
    }
}
