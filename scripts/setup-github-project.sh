#!/usr/bin/env bash
set -euo pipefail

# Configure labels, milestones, and a Public GitHub Project v2 ("PaperTerm Roadmap")
# for l1jiahao/PaperTerm using the GitHub CLI (`gh`).
#
# Defaults to --dry-run (prints every planned action without mutating GitHub).
# Pass --apply to execute against GitHub.

OWNER="l1jiahao"
REPO="PaperTerm"
PROJECT_TITLE="PaperTerm Roadmap"
MODE="dry-run"

usage() {
  cat <<'EOF'
Usage: ./scripts/setup-github-project.sh [options]

Options:
  --dry-run                Preview all gh commands without making changes (default)
  --apply                  Execute labels, milestones, and Public Project v2 setup
  --owner <owner>          GitHub owner/user (default: l1jiahao)
  --repo <repo>            GitHub repository name (default: PaperTerm)
  --project-title <title>  GitHub Project v2 title (default: "PaperTerm Roadmap")
  -h, --help               Show this help message

Prerequisites for --apply:
  - GitHub CLI (`gh`) installed and authenticated (`gh auth status`)
  - Project scope granted: `gh auth refresh -s project,read:project`
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      MODE="dry-run"
      shift
      ;;
    --apply)
      MODE="apply"
      shift
      ;;
    --owner)
      OWNER="${2:?Missing value for --owner}"
      shift 2
      ;;
    --repo)
      REPO="${2:?Missing value for --repo}"
      shift 2
      ;;
    --project-title)
      PROJECT_TITLE="${2:?Missing value for --project-title}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

FULL_REPO="${OWNER}/${REPO}"

run_cmd() {
  if [[ "${MODE}" == "dry-run" ]]; then
    printf '[dry-run]'
    for arg in "$@"; do
      printf ' %q' "${arg}"
    done
    printf '\n'
  else
    "$@"
  fi
}

echo "=== PaperTerm GitHub Project & Repository Setup ==="
echo "Repository    : ${FULL_REPO}"
echo "Project Title : ${PROJECT_TITLE}"
echo "Mode          : ${MODE}"
echo ""

if [[ "${MODE}" == "apply" ]]; then
  if ! command -v gh >/dev/null 2>&1; then
    echo "ERROR: GitHub CLI (gh) is required. Install via: brew install gh" >&2
    exit 1
  fi
  if ! gh auth status >/dev/null 2>&1; then
    echo "ERROR: gh is not authenticated. Run 'gh auth login' first." >&2
    exit 1
  fi
fi

# ---------------------------------------------------------------------------
# 1. Repository Labels (Area, Priority, Type, Status/Community)
# ---------------------------------------------------------------------------
echo "--> [1/3] Configuring repository labels on ${FULL_REPO}..."

LABELS=(
  # Area labels (aligned with PaperTerm's architecture)
  "area: pdf-core|0E8A16|MuPDF C shim (CMuPDFShim) and PDF rendering/viewport core (PaperCore)"
  "area: library-zotero|1D76DB|Local SQLite FTS5/CJK trigram index, outline/memory, and Zotero sync (PaperLibrary)"
  "area: agent-bridge|5319E7|Context snapshots, JSONL command queue, OSC tracker, and paper:// deep links (AgentBridge)"
  "area: terminal|006B75|libghostty Metal terminal host, light/dark themes, and PTY launcher (TerminalKit)"
  "area: pi-extension|C5DEF5|Bundled pi reading companion extension and offline MathJax rendering"
  "area: app-ui|FBCA04|Native macOS AppKit split-pane UI, Liquid Glass chrome, and Settings (PaperTermApp)"
  "area: packaging|D93F0B|macOS .app bundling, codesign, notarization, DMG/ZIP, and release packaging"
  "area: ci-release|BFD4F2|GitHub Actions CI/Release pipelines and repository scripts"
  "area: docs|0075CA|Documentation, READMEs, bilingual localization, and guides"
  # Priority labels
  "priority: P0-blocker|B60205|Release blocker, crash, data loss, or critical security regression"
  "priority: P1-high|D93F0B|High-priority issue targeted for the current milestone"
  "priority: P2-medium|FBCA04|Standard priority improvement or bug"
  "priority: P3-low|C2E0C6|Nice-to-have polish or low-urgency task"
  # Type labels
  "type: bug|D73A4A|Something is not working as expected"
  "type: feature|A2EEEF|New user-facing capability or feature request"
  "type: enhancement|84B6EB|Improvement to an existing capability"
  "type: chore|EDEDED|Maintenance, dependency updates, or refactoring"
  "type: security|EE0701|Security hardening or vulnerability fix"
  # Triage & community labels
  "status: needs-triage|FEF2C0|Incoming issue awaiting initial triage and labeling"
  "good first issue|7057FF|Well-scoped task suitable for first-time contributors"
  "help wanted|008672|Community contributions are especially welcome"
)

