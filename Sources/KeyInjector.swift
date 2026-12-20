import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

@MainActor
enum KeyInjector {
    /// Optional hook provided by AgentBarApp to temporarily pass clicks through the floating panel
    /// during synthetic click-to-focus so the click always lands squarely in the target chat box.
    static var setPanelClickThrough: ((Bool) -> Void)?

    /// Optional provider returning the floating panel's screen rect (AppKit coords) for fallback heuristics.
    static var floatingCapsuleScreenRect: (() -> CGRect?)?

    /// Optional hook to pause ClipboardHistory recording during internal snapshot/paste/restore operations.
    static var setInternalClipboardGuard: ((Bool) -> Void)?

    // High-speed per-PID caches (eliminates redundant AX IPC & 450-node BFS traversals -> >150x speedup)
    private static var cachedChatInputByPid: [pid_t: AXUIElement] = [:]
    private static var enhancedUIPids: Set<pid_t> = []
    private static var lastHealthyDoubaoPid: pid_t = 0
    private static var lastHealthyDoubaoTime: TimeInterval = 0
    private static var voiceLaunchGeneration: Int = 0
    private static var didAttemptPostGrantRelaunch: Bool = false
    private static let launchedWithAccessibility: Bool = AXIsProcessTrusted()
    private static var lastQuickResumeTapTime: TimeInterval = 0

    // DoubaoGuardian runtime state (zero-polling, event-driven)
    private static var isDoubaoGuardianActive: Bool = false
    private static var guardianTargetAppProvider: (() -> NSRunningApplication?)? = nil
    private static var guardianObserversInstalled: Bool = false
    private static var lastGlobalInjectedDoubaoPid: pid_t = 0
    private static var doubaoLaunchTimeByPid: [pid_t: TimeInterval] = [:]
    private static var pendingGuardianPrewarmWork: DispatchWorkItem? = nil

    // Overlapping clipboard-injection guard: preserves the user's TRUE original clipboard across rapid clicks
    private static var activeOriginalClipboardSnapshot: PasteboardSnapshot? = nil
    private static var clipboardRestoreGeneration: Int = 0

    // Dedicated real-time HID event queue (immune to main-thread SwiftUI animation / AX IPC jitter!)
    private static let hidPosterQueue = DispatchQueue(
        label: "com.local.agent-bar.hid-poster",
        qos: .userInteractive
    )

    /// Magic tag stamped onto AgentBar's own synthetic CGEvents so `VoiceInputShield` always passes them through.
    private nonisolated static let agentBarSyntheticEventMagic: Int64 = 0x4147_4252 // "AGBR"

    static func cancelPendingVoiceLaunch() {
        voiceLaunchGeneration &+= 1
    }

    /// Called by WindowTracker right when `AXIsProcessTrusted()` transitions from `false -> true`.
    /// On macOS 15/26, a process launched *before* Accessibility was granted has its pre-grant WindowServer
    /// Mach connection deprived of active `CGEventTap(.defaultTap)` event-swallowing privileges (even when
    /// `CGPreflightPostEventAccess()` already returns `true`!), until it reconnects via a clean relaunch.
    static func handleAccessibilityJustGranted() {
        if launchedWithAccessibility && CGPreflightPostEventAccess() {
            return
        }
        if !CGPreflightPostEventAccess() {
            _ = CGRequestPostEventAccess()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            guard AXIsProcessTrusted() else { return }
            if !launchedWithAccessibility || !CGPreflightPostEventAccess() {
                performSeamlessPostGrantRelaunch(
                    reason: "AX false->true transition (launchedWithAX=\(launchedWithAccessibility), postEvent=\(CGPreflightPostEventAccess()))"
                )
            }
        }
    }

    private static func performSeamlessPostGrantRelaunch(reason: String) {
        guard !didAttemptPostGrantRelaunch else { return }
        didAttemptPostGrantRelaunch = true
        logVoice("Seamless post-grant self-relaunch to bind WindowServer CGEventTap + HID rights (\(reason))")
        let appPath = Bundle.main.bundlePath
        let pid = ProcessInfo.processInfo.processIdentifier
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = [
            "-c",
            "while kill -0 \(pid) 2>/dev/null; do sleep 0.08; done; /usr/bin/open -n \"\(appPath)\""
        ]
        try? relaunch.run()
        NSApp.terminate(nil)
    }

    static func invalidateCache(forPid pid: pid_t) {
        cachedChatInputByPid.removeValue(forKey: pid)
        enhancedUIPids.remove(pid)
        if pid == lastHealthyDoubaoPid {
            lastHealthyDoubaoPid = 0
            lastHealthyDoubaoTime = 0
        }
    }

    private static let terminalKeywords = [
        "terminal", "iterm", "warp", "ghostty", "alacritty", "wezterm", "kitty", "hyper"
    ]

    static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    static func requestAccessibilityPermission() {
        if !AXIsProcessTrusted() {
            let bundleId = Bundle.main.bundleIdentifier ?? "com.local.agent-bar"
            let reset = Process()
            reset.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            reset.arguments = ["reset", "Accessibility", bundleId]
            try? reset.run()
            reset.waitUntilExit()
        }

        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)

        let primaryURI = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"
        let legacyURI = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true

        if let url = URL(string: primaryURI) {
            NSWorkspace.shared.open(url, configuration: config) { app, error in
                if error != nil, let fallbackURL = URL(string: legacyURI) {
                    DispatchQueue.main.async {
                        let fallbackConfig = NSWorkspace.OpenConfiguration()
                        fallbackConfig.activates = true
                        NSWorkspace.shared.open(fallbackURL, configuration: fallbackConfig)
                    }
                } else {
                    DispatchQueue.main.async {
                        app?.activate(options: [.activateAllWindows])
                    }
                }
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            if let settingsApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first {
                settingsApp.activate(options: [.activateAllWindows])
            } else {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                proc.arguments = [primaryURI]
                try? proc.run()
            }
        }
    }

    // MARK: - Smart Force-Focus Chat Input Box

    enum FocusOutcome {
        case alreadyFocused
        case refocused
        case unchanged
    }

