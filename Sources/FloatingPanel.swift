import AppKit
import SwiftUI

// MARK: - Click-Through + First-Mouse Hosting View

final class ClickThroughHostingView<Content: View>: NSHostingView<Content> {
    /// Active interactive rects in AppKit bottom-left view coordinates (capsule + hover-revealed prompt trigger pill).
    /// Pixels outside these rects reject in-window hit-testing.
    var activeHitRects: [CGRect] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = CGColor.clear
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard activeHitRects.contains(where: { $0.contains(point) }) else {
            return nil
        }
        return super.hitTest(point)
    }
}

// MARK: - 100% WindowServer Click-Through Status / Tooltip Overlay Panel

final class TooltipOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hidesOnDeactivate = false
        // Hardware WindowServer pass-through: Toasts & Hover Tooltips can NEVER block clicks, text selection, or scroll!
        ignoresMouseEvents = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        animationBehavior = .none
    }
}

// MARK: - Non-Activating Transparent Floating Panel (Smart 4.5pt Drag-vs-Click Isolation)

final class NonActivatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Timestamp of the last completed window drag (used as extra guard against accidental click triggers).
    private(set) var lastDragEndTime: TimeInterval = 0
    var onWindowDragEnded: (() -> Void)?

    private var mouseDownScreenLoc: NSPoint?
    private var mouseDownWindowOrigin: NSPoint = .zero
    private var didExceedDragThreshold: Bool = false

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hidesOnDeactivate = false
        // Handled manually in sendEvent(_:) with a 4.5pt threshold so dragging on ANY button never misfires a click!
        isMovableByWindowBackground = false
        acceptsMouseMovedEvents = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        animationBehavior = .none
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            if let contentView, contentView.hitTest(event.locationInWindow) == nil {
                mouseDownScreenLoc = nil
                didExceedDragThreshold = false
                return
            }
            mouseDownScreenLoc = NSEvent.mouseLocation
            mouseDownWindowOrigin = frame.origin
            didExceedDragThreshold = false
            super.sendEvent(event)

        case .leftMouseDragged:
            if let start = mouseDownScreenLoc {
                let current = NSEvent.mouseLocation
                let dx = current.x - start.x
                let dy = current.y - start.y
                if !didExceedDragThreshold && hypot(dx, dy) > 4.5 {
                    didExceedDragThreshold = true
                }
                if didExceedDragThreshold {
                    setFrameOrigin(NSPoint(
                        x: mouseDownWindowOrigin.x + dx,
                        y: mouseDownWindowOrigin.y + dy
                    ))
                    // Swallow drag event so SwiftUI buttons never track it as a press
                    return
                }
            }
            super.sendEvent(event)

        case .leftMouseUp:
            let wasDragging = didExceedDragThreshold
            mouseDownScreenLoc = nil
            didExceedDragThreshold = false

            if wasDragging {
                lastDragEndTime = CACurrentMediaTime()
                onWindowDragEnded?()
                // Deliver an off-bounds mouseUp so SwiftUI clears pressed state WITHOUT firing the button's action
                if let cancelUp = NSEvent.mouseEvent(
                    with: .leftMouseUp,
                    location: NSPoint(x: -9999, y: -9999),
                    modifierFlags: event.modifierFlags,
                    timestamp: event.timestamp,
                    windowNumber: windowNumber,
                    context: nil,
                    eventNumber: event.eventNumber,
                    clickCount: 1,
                    pressure: 0
                ) {
                    super.sendEvent(cancelUp)
                }
                return
            }
            super.sendEvent(event)

        default:
            super.sendEvent(event)
        }
    }
}

// MARK: - Key-Capable Search & Settings Picker Panel

final class CommandPickerPanel: NSPanel {
    var onDismissRequested: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hidesOnDeactivate = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isReleasedWhenClosed = false
    }

    override func cancelOperation(_ sender: Any?) {
        onDismissRequested?()
    }

    override func resignKey() {
        super.resignKey()
        onDismissRequested?()
    }
}

// MARK: - Custom Vector Gemini Four-Point Sparkle Shape

struct GeminiStarShape: Shape {
    var concavity: CGFloat = 0.085

    var animatableData: CGFloat {
        get { concavity }
        set { concavity = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let cx = rect.midX
        let cy = rect.midY
        let rx = rect.width / 2
        let ry = rect.height / 2
        let k = concavity

        var path = Path()
        path.move(to: CGPoint(x: cx, y: cy - ry))
        path.addCurve(
            to: CGPoint(x: cx + rx, y: cy),
            control1: CGPoint(x: cx + rx * k, y: cy - ry * k),
            control2: CGPoint(x: cx + rx * k, y: cy - ry * k)
        )
        path.addCurve(
            to: CGPoint(x: cx, y: cy + ry),
            control1: CGPoint(x: cx + rx * k, y: cy + ry * k),
            control2: CGPoint(x: cx + rx * k, y: cy + ry * k)
        )
        path.addCurve(
            to: CGPoint(x: cx - rx, y: cy),
            control1: CGPoint(x: cx - rx * k, y: cy + ry * k),
            control2: CGPoint(x: cx - rx * k, y: cy + ry * k)
        )
        path.addCurve(
            to: CGPoint(x: cx, y: cy - ry),
            control1: CGPoint(x: cx - rx * k, y: cy - ry * k),
            control2: CGPoint(x: cx - rx * k, y: cy - ry * k)
        )
        path.closeSubpath()
        return path
    }
}

// MARK: - Animated Gemini Badge Orb (Open & Close Drawn Motion)

private struct GeminiBadgeOrbView: View {
    let isExpanded: Bool
    let isLockedOpen: Bool
    let isHovered: Bool
    let needsPermission: Bool

    private var geminiGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color(red: 0.25, green: 0.52, blue: 0.98), // Gemini Blue
                Color(red: 0.54, green: 0.40, blue: 0.98), // Soft Periwinkle Violet
                Color(red: 0.20, green: 0.74, blue: 0.96)  // Clean Cyan Accent
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    var body: some View {
        ZStack {
            // Flat soft orb backdrop
            Circle()
                .fill(
                    isLockedOpen
                        ? AnyShapeStyle(geminiGradient)
                        : AnyShapeStyle(
                            isExpanded
                                ? Color(red: 0.35, green: 0.52, blue: 0.98).opacity(0.14)
                                : Color.primary.opacity(0.06)
                        )
                )
                .frame(width: 34, height: 34)

            // Drawn animated ring: traces 0→1 on expand, retracts 1→0 on close
            Circle()
                .trim(from: 0, to: isExpanded ? 1.0 : 0.0)
                .stroke(
                    isLockedOpen ? AnyShapeStyle(Color.white.opacity(0.35)) : AnyShapeStyle(geminiGradient),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
                )
                .rotationEffect(.degrees(isExpanded ? -90 : -180))
                .frame(width: 32.5, height: 32.5)
                .animation(.spring(response: 0.46, dampingFraction: 0.74), value: isExpanded)

            if needsPermission {
                Image(systemName: "exclamationmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Color.orange)
            } else {
                ZStack {
                    // Secondary mini sparkle (top-right) blooms out on open, tucks in on close
                    GeminiStarShape(concavity: 0.12)
                        .fill(isLockedOpen ? AnyShapeStyle(Color.white.opacity(0.9)) : AnyShapeStyle(geminiGradient))
                        .frame(width: 6.5, height: 6.5)
                        .offset(
                            x: isExpanded ? 8.5 : 0,
                            y: isExpanded ? -8.5 : 0
                        )
                        .scaleEffect(isExpanded ? 1.0 : 0.01)
                        .opacity(isExpanded ? 0.95 : 0)
                        .rotationEffect(.degrees(isExpanded ? 45 : -45))
                        .animation(.spring(response: 0.44, dampingFraction: 0.64), value: isExpanded)

                    // Tertiary tiny sparkle (bottom-left) blooms out on open, tucks in on close
                    GeminiStarShape(concavity: 0.12)
                        .fill(isLockedOpen ? AnyShapeStyle(Color.white.opacity(0.75)) : AnyShapeStyle(geminiGradient))
                        .frame(width: 4.5, height: 4.5)
                        .offset(
                            x: isExpanded ? -8.0 : 0,
                            y: isExpanded ? 7.5 : 0
                        )
                        .scaleEffect(isExpanded ? 1.0 : 0.01)
                        .opacity(isExpanded ? 0.85 : 0)
                        .rotationEffect(.degrees(isExpanded ? -45 : 45))
                        .animation(.spring(response: 0.48, dampingFraction: 0.66), value: isExpanded)

                    // Primary Gemini 4-point star: rotates +90° & morphs concavity slightly on open, counter-rotates on close
                    GeminiStarShape(concavity: isExpanded ? 0.065 : 0.105)
                        .fill(isLockedOpen ? AnyShapeStyle(Color.white) : AnyShapeStyle(geminiGradient))
                        .frame(width: 19, height: 19)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .scaleEffect(isExpanded ? 0.94 : (isHovered ? 1.08 : 1.0))
                        .animation(.spring(response: 0.44, dampingFraction: 0.66), value: isExpanded)
                        .animation(.spring(response: 0.28, dampingFraction: 0.68), value: isHovered)
                }
            }
        }
        .frame(width: 34, height: 34)
        .scaleEffect(isHovered ? 1.05 : 1.0)
        .animation(.spring(response: 0.28, dampingFraction: 0.66), value: isHovered)
    }
}

// MARK: - Shared Expansion Controller (Directional Hover Intent)

struct HoverHint: Equatable {
    let badge: String?
    let description: String
}

@MainActor
final class BadgeUIState: ObservableObject {
    @Published var isExpanded: Bool = false
    @Published var isLockedOpen: Bool = false
    @Published var isPickerOpen: Bool = false
    @Published var isPromptDrawerOpen: Bool = false
    @Published var isContextMenuOpen: Bool = false
    @Published var hoverHint: HoverHint? = nil
    /// Tight dynamic panel canvas size: ~160x54 when collapsed (zero ghost area!), expanding to 760x88 only while open.
    @Published var activeCanvasSize: CGSize = CGSize(width: 168, height: 54)

