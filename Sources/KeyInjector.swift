import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

@MainActor
enum KeyInjector {
    static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    static func requestAccessibilityPermission() {
        // If not trusted, clear any stale ghost TCC entry (from older ad-hoc builds) first
        // so System Settings won't display a stuck "ON" toggle that does nothing.
        if !AXIsProcessTrusted() {
            let bundleId = Bundle.main.bundleIdentifier ?? "com.local.agy-command-bar"
            let reset = Process()
            reset.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            reset.arguments = ["reset", "Accessibility", bundleId]
            try? reset.run()
            reset.waitUntilExit()
        }

        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)

        // macOS 13+ / Sequoia / Tahoe modern Privacy & Security extension URI (with legacy fallback)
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

        // Also explicitly bring System Settings to front after a brief beat (needed for LSUIElement accessory apps)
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

    /// Snapshot and restore NSPasteboard string/items so inserting a command doesn't destroy the user's clipboard.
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

    /// Inserts a slash command into the currently focused Antigravity input box using clipboard paste
    /// (immune to Chinese IME conversion) and restores the previous clipboard afterwards.
    static func insertCommand(
        _ command: String,
        autoSend: Bool,
        ensureTargetAppActive: (() -> Bool)? = nil,
        completion: ((Bool, String) -> Void)? = nil
    ) {
        guard isAccessibilityTrusted() else {
            completion?(false, "未获得辅助功能权限，请点左侧橙色 ! 授权")
            return
        }

        let switchedApp = ensureTargetAppActive?() ?? false
        let initialDelay: TimeInterval = switchedApp ? 0.12 : 0.02

        DispatchQueue.main.asyncAfter(deadline: .now() + initialDelay) {
            let pb = NSPasteboard.general
            let snapshot = PasteboardSnapshot.capture(from: pb)

            let textToInsert = autoSend ? command : (command.hasSuffix(" ") ? command : command + " ")
            pb.clearContents()
            pb.setString(textToInsert, forType: .string)
            let tempChangeCount = pb.changeCount

            postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)

            if autoSend {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) {
                    postKeyCombo(keyCode: CGKeyCode(kVK_Return), flags: [])
                }
            }

            let restoreDelay: TimeInterval = autoSend ? 0.32 : 0.22
            DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
                if pb.changeCount == tempChangeCount {
                    snapshot.restore(to: pb)
                }
                completion?(true, autoSend ? "已发送 \(command)" : "已填入 \(command)")
            }
        }
    }

    /// Selects all text in the currently focused chat box and copies it to the system clipboard.
    static func copyInputBoxContent(
        selectAllFirst: Bool = true,
        completion: @escaping (Bool, String) -> Void
    ) {
        guard isAccessibilityTrusted() else {
            completion(false, "未获得辅助功能权限，请点左侧橙色 ! 授权")
            return
        }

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
                    // Deselect cleanly to end of text so typing won't overwrite the draft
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

    /// Cuts all content from the currently focused chat box.
    static func cutInputBoxContent(completion: @escaping (Bool, String) -> Void) {
        guard isAccessibilityTrusted() else {
            completion(false, "未获得辅助功能权限，请点左侧橙色 ! 授权")
            return
        }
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

    /// Clears all content in the currently focused chat box.
    static func clearInputBoxContent(completion: @escaping (Bool, String) -> Void) {
        guard isAccessibilityTrusted() else {
            completion(false, "未获得辅助功能权限，请点左侧橙色 ! 授权")
            return
        }
        postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_A), flags: .maskCommand)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            postKeyCombo(keyCode: CGKeyCode(kVK_Delete), flags: [])
            completion(true, "已清空输入框")
        }
    }

    /// Pastes the current system clipboard into the currently focused chat box (optionally sending immediately).
    static func pasteIntoInputBox(autoSend: Bool = false, completion: @escaping (Bool, String) -> Void) {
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

    /// Triggers Doubao Voice Input by synthesizing a realistic hardware double-tap of Right Option (kVK_RightOption = 0x3D).
    static func triggerDoubaoVoice(completion: @escaping (Bool, String) -> Void) {
        guard isAccessibilityTrusted() else {
            completion(false, "未获得辅助功能权限，请点左侧橙色 ! 授权")
            return
        }

        let singleRightOptionTap = {
            postRightOptionFlag(pressed: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) {
                postRightOptionFlag(pressed: false)
            }
        }

        singleRightOptionTap()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.13) {
            singleRightOptionTap()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                completion(true, "已触发豆包语音 (双击右 ⌥)")
            }
        }
    }

    private static func postRightOptionFlag(pressed: Bool) {
        guard let source = CGEventSource(stateID: .hidSystemState) ?? CGEventSource(stateID: .combinedSessionState) else { return }
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_RightOption), keyDown: pressed) else {
            return
        }
        event.type = .flagsChanged
        if pressed {
            // Exact macOS HID flags for Right Option: NX_ALTERNATEMASK (0x00080000) | NX_DEVICERALTKEYMASK (0x00000040)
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
