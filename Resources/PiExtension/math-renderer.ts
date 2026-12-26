import { allocateImageId, getCellDimensions, renderImage } from "@earendil-works/pi-tui";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, unlinkSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { homedir, tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

export type MathRenderMode = "image" | "unicode";
export type MathTheme = "light" | "dark";

export interface MathThemePalette {
    color: string;
    bgColor: string;
    accentColor: string;
}

const MATH_THEME_PALETTES: Record<MathTheme, MathThemePalette> = {
    light: {
        color: "#1F2328",
        bgColor: "#FFFFFF",
        accentColor: "#D0D7DE",
    },
    dark: {
        color: "#E6EDF3",
        bgColor: "#0D1117",
        accentColor: "#30363D",
    },
};

interface SvgRenderResult {
    svg: string;
    width: number;
    height: number;
    emPx: number;
}

interface CachedFormulaPng {
    base64: string;
    widthPx: number;
    heightPx: number;
    svgWidth: number;
    svgHeight: number;
    emPx: number;
}

interface BatchRenderResultItem {
    ok: boolean;
    pngPath: string;
    width: number;
    height: number;
    error?: string | null;
}

const THIS_DIR = dirname(fileURLToPath(import.meta.url));
const PREF_MODE_FILE = join(homedir(), "Library", "Application Support", "PaperTerm", "math-render-mode");

let cachedTexToSvgFn: ((latex: string, options?: Record<string, unknown>) => SvgRenderResult | null) | null | undefined;
let sessionModeOverride: MathRenderMode | null = null;
let sessionMathThemeOverride: MathTheme | null = null;
let cachedFileMode: { value: MathRenderMode | null; checkedAt: number } = { value: null, checkedAt: 0 };

const formulaPngCache = new Map<string, CachedFormulaPng>();
const failedFormulaCache = new Set<string>();
const kittyImageIdCache = new Map<string, number>();

const MAX_PNG_CACHE = 128;
const MAX_ID_CACHE = 512;

function loadTexToSvg(): ((latex: string, options?: Record<string, unknown>) => SvgRenderResult | null) | null {
    if (cachedTexToSvgFn !== undefined) {
        return cachedTexToSvgFn;
    }
    const bundlePath = join(THIS_DIR, "mathjax-tex-svg.cjs");
    if (!existsSync(bundlePath)) {
        cachedTexToSvgFn = null;
        return null;
    }
    try {
        const req = createRequire(import.meta.url);
        const mod = req(bundlePath) as { renderTexToSvg?: typeof cachedTexToSvgFn };
        cachedTexToSvgFn = typeof mod.renderTexToSvg === "function" ? mod.renderTexToSvg : null;
    } catch {
        cachedTexToSvgFn = null;
    }
    return cachedTexToSvgFn;
}

export function setSessionMathRenderMode(mode: MathRenderMode | null): void {
    sessionModeOverride = mode;
}

export function setSessionMathTheme(theme: MathTheme | null): void {
    sessionMathThemeOverride = theme;
}

export function getEffectiveMathTheme(): MathTheme {
    if (sessionMathThemeOverride) {
        return sessionMathThemeOverride;
    }
    return process.env.PAPER_TERM_THEME?.trim().toLowerCase() === "dark" ? "dark" : "light";
}

export function getMathThemePalette(theme: MathTheme = getEffectiveMathTheme()): MathThemePalette {
    return { ...MATH_THEME_PALETTES[theme] };
}

export function renderMathTexToSvg(
    latex: string,
    options?: { theme?: MathTheme; display?: boolean; emPx?: number; padX?: number; padY?: number }
): SvgRenderResult | null {
    const texToSvg = loadTexToSvg();
    if (!texToSvg) {
        return null;
    }
    const palette = getMathThemePalette(options?.theme ?? getEffectiveMathTheme());
    return texToSvg(latex, {
        display: options?.display ?? true,
        emPx: options?.emPx ?? 18,
        padX: options?.padX ?? 14,
        padY: options?.padY ?? 10,
        color: palette.color,
        bgColor: palette.bgColor,
        accentColor: palette.accentColor,
    });
}

export function getEffectiveMathRenderMode(): MathRenderMode {
    if (sessionModeOverride) {
        return sessionModeOverride;
    }
    const now = Date.now();
    if (now - cachedFileMode.checkedAt > 500) {
        let parsed: MathRenderMode | null = null;
        try {
            if (existsSync(PREF_MODE_FILE)) {
                const raw = readFileSync(PREF_MODE_FILE, "utf8").trim().toLowerCase();
                if (raw === "image" || raw === "unicode") {
                    parsed = raw;
                }
            }
        } catch {
            parsed = null;
        }
        cachedFileMode = { value: parsed, checkedAt: now };
    }
    if (cachedFileMode.value) {
        return cachedFileMode.value;
    }
    const env = process.env.PAPER_TERM_MATH_RENDER?.trim().toLowerCase();
    if (env === "unicode" || env === "off" || env === "0") {
        return "unicode";
    }
    return "image";
}

function isKittyGraphicsAvailable(): boolean {
    const proto = process.env.PI_IMAGE_PROTOCOL?.toLowerCase();
    if (proto === "none" || proto === "0") return false;
    if (proto === "kitty") return true;
    const term = process.env.TERM?.toLowerCase() ?? "";
    const termProgram = process.env.TERM_PROGRAM?.toLowerCase() ?? "";
    return (
        term.includes("ghostty") ||
        termProgram === "ghostty" ||
        termProgram === "kitty" ||
        Boolean(process.env.KITTY_WINDOW_ID) ||
        Boolean(process.env.GHOSTTY_RESOURCES_DIR)
    );
}

export function hashLatex(latex: string, theme: MathTheme = getEffectiveMathTheme()): string {
    return createHash("sha256").update(`${theme}\0${latex}`).digest("hex").slice(0, 16);
}

function getStableImageId(formulaHash: string, occurrenceIndex: number): number {
    const key = `${formulaHash}:${occurrenceIndex}`;
    const existing = kittyImageIdCache.get(key);
    if (existing !== undefined) {
        return existing;
    }
    const allocated = allocateImageId();
    kittyImageIdCache.set(key, allocated);
    if (kittyImageIdCache.size > MAX_ID_CACHE) {
        const oldest = kittyImageIdCache.keys().next().value;
        if (oldest !== undefined) kittyImageIdCache.delete(oldest);
    }
    return allocated;
}

function setCachedPng(hash: string, entry: CachedFormulaPng): void {
    formulaPngCache.delete(hash);
    formulaPngCache.set(hash, entry);
    if (formulaPngCache.size > MAX_PNG_CACHE) {
        const oldest = formulaPngCache.keys().next().value;
        if (oldest !== undefined) formulaPngCache.delete(oldest);
    }
}

function renderUncachedFormulasBatch(
    items: Array<{ hash: string; latex: string }>,
    appBinaryPath: string | null,
    theme: MathTheme
): void {
    if (items.length === 0 || !appBinaryPath || !existsSync(appBinaryPath)) {
        return;
    }
    const texToSvg = loadTexToSvg();
    if (!texToSvg) {
        return;
    }

    const workDir = join(tmpdir(), "paper_term_math");
    mkdirSync(workDir, { recursive: true });
    const stamp = `${process.pid}_${Date.now()}_${Math.random().toString(36).slice(2, 7)}`;

    const jobs: Array<{ hash: string; svgPath: string; pngPath: string; svgWidth: number; svgHeight: number; emPx: number }> = [];
    for (let i = 0; i < items.length; i++) {
        const { hash, latex } = items[i];
        if (formulaPngCache.has(hash) || failedFormulaCache.has(hash)) continue;
        try {
            const svgRes = renderMathTexToSvg(latex, { theme, display: true, emPx: 18, padX: 14, padY: 10 });
            if (!svgRes || !svgRes.svg) {
                failedFormulaCache.add(hash);
                continue;
            }
            const svgPath = join(workDir, `eq_${stamp}_${i}.svg`);
            const pngPath = join(workDir, `eq_${stamp}_${i}.png`);
            writeFileSync(svgPath, svgRes.svg, "utf8");
            jobs.push({
                hash,
                svgPath,
                pngPath,
                svgWidth: svgRes.width,
                svgHeight: svgRes.height,
                emPx: svgRes.emPx,
            });
        } catch {
            failedFormulaCache.add(hash);
        }
    }

    if (jobs.length === 0) return;

    const manifestPath = join(workDir, `manifest_${stamp}.json`);
    const cleanupPaths = [manifestPath, ...jobs.map((j) => j.svgPath), ...jobs.map((j) => j.pngPath)];

    try {
        writeFileSync(
            manifestPath,
            JSON.stringify(jobs.map((j) => ({ svgPath: j.svgPath, pngPath: j.pngPath, dpi: 144 }))),
            "utf8"
        );
        const stdout = execFileSync(appBinaryPath, ["--render-svg-batch", manifestPath], {
            encoding: "utf8",
            timeout: 10000,
            maxBuffer: 8 * 1024 * 1024,
        }).trim();
        const parsed = JSON.parse(stdout) as BatchRenderResultItem[];
        for (let i = 0; i < jobs.length; i++) {
            const job = jobs[i];
            const res = parsed[i];
            if (res?.ok && existsSync(job.pngPath)) {
                const base64 = readFileSync(job.pngPath).toString("base64");
                setCachedPng(job.hash, {
                    base64,
                    widthPx: res.width,
                    heightPx: res.height,
                    svgWidth: job.svgWidth,
                    svgHeight: job.svgHeight,
                    emPx: job.emPx,
                });
            } else {
                failedFormulaCache.add(job.hash);
            }
        }
    } catch {
        // Leave uncached so graceful fallback to Unicode LaTeX applies cleanly.
    } finally {
        for (const p of cleanupPaths) {
            try {
                if (existsSync(p)) unlinkSync(p);
            } catch {
                // Best-effort cleanup.
            }
        }
    }
}

function buildKittyMarkdownBlock(entry: CachedFormulaPng, imageId: number, availableWidth: number): string | null {
    const cellDims = getCellDimensions();
    const heightInEms = entry.svgHeight / Math.max(1, entry.emPx);
    // Match surrounding 13.5pt terminal text optical density: ~0.92 rows per em (typically 2-4 rows).
    const desiredRows = Math.max(2, Math.min(9, Math.round(heightInEms * 0.92)));
    const aspect = entry.widthPx / Math.max(1, entry.heightPx);
    const cellRatio = cellDims.heightPx / Math.max(1, cellDims.widthPx);
    const naturalCols = Math.ceil(desiredRows * cellRatio * aspect);
    const maxAllowedCols = Math.max(12, availableWidth - 4);
    const targetCols = Math.max(8, Math.min(naturalCols, maxAllowedCols));

    const rendered = renderImage(
        entry.base64,
        { widthPx: entry.widthPx, heightPx: entry.heightPx },
        {
            maxWidthCells: targetCols,
            maxHeightCells: desiredRows,
            imageId,
            moveCursor: false,
        }
    );
    if (!rendered) {
        return null;
    }

    // Wrap Kitty sequence in a backtick code span so Marked never parses `_` inside `\x1b_G` as emphasis,
    // followed by non-breaking space rows matching the image height so Markdown reserves exact vertical space.
    const imageLine = `\`  ${rendered.sequence}\``;
    const padRows = Array.from({ length: Math.max(0, rendered.rows - 1) }, () => "\u00a0");
    return padRows.length > 0 ? `${imageLine}  \n${padRows.join("  \n")}` : imageLine;
}

// MARK: - Inline Unicode Math Polish (upgrades symbols that pi-tui's built-in latex.js omits)

const EXTRA_BLACKBOARD: Record<string, string> = {
    A: "𝔸", B: "𝔹", C: "ℂ", D: "𝔻", E: "𝔼", F: "𝔽", G: "𝔾", H: "ℍ",
    I: "𝕀", J: "𝕁", K: "𝕂", L: "𝕃", M: "𝕄", N: "ℕ", O: "𝕆", P: "ℙ",
    Q: "ℚ", R: "ℝ", S: "𝕊", T: "𝕋", U: "𝕌", V: "𝕍", W: "𝕎", X: "𝕏",
    Y: "𝕐", Z: "ℤ", "1": "𝟙",
};

const MATHCAL_MAP: Record<string, string> = {
    A: "𝒜", B: "ℬ", C: "𝒞", D: "𝒟", E: "ℰ", F: "ℱ", G: "𝒢", H: "ℋ",
    I: "ℐ", J: "𝒥", K: "𝒦", L: "ℒ", M: "ℳ", N: "𝒩", O: "𝒪", P: "𝒫",
    Q: "𝒬", R: "ℛ", S: "𝒮", T: "𝒯", U: "𝒰", V: "𝒱", W: "𝒲", X: "𝒳",
    Y: "𝒴", Z: "𝒵",
};

const MATHBF_MAP: Record<string, string> = {
    A: "𝐀", B: "𝐁", C: "𝐂", D: "𝐃", E: "𝐄", F: "𝐅", G: "𝐆", H: "𝐇",
    I: "𝐈", J: "𝐉", K: "𝐊", L: "𝐋", M: "𝐌", N: "𝐍", O: "𝐎", P: "𝐏",
    Q: "𝐐", R: "𝐑", S: "𝐒", T: "𝐓", U: "𝐔", V: "𝐕", W: "𝐖", X: "𝐗",
    Y: "𝐘", Z: "𝐙",
    a: "𝐚", b: "𝐛", c: "𝐜", d: "𝐝", e: "𝐞", f: "𝐟", g: "𝐠", h: "𝐡",
    i: "𝐢", j: "𝐣", k: "𝐤", l: "𝐥", m: "𝐦", n: "𝐧", o: "𝐨", p: "𝐩",
    q: "𝐪", r: "𝐫", s: "𝐬", t: "𝐭", u: "𝐮", v: "𝐯", w: "𝐰", x: "𝐱",
    y: "𝐲", z: "𝐳",
    "0": "𝟎", "1": "𝟏", "2": "𝟐", "3": "𝟑", "4": "𝟒",
    "5": "𝟓", "6": "𝟔", "7": "𝟕", "8": "𝟖", "9": "𝟗",
};

const GREEK_SUBSCRIPTS: Record<string, string> = {
    beta: "ᵦ",
    gamma: "ᵧ",
    rho: "ᵨ",
    phi: "ᵩ",
    varphi: "ᵩ",
    chi: "ᵪ",
};

const UPPER_SUPERSCRIPTS: Record<string, string> = {
    A: "ᴬ", B: "ᴮ", D: "ᴰ", E: "ᴱ", G: "ᴳ", H: "ᴴ", I: "ᴵ", J: "ᴶ",
    K: "ᴷ", L: "ᴸ", M: "ᴹ", N: "ᴺ", O: "ᴼ", P: "ᴾ", R: "ᴿ", T: "ᵀ",
    U: "ᵁ", V: "ⱽ", W: "ᵂ",
};

export function polishLatexForUnicodeFallback(expr: string): string {
    let out = expr;
    // Blackboard bold (\mathbb{E} -> 𝔼, \mathbb{1} -> 𝟙)
    out = out.replace(/\\mathbb\{([A-Z1])\}/g, (_m, ch: string) => EXTRA_BLACKBOARD[ch] ?? _m);
    // Calligraphic (\mathcal{L} -> ℒ, \mathcal{N} -> 𝒩)
    out = out.replace(/\\mathcal\{([A-Z])\}/g, (_m, ch: string) => MATHCAL_MAP[ch] ?? _m);
    // Mathematical bold (\mathbf{W}, \bm{x}, \boldsymbol{x})
    out = out.replace(/\\(?:mathbf|bm|boldsymbol)\{([A-Za-z0-9]+)\}/g, (_m, body: string) =>
        Array.from(body, (ch) => MATHBF_MAP[ch] ?? ch).join("")
    );
    // Transpose (^\top / ^{\top} / ^T / ^{T} -> ᵀ)
    out = out.replace(/\^(?:\{\\top\}|\\top|\{T\}|T(?![A-Za-z]))/g, "ᵀ");
    // Prime & asterisk superscripts
    out = out.replace(/\^(?:\{\\prime\}|\\prime)/g, "′");
    out = out.replace(/\^(?:\{\*\}|\*)/g, "∗");
    // Single uppercase superscripts supported by Unicode modifier letters
    out = out.replace(/\^\{([ABDEGHIJKLMNOPRTUVW])\}/g, (_m, ch: string) => UPPER_SUPERSCRIPTS[ch] ?? _m);
    // Greek subscripts supported by Unicode (\beta -> ᵦ, etc.)
    out = out.replace(
        /_(?:\{\\(beta|gamma|rho|phi|varphi|chi)\}|\\(beta|gamma|rho|phi|varphi|chi)(?![A-Za-z]))/g,
        (_m, g1?: string, g2?: string) => GREEK_SUBSCRIPTS[g1 ?? g2 ?? ""] ?? _m
    );
    return out;
}

function polishInlineMathInLine(line: string): string {
    // Walk character by character so inline code spans (`...`) are never touched.
    let result = "";
    let i = 0;
    while (i < line.length) {
        if (line[i] === "`") {
            let ticks = 0;
            while (i + ticks < line.length && line[i + ticks] === "`") ticks++;
            const fence = "`".repeat(ticks);
            const closeIdx = line.indexOf(fence, i + ticks);
            if (closeIdx >= 0) {
                result += line.slice(i, closeIdx + ticks);
                i = closeIdx + ticks;
                continue;
            }
            result += line.slice(i);
            break;
        }
        if (line.startsWith("\\(", i)) {
            const closeIdx = line.indexOf("\\)", i + 2);
            if (closeIdx > i + 2) {
                const inner = line.slice(i + 2, closeIdx);
                result += `\\(${polishLatexForUnicodeFallback(inner)}\\)`;
                i = closeIdx + 2;
                continue;
            }
        }
        if (line[i] === "$" && line[i + 1] !== "$" && !/^\$\s/.test(line.slice(i))) {
            let closeIdx = i + 1;
            while (closeIdx < line.length) {
                if (line[closeIdx] === "$" && line[closeIdx - 1] !== "\\") {
                    break;
                }
                closeIdx++;
            }
            if (closeIdx < line.length && closeIdx > i + 1) {
                const inner = line.slice(i + 1, closeIdx);
                if (!inner.includes("`") && !/\s$/.test(inner) && !/^\d/.test(line.slice(closeIdx + 1))) {
                    result += `$${polishLatexForUnicodeFallback(inner)}$`;
                    i = closeIdx + 1;
                    continue;
                }
            }
        }
        result += line[i];
        i++;
    }
    return result;
}

function looksLikeStandaloneHeavyInlineFormula(inner: string): boolean {
    const trimmed = inner.trim();
    if (trimmed.length < 4) return false;
    if (/\\(?:frac|dfrac|tfrac|sum|int|iint|prod|sqrt|lim|begin|binom|overset|underset|left|right|nabla|partial|mathcal|mathbb|operatorname|text)\b/.test(trimmed)) {
        return true;
    }
    return trimmed.includes("=") && (trimmed.includes("_") || trimmed.includes("^") || trimmed.includes("\\"));
}

interface ParsedSegment {
    kind: "text" | "displayMath" | "code";
    raw: string;
    latex?: string;
}

/**
 * Splits top-level Markdown into code blocks, top-level display math blocks (safe for Kitty Graphics),
 * and regular text/list/table/blockquote blocks (polished with inline Unicode math only).
 */
export function parseTopLevelMathSegments(markdown: string): ParsedSegment[] {
    const lines = markdown.replace(/\r\n/g, "\n").split("\n");
    const segments: ParsedSegment[] = [];
    let textBuf: string[] = [];

    const flushText = () => {
        if (textBuf.length > 0) {
            segments.push({ kind: "text", raw: textBuf.join("\n") });
            textBuf = [];
        }
    };

    let i = 0;
    let inFence: { char: string; length: number } | null = null;
    let codeBuf: string[] = [];
    let inListOrQuoteContext = false;

    while (i < lines.length) {
        const line = lines[i];

        // 1. Track fenced code blocks verbatim
        if (inFence) {
            codeBuf.push(line);
            const closeMatch = new RegExp(`^ {0,3}${inFence.char}{${inFence.length},}[ \\t]*$`).exec(line);
            if (closeMatch) {
                segments.push({ kind: "code", raw: codeBuf.join("\n") });
                codeBuf = [];
                inFence = null;
            }
            i++;
            continue;
        }

        const fenceOpen = /^ {0,3}(`{3,}|~{3,})/.exec(line);
        if (fenceOpen) {
            flushText();
            inFence = { char: fenceOpen[1][0], length: fenceOpen[1].length };
            codeBuf = [line];
            inListOrQuoteContext = false;
            i++;
            continue;
        }

        const trimmed = line.trim();
        const leadingSpaces = line.length - line.trimStart().length;

        if (trimmed === "") {
            textBuf.push(line);
            inListOrQuoteContext = false;
            i++;
            continue;
        }

        // Track whether we are inside a blockquote or list item so we never inject Kitty image sequences
        // inside nested containers where pi-tui's Markdown wraps lines with wrapTextWithAnsi.
        if (/^ {0,3}>/.test(line) || /^ {0,3}(?:[-+*]|\d{1,9}[.)])[ \t]+/.test(line)) {
            inListOrQuoteContext = true;
            textBuf.push(line);
            i++;
            continue;
        }
        if (leadingSpaces >= 2 && inListOrQuoteContext) {
            textBuf.push(line);
            i++;
            continue;
        }
        if (leadingSpaces >= 4) {
            textBuf.push(line);
            i++;
            continue;
        }

        // Top-level non-list/non-quote line: check for display math delimiters
        // A. Single-line `$$ ... $$`
        const singleDollar = /^ {0,3}\$\$(.+?)\$\$[ \t]*$/.exec(line);
        if (singleDollar && singleDollar[1].trim().length > 0) {
            flushText();
            segments.push({ kind: "displayMath", raw: line, latex: singleDollar[1].trim() });
            i++;
            continue;
        }

        // B. Single-line `\[ ... \]`
        const singleBracket = /^ {0,3}\\\[(.+?)\\\][ \t]*$/.exec(line);
        if (singleBracket && singleBracket[1].trim().length > 0) {
            flushText();
            segments.push({ kind: "displayMath", raw: line, latex: singleBracket[1].trim() });
            i++;
            continue;
        }

        // C. Multi-line `$$` ... `$$`
        const openDollar = /^ {0,3}\$\$[ \t]*(.*)$/.exec(line);
        if (openDollar) {
            let endIdx = -1;
            const bodyLines: string[] = [];
            if (openDollar[1].trim().length > 0) bodyLines.push(openDollar[1]);
            for (let j = i + 1; j < lines.length; j++) {
                const closeDollar = /^(.*?)\$\$[ \t]*$/.exec(lines[j]);
                if (closeDollar) {
                    if (closeDollar[1].trim().length > 0) bodyLines.push(closeDollar[1]);
                    endIdx = j;
                    break;
                }
                bodyLines.push(lines[j]);
            }
            if (endIdx >= 0) {
                const latex = bodyLines.join("\n").trim();
                const raw = lines.slice(i, endIdx + 1).join("\n");
                if (latex.length > 0) {
                    flushText();
                    segments.push({ kind: "displayMath", raw, latex });
                    i = endIdx + 1;
                    continue;
                }
            }
        }

        // D. Multi-line `\[` ... `\]`
        const openBracket = /^ {0,3}\\\[[ \t]*(.*)$/.exec(line);
        if (openBracket) {
            let endIdx = -1;
            const bodyLines: string[] = [];
            if (openBracket[1].trim().length > 0) bodyLines.push(openBracket[1]);
            for (let j = i + 1; j < lines.length; j++) {
                const closeBracket = /^(.*?)\\\][ \t]*$/.exec(lines[j]);
                if (closeBracket) {
                    if (closeBracket[1].trim().length > 0) bodyLines.push(closeBracket[1]);
                    endIdx = j;
                    break;
                }
                bodyLines.push(lines[j]);
            }
            if (endIdx >= 0) {
                const latex = bodyLines.join("\n").trim();
                const raw = lines.slice(i, endIdx + 1).join("\n");
                if (latex.length > 0) {
                    flushText();
                    segments.push({ kind: "displayMath", raw, latex });
                    i = endIdx + 1;
                    continue;
                }
            }
        }

        // E. Standalone heavy single-line `$ ... $` paragraph (surrounded by blank lines or boundaries)
        const prevBlank = i === 0 || lines[i - 1].trim() === "";
        const nextBlank = i === lines.length - 1 || lines[i + 1].trim() === "";
        const standaloneSingle = prevBlank && nextBlank ? /^ {0,3}\$([^$\n]+)\$[ \t]*$/.exec(line) : null;
        if (standaloneSingle && looksLikeStandaloneHeavyInlineFormula(standaloneSingle[1])) {
            flushText();
            segments.push({ kind: "displayMath", raw: line, latex: standaloneSingle[1].trim() });
            i++;
            continue;
        }

        textBuf.push(line);
        i++;
    }

    if (inFence && codeBuf.length > 0) {
        segments.push({ kind: "code", raw: codeBuf.join("\n") });
    }
    flushText();
    return segments;
}

export interface TransformMathOptions {
    isStreaming: boolean;
    availableWidth: number;
    appBinaryPath: string | null;
    theme?: MathTheme;
}

/**
 * Transforms assistant Markdown for crisp math rendering in paper_term's Ghostty terminal:
 * 1. Top-level display equations (`$$...$$`, `\[...\]`, standalone heavy `$...$`) -> high-DPI TeX PNGs
 *    rendered inline via Kitty Graphics Protocol (cached by `(theme, latex)` hash; batch-rasterized in one MuPDF call).
 * 2. Inline math (`$...$`, `\(...\)`) -> upgraded Unicode blackboard/calligraphic/bold/transpose/Greek subscripts.
 * 3. Graceful fallback to polished Unicode LaTeX whenever Kitty graphics is unavailable or mode is `unicode`.
 */
export function transformAssistantMathMarkdown(markdown: string, options: TransformMathOptions): string {
    if (!markdown.includes("$") && !markdown.includes("\\[") && !markdown.includes("\\(")) {
        return markdown;
    }

    const activeTheme: MathTheme = options.theme ?? getEffectiveMathTheme();
    const segments = parseTopLevelMathSegments(markdown);
    const hasDisplayMath = segments.some((s) => s.kind === "displayMath");
    const useKittyImages =
        hasDisplayMath &&
        getEffectiveMathRenderMode() === "image" &&
        isKittyGraphicsAvailable();

    // Only spawn batch SVG->PNG rendering once streaming finishes so token streaming stays 0ms latency.
    if (useKittyImages && !options.isStreaming) {
        const uncached: Array<{ hash: string; latex: string }> = [];
        const seen = new Set<string>();
        for (const seg of segments) {
            if (seg.kind !== "displayMath" || !seg.latex) continue;
            const h = hashLatex(seg.latex, activeTheme);
            if (!seen.has(h) && !formulaPngCache.has(h) && !failedFormulaCache.has(h)) {
                seen.add(h);
                uncached.push({ hash: h, latex: seg.latex });
            }
        }
        if (uncached.length > 0) {
            renderUncachedFormulasBatch(uncached, options.appBinaryPath, activeTheme);
        }
    }

    const occurrenceByHash = new Map<string, number>();
    const outputParts: string[] = [];

    for (const seg of segments) {
        if (seg.kind === "code") {
            outputParts.push(seg.raw);
            continue;
        }
        if (seg.kind === "text") {
            const polished = seg.raw
                .split("\n")
                .map((line) => polishInlineMathInLine(line))
                .join("\n");
            outputParts.push(polished);
            continue;
        }

        // Display math block
        const latex = seg.latex ?? "";
        const h = hashLatex(latex, activeTheme);
        const occ = occurrenceByHash.get(h) ?? 0;
        occurrenceByHash.set(h, occ + 1);

        const cached = useKittyImages ? formulaPngCache.get(h) : undefined;
        if (cached) {
            const imageId = getStableImageId(h, occ);
            const kittyBlock = buildKittyMarkdownBlock(cached, imageId, options.availableWidth);
            if (kittyBlock) {
                // Guarantee isolated top-level paragraph boundaries so adjacent prose never shares an image row.
                outputParts.push(`\n${kittyBlock}\n`);
                continue;
            }
        }

        // Fallback (streaming or unicode mode or render error): polish LaTeX before pi-tui renders it.
        const polishedFallback = `$$\n${polishLatexForUnicodeFallback(latex)}\n$$`;
        outputParts.push(polishedFallback);
    }

    return outputParts.join("\n");
}
