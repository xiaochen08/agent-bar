import AppKit
import ApplicationServices
import Foundation

/// Ultra-low-overhead, event-driven active-window tracker powered by macOS `AXObserver`.
/// Replaces continuous 4Hz Mach IPC polling with 0-IPC idle operation and instant 0ms move/resize notifications.
@MainActor
final class WindowTracker {
    var onTargetFrameUpdated: ((CGRect?, String) -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?

    private var permissionPollTimer: Timer?
    private var axObserver: AXObserver?
    private var observedPid: pid_t = 0
    private var observedAppElement: AXUIElement?
    private var observedWindowElement: AXUIElement?

    private var lastReportedFrame: CGRect?
    private var lastReportedBundleId: String?
    private weak var store: CommandStore?

    private(set) var lastExternalApp: NSRunningApplication?

    private static let knownAIAndDevKeywords: [String] = [
        "antigravity", "codex", "claude", "chatgpt", "openai", "cursor", "windsurf",
        "opencode", "minimax", "deepseek", "gemini", "doubao", "豆包", "trae", "kiro",
        "kimi", "yuanbao", "元宝", "qwen", "tongyi", "poe", "perplexity", "zed",
        "vscode", "visual studio code", "vscodium", "xcode",
        "terminal", "iterm", "warp", "ghostty", "alacritty", "wezterm", "kitty", "hyper"
    ]

    init(store: CommandStore) {
        self.store = store
        setupWorkspaceObservers()
    }

    deinit {
        permissionPollTimer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if let observer = axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
    }

    func start() {
        evaluateActiveApp(NSWorkspace.shared.frontmostApplication)
        // Only poll AXIsProcessTrusted while untrusted; stop the timer completely once granted (0 idle wakeups!).
        if !AXIsProcessTrusted() {
            startPermissionWatcher()
        }
    }

    private func startPermissionWatcher() {
        permissionPollTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkPermissionTransition()
            }
        }
        timer.tolerance = 0.35
        RunLoop.main.add(timer, forMode: .common)
        permissionPollTimer = timer
    }

    private func checkPermissionTransition() {
        guard let store else { return }
        let trusted = AXIsProcessTrusted()
        if store.hasAccessibilityPermission != trusted {
            store.hasAccessibilityPermission = trusted
            if trusted {
                if !CGPreflightPostEventAccess() {
                    _ = CGRequestPostEventAccess()
                }
                store.showToast("已获得辅助功能权限，可立即使用")
                // Stop polling forever once trusted, and attach event-driven AXObserver immediately!
                permissionPollTimer?.invalidate()
                permissionPollTimer = nil
                evaluateActiveApp(NSWorkspace.shared.frontmostApplication)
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
        guard let window = focusedWindow(of: appElement) else { return nil }
        return readAppKitFrame(of: window)
    }

    // MARK: - Event-Driven AXObserver (Zero Idle Polling!)

    private func attachAXObserver(for app: NSRunningApplication?) {
        guard AXIsProcessTrusted(), let app, !app.isTerminated, !isSelfApp(app) else {
            detachAXObserver()
            return
        }

        let pid = app.processIdentifier
        if pid == observedPid, axObserver != nil {
            rebindWindowNotificationsIfNeeded()
            return
        }

        detachAXObserver()

        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let tracker = Unmanaged<WindowTracker>.fromOpaque(refcon).takeUnretainedValue()
            let notifName = notification as String
            Task { @MainActor in
                tracker.handleAXNotification(notifName, element: element)
            }
        }

        guard AXObserverCreate(pid, callback, &observer) == .success, let obs = observer else {
            return
        }

        let appElement = AXUIElementCreateApplication(pid)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        AXObserverAddNotification(obs, appElement, kAXFocusedWindowChangedNotification as CFString, selfPtr)
        AXObserverAddNotification(obs, appElement, kAXMainWindowChangedNotification as CFString, selfPtr)
        AXObserverAddNotification(obs, appElement, kAXWindowMovedNotification as CFString, selfPtr)
        AXObserverAddNotification(obs, appElement, kAXWindowResizedNotification as CFString, selfPtr)

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)

        axObserver = obs
        observedPid = pid
        observedAppElement = appElement
        rebindWindowNotificationsIfNeeded()
    }

    private func rebindWindowNotificationsIfNeeded() {
        guard let obs = axObserver, let appElement = observedAppElement else { return }
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        if let oldWin = observedWindowElement {
            AXObserverRemoveNotification(obs, oldWin, kAXMovedNotification as CFString)
            AXObserverRemoveNotification(obs, oldWin, kAXResizedNotification as CFString)
            observedWindowElement = nil
        }

        if let win = focusedWindow(of: appElement) {
            AXObserverAddNotification(obs, win, kAXMovedNotification as CFString, selfPtr)
            AXObserverAddNotification(obs, win, kAXResizedNotification as CFString, selfPtr)
            observedWindowElement = win
        }
    }

    private func detachAXObserver() {
        if let obs = axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        }
        axObserver = nil
        observedPid = 0
        observedAppElement = nil
        observedWindowElement = nil
    }

    private func handleAXNotification(_ notification: String, element: AXUIElement) {
        guard let store, store.followActiveWindow, NSEvent.pressedMouseButtons == 0 else { return }

        if notification == (kAXFocusedWindowChangedNotification as String)
            || notification == (kAXMainWindowChangedNotification as String) {
            rebindWindowNotificationsIfNeeded()
        }

        let targetWindow = observedWindowElement ?? element
        let frame = readAppKitFrame(of: targetWindow) ?? currentTargetWindowFrame()
        let bundleId = store.activeAppBundleId

        if frame != lastReportedFrame || bundleId != lastReportedBundleId {
            lastReportedFrame = frame
            lastReportedBundleId = bundleId
            onTargetFrameUpdated?(frame, bundleId)
        }
    }

    private func focusedWindow(of appElement: AXUIElement) -> AXUIElement? {
        var windowRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
           let ref = windowRef {
            return (ref as! AXUIElement)
        }
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let arr = windowsRef as? [AXUIElement],
           let first = arr.first {
            return first
        }
        return nil
    }

    private func readAppKitFrame(of window: AXUIElement) -> CGRect? {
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

    // MARK: - Workspace Notifications

    private func setupWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(
            self,
            selector: #selector(handleAppActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleAppTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
    }

    @objc private func handleAppActivated(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        evaluateActiveApp(app)
    }

    @objc private func handleAppTerminated(_ notification: Notification) {
        if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
            KeyInjector.invalidateCache(forPid: app.processIdentifier)
            if app.processIdentifier == observedPid {
                detachAXObserver()
            }
        }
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
            attachAXObserver(for: activeTarget)
            let bundleId = store?.activeAppBundleId ?? "default"
            let frame = currentTargetWindowFrame()
            lastReportedFrame = frame
            lastReportedBundleId = bundleId
            onTargetFrameUpdated?(frame, bundleId)
        } else {
            detachAXObserver()
        }
    }
}
