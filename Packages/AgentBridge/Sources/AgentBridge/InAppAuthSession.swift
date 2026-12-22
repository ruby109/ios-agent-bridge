#if DEBUG
import AuthenticationServices
import UIKit
import WebKit

/// ASWebAuthenticationSession shows its page in another process, where the bridge can't reach it.
/// Once installed, sessions load the same URL in a WKWebView inside the app and hand the redirect to the app's own completion handler.
/// This is a stand-in for the system sheet: no passkeys, no cookies shared with Safari, and identity providers that reject embedded web views won't work.
@MainActor
enum InAppAuthSession {
    private final class Request: NSObject {
        let url: URL
        let isCallback: (URL) -> Bool
        let completion: ASWebAuthenticationSession.CompletionHandler
        weak var page: AuthPageViewController?

        init(url: URL, isCallback: @escaping (URL) -> Bool, completion: @escaping ASWebAuthenticationSession.CompletionHandler) {
            self.url = url
            self.isCallback = isCallback
            self.completion = completion
        }
    }

    private static var requestKey: UInt8 = 0
    private static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true
        captureInit("initWithURL:callbackURLScheme:completionHandler:") { callback in
            let scheme = (callback as? String)?.lowercased()
            return { scheme != nil && $0.scheme?.lowercased() == scheme }
        }
        if #available(iOS 17.4, *) {
            captureInit("initWithURL:callback:completionHandler:") { callback in
                let callback = callback as? ASWebAuthenticationSession.Callback
                return { callback?.matchesURL($0) ?? false }
            }
        }
        let start: @convention(block) (ASWebAuthenticationSession) -> Bool = { session in
            MainActor.assumeIsolated { present(session) }
        }
        replace("start", with: start)
        let cancel: @convention(block) (ASWebAuthenticationSession) -> Void = { session in
            MainActor.assumeIsolated { request(of: session)?.page?.dismiss(animated: true) }
        }
        replace("cancel", with: cancel)
    }

    private static func request(of session: ASWebAuthenticationSession) -> Request? {
        objc_getAssociatedObject(session, &requestKey) as? Request
    }

    private static func replace(_ selector: String, with block: Any) {
        guard let method = class_getInstanceMethod(ASWebAuthenticationSession.self, NSSelectorFromString(selector)) else { return }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    /// Records the arguments of an initializer and then runs it.
    /// Objects cross as raw pointers, because `init` consumes self and returns it retained, which Swift blocks can't express.
    private static func captureInit(_ name: String, matcher: @escaping (AnyObject?) -> (URL) -> Bool) {
        let selector = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(ASWebAuthenticationSession.self, selector) else { return }
        typealias Init = @convention(c) (UnsafeRawPointer, Selector, UnsafeRawPointer, UnsafeRawPointer?, UnsafeRawPointer) -> UnsafeRawPointer?
        typealias Handler = @convention(block) (NSURL?, NSError?) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Init.self)
        let block: @convention(block) (UnsafeRawPointer, UnsafeRawPointer, UnsafeRawPointer?, UnsafeRawPointer) -> UnsafeRawPointer? = {
            this, url, callback, handler in
            // Bridging the block to AnyObject and back copies it, so it outlives the caller's stack frame.
            let completion = unsafeBitCast(Unmanaged<AnyObject>.fromOpaque(handler).takeUnretainedValue().copy() as AnyObject, to: Handler.self)
            let request = Request(url: Unmanaged<NSURL>.fromOpaque(url).takeUnretainedValue() as URL,
                                  isCallback: matcher(callback.map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() }),
                                  completion: { completion($0 as NSURL?, $1 as NSError?) })
            guard let result = original(this, selector, url, callback, handler) else { return nil }
            objc_setAssociatedObject(Unmanaged<AnyObject>.fromOpaque(result).takeUnretainedValue(), &requestKey, request, .OBJC_ASSOCIATION_RETAIN)
            return result
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func present(_ session: ASWebAuthenticationSession) -> Bool {
        guard let request = request(of: session),
              let window = session.presentationContextProvider?.presentationAnchor(for: session) ?? ViewTreeInspector.keyWindow() else { return false }
        let page = AuthPageViewController(url: request.url, ephemeral: session.prefersEphemeralWebBrowserSession,
                                          isCallback: request.isCallback) { url in
            // Holds the session while the page is up, as the system does.
            _ = session
            request.completion(url, url == nil ? ASWebAuthenticationSessionError(.canceledLogin) : nil)
        }
        request.page = page
        let nav = UINavigationController(rootViewController: page)
        nav.isModalInPresentation = true
        // start() is often called while the screen that calls it is still being pushed.
        DispatchQueue.main.async {
            var top = window.rootViewController
            while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
            top?.present(nav, animated: true)
        }
        return true
    }
}

private final class AuthPageViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {
    private let webView: WKWebView
    private let url: URL
    private let isCallback: (URL) -> Bool
    private var finish: ((URL?) -> Void)?

    init(url: URL, ephemeral: Bool, isCallback: @escaping (URL) -> Bool, finish: @escaping (URL?) -> Void) {
        let config = WKWebViewConfiguration()
        if ephemeral { config.websiteDataStore = .nonPersistent() }
        webView = WKWebView(frame: .zero, configuration: config)
        self.url = url
        self.isCallback = isCallback
        self.finish = finish
        super.init(nibName: nil, bundle: nil)
        title = "Web sign-in"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() { view = webView }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(cancel))
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.load(URLRequest(url: url))
    }

    @objc private func cancel() { close(with: nil) }

    private func close(with callback: URL?) {
        guard let finish else { return }
        self.finish = nil
        dismiss(animated: true) { finish(callback) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let target = action.request.url, isCallback(target) else { return decisionHandler(.allow) }
        decisionHandler(.cancel)
        close(with: target)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        webView.load(action.request)
        return nil
    }
}
#endif