    /// Called by BadgeUIState whenever expansion state changes so AppDelegate can attach/detach
    /// the lightweight directional mouse-intent monitor.
    var onExpandedStateChanged: ((Bool) -> Void)?

    private var collapseWorkItem: DispatchWorkItem?
    private var scheduledCollapseFireTime: Date?

    func expandFromHover() {
        cancelPendingCollapse()
        if !isExpanded {
            withAnimation(.spring(response: 0.38, dampingFraction: 0.72, blendDuration: 0.06)) {
                isExpanded = true
            }
            onExpandedStateChanged?(true)
        }
    }

    func cancelPendingCollapse() {
        collapseWorkItem?.cancel()
        collapseWorkItem = nil
        scheduledCollapseFireTime = nil
    }

    func scheduleCollapse(after delay: TimeInterval, allowShorterOverride: Bool = true) {
        guard isExpanded, !isLockedOpen, !isPickerOpen, !isPromptDrawerOpen, !isContextMenuOpen else { return }

        let targetFireTime = Date().addingTimeInterval(delay)
        if let existing = scheduledCollapseFireTime {
            if !allowShorterOverride || existing <= targetFireTime {
                return
            }
        }

        collapseWorkItem?.cancel()
        scheduledCollapseFireTime = targetFireTime

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.collapseWorkItem = nil
            self.scheduledCollapseFireTime = nil
            guard NSEvent.pressedMouseButtons == 0,
                  !self.isLockedOpen,
                  !self.isPickerOpen,
                  !self.isPromptDrawerOpen,
                  !self.isContextMenuOpen else { return }
            withAnimation(.spring(response: 0.30, dampingFraction: 0.80, blendDuration: 0.06)) {
                self.isExpanded = false
            }
            self.onExpandedStateChanged?(false)
        }
        collapseWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func keepAliveForDirectionalIntent(idleFallback: TimeInterval = 0.28) {
        guard isExpanded, !isLockedOpen, !isPickerOpen, !isPromptDrawerOpen, !isContextMenuOpen else { return }
        collapseWorkItem?.cancel()
        scheduledCollapseFireTime = Date().addingTimeInterval(idleFallback)

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.collapseWorkItem = nil
            self.scheduledCollapseFireTime = nil
            guard NSEvent.pressedMouseButtons == 0,
                  !self.isLockedOpen,
                  !self.isPickerOpen,
                  !self.isPromptDrawerOpen,
                  !self.isContextMenuOpen else { return }
            withAnimation(.spring(response: 0.30, dampingFraction: 0.80, blendDuration: 0.06)) {
                self.isExpanded = false
            }
            self.onExpandedStateChanged?(false)
        }
        collapseWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + idleFallback, execute: work)
    }

    func toggleLock() {
        cancelPendingCollapse()
        if isLockedOpen {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.80, blendDuration: 0.06)) {
                isLockedOpen = false
                isExpanded = false
            }
            onExpandedStateChanged?(false)
        } else {
            withAnimation(.spring(response: 0.38, dampingFraction: 0.72, blendDuration: 0.06)) {
                isLockedOpen = true
                isExpanded = true
            }
            onExpandedStateChanged?(true)
        }
    }

    func collapseImmediatelyIfUnlocked() {
        cancelPendingCollapse()
        guard !isLockedOpen, !isPickerOpen, !isPromptDrawerOpen, !isContextMenuOpen else { return }
        if isExpanded {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.82, blendDuration: 0.05)) {
                isExpanded = false
            }
            onExpandedStateChanged?(false)
        }
    }
}

// MARK: - Animated Gradient Voice Waveform -> Hover Blue Send Pill

private struct VoiceActionPillView: View {
    let isRecording: Bool
    let isFinalizing: Bool
    let isHovered: Bool
    let showBlueSendOnHover: Bool

    private var showingSendMode: Bool {
        isRecording && !isFinalizing && isHovered && showBlueSendOnHover
    }

