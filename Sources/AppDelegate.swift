import AppKit
import ServiceManagement
import SwiftUI

@main
@MainActor
final class AgentBarApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let store = CommandStore()
    private let uiState = BadgeUIState()
    private var updater: GitHubUpdater!
    private var tracker: WindowTracker!
    private var barPanel: NonActivatingPanel!
    private var hostingView: ClickThroughHostingView<FloatingBadgeView>!
    private var pickerPanel: CommandPickerPanel?
    private var promptDrawerPanel: CommandPickerPanel?
    private var statusItem: NSStatusItem!

    private var isProgrammaticMove = false
    private var isUserHidden = false
    private var lastAnchorFrame: CGRect?
    private var latestCapsuleFrameInCanvas: CGRect = .zero
    private var latestPromptTriggerFrameInCanvas: CGRect = .zero

    private var hoverSamplerTimer: Timer?
    // Zero-allocation fixed 4-slot ring buffer for 60Hz hover velocity sampling
    private var sampleRingPos: (CGPoint, CGPoint, CGPoint, CGPoint) = (.zero, .zero, .zero, .zero)
    private var sampleRingTime: (TimeInterval, TimeInterval, TimeInterval, TimeInterval) = (0, 0, 0, 0)
    private var sampleRingCount: Int = 0
    private var sampleRingHead: Int = 0
    private var lastSampledPos: CGPoint = .zero
    private var outsideSinceTime: TimeInterval?

    /// Transparent canvas wide enough to smoothly spring-expand without window-resizing jank.
    /// Pixels outside the rendered capsule are 100% click-through via ClickThroughHostingView.
    private let canvasSize = CGSize(width: 760, height: 96)

    static func main() {
        let app = NSApplication.shared
        let delegate = AgentBarApp()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        updater = GitHubUpdater(store: store)
        tracker = WindowTracker(store: store)
        setupBarPanel()
        setupKeyInjectorHooks()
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
        barPanel.onWindowDragEnded = { [weak self] in
            self?.saveCurrentWindowOffsetAfterDrag()
        }

        let badgeView = FloatingBadgeView(
            store: store,
            uiState: uiState,
            canvasSize: canvasSize,
            onCapsuleFrameChanged: { [weak self] swiftUIRect in
                self?.updateCapsuleHitRect(fromSwiftUIRect: swiftUIRect)
            },
            onPromptTriggerFrameChanged: { [weak self] swiftUIRect in
                self?.updatePromptTriggerHitRect(fromSwiftUIRect: swiftUIRect)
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
            onPasteHistoryItem: { [weak self] text, autoSend in
                self?.handlePasteHistoryItem(text, autoSend: autoSend)
            },
            onDoubaoVoiceStart: { [weak self] forceRestart in
                self?.handleDoubaoVoiceStart(forceRestart: forceRestart)
            },
            onDoubaoVoiceFinishAndSend: { [weak self] in
                self?.handleDoubaoVoiceFinishAndSend()
            },
            onDoubaoVoiceCancelOnly: { [weak self] in
                self?.handleDoubaoVoiceCancelOnly()
            },
            onTogglePromptDrawer: { [weak self] in
                self?.togglePromptDrawer()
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
        hostingView.activeHitRects = [
            store.expandDirection == .right
                ? CGRect(x: 4, y: 4, width: 165, height: 52)
                : CGRect(x: canvasSize.width - 169, y: 4, width: 165, height: 52)
        ]
        barPanel.contentView = hostingView

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleBarDidMove(_:)),
            name: NSWindow.didMoveNotification,
            object: barPanel
        )
    }

    private func updateCapsuleHitRect(fromSwiftUIRect swiftUIRect: CGRect) {
        guard swiftUIRect.width > 10, swiftUIRect.height > 10 else { return }
        latestCapsuleFrameInCanvas = swiftUIRect
        rebuildActiveHitRects()
    }

    private func updatePromptTriggerHitRect(fromSwiftUIRect swiftUIRect: CGRect) {
        latestPromptTriggerFrameInCanvas = swiftUIRect
        rebuildActiveHitRects()
    }

    private func rebuildActiveHitRects() {
        var rects: [CGRect] = []
        let cushion: CGFloat = 1

        if latestCapsuleFrameInCanvas.width > 10, latestCapsuleFrameInCanvas.height > 10 {
            let appKitY = canvasSize.height - latestCapsuleFrameInCanvas.maxY
            rects.append(CGRect(
                x: max(0, latestCapsuleFrameInCanvas.minX - cushion),
                y: max(0, appKitY - cushion),
                width: min(canvasSize.width, latestCapsuleFrameInCanvas.width + cushion * 2),
                height: min(canvasSize.height, latestCapsuleFrameInCanvas.height + cushion * 2)
            ))
        }

        if (uiState.isExpanded || uiState.isPromptDrawerOpen),
           latestPromptTriggerFrameInCanvas.width > 10,
           latestPromptTriggerFrameInCanvas.height > 10 {
            let promptAppKitY = canvasSize.height - latestPromptTriggerFrameInCanvas.maxY
            // Include the tiny 7pt vertical bridge between capsule top and prompt trigger pill
            // strictly within the prompt pill's X-span so moving up to click "提示词" feels seamless.
            let bridgeBottom = max(0, promptAppKitY - 9)
            let bridgeTop = min(canvasSize.height, promptAppKitY + latestPromptTriggerFrameInCanvas.height + cushion)
            rects.append(CGRect(
                x: max(0, latestPromptTriggerFrameInCanvas.minX - 2),
                y: bridgeBottom,
                width: min(canvasSize.width, latestPromptTriggerFrameInCanvas.width + 4),
                height: max(0, bridgeTop - bridgeBottom)
            ))
        }

        hostingView.activeHitRects = rects
    }

    // MARK: - Precision 60Hz Directional Hover Intent Sampler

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
        let startPos = NSEvent.mouseLocation
        let now = CACurrentMediaTime()
        sampleRingPos = (startPos, startPos, startPos, startPos)
        sampleRingTime = (now, now, now, now)
        sampleRingCount = 1
        sampleRingHead = 0
        lastSampledPos = startPos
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
        sampleRingCount = 0
        outsideSinceTime = nil
    }

    @inline(__always)
    private func ringPos(_ index: Int) -> CGPoint {
        switch index & 3 {
        case 0: return sampleRingPos.0
        case 1: return sampleRingPos.1
        case 2: return sampleRingPos.2
        default: return sampleRingPos.3
        }
    }

    @inline(__always)
    private func ringTime(_ index: Int) -> TimeInterval {
        switch index & 3 {
        case 0: return sampleRingTime.0
        case 1: return sampleRingTime.1
        case 2: return sampleRingTime.2
        default: return sampleRingTime.3
        }
    }

    @inline(__always)
    private func pushRingSample(pos: CGPoint, time: TimeInterval) {
        sampleRingHead = (sampleRingHead + 1) & 3
        switch sampleRingHead {
        case 0: sampleRingPos.0 = pos; sampleRingTime.0 = time
        case 1: sampleRingPos.1 = pos; sampleRingTime.1 = time
        case 2: sampleRingPos.2 = pos; sampleRingTime.2 = time
        default: sampleRingPos.3 = pos; sampleRingTime.3 = time
        }
        if sampleRingCount < 4 { sampleRingCount += 1 }
    }

    private func sampleDirectionalHoverIntent() {
        guard uiState.isExpanded,
              !uiState.isLockedOpen,
              !uiState.isPickerOpen,
              !uiState.isPromptDrawerOpen,
              !uiState.isContextMenuOpen,
              NSEvent.pressedMouseButtons == 0,
              latestCapsuleFrameInCanvas.width > 10 else {
            outsideSinceTime = nil
            return
        }

        let pos = NSEvent.mouseLocation
        // Ultra-fast early exit (~10ns) when pointer hasn't moved and we're already inside the capsule
        if pos == lastSampledPos && outsideSinceTime == nil {
            return
        }
        lastSampledPos = pos

        let now = CACurrentMediaTime()
        pushRingSample(pos: pos, time: now)

        // Pick oldest sample within ~55ms window with zero heap allocations
        var refPos = pos
        for offset in stride(from: sampleRingCount - 1, through: 0, by: -1) {
            let idx = (sampleRingHead - offset + 4) & 3
            if now - ringTime(idx) <= 0.065 {
                refPos = ringPos(idx)
                break
            }
        }

        let dx = pos.x - refPos.x
        let dy = pos.y - refPos.y

        let appKitLocalY = canvasSize.height - latestCapsuleFrameInCanvas.maxY
        let capsuleRect = CGRect(
            x: barPanel.frame.minX + latestCapsuleFrameInCanvas.minX,
            y: barPanel.frame.minY + appKitLocalY,
            width: latestCapsuleFrameInCanvas.width,
            height: latestCapsuleFrameInCanvas.height
        )

        if capsuleRect.contains(pos) {
            outsideSinceTime = nil
            uiState.cancelPendingCollapse()
            return
        }

        // Also keep open when cursor moves up into the hover-revealed "固定提示词" trigger pill (plus its 8pt bridge)
        if latestPromptTriggerFrameInCanvas.width > 10, latestPromptTriggerFrameInCanvas.height > 10 {
            let promptLocalY = canvasSize.height - latestPromptTriggerFrameInCanvas.maxY
            let promptBridgeRect = CGRect(
                x: barPanel.frame.minX + latestPromptTriggerFrameInCanvas.minX - 4,
                y: barPanel.frame.minY + max(0, promptLocalY - 10),
                width: latestPromptTriggerFrameInCanvas.width + 8,
                height: latestPromptTriggerFrameInCanvas.height + 12
            )
            if promptBridgeRect.contains(pos) {
                outsideSinceTime = nil
                uiState.cancelPendingCollapse()
                return
            }
        }

        if outsideSinceTime == nil {
            outsideSinceTime = now
        }
        let elapsedOutside = now - (outsideSinceTime ?? now)

        let tightVerticalBand = (pos.y >= capsuleRect.minY - 8 && pos.y <= capsuleRect.maxY + 8)
        let isHorizontalIntent: Bool

        if store.expandDirection == .right {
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
            uiState.cancelPendingCollapse()
        } else {
            uiState.scheduleCollapse(after: 0.025)
        }
    }

    private func setupTrackerCallbacks() {
        tracker.onVisibilityChanged = { [weak self] shouldShow in
            guard let self else { return }
            if self.isUserHidden {
                self.barPanel.orderOut(nil)
                self.closePicker()
                self.closePromptDrawer()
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
                self.closePromptDrawer()
            }
        }

        tracker.onTargetFrameUpdated = { [weak self] frame, bundleId in
            guard let self else { return }
            self.lastAnchorFrame = frame
            if self.store.followActiveWindow {
                self.repositionBar(for: frame, bundleId: bundleId)
            }
        }
    }

    // MARK: - Per-App Window Positioning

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

    private func repositionBar(for anchorFrame: CGRect?, bundleId: String) {
        guard let anchor = anchorFrame else { return }
        let offset = store.badgeOffset(for: bundleId)

        let rawX: CGFloat
        if store.expandDirection == .left {
            rawX = anchor.maxX + offset.x - canvasSize.width
        } else {
            rawX = anchor.minX + offset.x
        }
        let rawY = anchor.minY + offset.y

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
        let badgeVisualWidth: CGFloat = 155
        if store.expandDirection == .left {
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
        saveCurrentWindowOffsetAfterDrag()
    }

    private func saveCurrentWindowOffsetAfterDrag() {
        guard let anchor = lastAnchorFrame ?? tracker.currentTargetWindowFrame() else { return }
        let frame = barPanel.frame
        let dx: CGFloat
        if store.expandDirection == .left {
            dx = frame.maxX - anchor.maxX
        } else {
            dx = frame.minX - anchor.minX
        }
        let dy = frame.minY - anchor.minY
        store.saveBadgeOffset(CGPoint(x: dx, y: dy), for: store.activeAppBundleId)
    }

    /// Belt-and-suspenders guard: ignores any stray click firing within 180ms of finishing a window drag.
    private var isWithinPostDragGuard: Bool {
        (CACurrentMediaTime() - barPanel.lastDragEndTime) < 0.18
    }

    private func setupKeyInjectorHooks() {
        KeyInjector.setPanelClickThrough = { [weak self] passThrough in
            self?.barPanel.ignoresMouseEvents = passThrough
        }
        KeyInjector.setInternalClipboardGuard = { [weak self] active in
            self?.store.isInternalClipboardOperation = active
        }
        KeyInjector.floatingCapsuleScreenRect = { [weak self] in
            guard let self, self.latestCapsuleFrameInCanvas.width > 10 else { return nil }
            let appKitLocalY = self.canvasSize.height - self.latestCapsuleFrameInCanvas.maxY
            return CGRect(
                x: self.barPanel.frame.minX + self.latestCapsuleFrameInCanvas.minX,
                y: self.barPanel.frame.minY + appKitLocalY,
                width: self.latestCapsuleFrameInCanvas.width,
                height: self.latestCapsuleFrameInCanvas.height
            )
        }
    }

    // MARK: - Actions

    private func runCommand(_ item: CommandItem, overrideAutoSend: Bool?) {
        guard !isWithinPostDragGuard else { return }
        let shouldSend = overrideAutoSend ?? store.autoSend
        let wasPopoverOpen = (pickerPanel?.isVisible == true) || (promptDrawerPanel?.isVisible == true)
        closePicker()
        closePromptDrawer()

        KeyInjector.insertCommand(
            item.command,
            displayLabel: item.label,
            autoSend: shouldSend,
            targetApp: tracker.lastExternalApp,
            autoFocus: store.autoFocusChatInput,
            ensureTargetAppActive: { [weak self] in
                guard let self else { return false }
                return wasPopoverOpen ? self.tracker.activateTargetAppIfNeeded() : false
            },
            completion: { [weak self] ok, msg in
                self?.store.showToast(msg, isWarning: !ok)
            }
        )
    }

    private func handleCopy(selectAll: Bool) {
        guard !isWithinPostDragGuard else { return }
        closePicker()
        KeyInjector.copyInputBoxContent(
            selectAllFirst: selectAll,
            targetApp: tracker.lastExternalApp,
            autoFocus: store.autoFocusChatInput
        ) { [weak self] ok, msg in
            self?.store.refreshClipboardPreview()
            self?.store.showToast(msg, isWarning: !ok)
        }
    }

    private func handleCutAll() {
        closePicker()
        KeyInjector.cutInputBoxContent(
            targetApp: tracker.lastExternalApp,
            autoFocus: store.autoFocusChatInput
        ) { [weak self] ok, msg in
            self?.store.refreshClipboardPreview()
            self?.store.showToast(msg, isWarning: !ok)
        }
    }

    private func handleClearInput() {
        closePicker()
        KeyInjector.clearInputBoxContent(
            targetApp: tracker.lastExternalApp,
            autoFocus: store.autoFocusChatInput
        ) { [weak self] ok, msg in
            self?.store.showToast(msg, isWarning: !ok)
        }
    }

    private func handlePaste(autoSend: Bool) {
        guard !isWithinPostDragGuard else { return }
        closePicker()
        KeyInjector.pasteIntoInputBox(
            autoSend: autoSend,
            targetApp: tracker.lastExternalApp,
            autoFocus: store.autoFocusChatInput
        ) { [weak self] ok, msg in
            self?.store.showToast(msg, isWarning: !ok)
        }
    }

    private func handlePasteHistoryItem(_ text: String, autoSend: Bool) {
        closePicker()
        KeyInjector.pasteSpecificText(
            text,
            autoSend: autoSend,
            targetApp: tracker.lastExternalApp,
            autoFocus: store.autoFocusChatInput
        ) { [weak self] ok, msg in
            self?.store.showToast(msg, isWarning: !ok)
        }
    }

    private func handleDoubaoVoiceStart(forceRestart: Bool = false) {
        guard !isWithinPostDragGuard else { return }
        closePicker()
        guard KeyInjector.isAccessibilityTrusted() else {
            store.showToast("未获得辅助功能权限，请点左侧橙色 ! 授权", isWarning: true)
            return
        }
        withAnimation(.spring(response: 0.30, dampingFraction: 0.72)) {
            store.isVoiceRecording = true
        }
        KeyInjector.triggerDoubaoVoice(
            targetApp: tracker.lastExternalApp,
            autoFocus: store.autoFocusChatInput,
            forceRestartService: forceRestart,
            onProgress: { [weak self] status in
                self?.store.showToast(status, duration: 4.0)
            }
        ) { [weak self] ok, msg in
            guard let self else { return }
            if !ok {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.76)) {
                    self.store.isVoiceRecording = false
                }
            }
            self.store.showToast(msg, isWarning: !ok)
        }
    }

    private func handleDoubaoVoiceFinishAndSend() {
        guard !store.isVoiceFinalizing else { return }
        KeyInjector.cancelPendingVoiceLaunch()
        closePicker()
        withAnimation(.spring(response: 0.26, dampingFraction: 0.76)) {
            store.isVoiceRecording = false
            store.isVoiceFinalizing = true
        }
        KeyInjector.finishDoubaoVoiceAndSend(
            targetApp: tracker.lastExternalApp,
            autoFocus: store.autoFocusChatInput,
            onProgress: { [weak self] status in
                self?.store.showToast(status, duration: 2.5)
            }
        ) { [weak self] ok, msg in
            guard let self else { return }
            withAnimation(.spring(response: 0.26, dampingFraction: 0.76)) {
                self.store.isVoiceFinalizing = false
            }
            self.store.showToast(msg, isWarning: !ok)
        }
    }

    private func handleDoubaoVoiceCancelOnly() {
        KeyInjector.cancelPendingVoiceLaunch()
        closePicker()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.76)) {
            store.isVoiceRecording = false
            store.isVoiceFinalizing = false
        }
        KeyInjector.cancelDoubaoVoiceOnly()
        store.showToast("已退出语音态")
    }

    // MARK: - Dedicated "固定提示词" Floating Drawer (Click-to-Expand)

    private func togglePromptDrawer() {
        guard !isWithinPostDragGuard else { return }
        if let drawer = promptDrawerPanel, drawer.isVisible {
            closePromptDrawer()
            return
        }
        closePicker()

        let drawerWidth: CGFloat = 420
        let drawerHeight: CGFloat = 370
        let barFrame = barPanel.frame

        let screen = NSScreen.screens.first(where: { $0.frame.intersects(barFrame) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let anchorX: CGFloat
        if latestPromptTriggerFrameInCanvas.width > 10 {
            anchorX = store.expandDirection == .left
                ? (barFrame.minX + latestPromptTriggerFrameInCanvas.maxX - drawerWidth)
                : (barFrame.minX + latestPromptTriggerFrameInCanvas.minX)
        } else {
            anchorX = store.expandDirection == .left
                ? (barFrame.maxX - drawerWidth - 12)
                : (barFrame.minX + 12)
        }
        let x = max(screen.minX + 12, min(anchorX, screen.maxX - drawerWidth - 12))

        // Open neatly right above the "提示词" trigger pill (or below the capsule if near top of screen)
        var y = barFrame.minY + 90
        if y + drawerHeight > screen.maxY - 12 {
            y = max(screen.minY + 12, barFrame.minY - drawerHeight - 6)
        }

        let rect = CGRect(x: x, y: y, width: drawerWidth, height: drawerHeight)
        let panel = CommandPickerPanel(contentRect: rect)
        panel.onDismissRequested = { [weak self] in
            self?.closePromptDrawer()
        }

        let drawerView = PromptDrawerView(
            store: store,
            onPickPrompt: { [weak self] item, autoSend in
                self?.runCommand(item, overrideAutoSend: autoSend)
            },
            onClose: { [weak self] in
                self?.closePromptDrawer()
            }
        )

        let hosting = NSHostingView(rootView: drawerView)
        hosting.frame = NSRect(origin: .zero, size: rect.size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting

        uiState.isPromptDrawerOpen = true
        promptDrawerPanel = panel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func closePromptDrawer() {
        uiState.isPromptDrawerOpen = false
        if let drawer = promptDrawerPanel {
            drawer.orderOut(nil)
            promptDrawerPanel = nil
        }
        rebuildActiveHitRects()
    }

    // MARK: - Searchable Command Picker

    private func toggleCommandPicker() {
        if let picker = pickerPanel, picker.isVisible {
            closePicker()
            return
        }
        closePromptDrawer()

        let pickerWidth: CGFloat = 500
        let pickerHeight: CGFloat = 460
        let barFrame = barPanel.frame

        let screen = NSScreen.screens.first(where: { $0.frame.intersects(barFrame) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let capsuleScreenMaxX = barFrame.minX + (latestCapsuleFrameInCanvas.width > 0 ? latestCapsuleFrameInCanvas.maxX : canvasSize.width - 12)
        let capsuleScreenMinX = barFrame.minX + (latestCapsuleFrameInCanvas.width > 0 ? latestCapsuleFrameInCanvas.minX : 12)

        var x = store.expandDirection == .left ? (capsuleScreenMaxX - pickerWidth) : capsuleScreenMinX
        x = max(screen.minX + 12, min(x, screen.maxX - pickerWidth - 12))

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
            button.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "AgentBar")
            button.toolTip = "AgentBar — 全能 AI 智能体悬浮快捷角标"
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
            title: "AgentBar v\(updater.currentVersion) · 当前：\(store.activeAppName)",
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

        // Visibility Mode Submenu
        let visSubmenu = NSMenu()
        let alwaysOnItem = NSMenuItem(title: "所有窗口全局常驻（含所有智能体与浏览器）", action: #selector(menuSetVisibilityAlwaysOn), keyEquivalent: "")
        alwaysOnItem.state = store.visibilityMode == .alwaysOn ? .on : .off
        alwaysOnItem.target = self
        visSubmenu.addItem(alwaysOnItem)

        let aiOnlyItem = NSMenuItem(title: "仅在 AI 智能体 / 开发应用前台显示", action: #selector(menuSetVisibilityAIOnly), keyEquivalent: "")
        aiOnlyItem.state = store.visibilityMode == .aiAndDevApps ? .on : .off
        aiOnlyItem.target = self
        visSubmenu.addItem(aiOnlyItem)

        if store.activeAppBundleId != "default" {
            visSubmenu.addItem(.separator())
            let isWhitelisted = store.whitelistedBundleIds.contains(store.activeAppBundleId)
            let whitelistItem = NSMenuItem(
                title: isWhitelisted ? "将「\(store.activeAppName)」移出白名单" : "将「\(store.activeAppName)」加入白名单",
                action: #selector(menuToggleCurrentAppWhitelist),
                keyEquivalent: ""
            )
            whitelistItem.target = self
            visSubmenu.addItem(whitelistItem)
        }

        let visParent = NSMenuItem(title: "显示范围", action: nil, keyEquivalent: "")
        visParent.submenu = visSubmenu
        menu.addItem(visParent)

        // Agent Command Profile Submenu
        let profileSubmenu = NSMenu()
        for profile in AgentProfile.allCases {
            let item = NSMenuItem(
                title: profile == .auto ? "\(profile.displayName)（当前：\(store.detectedProfile.displayName)）" : profile.displayName,
                action: #selector(menuSelectProfile(_:)),
                keyEquivalent: ""
            )
            item.representedObject = profile.rawValue
            item.state = store.preferredProfile == profile ? .on : .off
            item.target = self
            profileSubmenu.addItem(item)
        }
        if store.customPinnedIds != nil {
            profileSubmenu.addItem(.separator())
            let resetPins = NSMenuItem(title: "恢复按当前智能体自动匹配命令栏", action: #selector(menuResetAutoPins), keyEquivalent: "")
            resetPins.target = self
            profileSubmenu.addItem(resetPins)
        }
        let profileParent = NSMenuItem(title: "快捷命令方案", action: nil, keyEquivalent: "")
        profileParent.submenu = profileSubmenu
        menu.addItem(profileParent)

        // Expand Direction Submenu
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

        let followWin = NSMenuItem(
            title: "自动跟随当前窗口移动",
            action: #selector(menuToggleFollow),
            keyEquivalent: ""
        )
        followWin.state = store.followActiveWindow ? .on : .off
        followWin.target = self
        menu.addItem(followWin)

        let autoFocusItem = NSMenuItem(
            title: "语音 / 输入前自动强制聚焦对话框",
            action: #selector(menuToggleAutoFocus),
            keyEquivalent: ""
        )
        autoFocusItem.state = store.autoFocusChatInput ? .on : .off
        autoFocusItem.target = self
        menu.addItem(autoFocusItem)

        let resetPos = NSMenuItem(
            title: "重置「\(store.activeAppName)」角标位置",
            action: #selector(menuResetPosition),
            keyEquivalent: ""
        )
        resetPos.target = self
        menu.addItem(resetPos)

        menu.addItem(.separator())

        let rescan = NSMenuItem(
            title: "重新扫描全部本地 Skills（Antigravity / Codex / Claude / Cursor）",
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

        let quitItem = NSMenuItem(title: "退出 AgentBar", action: #selector(menuQuit), keyEquivalent: "q")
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

    @objc private func menuSetVisibilityAlwaysOn() {
        store.visibilityMode = .alwaysOn
        tracker.evaluateActiveApp(NSWorkspace.shared.frontmostApplication)
        store.showToast("已切换：所有窗口全局常驻")
    }

    @objc private func menuSetVisibilityAIOnly() {
        store.visibilityMode = .aiAndDevApps
        tracker.evaluateActiveApp(NSWorkspace.shared.frontmostApplication)
        store.showToast("已切换：仅在 AI 与开发应用显示")
    }

    @objc private func menuToggleCurrentAppWhitelist() {
        store.toggleWhitelist(bundleId: store.activeAppBundleId, appName: store.activeAppName)
        tracker.evaluateActiveApp(NSWorkspace.shared.frontmostApplication)
    }

    @objc private func menuSelectProfile(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let profile = AgentProfile(rawValue: raw) {
            store.preferredProfile = profile
            store.showToast("命令方案：\(profile.displayName)")
        }
    }

    @objc private func menuResetAutoPins() {
        store.resetPinnedToAutoProfile()
    }

    @objc private func menuSetExpandLeft() {
        store.expandDirection = .left
        store.resetBadgeOffset(for: store.activeAppBundleId)
        repositionBar(for: tracker.currentTargetWindowFrame(), bundleId: store.activeAppBundleId)
    }

    @objc private func menuSetExpandRight() {
        store.expandDirection = .right
        store.resetBadgeOffset(for: store.activeAppBundleId)
        repositionBar(for: tracker.currentTargetWindowFrame(), bundleId: store.activeAppBundleId)
    }

    @objc private func menuToggleFollow() {
        store.followActiveWindow.toggle()
        if store.followActiveWindow {
            repositionBar(for: tracker.currentTargetWindowFrame(), bundleId: store.activeAppBundleId)
        }
    }

    @objc private func menuToggleAutoFocus() {
        store.autoFocusChatInput.toggle()
        store.showToast(store.autoFocusChatInput ? "已开启：语音/输入前自动聚焦对话框" : "已关闭：自动聚焦对话框")
    }

    @objc private func menuResetPosition() {
        store.resetBadgeOffset(for: store.activeAppBundleId)
        if let frame = tracker.currentTargetWindowFrame() {
            repositionBar(for: frame, bundleId: store.activeAppBundleId)
        } else {
            isProgrammaticMove = true
            barPanel.setFrame(defaultScreenPosition(), display: true)
            isProgrammaticMove = false
        }
    }

    @objc private func menuRescanSkills() {
        store.refreshSkills(notifyWhenDone: true)
    }

    @objc private func menuOpenConfigDir() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/agent-bar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc private func menuRequestPermission() {
        store.showToast("正在打开系统设置 → 辅助功能…", duration: 2.5)
        KeyInjector.requestAccessibilityPermission()
    }

    @objc private func menuResetPermissionCacheAndRelaunch() {
        let bundleId = Bundle.main.bundleIdentifier ?? "com.local.agent-bar"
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