for entry in "${LABELS[@]}"; do
  IFS='|' read -r name color desc <<< "${entry}"
  run_cmd gh label create "${name}" \
    --repo "${FULL_REPO}" \
    --color "${color}" \
    --description "${desc}" \
    --force
done

echo ""

# ---------------------------------------------------------------------------
# 2. Milestones (v0.1.0, v0.2.0)
# ---------------------------------------------------------------------------
echo "--> [2/3] Configuring repository milestones on ${FULL_REPO}..."

ensure_milestone() {
  local title="$1"
  local description="$2"

  if [[ "${MODE}" == "dry-run" ]]; then
    run_cmd gh api "repos/${FULL_REPO}/milestones" \
      --method POST \
      -f "title=${title}" \
      -f "state=open" \
      -f "description=${description}"
    return 0
  fi

  local existing
  existing="$(gh api "repos/${FULL_REPO}/milestones?state=all&per_page=100" \
    --jq ".[] | select(.title == \"${title}\") | .number" || true)"
  if [[ -n "${existing}" ]]; then
    echo "  Milestone '${title}' already exists (#${existing}); updating description..."
    gh api "repos/${FULL_REPO}/milestones/${existing}" \
      --method PATCH \
      -f "description=${description}" >/dev/null
  else
    echo "  Creating milestone '${title}'..."
    gh api "repos/${FULL_REPO}/milestones" \
      --method POST \
      -f "title=${title}" \
      -f "state=open" \
      -f "description=${description}" >/dev/null
  fi
}

ensure_milestone "v0.1.0" \
  "Initial public preview release: native MuPDF reader, Ghostty Metal terminal, live context & region capture, bilingual EN/ZH UI, and local SQLite FTS5/Zotero library."
ensure_milestone "v0.2.0" \
  "Post-preview enhancements: Developer ID signing & notarization, Homebrew Cask, Sparkle auto-updates, and community-requested reader/agent features."

echo ""

# ---------------------------------------------------------------------------
# 3. Public GitHub Project v2 ("PaperTerm Roadmap")
# ---------------------------------------------------------------------------
echo "--> [3/3] Configuring Public GitHub Project v2 '${PROJECT_TITLE}' for @${OWNER}..."

PROJECT_NUMBER="<PROJECT_NUMBER>"

if [[ "${MODE}" == "dry-run" ]]; then
  run_cmd gh project create --owner "${OWNER}" --title "${PROJECT_TITLE}"
  run_cmd gh project edit "${PROJECT_NUMBER}" --owner "${OWNER}" --visibility PUBLIC \
    --description "Public roadmap and triage board for PaperTerm (macOS native PDF reader + Ghostty Metal AI terminal)."
  run_cmd gh project link "${PROJECT_NUMBER}" --owner "${OWNER}" --repo "${REPO}"
