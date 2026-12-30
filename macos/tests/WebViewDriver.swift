import AppKit
import WebKit

// Platform adapter for the Zig E2E runner. It executes an ordered list of DOM
// queries and native events in Cairn's actual WKWebView/shortcut monitor.
// Test accounts, assertions, and lifecycle are owned by the Zig runner.
struct Step: Decodable {
    let kind: String
    let value: String?
    let keyCode: UInt16?
}

// The fixture owns its window and posts no system-wide input. A simulated
// key window keeps AppKit's event routing deterministic in headless CI and
// when the user's actual foreground app declines activation.
final class FixtureWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

@MainActor
final class WebViewDriver: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let webView: QuietWKWebView
    let window: NSWindow
    let keys: EmailFrameKeyMonitor
    let steps: [Step]
    var index = 0
    var started = false
    var observations = [String]()

    init(token: String, steps: [Step]) {
        self.steps = steps
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let encoded = String(data: try! JSONSerialization.data(withJSONObject: token, options: [.fragmentsAllowed]), encoding: .utf8)!
        config.userContentController.addUserScript(WKUserScript(source: "window.cairnDesktopToken = \(encoded); window.__cairnDesktop = {showMenuBarIcon:false};", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = QuietWKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 820), configuration: config)
        window = FixtureWindow(contentRect: webView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = webView
        keys = EmailFrameKeyMonitor(window: window, webView: webView)
        super.init()
        config.userContentController.add(self, name: "cairnApp")
        webView.navigationDelegate = self
    }

    func run(url: URL) {
        window.title = "Cairn isolated UI test"
        window.center()
        window.orderFront(nil)
        window.becomeKey()
        window.makeFirstResponder(webView)
        webView.load(URLRequest(url: url))
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in
            self?.finish(error: "WebView fixture timed out at step \(self?.index ?? -1)")
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any],
              body["action"] as? String == "emailFrameFocus",
              let focused = body["focused"] as? Bool else { return }
        keys.focused = focused
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !started else { return }
        started = true
        advance()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(error: error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(error: error.localizedDescription)
    }

    func finish(error: String? = nil) {
        if let error {
            fputs("\(error)\n", stderr)
        } else {
            let data = try! JSONSerialization.data(withJSONObject: observations)
            print(String(data: data, encoding: .utf8)!)
        }
        keys.stop()
        window.orderOut(nil)
        exit(error == nil ? 0 : 1)
    }

    func advance() {
        guard index < steps.count else { finish(); return }
        let step = steps[index]
        switch step.kind {
        case "wait":
            poll(step.value ?? "false", deadline: Date().addingTimeInterval(10))
        case "eval":
            webView.evaluateJavaScript(step.value ?? "") { [weak self] _, error in
                if let error { self?.finish(error: error.localizedDescription) } else { self?.next() }
            }
        case "observe":
            webView.evaluateJavaScript(step.value ?? "") { [weak self] result, error in
                guard let self else { return }
                if let error { self.finish(error: error.localizedDescription); return }
                self.observations.append(String(describing: result ?? "null"))
                self.next()
            }
        case "key":
            guard let key = step.value, let code = step.keyCode else { finish(error: "Missing key"); return }
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code) else { finish(error: "Could not create key event"); return }
                let unhandled = keys.handle(event)
                if type == .keyDown { observations.append(unhandled == nil ? "intercepted" : "passthrough") }
                if let unhandled {
                    if type == .keyDown { webView.keyDown(with: unhandled) }
                    else { webView.keyUp(with: unhandled) }
                }
            }
            next(after: 0.3)
        case "frame-focus":
            pollFrameFocus(deadline: Date().addingTimeInterval(3))
        default: finish(error: "Unknown fixture step \(step.kind)")
        }
    }

    func pollFrameFocus(deadline: Date) {
        if keys.focused && window.isKeyWindow {
            observations.append("focused")
            next()
        } else if Date() >= deadline {
            finish(error: "Email frame did not report native focus")
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.pollFrameFocus(deadline: deadline) }
        }
    }

    func poll(_ expression: String, deadline: Date) {
        webView.evaluateJavaScript(expression) { [weak self] result, error in
            guard let self else { return }
            if (result as? Bool) == true { self.next(); return }
            if Date() >= deadline {
                self.webView.evaluateJavaScript("JSON.stringify({active:document.activeElement?.outerHTML?.slice(0,300), frame:document.querySelector('iframe.html-frame')?.getBoundingClientRect().toJSON(), documentFocus:document.hasFocus()})") { result, _ in
                    self.finish(error: "Timed out at step \(self.index): \(expression) (\(String(describing: error))); window key: \(self.window.isKeyWindow), app active: \(NSApp.isActive), responder: \(String(describing: self.window.firstResponder)), document: \(String(describing: result))")
                }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.poll(expression, deadline: deadline) }
        }
    }

    func next(after delay: TimeInterval = 0) {
        index += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.advance() }
    }
}

@main
struct WebViewFixture {
    @MainActor static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 4, let url = URL(string: args[1]), url.host == "127.0.0.1", url.scheme == "http" else { exit(2) }
        let steps = try JSONDecoder().decode([Step].self, from: Data(args[3].utf8))
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let driver = WebViewDriver(token: args[2], steps: steps)
        DispatchQueue.main.async { driver.run(url: url) }
        withExtendedLifetime(driver) { app.run() }
    }
}
