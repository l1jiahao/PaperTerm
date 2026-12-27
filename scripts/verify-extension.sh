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

echo "[verify-extension] 1/6 Static regression guards..."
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
if grep -rnE 'setEventHandler|setCancelHandler' "$ROOT_DIR/Sources/PaperTermApp" >/dev/null 2>&1; then
  echo "FAIL: Never register DispatchSource setEventHandler/setCancelHandler inside @MainActor PaperTermApp classes (causes Swift 6 SIGTRAP on background queues). Use nonisolated AgentBridge helpers." >&2
  exit 1
fi
echo "  OK: All static guards passed (WAL, theme, no imagePath leak, KV-cache split, agent-mode, dark/light hot-reload + MathJax palette, routeAutoThinking + 20K hysteresis, /auto /fast /lite /deep /max, TUI feedback, @MainActor DispatchSource guard)."

echo "[verify-extension] 2/6 Bundled extension parity..."
if [[ "${PAPER_TERM_SKIP_BUNDLE_PARITY:-0}" == "1" ]]; then
  echo "  SKIP: PAPER_TERM_SKIP_BUNDLE_PARITY=1."
elif [[ -f "$EXT_BUNDLED" ]]; then
  for fname in paper-term-zotero.ts math-renderer.ts mathjax-tex-svg.cjs; do
    if [[ ! -f "$ROOT_DIR/PaperTerm.app/Contents/Resources/PiExtension/$fname" ]] || ! diff -q "$ROOT_DIR/Resources/PiExtension/$fname" "$ROOT_DIR/PaperTerm.app/Contents/Resources/PiExtension/$fname" >/dev/null; then
      echo "FAIL: Bundled PaperTerm.app extension file '$fname' is missing or stale. Run PAPER_TERM_BUNDLE_ONLY=1 ./scripts/run.sh." >&2
      exit 1
    fi
  done
  READONLY_ITEMS="$(find "$ROOT_DIR/PaperTerm.app" ! -perm -u+w 2>/dev/null | head -n 5 || true)"
  if [[ -n "$READONLY_ITEMS" ]]; then
    echo "FAIL: Found read-only (!u+w) files inside PaperTerm.app that break 'xattr -dr com.apple.quarantine':" >&2
    echo "$READONLY_ITEMS" >&2
    exit 1
  fi
  echo "  OK: PaperTerm.app bundled extension + MathJax bundle match source (and all bundled files are u+w)."
else
  echo "  SKIP: PaperTerm.app not bundled yet."
fi

echo "[verify-extension] 3/6 pi RPC extension load, slash commands & agent-mode sync..."
PI_VERIFY_BIN=""
if [[ -x "$ROOT_DIR/PaperTerm.app/Contents/Resources/Runtime/bin/pi" ]]; then
  PI_VERIFY_BIN="$ROOT_DIR/PaperTerm.app/Contents/Resources/Runtime/bin/pi"
elif command -v pi >/dev/null 2>&1; then
  PI_VERIFY_BIN="$(command -v pi)"
fi

if [[ -n "$PI_VERIFY_BIN" ]]; then
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  ERR_LOG="$TMP_DIR/rpc_err.log"
  OUT_LOG="$TMP_DIR/rpc_out.log"
  MODE_FILE="$TMP_DIR/agent-mode.json"
  ISOLATED_AGENT_DIR="$TMP_DIR/pi-agent"
  mkdir -p "$ISOLATED_AGENT_DIR"
  cat >"$ISOLATED_AGENT_DIR/settings.json" <<'JSON'
{"defaultProvider":"deepseek","defaultModel":"deepseek-flash"}
JSON
  SETTINGS_FILE="$HOME/.pi/agent/settings.json"
  SETTINGS_SHA_BEFORE=""
  if [[ -f "$SETTINGS_FILE" ]]; then
    SETTINGS_SHA_BEFORE="$(shasum -a 256 "$SETTINGS_FILE" | awk '{print $1}')"
  fi

  cat >"$MODE_FILE" <<'JSON'
{"mode":"auto","thinkingLevel":"off","preferFastVisionModel":true,"autoSwitchVisionForFigures":true,"updatedAt":1735200000}
JSON

  printf '{"id":"1","type":"get_commands"}\n{"id":"2","type":"get_state"}\n' | \
    DEEPSEEK_API_KEY="sk-paperterm-offline-verify-placeholder" \
    PAPER_TERM_AGENT_MODE_FILE="$MODE_FILE" \
    "$PI_VERIFY_BIN" --agent-dir "$ISOLATED_AGENT_DIR" --no-session --no-extensions -e "$EXT_SRC" --mode rpc >"$OUT_LOG" 2>"$ERR_LOG"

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
    DEEPSEEK_API_KEY="sk-paperterm-offline-verify-placeholder" \
    PAPER_TERM_AGENT_MODE_FILE="$MODE_FILE" \
    "$PI_VERIFY_BIN" --agent-dir "$ISOLATED_AGENT_DIR" --no-session --no-extensions -e "$EXT_SRC" --mode rpc >"$OUT_LOG" 2>"$ERR_LOG"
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
    DEEPSEEK_API_KEY="sk-paperterm-offline-verify-placeholder" \
    PAPER_TERM_AGENT_MODE_FILE="$MODE_FILE" \
    PAPER_TERM_THEME="dark" \
    "$PI_VERIFY_BIN" --agent-dir "$ISOLATED_AGENT_DIR" --no-session --no-extensions -e "$EXT_SRC" --mode rpc >"$OUT_LOG" 2>"$ERR_LOG"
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
  echo "  OK: pi ($PI_VERIFY_BIN) loaded extension cleanly, registered /auto /fast /lite /deep /max + reading commands, applied agent-mode.json (mode=auto + terminalTheme=dark -> thinking=off), and left ~/.pi/agent/settings.json untouched."
else
  echo "  SKIP: pi binary not found (neither bundled nor in PATH)."
fi

echo "[verify-extension] 4/6 Headless MuPDF --render-page PNG smoke..."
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

echo "[verify-extension] 5/6 LaTeX -> MathJax SVG -> MuPDF --render-svg-batch -> Kitty Graphics smoke..."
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

echo "[verify-extension] 6/6 Router CS suite, Schema v2/v1 CJK+symbol search, 600p outline coverage, delta dedup & math disk cache..."
if command -v node >/dev/null 2>&1; then
  REGR_ERR="$(mktemp)"
  if ! node --input-type=module - "$ROOT_DIR" "$APP_BIN" 2>"$REGR_ERR" <<'NODE'
import { chmodSync, existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createRequire, registerHooks } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";

