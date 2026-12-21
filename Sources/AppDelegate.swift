import AppKit
import Combine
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
    private var tooltipPanel: TooltipOverlayPanel!
    private var hostingView: ClickThroughHostingView<FloatingBadgeView>!
    private var pickerPanel: CommandPickerPanel?
    private var promptDrawerPanel: CommandPickerPanel?
    private var statusItem: NSStatusItem!
    private var cancellables = Set<AnyCancellable>()

    private var isProgrammaticMove = false
    private var isUserHidden = false
    private var lastAnchorFrame: CGRect?
    /// Stored directly in AppKit bottom-left canvas coordinates (`(0,0)` = bottom-left of `barPanel`).
    private var latestCapsuleFrameInCanvas: CGRect = .zero
    private var latestPromptTriggerFrameInCanvas: CGRect = .zero
    private var latestVoiceControlsInCanvas = VoiceControlsFrames()
    private var lastKnownExpandedCapsuleWidth: CGFloat = 0
    private var lastKnownCollapsedCapsuleWidth: CGFloat = 0
    private var lastExpandedWidthSignature: Int = 0
    private var isCollapseAnimationInFlight = false
    private var collapsedWidthSettleUntil: TimeInterval = 0
    private var collapseShrinkWorkItem: DispatchWorkItem?

    private var hoverSamplerTimer: Timer?
    // Zero-allocation fixed 4-slot ring buffer for 60Hz hover velocity sampling
    private var sampleRingPos: (CGPoint, CGPoint, CGPoint, CGPoint) = (.zero, .zero, .zero, .zero)
    private var sampleRingTime: (TimeInterval, TimeInterval, TimeInterval, TimeInterval) = (0, 0, 0, 0)
    private var sampleRingCount: Int = 0
    private var sampleRingHead: Int = 0
    private var lastSampledPos: CGPoint = .zero
    private var outsideSinceTime: TimeInterval?

    // Live Doubao voice-overlay state sync (runs ONLY while `store.isVoiceRecording == true`, 0% idle CPU)
    private var voiceStateSyncTimer: Timer?
    private var voiceOverlaySeenInSession: Bool = false
    private var voiceOverlayMissingStreak: Int = 0
    private var voiceSessionActivatedTime: TimeInterval = 0
    private var isAutoResumingVoice: Bool = false
    private var consecutiveAutoResumeFailures: Int = 0
    private var lastAutoResumeTime: TimeInterval = 0
    private var shieldReFrontWorkItem: DispatchWorkItem?

    /// Full width/height used ONLY while `uiState.isExpanded || uiState.isPromptDrawerOpen` is active.
    /// While collapsed, `barPanel` physically shrinks to `~156x54` (exact badge size) so ZERO invisible ghost
    /// area ever exists over the underlying chat input box or editor!
    private let expandedCanvasSize = CGSize(width: 760, height: 88)
    private let collapsedCanvasHeight: CGFloat = 54
    private let tooltipPanelSize = CGSize(width: 504, height: 38)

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
        setupTooltipPanel()
        setupReactivePanelObservers()
        setupKeyInjectorHooks()
        setupStatusBarMenu()
        setupTrackerCallbacks()
        setupDirectionalHoverHooks()
        tracker.start()
        KeyInjector.configureDoubaoGuardian(
            enabled: store.doubaoGuardianEnabled,
            targetAppProvider: { [weak self] in self?.tracker.lastExternalApp }
        )
        updater.startAutomaticChecks()

        if !KeyInjector.isAccessibilityTrusted() {
            store.showToast("需授权辅助功能：点左侧橙色 ! 即可打开设置", isWarning: true, duration: 4.0)
        }
    }

    // MARK: - Setup Floating Badge Panel

    private func estimatedCollapsedPanelWidth(forVoiceRecording recording: Bool? = nil) -> CGFloat {
        let isRec = recording ?? store.isVoiceRecording
        if lastKnownCollapsedCapsuleWidth > 36 {
            let extraVoiceHeadroom: CGFloat = (isRec && lastKnownCollapsedCapsuleWidth < 175) ? 54 : 0
            return ceil(lastKnownCollapsedCapsuleWidth + FloatingBadgeView.outerPadding * 2 + extraVoiceHeadroom)
        }
        let slotEstimate = CGFloat(store.restingSlots.count) * 32 + 54 + (isRec ? 48 : 0)
        return max(148, ceil(slotEstimate + FloatingBadgeView.outerPadding * 2))
    }

    private func targetCollapsedPanelSize(forVoiceRecording recording: Bool? = nil) -> CGSize {
        CGSize(width: estimatedCollapsedPanelWidth(forVoiceRecording: recording), height: collapsedCanvasHeight)
    }

    /// Resizes `barPanel` while keeping its visual anchor corner (`bottomLeading` when `.right`, `bottomTrailing` when `.left`)
    /// pinned at the EXACT same screen pixel (`0.0pt` visual shift!) and flushing WindowServer's cached alpha hit-mask.
    private func resizeBarPanel(to targetSize: CGSize, flushShadowMask: Bool = true) {
        guard let barPanel else { return }
        let roundedSize = CGSize(width: ceil(targetSize.width), height: ceil(targetSize.height))
        let oldFrame = barPanel.frame
        let sizeChanged = abs(oldFrame.width - roundedSize.width) > 0.5 || abs(oldFrame.height - roundedSize.height) > 0.5
        if uiState.activeCanvasSize != roundedSize {
            uiState.activeCanvasSize = roundedSize
        }
        guard sizeChanged else {
            if flushShadowMask {
                barPanel.invalidateShadow()
            }
            return
        }

        let newOriginX: CGFloat
        if store.expandDirection == .left {
            newOriginX = oldFrame.maxX - roundedSize.width
            let dx = roundedSize.width - oldFrame.width
            if latestCapsuleFrameInCanvas.width > 0 {
                latestCapsuleFrameInCanvas.origin.x += dx
            }
            if latestPromptTriggerFrameInCanvas.width > 0 {
                latestPromptTriggerFrameInCanvas.origin.x += dx
            }
            if latestVoiceControlsInCanvas.sendRect.width > 0 {
                latestVoiceControlsInCanvas.sendRect.origin.x += dx
            }
            if latestVoiceControlsInCanvas.cancelRect.width > 0 {
                latestVoiceControlsInCanvas.cancelRect.origin.x += dx
            }
        } else {
            newOriginX = oldFrame.minX
        }

        let newFrame = CGRect(x: newOriginX, y: oldFrame.minY, width: roundedSize.width, height: roundedSize.height)
        isProgrammaticMove = true
        barPanel.setFrame(newFrame, display: true)
        isProgrammaticMove = false
        if flushShadowMask {
            barPanel.invalidateShadow()
        }
        rebuildActiveHitRects()
        syncTooltipOverlayVisibilityAndPosition()
    }

    private func expandBarPanelCanvasIfNeeded() {
        collapseShrinkWorkItem?.cancel()
        collapseShrinkWorkItem = nil
        isCollapseAnimationInFlight = false
        resizeBarPanel(to: expandedCanvasSize, flushShadowMask: false)
    }

    private func scheduleBarPanelCollapseShrink(after delay: TimeInterval = 0.34) {
        collapseShrinkWorkItem?.cancel()
        isCollapseAnimationInFlight = true
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.collapseShrinkWorkItem = nil
            self.isCollapseAnimationInFlight = false
            guard !self.uiState.isExpanded, !self.uiState.isPromptDrawerOpen else { return }
            self.resizeBarPanel(to: self.targetCollapsedPanelSize(), flushShadowMask: true)
        }
        collapseShrinkWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func setupBarPanel() {
        let initialSize = targetCollapsedPanelSize()
        uiState.activeCanvasSize = initialSize
        let initialFrame = defaultScreenPosition(for: initialSize)
        barPanel = NonActivatingPanel(contentRect: initialFrame)
        barPanel.onWindowDragEnded = { [weak self] in
            self?.saveCurrentWindowOffsetAfterDrag()
        }

        let badgeView = FloatingBadgeView(
            store: store,
            uiState: uiState,
            onCapsuleFrameChanged: { [weak self] appKitRect in
                self?.updateCapsuleHitRect(fromAppKitCanvasRect: appKitRect)
            },
            onPromptTriggerFrameChanged: { [weak self] appKitRect in
                self?.updatePromptTriggerHitRect(fromAppKitCanvasRect: appKitRect)
            },
            onVoiceControlsFrameChanged: { [weak self] frames in
                self?.latestVoiceControlsInCanvas = frames
                self?.syncVoiceShieldGeometry()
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
            onOpenDoubaoSettings: {
                KeyInjector.openDoubaoSettingsApp()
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
        hostingView.frame = NSRect(origin: .zero, size: initialSize)
        hostingView.autoresizingMask = [.width, .height]
        hostingView.activeHitRects = [CGRect(origin: .zero, size: initialSize)]
        barPanel.contentView = hostingView

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleBarDidMove(_:)),
            name: NSWindow.didMoveNotification,
            object: barPanel
        )
    }

    private func setupTooltipPanel() {
        tooltipPanel = TooltipOverlayPanel(contentRect: NSRect(origin: .zero, size: tooltipPanelSize))
        let tipView = FloatingTooltipOverlayView(store: store, uiState: uiState)
        let tipHosting = NSHostingView(rootView: tipView)
        tipHosting.frame = NSRect(origin: .zero, size: tooltipPanelSize)
        tipHosting.autoresizingMask = [.width, .height]
        tooltipPanel.contentView = tipHosting
    }

    private func setupReactivePanelObservers() {
        Publishers.CombineLatest(store.$toastMessage, uiState.$hoverHint)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in
                self?.syncTooltipOverlayVisibilityAndPosition()
            }
            .store(in: &cancellables)

        store.$isVoiceRecording
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] recording in
                guard let self, !self.uiState.isExpanded, !self.uiState.isPromptDrawerOpen, !self.isCollapseAnimationInFlight else { return }
                self.collapsedWidthSettleUntil = CACurrentMediaTime() + 0.36
                if recording {
                    // Pre-widen collapsed capsule immediately so waveform + `×` button spring open without clipping
                    let preW = max(self.barPanel.frame.width, self.targetCollapsedPanelSize(forVoiceRecording: true).width)
                    self.resizeBarPanel(to: CGSize(width: preW, height: self.collapsedCanvasHeight), flushShadowMask: false)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.37) { [weak self] in
                    guard let self, !self.uiState.isExpanded, !self.uiState.isPromptDrawerOpen, !self.isCollapseAnimationInFlight else { return }
                    let exactW = self.latestCapsuleFrameInCanvas.width > 30
                        ? ceil(self.latestCapsuleFrameInCanvas.width + FloatingBadgeView.outerPadding * 2)
                        : self.targetCollapsedPanelSize(forVoiceRecording: self.store.isVoiceRecording).width
                    self.resizeBarPanel(to: CGSize(width: exactW, height: self.collapsedCanvasHeight), flushShadowMask: true)
                }
            }
            .store(in: &cancellables)

        store.$restingSlots
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.lastKnownCollapsedCapsuleWidth = 0
                self.collapsedWidthSettleUntil = CACurrentMediaTime() + 0.40
                if !self.uiState.isExpanded && !self.uiState.isPromptDrawerOpen && !self.isCollapseAnimationInFlight {
                    let preW = max(self.barPanel.frame.width, self.targetCollapsedPanelSize().width)
                    self.resizeBarPanel(to: CGSize(width: preW, height: self.collapsedCanvasHeight), flushShadowMask: false)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.41) { [weak self] in
                        guard let self, !self.uiState.isExpanded, !self.uiState.isPromptDrawerOpen, !self.isCollapseAnimationInFlight else { return }
                        let exactW = self.latestCapsuleFrameInCanvas.width > 30
                            ? ceil(self.latestCapsuleFrameInCanvas.width + FloatingBadgeView.outerPadding * 2)
                            : self.targetCollapsedPanelSize().width
                        self.resizeBarPanel(to: CGSize(width: exactW, height: self.collapsedCanvasHeight), flushShadowMask: true)
                    }
                }
            }
            .store(in: &cancellables)
    }

    private func syncTooltipOverlayVisibilityAndPosition() {
        guard let tooltipPanel, let barPanel else { return }
        let shouldShow = !isUserHidden && barPanel.isVisible && (store.toastMessage != nil || uiState.hoverHint != nil)
        guard shouldShow else {
            if tooltipPanel.isVisible {
                tooltipPanel.orderOut(nil)
            }
            return
        }

        let barFrame = barPanel.frame
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(barFrame) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let hasPromptPill = uiState.isExpanded || uiState.isPromptDrawerOpen
        let promptSpan: CGFloat
        if hasPromptPill {
            let pw = latestPromptTriggerFrameInCanvas.width > 10
                ? latestPromptTriggerFrameInCanvas.width
                : (store.fixedPrompts.isEmpty ? 76 : 92)
            promptSpan = pw + 6
        } else {
            promptSpan = 0
        }

        var tipX: CGFloat
        if store.expandDirection == .left {
            tipX = barFrame.maxX - promptSpan - tooltipPanelSize.width
        } else {
            tipX = barFrame.minX + promptSpan
        }
        tipX = max(screen.minX + 6, min(tipX, screen.maxX - tooltipPanelSize.width - 6))
        let tipY = min(screen.maxY - tooltipPanelSize.height - 4, barFrame.minY + 49)

        tooltipPanel.setFrame(CGRect(x: tipX, y: tipY, width: tooltipPanelSize.width, height: tooltipPanelSize.height), display: true)
        if !tooltipPanel.isVisible {
            tooltipPanel.orderFrontRegardless()
        }
    }

    private func updateCapsuleHitRect(fromAppKitCanvasRect appKitRect: CGRect) {
        guard appKitRect.width > 10, appKitRect.height > 10 else { return }
        latestCapsuleFrameInCanvas = appKitRect

        if uiState.isExpanded && appKitRect.width > 180 {
            let sig = expandedLayoutSignature()
            if sig != lastExpandedWidthSignature {
                lastExpandedWidthSignature = sig
                lastKnownExpandedCapsuleWidth = appKitRect.width
            } else if appKitRect.width > lastKnownExpandedCapsuleWidth {
                lastKnownExpandedCapsuleWidth = appKitRect.width
            }
        } else if !uiState.isExpanded && !uiState.isPromptDrawerOpen && !isCollapseAnimationInFlight && appKitRect.width < 320 {
            lastKnownCollapsedCapsuleWidth = appKitRect.width
            let desiredW = ceil(appKitRect.width + FloatingBadgeView.outerPadding * 2)
            let needsImmediateGrow = desiredW > barPanel.frame.width + 0.5
            let canShrinkNow = CACurrentMediaTime() >= collapsedWidthSettleUntil && (barPanel.frame.width - desiredW) > 1.5
            if needsImmediateGrow || canShrinkNow {
                resizeBarPanel(to: CGSize(width: desiredW, height: collapsedCanvasHeight), flushShadowMask: canShrinkNow)
                return
            }
        }
        rebuildActiveHitRects()
    }

    private func updatePromptTriggerHitRect(fromAppKitCanvasRect appKitRect: CGRect) {
        latestPromptTriggerFrameInCanvas = appKitRect
        rebuildActiveHitRects()
        if uiState.isExpanded || uiState.isPromptDrawerOpen {
            syncTooltipOverlayVisibilityAndPosition()
        }
    }

    @inline(__always)
    private func expandedLayoutSignature() -> Int {
        store.expandedTrayCommands.count * 31
            + store.restingSlots.count * 7
            + (store.isVoiceRecording ? 1 : 0)
    }

    /// Single source of truth for all currently active interactive UI regions in AppKit canvas coordinates (bottom-left origin).
    /// Includes a frame-1 layout fallback for the hover-revealed "提示词" trigger pill before SwiftUI's preference callback arrives.
    private func activeCanvasUIRects() -> (capsule: CGRect?, promptTrigger: CGRect?) {
        let panelSize = barPanel?.frame.size ?? uiState.activeCanvasSize
        let capsuleRect: CGRect?
        if latestCapsuleFrameInCanvas.width > 10, latestCapsuleFrameInCanvas.height > 10 {
            capsuleRect = latestCapsuleFrameInCanvas
        } else {
            capsuleRect = nil
        }

        let promptRect: CGRect?
        if uiState.isExpanded || uiState.isPromptDrawerOpen {
            if latestPromptTriggerFrameInCanvas.width > 10, latestPromptTriggerFrameInCanvas.height > 10 {
                promptRect = latestPromptTriggerFrameInCanvas
            } else if let cap = capsuleRect {
                // Exact VStack(spacing: 7) frame-1 layout prediction so flicking upward on frame 1 never collapses!
                let estW: CGFloat = store.fixedPrompts.isEmpty ? 76 : 92
                let estH: CGFloat = 26
                let estX = store.expandDirection == .left ? (cap.maxX - estW) : cap.minX
                let estY = min(panelSize.height - estH, cap.maxY + 7)
                promptRect = CGRect(x: estX, y: estY, width: estW, height: estH)
            } else {
                promptRect = nil
            }
        } else {
            promptRect = nil
        }

        return (capsuleRect, promptRect)
    }

    private func rebuildActiveHitRects() {
        let panelSize = barPanel?.frame.size ?? uiState.activeCanvasSize
        let regions = activeCanvasUIRects()
        var rects: [CGRect] = []
        rects.reserveCapacity(3)
        let cushion: CGFloat = 1

        func clampToCanvas(_ r: CGRect) -> CGRect {
            let minX = max(0, r.minX)
            let minY = max(0, r.minY)
            let maxX = min(panelSize.width, r.maxX)
            let maxY = min(panelSize.height, r.maxY)
            return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
        }

        if let cap = regions.capsule {
            rects.append(clampToCanvas(cap.insetBy(dx: -cushion, dy: -cushion)))
        }
        if let prompt = regions.promptTrigger {
            rects.append(clampToCanvas(prompt.insetBy(dx: -cushion, dy: -cushion)))
        }
        if let cap = regions.capsule, let prompt = regions.promptTrigger,
           let bridge = MultiRegionHoverSolver.adjacentBridgeRect(between: cap, and: prompt) {
            rects.append(clampToCanvas(bridge))
        }

        hostingView?.activeHitRects = rects
        syncVoiceShieldGeometry()
    }

    private func syncVoiceShieldGeometry() {
        guard let barPanel else { return }
        let primaryH = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.screens.first?.frame.height
            ?? 900
        let origin = barPanel.frame.origin
        let capScreen = latestCapsuleFrameInCanvas.width > 10
            ? latestCapsuleFrameInCanvas.offsetBy(dx: origin.x, dy: origin.y)
            : .zero
        let sendScreen = latestVoiceControlsInCanvas.sendRect.width > 4
            ? latestVoiceControlsInCanvas.sendRect.offsetBy(dx: origin.x, dy: origin.y)
            : capScreen
        let cancelScreen = latestVoiceControlsInCanvas.cancelRect.width > 4
            ? latestVoiceControlsInCanvas.cancelRect.offsetBy(dx: origin.x, dy: origin.y)
            : .zero

        KeyInjector.updateVoiceInputShieldGeometry(
            primaryScreenHeight: primaryH,
            capsuleAppKitRect: capScreen,
            voiceSendAppKitRect: sendScreen,
            voiceCancelAppKitRect: cancelScreen
        )
    }

    // MARK: - Precision 60Hz Generalized Multi-Region Directional Hover Intent Sampler

    private func setupDirectionalHoverHooks() {
        uiState.onExpandedStateChanged = { [weak self] expanded in
            guard let self else { return }
            self.lastSampledPos = CGPoint(x: CGFloat.nan, y: CGFloat.nan)
            if expanded {
                self.expandBarPanelCanvasIfNeeded()
                self.rebuildActiveHitRects()
                self.startMouseIntentMonitoring()
            } else {
                self.stopMouseIntentMonitoring()
                self.rebuildActiveHitRects()
                if !self.uiState.isPromptDrawerOpen {
                    self.scheduleBarPanelCollapseShrink()
                }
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
        lastSampledPos = CGPoint(x: CGFloat.nan, y: CGFloat.nan)
    }

    @objc private func handleMenuEndTracking() {
        uiState.isContextMenuOpen = false
        outsideSinceTime = nil
        lastSampledPos = CGPoint(x: CGFloat.nan, y: CGFloat.nan)
    }

    private func startMouseIntentMonitoring() {
        guard hoverSamplerTimer == nil else { return }
        let startPos = NSEvent.mouseLocation
        let now = CACurrentMediaTime()
        sampleRingPos = (startPos, startPos, startPos, startPos)
        sampleRingTime = (now, now, now, now)
        sampleRingCount = 1
        sampleRingHead = 0
        lastSampledPos = CGPoint(x: CGFloat.nan, y: CGFloat.nan)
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
        lastSampledPos = CGPoint(x: CGFloat.nan, y: CGFloat.nan)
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

    /// Computes all active visible UI regions and their projected animation targets in global AppKit screen coordinates.
    private func activeScreenHoverTargets() -> (visible: [CGRect], targets: [MultiRegionHoverSolver.TargetRegion]) {
        let origin = barPanel.frame.origin
        let localRegions = activeCanvasUIRects()

        var visible: [CGRect] = []
        var targets: [MultiRegionHoverSolver.TargetRegion] = []
        visible.reserveCapacity(2)
        targets.reserveCapacity(2)

        if let localCap = localRegions.capsule {
            let capScreen = localCap.offsetBy(dx: origin.x, dy: origin.y)
            visible.append(capScreen)

            // Predict the real final expanded width while the spring animation is still growing
            let sig = expandedLayoutSignature()
            if sig != lastExpandedWidthSignature {
                lastExpandedWidthSignature = sig
                lastKnownExpandedCapsuleWidth = 0
            }
            let fallbackExpandedWidth = min(
                expandedCanvasSize.width - 12,
                max(
                    capScreen.width + 140,
                    CGFloat(store.restingSlots.count) * 44
                        + CGFloat(store.expandedTrayCommands.count) * 66
                        + 96
                )
            )
            let expectedExpandedWidth = lastKnownExpandedCapsuleWidth > 180
                ? lastKnownExpandedCapsuleWidth
                : fallbackExpandedWidth

            if capScreen.width < expectedExpandedWidth - 8 {
                let projected: CGRect
                let growthDir: CGVector
                if store.expandDirection == .right {
                    let maxW = min(expectedExpandedWidth, (barPanel.frame.maxX - 12) - capScreen.minX)
                    projected = CGRect(x: capScreen.minX, y: capScreen.minY, width: max(capScreen.width, maxW), height: capScreen.height)
                    growthDir = CGVector(dx: 1, dy: 0)
                } else {
                    let maxW = min(expectedExpandedWidth, capScreen.maxX - (barPanel.frame.minX + 12))
                    let w = max(capScreen.width, maxW)
                    projected = CGRect(x: capScreen.maxX - w, y: capScreen.minY, width: w, height: capScreen.height)
                    growthDir = CGVector(dx: -1, dy: 0)
                }
                targets.append(MultiRegionHoverSolver.TargetRegion(
                    exactRect: capScreen,
                    projectedRect: projected,
                    growthDir: growthDir
                ))
            } else {
                targets.append(MultiRegionHoverSolver.TargetRegion(
                    exactRect: capScreen,
                    projectedRect: capScreen,
                    growthDir: .zero
                ))
            }
        }

        if let localPrompt = localRegions.promptTrigger {
            let promptScreen = localPrompt.offsetBy(dx: origin.x, dy: origin.y)
            visible.append(promptScreen)
            let isAppearing = latestPromptTriggerFrameInCanvas.width <= 10
            targets.append(MultiRegionHoverSolver.TargetRegion(
                exactRect: promptScreen,
                projectedRect: promptScreen,
                growthDir: isAppearing ? CGVector(dx: 0, dy: 1) : .zero
            ))
        }

        return (visible, targets)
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
            lastSampledPos = CGPoint(x: CGFloat.nan, y: CGFloat.nan)
            return
        }

        let pos = NSEvent.mouseLocation
        // Ultra-fast early exit (~10ns) when pointer hasn't moved and we're already inside an active UI region
        if pos == lastSampledPos && outsideSinceTime == nil {
            return
        }
        lastSampledPos = pos

        let now = CACurrentMediaTime()
        pushRingSample(pos: pos, time: now)

        // Pick oldest sample within ~65ms window with zero heap allocations
        var refPos = pos
        for offset in stride(from: sampleRingCount - 1, through: 0, by: -1) {
            let idx = (sampleRingHead - offset + 4) & 3
            if now - ringTime(idx) <= 0.065 {
                refPos = ringPos(idx)
                break
            }
        }

        let velocity = CGVector(dx: pos.x - refPos.x, dy: pos.y - refPos.y)
        let speed = hypot(velocity.dx, velocity.dy)
        let (visibleRects, targetRegions) = activeScreenHoverTargets()

        // Step 1: Cursor inside ANY visible UI region (with 2pt visual border cushion)
        for rect in visibleRects {
            if rect.insetBy(dx: -2, dy: -2).contains(pos) {
                outsideSinceTime = nil
                uiState.cancelPendingCollapse()
                return
            }
        }

        // Step 2: Cursor inside ANY seamless bridge between adjacent UI regions (e.g. 7pt vertical gap to "提示词")
        if visibleRects.count >= 2 {
            for i in 0..<(visibleRects.count - 1) {
                for j in (i + 1)..<visibleRects.count {
                    if let bridge = MultiRegionHoverSolver.adjacentBridgeRect(between: visibleRects[i], and: visibleRects[j]),
                       bridge.contains(pos) {
                        outsideSinceTime = nil
                        uiState.cancelPendingCollapse()
                        return
                    }
                }
            }
        }

        // Step 3: Cursor is outside all UI regions — check generalized multi-region directional intent!
        if outsideSinceTime == nil {
            outsideSinceTime = now
        }
        let elapsedOutside = now - (outsideSinceTime ?? now)

        let aimingAtUI = MultiRegionHoverSolver.isAimingTowardAnyRegion(
            pos: pos,
            velocity: velocity,
            speed: speed,
            regions: targetRegions,
            elapsedOutside: elapsedOutside
        )

        if aimingAtUI {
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
                self.tooltipPanel?.orderOut(nil)
                self.closePicker()
                self.closePromptDrawer()
                return
            }
            if shouldShow {
                if !self.barPanel.isVisible {
                    self.barPanel.orderFrontRegardless()
                }
                self.syncTooltipOverlayVisibilityAndPosition()
            } else {
                self.uiState.collapseImmediatelyIfUnlocked()
                self.barPanel.orderOut(nil)
                self.tooltipPanel?.orderOut(nil)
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

    private func defaultScreenPosition(for size: CGSize? = nil) -> CGRect {
        let panelSize = size ?? barPanel?.frame.size ?? targetCollapsedPanelSize()
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x: CGFloat
        if store.expandDirection == .left {
            x = screen.maxX - panelSize.width - 24
        } else {
            x = screen.minX + 276
        }
        let y = screen.minY + 158
        return CGRect(x: x, y: y, width: panelSize.width, height: panelSize.height)
    }

    private func repositionBar(for anchorFrame: CGRect?, bundleId: String) {
        guard let anchor = anchorFrame, let barPanel else { return }
        let offset = store.badgeOffset(for: bundleId)
        let panelSize = barPanel.frame.size

        let rawX: CGFloat
        if store.expandDirection == .left {
            rawX = anchor.maxX + offset.x - panelSize.width
        } else {
            rawX = anchor.minX + offset.x
        }
        let rawY = anchor.minY + offset.y

        let clamped = clampVisibleBadgeToScreen(
            CGRect(x: rawX, y: rawY, width: panelSize.width, height: panelSize.height),
            anchor: anchor
        )

        isProgrammaticMove = true
        barPanel.setFrame(clamped, display: true)
        isProgrammaticMove = false
        syncTooltipOverlayVisibilityAndPosition()
    }

    private func clampVisibleBadgeToScreen(_ panelRect: CGRect, anchor: CGRect) -> CGRect {
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var r = panelRect
        let w = panelRect.width
        let badgeVisualWidth: CGFloat = min(w, 155)
        if store.expandDirection == .left {
            let minX = screen.minX - (w - badgeVisualWidth)
            let maxX = screen.maxX - w + 6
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
        syncVoiceShieldGeometry()
        syncTooltipOverlayVisibilityAndPosition()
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
            return self.latestCapsuleFrameInCanvas.offsetBy(
                dx: self.barPanel.frame.minX,
                dy: self.barPanel.frame.minY
            )
        }
        KeyInjector.configureVoiceInputShieldCallbacks(
            onFinishAndSend: { [weak self] in
                self?.handleDoubaoVoiceFinishAndSend()
            },
            onCancelOnly: { [weak self] in
                self?.handleDoubaoVoiceCancelOnly()
            },
            onBlockedHint: { [weak self] in
                self?.store.showToast("语音防打断锁定中 · 再次点击「发送」结束（× 仅结束不发）", duration: 1.8)
            },
            onDragDelta: { [weak self] delta in
                guard let self else { return }
                let cur = self.barPanel.frame.origin
                self.barPanel.setFrameOrigin(NSPoint(x: cur.x + delta.x, y: cur.y + delta.y))
                self.syncVoiceShieldGeometry()
            },
            onDragEnded: { [weak self] in
                self?.saveCurrentWindowOffsetAfterDrag()
            }
        )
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

    /// Recreates AgentBar's dual-layer `.headInsertEventTap` AFTER Doubao's voice panel opens (plus a +0.22s
    /// follow-up re-front) so AgentBar always sits at #1 LIFO head ahead of Doubao's `0x1001ca4c8` & `0x1001ca900` taps!
    private func activateAndReFrontVoiceShield() {
        shieldReFrontWorkItem?.cancel()
        shieldReFrontWorkItem = nil
        syncVoiceShieldGeometry()
        guard store.voiceAntiInterruptLock, store.isVoiceRecording, !store.isVoiceFinalizing else { return }
        KeyInjector.activateVoiceInputShield(recreateAtHead: true)

        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.store.voiceAntiInterruptLock,
                  self.store.isVoiceRecording,
                  !self.store.isVoiceFinalizing else { return }
            self.syncVoiceShieldGeometry()
            KeyInjector.activateVoiceInputShield(recreateAtHead: true)
        }
        shieldReFrontWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
    }

    private func handleDoubaoVoiceStart(forceRestart: Bool = false) {
        guard !isWithinPostDragGuard else { return }
        closePicker()
        guard KeyInjector.isAccessibilityTrusted() else {
            store.showToast("未获得辅助功能权限，请点左侧橙色 ! 授权", isWarning: true)
            return
        }
        isAutoResumingVoice = false
        consecutiveAutoResumeFailures = 0
        lastAutoResumeTime = 0
        withAnimation(.spring(response: 0.30, dampingFraction: 0.72)) {
            store.isVoiceRecording = true
        }
        syncVoiceShieldGeometry()
        if store.voiceAntiInterruptLock {
            KeyInjector.activateVoiceInputShield(recreateAtHead: false)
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
            guard self.store.isVoiceRecording, !self.store.isVoiceFinalizing else { return }
            if ok {
                self.activateAndReFrontVoiceShield()
                self.startVoiceOverlayStateSync()
            } else {
                self.shieldReFrontWorkItem?.cancel()
                self.shieldReFrontWorkItem = nil
                KeyInjector.deactivateVoiceInputShield()
                self.stopVoiceOverlayStateSync()
                withAnimation(.spring(response: 0.28, dampingFraction: 0.76)) {
                    self.store.isVoiceRecording = false
                }
            }
            self.store.showToast(msg, isWarning: !ok)
        }
    }

    private func handleDoubaoVoiceFinishAndSend() {
        guard !store.isVoiceFinalizing else { return }
        shieldReFrontWorkItem?.cancel()
        shieldReFrontWorkItem = nil
        KeyInjector.deactivateVoiceInputShield()
        KeyInjector.cancelPendingVoiceLaunch()
        stopVoiceOverlayStateSync()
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
        shieldReFrontWorkItem?.cancel()
        shieldReFrontWorkItem = nil
        KeyInjector.deactivateVoiceInputShield()
        KeyInjector.cancelPendingVoiceLaunch()
        stopVoiceOverlayStateSync()
        closePicker()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.76)) {
            store.isVoiceRecording = false
            store.isVoiceFinalizing = false
        }
        KeyInjector.cancelDoubaoVoiceOnly()
        store.showToast("已退出语音态")
    }

    /// Watches Doubao's actual floating dictation window ONLY while `store.isVoiceRecording == true`.
    /// - When `store.voiceAntiInterruptLock == true`: seamlessly re-summons Doubao Voice within ~180ms whenever
    ///   Doubao's internal ~4.5s VAD silence timer (`waiting_full_vad_close`) auto-closes the bar, so voice input
    ///   stays continuously alive until the user explicitly clicks AgentBar's Send or `×` button!
    /// - When `store.voiceAntiInterruptLock == false`: resets `store.isVoiceRecording = false` on external close.
    private func startVoiceOverlayStateSync() {
        stopVoiceOverlayStateSync()
        voiceOverlaySeenInSession = KeyInjector.isDoubaoVoiceOverlayVisible()
        voiceOverlayMissingStreak = 0
        voiceSessionActivatedTime = CACurrentMediaTime()

        let timer = Timer(timeInterval: 0.22, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollVoiceOverlayLiveness()
            }
        }
        timer.tolerance = 0.06
        RunLoop.main.add(timer, forMode: .common)
        voiceStateSyncTimer = timer
    }

    private func stopVoiceOverlayStateSync() {
        shieldReFrontWorkItem?.cancel()
        shieldReFrontWorkItem = nil
        voiceStateSyncTimer?.invalidate()
        voiceStateSyncTimer = nil
        voiceOverlayMissingStreak = 0
        isAutoResumingVoice = false
        consecutiveAutoResumeFailures = 0
    }

    private func pollVoiceOverlayLiveness() {
        guard store.isVoiceRecording, !store.isVoiceFinalizing else {
            stopVoiceOverlayStateSync()
            return
        }
        if KeyInjector.isDoubaoVoiceOverlayVisible()
            || (voiceOverlaySeenInSession && KeyInjector.hasAnyDoubaoASRWindowCandidate()) {
            voiceOverlaySeenInSession = true
            voiceOverlayMissingStreak = 0
            consecutiveAutoResumeFailures = 0
            return
        }
        let now = CACurrentMediaTime()
        // Grace period right after initial launch before treating missing overlay as closed
        let elapsed = now - voiceSessionActivatedTime
        guard voiceOverlaySeenInSession || elapsed > 1.2 else { return }

        voiceOverlayMissingStreak += 1

        // Continuous Keep-Alive when Anti-Interrupt Lock is enabled (with 3-minute unattended safety cap):
        // Require >=3 consecutive `0-onscreen` checks (~0.66s) so Doubao's `isClosing` animation has fully settled
        // and we NEVER toggle an active recording off during a frame transition!
        if store.voiceAntiInterruptLock && elapsed < 180.0 {
            guard voiceOverlayMissingStreak >= 3 else { return }
            guard !isAutoResumingVoice, (now - lastAutoResumeTime) >= 0.85 else { return }
            if consecutiveAutoResumeFailures < 3 {
                isAutoResumingVoice = true
                lastAutoResumeTime = now
                KeyInjector.quickResumeDoubaoVoice(
                    targetApp: tracker.lastExternalApp,
                    autoFocus: store.autoFocusChatInput
                ) { [weak self] appeared in
                    guard let self else { return }
                    self.isAutoResumingVoice = false
                    guard self.store.isVoiceRecording, !self.store.isVoiceFinalizing else { return }
                    if appeared {
                        self.consecutiveAutoResumeFailures = 0
                        self.voiceOverlaySeenInSession = true
                        self.voiceOverlayMissingStreak = 0
                        self.activateAndReFrontVoiceShield()
                    } else {
                        self.consecutiveAutoResumeFailures += 1
                        if self.consecutiveAutoResumeFailures >= 3 {
                            KeyInjector.deactivateVoiceInputShield()
                            self.stopVoiceOverlayStateSync()
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                                self.store.isVoiceRecording = false
                            }
                            self.store.showToast("豆包语音已断开，请检查网络或麦克风", isWarning: true)
                        }
                    }
                }
                return
            }
        }

        if voiceOverlayMissingStreak >= 3 {
            KeyInjector.deactivateVoiceInputShield()
            stopVoiceOverlayStateSync()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                store.isVoiceRecording = false
            }
        }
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

        expandBarPanelCanvasIfNeeded()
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
        outsideSinceTime = nil
        lastSampledPos = CGPoint(x: CGFloat.nan, y: CGFloat.nan)
        rebuildActiveHitRects()
        if !uiState.isExpanded {
            scheduleBarPanelCollapseShrink(after: 0.12)
        }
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

        let capsuleScreenMaxX = barFrame.minX + (latestCapsuleFrameInCanvas.width > 0 ? latestCapsuleFrameInCanvas.maxX : barFrame.width - 6)
        let capsuleScreenMinX = barFrame.minX + (latestCapsuleFrameInCanvas.width > 0 ? latestCapsuleFrameInCanvas.minX : 6)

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
        outsideSinceTime = nil
        lastSampledPos = CGPoint(x: CGFloat.nan, y: CGFloat.nan)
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

        let antiInterruptItem = NSMenuItem(
            title: "语音防打断锁定（录音中屏蔽按键与点击，仅点发送结束）",
            action: #selector(menuToggleVoiceAntiInterrupt),
            keyEquivalent: ""
        )
        antiInterruptItem.state = store.voiceAntiInterruptLock ? .on : .off
        antiInterruptItem.target = self
        menu.addItem(antiInterruptItem)

        let guardianItem = NSMenuItem(
            title: "豆包底层伴生修复守护（官方 IPC 热激活全局语音 & 崩溃预热）",
            action: #selector(menuToggleDoubaoGuardian),
            keyEquivalent: ""
        )
        guardianItem.state = store.doubaoGuardianEnabled ? .on : .off
        guardianItem.target = self
        menu.addItem(guardianItem)

        let openDoubaoSettings = NSMenuItem(
            title: "打开豆包输入法设置…",
            action: #selector(menuOpenDoubaoSettings),
            keyEquivalent: ""
        )
        openDoubaoSettings.target = self
        menu.addItem(openDoubaoSettings)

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
            tooltipPanel?.orderOut(nil)
            closePicker()
            closePromptDrawer()
        } else {
            barPanel.orderFrontRegardless()
            syncTooltipOverlayVisibilityAndPosition()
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

    @objc private func menuOpenDoubaoSettings() {
        KeyInjector.openDoubaoSettingsApp()
    }

    @objc private func menuToggleDoubaoGuardian() {
        store.doubaoGuardianEnabled.toggle()
        KeyInjector.configureDoubaoGuardian(
            enabled: store.doubaoGuardianEnabled,
            targetAppProvider: { [weak self] in self?.tracker.lastExternalApp }
        )
        store.showToast(store.doubaoGuardianEnabled ? "已开启豆包底层伴生修复守护" : "已关闭豆包底层守护")
    }

    @objc private func menuToggleVoiceAntiInterrupt() {
        store.voiceAntiInterruptLock.toggle()
        if !store.voiceAntiInterruptLock {
            KeyInjector.deactivateVoiceInputShield()
        }
        store.showToast(store.voiceAntiInterruptLock ? "已开启语音防打断锁定" : "已关闭语音防打断锁定")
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

// MARK: - Generalized Multi-Region UI Hover & Directional Intent Solver

/// Direction-agnostic 2D geometry engine for multi-region floating UI hover retention.
/// Handles arbitrary combinations of active UI regions (horizontal, vertical, stacked, L-shaped, diagonal)
/// using exact AABB containment, automatic inter-region gap bridging, convex outward-normal rejection,
/// and adaptive-cone 2D slab ray-AABB intersection.
private enum MultiRegionHoverSolver {
    struct TargetRegion {
        let exactRect: CGRect
        /// Projected final footprint while a region is animating open; equals `exactRect` once settled.
        let projectedRect: CGRect
        /// Unit growth vector while animating (e.g. `(1, 0)` for rightward spring); `.zero` when static.
        let growthDir: CGVector
    }

    /// Computes a tight seamless bridge rect strictly connecting two adjacent UI regions
    /// separated by a small layout gap (`<= maxGap`) with overlapping span on the orthogonal axis.
    static func adjacentBridgeRect(
        between a: CGRect,
        and b: CGRect,
        maxGap: CGFloat = 14,
        lateralPad: CGFloat = 3
    ) -> CGRect? {
        // Vertical stack (one region directly above/below the other)
        let overlapMinX = max(a.minX, b.minX)
        let overlapMaxX = min(a.maxX, b.maxX)
        if overlapMaxX > overlapMinX {
            let gapBAboveA = b.minY - a.maxY
            if gapBAboveA >= -2 && gapBAboveA <= maxGap {
                return CGRect(
                    x: overlapMinX - lateralPad,
                    y: a.maxY - 2,
                    width: (overlapMaxX - overlapMinX) + lateralPad * 2,
                    height: max(0, gapBAboveA) + 4
                )
            }
            let gapAAboveB = a.minY - b.maxY
            if gapAAboveB >= -2 && gapAAboveB <= maxGap {
                return CGRect(
                    x: overlapMinX - lateralPad,
                    y: b.maxY - 2,
                    width: (overlapMaxX - overlapMinX) + lateralPad * 2,
                    height: max(0, gapAAboveB) + 4
                )
            }
        }

        // Horizontal adjacency (side-by-side)
        let overlapMinY = max(a.minY, b.minY)
        let overlapMaxY = min(a.maxY, b.maxY)
        if overlapMaxY > overlapMinY {
            let gapBRightOfA = b.minX - a.maxX
            if gapBRightOfA >= -2 && gapBRightOfA <= maxGap {
                return CGRect(
                    x: a.maxX - 2,
                    y: overlapMinY - lateralPad,
                    width: max(0, gapBRightOfA) + 4,
                    height: (overlapMaxY - overlapMinY) + lateralPad * 2
                )
            }
            let gapARightOfB = a.minX - b.maxX
            if gapARightOfB >= -2 && gapARightOfB <= maxGap {
                return CGRect(
                    x: b.maxX - 2,
                    y: overlapMinY - lateralPad,
                    width: max(0, gapARightOfB) + 4,
                    height: (overlapMaxY - overlapMinY) + lateralPad * 2
                )
            }
        }

        return nil
    }

    /// Evaluates whether the pointer trajectory is genuinely aimed toward ANY active or expanding UI region.
    static func isAimingTowardAnyRegion(
        pos: CGPoint,
        velocity: CGVector,
        speed: CGFloat,
        regions: [TargetRegion],
        elapsedOutside: TimeInterval
    ) -> Bool {
        guard !regions.isEmpty else { return false }

        // Union bounding envelope of all active/projected UI regions.
        // Moving *inside* this envelope (e.g. diagonal sweep across the L-gap between
        // a right-side "/" command and the top-left "提示词" pill) gets longer diagonal transit budget.
        var unionRect = regions[0].projectedRect
        if regions.count > 1 {
            for i in 1..<regions.count {
                unionRect = unionRect.union(regions[i].projectedRect)
            }
        }
        let insideUnionEnvelope = unionRect.insetBy(dx: -14, dy: -14).contains(pos)
        let maxElapsed: TimeInterval = insideUnionEnvelope ? 0.34 : 0.22
        guard elapsedOutside < maxElapsed else { return false }

        for region in regions {
            if isAimingTowardSingleRegion(
                pos: pos,
                velocity: velocity,
                speed: speed,
                region: region,
                insideUnionEnvelope: insideUnionEnvelope,
                elapsedOutside: elapsedOutside
            ) {
                return true
            }
        }
        return false
    }

    private static func isAimingTowardSingleRegion(
        pos: CGPoint,
        velocity: CGVector,
        speed: CGFloat,
        region: TargetRegion,
        insideUnionEnvelope: Bool,
        elapsedOutside: TimeInterval
    ) -> Bool {
        let target = region.projectedRect

        // Case A: Cursor is already inside the incoming animation footprint (e.g. spring-expanding capsule)
        let isGrowing = region.growthDir.dx != 0 || region.growthDir.dy != 0
        if isGrowing && target.insetBy(dx: -4, dy: -8).contains(pos) {
            if speed >= 1.0 {
                let alongGrowth = velocity.dx * region.growthDir.dx + velocity.dy * region.growthDir.dy
                let perpGrowth = abs(velocity.dx * region.growthDir.dy - velocity.dy * region.growthDir.dx)
                if alongGrowth > 0.8 && alongGrowth >= perpGrowth * 0.75 {
                    return true
                }
            } else if elapsedOutside < 0.14 && target.contains(pos) {
                // Allow spring animation 140ms to catch up when cursor stops inside its projected footprint
                return true
            }
        }

        // For all other trajectories, require active cursor movement toward the target region
        guard speed >= 1.1 else { return false }

        // Closest point on target AABB
        let nx = min(max(pos.x, target.minX), target.maxX)
        let ny = min(max(pos.y, target.minY), target.maxY)
        let ox = pos.x - nx
        let oy = pos.y - ny
        let dist = hypot(ox, oy)
        guard dist > 0.001 else { return false }

        // Reach cap: generous inside the multi-region UI envelope, tight outside it
        let maxReach: CGFloat = insideUnionEnvelope ? 340 : 54
        guard dist <= maxReach else { return false }

        // Outward normal velocity (> 0 = distance strictly increasing / moving away; < 0 = approaching)
        let outwardSpeed = (ox * velocity.dx + oy * velocity.dy) / dist

        // Edge micro-graze tolerance (<= 7pt from target border):
        // Keep open if moving back inward OR sliding parallel strictly toward the region's interior span
        if dist <= 7.0 {
            if outwardSpeed < -0.25 {
                return true
            }
            if outwardSpeed <= 0.35 {
                let futurePos = CGPoint(x: pos.x + velocity.dx * 2.0, y: pos.y + velocity.dy * 2.0)
                let futureNx = min(max(futurePos.x, target.minX), target.maxX)
                let futureNy = min(max(futurePos.y, target.minY), target.maxY)
                let futureDist = hypot(futurePos.x - futureNx, futurePos.y - futureNy)
                let staysInSpan = (abs(oy) > abs(ox))
                    ? (futurePos.x >= target.minX + 4 && futurePos.x <= target.maxX - 4)
                    : (futurePos.y >= target.minY + 4 && futurePos.y <= target.maxY - 4)
                if staysInSpan && futureDist <= dist + 1.5 {
                    return true
                }
            }
            return false
        }

        // Strict convex approach gate: reject any outward or near-perpendicular motion immediately
        guard outwardSpeed < -speed * 0.20 else { return false }

        // Adaptive aim-cone padding: razor-tight up close (6pt), forgiving across long diagonals (up to 18pt)
        let aimPad = min(18.0, max(6.0, dist * 0.16))
        let aimBox = target.insetBy(dx: -aimPad, dy: -aimPad)

        if aimBox.contains(pos) {
            // Within (7pt .. aimPad): require strong direct inward aim so grazing departures still collapse fast
            return outwardSpeed < -speed * 0.45
        }

        return rayIntersectsAABB(origin: pos, dir: velocity, box: aimBox)
    }

    /// Fast zero-allocation 2D slab ray-vs-AABB intersection (`origin + t * dir`, `t >= 0`).
    @inline(__always)
    static func rayIntersectsAABB(origin: CGPoint, dir: CGVector, box: CGRect) -> Bool {
        var tMin: CGFloat = 0
        var tMax: CGFloat = .greatestFiniteMagnitude

        if abs(dir.dx) < 1e-6 {
            if origin.x < box.minX || origin.x > box.maxX { return false }
        } else {
            let invDx = 1.0 / dir.dx
            var t1 = (box.minX - origin.x) * invDx
            var t2 = (box.maxX - origin.x) * invDx
            if t1 > t2 { swap(&t1, &t2) }
            tMin = max(tMin, t1)
            tMax = min(tMax, t2)
            if tMin > tMax { return false }
        }

        if abs(dir.dy) < 1e-6 {
            if origin.y < box.minY || origin.y > box.maxY { return false }
        } else {
            let invDy = 1.0 / dir.dy
            var t1 = (box.minY - origin.y) * invDy
            var t2 = (box.maxY - origin.y) * invDy
            if t1 > t2 { swap(&t1, &t2) }
            tMin = max(tMin, t1)
            tMax = min(tMax, t2)
            if tMin > tMax { return false }
        }

        return tMax >= 0
    }
}
