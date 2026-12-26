# Changelog

All notable changes to **PaperTerm** will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.1.0] - 2026-12-26

Initial public preview release of **PaperTerm** for macOS (Apple Silicon `arm64`, macOS 14.0+).

### Added

- **Native MuPDF 1.28.7 PDF Reader (`CMuPDFShim`, `PaperCore`, `PaperTermApp`):**
  - Thread-safe C shim (`fz_locks_context`), immutable per-page display lists, concurrent tile rendering, and `BoundedTileCache`.
  - macOS Tahoe Liquid Glass `52pt` unified top rail with Smart and Split-Button pointer modes, outline sidebar, in-paper search, dark paper mode, drag-and-drop PDF opening, and `paper://page/<n>` deep links.
- **Ghostty Metal Terminal (`TerminalKit`):**
  - Hardware-accelerated `libghostty` terminal with live-synced Light & Dark themes across Ghostty chrome, `pi` TUI, and inline LaTeX formulas.
  - Kitty Graphics Protocol (`U=1`) Retina LaTeX equation rendering via bundled offline MathJax + headless MuPDF SVG batch rasterizer (`--render-svg-batch`).
  - Multi-tab `pi` agent & login shell sessions, expanded GUI `PATH` & `~/.zshrc` discovery for Node/Homebrew/agent managers, and graceful fallback when `pi` is not installed.
- **Live Paper-to-Agent Context Bridge (`AgentBridge`, `Resources/PiExtension/`):**
  - Atomic `PAPER_TERM_CONTEXT_FILE` snapshots carrying current page, section breadcrumb, ToC preview, selected text + surrounding window, and animated visual region crops (`Right-drag`, `⌥-drag`, `⌃-drag`, `⌘⇧S`).
  - Bundled `pi` Reading Companion extension with session-scoped reading presets (`Auto`, `Instant`, `Deep`, `Inherit`) and slash commands (`/auto`, `/fast`, `/lite`, `/deep`, `/max`, `/math`, `/trace`, `/map`, `/remember`, `/math-render`).
  - Headless `PaperTermApp --render-page` for zero-dependency multimodal page/crop inspection.
- **Local Library Index & Optional Zotero Sync (`PaperLibrary`):**
  - Per-device SQLite3 `WAL` store (`library.sqlite`) with FTS5 (`unicode61`), CJK/symbol trigram search, chapter-scoped queries, hierarchical outline trees + heuristic fallback, priority-first background indexing, and per-paper reading memory.
  - Zero-mutation read-only sync from `zotero.sqlite` with Zotero 7 Local API (`localhost:23119`) fallback and canonical symlink storage resolution.
- **Bilingual Support (English & Simplified Chinese):**
  - First-class English and Simplified Chinese UI, menus, settings, and agent prompt language (`Follow System`, `English`, `简体中文`).
- **Open-Source Release & Packaging Infrastructure:**
  - Licensed under `AGPL-3.0-or-later` with complete third-party attribution (`THIRD_PARTY_LICENSES.md`).
  - Clean inside-out signed `.app`, `.dmg`, `.zip`, and `SHA256SUMS.txt` packaging supporting both unsigned/ad-hoc preview builds and automatic Developer ID signing + Apple Notarization when credentials are configured.
  - GitHub Actions CI & Release workflows, issue/PR templates, Dependabot config, and Public GitHub Project setup script.

[Unreleased]: https://github.com/l1jiahao/PaperTerm/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/l1jiahao/PaperTerm/releases/tag/v0.1.0
