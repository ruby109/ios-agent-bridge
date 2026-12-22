import UIKit
import SwiftUI
#if !NO_AGENT_BRIDGE
import AgentBridge
#endif

final class LoginViewController: UIViewController {
    private let email = UITextField()
    private let password = UITextField()
    private let remember = UISwitch()
    private let errorLabel = UILabel()
    private let loginButton = UIButton(type: .system)

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Login"
        view.backgroundColor = .systemBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "Settings", style: .plain, target: self, action: #selector(openSettings))
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "Debug", style: .plain, target: self, action: #selector(openDebug))

        email.placeholder = "Email"
        email.accessibilityIdentifier = "email_input"
        email.borderStyle = .roundedRect
        email.keyboardType = .emailAddress
        email.autocapitalizationType = .none

        password.placeholder = "Password"
        password.accessibilityIdentifier = "password_input"
        password.borderStyle = .roundedRect
        password.isSecureTextEntry = true

        let code = UITextField()
        code.placeholder = "One-time code"
        code.borderStyle = .roundedRect
        code.textContentType = .oneTimeCode   // redacted by default

        let rememberLabel = UILabel()
        rememberLabel.text = "Remember me"
        let rememberRow = UIStackView(arrangedSubviews: [rememberLabel, remember])

        errorLabel.textColor = .systemRed
        errorLabel.numberOfLines = 0

        loginButton.setTitle("登录", for: .normal)
        loginButton.accessibilityIdentifier = "login_btn"
        loginButton.addTarget(self, action: #selector(login), for: .touchUpInside)

        let forgot = UIButton(type: .system)
        forgot.setTitle("Forgot password?", for: .normal)
        forgot.addTarget(self, action: #selector(sendReset), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [email, password, code, rememberRow, loginButton, errorLabel, forgot])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 40),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
        ])
    }

    @objc private func login() {
        let mock = DebugSettings.shared.mock(for: "login")
        if mock == .failure {
            errorLabel.text = "Server error (mocked)"
            return
        }
        guard let e = email.text, e.contains("@"), mock == .success || (password.text ?? "").count >= 4 else {
            errorLabel.text = "Invalid email or password"
            return
        }
        errorLabel.text = nil
        Session.shared.email = e
        Session.shared.loginCount += 1
        let home = UIHostingController(rootView: HomeView(email: e))
        home.title = "Home"
        navigationController?.pushViewController(home, animated: true)
    }

    /// Answers late, like a request would: nobody is touching the screen when it changes.
    @objc private func sendReset() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.errorLabel.text = "Reset link sent" }
    }

    @objc private func openDebug() {
        navigationController?.pushViewController(DebugMenuViewController(style: .insetGrouped), animated: true)
    }

    @objc private func openSettings() {
        navigationController?.pushViewController(SettingsViewController(style: .insetGrouped), animated: true)
    }
}

struct HomeView: View {
    let email: String
    @State private var notifications = true
    @State private var search = ""
    @State private var selected: String?
    @State private var showAlert = false
    @State private var rating = 0
    @State private var deleted = false
    @State private var favorites = Set<String>()
    private let items = (1...30).map { "Item \($0)" }

    var body: some View {
        List {
            Section {
                Text("Welcome, \(email)")
                Toggle("Notifications", isOn: $notifications)
                TextField("Search items", text: $search)
                if let selected { Text("Selected: \(selected)") }
                Button("Show alert") { showAlert = true }
                    .agentSource()
                Text("Rating: \(rating)")
                    .agentAction("rate") { value in rating = Int(value ?? "") ?? rating }
                Text("Favorites: \(favorites.count)")
                Text("Debug token: abc123")
                    .agentHidden()
                Button("Delete account", role: .destructive) { deleted = true }
                    .agentConfirm("Permanently deletes this account")
                if deleted { Text("Account deleted") }
            }
            Section("Items") {
                ForEach(items.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }, id: \.self) { item in
                    Button(item) { selected = item }
                        .swipeActions { Button("Favorite") { favorites.insert(item) } }
                }
            }
        }
        .alert("Hello from SwiftUI", isPresented: $showAlert) {
            Button("OK", role: .cancel) {}
        }
    }
}

