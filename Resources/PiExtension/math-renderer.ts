import { allocateImageId, getCellDimensions, renderImage } from "@earendil-works/pi-tui";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readdirSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from "node:fs";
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
const DEFAULT_DISK_CACHE_DIR = join(homedir(), "Library", "Application Support", "PaperTerm", "cache", "math-png");
const DISK_CACHE_VERSION = 1;

let cachedTexToSvgFn: ((latex: string, options?: Record<string, unknown>) => SvgRenderResult | null) | null | undefined;
let sessionModeOverride: MathRenderMode | null = null;
let sessionMathThemeOverride: MathTheme | null = null;
let cachedFileMode: { value: MathRenderMode | null; checkedAt: number } = { value: null, checkedAt: 0 };

const formulaPngCache = new Map<string, CachedFormulaPng>();
const failedFormulaCache = new Set<string>();
const kittyImageIdCache = new Map<string, number>();
const kittyBlockCache = new Map<string, string>();
const markdownTransformCache = new Map<string, string>();
let lastVerifiedDiskCacheDir: string | null = null;
let diskWritesSincePrune = 0;

const MAX_PNG_CACHE = 128;
const MAX_FAILED_CACHE = 128;
const MAX_ID_CACHE = 512;
const MAX_KITTY_BLOCK_CACHE = 512;
const MAX_MARKDOWN_TRANSFORM_CACHE = 64;
const MAX_DISK_CACHE_ENTRIES = 500;

function getDiskCacheDir(): string | null {
    const override = process.env.PAPER_TERM_MATH_CACHE_DIR?.trim();
    if (override === "0" || override === "off" || override === "none") return null;
    return override && override.length > 0 ? override : DEFAULT_DISK_CACHE_DIR;
}

function recordFailedFormula(hash: string): void {
    failedFormulaCache.delete(hash);
    failedFormulaCache.add(hash);
    if (failedFormulaCache.size > MAX_FAILED_CACHE) {
        const oldest = failedFormulaCache.values().next().value;
        if (oldest !== undefined) failedFormulaCache.delete(oldest);
    }
}

function readFormulaFromDiskCache(hash: string): CachedFormulaPng | null {
    const dir = getDiskCacheDir();
    if (!dir) return null;
    const metaPath = join(dir, `${hash}.json`);
    const pngPath = join(dir, `${hash}.png`);
    if (!existsSync(metaPath) || !existsSync(pngPath)) return null;
    try {
        const meta = JSON.parse(readFileSync(metaPath, "utf8")) as {
            v?: number;
            widthPx?: number;
            heightPx?: number;
            svgWidth?: number;
            svgHeight?: number;
            emPx?: number;
        };
        if (
            meta.v !== DISK_CACHE_VERSION ||
            typeof meta.widthPx !== "number" ||
            typeof meta.heightPx !== "number" ||
            typeof meta.svgWidth !== "number" ||
            typeof meta.svgHeight !== "number" ||
            typeof meta.emPx !== "number"
        ) {
            return null;
        }
        const pngBuf = readFileSync(pngPath);
        if (pngBuf.length < 32 || pngBuf[0] !== 0x89 || pngBuf[1] !== 0x50 || pngBuf[2] !== 0x4e || pngBuf[3] !== 0x47) {
            return null;
        }
        const entry: CachedFormulaPng = {
            base64: pngBuf.toString("base64"),
            widthPx: meta.widthPx,
            heightPx: meta.heightPx,
            svgWidth: meta.svgWidth,
            svgHeight: meta.svgHeight,
            emPx: meta.emPx,
        };
        setCachedPng(hash, entry);
        return entry;
    } catch {
        return null;
    }
}

export function atomicWriteFileSync(targetPath: string, data: Buffer | string, encoding: BufferEncoding = "utf8"): void {
    const nonce = `${process.pid}.${Date.now()}.${Math.random().toString(36).slice(2, 8)}`;
    const tmpPath = `${targetPath}.${nonce}.tmp`;
    try {
        if (typeof data === "string") {
            writeFileSync(tmpPath, data, encoding);
        } else {
            writeFileSync(tmpPath, data);
        }
        renameSync(tmpPath, targetPath);
    } catch (err) {
        try {
            if (existsSync(tmpPath)) unlinkSync(tmpPath);
        } catch {
            // Best-effort cleanup of temp file.
        }
        throw err;
    }
}

