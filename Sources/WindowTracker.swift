import AppKit
import ApplicationServices
import Foundation

/// Universal active-window tracker supporting Antigravity, Codex, Claude, ChatGPT, Cursor,
/// OpenCode, MiniMax Code, DeepSeek, Gemini, Doubao, IDEs, Terminals, Browsers, and any macOS app.
@MainActor
final class WindowTracker {
    var onTargetFrameUpdated: ((CGRect?, String) -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?

    private var timer: Timer?
    private var lastReportedFrame: CGRect?
    private var lastReportedBundleId: String?
    private weak var store: CommandStore?

    private(set) var lastExternalApp: NSRunningApplication?

    /// Built-in recognized AI Agent apps, coding IDEs, and terminals (used when VisibilityMode == .aiAndDevApps)
    private static let knownAIAndDevKeywords: [String] = [
        "antigravity", "codex", "claude", "chatgpt", "openai", "cursor", "windsurf",
        "opencode", "minimax", "deepseek", "gemini", "doubao", "豆包", "trae", "kiro",
        "kimi", "yuanbao", "元宝", "qwen", "tongyi", "poe", "perplexity", "zed",
        "vscode", "visual studio code", "vscodium", "xcode",
        "terminal", "iterm", "warp", "ghostty", "alacritty", "wezterm", "kitty", "hyper"
    ]

    init(store: CommandStore) {
        self.store = store
        setupObservers()
    }

    deinit {
        timer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func start() {
        evaluateActiveApp(NSWorkspace.shared.frontmostApplication)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
    }

    func isSelfApp(_ app: NSRunningApplication?) -> Bool {
        guard let app else { return false }
        return app.bundleIdentifier == Bundle.main.bundleIdentifier
    }

    func isRecognizedAIOrDevApp(_ app: NSRunningApplication?) -> Bool {
        guard let app else { return false }
        if let bid = app.bundleIdentifier, store?.whitelistedBundleIds.contains(bid) == true {
            return true
        }
        let bidLower = (app.bundleIdentifier ?? "").lowercased()
        let nameLower = (app.localizedName ?? "").lowercased()
        return Self.knownAIAndDevKeywords.contains { kw in
            bidLower.contains(kw) || nameLower.contains(kw)
        }
    }

    func detectProfile(for app: NSRunningApplication?) -> AgentProfile {
        guard let app else { return .universal }
        let bid = (app.bundleIdentifier ?? "").lowercased()
        let name = (app.localizedName ?? "").lowercased()

        if bid.contains("antigravity") || name.contains("antigravity") {
            return .antigravity
        }
        if bid.contains("codex") || name.contains("codex") {
            return .codex
        }
        if bid.contains("claude") || name.contains("claude") {
            return .claude
        }
        return .universal
    }

    /// Re-activates the last external target app (used when returning focus after picking a command in the search panel).
    @discardableResult
    func activateTargetAppIfNeeded() -> Bool {
        if let front = NSWorkspace.shared.frontmostApplication, !isSelfApp(front) {
            return false
        }
        if let app = lastExternalApp, !app.isTerminated {
            app.activate(options: [])
            return true
        }
        return false
    }

    /// Returns the focused window frame of the current target app in AppKit screen coordinates (origin bottom-left).
    func currentTargetWindowFrame() -> CGRect? {
        guard AXIsProcessTrusted() else { return nil }
        let targetApp: NSRunningApplication?
        if let front = NSWorkspace.shared.frontmostApplication, !isSelfApp(front) {
            targetApp = front
        } else {
            targetApp = lastExternalApp
        }
        guard let app = targetApp, !app.isTerminated else { return nil }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)

        var windowRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowRef)
        var targetWindow: AXUIElement?

        if status == .success, let ref = windowRef {
            targetWindow = (ref as! AXUIElement)
        } else {
            var windowsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let arr = windowsRef as? [AXUIElement],
               let first = arr.first {
                targetWindow = first
            }
        }

        guard let window = targetWindow else { return nil }

        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef else {
            return nil
        }

        var axPos = CGPoint.zero
        var axSize = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &axPos),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &axSize),
              axSize.width > 120, axSize.height > 120 else {
            return nil
        }

        let primaryScreenHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.screens.first?.frame.height
            ?? 900

        let nsY = primaryScreenHeight - (axPos.y + axSize.height)
        return CGRect(x: axPos.x, y: nsY, width: axSize.width, height: axSize.height)
    }

    private func setupObservers() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleAppActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
    }

    @objc private func handleAppActivated(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        evaluateActiveApp(app)
    }

    func evaluateActiveApp(_ app: NSRunningApplication?) {
        let isSelf = isSelfApp(app)
        if !isSelf, let app {
            lastExternalApp = app
            let bid = app.bundleIdentifier ?? app.localizedName ?? "default"
            store?.activeAppBundleId = bid
            store?.activeAppName = app.localizedName ?? bid
            store?.detectedProfile = detectProfile(for: app)
        }

        let activeTarget = isSelf ? lastExternalApp : app
        let mode = store?.visibilityMode ?? .alwaysOn
        let shouldShow: Bool
        switch mode {
        case .alwaysOn:
            shouldShow = true
        case .aiAndDevApps:
            shouldShow = isSelf || isRecognizedAIOrDevApp(activeTarget)
        }

        onVisibilityChanged?(shouldShow)

        if shouldShow {
            let bundleId = store?.activeAppBundleId ?? "default"
            let frame = currentTargetWindowFrame()
            lastReportedFrame = frame
            lastReportedBundleId = bundleId
            onTargetFrameUpdated?(frame, bundleId)
        }
    }

    private func tick() {
        guard let store else { return }

        // Keep Accessibility permission status fresh automatically
        let trusted = AXIsProcessTrusted()
        if store.hasAccessibilityPermission != trusted {
            store.hasAccessibilityPermission = trusted
            if trusted {
                store.showToast("已获得辅助功能权限，可立即使用")
            }
        }

        guard NSEvent.pressedMouseButtons == 0 else { return }
        guard store.followActiveWindow else { return }

        let activeTarget = isSelfApp(NSWorkspace.shared.frontmostApplication)
            ? lastExternalApp
            : NSWorkspace.shared.frontmostApplication

        if store.visibilityMode == .aiAndDevApps && !isRecognizedAIOrDevApp(activeTarget) {
            return
        }

        let bundleId = store.activeAppBundleId
        let frame = currentTargetWindowFrame()
        if frame != lastReportedFrame || bundleId != lastReportedBundleId {
            lastReportedFrame = frame
            lastReportedBundleId = bundleId
            onTargetFrameUpdated?(frame, bundleId)
        }
    }
}
