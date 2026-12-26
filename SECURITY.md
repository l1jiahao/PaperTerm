# Security Policy

## Supported Versions

| Version | Supported |
| --- | --- |
| `0.1.x` (current preview) | Yes |

---

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues.**

Instead, please use one of the following private channels:

1. **GitHub Private Vulnerability Reporting (Preferred):**  
   Submit an advisory at <https://github.com/l1jiahao/PaperTerm/security/advisories/new>.
2. **Direct Email:**  
   Send details to **Jiahao Li** at [argonli.ai@gmail.com](mailto:argonli.ai@gmail.com) with `[PaperTerm Security]` in the subject line.

Please include:
- A clear description of the vulnerability and potential impact
- Minimal reproduction steps or proof-of-concept (e.g., crafted PDF, URL, or context payload)
- PaperTerm version/commit, macOS version, and architecture (`arm64` / `x86_64`)

### Response Expectations

- **Acknowledgment:** Within 72 hours of receipt
- **Triage & Remediation:** We will work with you to validate the issue, coordinate a fix, and publish a release and advisory (crediting you if you wish).

---

## Security Scope & Threat Model

PaperTerm runs locally as a non-sandboxed macOS desktop application so its embedded Ghostty terminal can host interactive shells and CLI coding agents. The highest-priority security boundaries in scope are:

1. **PDF & SVG Parsing (`CMuPDFShim`, `PaperCore`, `.vendor/mupdf`):** Memory-safety or parser vulnerabilities triggered when opening untrusted PDF documents or rendering SVGs through MuPDF 1.28.7.
2. **PTY & Shell Launching (`TerminalKit/AgentLauncher.swift`):** Shell argument quoting, `PATH` discovery, and environment variable injection when spawning `pi` or the user's login shell.
3. **Local Context Bridge & Deep Links (`AgentBridge`, `PaperTermApp`):** Handling of `PAPER_TERM_CONTEXT_FILE`, `PAPER_TERM_COMMAND_QUEUE` (JSONL IPC), and `paper://` URL scheme invocations.
4. **Zotero Integration (`PaperLibrary`):** Read-only SQLite snapshot isolation (ensuring `zotero.sqlite` is never mutated), symlink traversal safety, and local HTTP communication with Zotero 7 (`127.0.0.1:23119`).
5. **Bundled `pi` Extension (`Resources/PiExtension/`):** Safe invocation of `/usr/bin/sqlite3` (`PRAGMA query_only=ON;`) and `PaperTermApp --render-page` / `--render-svg-batch` without command injection.

---

## Verifying Release Downloads

Every official release on [GitHub Releases](https://github.com/l1jiahao/PaperTerm/releases) publishes a `SHA256SUMS.txt` manifest. Verify downloads before installing:

```bash
shasum -a 256 -c SHA256SUMS.txt --ignore-missing
```

Note that early preview builds (`v0.1.0-preview` / `v0.1.0`) are ad-hoc signed rather than Apple Developer ID notarized; only download binaries from the official repository <https://github.com/l1jiahao/PaperTerm/releases> or build directly from source.
