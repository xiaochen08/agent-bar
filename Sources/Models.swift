import Foundation
import SwiftUI

enum CommandCategory: String, Codable, CaseIterable, Identifiable {
    case builtin = "内置"
    case skill = "Skills"
    case custom = "自定义"

    var id: String { rawValue }
}

struct CommandItem: Identifiable, Codable, Equatable {
    let id: String
    var command: String          // e.g. "/plan" or custom text
    var label: String            // Short label shown on pill, e.g. "/plan"
    var summary: String          // Description shown in tooltip & picker
    var category: CommandCategory
    var isCustom: Bool = false

    static func normalizedCommand(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var displayWithoutLeadingSlash: String {
        if label.hasPrefix("/") {
            return String(label.dropFirst())
        }
        return label
    }
}

/// Items that remain permanently visible outside the collapsed corner badge.
/// Users can freely add, remove, or swap these between built-in actions (Copy/Paste/Cut/Clear/Mode)
/// and any slash command or custom command.
enum RestingSlot: Codable, Equatable, Identifiable, Hashable {
    case copyAll
    case paste
    case doubaoVoice
    case cutAll
    case clearInput
    case modeToggle
    case command(String) // CommandItem.id

    var id: String {
        switch self {
        case .copyAll: return "slot:copyAll"
        case .paste: return "slot:paste"
        case .doubaoVoice: return "slot:doubaoVoice"
        case .cutAll: return "slot:cutAll"
        case .clearInput: return "slot:clearInput"
        case .modeToggle: return "slot:modeToggle"
        case .command(let cmdId): return "slot:cmd:\(cmdId)"
        }
    }

    static let builtInActionSlots: [RestingSlot] = [
        .copyAll, .paste, .doubaoVoice, .cutAll, .clearInput, .modeToggle
    ]

    var builtInTitle: String? {
        switch self {
        case .copyAll: return "复制"
        case .paste: return "粘贴"
        case .doubaoVoice: return "豆包语音"
        case .cutAll: return "剪切"
        case .clearInput: return "清空"
        case .modeToggle: return "模式切换"
        case .command: return nil
        }
    }

    var builtInIcon: String? {
        switch self {
        case .copyAll: return "doc.on.doc"
        case .paste: return "doc.on.clipboard"
        case .doubaoVoice: return "mic"
        case .cutAll: return "scissors"
        case .clearInput: return "eraser"
        case .modeToggle: return "paperplane"
        case .command: return nil
        }
    }
}

enum ExpandDirection: String, Codable, CaseIterable {
    case left = "left"   // Docked on right corner, springs open to the left
    case right = "right" // Docked on left corner, springs open to the right
}

struct PersistedConfig: Codable {
    var pinnedIds: [String]
    var restingSlots: [RestingSlot]?
    var customCommands: [CommandItem]
    var autoSend: Bool
    var onlyShowForAntigravity: Bool
    var followAntigravityWindow: Bool
    var expandDirection: ExpandDirection?
    var offsetX: Double
    var offsetY: Double
}

@MainActor
final class CommandStore: ObservableObject {
    @Published var allCommands: [CommandItem] = []
    @Published var pinnedIds: [String] = [] {
        didSet { saveConfig() }
    }
    @Published var restingSlots: [RestingSlot] = [.copyAll, .paste, .doubaoVoice] {
        didSet { saveConfig() }
    }
    @Published var customCommands: [CommandItem] = [] {
        didSet {
            rebuildAllCommands()
            saveConfig()
        }
    }
    @Published var autoSend: Bool = false {
        didSet { saveConfig() }
    }
    @Published var onlyShowForAntigravity: Bool = true {
        didSet { saveConfig() }
    }
    @Published var followAntigravityWindow: Bool = true {
        didSet { saveConfig() }
    }
    @Published var expandDirection: ExpandDirection = .right {
        didSet { saveConfig() }
    }
    /// Offset relative to Antigravity window's bottom-left corner (when expanding right)
    /// or bottom-right corner (when expanding left).
    @Published var badgeOffset: CGPoint = CGPoint(x: 276, y: 158) {
        didSet { saveConfig() }
    }
    @Published var toastMessage: String? = nil
    @Published var toastIsWarning: Bool = false
    @Published var hasAccessibilityPermission: Bool = false
    @Published var clipboardPreview: String = ""