    var body: some View {
        ZStack {
            if isFinalizing {
                // Waiting briefly for Doubao's final 1-2 characters to settle before sending
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                        .colorScheme(.dark)
                    Text("收尾")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundStyle(Color.white)
                .frame(width: 56, height: 28)
                .background(
                    Capsule(style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.04, green: 0.52, blue: 1.0),
                                    Color(red: 0.28, green: 0.44, blue: 0.98)
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .shadow(color: Color(red: 0.04, green: 0.50, blue: 1.0).opacity(0.32), radius: 5, x: 0, y: 1)
                )
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            } else if !isRecording {
                // Idle minimalist mic button
                Image(systemName: "mic.fill")
                    .font(.system(size: 13.0, weight: .medium))
                    .foregroundStyle(isHovered ? Color.accentColor : Color.primary.opacity(0.78))
                    .frame(width: 28, height: 28)
                    .background(
                        Capsule(style: .continuous)
                            .fill(isHovered ? Color.primary.opacity(0.085) : Color.clear)
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
            } else if showingSendMode {
                // Hovering while recording -> Crisp Apple Blue Send Button
                HStack(spacing: 3.5) {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text("发送")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(Color.white)
                .frame(width: 54, height: 28)
                .background(
                    Capsule(style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.04, green: 0.52, blue: 1.0),
                                    Color(red: 0.00, green: 0.42, blue: 0.96)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .shadow(color: Color(red: 0.04, green: 0.50, blue: 1.0).opacity(0.38), radius: 6, x: 0, y: 1.5)
                )
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            } else {
                // Active recording -> GPU-accelerated Canvas (1 draw pass, zero SwiftUI tree diffing per frame)
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    Canvas(opaque: false, colorMode: .linear, rendersAsynchronously: true) { ctx, size in
                        let phase = sin(t * 1.4) * 0.5 + 0.5
                        let pillRect = CGRect(origin: .zero, size: size)
                        let pillPath = Path(roundedRect: pillRect, cornerRadius: size.height * 0.5, style: .continuous)

                        let gradient = Gradient(colors: [
                            Color(red: 0.24 + phase * 0.14, green: 0.48, blue: 0.99),
                            Color(red: 0.58, green: 0.34 + (1 - phase) * 0.12, blue: 0.98),
                            Color(red: 0.92 - phase * 0.20, green: 0.32 + phase * 0.28, blue: 0.72 + phase * 0.24)
                        ])
                        ctx.fill(
                            pillPath,
                            with: .linearGradient(
                                gradient,
                                startPoint: CGPoint(x: 0, y: size.height * (0.2 + phase * 0.6)),
                                endPoint: CGPoint(x: size.width, y: size.height * (0.8 - phase * 0.6))
                            )
                        )

                        let barCount = 5
                        let barWidth: CGFloat = 2.4
                        let spacing: CGFloat = 2.6
                        let totalWidth = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * spacing
                        let startX = (size.width - totalWidth) * 0.5

                        for idx in 0..<barCount {
                            let h = animatedBarHeight(index: idx, time: t)
                            let x = startX + CGFloat(idx) * (barWidth + spacing)
                            let y = (size.height - h) * 0.5
                            let barRect = CGRect(x: x, y: y, width: barWidth, height: h)
                            ctx.fill(
                                Path(roundedRect: barRect, cornerRadius: barWidth * 0.5),
                                with: .color(.white.opacity(0.95))
                            )
                        }
                    }
                    .frame(width: 48, height: 28)
                    .shadow(color: Color(red: 0.52, green: 0.38, blue: 0.98).opacity(0.38), radius: 7, x: 0, y: 1.5)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .scaleEffect(isHovered ? 1.04 : 1.0)
        .animation(.spring(response: 0.30, dampingFraction: 0.72), value: isRecording)
        .animation(.spring(response: 0.24, dampingFraction: 0.74), value: isFinalizing)
        .animation(.spring(response: 0.22, dampingFraction: 0.72), value: showingSendMode)
        .animation(.spring(response: 0.22, dampingFraction: 0.70), value: isHovered)
    }

    /// Organic multi-harmonic speech-like audio spectrum motion (simulates live spoken voice cadence).
    private func animatedBarHeight(index: Int, time t: TimeInterval) -> CGFloat {
        // Center bars rise higher like a real voice equalizer
        let weights: [Double] = [0.58, 0.86, 1.0, 0.84, 0.56]
        let freqs: [Double] = [6.3, 8.7, 7.1, 9.4, 5.8]
        let offsets: [Double] = [0.0, 1.3, 2.6, 4.1, 5.2]

        // Syllabic speech envelope (gentle bursts + brief natural pauses)
        let speechEnvelope = 0.52 + 0.48 * (0.5 + 0.5 * sin(t * 2.7 + Double(index) * 0.35) * cos(t * 1.35))
        let wave = 0.5 + 0.5 * sin(t * freqs[index] + offsets[index])
        let harmonic = 0.5 + 0.5 * sin(t * (freqs[index] * 1.63) + offsets[index] * 1.7)
        let energy = (wave * 0.65 + harmonic * 0.35) * speechEnvelope * weights[index]

        let minH: Double = 4.2
        let maxH: Double = 16.5
        return CGFloat(minH + (maxH - minH) * energy)
    }
}

// MARK: - Single-Click vs Double-Click Disambiguator (Works reliably in NonActivatingPanel)

@MainActor
final class ClickDisambiguator: ObservableObject {
    private var pendingWorkItem: DispatchWorkItem?
    private var pendingKey: String?

    /// Debounces single click by `window` (default 220ms) so a rapid second click cancels the single-click
    /// and executes `onDouble` cleanly without inserting duplicate text.
    func handleClick(
        key: String,
        window: TimeInterval = 0.22,
        onSingle: @escaping () -> Void,
        onDouble: @escaping () -> Void
    ) {
        if pendingKey == key, let existing = pendingWorkItem {
            existing.cancel()
            pendingWorkItem = nil
            pendingKey = nil
            onDouble()
            return
        }

        pendingWorkItem?.cancel()
        pendingKey = key
        let work = DispatchWorkItem { [weak self] in
            self?.pendingWorkItem = nil
            self?.pendingKey = nil
            onSingle()
        }
        pendingWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + window, execute: work)
    }
}

// MARK: - Capsule & Controls Frame PreferenceKeys

private struct CapsuleFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero {
            value = next
        }
    }
}

private struct PromptTriggerFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = nextValue()
    }
}

struct VoiceControlsFrames: Equatable {
    var sendRect: CGRect = .zero
    var cancelRect: CGRect = .zero
}

private struct VoiceControlsFrameKey: PreferenceKey {
    static var defaultValue = VoiceControlsFrames()
    static func reduce(value: inout VoiceControlsFrames, nextValue: () -> VoiceControlsFrames) {
        let next = nextValue()
        if next.sendRect != .zero { value.sendRect = next.sendRect }
        if next.cancelRect != .zero { value.cancelRect = next.cancelRect }
    }
}

// MARK: - Apple Flat Minimalist Collapsible Gemini Badge

struct FloatingTooltipOverlayView: View {
    @ObservedObject var store: CommandStore
    @ObservedObject var uiState: BadgeUIState
    @Environment(\.colorScheme) private var colorScheme

    private var expandsLeft: Bool {
        store.expandDirection == .left
    }

    private var surfaceColor: Color {
        colorScheme == .dark
            ? Color(red: 0.125, green: 0.125, blue: 0.135).opacity(0.95)
            : Color(red: 0.992, green: 0.992, blue: 0.996).opacity(0.96)
    }

    private var hairlineBorderColor: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.11)
            : Color.black.opacity(0.085)
    }

    private var shadowColor: Color {
        colorScheme == .dark
            ? Color.black.opacity(0.38)
            : Color.black.opacity(0.10)
    }

    var body: some View {
        ZStack(alignment: expandsLeft ? .bottomTrailing : .bottomLeading) {
            Color.clear
            if let toast = store.toastMessage {
                HStack(spacing: 6) {
                    Circle()
                        .fill(store.toastIsWarning ? Color.orange : Color.green)
                        .frame(width: 6, height: 6)
                    Text(toast)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(pillBackground)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            } else if let hint = uiState.hoverHint {
                HStack(spacing: 6) {
                    if let badge = hint.badge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 11, weight: .semibold, design: badge.hasPrefix("/") ? .monospaced : .default))
                            .foregroundStyle(Color.accentColor)
                    }
                    Text(hint.description)
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(.primary.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: 484, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(pillBackground)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: expandsLeft ? .bottomTrailing : .bottomLeading)
        .animation(.spring(response: 0.28, dampingFraction: 0.78), value: store.toastMessage)
        .animation(.spring(response: 0.24, dampingFraction: 0.80), value: uiState.hoverHint)
    }

    private var pillBackground: some View {
        Capsule(style: .continuous)
            .fill(surfaceColor)
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(hairlineBorderColor, lineWidth: 0.6)
            )
            .shadow(color: shadowColor, radius: 4, x: 0, y: 1.5)
    }
}

struct FloatingBadgeView: View {
    static let outerPadding: CGFloat = 6

    @ObservedObject var store: CommandStore
    @ObservedObject var uiState: BadgeUIState
    let onCapsuleFrameChanged: (CGRect) -> Void
    let onPromptTriggerFrameChanged: (CGRect) -> Void
    let onVoiceControlsFrameChanged: (VoiceControlsFrames) -> Void
    let onRunCommand: (CommandItem, Bool?) -> Void
    let onCopyAll: () -> Void
    let onCopySelection: () -> Void
    let onCutAll: () -> Void
    let onClearInput: () -> Void
    let onPaste: (Bool) -> Void
    let onPasteHistoryItem: (String, Bool) -> Void
    let onDoubaoVoiceStart: (Bool) -> Void
    let onDoubaoVoiceFinishAndSend: () -> Void
    let onDoubaoVoiceCancelOnly: () -> Void
    let onOpenDoubaoSettings: () -> Void
    let onTogglePromptDrawer: () -> Void
    let onTogglePicker: () -> Void
    let onRequestAccessibility: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var clicker = ClickDisambiguator()
    @State private var hoveredId: String? = nil
    @State private var allowVoiceSendHover: Bool = false

    private var expandsLeft: Bool {
        store.expandDirection == .left
    }

    private var surfaceColor: Color {
        colorScheme == .dark
            ? Color(red: 0.125, green: 0.125, blue: 0.135).opacity(0.95)
            : Color(red: 0.992, green: 0.992, blue: 0.996).opacity(0.96)
    }

