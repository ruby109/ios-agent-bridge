import AuthenticationServices
import UIKit

/// Launch argument `-session`: an ASWebAuthenticationSession whose page redirects to the callback scheme, for testing `inAppWebAuth`.
final class AuthSessionViewController: UIViewController, ASWebAuthenticationPresentationContextProviding {
    private let result = UILabel()
    private var session: ASWebAuthenticationSession?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Auth Session"
        view.backgroundColor = .systemBackground
        result.frame = CGRect(x: 24, y: 200, width: 340, height: 60)
        result.numberOfLines = 0
        view.addSubview(result)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard session == nil else { return }
        let page = "data:text/html,<title>Consent</title><a href='demo-app://callback?code=42'>Allow</a>"
        session = ASWebAuthenticationSession(url: URL(string: page.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)!)!,
                                             callbackURLScheme: "demo-app") { [weak self] url, error in
            self?.result.text = url.map { "Callback: \($0.absoluteString)" } ?? "Error: \((error as NSError?)?.code ?? 0)"
        }
        session?.presentationContextProvider = self
        session?.start()
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { view.window ?? ASPresentationAnchor() }
}