    private var discoveredSkills: [CommandItem] = []
    private var toastClearWorkItem: DispatchWorkItem?
    private var isLoadingConfig = false

    static let maxRestingSlots = 4

    static let defaultPinnedIds: [String] = [
        "builtin:/plan",
        "builtin:/compact",
        "builtin:/boost",
        "builtin:/goal",
        "builtin:/grill-me",
        "builtin:/browser",
        "builtin:/learn"
    ]

    static let defaultRestingSlots: [RestingSlot] = [.copyAll, .paste, .doubaoVoice]

    static let builtInCommands: [CommandItem] = [
        CommandItem(id: "builtin:/plan", command: "/plan", label: "/plan", summary: "先制定分步计划再执行复杂任务", category: .builtin),
        CommandItem(id: "builtin:/compact", command: "/compact", label: "/compact", summary: "压缩并总结当前对话上下文，释放窗口", category: .builtin),
        CommandItem(id: "builtin:/boost", command: "/boost", label: "/boost", summary: "深度思考、多视角规划与严格验证", category: .builtin),
        CommandItem(id: "builtin:/goal", command: "/goal", label: "/goal", summary: "长时间自主推进，直到目标彻底完成", category: .builtin),
        CommandItem(id: "builtin:/grill-me", command: "/grill-me", label: "/grill-me", summary: "通过交互式追问访谈对齐需求与方案", category: .builtin),
        CommandItem(id: "builtin:/teamwork", command: "/teamwork", label: "/teamwork", summary: "启动多 Agent 团队协作完成大项目", category: .builtin),
        CommandItem(id: "builtin:/browser", command: "/browser", label: "/browser", summary: "打开或操控内置浏览器完成网页任务", category: .builtin),
        CommandItem(id: "builtin:/schedule", command: "/schedule", label: "/schedule", summary: "创建定时循环任务或一次性延时提醒", category: .builtin),
        CommandItem(id: "builtin:/learn", command: "/learn", label: "/learn", summary: "将本次经验沉淀为持久化规则或配置", category: .builtin),
        CommandItem(id: "builtin:/plugin", command: "/plugin", label: "/plugin", summary: "管理、创建或启停 Antigravity 插件", category: .builtin),
        CommandItem(id: "builtin:/automation", command: "/automation", label: "/automation", summary: "设计、创建或排查后台定时自动化任务", category: .builtin),
        CommandItem(id: "builtin:/swarm", command: "/swarm", label: "/swarm", summary: "启动多 Agent 蜂群协同看板", category: .builtin)
    ]

    private var configURL: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("agy-command-bar", isDirectory: true)
        return dir.appendingPathComponent("config.json")
    }

    init() {
        loadConfig()
        refreshSkills()
        refreshClipboardPreview()
        hasAccessibilityPermission = KeyInjector.isAccessibilityTrusted()
    }

    var pinnedCommands: [CommandItem] {
        let lookup = Dictionary(uniqueKeysWithValues: allCommands.map { ($0.id, $0) })
        return pinnedIds.compactMap { lookup[$0] }
    }

    func command(for id: String) -> CommandItem? {
        allCommands.first { $0.id == id }
    }

    func title(for slot: RestingSlot) -> String {
        if let t = slot.builtInTitle { return t }
        if case .command(let cmdId) = slot {
            return command(for: cmdId)?.label ?? cmdId
        }
        return ""
    }

    func isPinned(_ item: CommandItem) -> Bool {
        pinnedIds.contains(item.id)
    }

    func togglePin(_ item: CommandItem) {
        if let idx = pinnedIds.firstIndex(of: item.id) {
            pinnedIds.remove(at: idx)
            showToast("已取消置顶 \(item.label)")
        } else {
            pinnedIds.append(item.id)
            showToast("已置顶 \(item.label)")
        }
    }

    // MARK: - Resting Slot Customization

    func isInRestingSlots(_ slot: RestingSlot) -> Bool {
        restingSlots.contains(slot)
    }

    func replaceRestingSlot(at index: Int, with newSlot: RestingSlot) {
        guard restingSlots.indices.contains(index) else { return }
        if let existingIdx = restingSlots.firstIndex(of: newSlot), existingIdx != index {
            restingSlots.swapAt(index, existingIdx)
        } else {
            restingSlots[index] = newSlot
        }
        showToast("角标常驻已替换为「\(title(for: newSlot))」")
    }

