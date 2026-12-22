#if DEBUG
import UIKit
import WebKit

/// Stands in for a DOM element in the id table. The element itself stays in the page.
/// `document` identifies the page load the key belongs to, so a key never resolves on a later page.
final class WebElement: NSObject {
    weak var webView: WKWebView?
    let document: String
    let key: Int
    /// The DOM id.
    var accessibilityIdentifier: String?

    init(webView: WKWebView, document: String, key: Int, frame: CGRect) {
        self.webView = webView
        self.document = document
        self.key = key
        super.init()
        accessibilityFrame = frame
    }
}

/// What one WKWebView currently shows.
struct WebPage {
    /// The page did not answer: still starting up, or its JS is blocked (e.g. by an alert()).
    static let unavailable = WebPage(document: "", title: "", location: "", nodes: [], isAvailable: false)

    var document: String
    var title: String
    /// Host and path only: OAuth pages carry codes and tokens in the query and fragment.
    var location: String
    var nodes: [[String: Any]]
    var isAvailable = true
}

/// Reads and drives page content by running JavaScript in the page's process.
/// The script lives in its own content world: it shares the DOM with the page but not its globals, and the page's CSP doesn't apply.
@MainActor
enum WebContent {
    private static let world = WKContentWorld.world(name: "AgentBridge")

    static func visibleWebViews() -> [WKWebView] {
        var found: [WKWebView] = []
        func rec(_ view: UIView) {
            guard !view.isHidden, view.alpha > 0.01 else { return }
            if let web = view as? WKWebView { found.append(web); return }
            view.subviews.forEach(rec)
        }
        for window in ViewTreeInspector.visibleWindows() {
            let modal = ViewTreeInspector.topmostPresented(in: window)
            rec(modal.map { $0.presentationController?.containerView ?? $0.view } ?? window)
        }
        return found
    }

