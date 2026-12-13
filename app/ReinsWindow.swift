import AppKit
import Foundation
import WebKit

@MainActor
final class ReinsAppDelegate: NSObject, NSApplicationDelegate, WKUIDelegate, WKNavigationDelegate, NSWindowDelegate, WKScriptMessageHandlerWithReply {
    private let targetURL: URL
    private let nonce: String
    private var window: NSWindow?
    private var webView: WKWebView?

    init(targetURL: URL, nonce: String) {
        self.targetURL = targetURL
        self.nonce = nonce
        super.init()
    }

    private func matchesTargetOrigin(scheme: String?, host: String?, port: Int?) -> Bool {
        guard let targetHost = targetURL.host?.lowercased(),
              let targetScheme = targetURL.scheme?.lowercased(),
              let s = scheme?.lowercased(),
              let h = host?.lowercased() else {
            return false
        }
        let expectedPort = targetURL.port ?? (targetScheme == "https" ? 443 : 80)
        let actualPort = port ?? (s == "https" ? 443 : 80)
        return s == targetScheme && h == targetHost && actualPort == expectedPort
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        if !nonce.isEmpty {
            let script = WKUserScript(
                source: "window.__REINS_NONCE__ = \"\(nonce)\";",
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
            config.userContentController.addUserScript(script)
        }
        config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "reinsPickFolder")
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1180, height: 820), configuration: config)
        view.uiDelegate = self
        view.navigationDelegate = self
        self.webView = view

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Reins Workshop"
        win.center()
        win.contentView = view
        win.delegate = self
        win.makeKeyAndOrderFront(nil)
        self.window = win

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        view.load(URLRequest(url: targetURL))
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        let origin = message.frameInfo.securityOrigin
        guard message.name == "reinsPickFolder",
              message.frameInfo.isMainFrame,
              matchesTargetOrigin(scheme: origin.protocol, host: origin.host, port: Int(origin.port)),
              let win = window else {
            replyHandler(nil, nil)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "Choose"
        panel.message = "Pick your project's git folder."
        panel.beginSheetModal(for: win) { response in
            if response == .OK, let url = panel.url {
                replyHandler(url.path, nil)
            } else {
                replyHandler(nil, nil)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        if let url = navigationAction.request.url,
           matchesTargetOrigin(scheme: url.scheme, host: url.host, port: url.port) {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }

    @available(macOS 12.0, *)
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        if matchesTargetOrigin(scheme: origin.protocol, host: origin.host, port: Int(origin.port)) {
            decisionHandler(.grant)
        } else {
            decisionHandler(.deny)
        }
    }
}

func resolveTargetURL() -> URL {
    let args = CommandLine.arguments
    if let idx = args.firstIndex(of: "--url"), idx + 1 < args.count {
        if let u = URL(string: args[idx + 1]) {
            return u
        }
    }
    if let env = ProcessInfo.processInfo.environment["REINS_APP_URL"], let u = URL(string: env) {
        return u
    }
    return URL(string: "http://127.0.0.1:7420")!
}

func resolveHexNonce() -> String {
    let env = ProcessInfo.processInfo.environment
    var fromFile: String? = nil
    if let path = env["REINS_APP_NONCE_FILE"] {
        fromFile = try? String(contentsOfFile: path, encoding: .utf8)
    }
    guard let raw = fromFile ?? env["REINS_APP_NONCE"] else {
        return ""
    }
    let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let isHex = !clean.isEmpty && clean.unicodeScalars.allSatisfy {
        ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0)
    }
    return isHex ? clean : ""
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = ReinsAppDelegate(targetURL: resolveTargetURL(), nonce: resolveHexNonce())
    app.delegate = delegate
    app.run()
}