const _origEmitWarning = process.emitWarning;
let DatabaseSync;
process.emitWarning = (warning, ...args) => {
    const text = typeof warning === "string" ? warning : warning?.message ?? "";
    const kind = typeof args[0] === "string" ? args[0] : args[0]?.type ?? warning?.name ?? "";
    if (kind === "ExperimentalWarning" && /SQLite/i.test(text)) return;
    return _origEmitWarning.call(process, warning, ...args);
};
try {
    DatabaseSync = createRequire(import.meta.url)("node:sqlite").DatabaseSync;
} finally {
    process.emitWarning = _origEmitWarning;
}
const execSQL = (dbPath, sql) => {
    const db = new DatabaseSync(dbPath);
    try {
        db.exec(sql);
    } finally {
        db.close();
    }
};

const [rootDir, appBin] = process.argv.slice(2);

if (typeof registerHooks !== "function") {
    console.log("  SKIP: Node registerHooks unavailable on this runtime.");
    process.exit(0);
}

registerHooks({
    resolve(specifier, context, nextResolve) {
        if (
            specifier === "typebox" ||
            specifier === "@earendil-works/pi-tui" ||
            specifier === "@earendil-works/pi-coding-agent"
        ) {
            return { url: `mock://${specifier}`, shortCircuit: true };
        }
        return nextResolve(specifier, context);
    },
    load(url, context, nextLoad) {
        if (url === "mock://typebox") {
            return {
                format: "module",
                shortCircuit: true,
                source: `export const Type = { Object: (x)=>x, Optional: (x)=>x, Array: (x)=>x, String: (x)=>x, Integer: (x)=>x, Number: (x)=>x, Boolean: (x)=>x, Union: (x)=>x, Literal: (x)=>x };`,
            };
        }
        if (url === "mock://@earendil-works/pi-tui") {
            return {
                format: "module",
                shortCircuit: true,
                source: `
                    let nextId = 1;
                    export let renderImageCalls = 0;
                    export function allocateImageId() { return nextId++; }
                    export function getCellDimensions() { return { widthPx: 9, heightPx: 18 }; }
                    export function renderImage(b64, dims, opts) {
                        renderImageCalls++;
                        return { sequence: "\\x1b_Gi=" + opts.imageId + ",len=" + b64.length + "\\x1b\\\\", rows: Math.min(opts.maxHeightCells || 3, 4) };
                    }
                `,
            };
        }
        if (url === "mock://@earendil-works/pi-coding-agent") {
            return { format: "module", shortCircuit: true, source: `export {};` };
        }
        return nextLoad(url, context);
    },
});

const extMod = await import(join(rootDir, "Resources/PiExtension/paper-term-zotero.ts"));
const mathMod = await import(join(rootDir, "Resources/PiExtension/math-renderer.ts"));
const tuiMock = await import("@earendil-works/pi-tui");

function assert(cond, msg) {
    if (!cond) throw new Error(`Regression check failed: ${msg}`);
}

// 1. routeAutoThinking() CS textbook regression suite
const routerCases = [
    ["算一下这个算法的时间复杂度和空间复杂度", {}, "high"],
    ["用主定理分析 T(n)=2T(n/2)+n", {}, "high"],
    ["手动模拟一下这段红黑树插入代码", {}, "high"],
    ["帮我走一遍 Dijkstra 算法的执行过程", {}, "high"],
    ["正确性如何保证？循环不变式是什么", {}, "high"],
    ["举个反例说明贪心不成立", {}, "high"],
    ["总结第3章和第8章的联系", {}, "high"],
    ["这个并发代码会不会出现竞态条件或死锁？", {}, "high"],
    ["Trace the pointer updates in this code", {}, "high"],
    ["What is the time complexity of this recurrence?", {}, "high"],
    ["讲讲表 8.1 的结果", {}, "high"],
    ["逐步模拟 FlashAttention 在两块 KV 上的在线 softmax 更新 (m', l', h')", {}, "high"],
    ["用矩阵维度检查公式(4.38)是否匹配", {}, "high"],
    ["进一步展开说说", { priorAssistantTurnsOnPaper: 1, isSameTopic: true }, "high"],
    ["什么是死锁？", {}, "off"],
    ["这段话啥意思？", { priorAssistantTurnsOnPaper: 1 }, "off"],
    ["这个术语怎么翻译？", { priorAssistantTurnsOnPaper: 1 }, "off"],
    ["翻到第 120 页看看栈的定义是什么", { priorAssistantTurnsOnPaper: 1 }, "off"],
    ["讲讲这句话", { snapshot: { selection: { page: 5, text: "词表 1 包含 50000 个词元" } } }, "off"],
    ["讲讲这句话", { snapshot: { selection: { page: 5, text: "链表 1 个节点占 8 字节" } } }, "off"],
    ["讲讲这句话", { snapshot: { selection: { page: 5, text: "哈希表 2 次探测" } } }, "off"],
    ["什么是死锁？", { currentThinkingLevel: "high", lastContextTokensOnPaper: 22000 }, "high"],
];
for (const [userText, overrides, expected] of routerCases) {
    const res = extMod.routeAutoThinking({
        userText,
        snapshot: overrides.snapshot ?? null,
        hasArmedImage: overrides.hasArmedImage ?? false,
        priorAssistantTurnsOnPaper: overrides.priorAssistantTurnsOnPaper ?? 0,
        lastContextTokensOnPaper: overrides.lastContextTokensOnPaper ?? 0,
        currentThinkingLevel: overrides.currentThinkingLevel ?? "off",
        isSameTopic: overrides.isSameTopic,
    });
    assert(res.thinkingLevel === expected, `Router "${userText}": expected ${expected}, got ${res.thinkingLevel} (${res.reason})`);
}

// 2. 602-page outline coverage (5 Parts + 22 Chapters + 575 deeper nodes)
const outline602 = [];
let oi = 0;
for (let part = 0; part < 5; part++) {
    const pStart = part * 120 + 1;
    const pEnd = Math.min(602, (part + 1) * 120);
    outline602.push({ order_index: oi++, level: 0, title: `第${part + 1}部分`, start_page: pStart, end_page: pEnd });
    const chCount = part === 4 ? 6 : 4;
    for (let c = 0; c < chCount; c++) {
        const cStart = pStart + Math.floor((c * (pEnd - pStart)) / chCount);
        const cEnd = pStart + Math.floor(((c + 1) * (pEnd - pStart)) / chCount);
        const chNum = part * 4 + c + 1;
        outline602.push({ order_index: oi++, level: 1, title: `第${chNum}章 主题${chNum}`, start_page: cStart, end_page: cEnd });
        for (let s = 1; s <= 5; s++) {
            const sStart = Math.min(cEnd, cStart + (s - 1) * 4);
            const sEnd = Math.min(cEnd, sStart + 3);
            outline602.push({ order_index: oi++, level: 2, title: `${chNum}.${s} 小节${s}`, start_page: sStart, end_page: sEnd });
            for (let sub = 1; sub <= 3; sub++) {
                outline602.push({ order_index: oi++, level: 3, title: `${chNum}.${s}.${sub} 细目`, start_page: sStart, end_page: sEnd });
            }
        }
    }
}
const fullMap = extMod.buildFullBookOutlineMap(outline602, { maxEntries: 72, pageCount: 602 });
assert(fullMap.some((l) => l.includes("第1章")) && fullMap.some((l) => l.includes("第10章")) && fullMap.some((l) => l.includes("第22章")), "602p outline map truncated Early/Mid/Late chapters");
const localLate = extMod.buildLocalChapterOutline(outline602, 540, 16);
assert(localLate.length >= 4 && localLate.some((l) => l.includes("◀ current")), "Local chapter subtree missing active section marker");