function writeFormulaToDiskCache(hash: string, pngBytes: Buffer, entry: CachedFormulaPng): void {
    const dir = getDiskCacheDir();
    if (!dir) return;
    try {
        if (lastVerifiedDiskCacheDir !== dir || !existsSync(dir)) {
            mkdirSync(dir, { recursive: true });
            lastVerifiedDiskCacheDir = dir;
        }
        // Write PNG atomically first, then JSON sidecar atomically, so concurrent readers
        // never observe a metadata sidecar pointing at a missing or truncated PNG.
        atomicWriteFileSync(join(dir, `${hash}.png`), pngBytes);
        atomicWriteFileSync(
            join(dir, `${hash}.json`),
            JSON.stringify({
                v: DISK_CACHE_VERSION,
                widthPx: entry.widthPx,
                heightPx: entry.heightPx,
                svgWidth: entry.svgWidth,
                svgHeight: entry.svgHeight,
                emPx: entry.emPx,
            }),
            "utf8"
        );
        diskWritesSincePrune += 1;
        if (diskWritesSincePrune >= 25) {
            diskWritesSincePrune = 0;
            pruneDiskCache(dir);
        }
    } catch {
        // Disk cache is strictly opportunistic; ignore I/O errors.
    }
}

function pruneDiskCache(dir: string): void {
    try {
        const allEntries = readdirSync(dir);
        const now = Date.now();
        // Opportunistically reap abandoned .tmp files left behind by hard-killed processes (>10 min old).
        for (const f of allEntries) {
            if (!f.endsWith(".tmp")) continue;
            const p = join(dir, f);
            try {
                if (now - statSync(p).mtimeMs > 10 * 60 * 1000) unlinkSync(p);
            } catch {}
        }
        const files = allEntries.filter((f) => f.endsWith(".json"));
        if (files.length <= MAX_DISK_CACHE_ENTRIES) return;
        const stamped = files.map((f) => {
            const p = join(dir, f);
            let mtimeMs = 0;
            try {
                mtimeMs = statSync(p).mtimeMs;
            } catch {}
            return { hash: f.slice(0, -5), mtimeMs };
        });
        stamped.sort((a, b) => a.mtimeMs - b.mtimeMs);
        const toRemove = stamped.length - Math.floor(MAX_DISK_CACHE_ENTRIES * 0.85);
        for (let i = 0; i < toRemove; i++) {
            const h = stamped[i].hash;
            try {
                unlinkSync(join(dir, `${h}.json`));
            } catch {}
            try {
                unlinkSync(join(dir, `${h}.png`));
            } catch {}
        }
    } catch {
        // Best-effort pruning.
    }
}

export function prewarmMathRenderer(): boolean {
    if (getEffectiveMathRenderMode() !== "image" || !isKittyGraphicsAvailable()) {
        return false;
    }
    return loadTexToSvg() !== null;
}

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
    markdownTransformCache.clear();
}