    func addRestingSlot(_ slot: RestingSlot) {
        guard !restingSlots.contains(slot) else { return }
        if restingSlots.count >= Self.maxRestingSlots {
            showToast("角标常驻最多保留 \(Self.maxRestingSlots) 项，可右键替换已有项", isWarning: true)
            return
        }
        restingSlots.append(slot)
        showToast("已固定到角标常驻：\(title(for: slot))")
    }

    func removeRestingSlot(_ slot: RestingSlot) {
        restingSlots.removeAll { $0 == slot }
        showToast("已从角标常驻移出")
    }

    func resetRestingSlots() {
        restingSlots = Self.defaultRestingSlots
        showToast("角标常驻已恢复默认（复制 / 粘贴 / 豆包语音）")
    }

    // MARK: - Custom Commands

    func addCustomCommand(command: String, label: String, summary: String) {
        let cleanCmd = CommandItem.normalizedCommand(command)
        guard !cleanCmd.isEmpty else { return }
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? cleanCmd : label.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "自定义快捷命令" : summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let newItem = CommandItem(
            id: "custom:\(UUID().uuidString)",
            command: cleanCmd,
            label: cleanLabel,
            summary: cleanSummary,
            category: .custom,
            isCustom: true
        )
        customCommands.append(newItem)
        pinnedIds.append(newItem.id)
        showToast("已添加并置顶 \(cleanLabel)")
    }

    func removeCustomCommand(_ item: CommandItem) {
        customCommands.removeAll { $0.id == item.id }
        pinnedIds.removeAll { $0 == item.id }
        restingSlots.removeAll { $0 == .command(item.id) }
        showToast("已删除 \(item.label)")
    }

    func refreshSkills() {
        discoveredSkills = SkillScanner.scanAllSkills()
        rebuildAllCommands()
    }

    func resetBadgeOffset() {
        badgeOffset = expandDirection == .right ? CGPoint(x: 276, y: 158) : CGPoint(x: -24, y: 158)
        showToast("已重置角标位置")
    }

    func refreshClipboardPreview() {
        if let str = NSPasteboard.general.string(forType: .string) {
            let singleLine = str
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if singleLine.count > 70 {
                clipboardPreview = String(singleLine.prefix(70)) + "…"
            } else {
                clipboardPreview = singleLine
            }
        } else {
            clipboardPreview = ""
        }
    }

    func showToast(_ message: String, isWarning: Bool = false, duration: TimeInterval = 1.6) {
        toastClearWorkItem?.cancel()
        toastMessage = message
        toastIsWarning = isWarning

        let work = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.22)) {
                self?.toastMessage = nil
            }
        }
        toastClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private func rebuildAllCommands() {
        var result: [CommandItem] = []
        var seenCommands = Set<String>()

        for item in Self.builtInCommands {
            result.append(item)
            seenCommands.insert(item.command.lowercased())
        }
        for skill in discoveredSkills {
            if !seenCommands.contains(skill.command.lowercased()) {
                result.append(skill)
                seenCommands.insert(skill.command.lowercased())
            }
        }
        for custom in customCommands {
            result.append(custom)
        }
        allCommands = result
    }

    private func loadConfig() {
        isLoadingConfig = true
        defer { isLoadingConfig = false }

        guard let data = try? Data(contentsOf: configURL),
              let cfg = try? JSONDecoder().decode(PersistedConfig.self, from: data) else {
            pinnedIds = Self.defaultPinnedIds
            restingSlots = Self.defaultRestingSlots
            customCommands = []
            autoSend = false
            onlyShowForAntigravity = true
            followAntigravityWindow = true
            expandDirection = .right
            badgeOffset = CGPoint(x: 276, y: 158)
            return
        }

        pinnedIds = cfg.pinnedIds.isEmpty ? Self.defaultPinnedIds : cfg.pinnedIds
        restingSlots = cfg.restingSlots ?? Self.defaultRestingSlots
        customCommands = cfg.customCommands
        autoSend = cfg.autoSend
        onlyShowForAntigravity = cfg.onlyShowForAntigravity
        followAntigravityWindow = cfg.followAntigravityWindow
        // Migrate previous default (.left, x: -24, y: 152) to the new natural left-to-right default
        if cfg.expandDirection == .left && cfg.offsetX == -24 && cfg.offsetY == 152 {
            expandDirection = .right
            badgeOffset = CGPoint(x: 276, y: 158)
        } else {
            expandDirection = cfg.expandDirection ?? .right
            badgeOffset = CGPoint(x: cfg.offsetX, y: cfg.offsetY)
        }
    }

    private func saveConfig() {
        guard !isLoadingConfig else { return }
        let cfg = PersistedConfig(
            pinnedIds: pinnedIds,
            restingSlots: restingSlots,
            customCommands: customCommands,
            autoSend: autoSend,
            onlyShowForAntigravity: onlyShowForAntigravity,
            followAntigravityWindow: followAntigravityWindow,
            expandDirection: expandDirection,
            offsetX: Double(badgeOffset.x),
            offsetY: Double(badgeOffset.y)
        )
        let dir = configURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(cfg) {
            try? data.write(to: configURL, options: .atomic)
        }
    }
}

