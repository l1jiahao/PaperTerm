# Contributing to PaperTerm

Thank you for your interest in contributing to **PaperTerm**! Whether you are reporting a bug, proposing a feature, improving bilingual localization, or submitting code, your help is welcome.

Please review our [Code of Conduct](CODE_OF_CONDUCT.md) before participating, and report security vulnerabilities privately via [SECURITY.md](SECURITY.md).

---

## Development Prerequisites

- **OS:** macOS 14.0+ on Apple Silicon (`arm64`); macOS 26/27 SDK recommended for native Tahoe Liquid Glass
- **Toolchain:** Swift 6.2+ (Xcode 26+ or Xcode Command Line Tools)
- **Optional (for extension checks):** Node.js 22+ and [`@earendil-works/pi-coding-agent`](https://github.com/earendil-works/pi) (`npm install -g @earendil-works/pi-coding-agent`)

---

## Getting Started & Verification Loop

```bash
# 1. Clone and build static MuPDF 1.28.7 once (cached in .vendor/mupdf)
git clone https://github.com/l1jiahao/PaperTerm.git
cd PaperTerm
./scripts/build-mupdf.sh

# 2. Format & lint Swift sources (Swift 6 strict formatting rules in .swift-format)
./scripts/lint.sh
# Auto-fix formatting if needed:
./scripts/lint.sh --fix

# 3. Run headless unit test suites (~0.05s)
./scripts/test.sh
# Or run a single module's suite:
./scripts/test.sh --filter PaperCoreTests
./scripts/test.sh --filter PaperLibraryTests
./scripts/test.sh --filter AgentBridgeTests
./scripts/test.sh --filter TerminalKitTests

# 4. Bundle PaperTerm.app without launching (or omit env var to launch)
PAPER_TERM_BUNDLE_ONLY=1 ./scripts/run.sh

# 5. Verify the bundled pi extension, static guards, and headless MuPDF rendering
./scripts/verify-extension.sh
```

---

## Repository & Module Map

Keep dependencies flowing cleanly across the six SwiftPM targets so core logic remains fast and testable without launching the GUI:

| Module / Directory | Responsibility | Primary Tests |
| --- | --- | --- |
| `Sources/CMuPDFShim/` | Thread-safe C shim isolating MuPDF (`fz_locks_context`, keeping `fz_try`/`setjmp` out of Swift) | `PaperCoreTests` |
| `Sources/PaperCore/` | Immutable display lists, concurrent tile rasterizer, `BoundedTileCache`, and pure viewport math | `PaperCoreTests` |
| `Sources/PaperLibrary/` | Local SQLite3 `WAL` store (FTS5, CJK trigram, outline tree, reading memory) and read-only Zotero sync | `PaperLibraryTests` |
| `Sources/AgentBridge/` | Atomic JSON context snapshots, JSONL command queue, OSC tracking, and `paper://` deep-link parser | `AgentBridgeTests` |
| `Sources/TerminalKit/` | `libghostty` Metal terminal wrapper, light/dark themes, PTY launcher, and tab workspace | `TerminalKitTests` |
| `Sources/PaperTermApp/` | Native AppKit split-pane UI, Liquid Glass chrome, Settings window, and headless `--render-*` CLI modes | Manual / Bundle check |
| `Resources/PiExtension/` | Bundled `pi` reading companion (`paper-term-zotero.ts`, `math-renderer.ts`, offline MathJax) | `./scripts/verify-extension.sh` |

---

## Coding Standards & PR Guidelines

1. **Swift 6 Strict Concurrency:** All targets build in Swift 6 language mode with `ExistentialAny` enabled. Never block `@MainActor` with PDF rendering, SQLite indexing, or network I/O.
2. **Formatting:** Run `./scripts/lint.sh` before opening a PR; CI enforces strict `.swift-format` compliance.
3. **Synthetic Test Fixtures Only:** Never commit personal paths, real Zotero library keys, private notes, or copyrighted PDFs. Generate minimal PDFs programmatically in temporary directories (see `Tests/PaperLibraryTests/PaperLibraryTests.swift`).
4. **Bilingual UI Strings:** PaperTerm supports both **English** and **Simplified Chinese** out of the box. When adding or editing user-facing UI copy, menus, or notifications, update both languages.
5. **macOS SDK Portability:** Guard macOS 27+-only APIs (such as `effectIsInteractive`) behind `#if compiler(>=6.4)` so contributors and CI on macOS 26 / Xcode 26 continue to build cleanly.
6. **Extension & Static Guards:** If you touch `Resources/PiExtension/`, ensure `./scripts/verify-extension.sh` passes completely and never mutates `~/.pi/agent/settings.json`.
7. **Keep Pull Requests Focused:** One clear fix or vertical slice per PR, with concise reproduction steps and observed test/verification outputs in the PR description.

---

## Licensing

By contributing to PaperTerm, you agree that your contributions will be licensed under the **GNU Affero General Public License v3.0 or later (`AGPL-3.0-or-later`)**, matching the repository [LICENSE](LICENSE).
