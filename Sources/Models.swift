import AppKit
import Foundation
import SwiftUI

enum CommandCategory: String, Codable, CaseIterable, Identifiable {
    case builtin = "内置"
    case snippet = "短语"
    case skill = "Skills"
    case custom = "自定义"

    var id: String { rawValue }
}

struct ClipboardHistoryItem: Identifiable, Equatable {
    let id: UUID
    let text: String
    let capturedAt: Date

    var menuTitle: String {
        let lines = text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let singleLine = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = singleLine.count > 40 ? String(singleLine.prefix(40)) + "…" : singleLine
        if lines.count > 1 {
            return "\(preview)（\(lines.count)行 · \(text.count)字）"
        }
        return "\(preview)（\(text.count)字）"
    }
}

enum AgentProfile: String, Codable, CaseIterable, Identifiable {
    case auto = "auto"
    case antigravity = "antigravity"
    case codex = "codex"
    case claude = "claude"
    case universal = "universal"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "自动识别当前应用"
        case .antigravity: return "Antigravity"
        case .codex: return "Codex"
        case .claude: return "Claude"
        case .universal: return "通用全能"
        }
    }
}

enum VisibilityMode: String, Codable, CaseIterable {
    case alwaysOn = "alwaysOn"         // Available in every app & browser (default)
    case aiAndDevApps = "aiAndDevApps" // Only in recognized AI agents, terminals, IDEs & whitelisted apps
}

struct CommandItem: Identifiable, Codable, Equatable {
    let id: String
    var command: String          // e.g. "/plan" or custom text
    var label: String            // Short label shown on pill, e.g. "/plan"
    var summary: String          // Description shown in tooltip & picker
    var category: CommandCategory
    var sourceTag: String? = nil // e.g. "Antigravity", "Codex", "Claude", "Cursor", "通用"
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

/// Items permanently visible outside the collapsed corner badge.
enum RestingSlot: Codable, Equatable, Identifiable, Hashable {
    case copyAll
    case paste
    case doubaoVoice
    case cutAll
    case clearInput
    case modeToggle
    case command(String)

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
        .copyAll, .paste, .doubaoVoice, .cutAll, .clearInput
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
    case left = "left"
    case right = "right"
}

struct SavedOffset: Codable, Equatable {
    var x: Double
    var y: Double

