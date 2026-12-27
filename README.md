<div align="center">

# PaperTerm

**Read papers on the left. Ask your terminal AI agent on the right.**

[![License: AGPL-3.0-or-later](https://img.shields.io/badge/License-AGPL--3.0--or--later-blue.svg)](LICENSE)
[![Platform: macOS 14+](https://img.shields.io/badge/macOS-14%2B-black.svg?logo=apple)](https://github.com/l1jiahao/PaperTerm/releases)
[![Architecture: Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-informational.svg)](https://github.com/l1jiahao/PaperTerm/releases)
[![Swift 6](https://img.shields.io/badge/Swift-6.2-F05138.svg?logo=swift&logoColor=white)](Package.swift)

**English** | [简体中文](README_zh.md)

</div>

---

PaperTerm is a native macOS split-pane research reader built with Swift 6, AppKit, **MuPDF**, and **Ghostty Metal**. It pairs an ultra-fast native PDF reader on the left with a GPU-accelerated terminal on the right that streams live paper context—current page, section breadcrumb, selected text, and cropped figures/equations—straight to your terminal AI coding agent (`pi`, Claude Code, Codex, or any CLI tool).

## Key Features

- **Native MuPDF PDF Reader (Left Pane):** Tiled, non-blocking rendering backed by MuPDF 1.28.7, macOS Tahoe Liquid Glass unified `52pt` top rail, smooth continuous scrolling, Smart & Split-Button pointer modes, outline sidebar, in-paper search, dark paper mode, drag-and-drop PDF opening, and `paper://page/<n>` deep links.
- **Ghostty Metal Terminal (Right Pane):** GPU-accelerated `libghostty` surface with bundled **LXGW WenKai Mono** (SIL OFL 1.1) typography, matched **Light & Dark themes** (synchronized live across terminal chrome, `pi` TUI, and rendered formulas), multi-tab `pi` + shell sessions, synchronized output, and **Kitty Graphics Protocol (`U=1`)** for crisp Retina LaTeX equation rendering via bundled offline MathJax + MuPDF SVG rasterization.
- **Self-Contained Out-of-the-Box Distribution:** Release `.dmg` bundles a standalone portable **Node.js 22 + `pi` CLI** runtime and **LXGW WenKai Mono** fonts inside `PaperTerm.app`, plus a 3-step first-launch Setup Assistant (defaulting to **DeepSeek**, with optional OpenAI / Anthropic / Gemini / OpenRouter or existing `~/.pi` reuse). No Homebrew, Node.js, or Zotero installation required.
- **Live Context Bridge & Visual Region Capture:** Automatically writes an atomic JSON context snapshot (`PAPER_TERM_CONTEXT_FILE`) containing the active PDF path, current page, section breadcrumb, ToC preview, selected text with surrounding context window, and visual formula/figure crops captured via `Right-drag`, `⌥-drag`, `⌃-drag`, or `⌘⇧S` and attached directly as multimodal PNGs.
- **Local SQLite FTS5, CJK Trigram, Outline & Reading Memory:** Per-device SQLite3 (`WAL`) library at `~/Library/Application Support/PaperTerm/library.sqlite` featuring `unicode61` FTS5 + CJK/symbol trigram substring search, hierarchical outline trees (with heuristic fallback for bookmark-free PDFs), priority-first background indexing for long books, and persistent per-paper glossary/notes memory.
- **Optional Zotero Integration:** Zero-mutation read-only sync from `~/Zotero/zotero.sqlite` (configurable in Settings) with Zotero 7 Local API (`localhost:23119`) fallback and canonical symlink storage resolution. PaperTerm works completely standalone without Zotero.
- **Session-Scoped Reading Modes:** Switch between **Auto**, **Instant**, **Deep**, and **Inherit** presets (or slash commands `/auto`, `/fast`, `/lite`, `/deep`, `/max`, `/math`, `/trace`, `/map`, `/remember`, `/math-render`) per session without mutating `~/.pi/agent/settings.json`.
- **First-Class Bilingual Support (English & 简体中文):** Full English and Simplified Chinese app UI and agent prompt language (`Follow System`, `English`, or `简体中文` in Settings).
- **Bring Your Own CLI Agent:** Deep built-in extension for [`pi` (`@earendil-works/pi-coding-agent`)](https://github.com/earendil-works/pi), plus graceful fallback and shell tabs for **Claude Code** (`claude`), **Codex** (`codex`), or any terminal agent with `PAPER_TERM_*` environment variables automatically injected.

---

## Installation

### Option 1: Download Preview DMG (Recommended)

1. Download the latest `PaperTerm-<version>-arm64.dmg` (and optional `SHA256SUMS.txt`) from [GitHub Releases](https://github.com/l1jiahao/PaperTerm/releases).
2. *(Optional)* Verify the checksum:
   ```bash
   shasum -a 256 -c SHA256SUMS.txt --ignore-missing
   ```
3. Open the DMG and drag **`PaperTerm.app`** into `/Applications`.
4. **First-launch Gatekeeper note (Preview Releases):** Early preview releases (`v0.1.0-preview` / `v0.1.0`) are ad-hoc signed rather than Apple Developer ID notarized. If macOS Gatekeeper warns that PaperTerm cannot be opened or is damaged, clear the quarantine attribute once in Terminal:
   ```bash
   xattr -dr com.apple.quarantine /Applications/PaperTerm.app
   ```
   Then launch **PaperTerm** from `/Applications` or Spotlight.

### Option 2: Build from Source

**Requirements:**
- macOS 14.0+ on Apple Silicon (`arm64`) — macOS 26/27 SDK recommended for native Tahoe Liquid Glass
- Swift 6.2+ (Xcode 26+ or Xcode Command Line Tools)
- *(Optional)* Node.js 22+ and `pi` for full bundled reading-companion features

```bash
git clone https://github.com/l1jiahao/PaperTerm.git
cd PaperTerm

# 1. Build static MuPDF 1.28.7 once (cached in .vendor/mupdf)
./scripts/build-mupdf.sh

# 2. Build, bundle PaperTerm.app, and launch
./scripts/run.sh
```

To build `PaperTerm.app` without launching, or package a release DMG/ZIP:

```bash
PAPER_TERM_BUNDLE_ONLY=1 ./scripts/run.sh
./scripts/package-release.sh --version 0.1.0
```

---

## Quickstart

### 1. First-Launch Setup Assistant (Built-In `pi` + DeepSeek Default)

Release builds of **PaperTerm** already bundle a self-contained **Node.js + `pi`** runtime and **LXGW WenKai Mono** terminal fonts inside `PaperTerm.app` — no separate `npm install` required.

1. On first launch, the **Setup Assistant** lets you choose your language and Light/Dark terminal theme, enter your **DeepSeek API Key** (with 0-token live verification, defaulting to `deepseek-flash` with vision + reasoning; or switch to OpenAI / Anthropic / Gemini / OpenRouter / reuse an existing global `~/.pi` setup), and optionally connect Zotero or import a local folder of PDFs.
2. Open any PDF by dragging it onto the left pane, pressing **`⌘O`**, or searching your local & Zotero library via **`⌘P`**.
3. Highlight text (left-drag) or crop a formula/figure (`Right-drag`, `⌥-drag`, `⌃-drag`, or **`⌘⇧S`**).
4. Press **`⌘⇧A`** (or type directly in the right pane) to ask questions grounded in the exact page, section, selection, or figure crop.
5. Use reading-companion slash commands inside `pi`:
   - `/auto`, `/fast`, `/lite`, `/deep`, `/max` — switch session reasoning/speed mode
   - `/math` — derive or explain equations with inline Retina Kitty Graphics LaTeX
   - `/trace` — trace symbol definitions and cross-references across the paper
   - `/map` — map the paper's structure and key sections
   - `/remember` — save glossary terms and reading notes into local SQLite memory
   - `/math-render` — toggle Retina image vs. Unicode equation rendering

### 2. Using Claude Code, Codex, or Any Custom CLI Agent

If `pi` is not installed, PaperTerm gracefully opens your login shell in the right pane. You can also open a dedicated shell tab anytime with **`⌘⇧T`** and run `claude`, `codex`, or your own scripts.

Every terminal tab receives PaperTerm's agent-agnostic bridge environment variables:

| Variable | Description |
| --- | --- |
| `PAPER_TERM_CONTEXT_FILE` | Atomic JSON snapshot of the active PDF, page, section breadcrumb, text selection + window, and captured image crop path |
| `PAPER_TERM_LIBRARY_DB` | Path to the local SQLite3 (`WAL`) index (`library.sqlite`) with FTS5, CJK trigram, outline, and reading memory tables |
| `PAPER_TERM_APP_BIN` | Path to `PaperTermApp` (supports headless `--render-page <pdf> <page> <out.png> [--dpi 150] [--crop x0,y0,x1,y1]`) |
| `PAPER_TERM_COMMAND_QUEUE` | Newline-delimited JSON command queue for navigating pages or syncing state back to the PDF reader |
| `PAPER_TERM_LANGUAGE` | Preferred language mode (`auto`, `en`, `zh`) |
| `PAPER_TERM_THEME` | Current terminal appearance (`light`, `dark`) |

---

## Keyboard Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘O` | Open PDF… |
| `⌘P` | Open from Zotero Library… |
| `⌘R` | Sync Zotero Library |
| `⌘N` | New Window |
| `⌘T` | New `pi` Agent Tab |
| `⌘⇧T` | New Shell Tab |
| `⌘W` | Close Active Tab / Window |
| `⌘,` | Open Settings… |
| `⌘1` / `⌘2` | Focus PDF Reader / Focus Terminal |
| `⌘F` | Find in Paper… |
| `⌘=` / `⌘-` / `⌘0` | Zoom In / Zoom Out / Fit PDF Width |
| `⌘⇧B` | Toggle Outline Sidebar |
| `⌘⇧I` | Toggle Dark Paper Mode |
| `⌘⇧D` | Toggle Dark Terminal Mode |
| `⌘⇧M` | Toggle Smart / Split-Button Pointer Mode |
| `⌘⇧S` | Select Image Region for Agent (or `Right-drag` / `⌥-drag` / `⌃-drag`) |
| `⌘⇧A` | Ask Agent About Selection / Current Page |

---

## Architecture

PaperTerm is structured as six SwiftPM modules plus the bundled TypeScript reading companion so core logic stays fast and testable headlessly:

```text
Sources/
├── CMuPDFShim/       # Thread-safe C shim isolating MuPDF (fz_locks_context, no raw setjmp/longjmp in Swift)
├── PaperCore/        # Immutable page display lists, concurrent tile rasterization, BoundedTileCache, viewport math
├── PaperLibrary/     # Local SQLite3 WAL store (FTS5 + CJK trigram + outline tree + memory) & read-only Zotero sync
├── AgentBridge/      # Agent-agnostic JSON context snapshots, JSONL command queue, OSC tracker & paper:// deep links
├── TerminalKit/      # libghostty Metal terminal host, light/dark themes, PTY launcher & tab workspace
└── PaperTermApp/     # Native macOS AppKit split-pane UI, Tahoe Liquid Glass chrome, Settings & headless CLI modes
Resources/
└── PiExtension/      # Bundled pi Reading Companion (paper-term-zotero.ts, math-renderer.ts, offline MathJax)
```

---

## License & Corresponding Source

PaperTerm is free software licensed under the **GNU Affero General Public License v3.0 or later (`AGPL-3.0-or-later`)** because it statically links MuPDF (AGPL-3.0-or-later). See [LICENSE](LICENSE) for the full license text and [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) for all third-party attributions (MuPDF, Ghostty / `libghostty-spm`, `DisplayLink`, MathJax, embedded fonts, and `pi`).

In accordance with GNU AGPLv3 §6, the complete Corresponding Source for every binary release is available via:

- **PaperTerm source & build scripts:** <https://github.com/l1jiahao/PaperTerm>
- **MuPDF 1.28.7 source archive:** <https://mupdf.com/downloads/archive/mupdf-1.28.7-source.tar.gz>
- **`Lakr233/libghostty-spm` & upstream `ghostty-org/ghostty`:** pinned revisions documented in [Package.resolved](Package.resolved) and [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)

---

<div align="center">

Copyright © 2026 [Jiahao Li](https://argonx.dev) · Contact: [argonli.ai@gmail.com](mailto:argonli.ai@gmail.com)

</div>
