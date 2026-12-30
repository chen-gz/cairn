import AppKit
import WebKit

final class QuietWKWebView: WKWebView {
    override func cancelOperation(_ sender: Any?) {
        // Silence macOS NSBeep when Esc is handled in JS inside focused inputs.
    }

    override func noResponder(for eventSelector: Selector) {
        // Avoid system error beeps on unhandled key commands (e.g. Esc / custom shortcuts).
    }
}

/// Routes keyboard shortcuts from sandboxed email frames to Cairn's main page.
final class EmailFrameKeyMonitor {
    let window: NSWindow
    let webView: WKWebView
    var focused = false
    private var monitor: Any?
    private var replaying = false

    init(window: NSWindow, webView: WKWebView) {
        self.window = window
        self.webView = webView
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    /// Return nil when the main page will handle the key asynchronously.
    func handle(_ event: NSEvent) -> NSEvent? {
        guard focused, !replaying,
              event.window === window,
              window.isKeyWindow,
              let responder = window.firstResponder as? NSView,
              responder === webView || responder.isDescendant(of: webView)
        else { return event }

        let modifiers = event.modifierFlags
        let characters = event.charactersIgnoringModifiers ?? ""
        // Leave native editing and system shortcuts (including Cmd+C) to WebKit.
        if modifiers.contains(.option) { return event }
        if modifiers.contains(.command) && characters.lowercased() != "k" { return event }
        if modifiers.contains(.control) && !["h", "l", "k"].contains(characters.lowercased()) { return event }

        let specialKeys: [UInt16: String] = [
            36: "Enter", 53: "Escape", 125: "ArrowDown", 126: "ArrowUp"
        ]
        let key = specialKeys[event.keyCode] ?? characters
        guard !key.isEmpty else { return event }
        let code: String
        if specialKeys[event.keyCode] != nil {
            code = key
        } else if key.count == 1, key.lowercased().range(of: "^[a-z]$", options: .regularExpression) != nil {
            code = "Key" + key.uppercased()
        } else {
            code = ""
        }
        let detail: [String: Any] = [
            "type": event.type == .keyDown ? "keydown" : "keyup",
            "key": key, "code": code,
            "metaKey": modifiers.contains(.command),
            "ctrlKey": modifiers.contains(.control),
            "shiftKey": modifiers.contains(.shift),
            "altKey": false,
            "repeat": event.type == .keyDown && event.isARepeat
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: detail),
              let json = String(data: data, encoding: .utf8) else { return event }

        webView.evaluateJavaScript("window.__cairnHandleEmailFrameKey?.(\(json)) ?? false") { [weak self] result, _ in
            guard let self, (result as? Bool) != true, self.window.isKeyWindow else { return }
            // Replay only keys which the main page did not consume.
            self.replaying = true
            NSApp.sendEvent(event)
            self.replaying = false
        }
        return nil
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}
