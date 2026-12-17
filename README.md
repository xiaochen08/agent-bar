# AgentBar

一款采用 **Apple 扁平极简风格** 打造的 macOS 原生**全能 AI 智能体悬浮快捷角标**（Swift + AppKit/SwiftUI），通吃 **Google Antigravity、Codex、Claude / Claude Code、Cursor、ChatGPT、OpenCode、MiniMax Code、DeepSeek、Gemini、豆包、VS Code、终端（Terminal / iTerm2 / Warp / Ghostty）以及任意浏览器网页端 AI 对话**。

## 特性亮点

- **全能跨智能体通用 + 按应用自动记忆位置**：
  - 默认支持**所有窗口全局常驻**（也可在菜单栏一键切换为「仅在 AI 智能体 / 开发应用前台显示」，并支持自由增删应用白名单）。
  - **独立窗口位置记忆**：在 Antigravity、Codex、Claude、Cursor、终端里各自拖动角标到顺手位置，切换应用时自动丝滑贴合到对应窗口的输入框上方。
  - **自动适配命令方案**：根据当前前台应用自动匹配对应常用 `/` 斜杠命令（Antigravity / Codex / Claude / 通用），也可以手动固定或自定义。
- **自动扫描本机所有主流智能体 Skills 与命令**：
  - 统一发现 `~/.gemini`、`~/.agents/skills`、`~/.codex/skills`、`~/.claude/skills & commands`、`~/.cursor/skills & commands`、`~/.config/opencode/skills & commands` 下的全部本地 Skills，并带来源标签（`Codex`、`Claude`、`Antigravity`、`Cursor`、`通用`）。
- **Apple 扁平极简角标 + 精准方向意图悬停**：
  - 平时收起为极简小角标，外围 100% 透明点击穿透；仅把鼠标放到左侧星芒小图标上时才带小弹性向右丝滑展开（带双向开合绘制动效），60Hz 方向意图识别：向右扫过点指令保持展开，离开框外即刻收回。
  - 点击右侧常驻按钮不误展开。
- **角标外常驻基础项（可自由替换）**：
  - 默认常驻 **「复制」「粘贴」「豆包语音」**：
    - **复制**：单击全选并复制当前输入框全部内容（右键支持仅复制选中 / 剪切 / 清空）。
    - **粘贴**：**单击粘贴、双击粘贴并直接发送**；**右键弹出最近 8 条剪贴板历史**（支持一键填入或直接发送，且内部注入命令不会污染历史）。
    - **豆包语音（流光波形 → 悬停变蓝发送闭环）**：单击自动拉起豆包服务 → 强制聚焦对话框 → 启动语音输入，按钮立即化身为**流光渐变实时音频波形胶囊**；说完话把鼠标移回波形上，丝滑变为**苹果蓝「发送」按钮**，再点一下自动收尾并直接发送（右键支持仅取消录音态或强制重启豆包服务）。
  - 右键任意常驻按钮可随时替换或增删（最多 4 项）。
- **Vibe Coding 短语模板 + `{{clipboard}}` 变量**：
  - 内置 8 个高频 Vibe 短语（`排查报错`、`审查代码`、`解释代码`、`只分析不改`、`按方案执行`、`跑测试验证`、`总结改动`、`精简重构`），其中含 `{{clipboard}}` 的模板会自动将当前剪贴板里的报错堆栈/代码片段套入 Prompt，单击填入、双击直接发送，且自动还原原剪贴板；自定义命令也支持一键插入 `{{clipboard}}`。
- **语音 / 输入前自动强制聚焦对话框（三层精准定位）**：
  - 点击豆包语音、`/` 命令、粘贴或复制前，自动检查当前焦点是否在输入框内；若不在，通过 `AXEnhancedUserInterface` + 无障碍树评分精准定位底部主对话输入框并强制聚焦（必要时自动微点击并瞬间还原鼠标指针位置），确保语音和命令 100% 落入对话框。
- **单击输入 · 双击发送**：
  - 除「豆包语音」与「复制」外，所有 `/` 命令与「粘贴」按钮均支持 **单击仅填入输入框、双击直接发送**，内置 220ms 防重连击识别，中文输入法无乱码且自动还原原剪贴板。
- **GitHub Releases 自动更新 + 原生开机自启**：
  - 内置双通道防限流自动更新器，自动检查拉取最新 Release 一键原子替换并重启。

## 安装使用

1. 前往 [Releases](https://github.com/xiaochen08/agent-bar/releases/latest) 下载 `AgentBar-macOS.dmg` 或 `AgentBar-macOS.zip`。
2. 将 `AgentBar.app` 拖入 `/Applications` 并打开。
3. 首次使用点击角标左侧橙色 **`!`** 按钮，在 **系统设置 → 隐私与安全性 → 辅助功能** 中勾选 `AgentBar`。

## 从源码构建

需要 macOS 13.0+ 与 Xcode Command Line Tools：

```bash
chmod +x build.sh

# 编译 Universal (arm64 + x86_64) 并打包 ZIP + DMG
VERSION=2.0.0 ./build.sh --universal --release

# 编译并安装到 /Applications/AgentBar.app
./build.sh --install
```

## 发布新版本

```bash
git tag v2.0.1
git push origin v2.0.1
```

## 配置文件

自动保存于 `~/.config/agent-bar/config.json`（首次启动会自动迁移旧版 `agy-command-bar` 配置）。
