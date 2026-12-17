import AppKit
import ApplicationServices
import Foundation

@MainActor
final class WindowTracker {
    var onAntigravityFrameUpdated: ((CGRect?) -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?

    private var timer: Timer?
    private var lastReportedFrame: CGRect?
    private weak var store: CommandStore?
    private(set) var isAntigravityActive: Bool = false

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

    func isAntigravityApp(_ app: NSRunningApplication?) -> Bool {
        guard let app else { return false }
        if let bid = app.bundleIdentifier?.lowercased(), bid.contains("antigravity") {
            return true
        }
        if let name = app.localizedName?.lowercased(), name.contains("antigravity") {
            return true
        }
        return false
    }

    func runningAntigravityApp() -> NSRunningApplication? {
        if let front = NSWorkspace.shared.frontmostApplication, isAntigravityApp(front) {
            return front
        }
        return NSWorkspace.shared.runningApplications.first { isAntigravityApp($0) }
    }

    /// Activates Antigravity if it isn't currently frontmost (used when returning from our searchable picker panel).
    @discardableResult
    func activateAntigravityIfNeeded() -> Bool {
        if let front = NSWorkspace.shared.frontmostApplication, isAntigravityApp(front) {
            return false
        }
        if let app = runningAntigravityApp() {
            app.activate(options: [])
            return true
        }
        return false
    }

    /// Returns Antigravity's focused window frame in AppKit screen coordinates (origin bottom-left).
    func currentAntigravityWindowFrame() -> CGRect? {
        guard AXIsProcessTrusted(), let app = runningAntigravityApp() else { return nil }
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
              axSize.width > 100, axSize.height > 100 else {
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
        let isSelf = (app?.bundleIdentifier == Bundle.main.bundleIdentifier)
        let isAGY = isAntigravityApp(app)
        if isAGY {
            isAntigravityActive = true
        } else if !isSelf {
            isAntigravityActive = false
        }

        let onlyForAGY = store?.onlyShowForAntigravity ?? true
        let shouldShow = !onlyForAGY || isAGY || isSelf
        onVisibilityChanged?(shouldShow)

        if shouldShow {
            let frame = currentAntigravityWindowFrame()
            lastReportedFrame = frame
            onAntigravityFrameUpdated?(frame)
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

        // Skip repositioning while mouse is dragging
        guard NSEvent.pressedMouseButtons == 0 else { return }

        let onlyForAGY = store.onlyShowForAntigravity
        let shouldTrack = !onlyForAGY || isAntigravityActive
        guard shouldTrack, store.followAntigravityWindow else { return }

        let frame = currentAntigravityWindowFrame()
        if frame != lastReportedFrame {
            lastReportedFrame = frame
            onAntigravityFrameUpdated?(frame)
        }
    }
}
