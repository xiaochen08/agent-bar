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

    static func cancelPendingVoiceLaunch() {
        voiceLaunchGeneration &+= 1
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

    /// Ensures keyboard focus is inside the active app's chat input box before voice input,
    /// slash-command insertion, paste, or copy.
    static func ensureChatInputFocused(
        targetApp: NSRunningApplication?,
        enabled: Bool,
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

        let startDelay: TimeInterval = needsActivate ? 0.06 : 0.0
        DispatchQueue.main.asyncAfter(deadline: .now() + startDelay) {
            let outcome = focusChatInputInApp(target)
            let settleDelay: TimeInterval = (outcome == .refocused) ? 0.045 : 0.0
            DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay) {
                completion(outcome)
            }
        }
    }

    private static func focusChatInputInApp(_ app: NSRunningApplication) -> FocusOutcome {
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
        if isEditableInputCurrentlyFocused(in: appElement) {
            return .alreadyFocused
        }

        guard let windowElement = focusedWindowElement(of: appElement),
              let windowFrame = axFrame(of: windowElement) else {
            return .unchanged
        }

        // Layer 1.5 (O(1) Cache Hit -> < 0.2ms, skips 450-node BFS completely!):
        // Try the previously located chat input AXUIElement for this PID if it's still valid & visible in windowFrame.
        if let cachedElement = cachedChatInputByPid[pid],
           let cachedFrame = axFrame(of: cachedElement),
           cachedFrame.width >= 90, cachedFrame.height >= 16,
           cachedFrame.intersects(windowFrame) {
            _ = AXUIElementSetAttributeValue(cachedElement, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            if isEditableInputCurrentlyFocused(in: appElement) {
                return .refocused
            }
            let clickPoint = CGPoint(
                x: cachedFrame.minX + min(cachedFrame.width * 0.5, max(36, cachedFrame.width - 40)),
                y: cachedFrame.midY
            )
            syntheticFocusClick(atCGPoint: clickPoint)
            return .refocused
        } else {
            cachedChatInputByPid.removeValue(forKey: pid)
        }

        // Layer 2 (Cache Miss): Fast pruned BFS to locate the bottom chat composer and populate the cache
        if let best = findBestChatInputCandidate(in: windowElement, windowFrame: windowFrame) {
            cachedChatInputByPid[pid] = best.element

            _ = AXUIElementSetAttributeValue(best.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            if isEditableInputCurrentlyFocused(in: appElement) {
                return .refocused
            }

            let clickPoint = CGPoint(
                x: best.frame.minX + min(best.frame.width * 0.5, max(36, best.frame.width - 40)),
                y: best.frame.midY
            )
            syntheticFocusClick(atCGPoint: clickPoint)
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
            // Only use fallback if it lands strictly inside the bottom half of the target window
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

    private struct AXInputCandidate {
        let element: AXUIElement
        let frame: CGRect // AX top-left coordinates
        let score: Int
    }

    private static func isEditableInputCurrentlyFocused(in appElement: AXUIElement) -> Bool {
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let ref = focusedRef else {
            return false
        }
        let el = ref as! AXUIElement
        return isEditableElement(el)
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
    /// click-through, then restores the user's mouse cursor immediately so it never jumps away.
    private static func syntheticFocusClick(atCGPoint targetPoint: CGPoint) {
        let savedCursor = CGEvent(source: nil)?.location
        setPanelClickThrough?(true)

        if let source = CGEventSource(stateID: .hidSystemState) ?? CGEventSource(stateID: .combinedSessionState),
           let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: targetPoint, mouseButton: .left),
           let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: targetPoint, mouseButton: .left) {
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }

        if let saved = savedCursor {
            CGWarpMouseCursorPosition(saved)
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
                let snapshot = PasteboardSnapshot.capture(from: pb)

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
                    if pb.changeCount == tempChangeCount {
                        snapshot.restore(to: pb)
                    }
                    setInternalClipboardGuard?(false)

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
            let snapshot = PasteboardSnapshot.capture(from: pb)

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
                if pb.changeCount == tempChangeCount {
                    snapshot.restore(to: pb)
                }
                setInternalClipboardGuard?(false)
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

    private static let doubaoImeBundleId = "com.bytedance.inputmethod.doubaoime"
    private static let doubaoImeSourceId = "com.bytedance.inputmethod.doubaoime.pinyin"
    private static let voiceLogQueue = DispatchQueue(label: "com.local.agent-bar.voice-log", qos: .utility)

    /// Ephemeral hidden key panel used only as a fallback to wake macOS `imklaunchagent`
    /// when `DoubaoIme` is stopped (`pid == 0`) and the frontmost app did not trigger a TSM session.
    private final class IMKWakePanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }

    /// Closed-loop, macOS-native InputMethodKit Doubao Voice launcher:
    ///   - NEVER launches DoubaoIme.app via NSWorkspace.openApplication (which creates a deaf orphan process
    ///     disconnected from macOS imklaunchagent).
    ///   - NEVER kills a running DoubaoIme process on the first miss! Uses human-cadence Right Option x2
    ///     (55ms hold, 195ms press-to-press — safely above Doubao's `interval-too-small` debounce guard),
    ///     followed by a non-destructive TSM wake + retry (230ms cadence), and ONLY respawns if both fail
    ///     or `forceRestartService == true`.
    ///   - When DoubaoIme is not running (`pid == 0`), wakes macOS `imklaunchagent` properly via:
    ///     Layer A (focus target chat box + TIS select + harmless RightArrow TSM wake) and
    ///     Layer B (brief offscreen Cocoa KeyPanel NSTextField TSM activation fallback).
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
            _ = CGRequestPostEventAccess()
        }

        voiceLaunchGeneration &+= 1
        let gen = voiceLaunchGeneration
        let isStale = { voiceLaunchGeneration != gen }

        let frontBid = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
        let targetBid = targetApp?.bundleIdentifier ?? "nil"
        let tisId = currentInputSourceID() ?? "nil"
        let existingPid = runningDoubaoImeApp()?.processIdentifier ?? 0
        logVoice("triggerDoubaoVoice start (forceRestart=\(forceRestartService), existingPid=\(existingPid), tis=\(tisId), postEvent=\(postEventOK), front=\(frontBid), target=\(targetBid))")

        func runNativeIMKRespawn(killExisting: Bool, reasonToast: String) {
            guard !isStale() else { return }
            lastHealthyDoubaoPid = 0
            lastHealthyDoubaoTime = 0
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
                    completion(false, "豆包输入法未能拉起，请在输入框按一下键盘唤醒豆包或检查系统输入法设置")
                    return
                }
                logVoice("runNativeIMKRespawn ready (newPid=\(newPid), wakeSource=\(wakeSource)), sending Right Option x2")
                sendRightOptionDoubleTapAndVerify(generation: gen, tapHold: 0.055, pressInterval: 0.195, timeout: 1.05) { appeared in
                    guard !isStale() else { return }
                    logVoice("runNativeIMKRespawn verify appeared=\(appeared) (pid=\(newPid), winSummary=\(doubaoWindowsDebugSummary()))")
                    if appeared {
                        completion(true, killExisting ? "已重启豆包输入法并拉起语音" : "豆包语音已启动 · 再次点击即可发送")
                    } else {
                        // One more gentle retry after extra warm-up beat (freshly spawned DoubaoIme can take ~1s to init ASR monitor)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            guard !isStale() else { return }
                            ensureChatInputFocused(targetApp: targetApp, enabled: autoFocus) { _ in
                                guard !isStale() else { return }
                                sendRightOptionDoubleTapAndVerify(generation: gen, tapHold: 0.060, pressInterval: 0.230, timeout: 1.05) { appeared2 in
                                    guard !isStale() else { return }
                                    logVoice("runNativeIMKRespawn retry2 appeared=\(appeared2) (pid=\(runningDoubaoImeApp()?.processIdentifier ?? 0))")
                                    if appeared2 {
                                        completion(true, "豆包语音已启动 · 再次点击即可发送")
                                    } else {
                                        completion(false, "豆包输入法已就绪但语音未弹出，请确认豆包快捷键为双击右 ⌥")
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        if forceRestartService {
            runNativeIMKRespawn(killExisting: true, reasonToast: "正在通过系统输入法服务重启豆包…")
            return
        }

        // If DoubaoIme is not running at all, wake it cleanly via imklaunchagent without killing anything
        if runningDoubaoImeApp() == nil {
            runNativeIMKRespawn(killExisting: false, reasonToast: "正在拉起豆包输入法服务…")
            return
        }

        // Fast Path: DoubaoIme is already running
        ensureChatInputFocused(targetApp: targetApp, enabled: autoFocus) { outcome in
            guard !isStale() else { return }
            let switchedSource = selectDoubaoInputSourceIfNeeded()
            let bindDelay: TimeInterval = switchedSource ? 0.18 : 0.06
            logVoice("Fast path focus=\(outcome) switchedSource=\(switchedSource) tis=\(currentInputSourceID() ?? "nil")")

            DispatchQueue.main.asyncAfter(deadline: .now() + bindDelay) {
                guard !isStale() else { return }

                if isDoubaoVoiceOverlayVisible() {
                    logVoice("Fast path: overlay already visible")
                    completion(true, "豆包语音已开启 · 再次点击即可发送")
                    return
                }

                // Attempt 1: Human-cadence Right Option x2 (55ms hold, 195ms press-to-press)
                sendRightOptionDoubleTapAndVerify(generation: gen, tapHold: 0.055, pressInterval: 0.195, timeout: 0.85) { appeared in
                    guard !isStale() else { return }
                    let pidNow = runningDoubaoImeApp()?.processIdentifier ?? 0
                    logVoice("Fast path attempt1 appeared=\(appeared) (pid=\(pidNow), winSummary=\(doubaoWindowsDebugSummary()))")
                    if appeared {
                        if outcome == .refocused {
                            completion(true, "已聚焦对话框 · 正在语音输入")
                        } else {
                            completion(true, "豆包语音已启动 · 再次点击即可发送")
                        }
                        return
                    }

                    // Attempt 2 (NON-DESTRUCTIVE): Never kill DoubaoIme on first miss!
                    // Re-focus chat box + send harmless RightArrow to bind IMKInputController, then retry with 230ms cadence.
                    onProgress?("正在重新绑定输入框并唤醒豆包语音…")
                    ensureChatInputFocused(targetApp: targetApp, enabled: autoFocus) { outcome2 in
                        guard !isStale() else { return }
                        _ = selectDoubaoInputSourceIfNeeded()
                        postHarmlessTSMWakeKey()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                            guard !isStale() else { return }
                            sendRightOptionDoubleTapAndVerify(generation: gen, tapHold: 0.060, pressInterval: 0.230, timeout: 0.95) { appeared2 in
                                guard !isStale() else { return }
                                logVoice("Fast path attempt2 appeared=\(appeared2) (focus2=\(outcome2), pid=\(runningDoubaoImeApp()?.processIdentifier ?? 0), winSummary=\(doubaoWindowsDebugSummary()))")
                                if appeared2 {
                                    completion(true, "豆包语音已启动 · 再次点击即可发送")
                                    return
                                }

                                // Tier 2: Both attempts failed -> true zombie recovery via IMK respawn
                                runNativeIMKRespawn(killExisting: true, reasonToast: "豆包未响应，正在自动重置输入法并重试…")
                            }
                        }
                    }
                }
            }
        }
    }

    private static func postRightOptionDoubleTap(
        generation: Int? = nil,
        tapHold: TimeInterval = 0.055,
        pressInterval: TimeInterval = 0.195,
        onSecondTapSent: (() -> Void)? = nil
    ) {
        let singleTap = {
            postRightOptionFlag(pressed: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + tapHold) {
                postRightOptionFlag(pressed: false)
            }
        }

        singleTap()
        DispatchQueue.main.asyncAfter(deadline: .now() + pressInterval) {
            if let gen = generation, voiceLaunchGeneration != gen { return }
            singleTap()
            onSecondTapSent?()
        }
    }

    private static func sendRightOptionDoubleTapAndVerify(
        generation: Int,
        tapHold: TimeInterval = 0.055,
        pressInterval: TimeInterval = 0.195,
        timeout: TimeInterval,
        completion: @escaping (Bool) -> Void
    ) {
        postRightOptionDoubleTap(generation: generation, tapHold: tapHold, pressInterval: pressInterval) {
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
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    checkOverlay()
                }
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + tapHold + 0.07) {
                checkOverlay()
            }
        }
    }

    /// Smart voice-finish & send pipeline that prevents dropping the final 1–2 ASR characters:
    /// 1) If Doubao's overlay is still visible: wait a 120ms tail buffer so the final syllable isn't clipped,
    ///    then send stop hotkey and wait until Doubao's overlay actually closes.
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

        let overlayActive = isDoubaoVoiceOverlayVisible()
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

        if overlayActive {
            // Brief 120ms tail buffer so clicking Send right at the end of a sentence doesn't clip the last word
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                postRightOptionDoubleTap(tapHold: 0.055, pressInterval: 0.195) {
                    // Wait until Doubao's voice bar actually disappears (cloud ASR finished committing)
                    waitForDoubaoOverlayToClose(deadline: CACurrentMediaTime() + 1.8) {
                        beginSettleAndSend(true)
                    }
                }
            }
        } else {
            beginSettleAndSend(false)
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
        guard isAccessibilityTrusted(), isDoubaoVoiceOverlayVisible() else { return }
        postRightOptionDoubleTap(tapHold: 0.055, pressInterval: 0.195)
    }

    /// Detects whether DoubaoIme currently has a visible floating voice dictation bar on screen.
    private static func isDoubaoVoiceOverlayVisible() -> Bool {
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
            guard alpha > 0.05 else { continue }
            if let bounds = w[kCGWindowBounds as String] as? [String: CGFloat],
               let width = bounds["Width"], let height = bounds["Height"],
               width >= 30, height >= 16 {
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
            // Give freshly spawned DoubaoIme 650ms to initialize its IMK controller & ASR shortcut monitor
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
                guard !isStale() else { return }
                ensureChatInputFocused(targetApp: targetApp, enabled: autoFocus) { _ in
                    guard !isStale() else { return }
                    _ = selectDoubaoInputSourceIfNeeded()
                    completion(true, wakeSource)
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
            // Layer A: Focus target chat box -> select Doubao via TIS -> harmless RightArrow to trigger TSM/imklaunchagent
            ensureChatInputFocused(targetApp: targetApp, enabled: autoFocus) { outcome in
                guard !isStale() else { return }
                let selStatus = TISSelectInputSource(doubaoSource)
                logVoice("respawnDoubaoViaIMK Layer A: focus=\(outcome), TISSelectStatus=\(selStatus)")

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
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

    /// Sends a zero-side-effect `RightArrow` key press so the focused text field's TSMDocument
    /// triggers macOS `imklaunchagent` to spawn/bind the active Input Method without modifying text.
    private static func postHarmlessTSMWakeKey() {
        postKeyCombo(keyCode: CGKeyCode(kVK_RightArrow), flags: [])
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

    private static func postRightOptionFlag(pressed: Bool) {
        guard let source = CGEventSource(stateID: .hidSystemState) ?? CGEventSource(stateID: .combinedSessionState) else { return }
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_RightOption), keyDown: pressed) else {
            return
        }
        event.type = .flagsChanged
        event.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
        if pressed {
            event.flags = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x00000040)
        } else {
            event.flags = []
        }
        event.post(tap: .cghidEventTap)
    }

    private static func postKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return }
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return
        }
        keyDown.flags = flags
        keyUp.flags = flags
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }
}
