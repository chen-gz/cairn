import AppKit
import Foundation
import UserNotifications
import WebKit

private let defaultPort: UInt16 = 3579
private let host = "127.0.0.1"

private struct EmailListResponse: Decodable {
    let total: Int
    let unread: Int
    let emails: [EmailSummary]
}

private struct EmailSummary: Decodable {
    let id: UInt64
    let account: String
    let mailbox: String
    let subject: String
    let from: String
    let from_name: String
    let flags: [String]
}

private func formatAccountLabel(_ raw: String) -> String {
    switch raw.lowercased() {
    case "gmail": return "Gmail"
    case "icloud": return "iCloud"
    default: return raw
    }
}

final class EmailNotificationMonitor: NSObject, URLSessionDataDelegate {
    private let baseURL: URL
    private let onUnreadCount: ((Int) -> Void)?
    private let onError: ((String) -> Void)?
    private var session: URLSession?
    private var streamTask: URLSessionDataTask?
    private var sseBuffer = ""
    private var pendingEventName = ""
    private var knownKeys = Set<String>()
    private var didSeedBaseline = false
    private var stopped = false
    private var debounceWork: DispatchWorkItem?
    private var reconnectDelay: TimeInterval = 2.0
    private var checking = false
    private var checkAgain = false
    private let stateQueue = DispatchQueue(label: "com.cairn.desktop.notifications")

    init(baseURL: URL, onUnreadCount: ((Int) -> Void)? = nil, onError: ((String) -> Void)? = nil) {
        self.baseURL = baseURL
        self.onUnreadCount = onUnreadCount
        self.onError = onError
        super.init()
    }

    func start() {
        stateQueue.async {
            guard !self.stopped else { return }
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 0
            cfg.timeoutIntervalForResource = 0
            self.session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
            self.checkForNewEmails()
            self.connectSSE()
        }
    }

    func stop() {
        stateQueue.async {
            self.stopped = true
            self.debounceWork?.cancel()
            self.debounceWork = nil
            self.streamTask?.cancel()
            self.streamTask = nil
            self.session?.invalidateAndCancel()
            self.session = nil
        }
    }

    private func connectSSE() {
        guard !stopped, let session = session else { return }
        let url = baseURL.appendingPathComponent("events")
        var req = URLRequest(url: url)
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        sseBuffer = ""
        pendingEventName = ""
        let task = session.dataTask(with: req)
        streamTask = task
        task.resume()
    }