    var cgPoint: CGPoint { CGPoint(x: x, y: y) }
    init(_ pt: CGPoint) {
        self.x = Double(pt.x)
        self.y = Double(pt.y)
    }
}

struct PersistedConfig: Codable {
    var pinnedIds: [String]?
    var restingSlots: [RestingSlot]?
    var customCommands: [CommandItem]?
    var autoSend: Bool?
    var visibilityMode: VisibilityMode?
    var followActiveWindow: Bool?
    var autoFocusChatInput: Bool?
    var expandDirection: ExpandDirection?
    var preferredProfile: AgentProfile?
    var whitelistedBundleIds: [String]?
    var offsetsByApp: [String: SavedOffset]?
    var defaultOffsetX: Double?
    var defaultOffsetY: Double?
    // Legacy migration fields from agy-command-bar
    var offsetX: Double?
    var offsetY: Double?
}

@MainActor
final class CommandStore: ObservableObject {
    @Published var allCommands: [CommandItem] = []
    @Published var customPinnedIds: [String]? = nil {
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
    @Published var visibilityMode: VisibilityMode = .alwaysOn {
        didSet { saveConfig() }
    }
    @Published var followActiveWindow: Bool = true {
        didSet { saveConfig() }
    }
    @Published var autoFocusChatInput: Bool = true {
        didSet { saveConfig() }
    }
    @Published var expandDirection: ExpandDirection = .right {
        didSet { saveConfig() }
    }
    @Published var preferredProfile: AgentProfile = .auto {
        didSet { saveConfig() }
    }
    @Published var whitelistedBundleIds: [String] = [] {
        didSet { saveConfig() }
    }
    @Published var offsetsByApp: [String: SavedOffset] = [:] {
        didSet { saveConfig() }
    }
    @Published var defaultBadgeOffset: CGPoint = CGPoint(x: 276, y: 158) {
        didSet { saveConfig() }
    }

    // Live active target app context
    @Published var activeAppName: String = "通用窗口"
    @Published var activeAppBundleId: String = "default"
    @Published var detectedProfile: AgentProfile = .universal

    @Published var toastMessage: String? = nil
    @Published var toastIsWarning: Bool = false
    @Published var hasAccessibilityPermission: Bool = false
    @Published var isVoiceRecording: Bool = false
    @Published var clipboardPreview: String = ""
    @Published var clipboardHistory: [ClipboardHistoryItem] = []

    /// Set true temporarily by KeyInjector while performing internal snapshot/paste/restore
    /// so injected slash commands don't pollute the user's clipboard history.
    var isInternalClipboardOperation: Bool = false

    private var lastObservedPasteboardCount: Int = NSPasteboard.general.changeCount
    private var clipboardMonitorTimer: Timer?
    private var discoveredSkills: [CommandItem] = []
    private var toastClearWorkItem: DispatchWorkItem?
    private var isLoadingConfig = false

    static let maxRestingSlots = 4
    static let maxClipboardHistory = 8
    static let defaultRestingSlots: [RestingSlot] = [.copyAll, .paste, .doubaoVoice]

    // Built-in high-frequency Vibe Coding prompt templates (supports {{clipboard}} variable!)
    static let builtInSnippets: [CommandItem] = [
        CommandItem(
            id: "snippet:debug-error",
            command: "帮我分析下面这个报错的根本原因，并给出最小改动的修复方案：\n\n{{clipboard}}",
            label: "排查报错",
            summary: "自动嵌入剪贴板报错堆栈，分析根因并给出最小修复方案",
            category: .snippet,
            sourceTag: "含剪贴板"
        ),
        CommandItem(
            id: "snippet:review-code",
            command: "帮我审查下面这段代码，指出潜在 Bug、边界情况和可以简化的地方：\n\n{{clipboard}}",
            label: "审查代码",
            summary: "自动嵌入剪贴板代码片段，检查 Bug 与边界问题",
            category: .snippet,
            sourceTag: "含剪贴板"
        ),
        CommandItem(
            id: "snippet:explain-code",
            command: "用简洁通俗的中文解释下面这段代码的作用和核心执行流程：\n\n{{clipboard}}",
            label: "解释代码",
            summary: "自动嵌入剪贴板代码并快速梳理逻辑",
            category: .snippet,
            sourceTag: "含剪贴板"
        ),
        CommandItem(
            id: "snippet:analyze-only",
            command: "先不要修改代码，只帮我分析原因和可行方案，等我确认后再动手。",
            label: "只分析不改",
            summary: "防止 AI 盲改代码，先对齐根因与方案",
            category: .snippet,
            sourceTag: "Vibe"
        ),
        CommandItem(
            id: "snippet:go-ahead",
            command: "可以，按这个方案直接开始实现，改完后顺手构建测试验证一下。",
            label: "按方案执行",
            summary: "一键确认方案并要求改完自动验证",
            category: .snippet,
            sourceTag: "Vibe"
        ),
        CommandItem(
            id: "snippet:run-verify",
            command: "帮我运行构建和相关测试，确认刚才的改动没有引入报错或回归问题。",
            label: "跑测试验证",
            summary: "让智能体主动构建并跑验证检查",
            category: .snippet,
            sourceTag: "Vibe"
        ),
        CommandItem(
            id: "snippet:summarize-diff",
            command: "用简洁的中文总结刚才修改了哪些文件、核心改动点是什么，以及有没有遗漏。",
            label: "总结改动",
            summary: "快速复盘本轮改动与遗漏项",
            category: .snippet,
            sourceTag: "Vibe"
        ),
        CommandItem(
            id: "snippet:simplify",
            command: "帮我精简一下刚才的实现，去掉过度设计和冗余代码，保持逻辑干净易维护。",
            label: "精简重构",
            summary: "收敛复杂度，保持代码干净极简",
            category: .snippet,
            sourceTag: "Vibe"
        )
    ]

    // Built-in slash commands across Antigravity, Codex, Claude, Cursor, OpenCode, etc.
    static let builtInCommands: [CommandItem] = [
        // Shared cross-agent high-frequency commands
        CommandItem(id: "builtin:/plan", command: "/plan", label: "/plan", summary: "先制定分步计划再执行复杂任务（通用）", category: .builtin, sourceTag: "通用"),
        CommandItem(id: "builtin:/compact", command: "/compact", label: "/compact", summary: "压缩并总结当前对话上下文，释放窗口（通用）", category: .builtin, sourceTag: "通用"),
        CommandItem(id: "builtin:/clear", command: "/clear", label: "/clear", summary: "清空当前会话上下文重新开始（Codex / Claude）", category: .builtin, sourceTag: "通用"),
        CommandItem(id: "builtin:/review", command: "/review", label: "/review", summary: "审查当前代码改动与潜在问题（Codex / Claude）", category: .builtin, sourceTag: "通用"),
        CommandItem(id: "builtin:/model", command: "/model", label: "/model", summary: "切换当前使用的 AI 模型（Codex / Claude）", category: .builtin, sourceTag: "通用"),
        CommandItem(id: "builtin:/status", command: "/status", label: "/status", summary: "查看当前会话状态、上下文与用量（Codex / Claude）", category: .builtin, sourceTag: "通用"),
        CommandItem(id: "builtin:/diff", command: "/diff", label: "/diff", summary: "查看当前工作区代码差异（Codex）", category: .builtin, sourceTag: "Codex"),
        CommandItem(id: "builtin:/mcp", command: "/mcp", label: "/mcp", summary: "查看与管理已连接的 MCP 服务（Codex / Claude）", category: .builtin, sourceTag: "通用"),
        CommandItem(id: "builtin:/init", command: "/init", label: "/init", summary: "为当前项目初始化 AGENTS.md / CLAUDE.md 指令文件", category: .builtin, sourceTag: "通用"),
        CommandItem(id: "builtin:/new", command: "/new", label: "/new", summary: "开启全新对话会话（Codex）", category: .builtin, sourceTag: "Codex"),
        CommandItem(id: "builtin:/permissions", command: "/permissions", label: "/permissions", summary: "查看或调整工具执行与审批权限（Codex / Claude）", category: .builtin, sourceTag: "通用"),
        CommandItem(id: "builtin:/memory", command: "/memory", label: "/memory", summary: "查看或编辑项目与全局记忆文件（Claude）", category: .builtin, sourceTag: "Claude"),
        CommandItem(id: "builtin:/cost", command: "/cost", label: "/cost", summary: "查看当前会话 Token 消耗与费用统计（Claude）", category: .builtin, sourceTag: "Claude"),
        CommandItem(id: "builtin:/resume", command: "/resume", label: "/resume", summary: "恢复历史对话会话（Claude / Codex）", category: .builtin, sourceTag: "通用"),
        CommandItem(id: "builtin:/fork", command: "/fork", label: "/fork", summary: "从当前节点分叉出一条新对话（Codex）", category: .builtin, sourceTag: "Codex"),

        // Antigravity-specific built-in commands
        CommandItem(id: "builtin:/boost", command: "/boost", label: "/boost", summary: "深度思考、多视角规划与严格验证（Antigravity）", category: .builtin, sourceTag: "Antigravity"),
        CommandItem(id: "builtin:/goal", command: "/goal", label: "/goal", summary: "长时间自主推进，直到目标彻底完成（Antigravity）", category: .builtin, sourceTag: "Antigravity"),
        CommandItem(id: "builtin:/grill-me", command: "/grill-me", label: "/grill-me", summary: "交互式追问访谈对齐需求与方案（Antigravity）", category: .builtin, sourceTag: "Antigravity"),
        CommandItem(id: "builtin:/teamwork", command: "/teamwork", label: "/teamwork", summary: "多 Agent 团队协作完成复杂项目（Antigravity）", category: .builtin, sourceTag: "Antigravity"),
        CommandItem(id: "builtin:/browser", command: "/browser", label: "/browser", summary: "操控内置浏览器完成网页任务（Antigravity）", category: .builtin, sourceTag: "Antigravity"),
        CommandItem(id: "builtin:/schedule", command: "/schedule", label: "/schedule", summary: "创建定时循环任务或延迟提醒（Antigravity）", category: .builtin, sourceTag: "Antigravity"),
        CommandItem(id: "builtin:/learn", command: "/learn", label: "/learn", summary: "将本次经验沉淀为持久化规则（Antigravity）", category: .builtin, sourceTag: "Antigravity"),
        CommandItem(id: "builtin:/plugin", command: "/plugin", label: "/plugin", summary: "管理、创建或启停插件（Antigravity）", category: .builtin, sourceTag: "Antigravity"),
        CommandItem(id: "builtin:/swarm", command: "/swarm", label: "/swarm", summary: "启动多 Agent 蜂群协同看板（Antigravity）", category: .builtin, sourceTag: "Antigravity")
    ]

    static func defaultPinnedIds(for profile: AgentProfile) -> [String] {
        switch profile {
        case .antigravity:
            return [
                "builtin:/plan", "builtin:/compact", "builtin:/boost",
                "builtin:/goal", "builtin:/grill-me", "builtin:/browser", "builtin:/learn"
            ]
        case .codex:
            return [
                "builtin:/plan", "builtin:/review", "builtin:/compact",
                "builtin:/diff", "builtin:/model", "builtin:/status", "builtin:/new"
            ]
        case .claude:
            return [
                "builtin:/plan", "builtin:/compact", "builtin:/clear",
                "builtin:/review", "builtin:/model", "builtin:/memory", "builtin:/mcp"
            ]
        case .universal, .auto:
            return [
                "builtin:/plan", "builtin:/compact", "builtin:/review",
                "builtin:/clear", "builtin:/model", "builtin:/status", "builtin:/mcp"
            ]
        }
    }

    var effectiveProfile: AgentProfile {
        preferredProfile == .auto ? detectedProfile : preferredProfile
    }

    var activePinnedIds: [String] {
        if let custom = customPinnedIds, !custom.isEmpty {
            return custom
        }
        return Self.defaultPinnedIds(for: effectiveProfile)
    }

    var pinnedCommands: [CommandItem] {
        let lookup = Dictionary(uniqueKeysWithValues: allCommands.map { ($0.id, $0) })
        return activePinnedIds.compactMap { lookup[$0] }
    }

    private var configURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/agent-bar/config.json")
    }

