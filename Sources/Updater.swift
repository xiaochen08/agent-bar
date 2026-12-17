import AppKit
import Foundation

// MARK: - GitHub Release Models

struct GitHubAsset: Codable {
    let name: String
    let browserDownloadURL: String
    let size: Int

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
        case size
    }
}

struct GitHubRelease: Codable {
    let tagName: String
    let name: String?
    let body: String?
    let htmlURL: String
    let prerelease: Bool?
    let draft: Bool?
    let assets: [GitHubAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlURL = "html_url"
        case prerelease
        case draft
        case assets
    }

    var preferredZipAsset: GitHubAsset? {
        assets.first(where: { $0.name.lowercased().hasSuffix(".zip") && $0.name.lowercased().contains("agy") })
            ?? assets.first(where: { $0.name.lowercased().hasSuffix(".zip") })
    }

    var bodySummary: String {
        let trimmed = (body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "包含体验优化与问题修复。" }
        if trimmed.count > 420 {
            return String(trimmed.prefix(420)) + "…"
        }
        return trimmed
    }
}

// MARK: - GitHub Releases Auto-Updater

@MainActor
final class GitHubUpdater: ObservableObject {
    @Published private(set) var isChecking: Bool = false
    @Published private(set) var isDownloading: Bool = false
    @Published private(set) var availableRelease: GitHubRelease? = nil
    @Published private(set) var lastCheckedDate: Date? = nil

    let repo: String
    let currentVersion: String

    private var periodicTimer: Timer?
    private weak var store: CommandStore?

    init(store: CommandStore) {
        self.store = store
        let info = Bundle.main.infoDictionary
        self.repo = (info?["GitHubRepo"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? "xiaochen08/agy-command-bar"
        self.currentVersion = (info?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
    }

    deinit {
        periodicTimer?.invalidate()
    }

    var repoWebURL: URL {
        URL(string: "https://github.com/\(repo)")!
    }

    /// Starts an automatic background check shortly after launch and every 12 hours thereafter.
    func startAutomaticChecks() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            self?.checkForUpdates(interactive: false)
        }
        periodicTimer?.invalidate()
        periodicTimer = Timer.scheduledTimer(withTimeInterval: 12 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkForUpdates(interactive: false)
            }
        }
    }

    func checkForUpdates(interactive: Bool) {
        guard !isChecking, !isDownloading else { return }
        isChecking = true

        if interactive {
            store?.showToast("正在检查 GitHub 更新…")
        }

        Task {
            defer { self.isChecking = false }
            do {
                let release = try await self.fetchLatestRelease()
                self.lastCheckedDate = Date()

                guard let release else {
                    if interactive {
                        self.showInfoAlert(title: "暂无可下载的 Release", message: "当前版本：v\(self.currentVersion)\n仓库 \(self.repo) 尚未发布正式 Release。")
                    }
                    return
                }

                if release.draft == true || release.prerelease == true {
                    if interactive {
                        self.showInfoAlert(title: "已是最新版本", message: "当前版本 v\(self.currentVersion) 已经是最新正式版。")
                    }
                    return
                }

                if Self.compareSemVer(release.tagName, currentVersion) > 0 {
                    self.availableRelease = release
                    if interactive {
                        self.promptAndInstallUpdate(release)
                    } else {
                        self.store?.showToast("发现新版本 \(release.tagName)，点菜单栏 ⌘ 即可更新", duration: 4.5)
                    }
                } else {
                    self.availableRelease = nil
                    if interactive {
                        self.showInfoAlert(title: "已是最新版本", message: "当前版本 v\(self.currentVersion) 已经是最新正式版。")
                    }
                }
            } catch {
                if interactive {
                    self.showErrorAlert("检查更新失败：\(error.localizedDescription)")
                }
            }
        }
    }

    /// Tier 1: GitHub Releases API (rich release notes).
    /// Tier 2: Zero-rate-limit web redirect fallback (`github.com/<repo>/releases/latest` -> `/releases/tag/<tag>`),
    /// ensuring updates always work even behind shared VPN/proxy IPs where api.github.com returns HTTP 403.
    private func fetchLatestRelease() async throws -> GitHubRelease? {
        if let apiURL = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") {
            var request = URLRequest(url: apiURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("AGYCommandBar/\(currentVersion)", forHTTPHeaderField: "User-Agent")

            if let (data, response) = try? await URLSession.shared.data(for: request),
               let http = response as? HTTPURLResponse {
                if http.statusCode == 404 {
                    return nil
                }
                if (200...299).contains(http.statusCode),
                   let release = try? JSONDecoder().decode(GitHubRelease.self, from: data) {
                    return release
                }
            }
        }

        // Fallback: follow github.com/<repo>/releases/latest redirect (no API rate limit)
        return try await fetchLatestReleaseViaWebRedirect()
    }