    private func scheduleReconnect() {
        guard !stopped else { return }
        let delay = reconnectDelay
        reconnectDelay = min(10.0, reconnectDelay * 1.5)
        stateQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.connectSSE()
        }
    }

    private func scheduleCheck() {
        guard !stopped else { return }
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.checkForNewEmails()
        }
        debounceWork = work
        stateQueue.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func checkForNewEmails() {
        guard !stopped else { return }
        if checking {
            checkAgain = true
            return
        }
        checking = true
        guard var comps = URLComponents(url: baseURL.appendingPathComponent("emails"), resolvingAgainstBaseURL: false) else {
            checking = false
            return
        }
        comps.queryItems = [
            URLQueryItem(name: "scope", value: "inboxes"),
            URLQueryItem(name: "limit", value: "40"),
            URLQueryItem(name: "offset", value: "0"),
        ]
        guard let url = comps.url else {
            checking = false
            return
        }
        let task = URLSession.shared.dataTask(with: url) { [weak self] data, resp, err in
            guard let self = self else { return }
            self.stateQueue.async {
                defer {
                    self.checking = false
                    if self.checkAgain && !self.stopped {
                        self.checkAgain = false
                        self.scheduleCheck()
                    }
                }
                guard !self.stopped else { return }
                if let err = err {
                    self.onError?(err.localizedDescription)
                    return
                }
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200, let data = data else {
                    return
                }
                guard let parsed = try? JSONDecoder().decode(EmailListResponse.self, from: data) else {
                    return
                }
                let unreadCount = parsed.unread
                DispatchQueue.main.async {
                    NSApp.dockTile.badgeLabel = unreadCount > 0 ? String(unreadCount) : nil
                    self.onUnreadCount?(unreadCount)
                }

                var newUnread: [EmailSummary] = []
                for m in parsed.emails {
                    let key = "\(m.account):\(m.mailbox):\(m.id)"
                    let isNew = self.knownKeys.insert(key).inserted
                    if self.didSeedBaseline && isNew && !m.flags.contains("\\Seen") {
                        newUnread.append(m)
                    }
                }
                self.didSeedBaseline = true

                if !newUnread.isEmpty {
                    self.deliverNotifications(for: newUnread)
                }
            }
        }
        task.resume()
    }

    private func deliverNotifications(for emails: [EmailSummary]) {
        let center = UNUserNotificationCenter.current()
        let individual = Array(emails.prefix(3))
        for m in individual {
            let content = UNMutableNotificationContent()
            let sender = m.from_name.isEmpty ? (m.from.isEmpty ? "(unknown)" : m.from) : m.from_name
            content.title = sender
            content.subtitle = formatAccountLabel(m.account)
            content.body = m.subject.isEmpty ? "(no subject)" : m.subject
            content.sound = .default
            content.userInfo = [
                "account": m.account,
                "mailbox": m.mailbox,
                "id": m.id,
            ]
            let req = UNNotificationRequest(
                identifier: "cairn-email-\(m.account)-\(m.mailbox)-\(m.id)",
                content: content,
                trigger: nil
            )
            center.add(req, withCompletionHandler: nil)
        }
        if emails.count > 3 {
            let extra = emails.count - 3
            let content = UNMutableNotificationContent()
            content.title = "Cairn"
            content.body = "\(extra) more new email\(extra == 1 ? "" : "s")"
            content.sound = nil
            let req = UNNotificationRequest(
                identifier: "cairn-email-summary-\(Int(Date().timeIntervalSince1970))",
                content: content,
                trigger: nil
            )
            center.add(req, withCompletionHandler: nil)
        }
    }

    // MARK: - URLSessionDataDelegate (SSE stream)

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, http.statusCode == 200 {
            stateQueue.async { self.reconnectDelay = 2.0 }
            completionHandler(.allow)
        } else {
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let chunk = String(data: data, encoding: .utf8) else { return }
        stateQueue.async {
            guard !self.stopped else { return }
            self.sseBuffer.append(chunk)
            while let nl = self.sseBuffer.firstIndex(of: "\n") {
                var line = String(self.sseBuffer[..<nl])
                self.sseBuffer.removeSubrange(...nl)
                if line.hasSuffix("\r") { line.removeLast() }
                if line.hasPrefix("event:") {
                    self.pendingEventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                } else if line.isEmpty {
                    if self.pendingEventName == "change" {
                        self.scheduleCheck()
                    }
                    self.pendingEventName = ""
                }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        stateQueue.async {
            if !self.stopped {
                self.scheduleReconnect()
            }
        }
    }
}

private let showMenuBarIconKey = "showMenuBarIcon"

final class QuietWKWebView: WKWebView {
    override func cancelOperation(_ sender: Any?) {
        // Silence macOS NSBeep when Esc is handled in JS inside focused inputs.
    }

    override func noResponder(for eventSelector: Selector) {
        // Avoid system error beeps on unhandled key commands (e.g. Esc / custom shortcuts).
    }
}

final class CairnAppDelegate: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, UNUserNotificationCenterDelegate {
    private var window: NSWindow!
    private var webView: WKWebView!
    private var serverProcess: Process?
    private var serverOrigin: URL!
    private var serverPort: UInt16 = defaultPort
    private var notificationMonitor: EmailNotificationMonitor?
    private var pendingOpenEmail: [String: Any]?
    private var webViewLoaded = false
    private var statusItem: NSStatusItem?
    private var statusSummaryItem: NSMenuItem?
    private var statusSyncItem: NSMenuItem?
    private var statusToggleItem: NSMenuItem?
    private var appMenuToggleItem: NSMenuItem?
    private var lastUnreadCount = 0
    private var syncingFromMenu = false

    private var showMenuBarIcon: Bool {
        get {
            if UserDefaults.standard.object(forKey: showMenuBarIconKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: showMenuBarIconKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: showMenuBarIconKey)
            applyMenuBarVisibility()
            syncDesktopSettingsToWebView()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupNotifications()
        setupMenus()
        setupWindow()
        applyMenuBarVisibility()
        bootServerAndLoad()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        notificationMonitor?.stop()
        notificationMonitor = nil
        if let proc = serverProcess, proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(1.5)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
    }

    private func setupNotifications() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func setupWindow() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let ucc = config.userContentController
        ucc.add(self, name: "cairnApp")
        let initVal = showMenuBarIcon ? "true" : "false"
        let script = WKUserScript(
            source: "window.__cairnDesktop = { showMenuBarIcon: \(initVal) };",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        ucc.addUserScript(script)

        webView = QuietWKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.setValue(false, forKey: "drawsBackground")

        let rect = NSRect(x: 0, y: 0, width: 1280, height: 820)
        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Cairn"
        window.minSize = NSSize(width: 760, height: 500)
        window.contentView = webView
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("CairnMainWindow")
        if !window.setFrameUsingName("CairnMainWindow") {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setupMenus() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Cairn", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let menuBarToggle = appMenu.addItem(withTitle: "Show Menu Bar Icon", action: #selector(toggleMenuBarIcon), keyEquivalent: "")
        menuBarToggle.state = showMenuBarIcon ? .on : .off
        appMenuToggleItem = menuBarToggle
        appMenu.addItem(withTitle: "Send Test Notification", action: #selector(sendTestNotification), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Cairn", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Cairn", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit menu (required for Cmd+C / Cmd+V / Cmd+X / Cmd+A / Cmd+Z in WKWebView)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // View menu
        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(withTitle: "Reload", action: #selector(reloadPage), keyEquivalent: "r")
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: "Actual Size", action: #selector(resetZoom), keyEquivalent: "0")
        viewMenu.addItem(withTitle: "Zoom In", action: #selector(zoomIn), keyEquivalent: "=")
        viewMenu.addItem(withTitle: "Zoom Out", action: #selector(zoomOut), keyEquivalent: "-")
        viewMenu.addItem(.separator())
        let fullScreen = viewMenu.addItem(withTitle: "Toggle Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        // Window menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    private func makeMenuBarTemplateIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setFill()
            func stone(y: CGFloat, w: CGFloat, h: CGFloat) {
                let rect = NSRect(x: (18 - w) / 2, y: y, width: w, height: h)
                NSBezierPath(roundedRect: rect, xRadius: h / 2, yRadius: h / 2).fill()
            }
            // Three stacked stones matching Cairn's mark (y-up).
            stone(y: 3.0, w: 13.0, h: 3.4)
            stone(y: 7.4, w: 9.2, h: 3.1)
            stone(y: 11.5, w: 5.8, h: 2.8)
            return true
        }
        img.isTemplate = true
        return img
    }

    private func applyMenuBarVisibility() {
        appMenuToggleItem?.state = showMenuBarIcon ? .on : .off
        statusToggleItem?.state = showMenuBarIcon ? .on : .off

        if showMenuBarIcon {
            if statusItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                if let button = item.button {
                    button.image = makeMenuBarTemplateIcon()
                    button.imagePosition = .imageLeading
                    button.toolTip = "Cairn"
                }

                let menu = NSMenu()
                let summary = NSMenuItem(title: "No unread emails", action: nil, keyEquivalent: "")
                summary.isEnabled = false
                menu.addItem(summary)
                statusSummaryItem = summary

                menu.addItem(.separator())
                menu.addItem(withTitle: "Open Cairn", action: #selector(openMainWindow), keyEquivalent: "")
                let syncItem = menu.addItem(withTitle: "Sync Now", action: #selector(syncFromStatusBar), keyEquivalent: "")
                statusSyncItem = syncItem
                menu.addItem(withTitle: "Send Test Notification", action: #selector(sendTestNotification), keyEquivalent: "")

                menu.addItem(.separator())
                let toggleItem = menu.addItem(withTitle: "Show Menu Bar Icon", action: #selector(toggleMenuBarIcon), keyEquivalent: "")
                toggleItem.state = .on
                statusToggleItem = toggleItem
                menu.addItem(withTitle: "Quit Cairn", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

                item.menu = menu
                statusItem = item
            }
            updateMenuBarBadge(lastUnreadCount)
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
            statusSummaryItem = nil
            statusSyncItem = nil
            statusToggleItem = nil
        }
    }

    private func updateMenuBarBadge(_ unread: Int) {
        lastUnreadCount = unread
        if let button = statusItem?.button {
            button.title = unread > 0 ? " \(unread)" : ""
        }
        statusSummaryItem?.title = unread > 0 ? "All Inboxes: \(unread) unread" : "No unread emails"
    }

    private func syncDesktopSettingsToWebView() {
        let enabled = showMenuBarIcon ? "true" : "false"
        let js = "window.__cairnDesktop = { showMenuBarIcon: \(enabled) }; window.dispatchEvent(new CustomEvent('cairn:desktop-settings',{detail:{showMenuBarIcon:\(enabled)}}));"
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    @objc private func toggleMenuBarIcon() {
        showMenuBarIcon.toggle()
    }

    @objc private func openMainWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func syncFromStatusBar() {
        guard !syncingFromMenu, let origin = serverOrigin else { return }
        syncingFromMenu = true
        statusSyncItem?.title = "Syncing..."
        statusSyncItem?.isEnabled = false
        var req = URLRequest(url: origin.appendingPathComponent("sync"))
        req.httpMethod = "POST"
        let task = URLSession.shared.dataTask(with: req) { [weak self] _, _, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.syncingFromMenu = false
                self.statusSyncItem?.title = "Sync Now"
                self.statusSyncItem?.isEnabled = true
            }
        }
        task.resume()
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "cairnApp",
              let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
        if action == "setMenuBarIcon", let enabled = body["enabled"] as? Bool {
            DispatchQueue.main.async {
                self.showMenuBarIcon = enabled
            }
        }
    }

    @objc private func sendTestNotification() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, err in
            DispatchQueue.main.async {
                if !granted {
                    let alert = NSAlert()
                    alert.messageText = "Notifications Disabled"
                    alert.informativeText = err?.localizedDescription ?? "Enable notifications for Cairn in System Settings → Notifications."
                    alert.addButton(withTitle: "OK")
                    alert.beginSheetModal(for: self.window, completionHandler: nil)
                    return
                }
                let content = UNMutableNotificationContent()
                content.title = "Cairn"
                content.subtitle = "Notifications Ready"
                content.body = "New inbox emails will appear here."
                content.sound = .default
                let req = UNNotificationRequest(identifier: "cairn-test-\(UUID().uuidString)", content: content, trigger: nil)
                center.add(req, withCompletionHandler: nil)
            }
        }
    }

    @objc private func reloadPage() {
        webView.reload()
    }

    @objc private func zoomIn() {
        webView.pageZoom = min(2.5, webView.pageZoom + 0.1)
    }

    @objc private func zoomOut() {
        webView.pageZoom = max(0.6, webView.pageZoom - 0.1)
    }

    @objc private func resetZoom() {
        webView.pageZoom = 1.0
    }

    private func showLoadingMessage(_ message: String) {
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><style>
          html,body{margin:0;height:100%;display:flex;align-items:center;justify-content:center;
          font-family:-apple-system,BlinkMacSystemFont,sans-serif;font-size:14px;color:#6b7280;
          background:#f6f7f9;}
          @media(prefers-color-scheme:dark){html,body{background:#0f1115;color:#939aa8;}}
        </style></head><body><div>\(message)</div></body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    private func isCairnHealthy(port: UInt16, timeout: TimeInterval = 0.4) -> Bool {
        guard let url = URL(string: "http://\(host):\(port)/health") else { return false }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "GET"
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        let task = URLSession.shared.dataTask(with: req) { _, resp, err in
            if err == nil, let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                ok = true
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + timeout + 0.2)
        return ok
    }

    private func findAvailablePort() -> UInt16 {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return defaultPort }
        defer { Darwin.close(sock) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr(host)
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else { return defaultPort }
        var assigned = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(sock, $0, &len)
            }
        }
        guard nameRes == 0 else { return defaultPort }
        return UInt16(bigEndian: assigned.sin_port)
    }

    private func isPortOpen(_ port: UInt16) -> Bool {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { Darwin.close(sock) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr(host)
        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return res == 0
    }

    private func locateServerBinary() -> URL? {
        if let exeURL = Bundle.main.executableURL {
            let sibling = exeURL.deletingLastPathComponent().appendingPathComponent("cairn-server")
            if FileManager.default.isExecutableFile(atPath: sibling.path) {
                return sibling
            }
        }
        return nil
    }

    private func startNotificationMonitor() {
        notificationMonitor?.stop()
        let monitor = EmailNotificationMonitor(
            baseURL: serverOrigin,
            onUnreadCount: { [weak self] count in
                self?.updateMenuBarBadge(count)
            }
        )
        notificationMonitor = monitor
        monitor.start()
    }

    private func bootServerAndLoad() {
        showLoadingMessage("Starting Cairn...")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            if self.isCairnHealthy(port: defaultPort) {
                self.serverPort = defaultPort
                self.serverOrigin = URL(string: "http://\(host):\(defaultPort)")!
                DispatchQueue.main.async {
                    self.startNotificationMonitor()
                    self.webView.load(URLRequest(url: self.serverOrigin))
                }
                return
            }

            guard let binURL = self.locateServerBinary() else {
                DispatchQueue.main.async {
                    self.showLoadingMessage("Could not find bundled cairn-server binary.")
                }
                return
            }

            let port: UInt16 = self.isPortOpen(defaultPort) ? self.findAvailablePort() : defaultPort
            self.serverPort = port
            self.serverOrigin = URL(string: "http://\(host):\(port)")!

            let proc = Process()
            proc.executableURL = binURL
            proc.arguments = ["--host", host, "--port", String(port)]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                self.serverProcess = proc
            } catch {
                DispatchQueue.main.async {
                    self.showLoadingMessage("Failed to start cairn-server: \(error.localizedDescription)")
                }
                return
            }

            let deadline = Date().addingTimeInterval(6.0)
            while Date() < deadline {
                if !proc.isRunning {
                    DispatchQueue.main.async {
                        self.showLoadingMessage("cairn-server exited unexpectedly (code \(proc.terminationStatus)).")
                    }
                    return
                }
                if self.isCairnHealthy(port: port, timeout: 0.25) {
                    DispatchQueue.main.async {
                        self.startNotificationMonitor()
                        self.webView.load(URLRequest(url: self.serverOrigin))
                    }
                    return
                }
                Thread.sleep(forTimeInterval: 0.1)
            }

            DispatchQueue.main.async {
                self.showLoadingMessage("Timed out waiting for cairn-server on \(host):\(port).")
            }
        }
    }

    private func isLocalURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        return url.host == host && (url.port ?? 80) == Int(serverPort)
    }

    private func dispatchOpenEmail(_ detail: [String: Any]) {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: detail),
              let jsonStr = String(data: jsonData, encoding: .utf8) else { return }
        let js = "window.dispatchEvent(new CustomEvent('cairn:open-email',{detail:\(jsonStr)}));"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        if notification.request.identifier.hasPrefix("cairn-test-") || !window.isVisible || !NSApp.isActive || !window.isKeyWindow {
            completionHandler([.banner, .sound, .list])
        } else {
            completionHandler([.list, .badge])
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let account = info["account"] as? String,
           let mailbox = info["mailbox"] as? String,
           let id = info["id"] {
            let detail: [String: Any] = ["account": account, "mailbox": mailbox, "id": id]
            if webViewLoaded {
                dispatchOpenEmail(detail)
            } else {
                pendingOpenEmail = detail
            }
        }
        completionHandler()
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webViewLoaded = true
        if let detail = pendingOpenEmail {
            pendingOpenEmail = nil
            dispatchOpenEmail(detail)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url {
            if !isLocalURL(url) {
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
                return
            }
        }
        decisionHandler(.allow)
    }

    // MARK: - WKUIDelegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            if isLocalURL(url) {
                webView.load(navigationAction.request)
            } else {
                NSWorkspace.shared.open(url)
            }
        }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = "Cairn"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = "Cairn"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { resp in
            completionHandler(resp == .alertFirstButtonReturn)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let alert = NSAlert()
        alert.messageText = "Cairn"
        alert.informativeText = prompt
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = defaultText ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { resp in
            completionHandler(resp == .alertFirstButtonReturn ? field.stringValue : nil)
        }
    }
}

let app = NSApplication.shared
let delegate = CairnAppDelegate()
app.setActivationPolicy(.regular)
app.delegate = delegate
app.run()