    private var hairlineBorderColor: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.11)
            : Color.black.opacity(0.085)
    }

    private var shadowColor: Color {
        colorScheme == .dark
            ? Color.black.opacity(0.42)
            : Color.black.opacity(0.11)
    }

    private var expandedTrayCommands: [CommandItem] {
        store.expandedTrayCommands
    }

    @inline(__always)
    private func toAppKitCanvasRect(_ swiftUIRect: CGRect, canvasHeight: CGFloat) -> CGRect {
        guard swiftUIRect != .zero, swiftUIRect.width > 0, swiftUIRect.height > 0 else { return .zero }
        return CGRect(
            x: swiftUIRect.minX,
            y: canvasHeight - swiftUIRect.maxY,
            width: swiftUIRect.width,
            height: swiftUIRect.height
        )
    }

    var body: some View {
        let canvasW = uiState.activeCanvasSize.width
        let canvasH = uiState.activeCanvasSize.height

        return ZStack(alignment: expandsLeft ? .bottomTrailing : .bottomLeading) {
            Color.clear

            VStack(alignment: expandsLeft ? .trailing : .leading, spacing: 7) {
                if uiState.isExpanded || uiState.isPromptDrawerOpen {
                    promptDrawerTriggerPill
                }

                // Main Apple Flat Capsule (pure "/" slash commands)
                capsuleBody
                    .background(
                        GeometryReader { geo in
                            Color.clear.preference(
                                key: CapsuleFrameKey.self,
                                value: geo.frame(in: .named("panelCanvas"))
                            )
                        }
                    )
                    .onHover { hovering in
                        if !hovering && hoveredId != "__promptDrawer" {
                            uiState.hoverHint = nil
                            hoveredId = nil
                        }
                    }
            }
            .padding(.horizontal, Self.outerPadding)
            .padding(.bottom, Self.outerPadding)
        }
        .frame(width: canvasW, height: canvasH)
        .coordinateSpace(name: "panelCanvas")
        .onPreferenceChange(CapsuleFrameKey.self) { rect in
            onCapsuleFrameChanged(toAppKitCanvasRect(rect, canvasHeight: canvasH))
        }
        .onPreferenceChange(PromptTriggerFrameKey.self) { rect in
            onPromptTriggerFrameChanged(toAppKitCanvasRect(rect, canvasHeight: canvasH))
        }
        .onPreferenceChange(VoiceControlsFrameKey.self) { frames in
            onVoiceControlsFrameChanged(VoiceControlsFrames(
                sendRect: toAppKitCanvasRect(frames.sendRect, canvasHeight: canvasH),
                cancelRect: toAppKitCanvasRect(frames.cancelRect, canvasHeight: canvasH)
            ))
        }
        .onChange(of: store.isVoiceRecording) { recording in
            if !recording {
                onVoiceControlsFrameChanged(VoiceControlsFrames())
            }
        }
        .onChange(of: uiState.isExpanded) { expanded in
            if !expanded && !uiState.isPromptDrawerOpen {
                onPromptTriggerFrameChanged(.zero)
                if hoveredId == nil {
                    uiState.hoverHint = nil
                }
            }
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.72), value: store.restingSlots)
    }

    // MARK: - Hover-Revealed Dedicated "固定提示词" Trigger Pill (Click to Open Drawer)

    private var promptDrawerTriggerPill: some View {
        let isHovered = (hoveredId == "__promptDrawer")
        let active = uiState.isPromptDrawerOpen
        let totalPrompts = store.fixedPrompts.count

        return Button(action: onTogglePromptDrawer) {
            HStack(spacing: 4.5) {
                Image(systemName: "text.quote")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(active ? Color.white : Color.accentColor)

                Text("提示词")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(active ? Color.white : Color.primary.opacity(0.88))

                if totalPrompts > 0 {
                    Text("\(totalPrompts)")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(active ? Color.white.opacity(0.85) : Color.secondary)
                }

                Image(systemName: active ? "chevron.down" : "chevron.up")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(active ? Color.white.opacity(0.85) : Color.secondary.opacity(0.75))
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(
                Capsule(style: .continuous)
                    .fill(active ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(surfaceColor))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(active ? Color.clear : hairlineBorderColor, lineWidth: 0.65)
                    )
                    .shadow(color: shadowColor, radius: 3.5, x: 0, y: 1.5)
            )
            .scaleEffect(isHovered ? 1.04 : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.72), value: isHovered)
            .animation(.spring(response: 0.26, dampingFraction: 0.75), value: active)
        }
        .buttonStyle(.plain)
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: PromptTriggerFrameKey.self,
                    value: geo.frame(in: .named("panelCanvas"))
                )
            }
        )
        .onHover { hovering in
            hoveredId = hovering ? "__promptDrawer" : (hoveredId == "__promptDrawer" ? nil : hoveredId)
            updateHoverHint(
                hovering: hovering,
                key: "__promptDrawer",
                hint: HoverHint(
                    badge: "固定提示词",
                    description: active ? "点击收起固定提示词面板" : "点击展开专属提示词卡片（不占英文 / 指令栏）"
                )
            )
        }
        .transition(
            .asymmetric(
                insertion: .opacity.combined(with: .offset(y: 6)).combined(with: .scale(scale: 0.92)),
                removal: .opacity.combined(with: .offset(y: 4))
            )
        )
    }

    // MARK: - Main Collapsible Capsule

    @ViewBuilder
    private var capsuleBody: some View {
        HStack(spacing: 0) {
            if expandsLeft {
                if uiState.isExpanded {
                    expandedTrayContent
                        .transition(
                            .asymmetric(
                                insertion: .move(edge: .trailing).combined(with: .opacity),
                                removal: .move(edge: .trailing).combined(with: .opacity)
                            )
                        )
                }
                restingGroup
                geminiBadgeButton
            } else {
                // Default natural direction: Gemini Orb on the LEFT → springs open to the RIGHT!
                geminiBadgeButton
                restingGroup
                if uiState.isExpanded {
                    expandedTrayContent
                        .transition(
                            .asymmetric(
                                insertion: .move(edge: .leading).combined(with: .opacity),
                                removal: .move(edge: .leading).combined(with: .opacity)
                            )
                        )
                }
            }
        }
        .padding(.horizontal, 5)
        .frame(height: 42)
        .background(surfaceColor)
        .clipShape(Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(hairlineBorderColor, lineWidth: 0.65)
        )
        .shadow(color: shadowColor, radius: uiState.isExpanded ? 4.5 : 3.0, x: 0, y: uiState.isExpanded ? 2.0 : 1.0)
        .animation(
            uiState.isExpanded
                ? .spring(response: 0.38, dampingFraction: 0.72, blendDuration: 0.06)
                : .spring(response: 0.30, dampingFraction: 0.80, blendDuration: 0.06),
            value: uiState.isExpanded
        )
        .animation(.spring(response: 0.30, dampingFraction: 0.74), value: store.isVoiceRecording)
    }

    // MARK: - Gemini Badge Button

    private var geminiBadgeButton: some View {
        Button {
            if !store.hasAccessibilityPermission {
                store.showToast("正在打开系统设置 → 辅助功能…", duration: 2.5)
                onRequestAccessibility()
            } else {
                uiState.toggleLock()
            }
        } label: {
            GeminiBadgeOrbView(
                isExpanded: uiState.isExpanded,
                isLockedOpen: uiState.isLockedOpen,
                isHovered: hoveredId == "__orb",
                needsPermission: !store.hasAccessibilityPermission
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredId = hovering ? "__orb" : (hoveredId == "__orb" ? nil : hoveredId)
            if hovering {
                uiState.expandFromHover()
            }
            updateHoverHint(
                hovering: hovering,
                key: "__orb",
                hint: !store.hasAccessibilityPermission
                    ? HoverHint(badge: "点击授权", description: "打开系统设置 → 隐私与安全性 → 辅助功能")
                    : HoverHint(
                        badge: "AgentBar · \(store.activeAppName)",
                        description: uiState.isLockedOpen
                            ? "已锁定展开 · 单击收回 · 边缘拖动为当前应用记忆位置"
                            : "单击锁定展开 · 边缘拖动可为当前应用单独记忆位置"
                    )
            )
        }
        .padding(.leading, expandsLeft ? 4 : 0)
        .padding(.trailing, expandsLeft ? 0 : 4)
    }

    // MARK: - Resting Group (Visible outside badge even when collapsed; user-replaceable)

    @ViewBuilder
    private var restingGroup: some View {
        if !store.restingSlots.isEmpty {
            HStack(spacing: 2) {
                ForEach(Array(store.restingSlots.enumerated()), id: \.element.id) { index, slot in
                    restingSlotButton(slot: slot, index: index)
                    if slot == .doubaoVoice && store.isVoiceRecording && !store.isVoiceFinalizing {
                        voiceCancelMicroButton
                    }
                }
            }
            .padding(.horizontal, 2)
        }
    }

    @ViewBuilder
    private func restingSlotButton(slot: RestingSlot, index: Int) -> some View {
        let hoverKey = "rest:\(slot.id)"
        let isHovered = (hoveredId == hoverKey)

        Button {
            triggerRestingSlot(slot)
        } label: {
            Group {
                switch slot {
                case .copyAll:
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(isHovered ? Color.primary : Color.primary.opacity(0.76))
                        .frame(width: 28, height: 28)
                case .paste:
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(isHovered ? Color.primary : Color.primary.opacity(0.76))
                        .frame(width: 28, height: 28)
                case .doubaoVoice:
                    VoiceActionPillView(
                        isRecording: store.isVoiceRecording,
                        isFinalizing: store.isVoiceFinalizing,
                        isHovered: isHovered,
                        showBlueSendOnHover: allowVoiceSendHover
                    )
                    .background(
                        GeometryReader { geo in
                            Color.clear.preference(
                                key: VoiceControlsFrameKey.self,
                                value: VoiceControlsFrames(
                                    sendRect: geo.frame(in: .named("panelCanvas")),
                                    cancelRect: .zero
                                )
                            )
                        }
                    )
                case .cutAll:
                    Image(systemName: "scissors")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(isHovered ? Color.primary : Color.primary.opacity(0.76))
                        .frame(width: 28, height: 28)
                case .clearInput:
                    Image(systemName: "eraser")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(isHovered ? Color.primary : Color.primary.opacity(0.76))
                        .frame(width: 28, height: 28)
                case .modeToggle:
                    HStack(spacing: 3.5) {
                        Circle()
                            .fill(store.autoSend ? Color.orange : Color.accentColor)
                            .frame(width: 5.5, height: 5.5)
                        Text(store.autoSend ? "发" : "填")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.85))
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                case .command(let cmdId):
                    if let cmd = store.command(for: cmdId) {
                        commandLabelView(cmd, isHovered: isHovered)
                            .padding(.horizontal, 8)
                            .frame(height: 28)
                    } else {
                        Text(cmdId)
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 8)
                            .frame(height: 28)
                    }
                }
            }
            .background(
                Capsule(style: .continuous)
                    .fill(slot == .doubaoVoice ? Color.clear : (isHovered ? Color.primary.opacity(0.085) : Color.clear))
            )
            .scaleEffect(slot == .doubaoVoice ? 1.0 : (isHovered ? 1.04 : 1.0))
            .animation(.spring(response: 0.22, dampingFraction: 0.70), value: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredId = hovering ? hoverKey : (hoveredId == hoverKey ? nil : hoveredId)
            if hovering, case .paste = slot {
                store.pollClipboardHistory()
                store.refreshClipboardPreview()
            }
            if case .doubaoVoice = slot, store.isVoiceRecording, !hovering {
                // Once cursor leaves after starting voice, hovering back transforms the pill into the Blue Send button
                allowVoiceSendHover = true
            }
            updateHoverHint(hovering: hovering, key: hoverKey, hint: hintForRestingSlot(slot))
        }
        .contextMenu {
            if case .copyAll = slot {
                Button("全选并复制输入框全部内容") { onCopyAll() }
                Button("仅复制选中文字 (⌘C)") { onCopySelection() }
                Button("剪切输入框全部内容 (⌘A ⌘X)") { onCutAll() }
                Button("清空当前输入框 (⌘A ⌫)") { onClearInput() }
                Divider()
            }
            if case .paste = slot {
                if store.clipboardHistory.isEmpty {
                    Text("暂无剪贴板历史")
                } else {
                    Section("最近剪贴板（点击填入）") {
                        ForEach(store.clipboardHistory) { entry in
                            Button(entry.menuTitle) {
                                onPasteHistoryItem(entry.text, false)
                            }
                        }
                    }
                    Menu("最近剪贴板 → 直接发送") {
                        ForEach(store.clipboardHistory) { entry in
                            Button(entry.menuTitle) {
                                onPasteHistoryItem(entry.text, true)
                            }
                        }
                    }
                    Button("清空剪贴板历史") {
                        store.clearClipboardHistory()
                    }
                }
                Divider()
            }
            if case .doubaoVoice = slot {
                if store.isVoiceRecording {
                    Button("结束语音并立即发送") { onDoubaoVoiceFinishAndSend() }
                    Button("仅取消录音状态（不发送）") { onDoubaoVoiceCancelOnly() }
                    Divider()
                }
                Button("立即拉起豆包语音") {
                    allowVoiceSendHover = false
                    onDoubaoVoiceStart(false)
                }
                Button("一键深度修复豆包服务并拉起语音（重置 IMK + 热激活全局引擎）") {
                    allowVoiceSendHover = false
                    onDoubaoVoiceStart(true)
                }
                Button(store.voiceAntiInterruptLock ? "语音防打断锁定（屏蔽按键与点击）：已开启 ✓" : "开启语音防打断锁定（屏蔽按键与点击）") {
                    store.voiceAntiInterruptLock.toggle()
                    if !store.voiceAntiInterruptLock {
                        KeyInjector.deactivateVoiceInputShield()
                    }
                    store.showToast(store.voiceAntiInterruptLock ? "已开启语音防打断锁定" : "已关闭语音防打断锁定")
                }
                Button(store.doubaoGuardianEnabled ? "豆包底层伴生修复守护：已开启 ✓" : "开启豆包底层伴生修复守护") {
                    store.doubaoGuardianEnabled.toggle()
                    KeyInjector.configureDoubaoGuardian(enabled: store.doubaoGuardianEnabled)
                    store.showToast(store.doubaoGuardianEnabled ? "已开启豆包底层伴生修复守护" : "已关闭豆包底层守护")
                }
                Button("打开豆包输入法设置…") {
                    onOpenDoubaoSettings()
                }
                Divider()
            }
            Menu("替换此常驻项为…") {
                Section("基础操作") {
                    ForEach(RestingSlot.builtInActionSlots) { candidate in
                        Button(candidate.builtInTitle ?? "") {
                            store.replaceRestingSlot(at: index, with: candidate)
                        }
                    }
                }
                if !store.customCommands.isEmpty {
                    Section("固定提示词") {
                        ForEach(store.customCommands) { custom in
                            Button(custom.label) {
                                store.replaceRestingSlot(at: index, with: .command(custom.id))
                            }
                        }
                    }
                }
                Section("Vibe 短语模板") {
                    ForEach(CommandStore.builtInSnippets) { snippet in
                        Button(snippet.label) {
                            store.replaceRestingSlot(at: index, with: .command(snippet.id))
                        }
                    }
                }
                Section("常用斜杠命令") {
                    ForEach(store.pinnedCommands) { cmd in
                        Button(cmd.label) {
                            store.replaceRestingSlot(at: index, with: .command(cmd.id))
                        }
                    }
                }
            }
            Button("从角标常驻移出") {
                store.removeRestingSlot(slot)
            }
            Divider()
            Button("恢复默认常驻（复制 / 粘贴 / 豆包语音）") {
                store.resetRestingSlots()
            }
        }
    }

    private var voiceCancelMicroButton: some View {
        let isHovered = (hoveredId == "__voiceCancel")
        return Button(action: onDoubaoVoiceCancelOnly) {
            Image(systemName: "xmark")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(isHovered ? Color.primary : Color.secondary)
                .frame(width: 20, height: 20)
                .background(
                    Circle()
                        .fill(isHovered ? Color.primary.opacity(0.14) : Color.primary.opacity(0.075))
                )
        }
        .buttonStyle(.plain)
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: VoiceControlsFrameKey.self,
                    value: VoiceControlsFrames(
                        sendRect: .zero,
                        cancelRect: geo.frame(in: .named("panelCanvas"))
                    )
                )
            }
        )
        .onHover { hovering in
            hoveredId = hovering ? "__voiceCancel" : (hoveredId == "__voiceCancel" ? nil : hoveredId)
            updateHoverHint(
                hovering: hovering,
                key: "__voiceCancel",
                hint: HoverHint(badge: "仅结束不发送", description: "结束豆包语音识别并保留文字，不按回车发送（连按 3 下 Esc 也可紧急退出）")
            )
        }
        .transition(.opacity.combined(with: .scale(scale: 0.85)))
    }

    private func triggerRestingSlot(_ slot: RestingSlot) {
        switch slot {
        case .copyAll:
            onCopyAll()
        case .paste:
            clicker.handleClick(
                key: "slot:paste",
                onSingle: { onPaste(false) },
                onDouble: { onPaste(true) }
            )
        case .doubaoVoice:
            if store.isVoiceFinalizing {
                return
            }
            if store.isVoiceRecording {
                allowVoiceSendHover = false
                onDoubaoVoiceFinishAndSend()
            } else {
                // Keep waveform visible immediately after click; enable blue Send hover once cursor leaves (or after 0.9s)
                allowVoiceSendHover = false
                onDoubaoVoiceStart(false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                    if store.isVoiceRecording {
                        allowVoiceSendHover = true
                    }
                }
            }
        case .cutAll:
            onCutAll()
        case .clearInput:
            onClearInput()
        case .modeToggle:
            withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                store.autoSend.toggle()
            }
            store.showToast(store.autoSend ? "已切换为：直接发送" : "已切换为：仅填入")
        case .command(let cmdId):
            if let cmd = store.command(for: cmdId) {
                clicker.handleClick(
                    key: "slot:cmd:\(cmd.id)",
                    onSingle: { onRunCommand(cmd, false) },
                    onDouble: { onRunCommand(cmd, true) }
                )
            }
        }
    }

    private func hintForRestingSlot(_ slot: RestingSlot) -> HoverHint {
        switch slot {
        case .copyAll:
            return HoverHint(badge: "复制", description: "单击复制当前输入框全部内容（右键可替换按钮）")
        case .paste:
            let histHint = store.clipboardHistory.isEmpty ? "右键可替换" : "右键选最近 \(store.clipboardHistory.count) 条历史"
            let desc = store.clipboardPreview.isEmpty
                ? "单击粘贴 · 双击发送 · \(histHint)"
                : "单击粘贴 · 双击发送 · \(histHint)：\(store.clipboardPreview)"
            return HoverHint(badge: "粘贴", description: desc)
        case .doubaoVoice:
            if store.isVoiceRecording {
                return HoverHint(
                    badge: allowVoiceSendHover ? "点击发送" : "正在语音输入",
                    description: allowVoiceSendHover
                        ? "结束语音并直接回车发送当前输入框内容（右键仅取消）"
                        : "豆包语音已开启 · 说完再次点击此按钮直接发送"
                )
            }
            return HoverHint(badge: "豆包语音", description: "单击拉起豆包语音并聚焦输入框 · 再次点击直接发送（右键可重启服务）")
        case .cutAll:
            return HoverHint(badge: "剪切", description: "单击剪切当前输入框全部内容（右键可替换）")
        case .clearInput:
            return HoverHint(badge: "清空", description: "单击清空当前输入框全部文字（右键可替换）")
        case .modeToggle:
            return HoverHint(
                badge: "模式",
                description: "已升级为全局：单击填入 · 双击直接发送（右键可替换）"
            )
        case .command(let cmdId):
            if let cmd = store.command(for: cmdId) {
                return HoverHint(badge: cmd.command, description: "\(cmd.summary)（单击填入 · 双击发送）")
            }
            return HoverHint(badge: cmdId, description: "单击填入 · 双击发送（右键可替换）")
        }
    }

    // MARK: - Expanded Tray Content

    private var expandedTrayContent: some View {
        HStack(spacing: 4) {
            if expandsLeft {
                compactControlsCluster
                hairlineDivider
                accessibilityMiniButtonIfNeeded
                commandsStrip
                hairlineDivider
            } else {
                hairlineDivider
                commandsStrip
                accessibilityMiniButtonIfNeeded
                hairlineDivider
                compactControlsCluster
            }
        }
        .padding(.horizontal, 2)
    }

    @ViewBuilder
    private var accessibilityMiniButtonIfNeeded: some View {
        if !store.hasAccessibilityPermission {
            Button(action: onRequestAccessibility) {
                HStack(spacing: 3) {
                    Image(systemName: "lock.open.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text("授权")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(Color.orange)
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.orange.opacity(0.14))
                )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                updateHoverHint(
                    hovering: hovering,
                    key: "__perm",
                    hint: HoverHint(badge: "需要授权", description: "开启 macOS 辅助功能权限以向当前应用注入命令与复制粘贴")
                )
            }
        }
    }

    private var commandsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(expandedTrayCommands) { item in
                    let isHovered = (hoveredId == item.id)
                    Button {
                        clicker.handleClick(
                            key: "tray:\(item.id)",
                            onSingle: { onRunCommand(item, false) },
                            onDouble: { onRunCommand(item, true) }
                        )
                    } label: {
                        commandLabelView(item, isHovered: isHovered)
                            .padding(.horizontal, 8.5)
                            .frame(height: 28)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(isHovered ? Color.primary.opacity(0.085) : Color.clear)
                            )
                            .scaleEffect(isHovered ? 1.04 : 1.0)
                            .animation(.spring(response: 0.22, dampingFraction: 0.70), value: isHovered)
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        hoveredId = hovering ? item.id : (hoveredId == item.id ? nil : hoveredId)
                        updateHoverHint(
                            hovering: hovering,
                            key: item.id,
                            hint: HoverHint(badge: item.label, description: "\(item.summary)（单击填入 · 双击发送）")
                        )
                    }
                    .contextMenu {
                        Button("仅填入输入框 (\(item.command) )") { onRunCommand(item, false) }
                        Button("填入并立即发送 (\(item.command))") { onRunCommand(item, true) }
                        Divider()
                        Button("固定到收起态角标常驻") {
                            store.addRestingSlot(.command(item.id))
                        }
                        Button("从展开栏取消置顶") {
                            store.togglePin(item)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: 410)
    }

    private var compactControlsCluster: some View {
        HStack(spacing: 3) {
            // All commands & resting-slot settings button
            Button(action: onTogglePicker) {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(uiState.isPickerOpen ? Color.accentColor : Color.primary.opacity(0.72))
                    .frame(width: 28, height: 28)
                    .background(
                        Capsule(style: .continuous)
                            .fill(
                                uiState.isPickerOpen
                                    ? Color.accentColor.opacity(0.14)
                                    : (hoveredId == "__all" ? Color.primary.opacity(0.085) : Color.clear)
                            )
                    )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                hoveredId = hovering ? "__all" : (hoveredId == "__all" ? nil : hoveredId)
                updateHoverHint(
                    hovering: hovering,
                    key: "__all",
                    hint: HoverHint(badge: "全部命令", description: "搜索全部 \(store.allCommands.count) 个命令/Skills · 单击填入 / 双击发送")
                )
            }
        }
    }

    private func updateHoverHint(hovering: Bool, key: String, hint: HoverHint) {
        if hovering {
            uiState.hoverHint = hint
        } else if hoveredId == nil || hoveredId == key {
            uiState.hoverHint = nil
        }
    }

    private func commandLabelView(_ item: CommandItem, isHovered: Bool) -> some View {
        HStack(spacing: 0.5) {
            if item.label.hasPrefix("/") {
                Text("/")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(isHovered ? Color.accentColor : Color.secondary.opacity(0.65))
                Text(item.displayWithoutLeadingSlash)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isHovered ? Color.primary : Color.primary.opacity(0.88))
            } else {
                Text(item.label)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isHovered ? Color.primary : Color.primary.opacity(0.88))
            }
        }
        .lineLimit(1)
    }

    private var hairlineDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.11))
            .frame(width: 0.8, height: 17)
            .padding(.horizontal, 2)
    }
}

