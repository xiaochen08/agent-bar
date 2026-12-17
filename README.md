# AGY Command Bar

一款采用 **Apple 扁平极简风格** 打造的 macOS 原生悬浮快捷角标（Swift + AppKit/SwiftUI），专为 **Google Antigravity** 桌面端设计。

## 特性亮点

- **Gemini 四芒星极简角标**：平时收起停靠在 Antigravity 输入框左上方，几乎零遮挡；角标外围透明画布 100% 鼠标点击穿透。
- **方向意图精准悬停弹开（带开合绘制动效）**：
  - 鼠标移上角标，Gemini 四芒星旋转绽放、渐变描边光环绘制成型，指令条从左向右带苹果小弹性丝滑展开。
  - **60Hz 方向意图识别**：向右横扫点击指令时保持展开；向左上/下/右端滑出框外约 `25ms` 即刻平滑收回。
- **角标外常驻基础项（可自由替换）**：
  - 收起态默认常驻「复制」「粘贴」「豆包语音」（一键复制当前输入框全部内容 / 粘贴剪贴板到输入框 / 一键触发双击右 `⌥` 拉起豆包语音输入），右键可随时替换为剪切、清空、模式切换或任意常用 `/` 命令（最多 4 项）。
- **全部 `/` 命令与本地 Skills 自动发现**：
  - 自动扫描内置命令与本机所有 Skills（`~/.gemini/config/skills`、`~/.agents/skills`、`~/.gemini/config/plugins/*/skills` 等）。
  - 悬停任意指令零延迟弹出中文用途提示；支持「仅填入 / 直接发送」一键切换；中文输入法下注入无乱码且自动还原原剪贴板。
- **内置 GitHub Releases 自动更新**：
  - 启动后与每 12 小时自动检查 GitHub 最新 Release，也可从菜单栏 `⌘` → **检查 GitHub 更新…** 一键下载、原子替换应用包并自动重启。
- **原生开机自启**：菜单栏 `⌘` → **开机自动启动** 一键开启（需将应用安装在 `/Applications`）。

## 安装使用

1. 前往 [Releases](https://github.com/xiaochen08/agy-command-bar/releases/latest) 下载 `AGYCommandBar-macOS.dmg` 或 `AGYCommandBar-macOS.zip`。
2. 将 `AGYCommandBar.app` 拖入 `/Applications` 并打开。
3. 首次打开点击角标上的橙色 **`!`** 按钮（或菜单栏 `⌘` → **授予辅助功能权限…**），在 **系统设置 → 隐私与安全性 → 辅助功能** 中勾选 `AGY Command Bar`。
   - 若更新后已勾选仍提示未授权，点菜单栏 `⌘` → **清理旧权限缓存并重启授权…**，再重新勾选一次即可。

## 从源码构建

需要 macOS 13.0+ 与 Xcode Command Line Tools：

```bash
chmod +x build.sh

# 仅编译当前架构
./build.sh

# 编译 Universal (arm64 + x86_64) 并打包 ZIP + DMG
VERSION=1.0.0 ./build.sh --universal --release

# 编译并直接安装到 /Applications
./build.sh --install
```

## 发布新版本（触发自动更新）

仓库已内置 GitHub Actions（`.github/workflows/release.yml`），推送新版本 Tag 即可自动构建并发布 Release，已安装用户的客户端将自动收到更新提示并一键更新：

```bash
git tag v1.0.1
git push origin v1.0.1
```

## 配置文件位置

置顶命令、自定义命令、角标常驻项与窗口偏移自动保存于：
`~/.config/agy-command-bar/config.json`