    private func fetchLatestReleaseViaWebRedirect() async throws -> GitHubRelease? {
        guard let latestURL = URL(string: "https://github.com/\(repo)/releases/latest") else {
            return nil
        }
        var request = URLRequest(url: latestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "HEAD"
        request.setValue("AGYCommandBar/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200...399).contains(http.statusCode),
              let finalURL = http.url else {
            throw NSError(domain: "GitHubUpdater", code: 10, userInfo: [NSLocalizedDescriptionKey: "无法访问 GitHub Releases 页面"])
        }

        let path = finalURL.path
        guard let range = path.range(of: "/releases/tag/") else {
            return nil
        }
        let tag = String(path[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !tag.isEmpty else { return nil }

        let zipDownloadURL = "https://github.com/\(repo)/releases/download/\(tag)/AGYCommandBar-macOS.zip"
        return GitHubRelease(
            tagName: tag,
            name: "AGY Command Bar \(tag)",
            body: "检测到 GitHub 新版本 \(tag)（点击「立即下载并更新」自动拉取最新安装包并重启生效）。",
            htmlURL: finalURL.absoluteString,
            prerelease: false,
            draft: false,
            assets: [
                GitHubAsset(
                    name: "AGYCommandBar-macOS.zip",
                    browserDownloadURL: zipDownloadURL,
                    size: 0
                )
            ]
        )
    }

    func promptAndInstallUpdate(_ release: GitHubRelease) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "发现新版本 \(release.tagName)"
        alert.informativeText = """
        当前版本：v\(currentVersion)
        最新版本：\(release.tagName)

        更新说明：
        \(release.bodySummary)
        """
        alert.addButton(withTitle: "立即下载并更新")
        alert.addButton(withTitle: "打开 Release 页面")
        alert.addButton(withTitle: "稍后")

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            downloadAndInstall(release)
        case .alertSecondButtonReturn:
            if let url = URL(string: release.htmlURL) {
                NSWorkspace.shared.open(url)
            }
        default:
            break
        }
    }

    func downloadAndInstall(_ release: GitHubRelease) {
        guard !isDownloading else { return }
        guard let asset = release.preferredZipAsset, let downloadURL = URL(string: asset.browserDownloadURL) else {
            showErrorAlert("该 Release 中未找到可自动安装的 .zip 应用包，将为你打开 Release 页面手动下载。")
            if let url = URL(string: release.htmlURL) {
                NSWorkspace.shared.open(url)
            }
            return
        }

        // Determine target install path: replace current .app unless running from read-only DMG/volume
        let currentAppURL = Bundle.main.bundleURL
        let targetAppURL: URL
        if currentAppURL.path.hasPrefix("/Volumes/") || !FileManager.default.isWritableFile(atPath: currentAppURL.deletingLastPathComponent().path) {
            targetAppURL = URL(fileURLWithPath: "/Applications/AGYCommandBar.app")
        } else {
            targetAppURL = currentAppURL
        }

        isDownloading = true
        store?.showToast("正在下载 \(release.tagName)…", duration: 60)

        Task {
            do {
                let tmpRoot = FileManager.default.temporaryDirectory
                    .appendingPathComponent("agy-command-bar-update-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)

                let (tempDownloadedURL, response) = try await URLSession.shared.download(from: downloadURL)
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    throw NSError(domain: "GitHubUpdater", code: 1, userInfo: [NSLocalizedDescriptionKey: "下载安装包失败"])
                }

                let zipURL = tmpRoot.appendingPathComponent(asset.name)
                try FileManager.default.moveItem(at: tempDownloadedURL, to: zipURL)

                self.store?.showToast("正在解压并准备重启更新…", duration: 30)

                let extractDir = tmpRoot.appendingPathComponent("extracted", isDirectory: true)
                try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

                try await Self.extractZip(zipURL: zipURL, to: extractDir)

                guard let newAppURL = Self.findAppBundle(in: extractDir) else {
                    throw NSError(domain: "GitHubUpdater", code: 2, userInfo: [NSLocalizedDescriptionKey: "压缩包中未找到 AGYCommandBar.app"])
                }

                // Verify executable exists inside extracted .app
                let execPath = newAppURL.appendingPathComponent("Contents/MacOS/AGYCommandBar").path
                guard FileManager.default.isExecutableFile(atPath: execPath) else {
                    throw NSError(domain: "GitHubUpdater", code: 3, userInfo: [NSLocalizedDescriptionKey: "新版本应用包不完整"])
                }

                try Self.launchSelfReplaceScript(
                    currentPID: ProcessInfo.processInfo.processIdentifier,
                    newAppURL: newAppURL,
                    targetAppURL: targetAppURL,
                    tmpRoot: tmpRoot
                )

                NSApp.terminate(nil)
            } catch {
                self.isDownloading = false
                self.store?.showToast("自动更新失败", isWarning: true, duration: 2.5)
                self.showErrorAlert("自动更新失败：\(error.localizedDescription)\n\n你也可以点击菜单栏打开 GitHub 手动下载最新版本。")
            }
        }
    }

    // MARK: - Helpers

    private nonisolated static func extractZip(zipURL: URL, to destination: URL) async throws {
        try await withCheckedThrowingContinuation { continuation in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            proc.arguments = ["-xk", zipURL.path, destination.path]
            proc.terminationHandler = { p in
                if p.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: NSError(
                        domain: "GitHubUpdater",
                        code: Int(p.terminationStatus),
                        userInfo: [NSLocalizedDescriptionKey: "解压安装包失败 (exit \(p.terminationStatus))"]
                    ))
                }
            }
            do {
                try proc.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    private nonisolated static func findAppBundle(in directory: URL) -> URL? {
        let fm = FileManager.default
        if let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for case let fileURL as URL in enumerator {
                if fileURL.pathExtension.lowercased() == "app" {
                    return fileURL
                }
            }
        }
        return nil
    }

    private nonisolated static func launchSelfReplaceScript(
        currentPID: Int32,
        newAppURL: URL,
        targetAppURL: URL,
        tmpRoot: URL
    ) throws {
        let scriptURL = tmpRoot.appendingPathComponent("apply_update.sh")
        let script = """
        #!/bin/sh
        PID="$1"
        NEW_APP="$2"
        TARGET_APP="$3"
        TMP_ROOT="$4"

        i=0
        while [ "$i" -lt 50 ]; do
          if ! kill -0 "$PID" 2>/dev/null; then
            break
          fi
          sleep 0.2
          i=$((i + 1))
        done

        BACKUP="${TARGET_APP}.backup"
        rm -rf "$BACKUP"
        if [ -d "$TARGET_APP" ]; then
          mv "$TARGET_APP" "$BACKUP" || exit 1
        fi

        if mv "$NEW_APP" "$TARGET_APP"; then
          rm -rf "$BACKUP"
          /usr/bin/xattr -dr com.apple.quarantine "$TARGET_APP" 2>/dev/null || true
          # If ad-hoc signed, clear stale CDHash TCC cache so System Settings won't show a broken 'ON' toggle
          if /usr/bin/codesign -dv "$TARGET_APP" 2>&1 | grep -q "Signature=adhoc"; then
            /usr/bin/tccutil reset Accessibility com.local.agy-command-bar 2>/dev/null || true
          fi
          /usr/bin/open -n "$TARGET_APP"
        else
          if [ -d "$BACKUP" ]; then
            mv "$BACKUP" "$TARGET_APP"
          fi
        fi

        rm -rf "$TMP_ROOT"
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [scriptURL.path, "\(currentPID)", newAppURL.path, targetAppURL.path, tmpRoot.path]
        try proc.run()
    }

    static func compareSemVer(_ lhs: String, _ rhs: String) -> Int {
        func parse(_ s: String) -> [Int] {
            let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
                .split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
            return clean.split(separator: ".").map { Int($0) ?? 0 }
        }
        let a = parse(lhs)
        let b = parse(rhs)
        let count = max(a.count, b.count)
        for i in 0..<count {
            let va = i < a.count ? a[i] : 0
            let vb = i < b.count ? b[i] : 0
            if va != vb { return va > vb ? 1 : -1 }
        }
        return 0
    }

    private func showInfoAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好的")
        alert.runModal()
    }

    private func showErrorAlert(_ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "更新提示"
        alert.informativeText = message
        alert.addButton(withTitle: "好的")
        alert.runModal()
    }
}