    /// A page load goes over the network, so it gets a longer limit than a UIKit transition.
    static func waitUntilLoaded() async {
        for _ in 0..<80 {
            guard visibleWebViews().contains(where: \.isLoading) else { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// `settle: false` reads the page as it is now, without waiting for it to stop changing.
    static func readVisiblePages(settle: Bool = true) async -> [ObjectIdentifier: WebPage] {
        var pages: [ObjectIdentifier: WebPage] = [:]
        for web in visibleWebViews() { pages[ObjectIdentifier(web)] = await read(web, settle: settle) }
        return pages
    }

    private static func read(_ web: WKWebView, settle: Bool) async -> WebPage {
        var reply: Any?
        // A navigation during the read destroys the script's context and fails the call at once; the next page can be read.
        // A timeout on a page that stayed put means the page is blocked, so trying again is pointless.
        for _ in 0..<3 {
            await waitUntilLoaded()
            let started = Date(), url = web.url
            if case .success(let value) = await call((settle ? "await agent().settled(); " : "") + "return agent().read()", [:], in: web, timeout: 4) {
                reply = value
                break
            }
            if Date().timeIntervalSince(started) >= 4, !web.isLoading, web.url == url { break }
        }
        guard let page = reply as? [String: Any] else { return .unavailable }
        return WebPage(document: page["document"] as? String ?? "", title: page["title"] as? String ?? "",
                       location: page["location"] as? String ?? "", nodes: page["nodes"] as? [[String: Any]] ?? [])
    }

    /// Markup of the visible pages, for working out why a page doesn't react. Field values typed by the user are not part of it.
    static func html() async -> [String] {
        var pages: [String] = []
        for web in visibleWebViews() {
            if case .success(let html) = await call("return document.documentElement.outerHTML", [:], in: web, timeout: 4) { pages.append(html as? String ?? "") }
        }
        return pages
    }

    static func perform(_ action: String, on el: WebElement, value: String) async throws {
        guard let web = el.webView else { throw ActionError("the web view is gone") }
        let args: [String: Any] = ["doc": el.document, "key": el.key, "action": action, "value": value]
        switch await call("return agent().act(doc, key, action, value)", args, in: web, timeout: 3) {
        case .success(let result):
            if let message = result as? String { throw ActionError(message) }
        case .failure(let error):
            throw error
        }
    }

    /// Runs `body` with the helper script installed. Bounded by `timeout`, because a page blocked on alert() never answers.
    private static func call(_ body: String, _ args: [String: Any], in web: WKWebView,
                             timeout: TimeInterval) async -> Result<Any?, Error> {
        await withCheckedContinuation { cont in
            var finished = false
            func finish(_ result: Result<Any?, Error>) {
                guard !finished else { return }
                finished = true
                cont.resume(returning: result)
            }
            web.callAsyncJavaScript(script + body, arguments: args, in: nil, in: world) { result in
                finish(result.map { $0 }.mapError { $0 as Error })
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                finish(.failure(ActionError("the page did not respond (it may be loading or showing an alert)")))
            }
        }
    }

    private static let script = #"""
    function agent() {
      if (window.__agentBridge) return window.__agentBridge;
      const documentId = Math.random().toString(36).slice(2);
      const keys = new WeakMap(), elements = new Map();
      let nextKey = 1;
      const keyFor = (el) => {
        let k = keys.get(el);
        if (!k) { k = nextKey++; keys.set(el, k); elements.set(k, new WeakRef(el)); }
        return k;
      };

      const squash = (s) => (s || "").replace(/[\s\u200b\ufeff]+/g, " ").trim();
      const clip = (s, n = 300) => (s.length > n ? s.slice(0, n) + "…" : s);
      const tagOf = (el) => el.localName;
      const styleOf = (el) => el.ownerDocument.defaultView.getComputedStyle(el);
      const childrenOf = (el) => {
        if (el.shadowRoot) return el.shadowRoot.childNodes;
        if (tagOf(el) === "slot") {
          const assigned = el.assignedNodes({ flatten: true });
          if (assigned.length) return assigned;
        }
        return el.childNodes;
      };

      const TEXT_INPUTS = new Set(["text", "email", "password", "search", "tel", "url", "number", "date", "time",
        "datetime-local", "month", "week", "color"]);
      const BUTTON_INPUTS = new Set(["submit", "button", "reset", "image", "file"]);
      const TAP_ROLES = new Set(["button", "tab", "menuitem", "option", "treeitem"]);

      function kindOf(el) {
        const tag = tagOf(el), role = el.getAttribute("role");
        if (tag === "input") {
          if (el.type === "checkbox") return "switch";
          if (el.type === "radio") return "radio";
          if (el.type === "range") return "slider";
          if (BUTTON_INPUTS.has(el.type)) return "button";
          return TEXT_INPUTS.has(el.type) ? "textField" : null;
        }
        if (tag === "textarea") return "textView";
        if (tag === "select") return "select";
        if (el.isContentEditable && !(el.parentElement && el.parentElement.isContentEditable)) return "textView";
        if (role === "checkbox" || role === "switch") return "switch";
        if (role === "radio") return "radio";
        if (tag === "button" || tag === "summary" || TAP_ROLES.has(role)) return "button";
        if (role === "link" || (tag === "a" && el.hasAttribute("href"))) return "link";
        if (el.hasAttribute("onclick")) return "button";
        return null;
      }

      function textOf(node) {
        if (node.nodeType === 3) return node.data;
        if (node.nodeType !== 1 || ["script", "style", "noscript", "template"].includes(tagOf(node))) return "";
        const s = styleOf(node);
        if (s.display === "none" || s.visibility === "hidden") return "";
        if (tagOf(node) === "img") return node.alt || "";
        if (tagOf(node) === "select" || tagOf(node) === "textarea") return "";
        let out = node.getAttribute("aria-label") || "";
        if (!out) for (const c of childrenOf(node)) out += textOf(c);
        return s.display.startsWith("inline") ? out : ` ${out} `;
      }

      function nameOf(el, kind) {
        const refs = (el.getAttribute("aria-labelledby") || "").split(/\s+/).filter(Boolean)
          .map((id) => el.getRootNode().getElementById(id)).filter(Boolean).map((e) => squash(e.textContent)).join(" ");
        if (refs) return refs;
        const aria = squash(el.getAttribute("aria-label"));
        if (aria) return aria;
        const labels = squash([...(el.labels || [])].map(textOf).join(" "));
        if (labels) return labels;
        if (tagOf(el) === "input" && kind === "button") {
          return squash(el.value || el.alt) || { submit: "Submit", reset: "Reset", file: "Choose file" }[el.type] || "";
        }
        const own = kind === "button" || kind === "link" || kind === "switch" || kind === "radio" ? squash(textOf(el)) : "";
        return own || squash(el.getAttribute("placeholder")) || squash(el.title) || el.name || "";
      }

      function valueOf(el, kind) {
        const tag = tagOf(el);
        if (kind === "switch" || kind === "radio") {
          const on = tag === "input" ? el.checked : el.getAttribute("aria-checked") === "true";
          return on ? "on" : "off";
        }
        if (kind === "select") return squash(el.selectedOptions[0] && el.selectedOptions[0].text);
        if (kind === "textField" || kind === "textView" || kind === "slider") {
          const v = "value" in el ? el.value : el.textContent;
          // One-time codes are often plain text fields; they are credentials all the same.
          const secret = el.type === "password" || /password|one-time-code/.test(el.autocomplete || "")
            || styleOf(el).webkitTextSecurity !== "none";
          return v && secret ? "[redacted]" : clip(v || "");
        }
        return "";
      }

      const ACTIONS = {
        textField: ["setText", "clear", "tap"], textView: ["setText", "clear"], switch: ["toggle"], radio: ["tap"],
        slider: ["setValue"], select: ["select"], button: ["tap"], link: ["tap"],
      };

      function read() {
        const nodes = [];
        const vw = window.innerWidth, vh = window.innerHeight;

        // `clip` is the visible part of the enclosing iframe, `dx`/`dy` its offset, both in top-page coordinates.
        function visit(root, dx, dy, clipRect) {
          const place = (r) => ({ left: r.left + dx, top: r.top + dy, right: r.right + dx, bottom: r.bottom + dy });
          const shown = (r) => r.right > r.left && r.bottom > r.top && r.right > clipRect.left && r.left < clipRect.right
            && r.bottom > clipRect.top && r.top < clipRect.bottom;
          const push = (node, r) => nodes.push({ ...node, rect: [r.left, r.top, r.right - r.left, r.bottom - r.top] });

          let run = "", runRect = null, runType = "text";
          const flush = () => {
            const label = clip(squash(run));
            if (label && runRect) push({ type: runType, label }, runRect);
            run = ""; runRect = null;
          };
          const addText = (node) => {
            if (!node.data.trim()) { run += " "; return; }
            const range = node.ownerDocument.createRange();
            range.selectNodeContents(node);
            const r = place(range.getBoundingClientRect());
            if (!shown(r)) return;
            run += node.data;
            runRect = runRect || r;
          };

          function walk(node, visible) {
            if (node.nodeType === 3) { if (visible) addText(node); return; }
            if (node.nodeType !== 1) return;
            const el = node, tag = tagOf(el);
            if (["script", "style", "noscript", "template", "head", "svg"].includes(tag)) return;
            if (tag === "br") { run += " "; return; }
            const style = styleOf(el);
            if (style.display === "none" || el.getAttribute("aria-hidden") === "true" || el.inert) return;
            visible = style.visibility === "visible";
            const kind = kindOf(el);
            // Styled checkboxes hide the real input and draw their label instead.
            const isCheck = tag === "input" && (kind === "switch" || kind === "radio");
            if (style.opacity === "0" && !isCheck) return;

            if (kind) {
              flush();
              let r = place(el.getBoundingClientRect());
              if (isCheck && (style.opacity === "0" || !visible || r.right - r.left < 2) && el.labels && el.labels[0]) {
                r = place(el.labels[0].getBoundingClientRect());
                visible = true;
              }
              if (!visible || !shown(r)) return;
              const out = { type: kind, label: clip(nameOf(el, kind)), value: valueOf(el, kind), key: keyFor(el),
                enabled: !(el.matches(":disabled") || el.getAttribute("aria-disabled") === "true"), actions: ACTIONS[kind] };
              if (el.id) out.id = el.id;
              if (kind === "select") out.items = [...el.options].slice(0, 30).map((o) => squash(o.text));
              push(out, r);
              return;
            }

            if (tag === "iframe") {
              flush();
              const r = place(el.getBoundingClientRect());
              if (!visible || !shown(r)) return;
              let inner = null;
              try { inner = el.contentDocument; } catch (_) {}
              if (inner && inner.body) {
                visit(inner.body, r.left + el.clientLeft, r.top + el.clientTop, {
                  left: Math.max(r.left, clipRect.left), top: Math.max(r.top, clipRect.top),
                  right: Math.min(r.right, clipRect.right), bottom: Math.min(r.bottom, clipRect.bottom) });
              } else {
                push({ type: "text", label: `[cross-origin iframe, not readable] ${squash(el.title)}`.trim() }, r);
              }
              return;
            }
            if (tag === "img") {
              const r = place(el.getBoundingClientRect());
              if (visible && squash(el.alt) && shown(r)) { flush(); push({ type: "image", label: clip(squash(el.alt)) }, r); }
              return;
            }
            // Its text is already the name of the control it labels.
            if (tag === "label" && el.control && kindOf(el.control) && !el.contains(el.control)) return;

            const block = !style.display.startsWith("inline") && style.display !== "contents";
            const heading = /^h[1-6]$/.test(tag) || el.getAttribute("role") === "heading";
            const outer = runType;
            if (block || heading) flush();
            if (heading) runType = "header";
            const wrapped = tag === "label" && el.control && kindOf(el.control) ? el.control : null;
            if (wrapped) walk(wrapped, visible);
            else for (const c of childrenOf(el)) walk(c, visible);
            if (block || heading) flush();
            runType = outer;
          }
          walk(root, true);
          flush();
        }
        if (document.body) visit(document.body, 0, 0, { left: 0, top: 0, right: vw, bottom: vh });
        return { document: documentId, title: document.title, location: location.host + location.pathname, nodes };
      }

      function edit(el, text) {
        const win = el.ownerDocument.defaultView;
        el.focus();
        if ("value" in el) {
          el.value = text;
          if (el.value !== text) return `the field rejected the value (type=${el.type})`;
        } else {
          el.textContent = text;
        }
        el.dispatchEvent(new win.InputEvent("input", { bubbles: true, composed: true, inputType: "insertReplacementText", data: text }));
        el.dispatchEvent(new win.Event("change", { bubbles: true }));
        return null;
      }

      // The browser refuses to submit an invalid form and says why only in a native bubble, outside the DOM.
      function blockedBy(form) {
        const bad = !form.noValidate && [...form.elements].find((f) => f.willValidate && !f.validity.valid);
        return bad ? `form not submitted, "${nameOf(bad, kindOf(bad))}": ${bad.validationMessage}` : null;
      }

      function act(doc, key, action, value) {
        const el = doc === documentId && elements.get(key) && elements.get(key).deref();
        if (!el || !el.isConnected) return "the page changed; use the ids from the new snapshot";
        const win = el.ownerDocument.defaultView, kind = kindOf(el);
        if (el.matches(":disabled")) return "element is disabled";
        if (action === "setText" || action === "clear" || (action === "setValue" && kind === "slider")) {
          if (!["textField", "textView", "slider"].includes(kind)) return `action '${action}' not supported on ${kind}`;
          if (el.readOnly) return "field is read-only";
          return edit(el, action === "clear" ? "" : value);
        }
        if (action === "select" && kind === "select") {
          const options = [...el.options];
          const hit = options.find((o) => squash(o.text) === value) || options.find((o) => o.value === value);
          if (!hit) return `no option '${value}'`;
          el.value = hit.value;
          el.selectedIndex = options.indexOf(hit);
          el.dispatchEvent(new win.Event("input", { bubbles: true }));
          el.dispatchEvent(new win.Event("change", { bubbles: true }));
          return null;
        }
        if (action === "submit") {
          if (!el.form) return "element is not in a form";
          setTimeout(() => el.form.requestSubmit(), 30);
          return blockedBy(el.form);
        }
        if (action === "tap" || action === "toggle" || action === "activate") {
          el.scrollIntoView({ block: "nearest", inline: "nearest" });
          if (kind === "textField" || kind === "textView") { el.focus(); return null; }
          // Deferred past this call's reply, which a handler calling alert() would otherwise hold up.
          setTimeout(() => {
            const r = el.getBoundingClientRect();
            const at = { bubbles: true, cancelable: true, composed: true, view: win, button: 0,
              clientX: r.left + r.width / 2, clientY: r.top + r.height / 2 };
            const touch = { ...at, pointerId: 1, pointerType: "touch", isPrimary: true };
            el.dispatchEvent(new win.PointerEvent("pointerdown", { ...touch, buttons: 1 }));
            el.dispatchEvent(new win.MouseEvent("mousedown", { ...at, buttons: 1 }));
            el.dispatchEvent(new win.PointerEvent("pointerup", touch));
            el.dispatchEvent(new win.MouseEvent("mouseup", at));
            el.click();
          }, 30);
          return el.form && ["submit", "image"].includes(el.type) && !el.formNoValidate ? blockedBy(el.form) : null;
        }
        return `action '${action}' not supported on ${kind}`;
      }

      // Sign-in pages often build or animate in their form after the load event.
      // Resolves once the DOM has been still for a moment, or after a limit for pages that never are.
      function settled() {
        return new Promise((resolve) => {
          const started = Date.now();
          let last = started;
          const observer = new MutationObserver(() => { last = Date.now(); });
          observer.observe(document, { subtree: true, childList: true, attributes: true, characterData: true });
          const animating = () => document.getAnimations().some((a) => a.playState === "running"
            && Number.isFinite(a.effect.getComputedTiming().endTime));
          const timer = setInterval(() => {
            const now = Date.now();
            if (now - started < 2000 && (now - last < 250 || animating())) return;
            clearInterval(timer);
            observer.disconnect();
            resolve();
          }, 50);
        });
      }

      return (window.__agentBridge = { read, act, settled });
    }

    """#
}
#endif
