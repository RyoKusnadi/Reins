import AppKit
import Foundation
import WebKit

@MainActor
final class ReinsAppDelegate: NSObject, NSApplicationDelegate, WKUIDelegate, NSWindowDelegate {
    private let targetURL: URL
    private var window: NSWindow?
    private var webView: WKWebView?

    init(targetURL: URL) {
        self.targetURL = targetURL
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1180, height: 820), configuration: config)
        view.uiDelegate = self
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

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    @available(macOS 12.0, *)
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        let host = origin.host.lowercased()
        if origin.protocol.lowercased() == "http" && (host == "127.0.0.1" || host == "localhost") {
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

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = ReinsAppDelegate(targetURL: resolveTargetURL())
    app.delegate = delegate
    app.run()
}
