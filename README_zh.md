<div align="center">

# PaperTerm

**左栏原生极速看论文，右栏直接问终端 Agent**

[![License: AGPL-3.0-or-later](https://img.shields.io/badge/License-AGPL--3.0--or--later-blue.svg)](LICENSE)
[![Platform: macOS 14+](https://img.shields.io/badge/macOS-14%2B-black.svg?logo=apple)](https://github.com/l1jiahao/PaperTerm/releases)
[![Architecture: Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-informational.svg)](https://github.com/l1jiahao/PaperTerm/releases)
[![Swift 6](https://img.shields.io/badge/Swift-6.2-F05138.svg?logo=swift&logoColor=white)](Package.swift)

[English](README.md) | **简体中文**

</div>

---

PaperTerm 是一款使用 Swift 6、AppKit、**MuPDF** 与 **Ghostty Metal** 打造的 macOS 原生双栏科研阅读器：左侧是极致流畅的原生 PDF 阅读器，右侧是 GPU 加速的现代终端，实时将你正在阅读的页码、章节面包屑、划词文本和公式/图表截图桥接给终端 AI Agent（如 `pi`、Claude Code、Codex 或任意 CLI 工具）。

## 核心特性

- **原生 MuPDF 极速阅读器（左栏）：** 基于 MuPDF 1.28.7 的并发瓦片渲染，融合 macOS Tahoe Liquid Glass 统一 `52pt` 顶栏；支持丝滑连续滚动、智能/分键指针模式、目录大纲侧边栏、文内搜索、深色纸张护眼模式、拖拽打开 PDF 及 `paper://page/<n>` 深度链接。
- **Ghostty Metal 现代终端（右栏）：** 由 `libghostty` 驱动的 Metal 硬件加速终端，内置开源 **霞鹜文楷等宽（LXGW WenKai Mono）** 字体与 **浅色 / 深色双主题**（终端外观、`pi` TUI 与公式配色实时联动）、多标签页 `pi` 与 Shell 会话、同步输出，并通过 **Kitty Graphics Protocol (`U=1`)** 与内置离线 MathJax + MuPDF SVG 光栅化在终端内直接渲染 Retina 高清 LaTeX 公式。
- **开箱即用自包含分发包：** 发布版 `.dmg` 直接在 `PaperTerm.app` 内置独立便携 **Node.js 22 + `pi` CLI** 运行时与 **霞鹜文楷等宽** 字体，首次启动弹出 3 步初始化向导（默认配置 **DeepSeek**，亦支持 OpenAI / Anthropic / Gemini / OpenRouter 或沿用全局 `~/.pi`），无需额外安装 Homebrew、Node.js 或 Zotero。
- **实时阅读上下文与公式图表框选：** 原子写入 `PAPER_TERM_CONTEXT_FILE` JSON 快照，自动同步当前论文路径、页码、章节面包屑、目录预览、选中文本及上下文窗口；支持 `右键拖拽`、`⌥+拖拽`、`⌃+拖拽` 或 `⌘⇧S` 框选公式与图表，自动裁剪高清 PNG 并直接附加给多模态 Agent。
- **本地 SQLite FTS5 / 中文 Trigram 检索、目录与阅读记忆：** 在本机维护 `~/Library/Application Support/PaperTerm/library.sqlite`（SQLite3 WAL 模式），支持英文 `unicode61` FTS5 + 中文/数学符号 trigram 子串检索、层级目录树（无书签 PDF 自动启发式构建目录）、长书优先当前页流式索引，以及按论文持久化的术语表与阅读记忆。
- **可选 Zotero 无侵入同步：** 默认以只读快照方式读取 `~/Zotero/zotero.sqlite`（可在设置中自定义路径），支持 Zotero 7 本地 API（`localhost:23119`）回退与符号链接存储目录规范化解析，绝不修改 Zotero 数据库；无 Zotero 也可完全独立使用。
- **会话级阅读模式与斜杠命令：** 支持 **智能 (Auto)**、**极速 (Instant)**、**深度 (Deep)**、**跟随全局 (Inherit)** 模式切换，内置 `/auto`、`/fast`、`/lite`、`/deep`、`/max`、`/math`、`/trace`、`/map`、`/remember`、`/math-render` 等命令，且绝不污染 `~/.pi/agent/settings.json`。
- **原生中英双语支持（English / 简体中文）：** 界面菜单、设置面板、状态提示与 Agent 提示词语言均完整支持中英双语（可在设置中选择「跟随系统 / English / 简体中文」）。
- **兼容任意终端 CLI Agent：** 内置 [`pi` (`@earendil-works/pi-coding-agent`)](https://github.com/earendil-works/pi) 深度伴读扩展；若未安装 `pi` 则优雅降级至登录 Shell，也可随时新建 Shell 标签页运行 **Claude Code** (`claude`)、**Codex** (`codex`) 或自定义脚本，所有 `PAPER_TERM_*` 上下文环境变量均自动注入。

---

## 安装方式

### 方式一：下载预览版 DMG（推荐）

1. 前往 [GitHub Releases](https://github.com/l1jiahao/PaperTerm/releases) 下载最新的 `PaperTerm-<version>-arm64.dmg`（以及可选的 `SHA256SUMS.txt`）。
2. *（可选）* 校验文件 SHA-256：
   ```bash
   shasum -a 256 -c SHA256SUMS.txt --ignore-missing
   ```
3. 打开 DMG，将 **`PaperTerm.app`** 拖入 `/Applications` 文件夹。
4. **首次打开提示（预览版未公证说明）：** 早期预览版本（`v0.1.0-preview` / `v0.1.0`）采用 ad-hoc 签名，尚未通过 Apple Developer ID 公证。如果 macOS 提示“无法打开”或“文件已损坏”，请在终端执行一次以下命令移除隔离属性：
   ```bash
   xattr -dr com.apple.quarantine /Applications/PaperTerm.app
   ```
   随后即可正常从「应用程序」或聚焦搜索启动 **PaperTerm**。

### 方式二：从源码编译

**环境要求：**
- macOS 14.0+（Apple Silicon `arm64`；推荐 macOS 26/27 SDK 以获得完整 Tahoe Liquid Glass 体验）
- Swift 6.2+（Xcode 26+ 或 Xcode Command Line Tools）
- *（可选）* Node.js 22+ 与 `pi`，用于启用内置伴读扩展

```bash
git clone https://github.com/l1jiahao/PaperTerm.git
cd PaperTerm

# 1. 首次构建 MuPDF 1.28.7 静态库（缓存于 .vendor/mupdf）
./scripts/build-mupdf.sh

# 2. 编译、打包 PaperTerm.app 并启动
./scripts/run.sh
```

仅打包 `.app` 或生成发布版 DMG/ZIP：

```bash
PAPER_TERM_BUNDLE_ONLY=1 ./scripts/run.sh
./scripts/package-release.sh --version 0.1.0
```

---

## 快速上手

### 1. 首次启动初始化向导（内置 `pi` 运行时 · 默认 DeepSeek）

发布版 **PaperTerm** 已在 `PaperTerm.app` 内置独立 **Node.js + `pi` 运行时** 与 **霞鹜文楷等宽** 终端字体，拖入 `/Applications` 后即可直接启动，无需手动安装 Node.js 或 `npm install`。

1. 首次打开会弹出 **3 步初始化向导**：选择语言与浅/深色终端外观 → 填写 **DeepSeek API Key**（内置 0 token 实时连通性测试，默认使用支持识图与思考的 `deepseek-flash`，也支持切换 OpenAI / Anthropic / Gemini / OpenRouter 或沿用已有 `~/.pi` 全局配置）→ 可选自动连接 Zotero 或导入本地 PDF 文件夹。
2. 将 PDF 拖入左栏、按 **`⌘O`** 打开本地文件，或按 **`⌘P`** 从本地与 Zotero 文献库检索论文。
3. 左键划词选中段落，或使用 `右键拖拽` / `⌥+拖拽` / `⌃+拖拽` / **`⌘⇧S`** 框选任意公式与图表。
4. 按 **`⌘⇧A`**（或直接在右侧终端输入问题），Agent 将自动获取当前页、章节路径、划词或截图内容进行回答。
5. 常用内置斜杠命令：
   - `/auto`、`/fast`、`/lite`、`/deep`、`/max` — 实时切换会话思考深度与速度预设
   - `/math` — 推导或解释公式，并以 Retina 高清图片渲染 LaTeX
   - `/trace` — 跨页追踪符号定义与引用关系
   - `/map` — 梳理整篇论文/书籍的结构脉络
   - `/remember` — 将关键符号与笔记持久化到本地 SQLite 阅读记忆
   - `/math-render` — 切换公式渲染模式（高清图像 / Unicode）

### 2. 使用 Claude Code、Codex 或其他 CLI Agent

如果本机未安装 `pi`，右栏会自动优雅回退到交互式登录 Shell；你也可以随时按 **`⌘⇧T`** 新建 Shell 标签页并运行 `claude`、`codex` 或自定义脚本。

每个终端标签页都会自动注入与 Agent 解耦的桥接环境变量：

| 环境变量 | 说明 |
| --- | --- |
| `PAPER_TERM_CONTEXT_FILE` | 当前论文路径、页码、章节面包屑、划词窗口及框选截图路径的原子 JSON 快照 |
| `PAPER_TERM_LIBRARY_DB` | 本地 SQLite3（WAL）索引库路径（`library.sqlite`，含 FTS5、中文 trigram、目录与记忆表） |
| `PAPER_TERM_APP_BIN` | `PaperTermApp` 可执行文件路径（支持无头渲染 `--render-page <pdf> <page> <out.png> [--dpi 150] [--crop x0,y0,x1,y1]`） |
| `PAPER_TERM_COMMAND_QUEUE` | 换行分隔 JSON 命令队列，供外部工具控制左栏翻页等动作 |
| `PAPER_TERM_LANGUAGE` | 当前界面与提示词语言偏好（`auto` / `en` / `zh`） |
| `PAPER_TERM_THEME` | 当前终端明暗主题（`light` / `dark`） |

---

## 常用快捷键

| 快捷键 | 功能 |
| --- | --- |
| `⌘O` | 打开本地 PDF… |
| `⌘P` | 从 Zotero 文库打开… |
| `⌘R` | 同步 Zotero 文库 |
| `⌘N` | 新建窗口 |
| `⌘T` | 新建 `pi` Agent 标签页 |
| `⌘⇧T` | 新建 Shell 标签页 |
| `⌘W` | 关闭当前标签页 / 窗口 |
| `⌘,` | 打开设置… |
| `⌘1` / `⌘2` | 聚焦 PDF 阅读器 / 聚焦右侧终端 |
| `⌘F` | 文内搜索… |
| `⌘=` / `⌘-` / `⌘0` | 放大 / 缩小 / 适应宽度 |
| `⌘⇧B` | 开关目录大纲侧边栏 |
| `⌘⇧I` | 切换深色纸张模式 |
| `⌘⇧D` | 切换深色终端模式 |
| `⌘⇧M` | 切换智能指针 / 分键指针模式 |
| `⌘⇧S` | 框选公式或图表区域发送给 Agent（亦支持 `右键拖拽` / `⌥+拖拽` / `⌃+拖拽`） |
| `⌘⇧A` | 就当前选区或当前页向 Agent 提问 |

---

## 架构概览

PaperTerm 划分为 6 个清晰解耦的 SwiftPM 模块与内置 TypeScript 扩展，核心渲染、检索与桥接逻辑均可脱离 GUI 极速单元测试：

```text
Sources/
├── CMuPDFShim/       # 线程安全 C 封装层，隔离 MuPDF（fz_locks_context，避免 Swift 接触 setjmp/longjmp）
├── PaperCore/        # 不可变页面 display list、并发瓦片渲染、BoundedTileCache 与纯函数视口数学
├── PaperLibrary/     # 本地 SQLite3 WAL 索引（FTS5 + 中文 trigram + 目录树 + 阅读记忆）与只读 Zotero 同步
├── AgentBridge/      # 与 Agent 解耦的 JSON 上下文快照、JSONL 命令队列、OSC 追踪与 paper:// 深度链接
├── TerminalKit/      # libghostty Metal 终端宿主、明暗主题同步、PTY 启动器与多标签页工作区
└── PaperTermApp/     # macOS 原生 AppKit 双栏界面、Tahoe Liquid Glass 外观、设置面板与无头渲染模式
Resources/
└── PiExtension/      # 内置 pi 伴读扩展（paper-term-zotero.ts、math-renderer.ts、离线 MathJax）
```

---

## 开源协议与对应源码声明

由于静态链接了采用 AGPL-3.0-or-later 协议的 MuPDF，PaperTerm 整体采用 **GNU Affero General Public License v3.0 or later（`AGPL-3.0-or-later`）** 协议开源。完整协议文本见 [LICENSE](LICENSE)，第三方组件与字体许可归属见 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)。

依据 GNU AGPLv3 第 6 条，所有发布二进制对应的完整源码均可通过以下途径获取：

- **PaperTerm 源码与构建脚本：** <https://github.com/l1jiahao/PaperTerm>
- **MuPDF 1.28.7 源码压缩包：** <https://mupdf.com/downloads/archive/mupdf-1.28.7-source.tar.gz>
- **`Lakr233/libghostty-spm` 与上游 `ghostty-org/ghostty`：** 固定版本提交哈希见 [Package.resolved](Package.resolved) 与 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)

---

<div align="center">

Copyright © 2026 [Jiahao Li](https://argonx.dev) · 联系邮箱：[argonli.ai@gmail.com](mailto:argonli.ai@gmail.com)

</div>
