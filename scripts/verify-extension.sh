#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EXT_SRC="$ROOT_DIR/Resources/PiExtension/paper-term-zotero.ts"
MATH_SRC="$ROOT_DIR/Resources/PiExtension/math-renderer.ts"
EXT_BUNDLED="$ROOT_DIR/PaperTerm.app/Contents/Resources/PiExtension/paper-term-zotero.ts"
APP_BIN="$ROOT_DIR/PaperTerm.app/Contents/MacOS/PaperTermApp"
if [[ ! -x "$APP_BIN" && -x "$ROOT_DIR/.build/debug/PaperTermApp" ]]; then
  APP_BIN="$ROOT_DIR/.build/debug/PaperTermApp"
fi

echo "[verify-extension] 1/5 Static regression guards..."
if grep -n '"-readonly"' "$EXT_SRC" >/dev/null; then
  echo "FAIL: Do not pass '-readonly' to sqlite3 CLI (fails with error 14 on WAL DBs without -shm on macOS SQLite 3.54+). Use 'PRAGMA query_only=ON;'." >&2
  exit 1
fi
if grep -nE 'setTheme\(\s*["'\'']' "$EXT_SRC" "$MATH_SRC" >/dev/null; then
  echo "FAIL: Do not pass a string literal to ctx.ui.setTheme(...) (mutates ~/.pi/agent/settings.json). Pass a Theme instance from ctx.ui.getTheme(...)." >&2
  exit 1
fi
if grep -nE '\$\{[^}]*imagePath|path=\$\{[^}]*imagePath' "$EXT_SRC" >/dev/null; then
  echo "FAIL: Never interpolate img.imagePath into prompt or tool text (causes redundant read calls on already-attached PNGs)." >&2
  exit 1