// MARK: - Apple Flat Minimalist Command Picker & Resting-Slot Manager

struct CommandPickerView: View {
    @ObservedObject var store: CommandStore
    let onPickCommand: (CommandItem, Bool) -> Void
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var clicker = ClickDisambiguator()
    @State private var searchText: String = ""
    @State private var selectedCategory: CommandCategory? = nil
    @State private var showAddForm: Bool = false
    @State private var editingPromptId: String? = nil
    @State private var newCommandText: String = ""
    @State private var newLabelText: String = ""
    @State private var newPinToTray: Bool = true
    @State private var newPinToResting: Bool = false
    @FocusState private var searchFocused: Bool

    private var surfaceColor: Color {
        colorScheme == .dark
            ? Color(red: 0.125, green: 0.125, blue: 0.135).opacity(0.97)
            : Color(red: 0.992, green: 0.992, blue: 0.996).opacity(0.98)
    }

    private var subtleFill: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.045)
    }

    private var hairlineColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
    }

    private var filteredCommands: [CommandItem] {
        store.filterCommands(category: selectedCategory, query: searchText)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Search header
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)

                TextField("搜索全部智能体 / 命令或本地 Skills…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($searchFocused)
                    .onSubmit {
                        if let first = filteredCommands.first {
                            onPickCommand(first, false)
                        }
                    }

                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    store.refreshSkills(notifyWhenDone: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help("重新扫描本地 Skills")

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("关闭 (Esc)")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)

            Divider().overlay(hairlineColor)

            // Resting Badge Customization Strip
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("角标外常驻显示（收起时可见，最多 \(CommandStore.maxRestingSlots) 项）")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Menu {
                        Section("基础操作") {
                            ForEach(RestingSlot.builtInActionSlots) { slot in
                                Button(slot.builtInTitle ?? "") {
                                    store.addRestingSlot(slot)
                                }
                            }
                        }
                        if !store.customCommands.isEmpty {
                            Section("固定提示词") {
                                ForEach(store.customCommands) { custom in
                                    Button(custom.label) {
                                        store.addRestingSlot(.command(custom.id))
                                    }
                                }
                            }
                        }
                        Section("Vibe 短语模板") {
                            ForEach(CommandStore.builtInSnippets) { snippet in
                                Button(snippet.label) {
                                    store.addRestingSlot(.command(snippet.id))
                                }
                            }
                        }
                        Section("常用命令") {
                            ForEach(store.pinnedCommands) { cmd in
                                Button(cmd.label) {
                                    store.addRestingSlot(.command(cmd.id))
                                }
                            }
                        }
                    } label: {
                        Text("+ 添加")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()

                    Button("恢复默认") {
                        store.resetRestingSlots()
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                }

                HStack(spacing: 6) {
                    if store.restingSlots.isEmpty {
                        Text("未设置常驻项（收起时仅显示 AgentBar 角标）")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary.opacity(0.8))
                    } else {
                        ForEach(store.restingSlots) { slot in
                            HStack(spacing: 4) {
                                if let icon = slot.builtInIcon {
                                    Image(systemName: icon)
                                        .font(.system(size: 10.5))
                                }
                                Text(store.title(for: slot))
                                    .font(.system(size: 11, weight: .medium))
                                Button {
                                    store.removeRestingSlot(slot)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(subtleFill)
                            )
                        }
                    }
                    Spacer()
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)

            Divider().overlay(hairlineColor)

            // Category Tabs + Pinned Prompt Creator Trigger
            HStack(spacing: 5) {
                categoryTab(title: "全部", count: store.allCommands.count, selected: selectedCategory == nil) {
                    selectedCategory = nil
                }
                ForEach(CommandCategory.allCases) { cat in
                    let count = store.categoryCounts[cat] ?? 0
                    categoryTab(title: cat.tabTitle, count: count, selected: selectedCategory == cat) {
                        selectedCategory = cat
                    }
                }
                Spacer()
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        if showAddForm {
                            showAddForm = false
                            editingPromptId = nil
                        } else {
                            editingPromptId = nil
                            newLabelText = ""
                            newCommandText = ""
                            newPinToTray = true
                            newPinToResting = false
                            showAddForm = true
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: showAddForm ? "minus" : "plus")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(showAddForm ? "收起" : "固定提示词")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            // Multi-line Pinned Prompt Creator / Editor Drawer
            if showAddForm {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        TextField("提示词短名（如：前端规范、防乱改，可不填自动截取）", text: $newLabelText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12))

                        Button("+ {{clipboard}}") {
                            if newCommandText.isEmpty {
                                newCommandText = "{{clipboard}}"
                            } else if newCommandText.hasSuffix("\n") || newCommandText.hasSuffix(" ") {
                                newCommandText += "{{clipboard}}"
                            } else {
                                newCommandText += "\n{{clipboard}}"
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("可选：插入剪贴板变量，执行时自动替换为当前剪贴板内容")
                    }

                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $newCommandText)
                            .font(.system(size: 12))
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .frame(height: 82)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(subtleFill)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(hairlineColor, lineWidth: 0.7)
                                    )
                            )

                        if newCommandText.isEmpty {
                            Text("粘贴或输入一段固定提示词文本（支持多行，纯文本直接填入/发送）…")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary.opacity(0.65))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 9)
                                .allowsHitTesting(false)
                        }
                    }

                    HStack(spacing: 10) {
                        if editingPromptId == nil {
                            Toggle("置顶到展开栏", isOn: $newPinToTray)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 11))
                            Toggle("常驻角标外", isOn: $newPinToResting)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 11))
                        } else {
                            Text("正在编辑已有固定提示词")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("取消") {
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                                showAddForm = false
                                editingPromptId = nil
                                newCommandText = ""
                                newLabelText = ""
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)

                        Button(editingPromptId == nil ? "保存固定" : "保存修改") {
                            if let editId = editingPromptId {
                                store.updateCustomCommand(
                                    id: editId,
                                    command: newCommandText,
                                    label: newLabelText,
                                    summary: ""
                                )
                            } else {
                                store.addCustomCommand(
                                    command: newCommandText,
                                    label: newLabelText,
                                    summary: "",
                                    pinToTray: newPinToTray,
                                    pinToResting: newPinToResting
                                )
                            }
                            newCommandText = ""
                            newLabelText = ""
                            editingPromptId = nil
                            showAddForm = false
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(newCommandText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }

            Divider().overlay(hairlineColor)

            // Command List
            if filteredCommands.isEmpty {
                VStack(spacing: 6) {
                    Text("没有找到匹配的命令")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(filteredCommands) { item in
                            FlatPickerRowView(
                                item: item,
                                isPinnedToTray: store.isPinned(item),
                                isInResting: store.isInRestingSlots(.command(item.id)),
                                onSelect: {
                                    clicker.handleClick(
                                        key: "picker:\(item.id)",
                                        onSingle: { onPickCommand(item, false) },
                                        onDouble: { onPickCommand(item, true) }
                                    )
                                },
                                onTogglePinToTray: { store.togglePin(item) },
                                onToggleResting: {
                                    let slot = RestingSlot.command(item.id)
                                    if store.isInRestingSlots(slot) {
                                        store.removeRestingSlot(slot)
                                    } else {
                                        store.addRestingSlot(slot)
                                    }
                                },
                                onEdit: item.isCustom ? {
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                                        editingPromptId = item.id
                                        newLabelText = item.label
                                        newCommandText = item.command
                                        showAddForm = true
                                    }
                                } : nil,
                                onDelete: item.isCustom ? { store.removeCustomCommand(item) } : nil
                            )
                        }
                    }
                    .padding(8)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(surfaceColor)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(hairlineColor, lineWidth: 0.7)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .frame(width: 500, height: 460)
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                searchFocused = true
            }
        }
    }

    private func categoryTab(title: String, count: Int, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("\(title) \(count)")
                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.white : Color.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(selected ? Color.accentColor : subtleFill)
                )
        }
        .buttonStyle(.plain)
    }
}