// 3. Schema v2 & legacy v1 search, partial-index warnings, volatile delta dedup, memory ranking & math disk cache
const workDir = mkdtempSync(join(tmpdir(), "paper_term_ext_regr_"));
const sqlLit = (s) => `'${String(s).replace(/'/g, "''")}'`;
try {
    const v2DbPath = join(workDir, "v2.sqlite");
    const v1DbPath = join(workDir, "v1.sqlite");
    const ctxPath = join(workDir, "context.json");
    const pad = "深度神经网络通过多层非线性变换自动学习数据的高层抽象表示，在计算机视觉、自然语言处理和语音识别等领域取得显著进展。".repeat(4);
    const samplePages = [
        [1, "目录\n第5章 卷积神经网络 ...... 120\n第14章 Transformer 块与自注意力 ...... 400\n第16章 扩散模型与采样 ...... 495\n" + pad],
        [2, "前言：本书系统介绍神经网络基础、优化方法、卷积、掩码、采样、CD-1 和 Q-Learning 等深度学习核心技术与理论脉络。" + pad],
        [120, "第5章 卷积神经网络。卷积操作通过可学习的卷积核在输入特征图上滑动计算局部加权和。二维卷积具有局部连接与权值共享特性，大幅减少参数量。多通道卷积将各输入通道卷积结果相加并加上偏置项。" + pad],
        [245, "第8章 FlashAttention 与自注意力优化。掩码机制用于遮蔽未来位置信息，掩码自注意力保证解码器满足因果性约束。时间复杂度 O(n log n) 与内存复杂度分析。" + pad + "\n在线 Softmax 对每个查询维护三个量：m = max s, l = sum exp(s - m), h = sum exp(s - m) v. (8.55)\n开始扫描时令 m = -inf, l = 0, h = 0，读入下标集合为 B 的键值块\nhttps://nndl.ai/"],
        [377, "参考文献\n2026 年11 月13 日 363\nWatkins C J, Dayan P, 1992. Q-Learning[J]. Machine learning, 8(3):279-292.\nMnih V, Kavukcuoglu K, Silver D, et al., 2015. Human-level control through deep Q-Learning[J]. Nature.\nLillicrap T P, Hunt J J, et al., 2016. Continuous Q-Learning control[C]// Proceedings of ICLR.\nWang Z, Schaul T, et al., 2016. Dueling Q-Learning[C]// Proceedings of ICML.\nVan Hasselt H, Guez A, Silver D, 2016. Deep Q-Learning with double Q-Learning[C]// AAAI."],
        [400, "第14章 Transformer 块由多头自注意力层、残差连接、层归一化与前馈网络组成。在对比散度算法中，CD-1 只需一步吉布斯采样即可估计梯度，CD-1 在受限玻尔兹曼机训练中非常高效。强化学习中 Q-Learning 属于异策略时序差分算法，Q-Learning 直接更新最优动作价值函数。B+ 树索引与图神经网络。" + pad],
        [495, "第16章 扩散模型与随机采样方法。扩散模型的反向生成过程通过迭代去噪采样从高斯噪声恢复数据分布。朗之万动力学采样与 DDIM 加速采样大幅减少采样步数，提升生成质量。" + pad],
        [598, "索引 584\nQ 函数（Q-Function）, 336\nQ 学习（Q-Learning）, 343, 400\n卷积（Convolution）, 120\n反向传播（Backpropagation）, 107\n扩散模型（Diffusion Model）, 495\n梯度下降（Gradient Descent）, 48\n注意力机制（Attention）, 223\n自注意力（Self-Attention）, 229\n掩码（Mask）, 245\n采样（Sampling）, 495"],
    ];
    for (let p = 20; p <= 40; p++) {
        samplePages.push([p, `第2章 机器学习基础 第${p}页。` + pad]);
    }

    const v2Sql = [
        "PRAGMA journal_mode=WAL;",
        "PRAGMA user_version = 2;",
        "CREATE TABLE papers (id TEXT PRIMARY KEY, source_kind TEXT, source_item_key TEXT, source_attachment_key TEXT, pdf_path TEXT, resolved_pdf_path TEXT, title TEXT, authors_json TEXT, authors_text TEXT, year TEXT, venue TEXT, doi TEXT, abstract_text TEXT, tags_json TEXT, tags_text TEXT, notes TEXT, page_count INTEGER, indexed_page_count INTEGER, source_version INTEGER, updated_at REAL);",
        "CREATE TABLE paper_pages (paper_id TEXT NOT NULL, page_number INTEGER NOT NULL, text TEXT NOT NULL, UNIQUE(paper_id, page_number));",
        "CREATE VIRTUAL TABLE paper_pages_fts USING fts5(paper_id UNINDEXED, page_number UNINDEXED, text, content='', content_rowid='rowid', tokenize='unicode61 remove_diacritics 2');",
        "CREATE VIRTUAL TABLE paper_pages_trigram USING fts5(paper_id UNINDEXED, page_number UNINDEXED, text, content='paper_pages', content_rowid='rowid', tokenize='trigram');",
        "CREATE VIRTUAL TABLE papers_fts USING fts5(paper_id UNINDEXED, title, authors, abstract_text, tags, notes, tokenize='unicode61');",
        "CREATE TABLE paper_outline (paper_id TEXT, order_index INTEGER, level INTEGER, title TEXT, start_page INTEGER, end_page INTEGER, PRIMARY KEY(paper_id, order_index));",
        "CREATE TABLE paper_memory (paper_id TEXT, kind TEXT, entry_key TEXT, content TEXT, page_number INTEGER, updated_at REAL, PRIMARY KEY(paper_id, kind, entry_key));",
        "INSERT INTO papers VALUES ('book1','localFile',NULL,NULL,'/tmp/nndl.pdf','/tmp/nndl.pdf','神经网络与深度学习','[]','邱锡鹏','2026','Book',NULL,'深度学习教材','[]','',NULL,602,6,0,1000);",
        ...outline602.map((n) => `INSERT INTO paper_outline VALUES ('book1',${n.order_index},${n.level},${sqlLit(n.title)},${n.start_page},${n.end_page});`),
        ...samplePages.flatMap(([pg, txt], idx) => {
            const rid = idx + 1;
            return [
                `INSERT INTO paper_pages (rowid, paper_id, page_number, text) VALUES (${rid}, 'book1', ${pg}, ${sqlLit(txt)});`,
                `INSERT INTO paper_pages_fts (rowid, paper_id, page_number, text) VALUES (${rid}, 'book1', ${pg}, ${sqlLit(extMod.cjkSpaceNormalize(txt))});`,
                `INSERT INTO paper_pages_trigram (rowid, paper_id, page_number, text) VALUES (${rid}, 'book1', ${pg}, ${sqlLit(txt)});`,
            ];
        }),
    ].join("\n");
    execSQL(v2DbPath, v2Sql);

    const v1Sql = [
        "PRAGMA journal_mode=WAL;",
        "CREATE TABLE paper_pages (paper_id TEXT, page_number INTEGER, text TEXT, PRIMARY KEY(paper_id, page_number));",
        "CREATE VIRTUAL TABLE paper_pages_fts USING fts5(paper_id UNINDEXED, page_number UNINDEXED, text, tokenize='unicode61');",
        "CREATE VIRTUAL TABLE paper_pages_trigram USING fts5(paper_id UNINDEXED, page_number UNINDEXED, text, tokenize='trigram');",
        ...samplePages.flatMap(([pg, txt]) => [
            `INSERT INTO paper_pages VALUES ('book1', ${pg}, ${sqlLit(txt)});`,
            `INSERT INTO paper_pages_fts VALUES ('book1', ${pg}, ${sqlLit(txt)});`,
            `INSERT INTO paper_pages_trigram VALUES ('book1', ${pg}, ${sqlLit(txt)});`,
        ]),
    ].join("\n");
    execSQL(v1DbPath, v1Sql);

    process.env.PAPER_TERM_LIBRARY_DB = v2DbPath;
    process.env.PAPER_TERM_CONTEXT_FILE = ctxPath;

    // Schema v2 EXPLAIN QUERY PLAN guard: assert extension source uses CROSS JOIN and SQLite drives from FTS5 index (not paper_pages scan)
    const extSourceText = readFileSync(join(rootDir, "Resources/PiExtension/paper-term-zotero.ts"), "utf8");
    const crossJoinCount = (extSourceText.match(/CROSS JOIN paper_pages\b/g) ?? []).length;
    assert(crossJoinCount >= 5, `Expected >=5 CROSS JOIN paper_pages v2 queries in paper-term-zotero.ts, found ${crossJoinCount}`);
    const planChecks = [
        [
            "v2 per-paper paper_pages_fts",
            "paper_pages_fts",
            `EXPLAIN QUERY PLAN
             SELECT p.page_number, p.text, bm25(paper_pages_fts) AS rank
             FROM paper_pages_fts
             CROSS JOIN paper_pages p ON p.rowid = paper_pages_fts.rowid
             WHERE paper_pages_fts MATCH '"卷 积"'
               AND p.paper_id = 'book1'
               AND p.page_number BETWEEN 1 AND 602
             ORDER BY rank ASC
             LIMIT 24;`,
        ],
        [
            "v2 per-paper paper_pages_trigram",
            "paper_pages_trigram",
            `EXPLAIN QUERY PLAN
             SELECT p.page_number, p.text, bm25(paper_pages_trigram) AS rank
             FROM paper_pages_trigram
             CROSS JOIN paper_pages p ON p.rowid = paper_pages_trigram.rowid
             WHERE paper_pages_trigram MATCH '"Q-Learning"'
               AND p.paper_id = 'book1'
               AND p.page_number BETWEEN 1 AND 602
             ORDER BY rank ASC
             LIMIT 24;`,
        ],
        [
            "v2 cross-library paper_pages_fts",
            "paper_pages_fts",
            `EXPLAIN QUERY PLAN
             SELECT p.id, pp.page_number, pp.text
             FROM paper_pages_fts
             CROSS JOIN paper_pages pp ON pp.rowid = paper_pages_fts.rowid
             JOIN papers p ON p.id = pp.paper_id
             WHERE paper_pages_fts MATCH '"卷 积"'
             ORDER BY bm25(paper_pages_fts) ASC
             LIMIT 20;`,
        ],
        [
            "v2 cross-library paper_pages_trigram",
            "paper_pages_trigram",
            `EXPLAIN QUERY PLAN
             SELECT p.id, pp.page_number, pp.text
             FROM paper_pages_trigram
             CROSS JOIN paper_pages pp ON pp.rowid = paper_pages_trigram.rowid
             JOIN papers p ON p.id = pp.paper_id
             WHERE paper_pages_trigram MATCH '"Q-Learning"'
             ORDER BY bm25(paper_pages_trigram) ASC
             LIMIT 20;`,
        ],
    ];
    const explainDb = new DatabaseSync(v2DbPath);
    try {
        for (const [label, ftsTable, explainSql] of planChecks) {
            const rows = explainDb.prepare(explainSql).all();
            const details = rows
                .map((row) => String(row.detail ?? "").trim())
                .filter((line) => line.length > 0 && line !== "QUERY PLAN");
            assert(
                details.length >= 2 &&
                    details[0].includes(`SCAN ${ftsTable} VIRTUAL TABLE INDEX`) &&
                    details[0].includes(":M") &&
                    details.some((d) => d.includes("USING INTEGER PRIMARY KEY (rowid=?)")) &&
                    !details.some((d) => d.includes("SCAN p ") || d.includes("SCAN pp ") || d.includes("SCAN paper_pages ") || d === "SCAN paper_pages" || d.includes("sqlite_autoindex_paper_pages")),
                `EXPLAIN QUERY PLAN failed for ${label}: ${JSON.stringify(details)}`
            );
        }
    } finally {
        explainDb.close();
    }

    const hConv = extMod.searchPagesInSQLite("book1", "卷积", undefined, undefined, 5);
    assert(hConv[0]?.page_number === 120 && hConv[0].snippet.length >= 120 && hConv[0].snippet.includes("[卷积]"), "v2 卷积 ranking/snippet failed");
    assert(extMod.searchPagesInSQLite("book1", "掩码", undefined, undefined, 5)[0]?.page_number === 245, "v2 掩码 failed");
    assert(extMod.searchPagesInSQLite("book1", "采样", 470, 520, 5)[0]?.page_number === 495, "v2 scoped 采样 failed");
    assert(extMod.searchPagesInSQLite("book1", "Transformer块", undefined, undefined, 5).some((h) => h.page_number === 400), "v2 Transformer块 failed");
    assert(extMod.searchPagesInSQLite("book1", "CD-1", undefined, undefined, 5)[0]?.page_number === 400, "v2 CD-1 failed");
    assert(extMod.searchPagesInSQLite("book1", "Q-Learning", undefined, undefined, 5)[0]?.page_number === 400, "v2 Q-Learning failed (must demote References p.377 and Index p.598)");
    assert(extMod.isLikelyIndexPage(samplePages.find(([pg]) => pg === 598)[1]), "isLikelyIndexPage failed on p.598");
    assert(extMod.isLikelyReferencesPage(samplePages.find(([pg]) => pg === 377)[1]), "isLikelyReferencesPage failed on p.377");
    assert(!extMod.isLikelyIndexPage(samplePages.find(([pg]) => pg === 400)[1]) && !extMod.isLikelyReferencesPage(samplePages.find(([pg]) => pg === 400)[1]), "Back-matter detector false positive on body page p.400");
    // Legitimate CS chapter pages whose running header is "124 索引", "14 Index", or "88 References" must NOT be false-demoted
    assert(!extMod.isLikelyIndexPage("124 索引\nB+树索引支持高效的范围查询，将叶子节点通过双向指针串联。"), "False positive: DB chapter header '124 索引' was misclassified as back-of-book Index");
    assert(!extMod.isLikelyIndexPage("14 Index\nDatabase index structures speed up point lookups and range scans."), "False positive: CS chapter header '14 Index' was misclassified as back-of-book Index");
    assert(!extMod.isLikelyReferencesPage("88 References\nIn Rust, references allow you to borrow a value without taking ownership."), "False positive: Rust chapter header '88 References' was misclassified as Bibliography");
    // Citation/author/year queries must exempt References pages from demotion
    assert(extMod.isCitationOrAuthorQuery("Watkins 1992") && extMod.isCitationOrAuthorQuery("Dao et al.") && !extMod.isCitationOrAuthorQuery("Q-Learning"), "isCitationOrAuthorQuery classification failed");
    assert(extMod.searchPagesInSQLite("book1", "Watkins 1992", undefined, undefined, 5)[0]?.page_number === 377, "Citation query 'Watkins 1992' should find References p.377");
    assert(extMod.searchPagesInSQLite("book1", "O(n log n)", undefined, undefined, 5)[0]?.page_number === 245, "v2 O(n log n) failed");
    assert(extMod.searchPagesInSQLite("book1", "B+树", undefined, undefined, 5)[0]?.page_number === 400, "v2 B+树 failed");

    process.env.PAPER_TERM_LIBRARY_DB = v1DbPath;
    assert(extMod.searchPagesInSQLite("book1", "卷积", undefined, undefined, 5)[0]?.page_number === 120, "v1 TF-ranked 卷积 failed");
    assert(extMod.searchPagesInSQLite("book1", "Transformer块", undefined, undefined, 5).some((h) => h.page_number === 400), "v1 Transformer块 failed");

    process.env.PAPER_TERM_LIBRARY_DB = v2DbPath;
    const handlers = new Map();
    const tools = new Map();
    let curThinking = "off";
    extMod.default({
        on(ev, fn) { handlers.set(ev, fn); },
        registerTool(t) { tools.set(t.name, t); },
        registerCommand() {},
        registerMarkdownTransformer() {},
        getThinkingLevel: () => curThinking,
        setThinkingLevel: (l) => { curThinking = l; },
        setModel: async () => true,
        sendUserMessage() {},
    });

    writeFileSync(ctxPath, JSON.stringify({
        pdfPath: "/tmp/nndl.pdf",
        documentTitle: "神经网络与深度学习",
        currentPage: 495,
        pageCount: 602,
        indexedPageCount: 6,
        paperID: "book1",
        outlinePreview: ["第1部分 (pp.1-120)", "第2部分 (pp.121-240)"],
        currentPageExcerpt: "第16章 扩散模型与随机采样方法。".repeat(120),
    }));

    await handlers.get("session_start")({}, { hasUI: false });
    const r1 = await handlers.get("before_agent_start")({ messageType: "user", prompt: "讲讲这页的扩散模型采样", systemPrompt: "BASE" }, { hasUI: false });
    assert(r1.systemPrompt.includes("第22章"), "Static prompt missing late chapter 22");
    assert(r1.message.content.includes("Index Coverage: 6/602"), "Volatile context missing partial Index Coverage");
    assert(r1.message.content.includes("Active Chapter Subtree:"), "Volatile context missing Active Chapter Subtree");

    const r2 = await handlers.get("before_agent_start")({ messageType: "user", prompt: "DDIM 在这里怎么加速的？", systemPrompt: "BASE" }, { hasUI: false });
    assert(r2.systemPrompt === r1.systemPrompt, "systemPrompt mutated between turns");
    assert(r2.message.content.includes("unchanged from earlier turn") && r2.message.content.length < r1.message.content.length * 0.4, "Turn 2 volatile context delta dedup failed");

    await handlers.get("session_compact")({}, { hasUI: false });
    const r3 = await handlers.get("before_agent_start")({ messageType: "user", prompt: "继续讲", systemPrompt: "BASE" }, { hasUI: false });
    assert(!r3.message.content.includes("Current Page Text (p.495): (unchanged"), "session_compact did not reset delta dedup");

    const psRes = await tools.get("paper_search").execute("c1", { query: "卷积" });
    assert(psRes.content[0].text.includes("Partial Index Warning: 6/602"), "paper_search missing partial warning when hits > 0");
    const psBatch = await tools.get("paper_search").execute("c1b", { queries: ["卷积", "CD-1", "扩散模型", "Q-Learning"] });
    assert(
        psBatch.details.batch === true &&
            psBatch.details.queryCount === 4 &&
            psBatch.details.perQueryHits.every((q) => q.hits >= 1) &&
            psBatch.details.perQueryHits[3].pages[0] === 400 &&
            psBatch.content[0].text.includes("### [1]") &&
            psBatch.content[0].text.includes("### [4]"),
        "paper_search batch queries failed"
    );
    assert(
        r1.systemPrompt.includes("paper_search(queries: [...])") && r1.systemPrompt.includes("paper_read_pages(ranges: [...])"),
        "Static Reading Companion Protocol missing batch lookup guidance"
    );
    const prMiss = await tools.get("paper_read_pages").execute("c2", { startPage: 300, endPage: 302 });
    assert(prMiss.content[0].text.includes("background indexing is in progress") && !prMiss.content[0].text.includes("Open the PDF"), "paper_read_pages bad unindexed message");
    const prPartial = await tools.get("paper_read_pages").execute("c2b", { startPage: 120, endPage: 122 });
    assert(prPartial.content[0].text.includes("Partial Read: requested pages 121, 122") && prPartial.content[0].text.includes("pp."), "paper_read_pages partial read header/span missing");

    // Multi-range & explicit `pages` batching in paper_read_pages + 12-page cap
    const prRanges = await tools.get("paper_read_pages").execute("c2c", {
        ranges: [
            { startPage: 20, endPage: 21 },
            { startPage: 120, endPage: 120 },
            { startPage: 495, endPage: 495 },
        ],
    });
    assert(
        JSON.stringify(prRanges.details.pages) === JSON.stringify([20, 21, 120, 495]) &&
            prRanges.content[0].text.includes("Page 20") &&
            prRanges.content[0].text.includes("Page 495"),
        `paper_read_pages multi-range batch failed: ${JSON.stringify(prRanges.details)}`
    );
    const prPages = await tools.get("paper_read_pages").execute("c2d", { pages: [495, 22, 120, 22, 245] });
    assert(JSON.stringify(prPages.details.pages) === JSON.stringify([22, 120, 245, 495]), "paper_read_pages explicit pages dedup/order failed");
    const prCap = await tools.get("paper_read_pages").execute("c2e", { pages: Array.from({ length: 16 }, (_, i) => 20 + i) });
    assert(prCap.details.pages.length === 12, `paper_read_pages batch cap expected 12, got ${prCap.details.pages.length}`);
    // Consistent out-of-range handling across `startPage`, `ranges`, and `pages` (never silently clamp to last page)
    const prOorSingle = await tools.get("paper_read_pages").execute("c2_oor1", { startPage: 999 });
    const prOorPages = await tools.get("paper_read_pages").execute("c2_oor2", { pages: [999] });
    const prOorRanges = await tools.get("paper_read_pages").execute("c2_oor3", { ranges: [{ startPage: 999, endPage: 1002 }] });
    assert(
        prOorSingle.details.outOfRange === true &&
            prOorPages.details.outOfRange === true &&
            prOorRanges.details.outOfRange === true &&
            prOorPages.content[0].text.includes("out of range"),
        `paper_read_pages out-of-range handling inconsistent: single=${JSON.stringify(prOorSingle.details)} pages=${JSON.stringify(prOorPages.details)}`
    );

    // Zero-vision-waste `--extract-text` unindexed fallback in paper_read_pages (merges SQLite + CLI in exact order)
    const dummyPdf = join(workDir, "live_book.pdf");
    writeFileSync(dummyPdf, "%PDF-1.4\n%%EOF\n");
    const mockCli = join(workDir, "mock_paper_term_cli.sh");
    writeFileSync(
        mockCli,
        [
            "#!/usr/bin/env bash",
            'if [[ "$1" == "--extract-text" ]]; then',
            '  START="$3"; END="${4:-$3}"',
            '  node -e \'const s=+process.argv[1],e=+process.argv[2];const pages=[];for(let p=s;p<=e;p++)pages.push({page:p,text:"[CLI extracted p."+p+"] 反向传播与链式法则推导"});console.log(JSON.stringify({pageCount:602,pages}));\' "$START" "$END"',
            "  exit 0",
            "fi",
            "exit 1",
        ].join("\n")
    );
    chmodSync(mockCli, 0o755);
    const prevAppBinEnv = process.env.PAPER_TERM_APP_BIN;
    try {
        execSQL(
            v2DbPath,
            `INSERT INTO papers VALUES ('book_cli','localFile',NULL,NULL,${sqlLit(dummyPdf)},${sqlLit(dummyPdf)},'冷启动教材','[]','测试','2026','Book',NULL,'','[]','',NULL,602,1,0,1001);\nINSERT INTO paper_pages (paper_id, page_number, text) VALUES ('book_cli', 120, '[SQLite indexed p.120] 第5章 卷积操作定义');`
        );
        process.env.PAPER_TERM_APP_BIN = mockCli;
        const prCli = await tools.get("paper_read_pages").execute("c2f", { paperId: "book_cli", startPage: 120, endPage: 122 });
        assert(
            JSON.stringify(prCli.details.pages) === JSON.stringify([120, 121, 122]) &&
                JSON.stringify(prCli.details.extractedOnTheFly) === JSON.stringify([121, 122]) &&
                !prCli.content[0].text.includes("Partial Read") &&
                prCli.content[0].text.indexOf("Page 120") < prCli.content[0].text.indexOf("Page 121") &&
                prCli.content[0].text.indexOf("Page 121") < prCli.content[0].text.indexOf("Page 122") &&
                prCli.content[0].text.includes("[CLI extracted p.121]"),
            `paper_read_pages --extract-text fallback failed: ${prCli.content[0].text}`
        );
    } finally {
        if (prevAppBinEnv === undefined) delete process.env.PAPER_TERM_APP_BIN;
        else process.env.PAPER_TERM_APP_BIN = prevAppBinEnv;
    }

    // Cross-page continuity: explicit adjacentPageContext delta dedup + smart SQLite prev-page tail fallback
    assert(!extMod.needsBackwardContinuity("第8章 注意力机制\n本章介绍注意力。"), "Chapter opener must not trigger backward continuity");
    assert(extMod.needsBackwardContinuity("8.5 优化\n2026 年11 月13 日 232\n后，先求出新的最大分数 m' = max(m, s). (8.56)"), "Mid-sentence continuation on p.246 must trigger backward continuity");
    assert(extMod.needsBackwardContinuity("8.5 优化\n结合公式(8.55)可得新更新式。"), "Unresolved equation reference must trigger backward continuity");

    writeFileSync(ctxPath, JSON.stringify({
        pdfPath: "/tmp/nndl.pdf",
        documentTitle: "神经网络与深度学习",
        currentPage: 246,
        pageCount: 602,
        indexedPageCount: 602,
        paperID: "book1",
        currentPageExcerpt: "8.5 FlashAttention\n2026 年11 月13 日 232\n后，先求出新的最大分数 m' = max(m, s). (8.56)\n继续推导。",
        adjacentPageContext: "Previous p.245 tail: m = max s, l = sum exp, h = sum exp v. (8.55)",
    }));
    const rAdj1 = await handlers.get("before_agent_start")({ messageType: "user", prompt: "展开说说式(8.56)", systemPrompt: "BASE" }, { hasUI: false });
    assert(rAdj1.message.content.includes("Adjacent Page Context (around p.246):") && rAdj1.message.content.includes("(8.55)"), "Explicit adjacentPageContext injection failed");
    const rAdj2 = await handlers.get("before_agent_start")({ messageType: "user", prompt: "为什么缩放因子是 exp(m-m')？", systemPrompt: "BASE" }, { hasUI: false });
    assert(rAdj2.systemPrompt === rAdj1.systemPrompt, "systemPrompt mutated on adjacent Turn 2");
    assert(rAdj2.message.content.includes("Adjacent Page Context (around p.246): (unchanged from earlier turn)."), "Turn-2 delta dedup for adjacentPageContext failed");

    // Smart SQLite Continuity Fallback when snapshot.adjacentPageContext is omitted (M2 p.246 -> p.245 tail)
    await handlers.get("session_compact")({}, { hasUI: false });
    writeFileSync(ctxPath, JSON.stringify({
        pdfPath: "/tmp/nndl.pdf",
        documentTitle: "神经网络与深度学习",
        currentPage: 246,
        pageCount: 602,
        indexedPageCount: 602,
        paperID: "book1",
        currentPageExcerpt: "8.5 FlashAttention\n2026 年11 月13 日 232\n后，先求出新的最大分数 m' = max(m, s). (8.56)\n旧的 l 和 h 是以 m 为基准累加的。",
    }));
    const rCont1 = await handlers.get("before_agent_start")({ messageType: "user", prompt: "把式(8.55)到(8.56)的衔接讲清楚", systemPrompt: "BASE" }, { hasUI: false });
    assert(
        rCont1.message.content.includes("Previous Page Continuity Tail (p.245):") &&
            rCont1.message.content.includes("(8.55)") &&
            !rCont1.message.content.includes("https://nndl.ai/"),
        `Smart SQLite continuity fallback failed: ${rCont1.message.content}`
    );
    const rCont2 = await handlers.get("before_agent_start")({ messageType: "user", prompt: "这里 l' 怎么更新？", systemPrompt: "BASE" }, { hasUI: false });
    assert(rCont2.message.content.includes("Previous Page Continuity Tail (p.245): (unchanged from earlier turn)."), "Turn-2 delta dedup for SQLite continuity tail failed");
    // Restore p.495 context for subsequent checks
    writeFileSync(ctxPath, JSON.stringify({
        pdfPath: "/tmp/nndl.pdf",
        documentTitle: "神经网络与深度学习",
        currentPage: 495,
        pageCount: 602,
        indexedPageCount: 6,
        paperID: "book1",
        outlinePreview: ["第1部分 (pp.1-120)", "第2部分 (pp.121-240)"],
        currentPageExcerpt: "第16章 扩散模型与随机采样方法。".repeat(120),
    }));

    const poRes = await tools.get("paper_outline").execute("c3", {});
    assert(poRes.content[0].text.includes("第22章") && poRes.content[0].text.includes("sub"), "paper_outline truncated late chapters");

    await tools.get("paper_memory_save").execute("m1", { kind: "glossary", key: "DDIM", content: "Denoising Diffusion Implicit Models", page: 495 });
    await tools.get("paper_memory_save").execute("m2", { kind: "glossary", key: "ddim", content: "Denoising Diffusion Implicit Models (updated)", page: 495 });
    const mgRes = await tools.get("paper_memory_get").execute("m3", { query: "ddim" });
    assert(mgRes.details.count === 1 && mgRes.content[0].text.includes("(updated)"), "Case-insensitive memory dedup failed");
    const lsRes = await tools.get("library_search").execute("l1", { query: "卷积" });
    assert(lsRes.details.count >= 1 && lsRes.content[0].text.includes("神经网络与深度学习"), "library_search v2 CJK failed");

    const manyMems = [
        { kind: "glossary", entry_key: "alpha", content: "learning rate hyperparam", page_number: 18, updated_at: 10 },
        ...Array.from({ length: 24 }, (_, i) => ({ kind: "note", entry_key: `n${i}`, content: `misc note ${i}`, page_number: 100 + i, updated_at: 1000 + i })),
    ];
    assert(extMod.rankMemoriesForTurn(manyMems, { userText: "这里的 alpha 是什么？", anchorPage: 495, limit: 14 })[0].entry_key === "alpha", "Memory relevance ranking failed");
    // Verify M2 same-chapter 7-page follow-up (p.239 -> p.246) escalates to `high` under auto mode, while casual lookup stays `off`
    const modePath = join(workDir, "agent-mode.json");
    writeFileSync(modePath, JSON.stringify({ mode: "auto", thinkingLevel: "off", preferFastVisionModel: false, autoSwitchVisionForFigures: true, updatedAt: 1735200999 }));
    process.env.PAPER_TERM_AGENT_MODE_FILE = modePath;
    curThinking = "off";
    writeFileSync(ctxPath, JSON.stringify({
        pdfPath: "/tmp/nndl.pdf",
        documentTitle: "神经网络与深度学习",
        currentPage: 239,
        pageCount: 602,
        indexedPageCount: 602,
        paperID: "book1",
        currentSectionPath: ["第2部分", "第8章 注意力机制", "8.5 FlashAttention"],
        currentPageExcerpt: "FlashAttention 分块计算说明。",
    }));
    await handlers.get("session_start")({}, { hasUI: false });
    await handlers.get("before_agent_start")({ messageType: "user", prompt: "什么是 FlashAttention？", systemPrompt: "BASE" }, { hasUI: false });
    assert(curThinking === "off", `Expected p.239 overview to stay off, got ${curThinking}`);
    await handlers.get("agent_end")({ messages: [{ role: "assistant", stopReason: "endTurn", usage: { input: 2000, cacheRead: 0 } }] }, { hasUI: false });
    writeFileSync(ctxPath, JSON.stringify({
        pdfPath: "/tmp/nndl.pdf",
        documentTitle: "神经网络与深度学习",
        currentPage: 246,
        pageCount: 602,
        indexedPageCount: 602,
        paperID: "book1",
        currentSectionPath: ["第2部分", "第8章 注意力机制", "8.5 FlashAttention"],
        currentPageExcerpt: "FlashAttention 在线 softmax 续页推导。",
    }));
    await handlers.get("before_agent_start")({ messageType: "user", prompt: "进一步展开说说", systemPrompt: "BASE" }, { hasUI: false });
    assert(curThinking === "high", `Expected p.239 -> p.246 same-section follow-up to escalate to high, got ${curThinking}`);
    await handlers.get("session_shutdown")({}, { hasUI: false });
    delete process.env.PAPER_TERM_AGENT_MODE_FILE;

    // Atomic disk write & CJK inline/display/table math hardening
    const atomicTestPath = join(workDir, "atomic_sidecar.json");
    mathMod.atomicWriteFileSync(atomicTestPath, JSON.stringify({ ok: true, seq: 1 }));
    mathMod.atomicWriteFileSync(atomicTestPath, JSON.stringify({ ok: true, seq: 2 }));
    assert(JSON.parse(readFileSync(atomicTestPath, "utf8")).seq === 2, "atomicWriteFileSync overwrite failed");
    assert(!readdirSync(workDir).some((f) => f.startsWith("atomic_sidecar.json.") && f.endsWith(".tmp")), "atomicWriteFileSync leaked .tmp file");

    mathMod.setSessionMathRenderMode("unicode");
    const cjkInlineIn = "当$x>0$时，函数$\\mathbf{W}^\\top \\mathbf{x} + b$单调递增；见式$(8.55)$，其中$\\mathcal{L}(\\theta)=\\mathbb{E}[x]$。";
    const cjkInlineOut = mathMod.transformAssistantMathMarkdown(cjkInlineIn, { isStreaming: false, availableWidth: 100, appBinaryPath: null, theme: "light" });
    assert(
        cjkInlineOut.includes("当$x>0$时，函数$𝐖ᵀ 𝐱 + b$单调递增；见式$(8.55)$，其中$ℒ(\\theta)=𝔼[x]$。"),
        `CJK inline math mangled punctuation/symbols: ${cjkInlineOut}`
    );
    const currencyIn = "成本$5元，当$x>0$时输出$\\mathbf{y}$；转义\\$10后接$y>1$。";
    const currencyOut = mathMod.transformAssistantMathMarkdown(currencyIn, { isStreaming: false, availableWidth: 100, appBinaryPath: null, theme: "light" });
    assert(currencyOut.includes("成本\\$5元，当$x>0$时输出$𝐲$") && currencyOut.includes("\\$10后接$y>1$"), `Currency + CJK math failed: ${currencyOut}`);

    const cjkDisplaySegs = mathMod.parseTopLevelMathSegments("$$E = mc^2$$。\n\n下一段说明$x>0$。\n\n$$a = b$$");
    assert(
        cjkDisplaySegs.filter((s) => s.kind === "displayMath").length === 2 &&
            cjkDisplaySegs.some((s) => s.kind === "text" && s.raw.includes("下一段说明")),
        "Trailing CJK punctuation after $$ swallowed middle prose"
    );
    const multiInlineDollarSegs = mathMod.parseTopLevelMathSegments("$$x>0$$ 与 $$\\mathbf{W}^\\top x > 0$$ 均成立。\n\n$$a=b$$");
    assert(
        multiInlineDollarSegs.filter((s) => s.kind === "displayMath").length === 1 &&
            multiInlineDollarSegs.some((s) => s.kind === "text" && s.raw.includes("均成立")),
        "Inline double-dollar prose line misparsed as multi-line displayMath"
    );
    const cjkTableIn = "| 算法 | 复杂度 | 表达式 |\n|---|---|---|\n| 归并 | $O(n\\log n)$ | $|x|$ 与 $\\|x\\|_2$ |\n| 矩阵 | $O(d^2)$ | $\\mathbf{W}^\\top \\mathbf{x}$ |\n| 条件概率 | $O(1)$ | $P(y | x)$ 与 $\\mathbb{E}[Y | X]$ |\n| 集合 | $O(n)$ | $\\{x \\in \\mathbb{R} | x > 0\\}$ |\n| 费用 | $5 | $x > 0$ 与 $\\Vert x \\Vert_2$ 与 $P(y \\mid x)$ |";
    const cjkTableSegs = mathMod.parseTopLevelMathSegments(cjkTableIn);
    assert(cjkTableSegs.every((s) => s.kind === "text"), "Markdown table rows must never be split into displayMath");
    const cjkTableOut = mathMod.transformAssistantMathMarkdown(cjkTableIn, { isStreaming: false, availableWidth: 100, appBinaryPath: null, theme: "light" });
    assert(
        cjkTableOut.includes("| 归并 | $O(n\\log n)$ | $\\vert{}x\\vert{}$ 与 $‖x‖_2$ |") &&
            cjkTableOut.includes("| 矩阵 | $O(d^2)$ | $𝐖ᵀ 𝐱$ |") &&
            cjkTableOut.includes("| 条件概率 | $O(1)$ | $P(y \\vert{} x)$ 与 $𝔼[Y \\vert{} X]$ |") &&
            cjkTableOut.includes("| 集合 | $O(n)$ | $\\{x \\in ℝ \\vert{} x > 0\\}$ |") &&
            cjkTableOut.includes("| 费用 | \\$5 | $x > 0$ 与 $\\Vert x \\Vert_2$ 与 $P(y \\mid x)$ |"),
        `Markdown table inline math pipe-escaping failed: ${cjkTableOut}`
    );

    if (appBin && existsSync(appBin)) {
        const mathCacheDir = join(workDir, "math_cache");
        process.env.PAPER_TERM_MATH_CACHE_DIR = mathCacheDir;
        process.env.PI_IMAGE_PROTOCOL = "kitty";
        mathMod.setSessionMathRenderMode("image");
        const md = "递推式：\n\n$$\nT(n) = 2T(n/2) + \\Theta(n)\n$$\n\n结论为 $O(n \\log n)$。";
        const out1 = mathMod.transformAssistantMathMarkdown(md, { isStreaming: false, availableWidth: 100, appBinaryPath: appBin, theme: "light" });
        const callsAfter1 = tuiMock.renderImageCalls;
        assert(callsAfter1 >= 1 && out1.includes("\x1b_Gi="), "Initial Kitty math render failed");
        const out2 = mathMod.transformAssistantMathMarkdown(md, { isStreaming: false, availableWidth: 100, appBinaryPath: appBin, theme: "light" });
        assert(out1 === out2 && tuiMock.renderImageCalls === callsAfter1, "Math repaint memoization failed");
        const outDark = mathMod.transformAssistantMathMarkdown(md, { isStreaming: false, availableWidth: 100, appBinaryPath: appBin, theme: "dark" });
        assert(out1 !== outDark && outDark.includes("\x1b_Gi=") && tuiMock.renderImageCalls === callsAfter1 + 1, "Math dark/light isolation failed");
        const hLight = mathMod.hashLatex("T(n) = 2T(n/2) + \\Theta(n)", "light");
        const hDark = mathMod.hashLatex("T(n) = 2T(n/2) + \\Theta(n)", "dark");
        assert(hLight !== hDark && existsSync(join(mathCacheDir, `${hLight}.png`)) && existsSync(join(mathCacheDir, `${hDark}.png`)), "Math disk cache files missing");
        assert(!readdirSync(mathCacheDir).some((f) => f.endsWith(".tmp")), "Atomic math disk cache left stray .tmp files");
    }

    console.log(`  OK: Router (${routerCases.length}/${routerCases.length}), 602p outline (${fullMap.length} lines + local subtree), Schema v2 EXPLAIN QUERY PLAN (4/4 CROSS JOIN FTS5 index scans), Schema v2/v1 CJK+symbol search + Index/References demotion + batch queries, multi-range & --extract-text fallback, cross-page continuity + Turn-2 delta dedup (${r1.message.content.length} -> ${r2.message.content.length} chars), memory dedup+ranking, CJK/table math hardening & atomic Light+Dark math disk cache all passed.`);
} finally {
    extMod.closeLibraryDB();
    rmSync(workDir, { recursive: true, force: true });
}
NODE
  then
    echo "FAIL: Step 6/6 regression suite failed:" >&2
    cat "$REGR_ERR" >&2
    rm -f "$REGR_ERR"
    exit 1
  fi
  if [[ -s "$REGR_ERR" ]]; then
    echo "FAIL: Regression suite emitted unexpected stderr (check node:sqlite warning suppression):" >&2
    cat "$REGR_ERR" >&2
    rm -f "$REGR_ERR"
    exit 1
  fi
  rm -f "$REGR_ERR"
else
  echo "  SKIP: node unavailable."
fi

echo "[verify-extension] All checks passed."
