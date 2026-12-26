## Summary

<!-- Briefly describe what this pull request changes and why. -->

Closes #

## Type of Change

- [ ] Bug fix
- [ ] New feature / enhancement
- [ ] Refactor / performance improvement
- [ ] Documentation / localization (EN / 简体中文)
- [ ] Build / CI / packaging

## Affected Area

- [ ] `CMuPDFShim` / `PaperCore` (PDF rendering & viewport math)
- [ ] `PaperLibrary` (SQLite FTS5, CJK trigram, outline, memory & Zotero sync)
- [ ] `AgentBridge` (Context snapshots, command queue, OSC & `paper://` deep links)
- [ ] `TerminalKit` (Ghostty Metal host, themes & PTY launcher)
- [ ] `Resources/PiExtension` (Bundled `pi` extension & MathJax rendering)
- [ ] `PaperTermApp` (macOS AppKit UI, Liquid Glass chrome & Settings)
- [ ] Packaging / CI / Docs

## Verification

<!-- Paste the exact verification commands you ran and key observed outputs. -->

- [ ] `./scripts/lint.sh` passed
- [ ] `./scripts/test.sh` passed
- [ ] `PAPER_TERM_BUNDLE_ONLY=1 ./scripts/run.sh` passed
- [ ] `./scripts/verify-extension.sh` passed (if touching `PiExtension`, `AgentBridge`, or `TerminalKit`)
- [ ] Manually verified UI / rendering changes on macOS (attach screenshots/recordings if applicable)

## Hygiene & Licensing Checklist

- [ ] Test fixtures are strictly synthetic (no personal paths, real Zotero keys, API keys, or copyrighted PDFs)
- [ ] User-facing UI strings are updated in both English and Simplified Chinese (if applicable)
- [ ] Changes are compatible with PaperTerm's `AGPL-3.0-or-later` license