    private var legacyConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/agy-command-bar/config.json")
    }

    init() {
        loadConfig()
        refreshSkills()
        refreshClipboardPreview()
        captureCurrentClipboardIntoHistory()
        startClipboardHistoryMonitor()
        hasAccessibilityPermission = KeyInjector.isAccessibilityTrusted()
    }

    deinit {
        clipboardMonitorTimer?.invalidate()
    }

    private func startClipboardHistoryMonitor() {
        clipboardMonitorTimer?.invalidate()
        clipboardMonitorTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollClipboardHistory()
            }
        }
    }

    private func pollClipboardHistory() {
        guard !isInternalClipboardOperation else { return }
        let currentCount = NSPasteboard.general.changeCount
        guard currentCount != lastObservedPasteboardCount else { return }
        lastObservedPasteboardCount = currentCount
        captureCurrentClipboardIntoHistory()
        refreshClipboardPreview()
    }

    func captureCurrentClipboardIntoHistory() {
        guard !isInternalClipboardOperation else { return }
        guard let raw = NSPasteboard.general.string(forType: .string) else { return }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, raw.count <= 200_000 else { return }

        if clipboardHistory.first?.text == raw {
            return
        }
        clipboardHistory.removeAll { $0.text == raw }
        clipboardHistory.insert(ClipboardHistoryItem(id: UUID(), text: raw, capturedAt: Date()), at: 0)
        if clipboardHistory.count > Self.maxClipboardHistory {
            clipboardHistory = Array(clipboardHistory.prefix(Self.maxClipboardHistory))
        }
    }

    func clearClipboardHistory() {
        clipboardHistory.removeAll()
        showToast("已清空剪贴板历史")
    }

    // MARK: - Per-App Position Memory

    func badgeOffset(for bundleId: String) -> CGPoint {
        if let saved = offsetsByApp[bundleId] {
            return saved.cgPoint
        }
        // Smart default position based on app layout
        if bundleId.lowercased().contains("antigravity") {
            return expandDirection == .right ? CGPoint(x: 276, y: 158) : CGPoint(x: -24, y: 158)
        }
        return expandDirection == .right ? CGPoint(x: 42, y: 130) : CGPoint(x: -24, y: 130)
    }

    func saveBadgeOffset(_ point: CGPoint, for bundleId: String) {
        offsetsByApp[bundleId] = SavedOffset(point)
    }

    func resetBadgeOffset(for bundleId: String) {
        offsetsByApp.removeValue(forKey: bundleId)
        showToast("已重置「\(activeAppName)」的角标位置")
    }

    // MARK: - Command & Pin Management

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
        activePinnedIds.contains(item.id)
    }

    func togglePin(_ item: CommandItem) {
        var list = activePinnedIds
        if let idx = list.firstIndex(of: item.id) {
            list.remove(at: idx)
            customPinnedIds = list
            showToast("已取消置顶 \(item.label)")
        } else {
            list.append(item.id)
            customPinnedIds = list
            showToast("已置顶 \(item.label)")
        }
    }

    func resetPinnedToAutoProfile() {
        customPinnedIds = nil
        showToast("已恢复按当前智能体自动匹配常用命令")
    }

    // MARK: - Resting Slots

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

    // MARK: - Whitelist Management

    func toggleWhitelist(bundleId: String, appName: String) {
        if let idx = whitelistedBundleIds.firstIndex(of: bundleId) {
            whitelistedBundleIds.remove(at: idx)
            showToast("已将「\(appName)」移出显示白名单")
        } else {
            whitelistedBundleIds.append(bundleId)
            showToast("已将「\(appName)」加入显示白名单")
        }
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
            sourceTag: "自定义",
            isCustom: true
        )
        customCommands.append(newItem)
        var list = activePinnedIds
        list.append(newItem.id)
        customPinnedIds = list
        showToast("已添加并置顶 \(cleanLabel)")
    }

    func removeCustomCommand(_ item: CommandItem) {
        customCommands.removeAll { $0.id == item.id }
        if var list = customPinnedIds {
            list.removeAll { $0 == item.id }
            customPinnedIds = list.isEmpty ? nil : list
        }
        restingSlots.removeAll { $0 == .command(item.id) }
        showToast("已删除 \(item.label)")
    }

    func refreshSkills() {
        discoveredSkills = UniversalSkillScanner.scanAllSkills()
        rebuildAllCommands()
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
        for snippet in Self.builtInSnippets {
            result.append(snippet)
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

        let targetData = (try? Data(contentsOf: configURL)) ?? (try? Data(contentsOf: legacyConfigURL))
        guard let data = targetData,
              let cfg = try? JSONDecoder().decode(PersistedConfig.self, from: data) else {
            customPinnedIds = nil
            restingSlots = Self.defaultRestingSlots
            customCommands = []
            autoSend = false
            visibilityMode = .alwaysOn
            followActiveWindow = true
            autoFocusChatInput = true
            expandDirection = .right
            preferredProfile = .auto
            whitelistedBundleIds = []
            offsetsByApp = [:]
            return
        }

        // Only keep customPinnedIds if it wasn't just the old Antigravity-only default list
        let legacyDefaults = Set([
            "builtin:/plan", "builtin:/compact", "builtin:/boost",
            "builtin:/goal", "builtin:/grill-me", "builtin:/browser", "builtin:/learn"
        ])
        if let savedPins = cfg.pinnedIds, !savedPins.isEmpty, Set(savedPins) != legacyDefaults {
            customPinnedIds = savedPins
        } else {
            customPinnedIds = nil
        }

        restingSlots = cfg.restingSlots ?? Self.defaultRestingSlots
        customCommands = cfg.customCommands ?? []
        autoSend = cfg.autoSend ?? false
        visibilityMode = cfg.visibilityMode ?? .alwaysOn
        followActiveWindow = cfg.followActiveWindow ?? true
        autoFocusChatInput = cfg.autoFocusChatInput ?? true
        expandDirection = cfg.expandDirection ?? .right
        preferredProfile = cfg.preferredProfile ?? .auto
        whitelistedBundleIds = cfg.whitelistedBundleIds ?? []
        offsetsByApp = cfg.offsetsByApp ?? [:]

        // Migrate legacy Antigravity offset cleanly
        if offsetsByApp.isEmpty, let ox = cfg.offsetX, let oy = cfg.offsetY {
            offsetsByApp["com.google.antigravity"] = SavedOffset(CGPoint(x: ox, y: oy))
        }
    }

    private func saveConfig() {
        guard !isLoadingConfig else { return }
        let cfg = PersistedConfig(
            pinnedIds: customPinnedIds,
            restingSlots: restingSlots,
            customCommands: customCommands,
            autoSend: autoSend,
            visibilityMode: visibilityMode,
            followActiveWindow: followActiveWindow,
            autoFocusChatInput: autoFocusChatInput,
            expandDirection: expandDirection,
            preferredProfile: preferredProfile,
            whitelistedBundleIds: whitelistedBundleIds,
            offsetsByApp: offsetsByApp,
            defaultOffsetX: Double(defaultBadgeOffset.x),
            defaultOffsetY: Double(defaultBadgeOffset.y),
            offsetX: nil,
            offsetY: nil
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

// MARK: - Universal Multi-Agent Skill & Command Scanner

enum UniversalSkillScanner {
    private struct SkillSource {
        let root: URL
        let tag: String
        let isFlatMarkdownCommands: Bool
    }

    static func scanAllSkills() -> [CommandItem] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        var sources: [SkillSource] = [
            // Shared / User custom skills
            SkillSource(root: home.appendingPathComponent(".agents/skills"), tag: "通用", isFlatMarkdownCommands: false),
            SkillSource(root: home.appendingPathComponent(".gemini/config/skills"), tag: "Antigravity", isFlatMarkdownCommands: false),
            // Codex skills
            SkillSource(root: home.appendingPathComponent(".codex/skills"), tag: "Codex", isFlatMarkdownCommands: false),
            // Claude Code skills & slash commands
            SkillSource(root: home.appendingPathComponent(".claude/skills"), tag: "Claude", isFlatMarkdownCommands: false),
            SkillSource(root: home.appendingPathComponent(".claude/commands"), tag: "Claude", isFlatMarkdownCommands: true),
            // Cursor skills & commands
            SkillSource(root: home.appendingPathComponent(".cursor/skills"), tag: "Cursor", isFlatMarkdownCommands: false),
            SkillSource(root: home.appendingPathComponent(".cursor/skills-cursor"), tag: "Cursor", isFlatMarkdownCommands: false),
            SkillSource(root: home.appendingPathComponent(".cursor/commands"), tag: "Cursor", isFlatMarkdownCommands: true),
            // OpenCode skills & commands
            SkillSource(root: home.appendingPathComponent(".config/opencode/skills"), tag: "OpenCode", isFlatMarkdownCommands: false),
            SkillSource(root: home.appendingPathComponent(".config/opencode/commands"), tag: "OpenCode", isFlatMarkdownCommands: true)
        ]

        // Antigravity plugin skills
        let agyPluginsDir = home.appendingPathComponent(".gemini/config/plugins")
        if let plugins = try? fm.contentsOfDirectory(at: agyPluginsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for plugin in plugins {
                sources.append(SkillSource(root: plugin.appendingPathComponent("skills"), tag: "Antigravity", isFlatMarkdownCommands: false))
            }
        }

        // Antigravity built-in skills (lowest priority)
        sources.append(SkillSource(root: home.appendingPathComponent(".gemini/antigravity/builtin/skills"), tag: "Antigravity", isFlatMarkdownCommands: false))

        var seenNames = Set<String>()
        var items: [CommandItem] = []

        for source in sources {
            let files = collectFiles(for: source)
            for fileURL in files {
                guard let parsed = parseSkillOrCommandFile(fileURL, isFlatCommand: source.isFlatMarkdownCommands) else { continue }
                let key = parsed.name.lowercased()
                guard !seenNames.contains(key) else { continue }
                seenNames.insert(key)

                let slash = "/" + parsed.name
                items.append(CommandItem(
                    id: "skill:\(slash)",
                    command: slash,
                    label: slash,
                    summary: parsed.description.isEmpty ? "\(source.tag) 本地 Skill 命令" : parsed.description,
                    category: .skill,
                    sourceTag: source.tag
                ))
            }
        }

        return items.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    private static func collectFiles(for source: SkillSource) -> [URL] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: source.root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return []
        }
        var results: [URL] = []
        for child in children {
            if source.isFlatMarkdownCommands {
                if child.pathExtension.lowercased() == "md" {
                    results.append(child)
                }
            } else {
                let skillMd = child.appendingPathComponent("SKILL.md")
                if fm.fileExists(atPath: skillMd.path) {
                    results.append(skillMd)
                }
            }
        }
        return results
    }

    private struct ParsedSkill {
        let name: String
        let description: String
    }

    private static func parseSkillOrCommandFile(_ url: URL, isFlatCommand: Bool) -> ParsedSkill? {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = content.components(separatedBy: .newlines)

        var name = ""
        var description = ""
        var disableSlash = false

        if lines.first?.trimmingCharacters(in: .whitespaces) == "---" {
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
        } else if !isFlatCommand {
            return nil
        }

        if disableSlash { return nil }
        if name.isEmpty {
            if isFlatCommand {
                name = url.deletingPathExtension().lastPathComponent
            } else {
                name = url.deletingLastPathComponent().lastPathComponent
            }
        }
        return ParsedSkill(name: name, description: description)
    }
}
