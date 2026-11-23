import UIKit
import SwiftUI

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

        email.placeholder = "Email"
        email.accessibilityIdentifier = "email_input"
        email.borderStyle = .roundedRect
        email.keyboardType = .emailAddress
        email.autocapitalizationType = .none

        password.placeholder = "Password"
        password.accessibilityIdentifier = "password_input"
        password.borderStyle = .roundedRect
        password.isSecureTextEntry = true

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

        let stack = UIStackView(arrangedSubviews: [email, password, rememberRow, loginButton, errorLabel, forgot])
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
        guard let e = email.text, e.contains("@"), (password.text ?? "").count >= 4 else {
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
    private let items = (1...30).map { "Item \($0)" }

    var body: some View {
        List {
            Section {
                Text("Welcome, \(email)")
                Toggle("Notifications", isOn: $notifications)
                TextField("Search items", text: $search)
                if let selected { Text("Selected: \(selected)") }
                Button("Show alert") { showAlert = true }
            }
            Section("Items") {
                ForEach(items.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }, id: \.self) { item in
                    Button(item) { selected = item }
                }
            }
        }
        .alert("Hello from SwiftUI", isPresented: $showAlert) {
            Button("OK", role: .cancel) {}
        }
    }
}

final class SettingsViewController: UITableViewController {
    private var flags = Array(repeating: false, count: 40)
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Settings"
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "c")
    }
    override func tableView(_ tv: UITableView, numberOfRowsInSection s: Int) -> Int { 40 }
    override func tableView(_ tv: UITableView, cellForRowAt ip: IndexPath) -> UITableViewCell {
        let cell = tv.dequeueReusableCell(withIdentifier: "c", for: ip)
        var c = cell.defaultContentConfiguration()
        c.text = "Option \(ip.row + 1)"
        c.secondaryText = flags[ip.row] ? "enabled" : nil
        cell.contentConfiguration = c
        return cell
    }
    override func tableView(_ tv: UITableView, didSelectRowAt ip: IndexPath) {
        flags[ip.row].toggle()
        tv.reloadRows(at: [ip], with: .none)
    }
}