fi
if ! grep -nE 'customType:\s*["'\'']paper-term-turn-context["'\'']' "$EXT_SRC" >/dev/null || ! grep -nE 'display:\s*false' "$EXT_SRC" >/dev/null; then
  echo "FAIL: before_agent_start must split volatile per-turn context into message { customType: 'paper-term-turn-context', display: false } to preserve KV cache." >&2
  exit 1
fi
if ! grep -n 'PAPER_TERM_AGENT_MODE_FILE' "$EXT_SRC" >/dev/null; then
  echo "FAIL: Extension must support PAPER_TERM_AGENT_MODE_FILE for session-only reading speed sync." >&2
  exit 1
fi
for cmd_reg in 'registerCommand("auto"' 'registerCommand("fast"' 'registerCommand("lite"' 'registerCommand("deep"' 'registerCommand("max"'; do
  if ! grep -nF "$cmd_reg" "$EXT_SRC" >/dev/null; then
    echo "FAIL: Expected $cmd_reg registration missing from paper-term-zotero.ts." >&2
    exit 1
  fi
done
if ! grep -n 'function routeAutoThinking(' "$EXT_SRC" >/dev/null; then
  echo "FAIL: Expected routeAutoThinking smart router function missing from paper-term-zotero.ts." >&2
  exit 1
fi
if ! grep -n 'KV_CACHE_HYSTERESIS_THRESHOLD = 20000' "$EXT_SRC" >/dev/null; then
  echo "FAIL: Expected KV-cache hysteresis threshold (20000) missing from paper-term-zotero.ts." >&2
  exit 1
fi
if ! grep -n 'setWidget("paper-term-ctx"' "$EXT_SRC" >/dev/null || ! grep -n 'setWorkingMessage(' "$EXT_SRC" >/dev/null; then
  echo "FAIL: Extension must provide above-editor context widget ('paper-term-ctx') and phase-aware setWorkingMessage feedback." >&2
  exit 1
fi
if ! grep -n 'terminalTheme' "$EXT_SRC" >/dev/null || ! grep -n 'setSessionMathTheme' "$EXT_SRC" >/dev/null || ! grep -n 'applyTerminalTheme' "$EXT_SRC" >/dev/null; then
  echo "FAIL: Extension must support terminalTheme hot-reload via applyTerminalTheme and setSessionMathTheme." >&2
  exit 1
fi
for math_token in 'setSessionMathTheme' 'getEffectiveMathTheme' 'getMathThemePalette' '#0D1117' '#E6EDF3' '#30363D' '#FFFFFF' '#1F2328' '#D0D7DE'; do
  if ! grep -nF "$math_token" "$MATH_SRC" >/dev/null; then
    echo "FAIL: Expected dark/light MathJax theme token '$math_token' missing from math-renderer.ts." >&2
    exit 1
  fi
done
echo "  OK: All static guards passed (WAL, theme, no imagePath leak, KV-cache split, agent-mode, dark/light hot-reload + MathJax palette, routeAutoThinking + 20K hysteresis, /auto /fast /lite /deep /max, TUI feedback)."

echo "[verify-extension] 2/5 Bundled extension parity..."
if [[ "${PAPER_TERM_SKIP_BUNDLE_PARITY:-0}" == "1" ]]; then
  echo "  SKIP: PAPER_TERM_SKIP_BUNDLE_PARITY=1."
elif [[ -f "$EXT_BUNDLED" ]]; then
  for fname in paper-term-zotero.ts math-renderer.ts mathjax-tex-svg.cjs; do
    if [[ ! -f "$ROOT_DIR/PaperTerm.app/Contents/Resources/PiExtension/$fname" ]] || ! diff -q "$ROOT_DIR/Resources/PiExtension/$fname" "$ROOT_DIR/PaperTerm.app/Contents/Resources/PiExtension/$fname" >/dev/null; then
      echo "FAIL: Bundled PaperTerm.app extension file '$fname' is missing or stale. Run PAPER_TERM_BUNDLE_ONLY=1 ./scripts/run.sh." >&2
      exit 1
    fi
  done
  echo "  OK: PaperTerm.app bundled extension + MathJax bundle match source."
else
  echo "  SKIP: PaperTerm.app not bundled yet."
fi

echo "[verify-extension] 3/5 pi RPC extension load, slash commands & agent-mode sync..."
if command -v pi >/dev/null 2>&1; then
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  ERR_LOG="$TMP_DIR/rpc_err.log"
  OUT_LOG="$TMP_DIR/rpc_out.log"
  MODE_FILE="$TMP_DIR/agent-mode.json"
  SETTINGS_FILE="$HOME/.pi/agent/settings.json"
  SETTINGS_SHA_BEFORE=""
  if [[ -f "$SETTINGS_FILE" ]]; then
    SETTINGS_SHA_BEFORE="$(shasum -a 256 "$SETTINGS_FILE" | awk '{print $1}')"
  fi

  cat >"$MODE_FILE" <<'JSON'
{"mode":"auto","thinkingLevel":"off","preferFastVisionModel":true,"autoSwitchVisionForFigures":true,"updatedAt":1735200000}
JSON

  printf '{"id":"1","type":"get_commands"}\n{"id":"2","type":"get_state"}\n' | \
    PAPER_TERM_AGENT_MODE_FILE="$MODE_FILE" \
    pi --no-session --no-extensions -e "$EXT_SRC" --mode rpc >"$OUT_LOG" 2>"$ERR_LOG"

  if [[ -s "$ERR_LOG" ]]; then
    echo "FAIL: pi reported extension load errors:" >&2
    cat "$ERR_LOG" >&2
    exit 1
  fi
  CMD_JSON="$(grep '"id":"1"' "$OUT_LOG" | head -n 1 || true)"
  STATE_JSON="$(grep '"id":"2"' "$OUT_LOG" | head -n 1 || true)"
  for cmd in '"name":"math"' '"name":"trace"' '"name":"map"' '"name":"remember"' '"name":"math-render"' '"name":"auto"' '"name":"fast"' '"name":"lite"' '"name":"deep"' '"name":"max"'; do
    if [[ "$CMD_JSON" != *"$cmd"* ]]; then
      echo "FAIL: Expected slash command $cmd missing from pi RPC get_commands output." >&2
      exit 1
    fi
  done
  if [[ "$STATE_JSON" != *'"thinkingLevel":"off"'* ]]; then
    echo "FAIL: Expected PAPER_TERM_AGENT_MODE_FILE auto mode to initialize session thinkingLevel='off', got: $STATE_JSON" >&2
    exit 1
  fi

  # Also verify auto mode with thinkingLevel: null boots cleanly to thinkingLevel='off'
  cat >"$MODE_FILE" <<'JSON'
{"mode":"auto","thinkingLevel":null,"preferFastVisionModel":true,"autoSwitchVisionForFigures":true,"updatedAt":1735200001}
JSON
  printf '{"id":"3","type":"get_state"}\n' | \
    PAPER_TERM_AGENT_MODE_FILE="$MODE_FILE" \
    pi --no-session --no-extensions -e "$EXT_SRC" --mode rpc >"$OUT_LOG" 2>"$ERR_LOG"
  if [[ -s "$ERR_LOG" ]]; then
    echo "FAIL: pi reported extension load errors for mode=auto (thinkingLevel=null):" >&2
    cat "$ERR_LOG" >&2
    exit 1
  fi
  STATE_AUTO_NULL="$(grep '"id":"3"' "$OUT_LOG" | head -n 1 || true)"
  if [[ "$STATE_AUTO_NULL" != *'"thinkingLevel":"off"'* ]]; then
    echo "FAIL: Expected PAPER_TERM_AGENT_MODE_FILE auto mode (thinkingLevel=null) to initialize session thinkingLevel='off', got: $STATE_AUTO_NULL" >&2
    exit 1
  fi

  # Also verify terminalTheme="dark" in agent-mode.json boots cleanly without mutating ~/.pi/agent/settings.json
  cat >"$MODE_FILE" <<'JSON'
{"mode":"auto","thinkingLevel":"off","preferFastVisionModel":true,"autoSwitchVisionForFigures":true,"terminalTheme":"dark","updatedAt":1735200002}
JSON
  printf '{"id":"4","type":"get_state"}\n' | \
    PAPER_TERM_AGENT_MODE_FILE="$MODE_FILE" \
    PAPER_TERM_THEME="dark" \
    pi --no-session --no-extensions -e "$EXT_SRC" --mode rpc >"$OUT_LOG" 2>"$ERR_LOG"
  if [[ -s "$ERR_LOG" ]]; then
    echo "FAIL: pi reported extension load errors for terminalTheme=dark:" >&2
    cat "$ERR_LOG" >&2
    exit 1
  fi
  STATE_DARK="$(grep '"id":"4"' "$OUT_LOG" | head -n 1 || true)"
  if [[ "$STATE_DARK" != *'"thinkingLevel":"off"'* ]]; then
    echo "FAIL: Expected terminalTheme=dark boot to initialize session thinkingLevel='off', got: $STATE_DARK" >&2
    exit 1
  fi

  if [[ -n "$SETTINGS_SHA_BEFORE" ]]; then
    SETTINGS_SHA_AFTER="$(shasum -a 256 "$SETTINGS_FILE" | awk '{print $1}')"
    if [[ "$SETTINGS_SHA_BEFORE" != "$SETTINGS_SHA_AFTER" ]]; then
      echo "FAIL: ~/.pi/agent/settings.json was mutated during extension load!" >&2
      exit 1
    fi
  fi
  echo "  OK: pi loaded extension cleanly, registered /auto /fast /lite /deep /max + reading commands, applied agent-mode.json (mode=auto + terminalTheme=dark -> thinking=off), and left ~/.pi/agent/settings.json untouched."
else
  echo "  SKIP: pi binary not installed in PATH."
fi

echo "[verify-extension] 4/5 Headless MuPDF --render-page PNG smoke..."
if [[ -x "$APP_BIN" ]]; then
  TMP_RENDER_DIR="$(mktemp -d)"
  SAMPLE_PDF="$TMP_RENDER_DIR/sample.pdf"
  OUT_PNG="$TMP_RENDER_DIR/out.png"
  RENDER_ERR="$TMP_RENDER_DIR/render_err.log"
  python3 - "$SAMPLE_PDF" <<'PY'
import sys

stream = b"0 0 0 rg 20 20 160 160 re f\n"
objs = [
    b"1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n",
    b"2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n",
    b"3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Contents 4 0 R >>\nendobj\n",
    f"4 0 obj\n<< /Length {len(stream)} >>\nstream\n".encode() + stream + b"endstream\nendobj\n",
]
buf = bytearray(b"%PDF-1.4\n")
offsets = [0]
for obj in objs:
    offsets.append(len(buf))
    buf.extend(obj)
xref_pos = len(buf)
buf.extend(f"xref\n0 {len(objs) + 1}\n".encode())
buf.extend(b"0000000000 65535 f \n")
for off in offsets[1:]:
    buf.extend(f"{off:010d} 00000 n \n".encode())
buf.extend(f"trailer\n<< /Size {len(objs) + 1} /Root 1 0 R >>\nstartxref\n{xref_pos}\n%%EOF\n".encode())

with open(sys.argv[1], "wb") as f:
    f.write(buf)
PY
  RENDER_OUT="$("$APP_BIN" --render-page "$SAMPLE_PDF" 1 "$OUT_PNG" --dpi 144 --crop 0.1,0.1,0.9,0.9 2>"$RENDER_ERR")"
  if [[ -s "$RENDER_ERR" ]]; then
    echo "FAIL: --render-page emitted stderr output:" >&2
    cat "$RENDER_ERR" >&2
    rm -rf "$TMP_RENDER_DIR"
    exit 1
  fi
  if [[ "$RENDER_OUT" != *'"ok":true'* ]] || [[ ! -s "$OUT_PNG" ]]; then
    echo "FAIL: --render-page did not produce a valid PNG: $RENDER_OUT" >&2
    rm -rf "$TMP_RENDER_DIR"
    exit 1
  fi
  PNG_SIG="$(xxd -p -l 4 "$OUT_PNG")"
  rm -rf "$TMP_RENDER_DIR"
  if [[ "$PNG_SIG" != "89504e47" ]]; then
    echo "FAIL: Output file does not have PNG magic header (got $PNG_SIG)." >&2
    exit 1
  fi
  echo "  OK: --render-page rendered valid cropped PNG ($RENDER_OUT)."
else
  echo "  SKIP: PaperTermApp binary not built yet."
fi

echo "[verify-extension] 5/5 LaTeX -> MathJax SVG -> MuPDF --render-svg-batch -> Kitty Graphics smoke..."
if [[ -x "$APP_BIN" ]] && command -v node >/dev/null 2>&1; then
  node --input-type=module - "$ROOT_DIR" "$APP_BIN" <<'NODE'
import { createRequire } from "node:module";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const [rootDir, appBin] = process.argv.slice(2);
const require = createRequire(import.meta.url);
const { renderTexToSvg } = require(join(rootDir, "Resources/PiExtension/mathjax-tex-svg.cjs"));

const workDir = mkdtempSync(join(tmpdir(), "paper_term_math_verify_"));
try {
    const attentionTex = String.raw`\mathrm{Attention}(Q,K,V)=\mathrm{softmax}\!\left(\frac{QK^\top}{\sqrt{d_k}}\right)V`;
    const ceTex = String.raw`\mathcal{L}_{\mathrm{CE}}(\theta) = -\frac{1}{N}\sum_{i=1}^N y_i \log p_\theta(y_i \mid x_i)`;
    const lightPalette = { color: "#1F2328", bgColor: "#FFFFFF", accentColor: "#D0D7DE" };
    const darkPalette = { color: "#E6EDF3", bgColor: "#0D1117", accentColor: "#30363D" };

    const eq1Light = renderTexToSvg(attentionTex, { emPx: 18, ...lightPalette });
    const eq2Light = renderTexToSvg(ceTex, { emPx: 18, ...lightPalette });
    const eq1Dark = renderTexToSvg(attentionTex, { emPx: 18, ...darkPalette });
    const eq2Dark = renderTexToSvg(ceTex, { emPx: 18, ...darkPalette });
    if (!eq1Light?.svg || !eq2Light?.svg || !eq1Dark?.svg || !eq2Dark?.svg) {
        throw new Error("MathJax renderTexToSvg returned empty SVG");
    }
    if (!eq1Light.svg.includes("#FFFFFF") || !eq1Light.svg.includes("#1F2328") || !eq1Light.svg.includes("#D0D7DE")) {
        throw new Error("Light MathJax SVG missing expected light palette (#FFFFFF / #1F2328 / #D0D7DE)");
    }
    for (const darkSvg of [eq1Dark.svg, eq2Dark.svg]) {
        if (!darkSvg.includes("#0D1117") || !darkSvg.includes("#E6EDF3") || !darkSvg.includes("#30363D")) {
            throw new Error("Dark MathJax SVG missing expected dark palette (#0D1117 / #E6EDF3 / #30363D)");
        }
        if (darkSvg.includes("#FFFFFF") || darkSvg.includes("#1F2328")) {
            throw new Error("Dark MathJax SVG unexpectedly contains light palette colors");
        }
    }

    const svg1Light = join(workDir, "eq1_light.svg");
    const svg2Light = join(workDir, "eq2_light.svg");
    const svg1Dark = join(workDir, "eq1_dark.svg");
    const svg2Dark = join(workDir, "eq2_dark.svg");
    const png1Light = join(workDir, "eq1_light.png");
    const png2Light = join(workDir, "eq2_light.png");
    const png1Dark = join(workDir, "eq1_dark.png");
    const png2Dark = join(workDir, "eq2_dark.png");
    const manifest = join(workDir, "manifest.json");
    writeFileSync(svg1Light, eq1Light.svg, "utf8");
    writeFileSync(svg2Light, eq2Light.svg, "utf8");
    writeFileSync(svg1Dark, eq1Dark.svg, "utf8");
    writeFileSync(svg2Dark, eq2Dark.svg, "utf8");
    writeFileSync(manifest, JSON.stringify([
        { svgPath: svg1Light, pngPath: png1Light, dpi: 144 },
        { svgPath: svg2Light, pngPath: png2Light, dpi: 144 },
        { svgPath: svg1Dark, pngPath: png1Dark, dpi: 144 },
        { svgPath: svg2Dark, pngPath: png2Dark, dpi: 144 },
    ]), "utf8");

    const raw = execFileSync(appBin, ["--render-svg-batch", manifest], { encoding: "utf8" }).trim();
    const results = JSON.parse(raw);
    if (!Array.isArray(results) || results.length !== 4 || !results.every((r) => r.ok)) {
        throw new Error(`--render-svg-batch failed: ${raw}`);
    }
    const pngBuffers = [png1Light, png2Light, png1Dark, png2Dark].map((p) => {
        const buf = readFileSync(p);
        if (buf.length < 100 || buf[0] !== 0x89 || buf[1] !== 0x50 || buf[2] !== 0x4e || buf[3] !== 0x47) {
            throw new Error(`Invalid PNG output at ${p}`);
        }
        return buf;
    });
    if (pngBuffers[0].equals(pngBuffers[2]) || pngBuffers[1].equals(pngBuffers[3])) {
        throw new Error("Dark and light rendered PNGs are unexpectedly identical");
    }
    console.log(
        `  OK: --render-svg-batch rendered 4 LaTeX PNGs (light: ${results[0].width}x${results[0].height}, ${results[1].width}x${results[1].height}; dark #0D1117/#E6EDF3: ${results[2].width}x${results[2].height}, ${results[3].width}x${results[3].height}).`
    );
} finally {
    rmSync(workDir, { recursive: true, force: true });
}
NODE
else
  echo "  SKIP: PaperTermApp binary or node unavailable."
fi

echo "[verify-extension] All checks passed."