enum SkillScanner {
    static func scanAllSkills() -> [CommandItem] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        var skillFiles: [URL] = []

        collectSkillFiles(in: home.appendingPathComponent(".gemini/config/skills"), into: &skillFiles)
        collectSkillFiles(in: home.appendingPathComponent(".agents/skills"), into: &skillFiles)
        let pluginsDir = home.appendingPathComponent(".gemini/config/plugins")
        if let plugins = try? fm.contentsOfDirectory(at: pluginsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for plugin in plugins {
                collectSkillFiles(in: plugin.appendingPathComponent("skills"), into: &skillFiles)
            }
        }
        collectSkillFiles(in: home.appendingPathComponent(".gemini/antigravity/builtin/skills"), into: &skillFiles)

        var seenNames = Set<String>()
        var items: [CommandItem] = []

        for fileURL in skillFiles {
            guard let parsed = parseSkillFile(fileURL) else { continue }
            let key = parsed.name.lowercased()
            guard !seenNames.contains(key) else { continue }
            seenNames.insert(key)

            let slash = "/" + parsed.name
            items.append(CommandItem(
                id: "skill:\(slash)",
                command: slash,
                label: slash,
                summary: parsed.description.isEmpty ? "本地 Skill 命令" : parsed.description,
                category: .skill
            ))
        }

        return items.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    private static func collectSkillFiles(in rootDir: URL, into output: inout [URL]) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: rootDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return
        }
        for child in children {
            let skillMd = child.appendingPathComponent("SKILL.md")
            if fm.fileExists(atPath: skillMd.path) {
                output.append(skillMd)
            }
        }
    }

    private struct ParsedSkill {
        let name: String
        let description: String
    }

    private static func parseSkillFile(_ url: URL) -> ParsedSkill? {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = content.components(separatedBy: .newlines)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return nil }

        var name = ""
        var description = ""
        var disableSlash = false
        var collectingMultilineDescription = false

        for idx in 1..<lines.count {
            let rawLine = lines[idx]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" { break }

            if collectingMultilineDescription {
                if rawLine.hasPrefix("  ") || rawLine.hasPrefix("\t") || trimmed.isEmpty {
                    if !trimmed.isEmpty {
                        description += (description.isEmpty ? "" : " ") + trimmed
                    }
                    continue
                } else {
                    collectingMultilineDescription = false
                }
            }

            if let colonIdx = trimmed.firstIndex(of: ":") {
                let key = trimmed[..<colonIdx].trimmingCharacters(in: .whitespaces).lowercased()
                let value = trimmed[trimmed.index(after: colonIdx)...]
                    .trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))

                switch key {
                case "name":
                    name = value
                case "description":
                    if value == ">-" || value == ">" || value == "|-" || value == "|" || value.isEmpty {
                        collectingMultilineDescription = true
                    } else {
                        description = value
                    }
                case "disable-slash-command":
                    disableSlash = (value.lowercased() == "true")
                default:
                    break
                }
            }
        }

        if disableSlash { return nil }
        if name.isEmpty {
            name = url.deletingLastPathComponent().lastPathComponent
        }
        return ParsedSkill(name: name, description: description)
    }
}