export function setSessionMathTheme(theme: MathTheme | null): void {
    sessionMathThemeOverride = theme;
    markdownTransformCache.clear();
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
        if (readFormulaFromDiskCache(hash)) continue;
        try {
            const svgRes = renderMathTexToSvg(latex, { theme, display: true, emPx: 18, padX: 14, padY: 10 });
            if (!svgRes || !svgRes.svg) {
                recordFailedFormula(hash);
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
            recordFailedFormula(hash);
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
                const pngBytes = readFileSync(job.pngPath);
                const entry: CachedFormulaPng = {
                    base64: pngBytes.toString("base64"),
                    widthPx: res.width,
                    heightPx: res.height,
                    svgWidth: job.svgWidth,
                    svgHeight: job.svgHeight,
                    emPx: job.emPx,
                };
                setCachedPng(job.hash, entry);
                writeFormulaToDiskCache(job.hash, pngBytes, entry);
            } else {
                recordFailedFormula(job.hash);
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

function buildKittyMarkdownBlock(
    formulaHash: string,
    occurrenceIndex: number,
    entry: CachedFormulaPng,
    imageId: number,
    availableWidth: number
): string | null {
    const cellDims = getCellDimensions();
    const blockKey = `${formulaHash}:${occurrenceIndex}:${imageId}:${availableWidth}:${cellDims.widthPx}x${cellDims.heightPx}`;
    const cachedBlock = kittyBlockCache.get(blockKey);
    if (cachedBlock !== undefined) {
        return cachedBlock;
    }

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
    const block = padRows.length > 0 ? `${imageLine}  \n${padRows.join("  \n")}` : imageLine;
    kittyBlockCache.delete(blockKey);
    kittyBlockCache.set(blockKey, block);
    if (kittyBlockCache.size > MAX_KITTY_BLOCK_CACHE) {
        const oldest = kittyBlockCache.keys().next().value;
        if (oldest !== undefined) kittyBlockCache.delete(oldest);
    }
    return block;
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

export function polishLatexForUnicodeFallback(expr: string, options?: { escapeTablePipes?: boolean }): string {
    let out = expr;
    // Blackboard bold (\mathbb{E} -> 𝔼, \mathbb{1} -> 𝟙)
    out = out.replace(/\\mathbb\{([A-Z1])\}/g, (_m, ch: string) => EXTRA_BLACKBOARD[ch] ?? _m);
    // Calligraphic (\mathcal{L} -> ℒ, \mathcal{N} -> 𝒩)
    out = out.replace(/\\mathcal\{([A-Z])\}/g, (_m, ch: string) => MATHCAL_MAP[ch] ?? _m);
    // Mathematical bold (\mathbf{W}, \bm{x}, \boldsymbol{x})
    out = out.replace(/\\(?:mathbf|bm|boldsymbol)\{([A-Za-z0-9]+)\}/g, (_m, body: string) =>
        Array.from(body, (ch) => MATHBF_MAP[ch] ?? ch).join("")
    );
    // Transpose (^\top / ^{\top} / ^\mathsf{T} / ^\mathrm{T} / ^\intercal / ^T / ^{T} -> ᵀ)
    out = out.replace(
        /\^(?:\{\\(?:top|intercal|mathsf\{T\}|mathrm\{T\})\}|\\(?:top|intercal|mathsf\{T\}|mathrm\{T\})|\{T\}|T(?![A-Za-z]))/g,
        "ᵀ"
    );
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
    if (options?.escapeTablePipes && out.includes("|")) {
        // Inside GFM Markdown table rows, raw `|` splits columns before inline math runs, and `\|` gets unescaped
        // to single `|` instead of norm `‖`. Replace `\|` with Unicode `‖` and bare `|` with `\vert{}`.
        out = out.replace(/\\\|/g, "‖");
        out = out.replace(/\|/g, "\\vert{}");
    }
    return out;
}

const TABLE_DELIMITER_ROW_RE = /^ {0,3}\|?[ \t]*:?-+:?[ \t]*(?:\|[ \t]*:?-+:?[ \t]*)*\|?[ \t]*$/;

function isEscapedAt(source: string, index: number): boolean {
    let backslashes = 0;
    for (let pos = index - 1; pos >= 0 && source[pos] === "\\"; pos--) {
        backslashes++;
    }
    return backslashes % 2 === 1;
}

function findUnescapedDelimiter(source: string, delimiter: string, start: number): number {
    let idx = source.indexOf(delimiter, start);
    while (idx >= 0 && isEscapedAt(source, idx)) {
        idx = source.indexOf(delimiter, idx + delimiter.length);
    }
    return idx;
}

function isLikelyCurrencyPrefix(inner: string): boolean {
    if (!/^\d/.test(inner)) return false;
    // E.g. "$5元，当$x>0$" -> inner "5元，当", or "$10 | $O(n)$" -> inner "10 | "
    const hasCjkOutsideText =
        /[\u3400-\u9fff\u3000-\u303f\uff00-\uffef]/.test(inner.replace(/\\(?:text|mathrm|operatorname)\{[^}]*\}/g, ""));
    if (hasCjkOutsideText && /^\d+(?:[.,]\d+)?(?:\s*(?:[元万亿美刀美元欧元英镑块个次%]|USD|RMB|CNY|EUR|k|M|B))?(?:[\s，。、；：！？（(]|$)/.test(inner)) {
        return true;
    }
    if (/^\d+(?:[.,]\d+)?(?:\s*(?:USD|RMB|CNY|EUR|k|M|B|%))?\s*\|/.test(inner)) {
        return true;
    }
    return false;
}

function hasLaterInlineDollarMath(line: string, fromIndex: number): boolean {
    const nextOpen = findUnescapedDelimiter(line, "$", fromIndex);
    if (nextOpen < 0 || line[nextOpen + 1] === "$") return false;
    const nextClose = findUnescapedDelimiter(line, "$", nextOpen + 1);
    return nextClose > nextOpen + 1;
}

/**
 * Distinguishes a GFM table cell boundary `|` (depth 0 with spaces on both sides, trailing unbalanced `|`,
 * or adjacent CJK prose) from mathematical `|` inside balanced delimiters (`P(y | x)`, `\mathbb{E}[Y | X]`,
 * `\{x \in \mathbb{R} | x > 0\}`) or balanced absolute-value bars (`|x|`, `|x| + |y|`).
 */
function hasTableCellBoundaryPipe(inner: string): boolean {
    let parenDepth = 0;
    let bracketDepth = 0;
    let braceDepth = 0;
    let topLevelPipes = 0;
    let topLevelPipeHasBothSpaces = false;
    let topLevelPipeTouchesCjk = false;

    for (let idx = 0; idx < inner.length; idx++) {
        const ch = inner[idx];
        if (ch === "\\" && idx + 1 < inner.length) {
            const next = inner[idx + 1];
            if (next === "{") braceDepth++;
            else if (next === "}") braceDepth = Math.max(0, braceDepth - 1);
            // Skip escaped chars including `\|` (LaTeX norm), `\(`, `\)`, etc.
            idx++;
            continue;
        }
        if (ch === "(") parenDepth++;
        else if (ch === ")") parenDepth = Math.max(0, parenDepth - 1);
        else if (ch === "[") bracketDepth++;
        else if (ch === "]") bracketDepth = Math.max(0, bracketDepth - 1);
        else if (ch === "{") braceDepth++;
        else if (ch === "}") braceDepth = Math.max(0, braceDepth - 1);
        else if (ch === "|" && parenDepth === 0 && bracketDepth === 0 && braceDepth === 0) {
            topLevelPipes++;
            const prevCh = idx > 0 ? inner[idx - 1] : "";
            const nextCh = idx + 1 < inner.length ? inner[idx + 1] : "";
            if ((prevCh === " " || prevCh === "\t") && (nextCh === " " || nextCh === "\t" || nextCh === "")) {
                topLevelPipeHasBothSpaces = true;
            }
            const afterSlice = inner.slice(idx + 1).trimStart();
            if (/^[\u3400-\u9fff]/.test(afterSlice)) {
                topLevelPipeTouchesCjk = true;
            }
        }
    }

    if (topLevelPipes === 0) return false;
    if (topLevelPipeHasBothSpaces || topLevelPipeTouchesCjk) return true;
    // Unbalanced single trailing `|` (e.g. tight cell `| $5|$O(n)$ |` -> inner `"5|"`)
    if (topLevelPipes % 2 === 1 && /\|\s*$/.test(inner)) return true;
    return false;
}

function collectTableLineIndices(lines: string[]): Set<number> {
    const tableLines = new Set<number>();
    let i = 0;
    while (i < lines.length) {
        if (
            i + 1 < lines.length &&
            (lines[i].includes("|") || lines[i + 1].includes("|")) &&
            TABLE_DELIMITER_ROW_RE.test(lines[i + 1])
        ) {
            tableLines.add(i);
            tableLines.add(i + 1);
            let j = i + 2;
            while (j < lines.length && lines[j].trim() !== "" && lines[j].includes("|")) {
                tableLines.add(j);
                j++;
            }
            i = j;
            continue;
        }
        i++;
    }
    return tableLines;
}

export function polishInlineMathInLine(line: string, options?: { inTableRow?: boolean }): string {
    const inTableRow = Boolean(options?.inTableRow);
    // Walk character by character so inline code spans (`...`) and escaped \$ are never mangled.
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
        if (line.startsWith("\\(", i) && !isEscapedAt(line, i)) {
            const closeIdx = findUnescapedDelimiter(line, "\\)", i + 2);
            if (closeIdx > i + 2) {
                const inner = line.slice(i + 2, closeIdx);
                result += `\\(${polishLatexForUnicodeFallback(inner, { escapeTablePipes: inTableRow })}\\)`;
                i = closeIdx + 2;
                continue;
            }
        }
        if (line[i] === "$" && line[i + 1] === "$" && !isEscapedAt(line, i)) {
            const closeIdx = findUnescapedDelimiter(line, "$$", i + 2);
            if (closeIdx > i + 2) {
                const inner = line.slice(i + 2, closeIdx);
                if (!inner.includes("`")) {
                    const polished = polishLatexForUnicodeFallback(inner, { escapeTablePipes: inTableRow });
                    // If `$$...$$` starts at col 0-3 with trailing prose on the same line, emit `$...$` so
                    // downstream block-math regexes (`^ {0,3}\$\$`) never misparse the line as an unclosed block.
                    const atLeadingBlockCol = !inTableRow && /^ {0,3}$/.test(line.slice(0, i)) && line.slice(closeIdx + 2).trim().length > 0;
                    result += atLeadingBlockCol ? `$${polished}$` : `$$${polished}$$`;
                    i = closeIdx + 2;
                    continue;
                }
            }
        }
        if (line[i] === "$" && line[i + 1] !== "$" && !isEscapedAt(line, i) && !/^\$\s/.test(line.slice(i))) {
            const closeIdx = findUnescapedDelimiter(line, "$", i + 1);
            if (closeIdx > i + 1) {
                const inner = line.slice(i + 1, closeIdx);
                if (isLikelyCurrencyPrefix(inner)) {
                    // Escape bare currency `$5` when real inline math appears later on the same line
                    // so downstream pi-tui never pairs `$5` with the opening `$` of `$x>0$`.
                    result += hasLaterInlineDollarMath(line, closeIdx) ? "\\$" : "$";
                    i++;
                    continue;
                }
                const crossesTableCell = inTableRow && hasTableCellBoundaryPipe(inner);
                if (
                    !crossesTableCell &&
                    !inner.includes("`") &&
                    !/\s$/.test(inner) &&
                    !/^\d/.test(line.slice(closeIdx + 1))
                ) {
                    result += `$${polishLatexForUnicodeFallback(inner, { escapeTablePipes: inTableRow })}$`;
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
    let inTableContext = false;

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
            inTableContext = false;
            i++;
            continue;
        }

        const trimmed = line.trim();
        const leadingSpaces = line.length - line.trimStart().length;

        if (trimmed === "") {
            textBuf.push(line);
            inListOrQuoteContext = false;
            inTableContext = false;
            i++;
            continue;
        }

        // Keep Markdown table rows strictly in text segments so tables are never broken by display-math blocks.
        if (
            (i + 1 < lines.length && (line.includes("|") || lines[i + 1].includes("|")) && TABLE_DELIMITER_ROW_RE.test(lines[i + 1])) ||
            (inTableContext && line.includes("|"))
        ) {
            inTableContext = true;
            textBuf.push(line);
            i++;
            continue;
        }
        inTableContext = false;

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

        // Top-level non-list/non-quote/non-table line: check for display math delimiters
        // A. Single-line `$$ ... $$` (tolerating optional trailing sentence punctuation such as Chinese `。` or `，`)
        const singleDollar = /^ {0,3}\$\$((?:(?!\$\$).)+?)\$\$[ \t]*[。．.,;；，]?[ \t]*$/.exec(line);
        if (singleDollar && singleDollar[1].trim().length > 0) {
            flushText();
            segments.push({ kind: "displayMath", raw: line, latex: singleDollar[1].trim() });
            i++;
            continue;
        }

        // B. Single-line `\[ ... \]` (tolerating optional trailing sentence punctuation)
        const singleBracket = /^ {0,3}\\\[((?:(?!\\\]).)+?)\\\][ \t]*[。．.,;；，]?[ \t]*$/.exec(line);
        if (singleBracket && singleBracket[1].trim().length > 0) {
            flushText();
            segments.push({ kind: "displayMath", raw: line, latex: singleBracket[1].trim() });
            i++;
            continue;
        }

        // C. Multi-line `$$` ... `$$` (never trigger if `$$` already closes on the same line, and never span tables/fences)
        const openDollar = /^ {0,3}\$\$[ \t]*(.*)$/.exec(line);
        if (openDollar && !openDollar[1].includes("$$")) {
            let endIdx = -1;
            const bodyLines: string[] = [];
            if (openDollar[1].trim().length > 0) bodyLines.push(openDollar[1]);
            for (let j = i + 1; j < lines.length; j++) {
                if (/^ {0,3}(`{3,}|~{3,})/.test(lines[j]) || TABLE_DELIMITER_ROW_RE.test(lines[j])) {
                    break;
                }
                const closeDollar = /^(.*?)\$\$[ \t]*[。．.,;；，]?[ \t]*$/.exec(lines[j]);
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

        // D. Multi-line `\[` ... `\]` (never trigger if `\]` already closes on the same line, and never span tables/fences)
        const openBracket = /^ {0,3}\\\[[ \t]*(.*)$/.exec(line);
        if (openBracket && !openBracket[1].includes("\\]")) {
            let endIdx = -1;
            const bodyLines: string[] = [];
            if (openBracket[1].trim().length > 0) bodyLines.push(openBracket[1]);
            for (let j = i + 1; j < lines.length; j++) {
                if (/^ {0,3}(`{3,}|~{3,})/.test(lines[j]) || TABLE_DELIMITER_ROW_RE.test(lines[j])) {
                    break;
                }
                const closeBracket = /^(.*?)\\\][ \t]*[。．.,;；，]?[ \t]*$/.exec(lines[j]);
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
    const renderMode = getEffectiveMathRenderMode();
    const kittyAvail = renderMode === "image" && isKittyGraphicsAvailable();
    const cellDims = kittyAvail ? getCellDimensions() : null;
    const mdHash = createHash("sha1").update(markdown).digest("hex").slice(0, 16);
    const transformCacheKey = `${activeTheme}|${renderMode}|${kittyAvail ? 1 : 0}|${options.isStreaming ? 1 : 0}|${options.availableWidth}|${cellDims ? `${cellDims.widthPx}x${cellDims.heightPx}` : "0"}|${markdown.length}|${mdHash}`;
    const memoized = markdownTransformCache.get(transformCacheKey);
    if (memoized !== undefined) {
        return memoized;
    }

    const segments = parseTopLevelMathSegments(markdown);
    const hasDisplayMath = segments.some((s) => s.kind === "displayMath");
    const useKittyImages = hasDisplayMath && kittyAvail;

    // Hydrate from disk cache first (0ms MathJax, 0 subprocesses); only spawn batch SVG->PNG once streaming finishes.
    if (useKittyImages && !options.isStreaming) {
        const uncached: Array<{ hash: string; latex: string }> = [];
        const seen = new Set<string>();
        for (const seg of segments) {
            if (seg.kind !== "displayMath" || !seg.latex) continue;
            const h = hashLatex(seg.latex, activeTheme);
            if (!seen.has(h) && !formulaPngCache.has(h) && !failedFormulaCache.has(h)) {
                seen.add(h);
                if (!readFormulaFromDiskCache(h)) {
                    uncached.push({ hash: h, latex: seg.latex });
                }
            }
        }
        if (uncached.length > 0) {
            renderUncachedFormulasBatch(uncached, options.appBinaryPath, activeTheme);
        }
    }

    const occurrenceByHash = new Map<string, number>();
    const outputParts: string[] = [];
    let hadTransientMiss = false;

    for (const seg of segments) {
        if (seg.kind === "code") {
            outputParts.push(seg.raw);
            continue;
        }
        if (seg.kind === "text") {
            const rawLines = seg.raw.split("\n");
            const tableLineSet = collectTableLineIndices(rawLines);
            const polished = rawLines
                .map((line, idx) => polishInlineMathInLine(line, { inTableRow: tableLineSet.has(idx) }))
                .join("\n");
            outputParts.push(polished);
            continue;
        }

        // Display math block
        const latex = seg.latex ?? "";
        const h = hashLatex(latex, activeTheme);
        const occ = occurrenceByHash.get(h) ?? 0;
        occurrenceByHash.set(h, occ + 1);

        const cached = useKittyImages ? formulaPngCache.get(h) ?? readFormulaFromDiskCache(h) ?? undefined : undefined;
        if (cached) {
            const imageId = getStableImageId(h, occ);
            const kittyBlock = buildKittyMarkdownBlock(h, occ, cached, imageId, options.availableWidth);
            if (kittyBlock) {
                // Guarantee isolated top-level paragraph boundaries so adjacent prose never shares an image row.
                outputParts.push(`\n${kittyBlock}\n`);
                continue;
            }
        } else if (useKittyImages && !options.isStreaming && !failedFormulaCache.has(h)) {
            hadTransientMiss = true;
        }

        // Fallback (streaming or unicode mode or render error): polish LaTeX before pi-tui renders it.
        const polishedFallback = `$$\n${polishLatexForUnicodeFallback(latex)}\n$$`;
        outputParts.push(polishedFallback);
    }

    const result = outputParts.join("\n");
    if (!hadTransientMiss) {
        markdownTransformCache.delete(transformCacheKey);
        markdownTransformCache.set(transformCacheKey, result);
        if (markdownTransformCache.size > MAX_MARKDOWN_TRANSFORM_CACHE) {
            const oldest = markdownTransformCache.keys().next().value;
            if (oldest !== undefined) markdownTransformCache.delete(oldest);
        }
    }
    return result;
}
