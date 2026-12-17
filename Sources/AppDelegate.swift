import AppKit
import ServiceManagement
import SwiftUI

@main
@MainActor
final class AGYCommandBarApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let store = CommandStore()
    private let uiState = BadgeUIState()
    private var updater: GitHubUpdater!
    private var tracker: WindowTracker!
    private var barPanel: NonActivatingPanel!
    private var hostingView: ClickThroughHostingView<FloatingBadgeView>!
    private var pickerPanel: CommandPickerPanel?
    private var statusItem: NSStatusItem!

    private var isProgrammaticMove = false
    private var isUserHidden = false
    private var lastAnchorFrame: CGRect?
    private var latestCapsuleFrameInCanvas: CGRect = .zero

    private var hoverSamplerTimer: Timer?
    private var recentMouseSamples: [(pos: CGPoint, time: TimeInterval)] = []
    private var outsideSinceTime: TimeInterval?

    /// Transparent canvas wide enough to smoothly spring-expand without window-resizing jank.
    /// Pixels outside the rendered capsule are 100% click-through via ClickThroughHostingView.
    private let canvasSize = CGSize(width: 760, height: 96)

    static func main() {
        let app = NSApplication.shared
        let delegate = AGYCommandBarApp()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        updater = GitHubUpdater(store: store)
        tracker = WindowTracker(store: store)
        setupBarPanel()
        setupStatusBarMenu()
        setupTrackerCallbacks()
        setupDirectionalHoverHooks()
        tracker.start()
        updater.startAutomaticChecks()

        if !KeyInjector.isAccessibilityTrusted() {
            store.showToast("需授权辅助功能：点左侧橙色 ! 即可打开设置", isWarning: true, duration: 4.0)
        }
    }

    // MARK: - Setup Floating Badge Panel

    private func setupBarPanel() {
        let initialFrame = defaultScreenPosition()
        barPanel = NonActivatingPanel(contentRect: initialFrame)

        let badgeView = FloatingBadgeView(
            store: store,
            uiState: uiState,
            canvasSize: canvasSize,
            onCapsuleFrameChanged: { [weak self] swiftUIRect in
                self?.updateHitRect(fromSwiftUIRect: swiftUIRect)
            },
            onRunCommand: { [weak self] item, overrideAutoSend in
                self?.runCommand(item, overrideAutoSend: overrideAutoSend)
            },
            onCopyAll: { [weak self] in
                self?.handleCopy(selectAll: true)
            },
            onCopySelection: { [weak self] in
                self?.handleCopy(selectAll: false)
            },
            onCutAll: { [weak self] in
                self?.handleCutAll()
            },
            onClearInput: { [weak self] in
                self?.handleClearInput()
            },
            onPaste: { [weak self] autoSend in
                self?.handlePaste(autoSend: autoSend)
            },
            onDoubaoVoice: { [weak self] in
                self?.handleDoubaoVoice()
            },
            onTogglePicker: { [weak self] in
                self?.toggleCommandPicker()
            },
            onRequestAccessibility: { [weak self] in
                self?.store.showToast("正在打开系统设置 → 辅助功能…", duration: 2.5)
                KeyInjector.requestAccessibilityPermission()
            }
        )

        hostingView = ClickThroughHostingView(rootView: badgeView)
        hostingView.frame = NSRect(origin: .zero, size: canvasSize)
        hostingView.autoresizingMask = [.width, .height]
        // Default safe hit rect before first layout pass
        hostingView.activeHitRect = store.expandDirection == .right
            ? CGRect(x: 4, y: 4, width: 150, height: 52)
            : CGRect(x: canvasSize.width - 154, y: 4, width: 150, height: 52)
        barPanel.contentView = hostingView

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleBarDidMove(_:)),
            name: NSWindow.didMoveNotification,
            object: barPanel
        )
    }

    private func updateHitRect(fromSwiftUIRect swiftUIRect: CGRect) {
        guard swiftUIRect.width > 10, swiftUIRect.height > 10 else { return }
        latestCapsuleFrameInCanvas = swiftUIRect

        // Convert SwiftUI top-left coordinates to AppKit bottom-left coordinates
        let appKitY = canvasSize.height - swiftUIRect.maxY
        let cushion: CGFloat = 1
        let rect = CGRect(
            x: max(0, swiftUIRect.minX - cushion),
            y: max(0, appKitY - cushion),
            width: min(canvasSize.width, swiftUIRect.width + cushion * 2),
            height: min(canvasSize.height, swiftUIRect.height + cushion * 2)
        )
        hostingView.activeHitRect = rect
    }

    // MARK: - Precision 60Hz Directional Hover Intent Sampler (Active Only While Expanded)

    private func setupDirectionalHoverHooks() {
        uiState.onExpandedStateChanged = { [weak self] expanded in
            if expanded {
                self?.startMouseIntentMonitoring()
            } else {
                self?.stopMouseIntentMonitoring()
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMenuBeginTracking),
            name: NSMenu.didBeginTrackingNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMenuEndTracking),
            name: NSMenu.didEndTrackingNotification,
            object: nil
        )
    }

    @objc private func handleMenuBeginTracking() {
        uiState.isContextMenuOpen = true
        uiState.cancelPendingCollapse()
        outsideSinceTime = nil
    }

    @objc private func handleMenuEndTracking() {
        uiState.isContextMenuOpen = false
        outsideSinceTime = nil
    }

    private func startMouseIntentMonitoring() {
        guard hoverSamplerTimer == nil else { return }
        recentMouseSamples = [(NSEvent.mouseLocation, CACurrentMediaTime())]
        outsideSinceTime = nil

        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sampleDirectionalHoverIntent()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverSamplerTimer = timer
    }

    private func stopMouseIntentMonitoring() {
        hoverSamplerTimer?.invalidate()
        hoverSamplerTimer = nil
        recentMouseSamples.removeAll()
        outsideSinceTime = nil
    }

    private func sampleDirectionalHoverIntent() {
        guard uiState.isExpanded,
              !uiState.isLockedOpen,
              !uiState.isPickerOpen,
              !uiState.isContextMenuOpen,
              NSEvent.pressedMouseButtons == 0,
              latestCapsuleFrameInCanvas.width > 10 else {
            outsideSinceTime = nil
            return
        }

        let now = CACurrentMediaTime()
        let pos = NSEvent.mouseLocation
        recentMouseSamples.append((pos, now))
        // Keep only the last ~55ms of samples for crisp, zero-stale directional velocity
        recentMouseSamples.removeAll { now - $0.time > 0.055 }

        let refPos = recentMouseSamples.first?.pos ?? pos
        let dx = pos.x - refPos.x
        let dy = pos.y - refPos.y

        let appKitLocalY = canvasSize.height - latestCapsuleFrameInCanvas.maxY
        let capsuleRect = CGRect(
            x: barPanel.frame.minX + latestCapsuleFrameInCanvas.minX,
            y: barPanel.frame.minY + appKitLocalY,
            width: latestCapsuleFrameInCanvas.width,
            height: latestCapsuleFrameInCanvas.height
        )

        // 1. Strictly inside the visible capsule border: keep expanded
        if capsuleRect.contains(pos) {
            outsideSinceTime = nil
            uiState.cancelPendingCollapse()
            return
        }

        // 2. Outside the visible capsule border:
        //    Only keep alive briefly if user is clearly sweeping in the expand direction
        //    within a tight vertical band (<= 8pt) and within the horizontal span of the bar.
        if outsideSinceTime == nil {
            outsideSinceTime = now
        }
        let elapsedOutside = now - (outsideSinceTime ?? now)

        let tightVerticalBand = (pos.y >= capsuleRect.minY - 8 && pos.y <= capsuleRect.maxY + 8)
        let isHorizontalIntent: Bool

        if store.expandDirection == .right {
            // While still on frame 1 of expanding (<260pt), allow fast rightward flicks into the tray zone;
            // once expanded, lock strictly to the visual right edge (+4pt).
            let effectiveMaxX = capsuleRect.width < 260
                ? max(capsuleRect.maxX + 4, barPanel.frame.minX + canvasSize.width - 12)
                : capsuleRect.maxX + 4
            let withinHorizontalSpan = (pos.x >= capsuleRect.minX && pos.x <= effectiveMaxX)
            let activelyMovingRight = (dx > 1.2 && dx > abs(dy) * 1.35)
            isHorizontalIntent = tightVerticalBand && withinHorizontalSpan && activelyMovingRight
        } else {
            let effectiveMinX = capsuleRect.width < 260
                ? min(capsuleRect.minX - 4, barPanel.frame.minX + 12)
                : capsuleRect.minX - 4
            let withinHorizontalSpan = (pos.x <= capsuleRect.maxX && pos.x >= effectiveMinX)
            let activelyMovingLeft = (dx < -1.2 && (-dx) > abs(dy) * 1.35)
            isHorizontalIntent = tightVerticalBand && withinHorizontalSpan && activelyMovingLeft
        }

        if isHorizontalIntent && elapsedOutside < 0.22 {
            // User is sweeping rightward toward commands -> hold open while sweeping
            uiState.cancelPendingCollapse()
        } else {
            // Left / Up / Down / Past far end / Stopped outside -> close almost immediately!
            uiState.scheduleCollapse(after: 0.025)
        }
    }

    private func setupTrackerCallbacks() {
        tracker.onVisibilityChanged = { [weak self] shouldShow in
            guard let self else { return }
            if self.isUserHidden {
                self.barPanel.orderOut(nil)
                self.closePicker()
                return
            }
            if shouldShow {
                if !self.barPanel.isVisible {
                    self.barPanel.orderFrontRegardless()
                }
            } else {
                self.uiState.collapseImmediatelyIfUnlocked()
                self.barPanel.orderOut(nil)
                self.closePicker()
            }
        }

        tracker.onAntigravityFrameUpdated = { [weak self] frame in
            guard let self else { return }
            self.lastAnchorFrame = frame
            if self.store.followAntigravityWindow {
                self.repositionBar(for: frame)
            }
        }
    }

    // MARK: - Positioning (Anchored to Antigravity Window Corner)

    private func defaultScreenPosition() -> CGRect {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x: CGFloat
        if store.expandDirection == .left {
            x = screen.maxX - canvasSize.width - 24
        } else {
            x = screen.minX + 276
        }
        let y = screen.minY + 158
        return CGRect(x: x, y: y, width: canvasSize.width, height: canvasSize.height)
    }

    private func repositionBar(for anchorFrame: CGRect?) {
        guard let anchor = anchorFrame else { return }

        let rawX: CGFloat
        if store.expandDirection == .left {
            // Badge right edge aligns to Antigravity's right edge + offset.x
            rawX = anchor.maxX + store.badgeOffset.x - canvasSize.width
        } else {
            // Badge left edge aligns to Antigravity's left edge + offset.x
            rawX = anchor.minX + store.badgeOffset.x
        }
        let rawY = anchor.minY + store.badgeOffset.y

        let clamped = clampVisibleBadgeToScreen(
            CGRect(x: rawX, y: rawY, width: canvasSize.width, height: canvasSize.height),
            anchor: anchor
        )

        isProgrammaticMove = true
        barPanel.setFrame(clamped, display: true)
        isProgrammaticMove = false
    }

    private func clampVisibleBadgeToScreen(_ panelRect: CGRect, anchor: CGRect) -> CGRect {
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var r = panelRect
        let badgeVisualWidth: CGFloat = 130
        if store.expandDirection == .left {
            // Keep the right-side collapsed badge comfortably inside the visible screen
            let minX = screen.minX - (canvasSize.width - badgeVisualWidth)
            let maxX = screen.maxX - canvasSize.width + 6
            r.origin.x = max(minX, min(r.origin.x, maxX))
        } else {
            let minX = screen.minX - 6
            let maxX = screen.maxX - badgeVisualWidth
            r.origin.x = max(minX, min(r.origin.x, maxX))
        }
        r.origin.y = max(screen.minY + 4, min(r.origin.y, screen.maxY - 56))
        return r
    }

    @objc private func handleBarDidMove(_ notification: Notification) {
        guard !isProgrammaticMove else { return }
        guard let anchor = lastAnchorFrame ?? tracker.currentAntigravityWindowFrame() else { return }
        let frame = barPanel.frame
        let dx: CGFloat
        if store.expandDirection == .left {
            dx = frame.maxX - anchor.maxX
        } else {
            dx = frame.minX - anchor.minX
        }
        let dy = frame.minY - anchor.minY
        store.badgeOffset = CGPoint(x: dx, y: dy)
    }

    // MARK: - Actions

    private func runCommand(_ item: CommandItem, overrideAutoSend: Bool?) {
        let shouldSend = overrideAutoSend ?? store.autoSend
        let wasPickerOpen = (pickerPanel?.isVisible == true)
        closePicker()

        KeyInjector.insertCommand(
            item.command,
            autoSend: shouldSend,
            ensureTargetAppActive: { [weak self] in
                guard let self else { return false }
                return wasPickerOpen ? self.tracker.activateAntigravityIfNeeded() : false
            },
            completion: { [weak self] ok, msg in
                self?.store.showToast(msg, isWarning: !ok)
            }
        )
    }

    private func handleCopy(selectAll: Bool) {
        closePicker()
        KeyInjector.copyInputBoxContent(selectAllFirst: selectAll) { [weak self] ok, msg in
            self?.store.refreshClipboardPreview()
            self?.store.showToast(msg, isWarning: !ok)
        }
    }

    private func handleCutAll() {
        closePicker()
        KeyInjector.cutInputBoxContent { [weak self] ok, msg in
            self?.store.refreshClipboardPreview()
            self?.store.showToast(msg, isWarning: !ok)
        }
    }

    private func handleClearInput() {
        closePicker()
        KeyInjector.clearInputBoxContent { [weak self] ok, msg in
            self?.store.showToast(msg, isWarning: !ok)
        }
    }

    private func handlePaste(autoSend: Bool) {
        closePicker()
        KeyInjector.pasteIntoInputBox(autoSend: autoSend) { [weak self] ok, msg in
            self?.store.showToast(msg, isWarning: !ok)
        }
    }

    private func handleDoubaoVoice() {
        closePicker()
        KeyInjector.triggerDoubaoVoice { [weak self] ok, msg in
            self?.store.showToast(msg, isWarning: !ok)
        }
    }

    // MARK: - Searchable Command Picker & Resting Customizer

    private func toggleCommandPicker() {
        if let picker = pickerPanel, picker.isVisible {
            closePicker()
            return
        }

        let pickerWidth: CGFloat = 460
        let pickerHeight: CGFloat = 420
        let barFrame = barPanel.frame

        let screen = NSScreen.screens.first(where: { $0.frame.intersects(barFrame) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let capsuleScreenMaxX = barFrame.minX + (latestCapsuleFrameInCanvas.width > 0 ? latestCapsuleFrameInCanvas.maxX : canvasSize.width - 12)
        let capsuleScreenMinX = barFrame.minX + (latestCapsuleFrameInCanvas.width > 0 ? latestCapsuleFrameInCanvas.minX : 12)

        var x = store.expandDirection == .left ? (capsuleScreenMaxX - pickerWidth) : capsuleScreenMinX
        x = max(screen.minX + 12, min(x, screen.maxX - pickerWidth - 12))

        // Open neatly above the capsule
        var y = barFrame.minY + 54
        if y + pickerHeight > screen.maxY - 12 {
            y = max(screen.minY + 12, barFrame.minY - pickerHeight - 4)
        }

        let rect = CGRect(x: x, y: y, width: pickerWidth, height: pickerHeight)
        let panel = CommandPickerPanel(contentRect: rect)
        panel.onDismissRequested = { [weak self] in
            self?.closePicker()
        }

        let pickerView = CommandPickerView(
            store: store,
            onPickCommand: { [weak self] item, autoSend in
                self?.runCommand(item, overrideAutoSend: autoSend)
            },
            onClose: { [weak self] in
                self?.closePicker()
            }
        )

        let hosting = NSHostingView(rootView: pickerView)
        hosting.frame = NSRect(origin: .zero, size: rect.size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting

        uiState.isPickerOpen = true
        pickerPanel = panel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func closePicker() {
        uiState.isPickerOpen = false
        if let picker = pickerPanel {
            picker.orderOut(nil)
            pickerPanel = nil
        }
    }

    // MARK: - Menu Bar Status Item

    private func setupStatusBarMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "command.square.fill", accessibilityDescription: "AGY Command Bar")
            button.toolTip = "AGY Command Bar — Antigravity 极简悬浮角标"
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        populateStatusMenu(menu)
    }

    func menuWillOpen(_ menu: NSMenu) {
        populateStatusMenu(menu)
    }

    private func populateStatusMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        let versionHeader = NSMenuItem(
            title: "AGY Command Bar v\(updater.currentVersion)",
            action: nil,
            keyEquivalent: ""
        )
        versionHeader.isEnabled = false
        menu.addItem(versionHeader)

        if let release = updater.availableRelease {
            let updateNow = NSMenuItem(
                title: "发现新版本 \(release.tagName) — 立即更新…",
                action: #selector(menuInstallAvailableUpdate),
                keyEquivalent: ""
            )
            updateNow.target = self
            menu.addItem(updateNow)
        }

        menu.addItem(.separator())

        let toggleVis = NSMenuItem(
            title: isUserHidden ? "显示悬浮角标" : "隐藏悬浮角标",
            action: #selector(menuToggleVisibility),
            keyEquivalent: ""
        )
        toggleVis.target = self
        menu.addItem(toggleVis)

        let toggleLock = NSMenuItem(
            title: uiState.isLockedOpen ? "取消锁定展开（恢复悬停弹开）" : "锁定常驻展开",
            action: #selector(menuToggleLock),
            keyEquivalent: ""
        )
        toggleLock.target = self
        menu.addItem(toggleLock)

        let openPicker = NSMenuItem(
            title: "打开全部命令 & 角标常驻设置…",
            action: #selector(menuOpenPicker),
            keyEquivalent: ""
        )
        openPicker.target = self
        menu.addItem(openPicker)

        menu.addItem(.separator())

        let dirSubmenu = NSMenu()
        let rightItem = NSMenuItem(title: "靠左角标 → 向右弹开（默认）", action: #selector(menuSetExpandRight), keyEquivalent: "")
        rightItem.state = store.expandDirection == .right ? .on : .off
        rightItem.target = self
        dirSubmenu.addItem(rightItem)

        let leftItem = NSMenuItem(title: "靠右角标 → 向左弹开", action: #selector(menuSetExpandLeft), keyEquivalent: "")
        leftItem.state = store.expandDirection == .left ? .on : .off
        leftItem.target = self
        dirSubmenu.addItem(leftItem)

        let dirParent = NSMenuItem(title: "角标停靠与展开方向", action: nil, keyEquivalent: "")
        dirParent.submenu = dirSubmenu
        menu.addItem(dirParent)

        let onlyAGY = NSMenuItem(
            title: "仅在 Antigravity 前台显示",
            action: #selector(menuToggleOnlyAGY),
            keyEquivalent: ""
        )
        onlyAGY.state = store.onlyShowForAntigravity ? .on : .off
        onlyAGY.target = self
        menu.addItem(onlyAGY)

        let followWin = NSMenuItem(
            title: "自动跟随 Antigravity 窗口移动",
            action: #selector(menuToggleFollow),
            keyEquivalent: ""
        )
        followWin.state = store.followAntigravityWindow ? .on : .off
        followWin.target = self
        menu.addItem(followWin)

        let resetPos = NSMenuItem(
            title: "重置角标位置",
            action: #selector(menuResetPosition),
            keyEquivalent: ""
        )
        resetPos.target = self
        menu.addItem(resetPos)

        menu.addItem(.separator())

        let rescan = NSMenuItem(
            title: "重新扫描本地 Skills 命令",
            action: #selector(menuRescanSkills),
            keyEquivalent: "r"
        )
        rescan.target = self
        menu.addItem(rescan)

        let openConfig = NSMenuItem(
            title: "打开配置文件所在文件夹",
            action: #selector(menuOpenConfigDir),
            keyEquivalent: ""
        )
        openConfig.target = self
        menu.addItem(openConfig)

        let checkPerm = NSMenuItem(
            title: KeyInjector.isAccessibilityTrusted() ? "辅助功能权限：已授权 ✓" : "授予辅助功能权限…",
            action: #selector(menuRequestPermission),
            keyEquivalent: ""
        )
        checkPerm.target = self
        menu.addItem(checkPerm)

        if !KeyInjector.isAccessibilityTrusted() {
            let resetPerm = NSMenuItem(
                title: "清理旧权限缓存并重启授权…",
                action: #selector(menuResetPermissionCacheAndRelaunch),
                keyEquivalent: ""
            )
            resetPerm.target = self
            menu.addItem(resetPerm)
        }

        let launchAtLogin = NSMenuItem(
            title: "开机自动启动",
            action: #selector(menuToggleLaunchAtLogin),
            keyEquivalent: ""
        )
        launchAtLogin.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        launchAtLogin.target = self
        menu.addItem(launchAtLogin)

        menu.addItem(.separator())

        let checkUpdates = NSMenuItem(
            title: updater.isChecking ? "正在检查更新…" : "检查 GitHub 更新…",
            action: #selector(menuCheckForUpdates),
            keyEquivalent: ""
        )
        checkUpdates.isEnabled = !updater.isChecking && !updater.isDownloading
        checkUpdates.target = self
        menu.addItem(checkUpdates)

        let openGitHub = NSMenuItem(
            title: "打开 GitHub 项目主页",
            action: #selector(menuOpenGitHub),
            keyEquivalent: ""
        )
        openGitHub.target = self
        menu.addItem(openGitHub)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 AGY Command Bar", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func menuInstallAvailableUpdate() {
        if let release = updater.availableRelease {
            updater.promptAndInstallUpdate(release)
        }
    }

    @objc private func menuCheckForUpdates() {
        updater.checkForUpdates(interactive: true)
    }

    @objc private func menuOpenGitHub() {
        NSWorkspace.shared.open(updater.repoWebURL)
    }

    @objc private func menuToggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
                store.showToast("已关闭开机自动启动")
            } else {
                try SMAppService.mainApp.register()
                store.showToast("已开启开机自动启动")
            }
        } catch {
            store.showToast("设置开机自启失败，请先将应用移至 /Applications", isWarning: true, duration: 3.0)
        }
    }

    @objc private func menuToggleVisibility() {
        isUserHidden.toggle()
        if isUserHidden {
            barPanel.orderOut(nil)
            closePicker()
        } else {
            barPanel.orderFrontRegardless()
        }
    }

    @objc private func menuToggleLock() {
        uiState.toggleLock()
    }

    @objc private func menuOpenPicker() {
        if isUserHidden {
            isUserHidden = false
            barPanel.orderFrontRegardless()
        }
        toggleCommandPicker()
    }

    @objc private func menuSetExpandLeft() {
        store.expandDirection = .left
        store.resetBadgeOffset()
        repositionBar(for: tracker.currentAntigravityWindowFrame())
    }

    @objc private func menuSetExpandRight() {
        store.expandDirection = .right
        store.resetBadgeOffset()
        repositionBar(for: tracker.currentAntigravityWindowFrame())
    }

    @objc private func menuToggleOnlyAGY() {
        store.onlyShowForAntigravity.toggle()
        tracker.evaluateActiveApp(NSWorkspace.shared.frontmostApplication)
    }

    @objc private func menuToggleFollow() {
        store.followAntigravityWindow.toggle()
        if store.followAntigravityWindow {
            repositionBar(for: tracker.currentAntigravityWindowFrame())
        }
    }

    @objc private func menuResetPosition() {
        store.resetBadgeOffset()
        if let frame = tracker.currentAntigravityWindowFrame() {
            repositionBar(for: frame)
        } else {
            isProgrammaticMove = true
            barPanel.setFrame(defaultScreenPosition(), display: true)
            isProgrammaticMove = false
        }
    }

    @objc private func menuRescanSkills() {
        store.refreshSkills()
        store.showToast("已重新扫描本地 Skills（共 \(store.allCommands.count) 项）")
    }

    @objc private func menuOpenConfigDir() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/agy-command-bar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc private func menuRequestPermission() {
        store.showToast("正在打开系统设置 → 辅助功能…", duration: 2.5)
        KeyInjector.requestAccessibilityPermission()
    }

    @objc private func menuResetPermissionCacheAndRelaunch() {
        let bundleId = Bundle.main.bundleIdentifier ?? "com.local.agy-command-bar"
        let appPath = Bundle.main.bundlePath
        let pid = ProcessInfo.processInfo.processIdentifier

        let resetProc = Process()
        resetProc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        resetProc.arguments = ["reset", "Accessibility", bundleId]
        try? resetProc.run()
        resetProc.waitUntilExit()

        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = [
            "-c",
            "while kill -0 \(pid) 2>/dev/null; do sleep 0.15; done; /usr/bin/open -n \"\(appPath)\""
        ]
        try? relaunch.run()
        NSApp.terminate(nil)
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }
}