private struct FlatPickerRowView: View {
    let item: CommandItem
    let isPinnedToTray: Bool
    let isInResting: Bool
    let onSelect: () -> Void
    let onTogglePinToTray: () -> Void
    let onToggleResting: () -> Void
    let onEdit: (() -> Void)?
    let onDelete: (() -> Void)?

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onSelect) {
                HStack(spacing: 8) {
                    Text(item.label)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(minWidth: 108, alignment: .leading)
                        .lineLimit(1)

                    Text(item.summary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let tag = item.sourceTag, !tag.isEmpty {
                Text(tag)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
            }

            Button(action: onToggleResting) {
                Image(systemName: isInResting ? "star.fill" : "star")
                    .font(.system(size: 11))
                    .foregroundStyle(isInResting ? Color.orange : Color.secondary.opacity(0.6))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(isInResting ? "从角标外常驻移出" : "固定到角标外常驻（收起时也可见）")

            Button(action: onTogglePinToTray) {
                Image(systemName: isPinnedToTray ? "pin.fill" : "pin")
                    .font(.system(size: 11))
                    .foregroundStyle(isPinnedToTray ? Color.accentColor : Color.secondary.opacity(0.6))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(isPinnedToTray ? "从悬停展开栏移除" : "加入悬停展开栏")

            if let onEdit {
                Button(action: onEdit) {
                    Image(systemName: "pencil")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.secondary.opacity(0.8))
                        .frame(width: 20, height: 22)
                }
                .buttonStyle(.plain)
                .help("编辑此固定提示词")
            }

            if let onDelete {
                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.red.opacity(0.75))
                        .frame(width: 20, height: 22)
                }
                .buttonStyle(.plain)
                .help("删除此固定提示词")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.065) : Color.clear)
        )
        .onHover { isHovered = $0 }
    }
}