else
  PROJECT_NUMBER="$(gh project list --owner "${OWNER}" --limit 100 --format json \
    --jq ".projects[] | select(.title == \"${PROJECT_TITLE}\") | .number" | head -n 1 || true)"

  if [[ -z "${PROJECT_NUMBER}" ]]; then
    echo "  Creating GitHub Project v2 '${PROJECT_TITLE}'..."
    PROJECT_NUMBER="$(gh project create --owner "${OWNER}" --title "${PROJECT_TITLE}" --format json --jq '.number')"
    echo "  Created Project #${PROJECT_NUMBER}."
  else
    echo "  Reusing existing Project #${PROJECT_NUMBER} ('${PROJECT_TITLE}')."
  fi

  echo "  Setting Project #${PROJECT_NUMBER} visibility to PUBLIC..."
  gh project edit "${PROJECT_NUMBER}" \
    --owner "${OWNER}" \
    --visibility PUBLIC \
    --description "Public roadmap and triage board for PaperTerm (macOS native PDF reader + Ghostty Metal AI terminal)." >/dev/null

  echo "  Linking Project #${PROJECT_NUMBER} to ${FULL_REPO}..."
  gh project link "${PROJECT_NUMBER}" --owner "${OWNER}" --repo "${REPO}" >/dev/null || true
fi

ensure_project_select_field() {
  local field_name="$1"
  local options_csv="$2"

  if [[ "${MODE}" == "dry-run" ]]; then
    run_cmd gh project field-create "${PROJECT_NUMBER}" \
      --owner "${OWNER}" \
      --name "${field_name}" \
      --data-type SINGLE_SELECT \
      --single-select-options "${options_csv}"
    return 0
  fi

  local exists
  exists="$(gh project field-list "${PROJECT_NUMBER}" --owner "${OWNER}" --format json \
    --jq ".fields[] | select(.name == \"${field_name}\") | .id" | head -n 1 || true)"
  if [[ -n "${exists}" ]]; then
    echo "  Field '${field_name}' already exists on Project #${PROJECT_NUMBER}; skipping."
  else
    echo "  Creating SINGLE_SELECT field '${field_name}'..."
    gh project field-create "${PROJECT_NUMBER}" \
      --owner "${OWNER}" \
      --name "${field_name}" \
      --data-type SINGLE_SELECT \
      --single-select-options "${options_csv}" >/dev/null
  fi
}

# Note: 'Status' is created automatically by GitHub Projects v2 as a built-in SINGLE_SELECT field.
echo "  (Built-in field 'Status' is auto-provisioned by GitHub Projects v2; customize options in UI if desired: Backlog, Ready, In Progress, In Review, Done)"
ensure_project_select_field "Priority" "P0 Blocker,P1 High,P2 Medium,P3 Low"
ensure_project_select_field "Area" "PDF Core,Library & Zotero,Agent Bridge,Terminal,Pi Extension,App UI,Packaging & CI,Docs"
ensure_project_select_field "Target Release" "v0.1.0,v0.2.0,Future"
ensure_project_select_field "Platform" "macOS 14+ (arm64),macOS 26+ (Tahoe),Universal,All"

echo ""
echo "=== Summary ==="
if [[ "${MODE}" == "dry-run" ]]; then
  echo "Dry-run complete. No changes were sent to GitHub."
  echo "Re-run with --apply to configure ${FULL_REPO} and Public Project '${PROJECT_TITLE}'."
else
  echo "Applied labels, milestones, and Public Project #${PROJECT_NUMBER} ('${PROJECT_TITLE}') on ${FULL_REPO}."
fi
echo ""
echo "Recommended web UI views to add in GitHub Project '${PROJECT_TITLE}':"
echo "  1. Current Release Board (Board layout grouped by Status, filtered by Target Release)"
echo "  2. Public Roadmap        (Roadmap / Table layout grouped by Target Release & Area)"
echo "  3. Incoming Triage       (Table layout sorted by Priority, filtered by Status = empty/Backlog)"