final class SettingsViewController: UITableViewController, UIPickerViewDataSource, UIPickerViewDelegate {
    private var options = (1...40).map { "Option \($0)" }
    private var enabled = Set<String>()
    private let regions = ["Asia", "Europe", "Americas", "Africa", "Oceania"]
    private let status = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Settings"
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "c")
        tableView.tableHeaderView = makeHeader()
    }

    private func makeHeader() -> UIView {
        let sizeLabel = UILabel(); sizeLabel.text = "Text size"
        let size = UISegmentedControl(items: ["Small", "Medium", "Large"])
        size.selectedSegmentIndex = 1
        let sizeRow = UIStackView(arrangedSubviews: [sizeLabel, size])

        let regionLabel = UILabel(); regionLabel.text = "Region"
        let region = UIPickerView()
        region.dataSource = self; region.delegate = self
        region.heightAnchor.constraint(equalToConstant: 100).isActive = true
        let regionRow = UIStackView(arrangedSubviews: [regionLabel, region])

        let rating = StarRatingView()
        let wipe = UIButton(type: .system)
        wipe.setTitle("Delete all data", for: .normal)
        wipe.role = .destructive
        wipe.addTarget(self, action: #selector(deleteAll), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [sizeRow, regionRow, rating, wipe, status])
        stack.axis = .vertical
        stack.spacing = 8
        stack.isLayoutMarginsRelativeArrangement = true
        stack.layoutMargins = UIEdgeInsets(top: 8, left: 20, bottom: 8, right: 20)
        stack.frame = CGRect(x: 0, y: 0, width: 0, height: stack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height)
        return stack
    }

    @objc private func deleteAll() {
        enabled.removeAll()
        status.text = "All data deleted"
        tableView.reloadData()
    }

    func numberOfComponents(in pickerView: UIPickerView) -> Int { 1 }
    func pickerView(_ p: UIPickerView, numberOfRowsInComponent c: Int) -> Int { regions.count }
    func pickerView(_ p: UIPickerView, titleForRow row: Int, forComponent c: Int) -> String? { regions[row] }
    func pickerView(_ p: UIPickerView, didSelectRow row: Int, inComponent c: Int) { status.text = "Region: \(regions[row])" }

    override func tableView(_ tv: UITableView, numberOfRowsInSection s: Int) -> Int { options.count }
    override func tableView(_ tv: UITableView, cellForRowAt ip: IndexPath) -> UITableViewCell {
        let cell = tv.dequeueReusableCell(withIdentifier: "c", for: ip)
        var c = cell.defaultContentConfiguration()
        c.text = options[ip.row]
        c.secondaryText = enabled.contains(options[ip.row]) ? "enabled" : nil
        cell.contentConfiguration = c
        return cell
    }
    override func tableView(_ tv: UITableView, didSelectRowAt ip: IndexPath) {
        let o = options[ip.row]
        if enabled.contains(o) { enabled.remove(o) } else { enabled.insert(o) }
        tv.reloadRows(at: [ip], with: .none)
    }
    override func tableView(_ tv: UITableView, trailingSwipeActionsConfigurationForRowAt ip: IndexPath) -> UISwipeActionsConfiguration? {
        let delete = UIContextualAction(style: .destructive, title: "Delete") { [weak self] _, _, done in
            self?.options.remove(at: ip.row)
            tv.deleteRows(at: [ip], with: .automatic)
            done(true)
        }
        return UISwipeActionsConfiguration(actions: [delete])
    }
}

/// A gesture-driven control with no UIControl semantics: tapping sets 1-5 stars.
final class StarRatingView: UIView {
    private(set) var stars = 0 { didSet { label.text = "Stars: \(stars)"; accessibilityValue = "\(stars)" } }
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.text = "Stars: 0"
        label.frame = CGRect(x: 0, y: 0, width: 200, height: 30)
        addSubview(label)
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        accessibilityLabel = "Star rating"
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        stars = min(5, Int(g.location(in: self).x / 40) + 1)
    }
    fileprivate func set(_ n: Int) { stars = max(0, min(5, n)) }
}

#if !NO_AGENT_BRIDGE
extension StarRatingView: AgentActionable {
    var agentActionNames: [String] { ["rate"] }
    func agentPerform(_ action: String, value: Any?) throws {
        guard let n = Int("\(value ?? "")") else { throw NSError(domain: "rate", code: 1, userInfo: [NSLocalizedDescriptionKey: "rate needs 0-5"]) }
        set(n)
    }
}
#endif
