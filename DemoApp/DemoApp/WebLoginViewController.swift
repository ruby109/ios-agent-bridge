import UIKit
import SwiftUI
import WebKit

/// OAuth-style sign-in inside a WKWebView (launch argument `-web`): email page → password page → redirect caught by the app.
/// The pages are served locally with a delay and a strict CSP, and use the constructs real sign-in pages do.
final class WebLoginViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {
    private lazy var webView: WKWebView = {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(DemoPages(), forURLScheme: "demo")
        return WKWebView(frame: .zero, configuration: config)
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Web Login"
        view.backgroundColor = .systemBackground
        webView.frame = view.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        webView.uiDelegate = self
        view.addSubview(webView)
        // `-web <url>` opens a real page instead.
        let arg = ProcessInfo.processInfo.arguments.last.flatMap { $0.hasPrefix("https://") ? URL(string: $0) : nil }
        webView.load(URLRequest(url: arg ?? URL(string: "demo://login.example/authorize?state=SECRET_STATE")!))
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url, url.host == "callback" else { return decisionHandler(.allow) }
        decisionHandler(.cancel)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        Session.shared.email = items?.first { $0.name == "email" }?.value ?? ""
        Session.shared.loginCount += 1
        navigationController?.pushViewController(UIHostingController(rootView: HomeView(email: Session.shared.email)), animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = UIAlertController(title: "Page says", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        present(alert, animated: true)
    }
}

private final class DemoPages: NSObject, WKURLSchemeHandler {
    private var stopped = Set<ObjectIdentifier>()

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let url = task.request.url!
        let page = ["/authorize": Self.email, "/password": Self.password, "/frame": Self.frame][url.path] ?? "Not found"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.stopped.remove(ObjectIdentifier(task)) == nil else { return }
            let headers = ["Content-Type": "text/html; charset=utf-8",
                           "Content-Security-Policy": "default-src 'self' demo:; script-src 'nonce-demo'; style-src 'unsafe-inline'"]
            task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
            task.didReceive(Data(page.utf8))
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) { stopped.insert(ObjectIdentifier(task)) }

    private static let head = """
    <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1"><style>
    body{font:17px -apple-system;margin:24px} input,button,select{font:inherit;margin:8px 0} input[type=email],input[type=password]{width:90%}
    .check input{position:absolute;opacity:0} .check span{border:1px solid #888;padding:4px} .gone{display:none}
    iframe{border:0;width:100%;height:60px}</style>
    """

    private static let email = head + """
    <title>Sign in</title><h1>Sign in</h1><p>Use your <b>work</b> account.</p>
    <form id="f"><input type="email" id="i0116" placeholder="Email, phone, or Skype"><div id="err" role="alert"></div>
    <button id="next" disabled>Next</button></form>
    <p class="gone">Hidden text</p><a href="demo://login.example/help">Can’t access your account?</a>
    <div id="host"></div><iframe src="demo://login.example/frame"></iframe>
    <div style="height:900px"></div><p>Footer far below</p>
    <script nonce="demo">
      // Like a React controlled input: the page only learns about values set behind its own `value` accessor.
      const input = document.getElementById("i0116"), next = document.getElementById("next");
      const native = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value");
      let tracked = "", state = "";
      Object.defineProperty(input, "value", { get() { return native.get.call(this); }, set(v) { tracked = v; native.set.call(this, v); } });
      input.addEventListener("input", () => { const v = native.get.call(input); if (v !== tracked) { tracked = state = v; next.disabled = !v; } });
      document.getElementById("f").addEventListener("submit", (e) => {
        e.preventDefault();
        if (!state.includes(".")) { document.getElementById("err").textContent = "Enter a valid email address."; return; }
        location.href = "demo://login.example/password?email=" + encodeURIComponent(state);
      });
      const root = document.getElementById("host").attachShadow({ mode: "open" });
      root.innerHTML = "<button>Sign-in options</button>";
      root.querySelector("button").addEventListener("pointerdown", () => { root.querySelector("button").textContent = "Options opened"; });
    </script>
    """

    private static let password = head + """
    <title>Enter password</title><h1>Enter password</h1>
    <form id="f"><label for="pw">Password</label><br><input type="password" id="pw"><br>
    <label class="check"><input type="checkbox" id="kmsi"><span>Keep me signed in</span></label><br>
    <label>Region <select id="region"><option value="jp">Japan</option><option value="us">United States</option></select></label><br>
    <input type="submit" value="Sign in"></form><button id="why">Why?</button>
    <script nonce="demo">
      const byId = (id) => document.getElementById(id);
      byId("why").onclick = () => alert("Because.");
      byId("f").addEventListener("submit", (e) => {
        e.preventDefault();
        const ok = byId("pw").value === "secret" && byId("kmsi").checked && byId("region").value === "us";
        if (!ok) { alert("Wrong password, region or option"); return; }
        location.href = "demo://callback/?email=" + new URLSearchParams(location.search).get("email");
      });
    </script>
    """

    private static let frame = head + "<body style='margin:0'><button id='in_frame'>Privacy</button><span>Inside a frame</span>"
}