// MARK: - Dedicated Floating "固定提示词" Drawer View (Click-to-Expand)

struct PromptDrawerView: View {
    @ObservedObject var store: CommandStore
    let onPickPrompt: (CommandItem, Bool) -> Void
    let onClose: () -> Void

    enum PromptTab: String, CaseIterable, Identifiable {
        case custom = "我的提示词"
        case vibe = "Vibe 短语"
        var id: String { rawValue }
    }

    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var clicker = ClickDisambiguator()
    @State private var activeTab: PromptTab = .custom
    @State private var hoveredItem: CommandItem? = nil
    @State private var showEditor: Bool = false
    @State private var editingId: String? = nil
    @State private var draftLabel: String = ""
    @State private var draftText: String = ""

    private var surfaceColor: Color {
        colorScheme == .dark
            ? Color(red: 0.125, green: 0.125, blue: 0.135).opacity(0.97)
            : Color(red: 0.992, green: 0.992, blue: 0.996).opacity(0.98)
    }

    private var subtleFill: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.075 : 0.045)
    }

    private var hairlineColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
    }

    private var displayedItems: [CommandItem] {
        switch activeTab {
        case .custom:
            return store.fixedPrompts
        case .vibe:
            return CommandStore.builtInSnippets
        }
    }

    private let columns = [
        GridItem(.flexible(), spacing: 7),
        GridItem(.flexible(), spacing: 7)
    ]

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "text.quote")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text("固定提示词")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                }

                HStack(spacing: 4) {
                    tabChip(.custom, count: store.fixedPrompts.count)
                    tabChip(.vibe, count: CommandStore.builtInSnippets.count)
                }

                Spacer()

                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                        if showEditor {
                            showEditor = false
                            editingId = nil
                        } else {
                            activeTab = .custom
                            editingId = nil
                            draftLabel = ""
                            draftText = ""
                            showEditor = true
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: showEditor ? "minus" : "plus")
                            .font(.system(size: 10, weight: .semibold))
                        Text(showEditor ? "收起" : "新增")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.accentColor.opacity(0.11))
                    )
                }
                .buttonStyle(.plain)

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("关闭 (Esc)")
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 10)

            Divider().overlay(hairlineColor)

            // Inline Multi-line Creator / Editor
            if showEditor {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        TextField("按钮短名（如：苹果极简、防乱改，可留空自动截取）", text: $draftLabel)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5))
                        Button("+ {{clipboard}}") {
                            if draftText.isEmpty {
                                draftText = "{{clipboard}}"
                            } else if draftText.hasSuffix("\n") || draftText.hasSuffix(" ") {
                                draftText += "{{clipboard}}"
                            } else {
                                draftText += "\n{{clipboard}}"
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $draftText)
                            .font(.system(size: 12))
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .frame(height: 76)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(subtleFill)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(hairlineColor, lineWidth: 0.7)
                                    )
                            )

                        if draftText.isEmpty {
                            Text("粘贴或输入一整段纯文本提示词（支持多行）…")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary.opacity(0.65))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 9)
                                .allowsHitTesting(false)
                        }
                    }

                    HStack {
                        Text(editingId == nil ? "保存后直接出现在「我的提示词」网格中" : "正在编辑提示词")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("取消") {
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                                showEditor = false
                                editingId = nil
                                draftLabel = ""
                                draftText = ""
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                        Button(editingId == nil ? "保存" : "保存修改") {
                            if let id = editingId {
                                store.updateCustomCommand(id: id, command: draftText, label: draftLabel, summary: "")
                            } else {
                                store.addCustomCommand(
                                    command: draftText,
                                    label: draftLabel,
                                    summary: "",
                                    pinToTray: false,
                                    pinToResting: false
                                )
                            }
                            draftLabel = ""
                            draftText = ""
                            editingId = nil
                            showEditor = false
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 9)

                Divider().overlay(hairlineColor)
            }

            // 2-Column Minimalist Prompt Cards Grid
            if displayedItems.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "text.quote")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary.opacity(0.45))
                    Text("还没有固定提示词，点右上角「+ 新增」添加一段常用文本")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 7) {
                        ForEach(displayedItems) { item in
                            PromptCardCell(
                                item: item,
                                isHovered: hoveredItem?.id == item.id,
                                subtleFill: subtleFill,
                                hairlineColor: hairlineColor,
                                onTap: {
                                    clicker.handleClick(
                                        key: "drawer:\(item.id)",
                                        onSingle: { onPickPrompt(item, false) },
                                        onDouble: { onPickPrompt(item, true) }
                                    )
                                },
                                onHoverChanged: { h in
                                    hoveredItem = h ? item : (hoveredItem?.id == item.id ? nil : hoveredItem)
                                }
                            )
                            .contextMenu {
                                Button("仅填入输入框") { onPickPrompt(item, false) }
                                Button("填入并直接发送") { onPickPrompt(item, true) }
                                Divider()
                                Button("固定到收起态角标外") {
                                    store.addRestingSlot(.command(item.id))
                                }
                                if item.isCustom {
                                    Divider()
                                    Button("编辑此提示词") {
                                        withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                                            editingId = item.id
                                            draftLabel = item.label
                                            draftText = item.command
                                            showEditor = true
                                        }
                                    }
                                    Button("删除", role: .destructive) {
                                        store.removeCustomCommand(item)
                                    }
                                }
                            }
                        }
                    }
                    .padding(11)
                }
            }

            Divider().overlay(hairlineColor)

            // Live Full-Text Preview Footer
            HStack(spacing: 6) {
                if let hovered = hoveredItem {
                    Text(hovered.command.replacingOccurrences(of: "\n", with: " "))
                        .font(.system(size: 11))
                        .foregroundStyle(.primary.opacity(0.82))
                        .lineLimit(2)
                        .truncationMode(.tail)
                } else {
                    Text("单击填入输入框 · 双击直接发送 · 右键编辑/删除")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .frame(minHeight: 34, alignment: .leading)
        }
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(surfaceColor)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(hairlineColor, lineWidth: 0.7)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .frame(width: 420, height: 370)
    }

    private func tabChip(_ tab: PromptTab, count: Int) -> some View {
        let selected = (activeTab == tab)
        return Button {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.8)) {
                activeTab = tab
            }
        } label: {
            Text("\(tab.rawValue) \(count)")
                .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.white : Color.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(
                    Capsule(style: .continuous)
                        .fill(selected ? Color.accentColor : subtleFill)
                )
        }
        .buttonStyle(.plain)
    }
}

private struct PromptCardCell: View {
    let item: CommandItem
    let isHovered: Bool
    let subtleFill: Color
    let hairlineColor: Color
    let onTap: () -> Void
    let onHoverChanged: (Bool) -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(item.label)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isHovered ? Color.accentColor : Color.primary)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if item.command.range(of: "{{clipboard}}", options: .caseInsensitive) != nil {
                        Image(systemName: "doc.on.clipboard")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(item.summary)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isHovered ? Color.accentColor.opacity(0.11) : subtleFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(isHovered ? Color.accentColor.opacity(0.32) : hairlineColor, lineWidth: 0.65)
                    )
            )
            .scaleEffect(isHovered ? 1.015 : 1.0)
            .animation(.spring(response: 0.20, dampingFraction: 0.74), value: isHovered)
        }
        .buttonStyle(.plain)
        .onHover(perform: onHoverChanged)
    }
}