    /// Ensures keyboard focus (and optionally an active Cocoa `NSTextInputContext` / `IMKInputController` session)
    /// is inside the active app's chat input box before voice input, slash-command insertion, paste, or copy.
    /// - Parameter forceClickForIMK: When `true` (used by Doubao Voice when Doubao's global shortcut is disabled),
    ///   performs a selection-preserving real synthetic click even if DOM `AXFocused` was already true, because
    ///   Electron/Chromium often fails to activate `NSTextInputContext` (`IMKServer`) on AX-only focus or TIS switches!
    static func ensureChatInputFocused(
        targetApp: NSRunningApplication?,
        enabled: Bool,
        forceClickForIMK: Bool = false,
        completion: @escaping (FocusOutcome) -> Void
    ) {
        guard enabled, isAccessibilityTrusted() else {
            completion(.unchanged)
            return
        }

        let app: NSRunningApplication?
        if let provided = targetApp, !provided.isTerminated {
            app = provided
        } else {
            let front = NSWorkspace.shared.frontmostApplication
            app = (front?.bundleIdentifier == Bundle.main.bundleIdentifier) ? nil : front
        }

        guard let target = app else {
            completion(.unchanged)
            return
        }

        let needsActivate = (NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier)
        if needsActivate {
            target.activate(options: [])
        }

        let startDelay: TimeInterval = needsActivate ? 0.065 : 0.0
        DispatchQueue.main.asyncAfter(deadline: .now() + startDelay) {
            let outcome = focusChatInputInApp(target, forceClickForIMK: forceClickForIMK)
            let settleDelay: TimeInterval = (outcome == .refocused || forceClickForIMK) ? 0.055 : 0.0
            DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay) {
                completion(outcome)
            }
        }
    }

    private static func focusChatInputInApp(_ app: NSRunningApplication, forceClickForIMK: Bool = false) -> FocusOutcome {
        let bidLower = (app.bundleIdentifier ?? "").lowercased()
        let nameLower = (app.localizedName ?? "").lowercased()
        if terminalKeywords.contains(where: { bidLower.contains($0) || nameLower.contains($0) }) {
            return .alreadyFocused
        }

        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)

        // Enable Electron / Chromium accessibility tree ONCE per PID (not on every click)
        if !enhancedUIPids.contains(pid) {
            AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            enhancedUIPids.insert(pid)
        }

        // Layer 1 (O(1)): Already focused on an editable input
        if let focusedEl = currentlyFocusedEditableElement(in: appElement) {
            if forceClickForIMK, let frame = axFrame(of: focusedEl), frame.width >= 60, frame.height >= 14 {
                clickElementPreservingSelection(focusedEl, frame: frame)
                return .refocused
            }
            return .alreadyFocused
        }

        guard let windowElement = focusedWindowElement(of: appElement),
              let windowFrame = axFrame(of: windowElement) else {
            return .unchanged
        }

        // Layer 1.5 (O(1) Cache Hit -> < 0.2ms, skips 450-node BFS completely!):
        if let cachedElement = cachedChatInputByPid[pid],
           isAXElementEnabledAndAttached(cachedElement),
           let cachedFrame = axFrame(of: cachedElement),
           cachedFrame.width >= 90, cachedFrame.height >= 16,
           cachedFrame.intersects(windowFrame) {
            if !forceClickForIMK {
                _ = AXUIElementSetAttributeValue(cachedElement, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                if currentlyFocusedEditableElement(in: appElement) != nil {
                    return .refocused
                }
            }
            clickElementPreservingSelection(cachedElement, frame: cachedFrame)
            return .refocused
        } else {
            cachedChatInputByPid.removeValue(forKey: pid)
        }

        // Layer 2 (Cache Miss): Fast pruned BFS to locate the bottom chat composer and populate the cache
        if let best = findBestChatInputCandidate(in: windowElement, windowFrame: windowFrame) {
            cachedChatInputByPid[pid] = best.element

            if !forceClickForIMK {
                _ = AXUIElementSetAttributeValue(best.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                if currentlyFocusedEditableElement(in: appElement) != nil {
                    return .refocused
                }
            }

            clickElementPreservingSelection(best.element, frame: best.frame)
            return .refocused
        }

        // Layer 3: Smart fallback — if AgentBar is parked right above a custom canvas/webview composer
        // that didn't expose AX children, gently click ~46pt directly beneath the floating bar inside the window.
        if let capsuleAppKitRect = floatingCapsuleScreenRect?(),
           let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height ?? NSScreen.screens.first?.frame.height {
            let capsuleBottomCGY = primaryHeight - capsuleAppKitRect.minY
            let fallbackPoint = CGPoint(
                x: min(max(capsuleAppKitRect.midX + 60, windowFrame.minX + 80), windowFrame.maxX - 80),
                y: capsuleBottomCGY + 46
            )
            let inBottomHalf = fallbackPoint.y >= windowFrame.minY + windowFrame.height * 0.50
                && fallbackPoint.y <= windowFrame.maxY - 16
                && fallbackPoint.x >= windowFrame.minX + 20
                && fallbackPoint.x <= windowFrame.maxX - 20
            if inBottomHalf {
                syntheticFocusClick(atCGPoint: fallbackPoint)
                return .refocused
            }
        }

        return .unchanged
    }

    /// Clicks a safe bottom-left typing spot inside `frame` (so multi-line drafts don't jump to middle lines),
    /// while snapshotting & restoring `kAXSelectedTextRangeAttribute` if the user had an explicit caret/selection!
    private static func clickElementPreservingSelection(_ element: AXUIElement, frame: CGRect) {
        var savedRangeRef: CFTypeRef?
        let hadRange = (AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &savedRangeRef) == .success)

        // Aim near bottom-left typing baseline (clamped safely inside padding) instead of midY
        let safeX = frame.minX + min(48, max(18, frame.width * 0.25))
        let safeY = frame.maxY - min(16, max(8, frame.height * 0.32))
        syntheticFocusClick(atCGPoint: CGPoint(x: safeX, y: safeY))

        if hadRange, let rangeVal = savedRangeRef {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
                _ = AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, rangeVal)
            }
        }
    }

    private struct AXInputCandidate {
        let element: AXUIElement
        let frame: CGRect // AX top-left coordinates
        let score: Int
    }

    private static func currentlyFocusedEditableElement(in appElement: AXUIElement) -> AXUIElement? {
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let ref = focusedRef else {
            return nil
        }
        let el = ref as! AXUIElement
        return isEditableElement(el) ? el : nil
    }

    /// Rejects detached/disabled SPA DOM nodes in Electron/Chromium when switching chat tabs.
    private static func isAXElementEnabledAndAttached(_ element: AXUIElement) -> Bool {
        var enabledRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &enabledRef) == .success,
           let enabled = enabledRef as? Bool, !enabled {
            return false
        }
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &winRef) != .success {
            // Some web elements omit kAXWindowAttribute; verify role is still readable
            return axString(element, kAXRoleAttribute) != nil
        }
        return true
    }

    private static func isEditableElement(_ el: AXUIElement) -> Bool {
        let role = axString(el, kAXRoleAttribute) ?? ""
        let subrole = axString(el, kAXSubroleAttribute) ?? ""

        var valueSettable: DarwinBoolean = false
        let hasSettableValue = (AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &valueSettable) == .success && valueSettable.boolValue)

        var rangeSettable: DarwinBoolean = false
        let hasSettableRange = (AXUIElementIsAttributeSettable(el, kAXSelectedTextRangeAttribute as CFString, &rangeSettable) == .success && rangeSettable.boolValue)

        if role == "AXTextArea" || role == "AXTextField" || role == "AXComboBox" {
            // Ensure it isn't a read-only static display text area
            if hasSettableValue || hasSettableRange {
                return true
            }
            // Some Chromium textareas report AXEditable or non-readonly
            var editableRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, "AXEditable" as CFString, &editableRef) == .success,
               let b = editableRef as? Bool, b {
                return true
            }
            // In many Electron apps, AXTextArea in composer is editable even if AXValue isn't directly settable
            if subrole != "AXSearchField" {
                return role == "AXTextArea"
            }
        }

        // ContentEditable divs in Electron/Chrome often have role AXGroup / AXWebArea with AXEditable == true
        var editableRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, "AXEditable" as CFString, &editableRef) == .success,
           let isEditable = editableRef as? Bool, isEditable {
            return true
        }

        return false
    }

    private static func focusedWindowElement(of appElement: AXUIElement) -> AXUIElement? {
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
           let ref = winRef {
            return (ref as! AXUIElement)
        }
        var winsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &winsRef) == .success,
           let arr = winsRef as? [AXUIElement], let first = arr.first {
            return first
        }
        return nil
    }

    /// Fast bounded BFS through the window's Accessibility tree (capped at 450 nodes / 35ms)
    /// scoring candidates to pick the primary bottom chat composer rather than top search bars.
    private static func findBestChatInputCandidate(in root: AXUIElement, windowFrame: CGRect) -> AXInputCandidate? {
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var head = 0
        var visitedCount = 0
        let maxNodes = 450
        let maxDepth = 18
        let deadline = CACurrentMediaTime() + 0.035

        var best: AXInputCandidate? = nil

        while head < queue.count && visitedCount < maxNodes && CACurrentMediaTime() < deadline {
            let (node, depth) = queue[head]
            head += 1
            visitedCount += 1

            let role = axString(node, kAXRoleAttribute) ?? ""
            if isEditableElement(node), let frame = axFrame(of: node),
               frame.width >= 90, frame.height >= 16,
               frame.intersects(windowFrame) {
                let score = scoreChatInputCandidate(node: node, role: role, frame: frame, windowFrame: windowFrame)
                if best == nil || score > best!.score {
                    best = AXInputCandidate(element: node, frame: frame, score: score)
                }
            }

            if depth >= maxDepth { continue }

            // Aggressive subtree pruning: skip leaf/chrome roles that never contain a chat composer
            switch role {
            case "AXStaticText", "AXImage", "AXButton", "AXMenuBar", "AXToolbar",
                 "AXLink", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXScrollBar",
                 "AXList", "AXOutline", "AXTable":
                continue
            default:
                break
            }

            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children {
                    queue.append((child, depth + 1))
                }
            }
        }

        return best
    }

    private static func scoreChatInputCandidate(
        node: AXUIElement,
        role: String,
        frame: CGRect,
        windowFrame: CGRect
    ) -> Int {
        var score = 0
        let subrole = axString(node, kAXSubroleAttribute) ?? ""
        let placeholder = (axString(node, "AXPlaceholderValue") ?? "").lowercased()
        let desc = (axString(node, kAXDescriptionAttribute) ?? "").lowercased()
        let title = (axString(node, kAXTitleAttribute) ?? "").lowercased()
        let meta = "\(placeholder) \(desc) \(title)"

        // Multi-line text areas are strongly preferred over single-line fields
        if role == "AXTextArea" { score += 55 }
        else if role == "AXTextField" { score += 20 }
        else { score += 35 } // contenteditable AXGroup

        // Bottom-half preference (chat composers live near the bottom of the window)
        let relY = (frame.midY - windowFrame.minY) / max(1, windowFrame.height)
        if relY >= 0.60 { score += 50 }
        else if relY >= 0.45 { score += 25 }
        else if relY < 0.20 { score -= 40 } // Likely top URL/search bar

        // Width preference (chat boxes are wide)
        if frame.width >= 300 { score += 30 }
        else if frame.width >= 180 { score += 15 }

        // Exclude search/filter boxes
        if subrole == "AXSearchField"
            || meta.contains("search") || meta.contains("搜索")
            || meta.contains("filter") || meta.contains("筛选")
            || meta.contains("find") {
            score -= 80
        }

        // Boost explicit chat/prompt placeholders
        let chatHints = ["ask", "message", "prompt", "chat", "anything", "reply", "input", "type", "发送", "输入", "提问", "对话", "问"]
        if chatHints.contains(where: { meta.contains($0) }) {
            score += 35
        }

        return score
    }

    private static func axString(_ element: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private static func axFrame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    /// Clicks the target chat box point (in CG top-left coordinates) while temporarily making AgentBar
    /// click-through, then restores the user's mouse cursor immediately with zero 250ms warp suppression lag!
    private static func syntheticFocusClick(atCGPoint targetPoint: CGPoint) {
        let savedCursor = CGEvent(source: nil)?.location
        setPanelClickThrough?(true)

        if let source = CGEventSource(stateID: .hidSystemState) ?? CGEventSource(stateID: .combinedSessionState) {
            // Eliminate macOS default 250ms hardware mouse suppression after CGWarpMouseCursorPosition!
            source.localEventsSuppressionInterval = 0.0
            if let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: targetPoint, mouseButton: .left),
               let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: targetPoint, mouseButton: .left) {
                down.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
                up.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
                down.setIntegerValueField(.eventSourceUserData, value: agentBarSyntheticEventMagic)
                up.setIntegerValueField(.eventSourceUserData, value: agentBarSyntheticEventMagic)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
        }

        if let saved = savedCursor {
            CGWarpMouseCursorPosition(saved)
            CGAssociateMouseAndMouseCursorPosition(1)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            setPanelClickThrough?(false)
        }
    }

    // MARK: - Clipboard Preservation

    private struct PasteboardSnapshot {
        let items: [[NSPasteboard.PasteboardType: Data]]

        static func capture(from pb: NSPasteboard) -> PasteboardSnapshot {
            var captured: [[NSPasteboard.PasteboardType: Data]] = []
            for item in pb.pasteboardItems ?? [] {
                var dict: [NSPasteboard.PasteboardType: Data] = [:]
                for type in item.types {
                    if let data = item.data(forType: type) {
                        dict[type] = data
                    }
                }
                if !dict.isEmpty {
                    captured.append(dict)
                }
            }
            return PasteboardSnapshot(items: captured)
        }

        func restore(to pb: NSPasteboard) {
            pb.clearContents()
            guard !items.isEmpty else { return }
            let restoredItems: [NSPasteboardItem] = items.map { dict in
                let item = NSPasteboardItem()
                for (type, data) in dict {
                    item.setData(data, forType: type)
                }
                return item
            }
            pb.writeObjects(restoredItems)
        }
    }

    // MARK: - Command, Snippet ({{clipboard}}), & History Injection

    static func insertCommand(
        _ command: String,
        displayLabel: String? = nil,
        autoSend: Bool,
        targetApp: NSRunningApplication?,
        autoFocus: Bool,
        ensureTargetAppActive: (() -> Bool)? = nil,
        completion: ((Bool, String) -> Void)? = nil
    ) {
        guard isAccessibilityTrusted() else {
            completion?(false, "未获得辅助功能权限，请点左侧橙色 ! 授权")
            return
        }

        // Resolve {{clipboard}} placeholder before focusing or mutating the pasteboard
        let hasClipboardVar = command.range(of: "{{clipboard}}", options: .caseInsensitive) != nil
        var resolvedText = command
        var embeddedClipCount: Int? = nil

        if hasClipboardVar {
            guard let clipText = NSPasteboard.general.string(forType: .string),
                  !clipText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                completion?(false, "剪贴板为空，请先复制报错或代码再使用此模板")
                return
            }
            resolvedText = replaceClipboardPlaceholder(in: command, with: clipText)
            embeddedClipCount = clipText.count
        }

        let switchedApp = ensureTargetAppActive?() ?? false
        let initialDelay: TimeInterval = switchedApp ? 0.11 : 0.01
        let shortName = displayLabel ?? command

        DispatchQueue.main.asyncAfter(deadline: .now() + initialDelay) {
            ensureChatInputFocused(targetApp: targetApp, enabled: autoFocus) { _ in
                let pb = NSPasteboard.general
                setInternalClipboardGuard?(true)
                if activeOriginalClipboardSnapshot == nil {
                    activeOriginalClipboardSnapshot = PasteboardSnapshot.capture(from: pb)
                }
                clipboardRestoreGeneration &+= 1
                let myGen = clipboardRestoreGeneration

                let textToInsert: String
                if autoSend {
                    textToInsert = resolvedText
                } else if resolvedText.hasPrefix("/") && !resolvedText.contains("\n") {
                    textToInsert = resolvedText.hasSuffix(" ") ? resolvedText : resolvedText + " "
                } else {
                    textToInsert = resolvedText
                }

                pb.clearContents()
                pb.setString(textToInsert, forType: .string)
                let tempChangeCount = pb.changeCount

                postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)

                if autoSend {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        postKeyCombo(keyCode: CGKeyCode(kVK_Return), flags: [])
                    }
                }

                let restoreDelay: TimeInterval = autoSend ? 0.34 : 0.24
                DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
                    if myGen == clipboardRestoreGeneration {
                        if pb.changeCount == tempChangeCount, let snap = activeOriginalClipboardSnapshot {
                            snap.restore(to: pb)
                        }
                        activeOriginalClipboardSnapshot = nil
                        setInternalClipboardGuard?(false)
                    }

                    if let clipLen = embeddedClipCount {
                        let action = autoSend ? "已发送" : "已填入"
                        completion?(true, "\(action)「\(shortName)」(已嵌入 \(clipLen) 字)")
                    } else {
                        completion?(true, autoSend ? "已发送 \(shortName)" : "已填入 \(shortName)")
                    }
                }
            }
        }
    }

    /// Pastes a specific string (e.g. from Clipboard History) into the focused chat box without overwriting the latest clipboard.
    static func pasteSpecificText(
        _ text: String,
        autoSend: Bool,
        targetApp: NSRunningApplication?,
        autoFocus: Bool,
        completion: @escaping (Bool, String) -> Void
    ) {
        guard isAccessibilityTrusted() else {
            completion(false, "未获得辅助功能权限，请点左侧橙色 ! 授权")
            return
        }

        ensureChatInputFocused(targetApp: targetApp, enabled: autoFocus) { _ in
            let pb = NSPasteboard.general
            setInternalClipboardGuard?(true)
            if activeOriginalClipboardSnapshot == nil {
                activeOriginalClipboardSnapshot = PasteboardSnapshot.capture(from: pb)
            }
            clipboardRestoreGeneration &+= 1
            let myGen = clipboardRestoreGeneration

            pb.clearContents()
            pb.setString(text, forType: .string)
            let tempChangeCount = pb.changeCount

            postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)

            if autoSend {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    postKeyCombo(keyCode: CGKeyCode(kVK_Return), flags: [])
                }
            }

            let restoreDelay: TimeInterval = autoSend ? 0.34 : 0.24
            DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
                if myGen == clipboardRestoreGeneration {
                    if pb.changeCount == tempChangeCount, let snap = activeOriginalClipboardSnapshot {
                        snap.restore(to: pb)
                    }
                    activeOriginalClipboardSnapshot = nil
                    setInternalClipboardGuard?(false)
                }
                completion(true, autoSend ? "已发送历史记录 (\(text.count) 字)" : "已填入历史记录 (\(text.count) 字)")
            }
        }
    }

    private static func replaceClipboardPlaceholder(in template: String, with clipboardText: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "\\{\\{\\s*clipboard\\s*\\}\\}", options: [.caseInsensitive]) else {
            return template.replacingOccurrences(of: "{{clipboard}}", with: clipboardText)
        }
        let range = NSRange(template.startIndex..., in: template)
        let escaped = NSRegularExpression.escapedTemplate(for: clipboardText)
        return regex.stringByReplacingMatches(in: template, options: [], range: range, withTemplate: escaped)
    }

    static func copyInputBoxContent(
        selectAllFirst: Bool = true,
        targetApp: NSRunningApplication?,
        autoFocus: Bool,
        completion: @escaping (Bool, String) -> Void
    ) {
        guard isAccessibilityTrusted() else {
            completion(false, "未获得辅助功能权限，请点左侧橙色 ! 授权")
            return
        }

        ensureChatInputFocused(targetApp: targetApp, enabled: autoFocus && selectAllFirst) { _ in
            let pb = NSPasteboard.general
            let beforeCount = pb.changeCount

            if selectAllFirst {
                postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_A), flags: .maskCommand)
            }

            let copyDelay: TimeInterval = selectAllFirst ? 0.05 : 0.01
            DispatchQueue.main.asyncAfter(deadline: .now() + copyDelay) {
                postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_C), flags: .maskCommand)

                if selectAllFirst {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                        postKeyCombo(keyCode: CGKeyCode(kVK_RightArrow), flags: [])
                    }
                }

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) {
                    if pb.changeCount != beforeCount, let text = pb.string(forType: .string), !text.isEmpty {
                        completion(true, "已复制 \(text.count) 字")
                    } else {
                        completion(false, "输入框为空或未聚焦")
                    }
                }
            }
        }
    }

    static func cutInputBoxContent(
        targetApp: NSRunningApplication?,
        autoFocus: Bool,
        completion: @escaping (Bool, String) -> Void
    ) {
        guard isAccessibilityTrusted() else {
            completion(false, "未获得辅助功能权限，请点左侧橙色 ! 授权")
            return
        }
        ensureChatInputFocused(targetApp: targetApp, enabled: autoFocus) { _ in
            let pb = NSPasteboard.general
            let beforeCount = pb.changeCount

            postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_A), flags: .maskCommand)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_X), flags: .maskCommand)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) {
                    if pb.changeCount != beforeCount, let text = pb.string(forType: .string), !text.isEmpty {
                        completion(true, "已剪切 \(text.count) 字")
                    } else {
                        completion(false, "输入框为空或未聚焦")
                    }
                }
            }
        }
    }

    static func clearInputBoxContent(
        targetApp: NSRunningApplication?,
        autoFocus: Bool,
        completion: @escaping (Bool, String) -> Void
    ) {
        guard isAccessibilityTrusted() else {
            completion(false, "未获得辅助功能权限，请点左侧橙色 ! 授权")
            return
        }
        ensureChatInputFocused(targetApp: targetApp, enabled: autoFocus) { _ in
            postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_A), flags: .maskCommand)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                postKeyCombo(keyCode: CGKeyCode(kVK_Delete), flags: [])
                completion(true, "已清空输入框")
            }
        }
    }

    static func pasteIntoInputBox(
        autoSend: Bool = false,
        targetApp: NSRunningApplication?,
        autoFocus: Bool,
        completion: @escaping (Bool, String) -> Void
    ) {
        guard isAccessibilityTrusted() else {
            completion(false, "未获得辅助功能权限，请点左侧橙色 ! 授权")
            return
        }

        let pb = NSPasteboard.general
        let hasContent = (pb.pasteboardItems?.isEmpty == false)
        guard hasContent else {
            completion(false, "剪贴板为空")
            return
        }

        ensureChatInputFocused(targetApp: targetApp, enabled: autoFocus) { _ in
            postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)

            if autoSend {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) {
                    postKeyCombo(keyCode: CGKeyCode(kVK_Return), flags: [])
                    completion(true, "已粘贴并发送")
                }
            } else if let str = pb.string(forType: .string), !str.isEmpty {
                completion(true, "已粘贴 \(str.count) 字")
            } else {
                completion(true, "已粘贴剪贴板内容")
            }
        }
    }

    private nonisolated static let doubaoImeBundleId = "com.bytedance.inputmethod.doubaoime"
    private nonisolated static let doubaoImeSourceId = "com.bytedance.inputmethod.doubaoime.pinyin"
    private static let voiceLogQueue = DispatchQueue(label: "com.local.agent-bar.voice-log", qos: .utility)

    /// Ephemeral hidden key panel used only as a fallback to wake macOS `imklaunchagent`
    /// when `DoubaoIme` is stopped (`pid == 0`) and the frontmost app did not trigger a TSM session.
    private final class IMKWakePanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }

    // MARK: - DoubaoSettingsInspector (Reads Doubao's real MMKV UserSettings in < 0.05ms, mtime-cached)

    struct DoubaoUserConfig {
        let isStartShortcutEnabled: Bool
        let isGlobalShortcutEnabled: Bool
        let shortcutKeyCode: CGKeyCode
        let shortcutDisplay: String

        /// Modifier-only keys work via `NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged)` inside DoubaoIme
        /// WITHOUT requiring Accessibility permission on DoubaoIme.app (`global monitor installed (no AX)`).
        var isModifierOnlyKey: Bool {
            switch Int(shortcutKeyCode) {
            case kVK_RightOption, kVK_Option, kVK_RightControl, kVK_Control,
                 kVK_RightCommand, kVK_Command, kVK_RightShift, kVK_Shift, kVK_Function:
                return true
            default:
                return false
            }
        }

        static let fallback = DoubaoUserConfig(
            isStartShortcutEnabled: true,
            isGlobalShortcutEnabled: false,
            shortcutKeyCode: CGKeyCode(kVK_RightOption),
            shortcutDisplay: "RightOption"
        )
    }

    // MARK: - DoubaoGuardian (Zero-Patch OS/IPC Root-Level Companion Healer for DoubaoIme v0.9.0)

    /// Configures the zero-polling, event-driven Doubao Input Method companion healer:
    /// 1) Activates DoubaoIme's built-in `ASRShortcutMonitor` (`globalMonitor.flagsChanged`) in RAM via Doubao's own
    ///    official `DoubaoImeSettings.enableGloableASRShortcutNotification` IPC (fixing ByteDance's missing v0.9.0 UI toggle
    ///    without touching a single byte of `DoubaoIme.app`'s Apple-signed binary!).
    /// 2) Listens for DoubaoIme launch, unexpected crash/exit, and macOS sleep/wake so Doubao is pre-warmed and
    ///    TTNet-connected in the background BEFORE the user clicks the voice button.
    static func configureDoubaoGuardian(
        enabled: Bool,
        targetAppProvider: (() -> NSRunningApplication?)? = nil
    ) {
        isDoubaoGuardianActive = enabled
        if let targetAppProvider {
            guardianTargetAppProvider = targetAppProvider
        }

        if !guardianObserversInstalled {
            guardianObserversInstalled = true
            let nc = NSWorkspace.shared.notificationCenter

            nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { notif in
                let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier == doubaoImeBundleId, let pid = app?.processIdentifier else { return }
                Task { @MainActor in
                    doubaoLaunchTimeByPid[pid] = CACurrentMediaTime()
                    guard isDoubaoGuardianActive else { return }
                    logVoice("DoubaoGuardian: detected DoubaoIme launch (pid=\(pid)), scheduling GlobalASR IPC hot-enable")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) {
                        activateDoubaoHiddenGlobalMonitor(force: true)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        activateDoubaoHiddenGlobalMonitor(force: true)
                    }
                }
            }

            nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { notif in
                let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier == doubaoImeBundleId else { return }
                let deadPid = app?.processIdentifier ?? 0
                Task { @MainActor in
                    doubaoLaunchTimeByPid.removeValue(forKey: deadPid)
                    if lastGlobalInjectedDoubaoPid == deadPid {
                        lastGlobalInjectedDoubaoPid = 0
                    }
                    guard isDoubaoGuardianActive else { return }
                    logVoice("DoubaoGuardian: DoubaoIme exited (pid=\(deadPid)), scheduling background pre-warm")
                    scheduleBackgroundDoubaoPrewarm(after: 1.4)
                }
            }

            nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    guard isDoubaoGuardianActive else { return }
                    logVoice("DoubaoGuardian: macOS woke from sleep, refreshing Doubao GlobalASR monitor")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        if runningDoubaoImeApp() != nil {
                            activateDoubaoHiddenGlobalMonitor(force: true)
                        } else {
                            scheduleBackgroundDoubaoPrewarm(after: 0.5)
                        }
                    }
                }
            }
        }

        if enabled {
            if let existing = runningDoubaoImeApp() {
                if doubaoLaunchTimeByPid[existing.processIdentifier] == nil {
                    // Already running before AgentBar started -> treat as warm
                    doubaoLaunchTimeByPid[existing.processIdentifier] = CACurrentMediaTime() - 10.0
                }
                activateDoubaoHiddenGlobalMonitor(force: true)
            } else {
                scheduleBackgroundDoubaoPrewarm(after: 1.0)
            }
        }
    }

    /// Posts DoubaoIme's official `DoubaoImeSettings.enableGloableASRShortcutNotification` (`["enable": true]`)
    /// so `DoubaoIme[0x10004eac4]` activates `ASRShortcutMonitor` (`globalMonitor.flagsChanged`) live in RAM
    /// without altering any signed files on disk and without triggering any TCC popup.
    @discardableResult
    static func activateDoubaoHiddenGlobalMonitor(force: Bool = false) -> Bool {
        guard let doubao = runningDoubaoImeApp(), doubao.isFinishedLaunching else { return false }
        let pid = doubao.processIdentifier
        if !force && pid == lastGlobalInjectedDoubaoPid {
            return true
        }
        let cfg = readDoubaoUserConfig()
        guard cfg.isModifierOnlyKey else { return false }

        let dnc = DistributedNotificationCenter.default()
        if !cfg.isStartShortcutEnabled {
            dnc.postNotificationName(
                NSNotification.Name("DoubaoImeSettings.enableStartASRShortcutNotification"),
                object: nil,
                userInfo: ["enable": true],
                deliverImmediately: true
            )
        }
        dnc.postNotificationName(
            NSNotification.Name("DoubaoImeSettings.enableGloableASRShortcutNotification"),
            object: nil,
            userInfo: ["enable": true],
            deliverImmediately: true
        )
        lastGlobalInjectedDoubaoPid = pid
        logVoice("DoubaoGuardian: activated in-process GlobalASR monitor via official IPC (pid=\(pid), key=\(cfg.shortcutKeyCode))")
        return true
    }

    private static func scheduleBackgroundDoubaoPrewarm(after delay: TimeInterval) {
        pendingGuardianPrewarmWork?.cancel()
        let work = DispatchWorkItem {
            guard isDoubaoGuardianActive, runningDoubaoImeApp() == nil, isAccessibilityTrusted() else { return }
            guard NSEvent.pressedMouseButtons == 0 else { return }
            let target = guardianTargetAppProvider?()
            let gen = voiceLaunchGeneration
            logVoice("DoubaoGuardian: silently pre-warming stopped DoubaoIme in background")
            respawnDoubaoViaIMK(killExisting: false, targetApp: target, autoFocus: false, generation: gen) { ready, src in
                if ready {
                    activateDoubaoHiddenGlobalMonitor(force: true)
                    logVoice("DoubaoGuardian: background pre-warm succeeded (pid=\(runningDoubaoImeApp()?.processIdentifier ?? 0), src=\(src))")
                }
            }
        }
        pendingGuardianPrewarmWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Remaining seconds needed for a freshly booted `DoubaoIme` to finish initializing TTNet reachability
    /// (prevents `openASRPanel canceled: network disconnected` during the first ~1.4s of cold boot!).
    private static func remainingDoubaoColdBootWarmup() -> TimeInterval {
        guard let app = runningDoubaoImeApp() else { return 0 }
        guard let t0 = doubaoLaunchTimeByPid[app.processIdentifier] else {
            doubaoLaunchTimeByPid[app.processIdentifier] = CACurrentMediaTime() - 10.0
            return 0
        }
        let age = CACurrentMediaTime() - t0
        return age < 1.45 ? (1.45 - age) : 0
    }

    private static var cachedDoubaoConfig: DoubaoUserConfig = .fallback
    private static var cachedDoubaoConfigMtime: Date? = nil

    static func readDoubaoUserConfig() -> DoubaoUserConfig {
        let mmkvURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DoubaoIme/.com.apple.xpc.activityd/com.apple.xpc.activity")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: mmkvURL.path),
              let mtime = attrs[.modificationDate] as? Date else {
            return cachedDoubaoConfig
        }
        if let prev = cachedDoubaoConfigMtime, prev == mtime {
            return cachedDoubaoConfig
        }
        guard let data = try? Data(contentsOf: mmkvURL), data.count > 32 else {
            return cachedDoubaoConfig
        }

        // MMKV stores sequential `"d"` (`0x01, 0x64`) + protobuf varint length + `bplist00` NSKeyedArchiver blobs.
        // Pick the LAST valid `"d"` archive in the active region so we always read the latest settings!
        let activeLen: Int = data.withUnsafeBytes { raw -> Int in
            guard raw.count >= 4 else { return data.count }
            let le = raw.load(as: UInt32.self)
            return min(data.count, 4 + Int(UInt32(littleEndian: le)))
        }
        let magic = Data("bplist00".utf8)
        var searchRange = 0..<activeLen
        var latestDict: [String: Any]? = nil

        while let found = data.range(of: magic, options: [], in: searchRange) {
            // Decode protobuf varint byte-length stored immediately before `bplist00` (after `0x01, 0x64`)
            var decodedLen: Int? = nil
            for prefixBytes in 1...3 where found.lowerBound >= prefixBytes + 2 {
                let keyCheckIdx = found.lowerBound - prefixBytes - 2
                if data[keyCheckIdx] == 0x01 && data[keyCheckIdx + 1] == 0x64 {
                    var val = 0
                    var shift = 0
                    var valid = true
                    for i in 0..<prefixBytes {
                        let b = Int(data[found.lowerBound - prefixBytes + i])
                        val |= (b & 0x7F) << shift
                        let isLast = (i == prefixBytes - 1)
                        if (isLast && (b & 0x80) != 0) || (!isLast && (b & 0x80) == 0) {
                            valid = false
                            break
                        }
                        shift += 7
                    }
                    if valid && val >= 64 && found.lowerBound + val <= data.count {
                        decodedLen = val
                        break
                    }
                }
            }

            if let len = decodedLen {
                let blob = data.subdata(in: found.lowerBound..<(found.lowerBound + len))
                let allowed: [AnyClass] = [NSDictionary.self, NSArray.self, NSString.self, NSNumber.self, NSData.self]
                if let obj = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: allowed, from: blob) as? [String: Any],
                   obj["asrShortcutKeyCode"] != nil {
                    latestDict = obj
                }
                searchRange = (found.lowerBound + len)..<activeLen
            } else {
                searchRange = (found.lowerBound + 8)..<activeLen
            }
        }

        if let dict = latestDict {
            let startEnabled = (dict["isStartASRShortcutEnable"] as? NSNumber)?.boolValue ?? true
            let globalEnabled = (dict["isGloableASRShortcutEnable"] as? NSNumber)?.boolValue ?? false
            let keyCodeInt = (dict["asrShortcutKeyCode"] as? NSNumber)?.intValue ?? Int(kVK_RightOption)
            let display = (dict["asrShortcutKeyDisplay"] as? String) ?? "RightOption"
            cachedDoubaoConfig = DoubaoUserConfig(
                isStartShortcutEnabled: startEnabled,
                isGlobalShortcutEnabled: globalEnabled,
                shortcutKeyCode: CGKeyCode(max(0, min(127, keyCodeInt))),
                shortcutDisplay: display
            )
            cachedDoubaoConfigMtime = mtime
        }
        return cachedDoubaoConfig
    }

    /// Directly opens `DoubaoImeSettings.app` (normal GUI preference app inside `DoubaoIme.app/Contents/`).
    /// Always works even when macOS's top-right menu bar fails to show Doubao's IMK menu!
    static func openDoubaoSettingsApp() {
        let candidates = [
            URL(fileURLWithPath: "/Library/Input Methods/DoubaoIme.app/Contents/DoubaoImeSettings.app"),
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Input Methods/DoubaoIme.app/Contents/DoubaoImeSettings.app")
        ]
        guard let settingsURL = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: settingsURL, configuration: cfg, completionHandler: nil)
    }

    /// Reverse-engineered, deterministic InputMethodKit Doubao Voice launcher (v2.7):
    ///   1) Reads the user's real Doubao MMKV config (`isGloableASRShortcutEnable`, `asrShortcutKeyCode`).
    ///   2) When `isGloableASRShortcutEnable == false` (Doubao's default!), Doubao ONLY listens via local
    ///      `DoubaoImeInputController.handle(_:client:)`. So we select `doubaoime.pinyin` FIRST and perform
    ///      a selection-preserving real click (`forceClickForIMK: true`) on the chat box so Electron/Chromium
    ///      unconditionally activates Cocoa `NSTextInputContext` (`IMKServer.activateServer`)!
    ///   3) Dispatches the 4 modifier `flagsChanged` events on a dedicated `.userInteractive` thread (`hidPosterQueue`)
    ///      with `38ms` hold and `148ms` press-to-press — dead center in Doubao's disassembled `(60ms .. 300ms)` window!
    ///   4) Filters out Doubao's `中/英` `InputMethodSwitchToast` (`~40..64x32pt`) while recognizing BOTH
    ///      Doubao's initial `183x32` ASR bar and its `5.15s` compact active-recording `124x32` bar (`width >= 92 && height >= 24`).
    static func triggerDoubaoVoice(
        targetApp: NSRunningApplication?,
        autoFocus: Bool,
        forceRestartService: Bool = false,
        onProgress: ((String) -> Void)? = nil,
        completion: @escaping (Bool, String) -> Void
    ) {
        guard isAccessibilityTrusted() else {
            completion(false, "未获得辅助功能权限，请点左侧橙色 ! 授权")
            return
        }

        let postEventOK = CGPreflightPostEventAccess()
        if !postEventOK {
            handleAccessibilityJustGranted()
        }

        let doubaoCfg = readDoubaoUserConfig()
        if !doubaoCfg.isStartShortcutEnabled && !isDoubaoGuardianActive {
            logVoice("ABORT: Doubao isStartASRShortcutEnable == false in Doubao user settings!")
            openDoubaoSettingsApp()
            completion(false, "豆包设置中「双击唤醒语音」已关闭，已为你打开豆包设置")
            return
        }

        // Hot-enable Doubao's hidden in-process GlobalASR monitor via official IPC before triggering!
        let globalIPCActive = isDoubaoGuardianActive ? activateDoubaoHiddenGlobalMonitor(force: false) : false

        let triggerKey = doubaoCfg.shortcutKeyCode
        voiceLaunchGeneration &+= 1
        let gen = voiceLaunchGeneration
        let isStale = { voiceLaunchGeneration != gen }

        let frontBid = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
        let targetBid = targetApp?.bundleIdentifier ?? "nil"
        let tisId = currentInputSourceID() ?? "nil"
        let existingPid = runningDoubaoImeApp()?.processIdentifier ?? 0
        logVoice("triggerDoubaoVoice start (forceRestart=\(forceRestartService), pid=\(existingPid), tis=\(tisId), postEvent=\(postEventOK), globalASR=\(doubaoCfg.isGlobalShortcutEnabled || globalIPCActive), key=\(triggerKey)(\(doubaoCfg.shortcutDisplay)), front=\(frontBid), target=\(targetBid))")

        func runNativeIMKRespawn(killExisting: Bool, reasonToast: String) {
            guard !isStale() else { return }
            lastHealthyDoubaoPid = 0
            lastHealthyDoubaoTime = 0
            lastGlobalInjectedDoubaoPid = 0
            if let tPid = targetApp?.processIdentifier {
                invalidateCache(forPid: tPid)
            }
            onProgress?(reasonToast)
            logVoice("runNativeIMKRespawn start (killExisting=\(killExisting), reason=\(reasonToast))")

            respawnDoubaoViaIMK(
                killExisting: killExisting,
                targetApp: targetApp,
                autoFocus: autoFocus,
                generation: gen
            ) { ready, wakeSource in
                guard !isStale() else { return }
                let newPid = runningDoubaoImeApp()?.processIdentifier ?? 0
                guard ready, newPid != 0 else {
                    logVoice("runNativeIMKRespawn FAILED (wakeSource=\(wakeSource), tis=\(currentInputSourceID() ?? "nil"))")
                    completion(false, "豆包输入法未能拉起，请检查系统设置→键盘→输入法是否已启用豆包")
                    return
                }
                doubaoLaunchTimeByPid[newPid] = doubaoLaunchTimeByPid[newPid] ?? CACurrentMediaTime()
                _ = activateDoubaoHiddenGlobalMonitor(force: true)
                logVoice("runNativeIMKRespawn ready (newPid=\(newPid), wakeSource=\(wakeSource)), sending key=\(triggerKey) x2")
                sendModifierDoubleTapAndVerify(keyCode: triggerKey, generation: gen, tapHold: 0.038, pressInterval: 0.148, timeout: 1.05) { appeared in
                    guard !isStale() else { return }
                    logVoice("runNativeIMKRespawn verify appeared=\(appeared) (pid=\(newPid), winSummary=\(doubaoWindowsDebugSummary()))")
                    if appeared {
                        completion(true, killExisting ? "已深度修复豆包服务并拉起语音" : "豆包语音已启动 · 再次点击即可发送")
                    } else {
                        // Extra 0.65s warm-up for freshly booted TTNet reachability (`network disconnected` guard)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
                            guard !isStale() else { return }
                            _ = activateDoubaoHiddenGlobalMonitor(force: true)
                            _ = selectDoubaoInputSourceIfNeeded()
                            ensureChatInputFocused(targetApp: targetApp, enabled: autoFocus, forceClickForIMK: true) { _ in
                                guard !isStale() else { return }
                                postHarmlessTSMWakeKey()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
                                    guard !isStale() else { return }
                                    sendModifierDoubleTapAndVerify(keyCode: triggerKey, generation: gen, tapHold: 0.042, pressInterval: 0.165, timeout: 1.05) { appeared2 in
                                        guard !isStale() else { return }
                                        logVoice("runNativeIMKRespawn retry2 appeared=\(appeared2) (pid=\(runningDoubaoImeApp()?.processIdentifier ?? 0), winSummary=\(doubaoWindowsDebugSummary()))")
                                        if appeared2 {
                                            completion(true, "豆包语音已启动 · 再次点击即可发送")
                                        } else {
                                            completion(false, "豆包语音未弹出，请确认网络/麦克风正常或右键打开豆包设置检查")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        if forceRestartService {
            runNativeIMKRespawn(killExisting: true, reasonToast: "正在深度重置并热激活豆包底层服务…")
            return
        }

        if runningDoubaoImeApp() == nil {
            runNativeIMKRespawn(killExisting: false, reasonToast: "正在拉起豆包输入法服务…")
            return
        }

        if isDoubaoVoiceOverlayVisible() {
            logVoice("Fast path: voice overlay already visible before focus")
            completion(true, "豆包语音已开启 · 再次点击即可发送")
            return
        }

        let switchedBeforeFocus = selectDoubaoInputSourceIfNeeded()
        let needForceClick = (!doubaoCfg.isGlobalShortcutEnabled && !globalIPCActive) || switchedBeforeFocus
        let coldBootWait = remainingDoubaoColdBootWarmup()

        ensureChatInputFocused(
            targetApp: targetApp,
            enabled: autoFocus,
            forceClickForIMK: needForceClick
        ) { outcome in
            guard !isStale() else { return }
            let switchedAfter = selectDoubaoInputSourceIfNeeded()
            if needForceClick {
                postHarmlessTSMWakeKey()
            }
            if isDoubaoGuardianActive {
                _ = activateDoubaoHiddenGlobalMonitor(force: false)
            }
            let baseDelay: TimeInterval = (switchedBeforeFocus || switchedAfter) ? 0.14 : (needForceClick ? 0.07 : 0.03)
            let bindDelay = max(baseDelay, coldBootWait)
            logVoice("Fast path focus=\(outcome) forceClick=\(needForceClick) coldWait=\(String(format: "%.2f", coldBootWait)) switched=\(switchedBeforeFocus || switchedAfter) tis=\(currentInputSourceID() ?? "nil")")

            DispatchQueue.main.asyncAfter(deadline: .now() + bindDelay) {
                guard !isStale() else { return }

                if isDoubaoVoiceOverlayVisible() {
                    logVoice("Fast path: overlay became visible")
                    completion(true, "豆包语音已开启 · 再次点击即可发送")
                    return
                }

                // Attempt 1: Precision `.userInteractive` hardware double-tap (38ms hold, 148ms press-to-press)
                sendModifierDoubleTapAndVerify(keyCode: triggerKey, generation: gen, tapHold: 0.038, pressInterval: 0.148, timeout: 0.85) { appeared in
                    guard !isStale() else { return }
                    let pidNow = runningDoubaoImeApp()?.processIdentifier ?? 0
                    logVoice("Fast path attempt1 appeared=\(appeared) (pid=\(pidNow), winSummary=\(doubaoWindowsDebugSummary()))")
                    if appeared {
                        completion(true, outcome == .refocused ? "已聚焦对话框 · 正在语音输入" : "豆包语音已启动 · 再次点击即可发送")
                        return
                    }

                    // Attempt 2 (NON-DESTRUCTIVE): Flush stale AX input cache + re-inject GlobalASR IPC + force real click-bind
                    onProgress?("正在热激活豆包全局监听并重新绑定…")
                    if let tPid = targetApp?.processIdentifier {
                        cachedChatInputByPid.removeValue(forKey: tPid)
                    }
                    _ = activateDoubaoHiddenGlobalMonitor(force: true)
                    rebindDoubaoInputSource {
                        guard !isStale() else { return }
                        ensureChatInputFocused(targetApp: targetApp, enabled: true, forceClickForIMK: true) { outcome2 in
                            guard !isStale() else { return }
                            postHarmlessTSMWakeKey()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                                guard !isStale() else { return }
                                sendModifierDoubleTapAndVerify(keyCode: triggerKey, generation: gen, tapHold: 0.042, pressInterval: 0.165, timeout: 0.95) { appeared2 in
                                    guard !isStale() else { return }
                                    logVoice("Fast path attempt2 appeared=\(appeared2) (focus2=\(outcome2), pid=\(runningDoubaoImeApp()?.processIdentifier ?? 0), winSummary=\(doubaoWindowsDebugSummary()))")
                                    if appeared2 {
                                        completion(true, "豆包语音已启动 · 再次点击即可发送")
                                        return
                                    }

                                    // Tier 2: Both non-destructive attempts failed -> full IMK server respawn
                                    runNativeIMKRespawn(killExisting: true, reasonToast: "豆包未响应，正在自动重置输入法并重试…")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Dispatches a precision 2-tap modifier sequence on `hidPosterQueue` (`.userInteractive` QoS)
    /// so main-thread UI animations or AX calls can NEVER stretch the interval past Doubao's 300ms ceiling!
    private static func postModifierDoubleTap(
        keyCode: CGKeyCode,
        generation: Int? = nil,
        tapHold: TimeInterval = 0.038,
        pressInterval: TimeInterval = 0.148,
        onCompleted: (@MainActor () -> Void)? = nil
    ) {
        let gapBetweenTaps = max(0.055, pressInterval - tapHold)
        hidPosterQueue.async {
            postModifierFlagEvent(keyCode: keyCode, pressed: true)
            Thread.sleep(forTimeInterval: tapHold)
            postModifierFlagEvent(keyCode: keyCode, pressed: false)

            Thread.sleep(forTimeInterval: gapBetweenTaps)

            postModifierFlagEvent(keyCode: keyCode, pressed: true)
            Thread.sleep(forTimeInterval: tapHold)
            postModifierFlagEvent(keyCode: keyCode, pressed: false)

            if let onCompleted {
                DispatchQueue.main.async {
                    if let gen = generation, voiceLaunchGeneration != gen { return }
                    onCompleted()
                }
            }
        }
    }

    private static func sendModifierDoubleTapAndVerify(
        keyCode: CGKeyCode,
        generation: Int,
        tapHold: TimeInterval = 0.038,
        pressInterval: TimeInterval = 0.148,
        timeout: TimeInterval,
        completion: @escaping (Bool) -> Void
    ) {
        postModifierDoubleTap(
            keyCode: keyCode,
            generation: generation,
            tapHold: tapHold,
            pressInterval: pressInterval
        ) {
            let deadline = CACurrentMediaTime() + timeout
            @MainActor func checkOverlay() {
                guard voiceLaunchGeneration == generation else { return }
                if isDoubaoVoiceOverlayVisible() {
                    completion(true)
                    return
                }
                if CACurrentMediaTime() >= deadline {
                    completion(false)
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) {
                    checkOverlay()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                checkOverlay()
            }
        }
    }

    /// Ultra-fast, zero-click keep-alive re-summon ONLY when Doubao's ASR panel has truly closed (`0-onscreen`
    /// for >=0.66s due to long silence timeout) while `voiceAntiInterruptLock` is active.
    /// Strictly aborts if ANY `124x32` / `183x32` ASR window candidate is still on screen so toggle hotkeys can NEVER cut off speech!
    static func quickResumeDoubaoVoice(
        targetApp: NSRunningApplication?,
        autoFocus: Bool,
        completion: @escaping (Bool) -> Void
    ) {
        guard isAccessibilityTrusted() else {
            completion(false)
            return
        }
        if isDoubaoVoiceOverlayVisible() || hasAnyDoubaoASRWindowCandidate() {
            completion(true)
            return
        }
        guard runningDoubaoImeApp() != nil else {
            triggerDoubaoVoice(targetApp: targetApp, autoFocus: autoFocus) { ok, _ in
                completion(ok)
            }
            return
        }

        let doubaoCfg = readDoubaoUserConfig()
        let globalIPCActive = isDoubaoGuardianActive ? activateDoubaoHiddenGlobalMonitor(force: false) : false
        _ = selectDoubaoInputSourceIfNeeded()

        voiceLaunchGeneration &+= 1
        let gen = voiceLaunchGeneration
        let triggerKey = doubaoCfg.shortcutKeyCode
        let needForceClick = (!doubaoCfg.isGlobalShortcutEnabled && !globalIPCActive)

        ensureChatInputFocused(
            targetApp: targetApp,
            enabled: autoFocus,
            forceClickForIMK: needForceClick
        ) { _ in
            guard voiceLaunchGeneration == gen else {
                completion(false)
                return
            }
            if isDoubaoVoiceOverlayVisible() || hasAnyDoubaoASRWindowCandidate() {
                completion(true)
                return
            }
            lastQuickResumeTapTime = CACurrentMediaTime()
            sendModifierDoubleTapAndVerify(
                keyCode: triggerKey,
                generation: gen,
                tapHold: 0.038,
                pressInterval: 0.148,
                timeout: 0.85
            ) { appeared in
                logVoice("quickResumeDoubaoVoice appeared=\(appeared) (winSummary=\(doubaoWindowsDebugSummary()))")
                completion(appeared)
            }
        }
    }

    /// Smart voice-finish & send pipeline that prevents dropping the final 1–2 ASR characters:
    /// 1) If Doubao's overlay is still visible (or an auto-resume double-tap was just dispatched <0.65s ago):
    ///    wait a 120ms tail buffer so the final syllable isn't clipped, then send stop hotkey and wait until
    ///    Doubao's overlay actually closes.
    /// 2) Watch the focused chat input box's live text snapshot (AXNumberOfCharacters + AXValue hash)
    ///    until Doubao finishes committing its final characters and the text stays stable for ~320ms
    ///    (with a safe 420–550ms fallback if the app doesn't expose AXValue).
    /// 3) Only then press Return so the COMPLETE sentence is sent with zero missing/orphan characters.
    static func finishDoubaoVoiceAndSend(
        targetApp: NSRunningApplication?,
        autoFocus: Bool,
        onProgress: ((String) -> Void)? = nil,
        completion: @escaping (Bool, String) -> Void
    ) {
        guard isAccessibilityTrusted() else {
            completion(false, "未获得辅助功能权限，请点左侧橙色 ! 授权")
            return
        }

        onProgress?("等待豆包尾字落框后自动发送…")

        let beginSettleAndSend = { (overlayWasClosedByUs: Bool) in
            ensureChatInputFocused(targetApp: targetApp, enabled: autoFocus) { _ in
                waitForInputTextToSettle(
                    targetApp: targetApp,
                    minWait: overlayWasClosedByUs ? 0.36 : 0.42,
                    quietDuration: 0.32,
                    fallbackWait: overlayWasClosedByUs ? 0.56 : 0.46,
                    maxWait: 2.2
                ) {
                    postKeyCombo(keyCode: CGKeyCode(kVK_Return), flags: [])
                    completion(true, "语音已完整发送")
                }
            }
        }

        let stopOverlayAndSend = {
            let stopKey = readDoubaoUserConfig().shortcutKeyCode
            // Brief 120ms tail buffer so clicking Send right at the end of a sentence doesn't clip the last word
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                postModifierDoubleTap(keyCode: stopKey, tapHold: 0.038, pressInterval: 0.148) {
                    // Wait until Doubao's voice bar actually disappears (cloud ASR finished committing)
                    waitForDoubaoOverlayToClose(deadline: CACurrentMediaTime() + 1.8) {
                        beginSettleAndSend(true)
                    }
                }
            }
        }

        if isDoubaoVoiceOverlayVisible() {
            stopOverlayAndSend()
        } else if (CACurrentMediaTime() - lastQuickResumeTapTime) < 0.65 {
            // An auto-resume double-tap was just dispatched; wait briefly in case the overlay pops open in-flight
            waitForEmergingDoubaoOverlay(deadline: CACurrentMediaTime() + 0.35) { emerged in
                if emerged {
                    stopOverlayAndSend()
                } else {
                    beginSettleAndSend(false)
                }
            }
        } else {
            beginSettleAndSend(false)
        }
    }

    private static func waitForEmergingDoubaoOverlay(deadline: TimeInterval, completion: @escaping (Bool) -> Void) {
        if isDoubaoVoiceOverlayVisible() {
            completion(true)
            return
        }
        if CACurrentMediaTime() >= deadline {
            completion(false)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) {
            waitForEmergingDoubaoOverlay(deadline: deadline, completion: completion)
        }
    }

    private static func waitForDoubaoOverlayToClose(deadline: TimeInterval, completion: @escaping () -> Void) {
        if !isDoubaoVoiceOverlayVisible() || CACurrentMediaTime() >= deadline {
            completion()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            waitForDoubaoOverlayToClose(deadline: deadline, completion: completion)
        }
    }

    private struct InputTextSnapshot: Equatable {
        let charCount: Int?
        let valueHash: Int?

        var isReadable: Bool {
            charCount != nil || valueHash != nil
        }
    }

    private static func readInputTextSnapshot(for targetApp: NSRunningApplication?) -> InputTextSnapshot {
        let app: NSRunningApplication?
        if let provided = targetApp, !provided.isTerminated {
            app = provided
        } else {
            let front = NSWorkspace.shared.frontmostApplication
            app = (front?.bundleIdentifier == Bundle.main.bundleIdentifier) ? nil : front
        }
        guard let target = app else { return InputTextSnapshot(charCount: nil, valueHash: nil) }

        let pid = target.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)

        var candidate: AXUIElement?
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let ref = focusedRef {
            candidate = (ref as! AXUIElement)
        } else if let cached = cachedChatInputByPid[pid] {
            candidate = cached
        }

        guard let el = candidate else {
            return InputTextSnapshot(charCount: nil, valueHash: nil)
        }

        var countVal: Int? = nil
        var countRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
           let num = countRef as? NSNumber {
            countVal = num.intValue
        }

        var hashVal: Int? = nil
        var valRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &valRef) == .success,
           let str = valRef as? String {
            hashVal = str.hashValue
            if countVal == nil {
                countVal = str.count
            }
        }

        return InputTextSnapshot(charCount: countVal, valueHash: hashVal)
    }

    /// Observes the focused input box every 60ms until incoming ASR tail characters stop arriving.
    /// - If AX text is readable: waits at least `minWait`, and resets a `quietDuration` stability window
    ///   whenever `charCount` or `valueHash` changes (catching both new characters & IME candidate commits).
    /// - If AX text is unreadable (e.g. terminal / custom canvas): waits `fallbackWait`.
    private static func waitForInputTextToSettle(
        targetApp: NSRunningApplication?,
        minWait: TimeInterval,
        quietDuration: TimeInterval,
        fallbackWait: TimeInterval,
        maxWait: TimeInterval,
        completion: @escaping () -> Void
    ) {
        let startTime = CACurrentMediaTime()
        let initialSnapshot = readInputTextSnapshot(for: targetApp)

        if !initialSnapshot.isReadable {
            DispatchQueue.main.asyncAfter(deadline: .now() + fallbackWait) {
                completion()
            }
            return
        }

        var lastSnapshot = initialSnapshot
        var lastChangeTime = startTime
        var sawChange = false

        func poll() {
            let now = CACurrentMediaTime()
            let elapsed = now - startTime
            if elapsed >= maxWait {
                completion()
                return
            }

            let current = readInputTextSnapshot(for: targetApp)
            if current.isReadable && current != lastSnapshot {
                lastSnapshot = current
                lastChangeTime = now
                sawChange = true
            }

            let quietElapsed = now - lastChangeTime
            let requiredWait = sawChange ? quietDuration : minWait

            if elapsed >= minWait && quietElapsed >= requiredWait {
                completion()
                return
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                poll()
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            poll()
        }
    }

    /// Cancels active Doubao voice recording without sending the message.
    static func cancelDoubaoVoiceOnly() {
        guard isAccessibilityTrusted() else { return }
        let stopKey = readDoubaoUserConfig().shortcutKeyCode
        if isDoubaoVoiceOverlayVisible() {
            postModifierDoubleTap(keyCode: stopKey, tapHold: 0.038, pressInterval: 0.148)
        } else if (CACurrentMediaTime() - lastQuickResumeTapTime) < 0.65 {
            waitForEmergingDoubaoOverlay(deadline: CACurrentMediaTime() + 0.35) { emerged in
                if emerged {
                    postModifierDoubleTap(keyCode: stopKey, tapHold: 0.038, pressInterval: 0.148)
                }
            }
        }
    }

    /// Detects whether DoubaoIme currently has its actual ASR voice dictation floating panel on screen.
    /// Verified from `DoubaoIme` `__const` (`0x333a50`):
    ///   - Initial expanded `ASRPanel` (with shortcut tip): `173x32` / `183x32`
    ///   - Active compact `ASRPanel` (after `5.15s` tip collapse, or direct compact open): `124x32`
    ///   - `InputMethodSwitchToast` (`中/英` single-char pill): `~40..64x32`
    /// Requiring `width >= 92 && height >= 24` matches ALL `ASRPanel` states while excluding `中/英` toast!
    static func isDoubaoVoiceOverlayVisible() -> Bool {
        let pids = Set(
            NSRunningApplication.runningApplications(withBundleIdentifier: doubaoImeBundleId)
                .filter { !$0.isTerminated }
                .map { $0.processIdentifier }
        )
        guard !pids.isEmpty else { return false }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid) else { continue }
            let alpha = (w[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha > 0.03 else { continue }
            if let bounds = w[kCGWindowBounds as String] as? [String: CGFloat],
               let width = bounds["Width"], let height = bounds["Height"],
               width >= 92, height >= 24 {
                return true
            }
        }
        return false
    }

    /// Secondary safety check before posting any auto-resume toggle hotkey: returns `true` if `DoubaoIme`
    /// has ANY onscreen window >= `80x22` (even mid-transition / low alpha) so we NEVER toggle an active recording OFF.
    static func hasAnyDoubaoASRWindowCandidate() -> Bool {
        let pids = Set(
            NSRunningApplication.runningApplications(withBundleIdentifier: doubaoImeBundleId)
                .filter { !$0.isTerminated }
                .map { $0.processIdentifier }
        )
        guard !pids.isEmpty else { return false }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid) else { continue }
            let alpha = (w[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha > 0.005 else { continue }
            if let bounds = w[kCGWindowBounds as String] as? [String: CGFloat],
               let width = bounds["Width"], let height = bounds["Height"],
               width >= 80, height >= 22 {
                return true
            }
        }
        return false
    }

    // MARK: - DoubaoIme Service Health, Launch & TIS Input Source Management

    private static func findDoubaoImeAppURL() -> URL? {
        let candidates = [
            URL(fileURLWithPath: "/Library/Input Methods/DoubaoIme.app"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Input Methods/DoubaoIme.app")
        ]
        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: doubaoImeBundleId)
    }

    private static func runningDoubaoImeApp() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: doubaoImeBundleId)
            .first(where: { !$0.isTerminated })
    }

    /// Lightweight Mach/AX ping with 4-second healthy cache to avoid repeated synchronous IPC.
    private static func isDoubaoImeResponsive(_ app: NSRunningApplication) -> Bool {
        guard !app.isTerminated, app.isFinishedLaunching else { return false }
        let now = CACurrentMediaTime()
        if app.processIdentifier == lastHealthyDoubaoPid && (now - lastHealthyDoubaoTime) < 4.0 {
            return true
        }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.12)
        var roleRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(axApp, kAXRoleAttribute as CFString, &roleRef)
        let ok = (err == .success || err == .attributeUnsupported)
        if ok {
            lastHealthyDoubaoPid = app.processIdentifier
            lastHealthyDoubaoTime = now
        }
        return ok
    }

    /// Properly wakes or respawns DoubaoIme via macOS `imklaunchagent` using TWO real TSM activation layers:
    ///   - Layer A: Focus target chat box -> select DoubaoIme via TIS -> send harmless RightArrow key to force
    ///     the frontmost app's TSMDocument to connect to `imklaunchagent` and spawn DoubaoIme cleanly.
    ///   - Layer B (Fallback if frontmost app didn't trigger TSM, e.g. terminal/canvas): Briefly open an
    ///     invisible 1x1 Cocoa KeyPanel with an NSTextField inside AgentBar, focus it with DoubaoIme selected,
    ///     send a harmless RightArrow so AppKit's real NSTextInputContext wakes `imklaunchagent`, then restore focus.
    private static func respawnDoubaoViaIMK(
        killExisting: Bool,
        targetApp: NSRunningApplication?,
        autoFocus: Bool,
        generation: Int,
        completion: @escaping (Bool, String) -> Void
    ) {
        guard let doubaoSource = findDoubaoTISInputSource() else {
            completion(false, "no-tis-source")
            return
        }

        let isStale = { voiceLaunchGeneration != generation }

        let finishWithWarmup: (String) -> Void = { wakeSource in
            guard !isStale() else { return }
            // Give freshly spawned DoubaoIme 650ms to initialize its IMK controller & ASR shortcut monitor,
            // then select Doubao and force a real click-bind on the target chat box!
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
                guard !isStale() else { return }
                _ = selectDoubaoInputSourceIfNeeded()
                ensureChatInputFocused(targetApp: targetApp, enabled: autoFocus, forceClickForIMK: true) { _ in
                    guard !isStale() else { return }
                    postHarmlessTSMWakeKey()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        guard !isStale() else { return }
                        completion(true, wakeSource)
                    }
                }
            }
        }

        let runLayerBCocoaPanelWake: () -> Void = {
            guard !isStale() else { return }
            logVoice("respawnDoubaoViaIMK: Layer A did not spawn DoubaoIme, trying Layer B Cocoa KeyPanel TSM wake")

            let panel = IMKWakePanel(
                contentRect: NSRect(x: -4000, y: -4000, width: 80, height: 28),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            panel.level = .floating
            panel.alphaValue = 0.01
            panel.isReleasedWhenClosed = false

            let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 80, height: 28))
            panel.contentView = textField

            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(textField)

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                guard !isStale() else {
                    panel.orderOut(nil)
                    return
                }
                if let ascii = TISCopyCurrentASCIICapableKeyboardInputSource()?.takeRetainedValue() {
                    TISSelectInputSource(ascii)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    guard !isStale() else {
                        panel.orderOut(nil)
                        return
                    }
                    TISSelectInputSource(doubaoSource)
                    if let ctx = NSTextInputContext.current {
                        ctx.selectedKeyboardInputSource = doubaoImeSourceId
                        ctx.activate()
                    }
                    postHarmlessTSMWakeKey()

                    waitForDoubaoImeReady(deadline: CACurrentMediaTime() + 1.8) { ready in
                        panel.orderOut(nil)
                        if let target = targetApp, !target.isTerminated {
                            target.activate(options: [])
                        }
                        guard !isStale() else { return }
                        if ready {
                            finishWithWarmup("layerB-cocoa-tsm")
                        } else {
                            completion(false, "layerB-timeout")
                        }
                    }
                }
            }
        }

        let proceedAfterStop = {
            guard !isStale() else { return }
            // Layer A: Select Doubao via TIS FIRST -> real click-focus target chat box -> inert F20 key to wake imklaunchagent
            let selStatus = TISSelectInputSource(doubaoSource)
            ensureChatInputFocused(targetApp: targetApp, enabled: autoFocus, forceClickForIMK: true) { outcome in
                guard !isStale() else { return }
                _ = TISSelectInputSource(doubaoSource)
                logVoice("respawnDoubaoViaIMK Layer A: focus=\(outcome), TISSelectStatus=\(selStatus)")

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    guard !isStale() else { return }
                    postHarmlessTSMWakeKey()

                    waitForDoubaoImeReady(deadline: CACurrentMediaTime() + 1.4) { ready in
                        guard !isStale() else { return }
                        if ready {
                            finishWithWarmup("layerA-target-tsm")
                        } else {
                            runLayerBCocoaPanelWake()
                        }
                    }
                }
            }
        }

        // Step 1: Switch away to ASCII first so macOS releases any stuck IMK session cleanly
        if let ascii = TISCopyCurrentASCIICapableKeyboardInputSource()?.takeRetainedValue() {
            TISSelectInputSource(ascii)
        }

        if killExisting, let stale = runningDoubaoImeApp() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                guard !isStale() else { return }
                stale.terminate()
                let killDeadline = CACurrentMediaTime() + 0.75
                var didForce = false
                @MainActor func waitTerminated() {
                    guard !isStale() else { return }
                    if stale.isTerminated || runningDoubaoImeApp() == nil {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            proceedAfterStop()
                        }
                        return
                    }
                    let now = CACurrentMediaTime()
                    if !didForce && now >= killDeadline - 0.35 {
                        didForce = true
                        stale.forceTerminate()
                    }
                    if now >= killDeadline {
                        proceedAfterStop()
                        return
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        waitTerminated()
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
                    waitTerminated()
                }
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                proceedAfterStop()
            }
        }
    }

    /// Sends an inert `F20` (`0x5A`) key press so the focused text field's TSMDocument triggers macOS
    /// `imklaunchagent` / `IMKInputController` activation WITHOUT moving the caret, accepting autocomplete,
    /// or triggering Doubao's `Shift` CN/EN toggle!
    private static func postHarmlessTSMWakeKey() {
        postKeyCombo(keyCode: CGKeyCode(kVK_F20), flags: [])
    }

    private static func currentInputSourceID() -> String? {
        guard let cur = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(cur, kTISPropertyInputSourceID) else {
            return nil
        }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }

    private static func doubaoWindowsDebugSummary() -> String {
        let pids = Set(
            NSRunningApplication.runningApplications(withBundleIdentifier: doubaoImeBundleId)
                .filter { !$0.isTerminated }
                .map { $0.processIdentifier }
        )
        guard !pids.isEmpty else { return "no-pid" }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return "no-list"
        }
        var parts: [String] = []
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid) else { continue }
            let alpha = (w[kCGWindowAlpha as String] as? Double) ?? 1.0
            let bounds = w[kCGWindowBounds as String] as? [String: CGFloat]
            let bw = Int(bounds?["Width"] ?? 0)
            let bh = Int(bounds?["Height"] ?? 0)
            parts.append("\(bw)x\(bh)@a\(String(format: "%.1f", alpha))")
        }
        return parts.isEmpty ? "0-onscreen" : parts.joined(separator: ",")
    }

    private static func waitForDoubaoImeReady(deadline: TimeInterval, completion: @escaping (Bool) -> Void) {
        if let app = runningDoubaoImeApp(), app.isFinishedLaunching {
            completion(true)
            return
        }
        if CACurrentMediaTime() >= deadline {
            completion(runningDoubaoImeApp() != nil)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            waitForDoubaoImeReady(deadline: deadline, completion: completion)
        }
    }

    private static func logVoice(_ message: String) {
        let logURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/agent-bar/voice.log")
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] \(message)\n"
        voiceLogQueue.async {
            let dir = logURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var existing = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            existing.append(line)
            let lines = existing.components(separatedBy: .newlines).filter { !$0.isEmpty }
            if lines.count > 80 {
                existing = lines.suffix(60).joined(separator: "\n") + "\n"
            }
            try? existing.write(to: logURL, atomically: true, encoding: .utf8)
        }
    }

    private static func isDoubaoInputSourceActive() -> Bool {
        guard let cur = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(cur, kTISPropertyInputSourceID) else {
            return false
        }
        let id = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
        return id.lowercased().contains("doubao")
    }

    private static func findDoubaoTISInputSource() -> TISInputSource? {
        let filter = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] else {
            return nil
        }
        // Prefer exact pinyin mode first
        for src in list {
            if let ptr = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) {
                let id = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
                if id == doubaoImeSourceId {
                    return src
                }
            }
        }
        for src in list {
            if let ptr = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) {
                let id = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
                if id.lowercased().contains("doubao") {
                    return src
                }
            }
        }
        return nil
    }

    /// Selects DoubaoIme as the active keyboard input source if it isn't already selected.
    /// Returns true if a switch was performed.
    @discardableResult
    private static func selectDoubaoInputSourceIfNeeded() -> Bool {
        if isDoubaoInputSourceActive() { return false }
        guard let target = findDoubaoTISInputSource() else { return false }
        TISSelectInputSource(target)
        return true
    }

    /// Cycles ASCII -> DoubaoIme to force macOS IMK / TextInputMenuAgent to refresh DoubaoIme's menu & connection.
    private static func rebindDoubaoInputSource(completion: @escaping () -> Void) {
        if let ascii = TISCopyCurrentASCIICapableKeyboardInputSource()?.takeRetainedValue() {
            TISSelectInputSource(ascii)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            if let doubao = findDoubaoTISInputSource() {
                TISSelectInputSource(doubao)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                completion()
            }
        }
    }

    /// Thread-safe modifier `flagsChanged` poster supporting all macOS hardware modifier keyCodes
    /// with explicit monotonic `uptimeNanoseconds` timestamps.
    private nonisolated static func postModifierFlagEvent(keyCode: CGKeyCode, pressed: Bool) {
        guard let source = CGEventSource(stateID: .hidSystemState) ?? CGEventSource(stateID: .combinedSessionState) else { return }
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: pressed) else {
            return
        }
        event.type = .flagsChanged
        event.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
        if pressed {
            let rawMask: UInt64
            switch Int(keyCode) {
            case kVK_RightOption:  rawMask = CGEventFlags.maskAlternate.rawValue | 0x00000040
            case kVK_Option:       rawMask = CGEventFlags.maskAlternate.rawValue | 0x00000020
            case kVK_RightControl: rawMask = CGEventFlags.maskControl.rawValue   | 0x00002000
            case kVK_Control:      rawMask = CGEventFlags.maskControl.rawValue   | 0x00000001
            case kVK_RightCommand: rawMask = CGEventFlags.maskCommand.rawValue   | 0x00000010
            case kVK_Command:      rawMask = CGEventFlags.maskCommand.rawValue   | 0x00000008
            case kVK_RightShift:   rawMask = CGEventFlags.maskShift.rawValue     | 0x00000004
            case kVK_Shift:        rawMask = CGEventFlags.maskShift.rawValue     | 0x00000002
            case kVK_Function:     rawMask = CGEventFlags.maskSecondaryFn.rawValue
            default:               rawMask = CGEventFlags.maskAlternate.rawValue | 0x00000040
            }
            event.flags = CGEventFlags(rawValue: rawMask)
        } else {
            event.flags = []
        }
        event.setIntegerValueField(.eventSourceUserData, value: agentBarSyntheticEventMagic)
        event.post(tap: .cghidEventTap)
    }

    private static func postKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return }
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return
        }
        let nowNs = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
        keyDown.timestamp = nowNs
        keyUp.timestamp = nowNs
        keyDown.flags = flags
        keyUp.flags = flags
        keyDown.setIntegerValueField(.eventSourceUserData, value: agentBarSyntheticEventMagic)
        keyUp.setIntegerValueField(.eventSourceUserData, value: agentBarSyntheticEventMagic)
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }

    // MARK: - VoiceInputShield (Head-of-HID Anti-Interrupt Lock During Voice Dictation)

    private enum ShieldMouseState {
        case none
        case pressingSend(downCG: CGPoint)
        case pressingCancel(downCG: CGPoint)
        case draggingCapsule(lastCG: CGPoint, exceededThreshold: Bool)
        case outsideBlocked
    }

    private nonisolated(unsafe) static var shieldHidEventTap: CFMachPort? = nil
    private nonisolated(unsafe) static var shieldHidRunLoopSource: CFRunLoopSource? = nil
    private nonisolated(unsafe) static var shieldSessionEventTap: CFMachPort? = nil
    private nonisolated(unsafe) static var shieldSessionRunLoopSource: CFRunLoopSource? = nil
    private nonisolated(unsafe) static var shieldActive: Bool = false
    private nonisolated(unsafe) static var shieldPrimaryScreenHeight: CGFloat = 900
    private nonisolated(unsafe) static var shieldCapsuleAppKitRect: CGRect = .zero
    private nonisolated(unsafe) static var shieldVoiceSendAppKitRect: CGRect = .zero
    private nonisolated(unsafe) static var shieldVoiceCancelAppKitRect: CGRect = .zero
    private nonisolated(unsafe) static var shieldMouseState: ShieldMouseState = .none
    private nonisolated(unsafe) static var shieldEscStreak: Int = 0
    private nonisolated(unsafe) static var shieldLastEscTime: TimeInterval = 0
    private nonisolated(unsafe) static var shieldLastHintTime: TimeInterval = 0
    private nonisolated(unsafe) static var shieldLastHandledEventTimestamp: CGEventTimestamp = 0
    private nonisolated(unsafe) static var shieldLoggedFirstBlockInSession: Bool = false

    private nonisolated(unsafe) static var shieldOnFinishAndSend: (@MainActor () -> Void)? = nil
    private nonisolated(unsafe) static var shieldOnCancelOnly: (@MainActor () -> Void)? = nil
    private nonisolated(unsafe) static var shieldOnBlockedHint: (@MainActor () -> Void)? = nil
    private nonisolated(unsafe) static var shieldOnDragDelta: (@MainActor (CGPoint) -> Void)? = nil
    private nonisolated(unsafe) static var shieldOnDragEnded: (@MainActor () -> Void)? = nil

    static func configureVoiceInputShieldCallbacks(
        onFinishAndSend: @escaping @MainActor () -> Void,
        onCancelOnly: @escaping @MainActor () -> Void,
        onBlockedHint: @escaping @MainActor () -> Void,
        onDragDelta: @escaping @MainActor (CGPoint) -> Void,
        onDragEnded: @escaping @MainActor () -> Void
    ) {
        shieldOnFinishAndSend = onFinishAndSend
        shieldOnCancelOnly = onCancelOnly
        shieldOnBlockedHint = onBlockedHint
        shieldOnDragDelta = onDragDelta
        shieldOnDragEnded = onDragEnded
    }

    static func updateVoiceInputShieldGeometry(
        primaryScreenHeight: CGFloat,
        capsuleAppKitRect: CGRect,
        voiceSendAppKitRect: CGRect,
        voiceCancelAppKitRect: CGRect
    ) {
        shieldPrimaryScreenHeight = primaryScreenHeight
        shieldCapsuleAppKitRect = capsuleAppKitRect
        shieldVoiceSendAppKitRect = voiceSendAppKitRect
        shieldVoiceCancelAppKitRect = voiceCancelAppKitRect
    }

    private static func destroyVoiceInputShieldTaps() {
        if let tap = shieldHidEventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let src = shieldHidRunLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            }
            CFMachPortInvalidate(tap)
        }
        shieldHidEventTap = nil
        shieldHidRunLoopSource = nil

        if let tap = shieldSessionEventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let src = shieldSessionRunLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            }
            CFMachPortInvalidate(tap)
        }
        shieldSessionEventTap = nil
        shieldSessionRunLoopSource = nil
    }

    private nonisolated static func disableShieldTapsFast() {
        shieldActive = false
        if let tap = shieldHidEventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let tap = shieldSessionEventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
    }

    /// Enables dual-layer `.headInsertEventTap` shields at BOTH `.cghidEventTap` (outranking Doubao's `0x1001ca4c8`
    /// keyboard tap) AND `.cgSessionEventTap` (outranking Doubao's `0x1001ca900` `startMouseMonitor()` tap and target IMK).
    /// - Parameter recreateAtHead: MUST be `true` right after Doubao's 183x32 voice bar opens, because WindowServer's
    ///   `.headInsertEventTap` list is LIFO (whoever creates a tap LAST runs FIRST!).
    static func activateVoiceInputShield(recreateAtHead: Bool = false) {
        guard isAccessibilityTrusted() else { return }
        if !launchedWithAccessibility {
            performSeamlessPostGrantRelaunch(reason: "activateVoiceInputShield on pre-grant PID")
            return
        }

        let wasActive = shieldActive
        if !wasActive {
            shieldMouseState = .none
            shieldEscStreak = 0
            shieldLastEscTime = 0
            shieldLoggedFirstBlockInSession = false
        } else if case .none = shieldMouseState {
            shieldEscStreak = 0
        }

        if recreateAtHead {
            destroyVoiceInputShieldTaps()
        }

        if shieldHidEventTap == nil && shieldSessionEventTap == nil {
            let maskTypes: [CGEventType] = [
                .keyDown, .keyUp, .flagsChanged,
                .leftMouseDown, .leftMouseUp, .leftMouseDragged,
                .rightMouseDown, .rightMouseUp, .rightMouseDragged,
                .otherMouseDown, .otherMouseUp, .otherMouseDragged
            ]
            var mask: CGEventMask = 0
            for t in maskTypes {
                mask |= (1 << t.rawValue)
            }

            let hidCallback: CGEventTapCallBack = { _, type, event, _ in
                KeyInjector.handleVoiceShieldEvent(type: type, event: event, isSessionLayer: false)
            }
            let sessionCallback: CGEventTapCallBack = { _, type, event, _ in
                KeyInjector.handleVoiceShieldEvent(type: type, event: event, isSessionLayer: true)
            }

            if let hidTap = CGEvent.tapCreate(
                tap: .cghidEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: hidCallback,
                userInfo: nil
            ) {
                let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, hidTap, 0)
                CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
                shieldHidEventTap = hidTap
                shieldHidRunLoopSource = src
            }

            if let sesTap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: sessionCallback,
                userInfo: nil
            ) {
                let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, sesTap, 0)
                CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
                shieldSessionEventTap = sesTap
                shieldSessionRunLoopSource = src
            }

            if shieldHidEventTap == nil && shieldSessionEventTap == nil {
                logVoice("VoiceInputShield: FAILED to create both HID & Session taps (listenPreflight=\(CGPreflightListenEventAccess()))")
                return
            }

            if !wasActive || shieldHidEventTap == nil || shieldSessionEventTap == nil {
                logVoice("VoiceInputShield: armed at LIFO head (recreate=\(recreateAtHead), hid=\(shieldHidEventTap != nil), session=\(shieldSessionEventTap != nil))")
            }
        }

        shieldActive = true
        if let tap = shieldHidEventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        if let tap = shieldSessionEventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    static func deactivateVoiceInputShield() {
        disableShieldTapsFast()
        shieldMouseState = .none
        shieldEscStreak = 0
        destroyVoiceInputShieldTaps()
    }

    private nonisolated static func handleVoiceShieldEvent(
        type: CGEventType,
        event: CGEvent,
        isSessionLayer: Bool
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if shieldActive {
                if !isSessionLayer, let tap = shieldHidEventTap {
                    CGEvent.tapEnable(tap: tap, enable: true)
                } else if isSessionLayer, let tap = shieldSessionEventTap {
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
            }
            return Unmanaged.passUnretained(event)
        }

        guard shieldActive else {
            return Unmanaged.passUnretained(event)
        }

        // Always pass AgentBar's own synthetic focus clicks & modifier double-taps straight through!
        if event.getIntegerValueField(.eventSourceUserData) == agentBarSyntheticEventMagic {
            return Unmanaged.passUnretained(event)
        }

        // Deduplicate across dual-layer taps: if `.cghidEventTap` already ran the state machine for this exact
        // event timestamp and it somehow reached `.cgSessionEventTap`, swallow it here without double-running actions!
        let evTs = event.timestamp
        if isSessionLayer && evTs != 0 && evTs == shieldLastHandledEventTimestamp {
            return nil
        }
        shieldLastHandledEventTimestamp = evTs

        if !shieldLoggedFirstBlockInSession && (type == .keyDown || type == .leftMouseDown || type == .rightMouseDown) {
            shieldLoggedFirstBlockInSession = true
            let layerName = isSessionLayer ? "session" : "hid"
            DispatchQueue.main.async {
                logVoice("VoiceInputShield: intercepted & swallowed physical input (type=\(type.rawValue), layer=\(layerName))")
            }
        }

        let now = CACurrentMediaTime()

        // 1) Keyboard shield: block ALL physical keys from reaching Doubao's local keyDown / shiftTap interrupters.
        //    Emergency escape hatch: pressing Esc 3 times within 0.65s force-cancels voice and unlocks immediately.
        if type == .keyDown || type == .keyUp || type == .flagsChanged {
            if type == .keyDown {
                let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if !isRepeat && keyCode == Int64(kVK_Escape) {
                    if now - shieldLastEscTime <= 0.65 {
                        shieldEscStreak += 1
                    } else {
                        shieldEscStreak = 1
                    }
                    shieldLastEscTime = now
                    if shieldEscStreak >= 3 {
                        disableShieldTapsFast()
                        DispatchQueue.main.async {
                            shieldOnCancelOnly?()
                        }
                        return nil
                    }
                } else if !isRepeat {
                    shieldEscStreak = 0
                    if now - shieldLastHintTime > 3.5 {
                        shieldLastHintTime = now
                        DispatchQueue.main.async {
                            shieldOnBlockedHint?()
                        }
                    }
                }
            }
            return nil
        }

        // 2) Mouse click shield: swallow ALL mouseDown/Up/Dragged BEFORE Doubao's `startMouseMonitor()` (0x0200000A) sees them,
        //    while handling clicks on AgentBar's Blue Send button, `×` Cancel button, and capsule dragging internally!
        let cgPt = event.location
        let appKitPt = CGPoint(x: cgPt.x, y: shieldPrimaryScreenHeight - cgPt.y)

        switch type {
        case .leftMouseDown:
            if shieldVoiceCancelAppKitRect.width > 4,
               shieldVoiceCancelAppKitRect.insetBy(dx: -4, dy: -5).contains(appKitPt) {
                shieldMouseState = .pressingCancel(downCG: cgPt)
            } else if shieldVoiceSendAppKitRect.width > 4,
                      shieldVoiceSendAppKitRect.insetBy(dx: -3, dy: -5).contains(appKitPt) {
                shieldMouseState = .pressingSend(downCG: cgPt)
            } else if shieldCapsuleAppKitRect.width > 10,
                      shieldCapsuleAppKitRect.insetBy(dx: -2, dy: -3).contains(appKitPt) {
                shieldMouseState = .draggingCapsule(lastCG: cgPt, exceededThreshold: false)
            } else {
                shieldMouseState = .outsideBlocked
                if now - shieldLastHintTime > 3.5 {
                    shieldLastHintTime = now
                    DispatchQueue.main.async {
                        shieldOnBlockedHint?()
                    }
                }
            }
            return nil

        case .leftMouseDragged:
            switch shieldMouseState {
            case .pressingSend(let downCG), .pressingCancel(let downCG):
                let dx = cgPt.x - downCG.x
                let dy = cgPt.y - downCG.y
                if hypot(dx, dy) > 4.5 {
                    shieldMouseState = .draggingCapsule(lastCG: cgPt, exceededThreshold: true)
                    let delta = CGPoint(x: dx, y: -dy)
                    DispatchQueue.main.async {
                        shieldOnDragDelta?(delta)
                    }
                }
            case .draggingCapsule(let lastCG, let exceeded):
                let dx = cgPt.x - lastCG.x
                let dy = cgPt.y - lastCG.y
                if exceeded || hypot(dx, dy) > 4.5 {
                    shieldMouseState = .draggingCapsule(lastCG: cgPt, exceededThreshold: true)
                    let delta = CGPoint(x: dx, y: -dy)
                    DispatchQueue.main.async {
                        shieldOnDragDelta?(delta)
                    }
                }
            default:
                break
            }
            return nil

        case .leftMouseUp:
            let state = shieldMouseState
            shieldMouseState = .none
            switch state {
            case .pressingSend(let downCG):
                if hypot(cgPt.x - downCG.x, cgPt.y - downCG.y) <= 10 {
                    disableShieldTapsFast()
                    DispatchQueue.main.async {
                        shieldOnFinishAndSend?()
                    }
                }
            case .pressingCancel(let downCG):
                if hypot(cgPt.x - downCG.x, cgPt.y - downCG.y) <= 10 {
                    disableShieldTapsFast()
                    DispatchQueue.main.async {
                        shieldOnCancelOnly?()
                    }
                }
            case .draggingCapsule(_, let exceeded) where exceeded:
                DispatchQueue.main.async {
                    shieldOnDragEnded?()
                }
            default:
                break
            }
            return nil

        case .rightMouseDown:
            let inVoiceControls = (shieldVoiceSendAppKitRect.width > 4 && shieldVoiceSendAppKitRect.insetBy(dx: -4, dy: -5).contains(appKitPt))
                || (shieldVoiceCancelAppKitRect.width > 4 && shieldVoiceCancelAppKitRect.insetBy(dx: -4, dy: -5).contains(appKitPt))
            if !inVoiceControls && now - shieldLastHintTime > 3.5 {
                shieldLastHintTime = now
                DispatchQueue.main.async {
                    shieldOnBlockedHint?()
                }
            }
            return nil

        case .rightMouseUp:
            let inVoiceControls = (shieldVoiceSendAppKitRect.width > 4 && shieldVoiceSendAppKitRect.insetBy(dx: -4, dy: -5).contains(appKitPt))
                || (shieldVoiceCancelAppKitRect.width > 4 && shieldVoiceCancelAppKitRect.insetBy(dx: -4, dy: -5).contains(appKitPt))
            if inVoiceControls {
                disableShieldTapsFast()
                DispatchQueue.main.async {
                    shieldOnCancelOnly?()
                }
            }
            return nil

        default:
            return nil
        }
    }
}
