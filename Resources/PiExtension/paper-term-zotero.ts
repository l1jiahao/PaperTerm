import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";
import { execFileSync } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, readFileSync, statSync, watch, type FSWatcher } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
    type MathTheme,
    getEffectiveMathRenderMode,
    setSessionMathRenderMode,
    setSessionMathTheme,
    transformAssistantMathMarkdown,
} from "./math-renderer.ts";

interface PaperSelection {
    page: number;
    text: string;
}

interface PaperImageSelection {
    page: number;
    imagePath: string;
    x0: number;
    y0: number;
    x1: number;
    y1: number;
    pixelWidth: number;
    pixelHeight: number;
}

interface PaperContextSnapshot {
    pdfPath: string;
    documentTitle: string;
    currentPage: number;
    pageCount: number;
    selection?: PaperSelection;
    imageSelection?: PaperImageSelection;
    imageCaptionContext?: string;
    selectionContext?: string;
    currentPageExcerpt?: string;
    currentSectionPath?: string[];
    currentSectionPageRange?: string;
    outlinePreview?: string[];
    paperID?: string;
    sourceKind?: string;
    zoteroItemKey?: string;
    zoteroAttachmentKey?: string;
    authors?: string[];
    year?: string;
    venue?: string;
    doi?: string;
    abstractText?: string;
    tags?: string[];
    notes?: string;
}

interface PaperRow {
    id: string;
    source_kind: string;
    source_item_key: string | null;
    source_attachment_key: string | null;
    pdf_path: string;
    title: string;
    authors_text: string;
    year: string | null;
    venue: string | null;
    doi: string | null;
    abstract_text: string | null;
    tags_text: string;
    notes: string | null;
    page_count: number;
    indexed_page_count: number;
}

interface OutlineRow {
    order_index: number;
    level: number;
    title: string;
    start_page: number;
    end_page: number;
}

interface MemoryRow {
    kind: string;
    entry_key: string;
    content: string;
    page_number: number | null;
    updated_at: number;
}

export type AgentReadingMode = "auto" | "instant" | "deep" | "inherit";
export type ManualSessionMode = "auto" | "instant" | "lite" | "deep" | "max";
export type AgentThinkingLevel = "off" | "low" | "high" | "max";
export type PaperTermLanguage = "auto" | "en" | "zh";
type SessionThinkingLevel = ReturnType<ExtensionAPI["getThinkingLevel"]>;
type SessionModel = NonNullable<ExtensionContext["model"]>;

export interface AgentModeConfig {
    mode: AgentReadingMode;
    thinkingLevel: AgentThinkingLevel | null;
    preferFastVisionModel: boolean;
    autoSwitchVisionForFigures: boolean;
    terminalTheme?: MathTheme;
    language?: PaperTermLanguage;
    updatedAt: number;
}

export type AutoRouteReason =
    | "深度·精析"
    | "极速·简答"
    | "深度·表格"
    | "深度·架构"
    | "深度·分析"
    | "深度·追问"
    | "深度·保缓存"
    | "极速·看图"
    | "极速·直答";

export interface AutoRouteInput {
    userText: string;
    snapshot: PaperContextSnapshot | null;
    hasArmedImage: boolean;
    priorAssistantTurnsOnPaper: number;
    lastContextTokensOnPaper: number;
    currentThinkingLevel: SessionThinkingLevel;
}

export interface AutoRouteDecision {
    thinkingLevel: "off" | "high";
    reason: AutoRouteReason;
}

export const KV_CACHE_HYSTERESIS_THRESHOLD = 20000;

const EXPLICIT_DEEP_INTENT_RE =
    /(仔细|深入|详细推导|严格证明|完整分析|批判|逐项核对|不要漏|全面拆解|deep dive|step[- ]by[- ]step|rigorous|thorough|carefully|critique|audit|full derivation|\bprove\b)/i;
const EXPLICIT_BRIEF_INTENT_RE =
    /(一句话|简单说|快速概览|仅翻译|只要翻译|翻译成中文|translate|tl;?dr|one sentence|briefly|quick summary|in short)/i;
const TABLE_QUANT_KEYWORD_RE = /\bTable\s*\d+|表\s*\d+|消融|ablation|benchmark|baseline|指标对比|排行榜/i;
const TABLE_ROMAN_KEYWORD_RE = /\b[Tt](?:able|ABLE)\s+[IVX]+\b/;
const METRIC_ARROW_ADJACENT_NUM_RE = /[↑↓]\s*[-+]?\d|\d(?:\.\d+)?\s*%?\s*[↑↓]/;
const METRIC_ARROW_RE = /[↑↓]/;
const METRIC_DECIMAL_OR_PCT_RE = /\b\d+\.\d+\b|\b\d+(?:\.\d+)?%/g;
const MULTI_PANEL_CAPTION_RE = /\(a\)[\s\S]{0,600}\(b\)[\s\S]{0,600}\(c\)/i;
const QUICK_GLANCE_CUE_RE = /(快速抓住|大意|概览|简单介绍|overview|at a glance|high[- ]level|briefly explain)/i;
const ARCH_WIRING_PROMPT_RE =
    /(箭头|流向|输入输出|Query|Key|Value|Q\/K|损失|loss|逐模块|拆解|公式.*核对|第\s*\d+\s*页|arrow|data flow|input\/output|block by block|module by module|equation.*check|\bpage\s+\d+\b)/i;
const ANALYTICAL_PROMPT_RE =
    /(为什么|为何|原理|本质|推导|证明|数学|必要性|边界条件|失效|去掉|如果没有|局限|缺陷|不足|漏洞|批判|质疑|假设|前提|对比|区别|优缺点|trade-?off|limitation|derive|proof|why does|what breaks|compare|caveat)/i;
const FOLLOWUP_ESCALATION_RE =
    /(追问|进一步|展开|具体|详细|那么|可是|但是|如果|万一|怎么保证|靠什么|真的|合理吗|凭什么|再讲|那|这|follow[- ]?up|elaborate|expand|specifically|however|what if|how does it guarantee|why then)/i;

function applyKvCacheHysteresis(
    candidateReason: AutoRouteReason,
    currentThinkingLevel: SessionThinkingLevel,
    lastContextTokensOnPaper: number
): AutoRouteDecision {
    if (currentThinkingLevel === "high" && lastContextTokensOnPaper >= KV_CACHE_HYSTERESIS_THRESHOLD) {
        return { thinkingLevel: "high", reason: "深度·保缓存" };
    }
    return { thinkingLevel: "off", reason: candidateReason };
}

function hasTableOrQuantSignal(userText: string, snapshot: PaperContextSnapshot | null): boolean {
    const captionText = snapshot?.imageCaptionContext ?? "";
    const selectionText = snapshot?.selection?.text ?? "";
    if (
        TABLE_QUANT_KEYWORD_RE.test(captionText) ||
        TABLE_ROMAN_KEYWORD_RE.test(captionText) ||
        TABLE_QUANT_KEYWORD_RE.test(selectionText) ||
        TABLE_ROMAN_KEYWORD_RE.test(selectionText) ||
        TABLE_QUANT_KEYWORD_RE.test(userText) ||
        TABLE_ROMAN_KEYWORD_RE.test(userText)
    ) {
        return true;
    }

    const statsSource = `${captionText}\n${selectionText}`;
    if (!statsSource.trim()) return false;
    const plusMinusCount = (statsSource.match(/±/g) ?? []).length;
    if (plusMinusCount >= 2) return true;
    if (METRIC_ARROW_ADJACENT_NUM_RE.test(statsSource)) return true;
    if (METRIC_ARROW_RE.test(statsSource)) {
        const numericMetrics = (statsSource.match(METRIC_DECIMAL_OR_PCT_RE) ?? []).length;
        if (numericMetrics >= 2) return true;
    }
    return false;
}

/**
 * Pure local deterministic 0-token router (<1ms, zero LLM calls) for `✨ 智能` (`auto`) mode.
 * Escalates high-risk table/architecture/analytical/follow-up turns to `high` and guards >20K KV cache
 * against downward `high -> off` oscillation.
 */
export function routeAutoThinking(input: AutoRouteInput): AutoRouteDecision {
    const text = input.userText.trim();
    const { snapshot, hasArmedImage, priorAssistantTurnsOnPaper, lastContextTokensOnPaper, currentThinkingLevel } =
        input;

    // 1. Explicit user intent cues in userText
    if (EXPLICIT_DEEP_INTENT_RE.test(text)) {
        return { thinkingLevel: "high", reason: "深度·精析" };
    }
    if (EXPLICIT_BRIEF_INTENT_RE.test(text)) {
        return applyKvCacheHysteresis("极速·简答", currentThinkingLevel, lastContextTokensOnPaper);
    }

    // 2. Context-Aware High-Risk Signals (works even if user only types "讲讲")
    if (hasTableOrQuantSignal(text, snapshot)) {
        return { thinkingLevel: "high", reason: "深度·表格" };
    }

    if (hasArmedImage) {
        const captionText = snapshot?.imageCaptionContext ?? "";
        const isMultiPanel = MULTI_PANEL_CAPTION_RE.test(captionText) && !QUICK_GLANCE_CUE_RE.test(text);
        const asksWiring = ARCH_WIRING_PROMPT_RE.test(text);
        if (isMultiPanel || asksWiring) {
            return { thinkingLevel: "high", reason: "深度·架构" };
        }
    }

    // 3. Analytical / Mathematical / Critical Prompt Signals
    if (ANALYTICAL_PROMPT_RE.test(text)) {
        return { thinkingLevel: "high", reason: "深度·分析" };
    }

    // 4. Turn 2+ Analytical Follow-Up Escalation
    if (priorAssistantTurnsOnPaper >= 1 && (FOLLOWUP_ESCALATION_RE.test(text) || text.length >= 18)) {
        return { thinkingLevel: "high", reason: "深度·追问" };
    }

    // 5 & 6. KV-Cache Hysteresis Guard + Default fast flow
    const defaultReason: AutoRouteReason = hasArmedImage ? "极速·看图" : "极速·直答";
    return applyKvCacheHysteresis(defaultReason, currentThinkingLevel, lastContextTokensOnPaper);
}

export function extractAssistantTurnMetrics(messages: unknown): {
    hasCompletedAssistant: boolean;
    contextTokens: number | null;
} {
    if (!Array.isArray(messages)) {
        return { hasCompletedAssistant: false, contextTokens: null };
    }
    let hasCompletedAssistant = false;
    let contextTokens: number | null = null;
    for (let i = messages.length - 1; i >= 0; i--) {
        const msg = messages[i] as {
            role?: unknown;
            stopReason?: unknown;
            usage?: { input?: unknown; cacheRead?: unknown };
        } | null;
        if (!msg || msg.role !== "assistant") continue;
        const failed = msg.stopReason === "aborted" || msg.stopReason === "error";
        if (!failed) {
            hasCompletedAssistant = true;
        }
        if (contextTokens === null && !failed && msg.usage && typeof msg.usage === "object") {
            const inputTokens =
                typeof msg.usage.input === "number" && Number.isFinite(msg.usage.input) ? msg.usage.input : 0;
            const cacheReadTokens =
                typeof msg.usage.cacheRead === "number" && Number.isFinite(msg.usage.cacheRead)
                    ? msg.usage.cacheRead
                    : 0;
            const totalContext = inputTokens + cacheReadTokens;
            if (totalContext > 0) {
                contextTokens = totalContext;
            }
        }
        if (hasCompletedAssistant && contextTokens !== null) break;
    }
    return { hasCompletedAssistant, contextTokens };
}

interface PaperCacheEntry {
    dbStamp: string | null;
    paperRow?: PaperRow | null;
    outlineRows?: OutlineRow[];
    memoryRows?: MemoryRow[];
}

const THIS_DIR = dirname(fileURLToPath(import.meta.url));
const DEFAULT_AGENT_MODE_FILE = join(homedir(), "Library", "Application Support", "PaperTerm", "agent-mode.json");
const MAX_PAPER_CACHE_ENTRIES = 16;

const paperCache = new Map<string, PaperCacheEntry>();
const staticPromptCache = new Map<string, { hasOutline: boolean; block: string }>();
let zoteroApiCircuitOpen = false;

function getContextPath(): string | undefined {
    return process.env.PAPER_TERM_CONTEXT_FILE;
}

function getAgentModeFilePath(): string {
    const fromEnv = process.env.PAPER_TERM_AGENT_MODE_FILE?.trim();
    return fromEnv && fromEnv.length > 0 ? fromEnv : DEFAULT_AGENT_MODE_FILE;
}

function getLibraryDBPath(): string | undefined {
    return process.env.PAPER_TERM_LIBRARY_DB;
}

function getCommandQueuePath(): string | undefined {
    return process.env.PAPER_TERM_COMMAND_QUEUE;
}

function getZoteroAPIBase(): string {
    return (process.env.PAPER_TERM_ZOTERO_API || "http://127.0.0.1:23119/api/users/0").replace(/\/+$/, "");
}

export function normalizeAgentModeConfig(raw: unknown): AgentModeConfig | null {
    if (!raw || typeof raw !== "object") return null;
    const parsed = raw as Record<string, unknown>;
    const rawMode = parsed.mode;
    let mode: AgentReadingMode;
    if (rawMode === "auto" || rawMode === "instant" || rawMode === "deep" || rawMode === "inherit") {
        mode = rawMode;
    } else if (rawMode === "balanced") {
        // Gracefully migrate legacy "balanced" configs to "auto".
        mode = "auto";
    } else {
        return null;
    }

    const rawThinking = parsed.thinkingLevel;
    let thinkingLevel: AgentThinkingLevel | null =
        rawThinking === "off" || rawThinking === "low" || rawThinking === "high" || rawThinking === "max"
            ? rawThinking
            : null;
    if (rawMode === "balanced") {
        thinkingLevel = "off";
    }

    const rawTerminalTheme =
        typeof parsed.terminalTheme === "string" ? parsed.terminalTheme.trim().toLowerCase() : undefined;
    const terminalTheme: MathTheme | undefined =
        rawTerminalTheme === "light" || rawTerminalTheme === "dark" ? rawTerminalTheme : undefined;

    const rawLanguage = typeof parsed.language === "string" ? parsed.language.trim().toLowerCase() : undefined;
    const language: PaperTermLanguage | undefined =
        rawLanguage === "auto" || rawLanguage === "en" || rawLanguage === "zh" ? rawLanguage : undefined;

    return {
        mode,
        thinkingLevel,
        preferFastVisionModel: Boolean(parsed.preferFastVisionModel),
        autoSwitchVisionForFigures: parsed.autoSwitchVisionForFigures !== false,
        ...(terminalTheme ? { terminalTheme } : {}),
        ...(language ? { language } : {}),
        updatedAt: typeof parsed.updatedAt === "number" && Number.isFinite(parsed.updatedAt) ? parsed.updatedAt : 0,
    };
}

export function resolveTerminalTheme(config?: AgentModeConfig | null): MathTheme {
    if (config?.terminalTheme === "light" || config?.terminalTheme === "dark") {
        return config.terminalTheme;
    }
    return process.env.PAPER_TERM_THEME?.trim().toLowerCase() === "dark" ? "dark" : "light";
}

export function resolveLanguageSetting(config?: AgentModeConfig | null): PaperTermLanguage {
    if (config?.language === "auto" || config?.language === "en" || config?.language === "zh") {
        return config.language;
    }
    const rawEnv = process.env.PAPER_TERM_LANGUAGE?.trim().toLowerCase();
    if (rawEnv === "en" || rawEnv?.startsWith("en")) return "en";
    if (rawEnv === "zh" || rawEnv?.startsWith("zh")) return "zh";
    if (rawEnv === "auto") return "auto";
    return "auto";
}

export function resolveUIIsChinese(language: PaperTermLanguage): boolean {
    if (language === "zh") return true;
    if (language === "en") return false;
    const locale = (process.env.LC_ALL || process.env.LC_MESSAGES || process.env.LANG || "").trim().toLowerCase();
    return locale.startsWith("zh");
}

function readAgentModeConfig(): AgentModeConfig | null {
    const modePath = getAgentModeFilePath();
    if (!existsSync(modePath)) return null;
    try {
        return normalizeAgentModeConfig(JSON.parse(readFileSync(modePath, "utf8")));
    } catch {
        return null;
    }
}

function modelSupportsImage(model: SessionModel | undefined): boolean {
    const input = model?.input;
    return Array.isArray(input) && input.includes("image");
}

function isFastVisionModelName(model: SessionModel): boolean {
    return /flash|haiku|mini/i.test(`${model.id} ${model.name ?? ""}`);
}

function isHeavyModelName(model: SessionModel | undefined): boolean {
    if (!model) return false;
    return /(?:^|[-_\s/])(pro|max|opus|ultra)(?:$|[-_\s/])/i.test(`${model.id} ${model.name ?? ""}`);
}

function sameModel(a: SessionModel | undefined, b: SessionModel | undefined): boolean {
    return Boolean(a && b && a.provider === b.provider && a.id === b.id);
}

function shortModelName(model: SessionModel | undefined): string {
    if (!model) return "Model";
    const id = model.id || model.name || "Model";
    if (/flash/i.test(id)) return "Flash";
    if (/haiku/i.test(id)) return "Haiku";
    if (/mini/i.test(id)) return "Mini";
    if (/sonnet/i.test(id)) return "Sonnet";
    if (/opus/i.test(id)) return "Opus";
    const v4Pro = /v\d+(?:\.\d+)?[-_]?pro/i.exec(id);
    if (v4Pro) return v4Pro[0].replace(/_/g, "-").toUpperCase();
    const leaf = id.split("/").pop() ?? id;
    return leaf.length > 14 ? `${leaf.slice(0, 13)}…` : leaf;
}

function getAvailableModelsSafe(ctx: ExtensionContext | undefined): SessionModel[] {
    try {
        const list = ctx?.modelRegistry?.getAvailable?.();
        return Array.isArray(list) ? (list as SessionModel[]) : [];
    } catch {
        return [];
    }
}

function pickVisionModel(ctx: ExtensionContext | undefined, options: { fastOnly: boolean }): SessionModel | null {
    const available = getAvailableModelsSafe(ctx);
    const visionModels = available.filter(modelSupportsImage);
    if (visionModels.length === 0) return null;

    const fastVision = visionModels.filter(isFastVisionModelName);
    const pool = options.fastOnly ? fastVision : fastVision.length > 0 ? fastVision : visionModels;
    if (pool.length === 0) return null;

    const activeProvider = ctx?.model?.provider;
    const sorted = [...pool].sort((a, b) => {
        const aSame = activeProvider && a.provider === activeProvider ? 0 : 1;
        const bSame = activeProvider && b.provider === activeProvider ? 0 : 1;
        if (aSame !== bSame) return aSame - bSame;
        const aCost = typeof a.cost?.input === "number" && Number.isFinite(a.cost.input) ? a.cost.input : Number.POSITIVE_INFINITY;
        const bCost = typeof b.cost?.input === "number" && Number.isFinite(b.cost.input) ? b.cost.input : Number.POSITIVE_INFINITY;
        return aCost - bCost;
    });
    return sorted[0] ?? null;
}

function getLibraryDBStamp(): string | null {
    const dbPath = getLibraryDBPath();
    if (!dbPath || !existsSync(dbPath)) return null;
    try {
        const mainStat = statSync(dbPath);
        let walStamp = "0:0";
        const walPath = `${dbPath}-wal`;
        if (existsSync(walPath)) {
            const walStat = statSync(walPath);
            walStamp = `${walStat.mtimeMs}:${walStat.size}`;
        }
        return `${dbPath}|${mainStat.mtimeMs}:${mainStat.size}|${walStamp}`;
    } catch {
        return null;
    }
}

function getOrCreatePaperCache(paperKey: string): PaperCacheEntry {
    const dbStamp = getLibraryDBStamp();
    const existing = paperCache.get(paperKey);
    if (existing && existing.dbStamp === dbStamp) {
        return existing;
    }
    const fresh: PaperCacheEntry = { dbStamp };
    paperCache.delete(paperKey);
    paperCache.set(paperKey, fresh);
    if (paperCache.size > MAX_PAPER_CACHE_ENTRIES) {
        const oldestKey = paperCache.keys().next().value;
        if (oldestKey !== undefined) paperCache.delete(oldestKey);
    }
    return fresh;
}

function invalidatePaperCache(paperID?: string): void {
    if (!paperID) {
        paperCache.clear();
        return;
    }
    for (const [key, entry] of paperCache.entries()) {
        if (key === paperID || entry.paperRow?.id === paperID) {
            paperCache.delete(key);
        }
    }
}

function resolveAppBinaryPath(): string | null {
    const fromEnv = process.env.PAPER_TERM_APP_BIN?.trim();
    if (fromEnv && existsSync(fromEnv)) return fromEnv;

    const candidates = [
        resolve(THIS_DIR, "../../MacOS/PaperTermApp"),
        resolve(THIS_DIR, "../../PaperTerm.app/Contents/MacOS/PaperTermApp"),
        resolve(THIS_DIR, "../../.build/debug/PaperTermApp"),
        resolve(THIS_DIR, "../../.build/release/PaperTermApp"),
    ];
    for (const candidate of candidates) {
        if (existsSync(candidate)) return candidate;
    }
    return null;
}

function readActiveContext(): PaperContextSnapshot | null {
    const path = getContextPath();
    if (!path || !existsSync(path)) return null;
    try {
        return JSON.parse(readFileSync(path, "utf8")) as PaperContextSnapshot;
    } catch {
        return null;
    }
}

function sqlLiteral(value: string): string {
    return `'${value.replace(/'/g, "''")}'`;
}

function containsCJK(value: string): boolean {
    return /[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uac00-\ud7af]/.test(value);
}

function buildFTSQuery(raw: string): string | null {
    const tokens = raw
        .split(/[^\p{L}\p{N}]+/u)
        .map((t) => t.trim())
        .filter((t) => t.length > 0);
    if (tokens.length === 0) return null;
    return tokens.map((t) => `"${t}"*`).join(" AND ");
}

function resolveSQLiteBinary(): string {
    if (process.platform === "darwin" && existsSync("/usr/bin/sqlite3")) {
        return "/usr/bin/sqlite3";
    }
    return "sqlite3";
}

function querySQLite<T>(sql: string): T[] {
    const dbPath = getLibraryDBPath();
    if (!dbPath || !existsSync(dbPath)) return [];
    try {
        // Use PRAGMA query_only=ON instead of CLI `-readonly` because macOS SQLite 3.54 fails
        // `-readonly` with error 14 on WAL databases whose `-shm` file isn't currently mapped.
        const output = execFileSync(
            resolveSQLiteBinary(),
            ["-json", "-cmd", ".timeout 3000", "-cmd", "PRAGMA query_only=ON;", dbPath, sql],
            {
                encoding: "utf8",
                maxBuffer: 16 * 1024 * 1024,
            }
        ).trim();
        if (!output) return [];
        return JSON.parse(output) as T[];
    } catch {
        return [];
    }
}

function execSQLiteWrite(sql: string): boolean {
    const dbPath = getLibraryDBPath();
    if (!dbPath || !existsSync(dbPath)) return false;
    try {
        execFileSync(resolveSQLiteBinary(), ["-cmd", ".timeout 4000", dbPath, sql], {
            encoding: "utf8",
            maxBuffer: 4 * 1024 * 1024,
        });
        return true;
    } catch {
        return false;
    }
}

function resolvePaperRow(paperIdOrKey?: string): PaperRow | null {
    const target = paperIdOrKey?.trim();
    if (target) {
        const rows = querySQLite<PaperRow>(
            `SELECT id, source_kind, source_item_key, source_attachment_key, pdf_path, title, authors_text, year, venue, doi, abstract_text, tags_text, notes, page_count, indexed_page_count
             FROM papers
             WHERE id = ${sqlLiteral(target)}
                OR source_item_key = ${sqlLiteral(target)}
                OR source_attachment_key = ${sqlLiteral(target)}
             LIMIT 1;`
        );
        return rows[0] ?? null;
    }

    const ctx = readActiveContext();
    if (!ctx) return null;
    if (ctx.paperID) {
        const byId = resolvePaperRow(ctx.paperID);
        if (byId) return byId;
    }
    const rows = querySQLite<PaperRow>(
        `SELECT id, source_kind, source_item_key, source_attachment_key, pdf_path, title, authors_text, year, venue, doi, abstract_text, tags_text, notes, page_count, indexed_page_count
         FROM papers
         WHERE pdf_path = ${sqlLiteral(ctx.pdfPath)} OR resolved_pdf_path = ${sqlLiteral(ctx.pdfPath)}
         LIMIT 1;`
    );
    return rows[0] ?? null;
}

function loadOutlineRows(paperID: string): OutlineRow[] {
    return querySQLite<OutlineRow>(
        `SELECT order_index, level, title, start_page, end_page
         FROM paper_outline
         WHERE paper_id = ${sqlLiteral(paperID)}
         ORDER BY order_index ASC;`
    );
}

function loadMemoryRows(paperID: string, kind?: string, limit = 30): MemoryRow[] {
    const whereKind = kind ? ` AND kind = ${sqlLiteral(kind)}` : "";
    return querySQLite<MemoryRow>(
        `SELECT kind, entry_key, content, page_number, updated_at
         FROM paper_memory
         WHERE paper_id = ${sqlLiteral(paperID)}${whereKind}
         ORDER BY updated_at DESC
         LIMIT ${limit};`
    );
}

function resolveSectionFromOutline(nodes: OutlineRow[], pageNumber: number): { path: string[]; range: string } | null {
    if (nodes.length === 0) return null;
    const matching = nodes.filter((n) => n.start_page <= pageNumber && pageNumber <= n.end_page);
    if (matching.length === 0) return null;
    const byLevel = new Map<number, OutlineRow>();
    for (const node of matching) {
        byLevel.set(node.level, node);
    }
    const levels = Array.from(byLevel.keys()).sort((a, b) => a - b);
    const path = levels.map((l) => byLevel.get(l)!.title);
    const deepest = byLevel.get(levels[levels.length - 1])!;
    const range = deepest.start_page === deepest.end_page ? `p.${deepest.start_page}` : `pp.${deepest.start_page}-${deepest.end_page}`;
    return { path, range };
}

function formatOutlineCompact(nodes: OutlineRow[], limit = 24): string[] {
    if (nodes.length === 0) return [];
    const top = nodes.filter((n) => n.level === 0);
    const chosen = top.length >= 4 ? top : nodes.filter((n) => n.level <= 1);
    const source = chosen.length > 0 ? chosen : nodes;
    return source.slice(0, limit).map((n) => {
        const span = n.start_page === n.end_page ? `p.${n.start_page}` : `pp.${n.start_page}-${n.end_page}`;
        const indent = "  ".repeat(Math.min(n.level, 2));
        return `${indent}${n.title} (${span})`;
    });
}

async function fetchZoteroJSON<T>(endpoint: string): Promise<T | null> {
    if (zoteroApiCircuitOpen) return null;
    try {
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), 3500);
        try {
            const res = await fetch(`${getZoteroAPIBase()}/${endpoint.replace(/^\/+/, "")}`, {
                headers: { "Zotero-API-Version": "3", Accept: "application/json" },
                signal: controller.signal,
            });
            if (!res.ok) {
                if (res.status >= 500) {
                    zoteroApiCircuitOpen = true;
                }
                return null;
            }
            return (await res.json()) as T;
        } finally {
            clearTimeout(timer);
        }
    } catch {
        zoteroApiCircuitOpen = true;
        return null;
    }
}

function appendBridgeCommand(command: Record<string, unknown>): boolean {
    const queuePath = getCommandQueuePath();
    if (!queuePath) return false;
    mkdirSync(dirname(queuePath), { recursive: true });
    appendFileSync(queuePath, `${JSON.stringify(command)}\n`, "utf8");
    return true;
}

interface SpeedTierDisplay {
    icon: string;
    label: string;
    compactBadge: string;
    widgetBadge: string;
    workingTag: string;
    altHint: string;
}

function formatAutoRouteReason(reason: AutoRouteReason, isChinese: boolean): string {
    if (isChinese) return reason;
    switch (reason) {
        case "深度·精析":
            return "Deep·Detail";
        case "极速·简答":
            return "Fast·Brief";
        case "深度·表格":
            return "Deep·Table";
        case "深度·架构":
            return "Deep·Diagram";
        case "深度·分析":
            return "Deep·Analysis";
        case "深度·追问":
            return "Deep·Follow-up";
        case "深度·保缓存":
            return "Deep·KV-Keep";
        case "极速·看图":
            return "Fast·Vision";
        case "极速·直答":
            return "Fast·Direct";
    }
}

function shortAutoReasonTag(reason: AutoRouteReason | null, isChinese: boolean): string | null {
    if (!reason) return null;
    const formatted = formatAutoRouteReason(reason, isChinese);
    const dot = formatted.indexOf("·");
    return dot >= 0 ? formatted.slice(dot + 1) : formatted;
}

export function describeSpeedTier(
    thinkingLevel: SessionThinkingLevel,
    model: SessionModel | undefined,
    options?: { isAutoMode?: boolean; lastAutoRouteReason?: AutoRouteReason | null; isChinese?: boolean }
): SpeedTierDisplay {
    const isChinese = options?.isChinese ?? true;
    const modelShort = shortModelName(model);
    if (options?.isAutoMode) {
        const reason = options.lastAutoRouteReason ?? null;
        const shortTag = shortAutoReasonTag(reason, isChinese);
        const formattedReason = reason ? formatAutoRouteReason(reason, isChinese) : null;
        const isDeep = thinkingLevel !== "off" && thinkingLevel !== "minimal";
        if (isChinese) {
            const compactBadge = isDeep
                ? shortTag && reason?.startsWith("深度·")
                    ? `✨智能·深度(${shortTag})`
                    : "✨智能·深度"
                : "✨智能·极速";
            const widgetBadge = isDeep
                ? shortTag && reason?.startsWith("深度·")
                    ? `✨ 智能·深度(${shortTag})`
                    : `✨ 智能 (${modelShort})`
                : `✨ 智能 (${modelShort})`;
            const workingTag = formattedReason ? `✨智能→${formattedReason}` : isDeep ? "✨智能→深度" : "✨智能→极速";
            return {
                icon: "✨",
                label: "智能",
                compactBadge,
                widgetBadge,
                workingTag,
                altHint: "/fast /deep",
            };
        }
        const compactBadge = isDeep
            ? shortTag && reason?.startsWith("深度·")
                ? `✨Smart·Deep(${shortTag})`
                : "✨Smart·Deep"
            : "✨Smart·Fast";
        const widgetBadge = isDeep
            ? shortTag && reason?.startsWith("深度·")
                ? `✨ Smart·Deep(${shortTag})`
                : `✨ Smart (${modelShort})`
            : `✨ Smart (${modelShort})`;
        const workingTag = formattedReason ? `✨Smart→${formattedReason}` : isDeep ? "✨Smart→Deep" : "✨Smart→Fast";
        return {
            icon: "✨",
            label: "Smart",
            compactBadge,
            widgetBadge,
            workingTag,
            altHint: "/fast /deep",
        };
    }

    if (thinkingLevel === "off" || thinkingLevel === "minimal") {
        return {
            icon: "⚡",
            label: isChinese ? "极速" : "Fast",
            compactBadge: `⚡${modelShort}·${thinkingLevel}`,
            widgetBadge: isChinese ? `⚡ 极速 (${modelShort}·${thinkingLevel})` : `⚡ Fast (${modelShort}·${thinkingLevel})`,
            workingTag: isChinese ? "⚡极速" : "⚡Fast",
            altHint: "/auto /deep",
        };
    }
    if (thinkingLevel === "low" || thinkingLevel === "medium") {
        return {
            icon: "✦",
            label: isChinese ? "轻思" : "Lite",
            compactBadge: `✦${modelShort}·${thinkingLevel}`,
            widgetBadge: isChinese ? `✦ 轻思 (${modelShort}·${thinkingLevel})` : `✦ Lite (${modelShort}·${thinkingLevel})`,
            workingTag: isChinese ? "✦轻思" : "✦Lite",
            altHint: "/auto /fast /deep",
        };
    }
    if (thinkingLevel === "max" || thinkingLevel === "xhigh") {
        return {
            icon: "🔥",
            label: isChinese ? "极限" : "Max",
            compactBadge: `🔥${modelShort}·${thinkingLevel}`,
            widgetBadge: isChinese ? `🔥 极限 (${modelShort}·${thinkingLevel})` : `🔥 Max (${modelShort}·${thinkingLevel})`,
            workingTag: isChinese ? "🔥极限" : "🔥Max",
            altHint: "/auto /fast",
        };
    }
    return {
        icon: "🧠",
        label: isChinese ? "深度" : "Deep",
        compactBadge: `🧠${modelShort}·${thinkingLevel}`,
        widgetBadge: isChinese ? `🧠 深度 (${modelShort}·${thinkingLevel})` : `🧠 Deep (${modelShort}·${thinkingLevel})`,
        workingTag: isChinese ? "🧠深度" : "🧠Deep",
        altHint: "/auto /fast",
    };
}

export function formatTurnWorkingMessage(
    snapshot: PaperContextSnapshot,
    speed: SpeedTierDisplay,
    options: {
        imageAttached: boolean;
        autoDecision: AutoRouteDecision | null;
        isChinese?: boolean;
    }
): string {
    const isChinese = options.isChinese ?? true;
    const img = snapshot.imageSelection;
    const hasValidImage = Boolean(img?.imagePath && existsSync(img.imagePath));

    if (options.autoDecision) {
        const reasonLabel = formatAutoRouteReason(options.autoDecision.reason, isChinese);
        const tag = isChinese ? `✨智能→${reasonLabel}` : `✨Smart→${reasonLabel}`;
        if (options.autoDecision.reason === "深度·追问") {
            return isChinese ? `正在追问核查 (${tag})…` : `Checking follow-up (${tag})…`;
        }
        if (options.autoDecision.reason === "深度·保缓存") {
            return isChinese ? `正在继续解读 (${tag})…` : `Continuing analysis (${tag})…`;
        }
        if (options.autoDecision.thinkingLevel === "high") {
            const anchorPage =
                (hasValidImage && img ? img.page : undefined) ?? snapshot.selection?.page ?? snapshot.currentPage;
            return isChinese ? `正在深度分析 p.${anchorPage} (${tag})…` : `Deeply analyzing p.${anchorPage} (${tag})…`;
        }
        if (hasValidImage && img && options.imageAttached) {
            return isChinese ? `正在看图解读 p.${img.page} (${tag})…` : `Inspecting cropped region on p.${img.page} (${tag})…`;
        }
        if (snapshot.selection?.text) {
            return isChinese
                ? `正在解读选文 p.${snapshot.selection.page} (${tag})…`
                : `Explaining selection on p.${snapshot.selection.page} (${tag})…`;
        }
        return isChinese ? `正在阅读 p.${snapshot.currentPage} (${tag})…` : `Reading p.${snapshot.currentPage} (${tag})…`;
    }

    if (hasValidImage && img && options.imageAttached) {
        return isChinese
            ? `正在看图解读 p.${img.page} (${speed.workingTag})…`
            : `Inspecting cropped region on p.${img.page} (${speed.workingTag})…`;
    }
    if (snapshot.selection?.text) {
        return isChinese
            ? `正在解读选文 p.${snapshot.selection.page} (${speed.workingTag})…`
            : `Explaining selection on p.${snapshot.selection.page} (${speed.workingTag})…`;
    }
    return isChinese
        ? `正在阅读 p.${snapshot.currentPage} (${speed.workingTag})…`
        : `Reading p.${snapshot.currentPage} (${speed.workingTag})…`;
}

function formatStatusBar(snapshot: PaperContextSnapshot | null, speed: SpeedTierDisplay, isChinese: boolean): string {
    if (!snapshot) return speed.compactBadge;
    const shortTitle = snapshot.documentTitle.length > 22 ? `${snapshot.documentTitle.slice(0, 21)}…` : snapshot.documentTitle;
    const parts: string[] = [speed.compactBadge, `${shortTitle} · p.${snapshot.currentPage}/${snapshot.pageCount}`];
    if (snapshot.currentSectionPath && snapshot.currentSectionPath.length > 0) {
        const leaf = snapshot.currentSectionPath[snapshot.currentSectionPath.length - 1];
        parts.push(`§ ${leaf.length > 18 ? `${leaf.slice(0, 17)}…` : leaf}`);
    }
    if (snapshot.imageSelection?.imagePath && existsSync(snapshot.imageSelection.imagePath)) {
        const img = snapshot.imageSelection;
        parts.push(isChinese ? `🖼 选区图 p.${img.page}` : `🖼 Crop p.${img.page}`);
    } else if (snapshot.selection?.text) {
        const oneLine = snapshot.selection.text.replace(/\s+/g, " ").trim();
        const preview = oneLine.length > 20 ? `${oneLine.slice(0, 19)}…` : oneLine;
        parts.push(`✂ "${preview}"`);
    }
    return parts.join(" · ");
}

function formatContextWidgetLine(
    snapshot: PaperContextSnapshot | null,
    speed: SpeedTierDisplay,
    options: { lastAttachedImagePath: string | null; modelHasVision: boolean; autoSwitchVision: boolean; isChinese: boolean }
): string | null {
    if (!snapshot) return null;
    const { isChinese } = options;
    if (snapshot.imageSelection?.imagePath && existsSync(snapshot.imageSelection.imagePath)) {
        const img = snapshot.imageSelection;
        const alreadySent = options.lastAttachedImagePath === img.imagePath;
        const visionNote = !options.modelHasVision && !options.autoSwitchVision
            ? isChinese
                ? " · ⚠ 纯文本"
                : " · ⚠ Text-only"
            : !options.modelHasVision
              ? isChinese
                  ? " · 自动切视觉"
                  : " · Auto-vision"
              : "";
        const actionHint = alreadySent
            ? isChinese
                ? "已附图 · 可追问"
                : "Attached · Ask follow-up"
            : isChinese
              ? "回车提问"
              : "Press Enter to ask";
        const label = isChinese ? "选区图" : "Crop";
        return `📎 ${label} p.${img.page} (${img.pixelWidth}×${img.pixelHeight}) · ${speed.widgetBadge}${visionNote} · ${actionHint} · ${speed.altHint}`;
    }
    if (snapshot.selection?.text) {
        const oneLine = snapshot.selection.text.replace(/\s+/g, " ").trim();
        const preview = oneLine.length > 26 ? `${oneLine.slice(0, 25)}…` : oneLine;
        const label = isChinese ? "选文" : "Selection";
        const hint = isChinese ? "回车提问" : "Press Enter to ask";
        return `✂ ${label} p.${snapshot.selection.page} "${preview}" · ${speed.widgetBadge} · ${hint} · ${speed.altHint}`;
    }
    return null;
}

function formatToolWorkingMessage(toolName: string, args: Record<string, unknown> | undefined, isChinese: boolean): string {
    switch (toolName) {
        case "paper_outline":
            return isChinese ? "正在查看文档目录结构…" : "Inspecting document outline…";
        case "paper_search": {
            const q = typeof args?.query === "string" ? args.query.trim() : "";
            const shortQ = q.length > 18 ? `${q.slice(0, 17)}…` : q;
            if (isChinese) {
                return shortQ ? `正在检索文档「${shortQ}」…` : "正在检索文档内容…";
            }
            return shortQ ? `Searching document for "${shortQ}"…` : "Searching document…";
        }
        case "paper_read_pages": {
            const s = typeof args?.startPage === "number" ? args.startPage : undefined;
            const e = typeof args?.endPage === "number" ? args.endPage : undefined;
            if (s !== undefined && e !== undefined && e !== s) {
                return isChinese ? `正在翻阅原文 pp.${s}-${e}…` : `Reading pages pp.${s}-${e}…`;
            }
            if (s !== undefined) {
                return isChinese ? `正在翻阅原文 p.${s}…` : `Reading page p.${s}…`;
            }
            return isChinese ? "正在翻阅论文原文…" : "Reading document pages…";
        }
        case "paper_render_page": {
            const pg = typeof args?.page === "number" ? args.page : undefined;
            if (isChinese) {
                return pg !== undefined ? `正在高清渲染 p.${pg} 图像…` : "正在高清渲染页面图像…";
            }
            return pg !== undefined ? `Rendering p.${pg} image…` : "Rendering page image…";
        }
        case "paper_current":
            return isChinese ? "正在读取当前论文元数据…" : "Reading current paper metadata…";
        case "paper_memory_get":
            return isChinese ? "正在读取本书记忆…" : "Loading reading memory…";
        case "paper_memory_save":
            return isChinese ? "正在保存阅读记忆…" : "Saving reading memory…";
        case "paper_jump":
            return isChinese ? "正在同步左侧 PDF 跳转…" : "Navigating PDF viewer…";
        case "library_search":
            return isChinese ? "正在检索 Zotero 文献库…" : "Searching Zotero library…";
        default:
            return isChinese ? `正在执行 ${toolName}…` : `Running ${toolName}…`;
    }
}

function getPaperRowCached(snapshot: PaperContextSnapshot, cacheEntry: PaperCacheEntry): PaperRow | null {
    if (cacheEntry.paperRow !== undefined) {
        return cacheEntry.paperRow;
    }
    cacheEntry.paperRow = resolvePaperRow(snapshot.paperID);
    return cacheEntry.paperRow;
}

function getOutlineRowsCached(paperID: string, cacheEntry: PaperCacheEntry): OutlineRow[] {
    if (cacheEntry.outlineRows !== undefined) {
        return cacheEntry.outlineRows;
    }
    cacheEntry.outlineRows = loadOutlineRows(paperID);
    return cacheEntry.outlineRows;
}

function getMemoryRowsCached(paperID: string, cacheEntry: PaperCacheEntry): MemoryRow[] {
    if (cacheEntry.memoryRows !== undefined) {
        return cacheEntry.memoryRows;
    }
    cacheEntry.memoryRows = loadMemoryRows(paperID, undefined, 12);
    return cacheEntry.memoryRows;
}

function buildReadingCompanionProtocol(language: PaperTermLanguage): string {
    if (language === "zh") {
        return [
            "[paper_term Reading Companion Protocol]",
            "1. 极速直答与工具路由（优先 0 工具调用）：",
            "   - 每轮隐式附带的 `[paper_term Turn Context]` 已提供当前页/图所在页的完整原文、图注上下文（caption）、选区内容与已存记忆。",
            "   - **看图 / 公式 / 选区直答硬规则**：当本轮已附带用户框选的图像区域及所在页原文/图注时，**必须直接作答（0 次工具调用）**——",
            "     • 严禁对任何图片或 PNG 路径调用 `read`（图像已直接附在对话中）；",
            "     • 严禁对已提供原文的当前页重复调用 `paper_read_pages` 或 `paper_render_page`；",
            "     • 严禁在回答前主动调用 `paper_memory_save`（仅当用户明确要求记住或执行 `/remember` 时才保存记忆）。",
            "   - 仅当回答明确依赖**当前页未给出的跨页内容**（如前文符号定义、他页公式编号 Eq./Theorem、跨章对比或全书结构）时，再按需最小化调用工具：小论文可直接 `paper_search` 或 `paper_read_pages`；长书先 `paper_outline` 再 `paper_search(startPage, endPage)` / `paper_read_pages`。禁止用 bash 解析 PDF。",
            "   - 仅当未附带截图且提取文本出现公式乱码、或需查看其他页图表细节时，调用 `paper_render_page(page, crop?)`。",
            "2. 准确性硬约束（反幻觉）：",
            "   - 原文依据必须附精确页码（如 `p.42`）；外部背景知识或直觉类比必须显式标明「背景补充 / 类比」，绝不混写成作者原话。",
            "   - 文档未写明的参数、假设或证明，直接说明「原文未说明」，禁止脑补；公式符号严格沿用本文档定义。",
            "3. 低理解成本表达规范（渐进披露 + 清晰公式排版）：",
            "   - 请使用简体中文回答（保留关键英文专业术语），遵循「一句话人话结论 → 贴着原文的简洁拆解 → 按需追问」三层结构，零寒暄、不复述题目。",
            "   - 概念/机制用 2–4 个短要点 + 极简具体小例子说清直觉；公式先讲「它在算什么/直觉」，再列出符号对照表。",
            "   - 公式排版硬约束：核心公式、推导步骤、分式/求和/矩阵/积分一律写成**独立段落的 `$$ ... $$`**（不要缩进在列表项或引用块内，上下各留空行），终端会自动渲染为高清印刷级公式图；行内符号与变量一律用 `$...$`（如 `$x_i$`、`$d_k$`、`$\\theta$`、`$W_Q$`），**禁止用反引号包裹数学公式或符号**；符号表请写成 `- $符号$：含义 (p.页码)`。",
            "   - 默认篇幅控制在 150–300 字内；若问题较深，先给清晰主干，文末提供 1–2 个简短追问方向（如是否展开证明或跳转相关章节）。提到重要跨页位置时可提示用户或调用 `paper_jump`。",
        ].join("\n");
    }

    const languageDirective =
        language === "en"
            ? "Reply in clear, concise English (preserving exact terms/symbols from the document)."
            : "Reply in the **same language as the user's message** (e.g., English for English questions, Simplified Chinese for Chinese questions, preserving key technical terms from the document).";

    return [
        "[paper_term Reading Companion Protocol]",
        "1. Instant Grounded Answers & Tool Routing (prefer 0 tool calls):",
        "   - Each turn's hidden `[paper_term Turn Context]` already includes the full text of the active/figure page, figure caption context, selection, and saved reading memory.",
        "   - **Hard rule for cropped images / equations / selections**: When the user's cropped region PNG and accompanying page text/caption are already attached, **answer immediately with 0 tool calls** —",
        "     • NEVER call `read` on any image or PNG path (the image is already attached directly to the turn);",
        "     • NEVER call `paper_read_pages` or `paper_render_page` again for a page whose text is already provided;",
        "     • NEVER call `paper_memory_save` proactively before answering (only save memory when explicitly asked or via `/remember`).",
        "   - Only invoke tools minimally when the answer genuinely requires **cross-page context not present on the current page** (earlier symbol definitions, other-page Eq./Theorem citations, cross-section comparisons, or whole-book structure): for papers use `paper_search` or `paper_read_pages`; for long books check `paper_outline` first then `paper_search(startPage, endPage)` / `paper_read_pages`. Never parse PDFs via bash.",
        "   - Only call `paper_render_page(page, crop?)` when no crop is attached and extracted text has garbled formulas, or to inspect figures/tables on another page.",
        "2. Accuracy & Anti-Hallucination Constraints:",
        "   - Ground every document claim with exact page citations (e.g., `p.42`); explicitly label external background knowledge or intuition analogies as Background / Analogy so they are never confused with the authors' claims.",
        "   - If parameters, assumptions, or proofs are not stated in the document, say so explicitly rather than fabricating; follow the document's exact mathematical notation.",
        "3. Low-Cognitive-Load Presentation (Progressive Disclosure + Crisp Math):",
        `   - ${languageDirective} Follow a 3-layer structure: one-sentence plain takeaway -> concise grounded breakdown -> 1–2 optional follow-up directions. Skip filler and never restate the question.`,
        "   - Explain mechanisms in 2–4 tight bullets plus a minimal concrete example; for equations, start with what it computes intuitively, then list a symbol table.",
        "   - Math formatting hard rules: write key equations, derivation steps, fractions/sums/matrices/integrals as **standalone paragraphs in `$$ ... $$`** (never indented inside list items or blockquotes, with blank lines above and below) so the terminal renders crisp typeset equation graphics; wrap inline variables/symbols in `$...$` (e.g., `$x_i$`, `$d_k$`, `$\\theta$`, `$W_Q$`), **never wrap math formulas or symbols in backticks**; format symbol tables as `- $symbol$: meaning (p.N)`.",
        "   - Keep default replies concise (~120–220 words / 150–300 CJK chars); for deep questions, present the clear backbone first and suggest 1–2 brief follow-ups. When referencing key other pages, mention them or call `paper_jump` if helpful.",
    ].join("\n");
}

function buildStaticSystemPromptBlock(
    snapshot: PaperContextSnapshot,
    cacheEntry: PaperCacheEntry,
    language: PaperTermLanguage
): string {
    const paperKey = snapshot.paperID || snapshot.pdfPath;
    const cacheKey = `${paperKey}|${language}`;
    const hasSnapshotOutline = Boolean(snapshot.outlinePreview && snapshot.outlinePreview.length > 0);
    const cached = staticPromptCache.get(cacheKey);
    if (cached && (cached.hasOutline || !hasSnapshotOutline)) {
        return cached.block;
    }

    const isLongBook = snapshot.pageCount >= 60;
    const docKind = isLongBook
        ? `Long Book / Monograph (${snapshot.pageCount} pages)`
        : `Paper / Document (${snapshot.pageCount} pages)`;

    const lines: string[] = [
        "[paper_term Reading Companion — Static Document Context]",
        `- Title: ${snapshot.documentTitle}`,
        `- Type: ${docKind}`,
    ];

    const needsPaperRow = !hasSnapshotOutline || !snapshot.abstractText;
    const paperRow = needsPaperRow ? getPaperRowCached(snapshot, cacheEntry) : null;

    const authors = snapshot.authors && snapshot.authors.length > 0
        ? snapshot.authors.slice(0, 6).join(", ")
        : paperRow?.authors_text?.trim() || "";
    if (authors) lines.push(`- Authors: ${authors}`);

    const meta = [snapshot.year || paperRow?.year, snapshot.venue || paperRow?.venue].filter(Boolean).join(" · ");
    if (meta) lines.push(`- Venue/Year: ${meta}`);

    const paperID = snapshot.paperID || paperRow?.id;
    if (paperID) lines.push(`- Paper ID: ${paperID}`);

    const abstractText = (snapshot.abstractText || paperRow?.abstract_text || "").trim();
    if (abstractText) {
        lines.push(`- Abstract: ${abstractText.slice(0, 1200)}`);
    }

    // Trust snapshot.outlinePreview directly (0 SQLite spawns); only query SQLite outline if absent.
    const tocPreview = hasSnapshotOutline
        ? snapshot.outlinePreview!.slice(0, 24)
        : paperID
          ? formatOutlineCompact(getOutlineRowsCached(paperID, cacheEntry), 24)
          : [];
    if (tocPreview.length > 0) {
        lines.push("- Document Outline Map (use `paper_outline` for deeper subsections):");
        for (const item of tocPreview) {
            lines.push(`  ${item}`);
        }
    }

    lines.push("", buildReadingCompanionProtocol(language));
    const block = lines.join("\n");
    staticPromptCache.set(cacheKey, { hasOutline: tocPreview.length > 0, block });
    if (staticPromptCache.size > MAX_PAPER_CACHE_ENTRIES) {
        const oldestKey = staticPromptCache.keys().next().value;
        if (oldestKey !== undefined) staticPromptCache.delete(oldestKey);
    }
    return block;
}

function buildVolatileTurnContext(
    snapshot: PaperContextSnapshot,
    cacheEntry: PaperCacheEntry,
    imageState: { attached: boolean; blockedReason?: string }
): string {
    const lines: string[] = [
        "[paper_term Turn Context]",
        `- Viewer Position: p.${snapshot.currentPage} / ${snapshot.pageCount}`,
    ];

    // Trust snapshot.currentSectionPath directly (0 SQLite spawns); only fall back to outline cache when absent.
    let sectionPath = snapshot.currentSectionPath ?? [];
    let sectionRange = snapshot.currentSectionPageRange;
    if (sectionPath.length === 0) {
        const effectivePaperID = snapshot.paperID || getPaperRowCached(snapshot, cacheEntry)?.id;
        if (effectivePaperID) {
            const outlineRows = getOutlineRowsCached(effectivePaperID, cacheEntry);
            const anchorPage = snapshot.imageSelection?.page ?? snapshot.selection?.page ?? snapshot.currentPage;
            const resolved = resolveSectionFromOutline(outlineRows, anchorPage);
            if (resolved) {
                sectionPath = resolved.path;
                sectionRange = resolved.range;
            }
        }
    }
    if (sectionPath.length > 0) {
        lines.push(`- Current Section: ${sectionPath.join(" > ")}${sectionRange ? ` (${sectionRange})` : ""}`);
    }

    // Immediate local viewport / figure / text selection context -> 0-tool-call answers!
    const img = snapshot.imageSelection;
    const hasValidImage = Boolean(img?.imagePath && existsSync(img.imagePath));
    if (hasValidImage && img) {
        lines.push(
            `- Active Image Region Selection (p.${img.page}, ${img.pixelWidth}x${img.pixelHeight}px, crop=[${img.x0.toFixed(2)},${img.y0.toFixed(2)},${img.x1.toFixed(2)},${img.y1.toFixed(2)}]):`
        );
        if (imageState.attached) {
            lines.push(
                `  The user captured this exact figure/table/equation region from p.${img.page}. The cropped PNG is already attached directly to this conversation — inspect it together with the caption and page text below, and answer immediately in 0 tool calls citing p.${img.page}. NEVER call \`read\` on any image file and NEVER call \`paper_read_pages\` for p.${img.page}.`
            );
        } else {
            lines.push(
                `  NOTE: The cropped PNG is NOT attached (${imageState.blockedReason ?? "active model does not support image input"}). Do NOT claim you can see the image; answer strictly from the caption and page text below (citing p.${img.page}), and explicitly note visual-only details that require a vision model.`
            );
        }
        if (snapshot.imageCaptionContext && snapshot.imageCaptionContext.trim().length > 0) {
            lines.push(`- Caption & Referencing Context (p.${img.page}):`);
            lines.push(`"""\n${snapshot.imageCaptionContext.slice(0, 3000)}\n"""`);
        }
        if (snapshot.currentPageExcerpt && snapshot.currentPageExcerpt.trim().length > 0) {
            lines.push(`- Accompanying Full Page Text on p.${img.page} (already provided — do not re-read p.${img.page}):`);
            lines.push(`"""\n${snapshot.currentPageExcerpt.slice(0, 8000)}\n"""`);
        }
    } else if (snapshot.selection?.text) {
        lines.push(`- Active User Selection (p.${snapshot.selection.page}):`);
        lines.push(`"""\n${snapshot.selection.text.slice(0, 2000)}\n"""`);
        if (snapshot.selectionContext) {
            lines.push(`- Surrounding Paragraph Context on p.${snapshot.selection.page}:`);
            lines.push(`"""\n${snapshot.selectionContext.slice(0, 3200)}\n"""`);
        } else if (snapshot.currentPageExcerpt) {
            lines.push(`- Current Page Text (p.${snapshot.currentPage}):`);
            lines.push(`"""\n${snapshot.currentPageExcerpt.slice(0, 6000)}\n"""`);
        }
    } else if (snapshot.currentPageExcerpt) {
        lines.push(`- Current Page Text (p.${snapshot.currentPage}):`);
        lines.push(`"""\n${snapshot.currentPageExcerpt.slice(0, 6000)}\n"""`);
    }

    // Persistent reading memory (cached in-memory per (paperID, dbStamp) -> 0 sqlite3 spawns on hot turns!)
    const memoryPaperID = snapshot.paperID || getPaperRowCached(snapshot, cacheEntry)?.id;
    if (memoryPaperID) {
        const memories = getMemoryRowsCached(memoryPaperID, cacheEntry);
        if (memories.length > 0) {
            lines.push("- Saved Reading Memory (glossary & notes for this document):");
            for (const m of memories) {
                const pg = m.page_number ? ` (p.${m.page_number})` : "";
                lines.push(`  [${m.kind}] ${m.entry_key}${pg}: ${m.content.slice(0, 220)}`);
            }
        }
    }

    return lines.join("\n");
}

function formatPaperSummary(paper: PaperRow | null, ctx: PaperContextSnapshot | null): string {
    const lines: string[] = [];
    const title = paper?.title || ctx?.documentTitle || "Unknown Document";
    lines.push(`Title: ${title}`);
    const authors = paper?.authors_text || ctx?.authors?.join(", ") || "";
    if (authors) lines.push(`Authors: ${authors}`);
    const meta = [paper?.year || ctx?.year, paper?.venue || ctx?.venue, paper?.doi || ctx?.doi].filter(Boolean);
    if (meta.length > 0) lines.push(`Meta: ${meta.join(" | ")}`);
    const paperID = paper?.id || ctx?.paperID;
    const zKey = paper?.source_item_key || ctx?.zoteroItemKey;
    const attKey = paper?.source_attachment_key || ctx?.zoteroAttachmentKey;
    if (paperID || zKey || attKey) {
        lines.push(`IDs: paper_id=${paperID ?? "-"} zotero_item=${zKey ?? "-"} zotero_attachment=${attKey ?? "-"}`);
    }
    if (ctx) {
        const sec = ctx.currentSectionPath?.length
            ? ` | section=${ctx.currentSectionPath.join(" > ")}${ctx.currentSectionPageRange ? ` (${ctx.currentSectionPageRange})` : ""}`
            : "";
        lines.push(`Viewer: page ${ctx.currentPage}/${ctx.pageCount}${sec} | pdf=${ctx.pdfPath}`);
    } else if (paper) {
        lines.push(`PDF: ${paper.pdf_path} (${paper.indexed_page_count}/${paper.page_count} pages indexed)`);
    }
    const tags = paper?.tags_text || ctx?.tags?.join(", ") || "";
    if (tags) lines.push(`Tags: ${tags}`);
    const abstractText = paper?.abstract_text || ctx?.abstractText;
    if (abstractText) lines.push(`Abstract:\n${abstractText}`);
    const notes = paper?.notes || ctx?.notes;
    if (notes) lines.push(`Zotero Notes:\n${notes}`);
    return lines.join("\n");
}

function searchPagesInSQLite(
    paperID: string,
    rawQuery: string,
    startPage?: number,
    endPage?: number,
    limit = 8
): Array<{ page_number: number; snippet: string }> {
    const trimmed = rawQuery.trim();
    if (!trimmed) return [];
    const lo = Math.max(1, startPage ?? 1);
    const hi = Math.max(lo, endPage ?? 1_000_000);
    const pageFilter = `CAST(page_number AS INTEGER) BETWEEN ${lo} AND ${hi}`;
    let hits: Array<{ page_number: number; snippet: string }> = [];

    // 1. unicode61 FTS5 for Latin words
    if (!containsCJK(trimmed)) {
        const fts = buildFTSQuery(trimmed);
        if (fts) {
            hits = querySQLite<{ page_number: number; snippet: string }>(
                `SELECT CAST(page_number AS INTEGER) AS page_number,
                        snippet(paper_pages_fts, 2, '[', ']', '…', 28) AS snippet
                 FROM paper_pages_fts
                 WHERE paper_id = ${sqlLiteral(paperID)}
                   AND ${pageFilter}
                   AND paper_pages_fts MATCH ${sqlLiteral(fts)}
                 ORDER BY bm25(paper_pages_fts) ASC
                 LIMIT ${limit};`
            );
        }
    }

    // 2. Multi-token Trigram FTS5 + short-token LIKE (handles space-separated Chinese keywords like "固定学习率 震荡")
    if (hits.length === 0) {
        const tokens = trimmed.split(/\s+/).filter(Boolean);
        const triTokens = tokens.filter((t) => t.length >= 3);
        const shortTokens = tokens.filter((t) => t.length < 3);

        if (triTokens.length > 0) {
            const andMatch = triTokens.map((t) => `"${t.replace(/"/g, '""')}"`).join(" AND ");
            const shortClauses = shortTokens.map((t) => ` AND text LIKE ${sqlLiteral(`%${t}%`)}`).join("");
            hits = querySQLite<{ page_number: number; snippet: string }>(
                `SELECT CAST(page_number AS INTEGER) AS page_number,
                        snippet(paper_pages_trigram, 2, '[', ']', '…', 28) AS snippet
                 FROM paper_pages_trigram
                 WHERE paper_id = ${sqlLiteral(paperID)}
                   AND ${pageFilter}
                   AND paper_pages_trigram MATCH ${sqlLiteral(andMatch)}${shortClauses}
                 ORDER BY bm25(paper_pages_trigram) ASC
                 LIMIT ${limit};`
            );

            // Relaxed OR fallback across trigram tokens when strict AND misses
            if (hits.length === 0 && (triTokens.length > 1 || shortTokens.length > 0)) {
                const orMatch = triTokens.map((t) => `"${t.replace(/"/g, '""')}"`).join(" OR ");
                hits = querySQLite<{ page_number: number; snippet: string }>(
                    `SELECT CAST(page_number AS INTEGER) AS page_number,
                            snippet(paper_pages_trigram, 2, '[', ']', '…', 28) AS snippet
                     FROM paper_pages_trigram
                     WHERE paper_id = ${sqlLiteral(paperID)}
                       AND ${pageFilter}
                       AND paper_pages_trigram MATCH ${sqlLiteral(orMatch)}
                     ORDER BY bm25(paper_pages_trigram) ASC
                     LIMIT ${limit};`
                );
            }
        }

        // 3. Exact LIKE fallback (essential for 1-2 char CJK terms like "熵", "梯度 震荡", or short symbols)
        if (hits.length === 0 && tokens.length > 0) {
            const andLike = tokens.map((t) => `text LIKE ${sqlLiteral(`%${t}%`)}`).join(" AND ");
            let likeRows = querySQLite<{ page_number: number; text: string }>(
                `SELECT page_number, text
                 FROM paper_pages
                 WHERE paper_id = ${sqlLiteral(paperID)}
                   AND page_number BETWEEN ${lo} AND ${hi}
                   AND ${andLike}
                 ORDER BY page_number ASC
                 LIMIT ${limit};`
            );
            if (likeRows.length === 0 && tokens.length > 1) {
                const orLike = tokens.map((t) => `text LIKE ${sqlLiteral(`%${t}%`)}`).join(" OR ");
                likeRows = querySQLite<{ page_number: number; text: string }>(
                    `SELECT page_number, text
                     FROM paper_pages
                     WHERE paper_id = ${sqlLiteral(paperID)}
                       AND page_number BETWEEN ${lo} AND ${hi}
                       AND (${orLike})
                     ORDER BY page_number ASC
                     LIMIT ${limit};`
                );
            }
            hits = likeRows.map((r) => {
                const anchor = tokens.find((t) => r.text.toLowerCase().includes(t.toLowerCase())) ?? tokens[0];
                const idx = r.text.toLowerCase().indexOf(anchor.toLowerCase());
                const start = Math.max(0, idx - 50);
                const end = Math.min(r.text.length, (idx >= 0 ? idx + anchor.length : 0) + 90);
                const snippet = `${start > 0 ? "…" : ""}${r.text.slice(start, end).replace(/\s+/g, " ")}${end < r.text.length ? "…" : ""}`;
                return { page_number: r.page_number, snippet };
            });
        }
    }

    return hits;
}

export default function (pi: ExtensionAPI) {
    let contextWatcher: FSWatcher | null = null;
    let watchTimer: ReturnType<typeof setTimeout> | null = null;
    let contextWatchRetryTimer: ReturnType<typeof setTimeout> | null = null;
    let agentModeWatcher: FSWatcher | null = null;
    let modeWatchTimer: ReturnType<typeof setTimeout> | null = null;
    let modeWatchRetryTimer: ReturnType<typeof setTimeout> | null = null;
    let isSessionShutdown = false;

    let lastAttachedImagePath: string | null = null;
    let imageAttachmentBlockedPath: string | null = null;
    let imageAttachmentBlockedReason: string | null = null;
    let lastAppliedModeUpdatedAt: number | null = null;
    let lastAppliedReadingModeSignature: string | null = null;
    let lastAppliedTerminalTheme: MathTheme | null = null;
    let activeLanguage: PaperTermLanguage = resolveLanguageSetting(readAgentModeConfig());
    let autoSwitchVisionForFigures = true;
    let isInternalModelSwitch = false;
    let workingClearedForTurn = false;

    const isChineseUI = (): boolean => resolveUIIsChinese(activeLanguage);

    let configuredReadingMode: AgentReadingMode = "inherit";
    let manualSessionModeOverride: ManualSessionMode | null = null;
    let activePaperKey: string | null = null;
    let runStartedPaperKey: string | null = null;
    let priorAssistantTurnsOnPaper = 0;
    let lastContextTokensOnPaper = 0;
    let lastAutoRouteReason: AutoRouteReason | null = null;

    let lastStatusText: string | null = null;
    let lastWidgetLine: string | null = null;
    let hasActiveWidget = false;

    const getEffectiveReadingMode = (): AgentReadingMode | "lite" | "max" => {
        return manualSessionModeOverride ?? configuredReadingMode;
    };

    const isAutoRoutingActive = (): boolean => getEffectiveReadingMode() === "auto";

    const resolvePaperKey = (snapshot: PaperContextSnapshot | null): string | null => {
        if (!snapshot) return null;
        const key = (snapshot.paperID || snapshot.pdfPath || "").trim();
        return key.length > 0 ? key : null;
    };

    const resetPaperTurnState = (nextPaperKey: string | null) => {
        activePaperKey = nextPaperKey;
        priorAssistantTurnsOnPaper = 0;
        lastContextTokensOnPaper = 0;
        lastAutoRouteReason = null;
    };

    const syncPaperSessionState = (snapshot: PaperContextSnapshot | null) => {
        const nextKey = resolvePaperKey(snapshot);
        if (nextKey !== activePaperKey) {
            resetPaperTurnState(nextKey);
        }
    };

    const safeGetThinkingLevel = (ctx?: ExtensionContext): SessionThinkingLevel => {
        try {
            return pi.getThinkingLevel();
        } catch {
            return (ctx?.thinkingLevel ?? "off") as SessionThinkingLevel;
        }
    };

    const setModelWithThinking = async (
        candidate: SessionModel,
        targetThinking: SessionThinkingLevel
    ): Promise<boolean> => {
        isInternalModelSwitch = true;
        try {
            const switched = await pi.setModel(candidate);
            if (!switched) return false;
            pi.setThinkingLevel(targetThinking);
            return true;
        } catch {
            return false;
        } finally {
            isInternalModelSwitch = false;
        }
    };

    const applyFastVisionAndThinking = async (
        ctx: ExtensionContext | undefined,
        targetThinking: SessionThinkingLevel,
        preferFastVision: boolean
    ): Promise<void> => {
        let switchedModel = false;
        if (preferFastVision) {
            const currentModel = ctx?.model;
            const needsFastVision = !modelSupportsImage(currentModel) || isHeavyModelName(currentModel);
            if (needsFastVision) {
                const candidate = pickVisionModel(ctx, { fastOnly: true });
                if (candidate && !sameModel(candidate, currentModel)) {
                    switchedModel = await setModelWithThinking(candidate, targetThinking);
                }
            }
        }
        if (!switchedModel) {
            isInternalModelSwitch = true;
            try {
                pi.setThinkingLevel(targetThinking);
            } catch {
                // Ignore if runtime is not ready for thinking level change.
            } finally {
                isInternalModelSwitch = false;
            }
        }
    };

    const refreshUI = (ctx: ExtensionContext | undefined) => {
        const snapshot = readActiveContext();
        syncPaperSessionState(snapshot);
        if (!ctx?.hasUI) return;
        const zh = isChineseUI();
        const speed = describeSpeedTier(safeGetThinkingLevel(ctx), ctx.model, {
            isAutoMode: isAutoRoutingActive(),
            lastAutoRouteReason,
            isChinese: zh,
        });

        const nextStatus =
            snapshot !== null
                ? formatStatusBar(snapshot, speed, zh)
                : ctx.mode === "tui" || lastStatusText !== null
                  ? formatStatusBar(null, speed, zh)
                  : null;
        if (nextStatus !== null && nextStatus !== lastStatusText) {
            lastStatusText = nextStatus;
            ctx.ui.setStatus("paper-term", nextStatus);
        }

        const nextWidget = formatContextWidgetLine(snapshot, speed, {
            lastAttachedImagePath,
            modelHasVision: modelSupportsImage(ctx.model),
            autoSwitchVision: autoSwitchVisionForFigures,
            isChinese: zh,
        });
        if (nextWidget) {
            if (!hasActiveWidget || nextWidget !== lastWidgetLine) {
                hasActiveWidget = true;
                lastWidgetLine = nextWidget;
                ctx.ui.setWidget("paper-term-ctx", [nextWidget], { placement: "aboveEditor" });
            }
        } else if (hasActiveWidget) {
            hasActiveWidget = false;
            lastWidgetLine = null;
            ctx.ui.setWidget("paper-term-ctx", undefined);
        }
    };

    const readingModeSignature = (config: AgentModeConfig): string =>
        `${config.mode}|${config.thinkingLevel ?? ""}|${config.preferFastVisionModel ? 1 : 0}`;

    const applyTerminalTheme = (ctx: ExtensionContext | undefined, targetTheme: MathTheme): boolean => {
        if (lastAppliedTerminalTheme === targetTheme) {
            return false;
        }
        // 1. Update MathJax theme FIRST so ctx.ui.setTheme(themeObj) -> ui.invalidate()
        //    re-renders existing assistant markdown/LaTeX equations with the new theme palette.
        setSessionMathTheme(targetTheme);
        lastAppliedTerminalTheme = targetTheme;
        // 2. Always pass a Theme instance from ctx.ui.getTheme(...) so ~/.pi/agent/settings.json is never mutated.
        if (ctx?.hasUI) {
            const themeObj = ctx.ui.getTheme?.(targetTheme);
            if (themeObj) {
                ctx.ui.setTheme(themeObj);
            }
        }
        return true;
    };

    const applyAgentModeConfig = async (
        config: AgentModeConfig,
        ctx: ExtensionContext | undefined,
        source: "startup" | "watch"
    ) => {
        autoSwitchVisionForFigures = config.autoSwitchVisionForFigures;

        // Always hot-reload terminal theme & language independently of manualSessionModeOverride
        // (/fast, /deep, /max) and even if updatedAt did not advance.
        applyTerminalTheme(ctx, resolveTerminalTheme(config));
        const nextLanguage = resolveLanguageSetting(config);
        if (nextLanguage !== activeLanguage) {
            activeLanguage = nextLanguage;
            staticPromptCache.clear();
        }

        const nextModeSig = readingModeSignature(config);
        const readingModeChanged =
            lastAppliedReadingModeSignature === null || nextModeSig !== lastAppliedReadingModeSignature;

        if (lastAppliedModeUpdatedAt !== null && config.updatedAt <= lastAppliedModeUpdatedAt) {
            refreshUI(ctx);
            return;
        }
        lastAppliedModeUpdatedAt = config.updatedAt;

        // Preserve any user-pinned /fast, /deep, /max override when only terminalTheme/language
        // (or non-mode flags) changed in agent-mode.json.
        if (source === "watch" && !readingModeChanged) {
            refreshUI(ctx);
            return;
        }

        lastAppliedReadingModeSignature = nextModeSig;
        configuredReadingMode = config.mode;
        manualSessionModeOverride = null;
        lastAutoRouteReason = null;

        const zh = isChineseUI();
        if (config.mode === "inherit") {
            refreshUI(ctx);
            if (source === "watch" && ctx?.hasUI) {
                ctx.ui.notify(
                    zh ? "阅读速度模式已切换为：跟随全局配置" : "Reading speed synced: Follow global config",
                    "info"
                );
            }
            return;
        }

        const defaultThinkingForMode: SessionThinkingLevel = config.mode === "deep" ? "high" : "off";
        const targetThinking: SessionThinkingLevel = config.thinkingLevel ?? defaultThinkingForMode;
        await applyFastVisionAndThinking(ctx, targetThinking, config.preferFastVisionModel);

        refreshUI(ctx);
        if (source === "watch" && ctx?.hasUI) {
            const speed = describeSpeedTier(safeGetThinkingLevel(ctx), ctx.model, {
                isAutoMode: isAutoRoutingActive(),
                lastAutoRouteReason,
                isChinese: zh,
            });
            const notice = isAutoRoutingActive()
                ? zh
                    ? `阅读模式已同步：${speed.widgetBadge}（自动按问题与图表路由，仅当前会话）`
                    : `Reading mode synced: ${speed.widgetBadge} (auto-routes by prompt & figure, session-only)`
                : zh
                  ? `阅读速度已同步：${speed.widgetBadge}（仅当前会话）`
                  : `Reading speed synced: ${speed.widgetBadge} (session-only)`;
            ctx.ui.notify(notice, "info");
        }
    };

    const ensureVisionModelForImage = async (
        ctx: ExtensionContext | undefined,
        img: PaperImageSelection
    ): Promise<{ ok: boolean; reason?: string }> => {
        if (modelSupportsImage(ctx?.model)) {
            imageAttachmentBlockedPath = null;
            imageAttachmentBlockedReason = null;
            return { ok: true };
        }

        // Refresh the auto-switch preference without overriding session-local thinking level.
        const latestMode = readAgentModeConfig();
        if (latestMode) {
            autoSwitchVisionForFigures = latestMode.autoSwitchVisionForFigures;
        }
        const zh = isChineseUI();

        if (autoSwitchVisionForFigures) {
            const candidate = pickVisionModel(ctx, { fastOnly: false });
            if (candidate) {
                const keepThinking = safeGetThinkingLevel(ctx);
                const switched = await setModelWithThinking(candidate, keepThinking);
                if (switched && modelSupportsImage(ctx?.model)) {
                    imageAttachmentBlockedPath = null;
                    imageAttachmentBlockedReason = null;
                    refreshUI(ctx);
                    if (ctx?.hasUI) {
                        ctx.ui.notify(
                            zh
                                ? `🖼 已为选区图自动切换视觉模型：${shortModelName(candidate)} (thinking=${safeGetThinkingLevel(ctx)})`
                                : `🖼 Auto-switched to vision model for crop: ${shortModelName(candidate)} (thinking=${safeGetThinkingLevel(ctx)})`,
                            "info"
                        );
                    }
                    return { ok: true };
                }
            }
            const reason = zh
                ? `当前模型 (${ctx?.model?.id ?? "unknown"}) 不支持图片输入且无可用视觉模型`
                : `Active model (${ctx?.model?.id ?? "unknown"}) does not support images and no vision model is available`;
            imageAttachmentBlockedPath = img.imagePath;
            imageAttachmentBlockedReason = reason;
            refreshUI(ctx);
            if (ctx?.hasUI) {
                ctx.ui.notify(
                    zh ? `⚠ ${reason}，已退回本页文字与图注回答。` : `⚠ ${reason}; falling back to page text & caption.`,
                    "warning"
                );
            }
            return { ok: false, reason };
        }

        const reason = zh
            ? `当前模型 (${ctx?.model?.id ?? "unknown"}) 不支持图片输入（自动切换视觉模型已关闭）`
            : `Active model (${ctx?.model?.id ?? "unknown"}) does not support images (auto-vision switch is off)`;
        imageAttachmentBlockedPath = img.imagePath;
        imageAttachmentBlockedReason = reason;
        refreshUI(ctx);
        if (ctx?.hasUI) {
            ctx.ui.notify(
                zh
                    ? `⚠ ${reason}，可用 /fast 切到视觉模型或退回本页文字回答。`
                    : `⚠ ${reason}; use /fast to switch to a vision model or rely on page text.`,
                "warning"
            );
        }
        return { ok: false, reason };
    };

    const startResilientDirectoryWatcher = (
        watchDir: string,
        targetName: string,
        onTargetChanged: () => void,
        setWatcher: (w: FSWatcher | null) => void,
        setDebounceTimer: (t: ReturnType<typeof setTimeout> | null) => void,
        getDebounceTimer: () => ReturnType<typeof setTimeout> | null,
        setRetryTimer: (t: ReturnType<typeof setTimeout> | null) => void,
        attempt = 0
    ) => {
        if (isSessionShutdown) return;
        if (!existsSync(watchDir)) {
            try {
                mkdirSync(watchDir, { recursive: true });
            } catch {
                // Retry below if directory cannot be created yet.
            }
        }
        if (existsSync(watchDir)) {
            try {
                const watcher = watch(watchDir, (_eventType, filename) => {
                    if (filename && filename !== targetName) return;
                    const existing = getDebounceTimer();
                    if (existing) clearTimeout(existing);
                    const timer = setTimeout(() => onTargetChanged(), 120);
                    timer.unref?.();
                    setDebounceTimer(timer);
                });
                watcher.unref?.();
                setWatcher(watcher);
                if (attempt > 0) {
                    onTargetChanged();
                }
                return;
            } catch {
                // Fall through to bounded retry below.
            }
        }
        if (attempt >= 10) return;
        const delayMs = Math.min(4000, 500 * Math.pow(2, Math.min(attempt, 3)));
        const retry = setTimeout(() => {
            setRetryTimer(null);
            startResilientDirectoryWatcher(
                watchDir,
                targetName,
                onTargetChanged,
                setWatcher,
                setDebounceTimer,
                getDebounceTimer,
                setRetryTimer,
                attempt + 1
            );
        }, delayMs);
        retry.unref?.();
        setRetryTimer(retry);
    };

    pi.on("session_start", async (_event, ctx) => {
        isSessionShutdown = false;
        zoteroApiCircuitOpen = false;
        manualSessionModeOverride = null;
        lastAppliedModeUpdatedAt = null;
        lastAppliedReadingModeSignature = null;
        lastAppliedTerminalTheme = null;
        runStartedPaperKey = null;
        resetPaperTurnState(resolvePaperKey(readActiveContext()));

        const initialMode = readAgentModeConfig();
        activeLanguage = resolveLanguageSetting(initialMode);
        // Apply terminal theme (MathJax + pi TUI Theme instance) without mutating ~/.pi/agent/settings.json.
        applyTerminalTheme(ctx, resolveTerminalTheme(initialMode));

        if (initialMode) {
            await applyAgentModeConfig(initialMode, ctx, "startup");
        } else {
            refreshUI(ctx);
        }

        // Watch live context.json updates from the left PDF viewer (creates watchDir on cold start if needed).
        const contextPath = getContextPath();
        if (contextPath) {
            contextWatcher?.close();
            contextWatcher = null;
            if (contextWatchRetryTimer) {
                clearTimeout(contextWatchRetryTimer);
                contextWatchRetryTimer = null;
            }
            startResilientDirectoryWatcher(
                dirname(contextPath),
                basename(contextPath),
                () => refreshUI(ctx),
                (w) => {
                    contextWatcher = w;
                },
                (t) => {
                    watchTimer = t;
                },
                () => watchTimer,
                (t) => {
                    contextWatchRetryTimer = t;
                }
            );
        }

        // Watch live agent-mode.json updates from the macOS header pill / Settings window.
        const modePath = getAgentModeFilePath();
        agentModeWatcher?.close();
        agentModeWatcher = null;
        if (modeWatchRetryTimer) {
            clearTimeout(modeWatchRetryTimer);
            modeWatchRetryTimer = null;
        }
        startResilientDirectoryWatcher(
            dirname(modePath),
            basename(modePath),
            () => {
                const updated = readAgentModeConfig();
                if (updated) {
                    void applyAgentModeConfig(updated, ctx, "watch");
                }
            },
            (w) => {
                agentModeWatcher = w;
            },
            (t) => {
                modeWatchTimer = t;
            },
            () => modeWatchTimer,
            (t) => {
                modeWatchRetryTimer = t;
            }
        );
    });

    pi.on("session_shutdown", async () => {
        isSessionShutdown = true;
        if (watchTimer) clearTimeout(watchTimer);
        if (modeWatchTimer) clearTimeout(modeWatchTimer);
        if (contextWatchRetryTimer) clearTimeout(contextWatchRetryTimer);
        if (modeWatchRetryTimer) clearTimeout(modeWatchRetryTimer);
        watchTimer = null;
        modeWatchTimer = null;
        contextWatchRetryTimer = null;
        modeWatchRetryTimer = null;
        contextWatcher?.close();
        contextWatcher = null;
        agentModeWatcher?.close();
        agentModeWatcher = null;
        lastAttachedImagePath = null;
        imageAttachmentBlockedPath = null;
        imageAttachmentBlockedReason = null;
        lastAppliedModeUpdatedAt = null;
        lastAppliedReadingModeSignature = null;
        lastAppliedTerminalTheme = null;
        activeLanguage = resolveLanguageSetting(null);
        setSessionMathTheme(null);
        lastStatusText = null;
        lastWidgetLine = null;
        hasActiveWidget = false;
        workingClearedForTurn = false;
        configuredReadingMode = "inherit";
        manualSessionModeOverride = null;
        runStartedPaperKey = null;
        resetPaperTurnState(null);
        zoteroApiCircuitOpen = false;
        paperCache.clear();
        staticPromptCache.clear();
    });

    pi.on("model_select", async (_event, ctx) => {
        if (isInternalModelSwitch) return;
        refreshUI(ctx);
    });

    pi.on("thinking_level_select", async (_event, ctx) => {
        if (isInternalModelSwitch) return;
        refreshUI(ctx);
    });

    // Zero-click image region attachment with vision-safe auto-switch: when user right-drags a figure/formula
    // region on the left PDF and types any question on the right, ensure a vision-capable model is active
    // and attach the cropped PNG directly into the user turn!
    pi.on("input", async (event, ctx) => {
        // Never intercept slash commands (e.g., /model, /clear, /math, /fast, /lite, /deep).
        if (event.text.trim().startsWith("/")) {
            return { action: "continue" };
        }
        const snapshot = readActiveContext();
        const img = snapshot?.imageSelection;
        if (!img?.imagePath || !existsSync(img.imagePath)) {
            lastAttachedImagePath = null;
            imageAttachmentBlockedPath = null;
            imageAttachmentBlockedReason = null;
            return { action: "continue" };
        }
        // Avoid re-uploading identical PNG bytes on subsequent follow-up turns in the same session.
        if (lastAttachedImagePath === img.imagePath) {
            return { action: "continue" };
        }
        const visionCheck = await ensureVisionModelForImage(ctx, img);
        if (!visionCheck.ok) {
            return { action: "continue" };
        }
        try {
            const base64 = readFileSync(img.imagePath).toString("base64");
            lastAttachedImagePath = img.imagePath;
            imageAttachmentBlockedPath = null;
            imageAttachmentBlockedReason = null;
            refreshUI(ctx);
            const mergedImages = [...(event.images ?? []), { type: "image" as const, data: base64, mimeType: "image/png" }];
            return {
                action: "transform",
                text: event.text,
                images: mergedImages,
            };
        } catch {
            return { action: "continue" };
        }
    });

    // High-DPI LaTeX equation renderer for assistant responses in Ghostty Metal (Kitty Graphics Protocol)
    // + enhanced inline Unicode math polish.
    pi.registerMarkdownTransformer(
        (markdown, context) => {
            if (context.messageType !== "assistant") {
                return markdown;
            }
            return transformAssistantMathMarkdown(markdown, {
                isStreaming: context.isStreaming,
                availableWidth: context.availableWidth,
                appBinaryPath: resolveAppBinaryPath(),
            });
        },
        { messageTypes: ["assistant"] }
    );

    pi.on("before_agent_start", async (event, ctx) => {
        const snapshot = readActiveContext();
        syncPaperSessionState(snapshot);
        runStartedPaperKey = activePaperKey;

        const img = snapshot?.imageSelection;
        const hasValidImage = Boolean(img?.imagePath && existsSync(img.imagePath));
        const hasEventImages = event?.messageType === "user" && Array.isArray(event.images) && event.images.length > 0;
        const hasArmedImage = hasValidImage || hasEventImages;
        const userText = event?.messageType === "user" && typeof event.prompt === "string" ? event.prompt : "";

        // Deterministic 0-token Smart Router: runs in before_agent_start right before
        // AgentSession._recordSelection() & agent.prompt() -> createLoopConfig() reads
        // agent.state.thinkingLevel, so pi.setThinkingLevel() takes effect for the CURRENT turn.
        let autoDecision: AutoRouteDecision | null = null;
        if (isAutoRoutingActive() && event?.messageType === "user") {
            const currentThinking = safeGetThinkingLevel(ctx);
            autoDecision = routeAutoThinking({
                userText,
                snapshot,
                hasArmedImage,
                priorAssistantTurnsOnPaper,
                lastContextTokensOnPaper,
                currentThinkingLevel: currentThinking,
            });
            lastAutoRouteReason = autoDecision.reason;
            if (autoDecision.thinkingLevel !== currentThinking) {
                isInternalModelSwitch = true;
                try {
                    pi.setThinkingLevel(autoDecision.thinkingLevel);
                } catch {
                    // Ignore if runtime is not ready for thinking level change.
                } finally {
                    isInternalModelSwitch = false;
                }
            }
        }

        if (!snapshot) {
            refreshUI(ctx);
            return;
        }
        refreshUI(ctx);

        const zh = isChineseUI();
        const speed = describeSpeedTier(safeGetThinkingLevel(ctx), ctx?.model, {
            isAutoMode: isAutoRoutingActive(),
            lastAutoRouteReason,
            isChinese: zh,
        });
        const imageAttached =
            hasValidImage && modelSupportsImage(ctx?.model) && imageAttachmentBlockedPath !== img?.imagePath;

        workingClearedForTurn = false;
        if (ctx?.hasUI) {
            ctx.ui.setWorkingMessage(
                formatTurnWorkingMessage(snapshot, speed, {
                    imageAttached,
                    autoDecision,
                    isChinese: zh,
                })
            );
        }

        const paperKey = snapshot.paperID || snapshot.pdfPath;
        const cacheEntry = getOrCreatePaperCache(paperKey);
        const staticBlock = buildStaticSystemPromptBlock(snapshot, cacheEntry, activeLanguage);
        const volatileBlock = buildVolatileTurnContext(snapshot, cacheEntry, {
            attached: imageAttached,
            blockedReason: imageAttachmentBlockedReason ?? undefined,
        });
        const basePrompt = typeof event?.systemPrompt === "string" ? event.systemPrompt : "";

        return {
            systemPrompt: `${basePrompt}\n\n${staticBlock}`,
            message: {
                customType: "paper-term-turn-context",
                content: volatileBlock,
                display: false,
            },
        };
    });

    pi.on("tool_execution_start", async (event, ctx) => {
        workingClearedForTurn = false;
        if (ctx?.hasUI) {
            ctx.ui.setWorkingMessage(
                formatToolWorkingMessage(event.toolName, event.args as Record<string, unknown> | undefined, isChineseUI())
            );
        }
    });

    pi.on("message_update", async (event, ctx) => {
        if (!workingClearedForTurn && event.assistantMessageEvent?.type === "text_delta") {
            workingClearedForTurn = true;
            if (ctx?.hasUI) {
                ctx.ui.setWorkingMessage();
            }
        }
    });

    pi.on("agent_end", async (event, ctx) => {
        workingClearedForTurn = false;
        if (ctx?.hasUI) {
            ctx.ui.setWorkingMessage();
        }
        const snapshot = readActiveContext();
        const currentPaperKey = resolvePaperKey(snapshot);
        if (currentPaperKey !== activePaperKey) {
            resetPaperTurnState(currentPaperKey);
        } else if (runStartedPaperKey === activePaperKey) {
            const metrics = extractAssistantTurnMetrics(event?.messages);
            if (metrics.hasCompletedAssistant) {
                priorAssistantTurnsOnPaper += 1;
                if (metrics.contextTokens !== null) {
                    lastContextTokensOnPaper = metrics.contextTokens;
                } else {
                    const fallbackTokens = ctx?.getContextUsage?.()?.tokens;
                    if (typeof fallbackTokens === "number" && Number.isFinite(fallbackTokens) && fallbackTokens > 0) {
                        lastContextTokensOnPaper = fallbackTokens;
                    }
                }
            }
        }
        refreshUI(ctx);
    });

    // 1. Active paper + current selection + surrounding context
    pi.registerTool({
        name: "paper_current",
        label: "Active Paper",
        description:
            "Get full bibliographic metadata (Zotero title, authors, year, venue, abstract, notes), current section breadcrumb, user selection, and current/neighbor page text for the document open in paper_term.",
        promptSnippet: "Inspect active paper metadata, current section, selection, and current/neighbor page text.",
        parameters: Type.Object({
            includeNeighborPages: Type.Optional(
                Type.Boolean({ description: "Also include previous and next page text for surrounding context (default: false)." })
            ),
        }),
        async execute(_callId, params, _signal, _onUpdate, ctx) {
            const snapshot = readActiveContext();
            if (!snapshot) {
                return {
                    content: [{ type: "text", text: "No PDF is currently open in paper_term. Use `library_search` to inspect synced Zotero papers." }],
                    details: { open: false },
                };
            }

            const paperRow = resolvePaperRow();
            const sections: string[] = [formatPaperSummary(paperRow, snapshot)];

            if (snapshot.imageSelection?.imagePath && existsSync(snapshot.imageSelection.imagePath)) {
                const img = snapshot.imageSelection;
                sections.push(
                    `Active Image Region Selection (p.${img.page}, ${img.pixelWidth}x${img.pixelHeight}px, crop=[${img.x0.toFixed(2)},${img.y0.toFixed(2)},${img.x1.toFixed(2)},${img.y1.toFixed(2)}])`
                );
                if (snapshot.imageCaptionContext) {
                    sections.push(`Caption & Referencing Context (p.${img.page}):\n"""\n${snapshot.imageCaptionContext}\n"""`);
                }
            } else if (snapshot.selection?.text) {
                sections.push(`Active Selection (p.${snapshot.selection.page}):\n"""\n${snapshot.selection.text}\n"""`);
                if (snapshot.selectionContext) {
                    sections.push(`Surrounding Context (p.${snapshot.selection.page}):\n"""\n${snapshot.selectionContext}\n"""`);
                }
            }

            if (paperRow) {
                const delta = params.includeNeighborPages ? 1 : 0;
                const lo = Math.max(1, snapshot.currentPage - delta);
                const hi = Math.min(Math.max(snapshot.pageCount, lo), snapshot.currentPage + delta);
                const pages = querySQLite<{ page_number: number; text: string }>(
                    `SELECT page_number, text FROM paper_pages
                     WHERE paper_id = ${sqlLiteral(paperRow.id)} AND page_number BETWEEN ${lo} AND ${hi}
                     ORDER BY page_number ASC;`
                );
                if (pages.length > 0) {
                    for (const p of pages) {
                        sections.push(`--- Page ${p.page_number} ---\n${p.text}`);
                    }
                } else if (snapshot.currentPageExcerpt) {
                    sections.push(`--- Current Page ${snapshot.currentPage} Excerpt ---\n${snapshot.currentPageExcerpt}`);
                }
            } else if (snapshot.currentPageExcerpt) {
                sections.push(`--- Current Page ${snapshot.currentPage} Excerpt ---\n${snapshot.currentPageExcerpt}`);
            }

            const contentBlocks: Array<{ type: "text"; text: string } | { type: "image"; data: string; mimeType: string }> = [
                { type: "text", text: sections.join("\n\n") },
            ];
            const modelInput = ctx?.model?.input;
            const supportsImage = Array.isArray(modelInput) ? modelInput.includes("image") : false;
            if (supportsImage && snapshot.imageSelection?.imagePath && existsSync(snapshot.imageSelection.imagePath)) {
                try {
                    contentBlocks.push({
                        type: "image",
                        data: readFileSync(snapshot.imageSelection.imagePath).toString("base64"),
                        mimeType: "image/png",
                    });
                } catch {}
            }

            return {
                content: contentBlocks,
                details: { paperID: paperRow?.id ?? snapshot.paperID, currentPage: snapshot.currentPage },
            };
        },
    });

    // 2. Hierarchical Outline / Table of Contents (PageIndex-style structural map)
    pi.registerTool({
        name: "paper_outline",
        label: "Paper Outline",
        description:
            "Inspect the hierarchical Table of Contents (chapters, sections, subsections with exact start–end page spans) of the open paper/book or any indexed paper. Use this FIRST to navigate long books before reading specific pages.",
        promptSnippet: "Browse hierarchical chapters/sections and page ranges (PageIndex navigation for long books & papers).",
        parameters: Type.Object({
            paperId: Type.Optional(Type.String({ description: "Optional paper ID or Zotero key; defaults to active paper." })),
            maxLevel: Type.Optional(Type.Integer({ minimum: 0, maximum: 5, description: "Max heading depth to return (0 = chapters only, 1 = chapters + sections). Omit for full tree." })),
            query: Type.Optional(Type.String({ description: "Optional case-insensitive substring filter on heading titles." })),
            parentOrderIndex: Type.Optional(Type.Integer({ minimum: 0, description: "Optional order_index of a chapter node to expand only its child subsections." })),
        }),
        async execute(_callId, params) {
            const paperRow = resolvePaperRow(params.paperId);
            if (!paperRow) {
                return {
                    content: [{ type: "text", text: "Paper not found in local index." }],
                    details: { found: false },
                };
            }
            let nodes = loadOutlineRows(paperRow.id);
            if (nodes.length === 0) {
                return {
                    content: [
                        {
                            type: "text",
                            text: `No structured outline stored yet for "${paperRow.title}" (${paperRow.indexed_page_count}/${paperRow.page_count} pages indexed). You can inspect front matter with paper_read_pages(1, 3) or search directly with paper_search.`,
                        },
                    ],
                    details: { paperID: paperRow.id, count: 0 },
                };
            }

            if (typeof params.parentOrderIndex === "number") {
                const parentIdx = nodes.findIndex((n) => n.order_index === params.parentOrderIndex);
                if (parentIdx >= 0) {
                    const parent = nodes[parentIdx];
                    const children: OutlineRow[] = [parent];
                    for (let i = parentIdx + 1; i < nodes.length; i++) {
                        if (nodes[i].level <= parent.level) break;
                        children.push(nodes[i]);
                    }
                    nodes = children;
                }
            }
            if (typeof params.maxLevel === "number") {
                nodes = nodes.filter((n) => n.level <= params.maxLevel!);
            }
            if (params.query && params.query.trim().length > 0) {
                const needle = params.query.trim().toLowerCase();
                nodes = nodes.filter((n) => n.title.toLowerCase().includes(needle));
            }

            const maxItems = 120;
            const sliced = nodes.slice(0, maxItems);
            const formatted = sliced
                .map((n) => {
                    const indent = "  ".repeat(Math.min(n.level, 4));
                    const span = n.start_page === n.end_page ? `p.${n.start_page}` : `pp.${n.start_page}-${n.end_page}`;
                    return `${indent}[#${n.order_index}] ${n.title} (${span})`;
                })
                .join("\n");
            const truncationNote = nodes.length > maxItems ? `\n… (${nodes.length - maxItems} more entries; pass maxLevel, parentOrderIndex, or query to narrow.)` : "";

            return {
                content: [{ type: "text", text: `Outline for "${paperRow.title}" (${paperRow.page_count}p):\n${formatted}${truncationNote}` }],
                details: { paperID: paperRow.id, count: nodes.length },
            };
        },
    });

    // 3. Exact page reader
    pi.registerTool({
        name: "paper_read_pages",
        label: "Read Paper Pages",
        description:
            "Read exact page-numbered text from the active paper/book or any paper in the local SQLite index (max 8 pages per call). Falls back to Zotero Local API fulltext if not yet indexed.",
        promptSnippet: "Read exact page-numbered text (up to 8 pages per call) from the active document or any Zotero paper.",
        parameters: Type.Object({
            startPage: Type.Integer({ minimum: 1, description: "1-based start page number." }),
            endPage: Type.Optional(Type.Integer({ minimum: 1, description: "1-based inclusive end page number (defaults to startPage, max 8 pages per call)." })),
            paperId: Type.Optional(Type.String({ description: "Optional paper ID or Zotero item/attachment key. Defaults to the currently open paper." })),
        }),
        async execute(_callId, params) {
            const paperRow = resolvePaperRow(params.paperId);
            if (!paperRow) {
                return {
                    content: [{ type: "text", text: "Paper not found in local index. Open a PDF or pass a valid paperId / Zotero key from `library_search`." }],
                    details: { found: false },
                };
            }

            const start = Math.max(1, params.startPage);
            const end = Math.min(start + 7, Math.max(start, params.endPage ?? start));
            const rows = querySQLite<{ page_number: number; text: string }>(
                `SELECT page_number, text FROM paper_pages
                 WHERE paper_id = ${sqlLiteral(paperRow.id)} AND page_number BETWEEN ${start} AND ${end}
                 ORDER BY page_number ASC;`
            );

            if (rows.length > 0) {
                const outline = loadOutlineRows(paperRow.id);
                const body = rows
                    .map((r) => {
                        const sec = resolveSectionFromOutline(outline, r.page_number);
                        const secTag = sec ? ` | § ${sec.path.join(" > ")}` : "";
                        return `=== ${paperRow.title} — Page ${r.page_number}${secTag} ===\n${r.text}`;
                    })
                    .join("\n\n");
                return {
                    content: [{ type: "text", text: body }],
                    details: { paperID: paperRow.id, pages: rows.map((r) => r.page_number) },
                };
            }

            if (paperRow.source_attachment_key && paperRow.indexed_page_count === 0 && !zoteroApiCircuitOpen) {
                const ft = await fetchZoteroJSON<{ content?: string; indexedPages?: number; totalPages?: number }>(
                    `items/${paperRow.source_attachment_key}/fulltext`
                );
                if (ft?.content) {
                    const totalPages = Math.max(1, ft.totalPages || ft.indexedPages || 1);
                    const charsPerPage = Math.ceil(ft.content.length / totalPages);
                    const sliceStart = Math.max(0, (start - 1) * charsPerPage);
                    const sliceEnd = Math.min(ft.content.length, end * charsPerPage);
                    const excerpt = ft.content.slice(sliceStart, sliceEnd);
                    return {
                        content: [
                            {
                                type: "text",
                                text: `[Zotero fulltext fallback — approximate pages ${start}-${end} of ${totalPages} for "${paperRow.title}"]\n\n${excerpt}`,
                            },
                        ],
                        details: { paperID: paperRow.id, fallback: "zotero_fulltext" },
                    };
                }
            }

            return {
                content: [
                    {
                        type: "text",
                        text: `No indexed page text found for "${paperRow.title}" (pages ${start}-${end}). Open the PDF in paper_term to populate exact MuPDF page indexing.`,
                    },
                ],
                details: { paperID: paperRow.id, indexedPages: paperRow.indexed_page_count },
            };
        },
    });

    // 4. Section-scoped hybrid search (English unicode61 + Chinese/CJK trigram + short-term LIKE)
    pi.registerTool({
        name: "paper_search",
        label: "Search Current Paper",
        description:
            "Fast hybrid SQLite FTS5 search (English BM25 + Chinese/CJK trigram + symbol substring) inside the active paper/book or a specified paperId. Supports optional `startPage`/`endPage` to search within a single chapter.",
        promptSnippet: "Search inside the active paper/book (supports English, Chinese/CJK, formulas, and chapter page ranges).",
        parameters: Type.Object({
            query: Type.String({ description: "Keywords, Chinese terms, theorem name, symbol, or phrase to search." }),
            startPage: Type.Optional(Type.Integer({ minimum: 1, description: "Optional 1-based start page to scope search to a chapter/section." })),
            endPage: Type.Optional(Type.Integer({ minimum: 1, description: "Optional 1-based inclusive end page to scope search to a chapter/section." })),
            paperId: Type.Optional(Type.String({ description: "Optional paper ID or Zotero key; defaults to active paper." })),
            limit: Type.Optional(Type.Integer({ minimum: 1, maximum: 20, description: "Maximum page hits to return (default: 8)." })),
        }),
        async execute(_callId, params) {
            const paperRow = resolvePaperRow(params.paperId);
            if (!paperRow) {
                return {
                    content: [{ type: "text", text: "No matching paper found in local index." }],
                    details: { found: false },
                };
            }
            const limit = Math.min(20, Math.max(1, params.limit ?? 8));
            const hits = searchPagesInSQLite(paperRow.id, params.query, params.startPage, params.endPage, limit);
            if (hits.length === 0) {
                const scopeDesc =
                    params.startPage || params.endPage ? ` in pp.${params.startPage ?? 1}-${params.endPage ?? paperRow.page_count}` : "";
                return {
                    content: [
                        {
                            type: "text",
                            text: `No hits for "${params.query}"${scopeDesc} inside "${paperRow.title}" (${paperRow.indexed_page_count}/${paperRow.page_count} indexed pages).`,
                        },
                    ],
                    details: { paperID: paperRow.id, hits: 0 },
                };
            }
            const outline = loadOutlineRows(paperRow.id);
            const formatted = hits
                .map((h) => {
                    const sec = resolveSectionFromOutline(outline, h.page_number);
                    const secTag = sec ? ` [§ ${sec.path[sec.path.length - 1]}]` : "";
                    return `- p.${h.page_number}${secTag}: ${h.snippet}`;
                })
                .join("\n");
            return {
                content: [{ type: "text", text: `Matches in "${paperRow.title}":\n${formatted}` }],
                details: { paperID: paperRow.id, hits: hits.length },
            };
        },
    });

    // 5. Visual page/crop renderer via bundled MuPDF engine (solves complex math, tables, and diagrams)
    pi.registerTool({
        name: "paper_render_page",
        label: "Render PDF Page Image",
        description:
            "Render a 1-based page (or normalized crop region) of the open paper/book to a crisp PNG via native MuPDF so you can visually inspect complex equations, tables, charts, or figures. Gracefully degrades to raw page text on text-only models.",
        promptSnippet: "Render a PDF page or cropped region to PNG to visually read complex formulas, figures, and tables.",
        parameters: Type.Object({
            page: Type.Integer({ minimum: 1, description: "1-based page number to render." }),
            dpi: Type.Optional(Type.Integer({ minimum: 96, maximum: 240, description: "Render DPI (default: 150; use 200-220 with crop for dense formulas)." })),
            crop: Type.Optional(
                Type.Object({
                    x0: Type.Number({ minimum: 0, maximum: 0.98, description: "Normalized left coordinate (0..1)." }),
                    y0: Type.Number({ minimum: 0, maximum: 0.98, description: "Normalized top coordinate (0..1)." }),
                    x1: Type.Number({ minimum: 0.02, maximum: 1, description: "Normalized right coordinate (0..1)." }),
                    y1: Type.Number({ minimum: 0.02, maximum: 1, description: "Normalized bottom coordinate (0..1)." }),
                })
            ),
            paperId: Type.Optional(Type.String({ description: "Optional paper ID or Zotero key; defaults to active paper." })),
        }),
        async execute(_callId, params, _signal, _onUpdate, ctx) {
            const paperRow = resolvePaperRow(params.paperId);
            const activeCtx = readActiveContext();
            const pdfPath = paperRow?.pdf_path || activeCtx?.pdfPath;
            if (!pdfPath || !existsSync(pdfPath)) {
                return {
                    content: [{ type: "text", text: "PDF file not found for visual rendering." }],
                    details: { ok: false },
                };
            }

            const appBin = resolveAppBinaryPath();
            if (!appBin) {
                return {
                    content: [{ type: "text", text: "PaperTermApp native MuPDF renderer binary not found (`PAPER_TERM_APP_BIN`)." }],
                    details: { ok: false },
                };
            }

            const renderDir = join(tmpdir(), "paper_term_renders");
            mkdirSync(renderDir, { recursive: true });
            const dpi = Math.min(240, Math.max(96, params.dpi ?? 144));
            const cropTag = params.crop
                ? `_crop_${Math.round(params.crop.x0 * 100)}_${Math.round(params.crop.y0 * 100)}_${Math.round(params.crop.x1 * 100)}_${Math.round(params.crop.y1 * 100)}`
                : "";
            const outPng = join(renderDir, `page_${params.page}_${dpi}dpi${cropTag}_${Date.now()}.png`);

            const cliArgs = ["--render-page", pdfPath, String(params.page), outPng, "--dpi", String(dpi)];
            if (params.crop) {
                cliArgs.push("--crop", `${params.crop.x0},${params.crop.y0},${params.crop.x1},${params.crop.y1}`);
            }

            let meta: { ok: boolean; path: string; page: number; pageCount: number; width: number; height: number };
            try {
                const stdout = execFileSync(appBin, cliArgs, { encoding: "utf8", timeout: 15000 }).trim();
                meta = JSON.parse(stdout);
            } catch (err) {
                const msg = err instanceof Error ? err.message : String(err);
                return {
                    content: [{ type: "text", text: `Failed to render page ${params.page}: ${msg}` }],
                    details: { ok: false },
                };
            }

            const modelInput = ctx?.model?.input;
            const supportsImage = Array.isArray(modelInput) ? modelInput.includes("image") : false;

            if (supportsImage && existsSync(meta.path)) {
                const base64 = readFileSync(meta.path).toString("base64");
                return {
                    content: [
                        {
                            type: "text",
                            text: `Rendered page ${meta.page}/${meta.pageCount} (${meta.width}x${meta.height}px, ${dpi} DPI) at ${meta.path}. Inspect the image carefully for equations, tables, and figures.`,
                        },
                        {
                            type: "image",
                            data: base64,
                            mimeType: "image/png",
                        },
                    ],
                    details: meta,
                };
            }

            // Graceful degradation for text-only models: return PNG path + exact indexed page text.
            let fallbackText = "";
            if (paperRow) {
                const rows = querySQLite<{ text: string }>(
                    `SELECT text FROM paper_pages WHERE paper_id = ${sqlLiteral(paperRow.id)} AND page_number = ${params.page} LIMIT 1;`
                );
                fallbackText = rows[0]?.text ?? "";
            }
            return {
                content: [
                    {
                        type: "text",
                        text:
                            `Rendered page ${meta.page}/${meta.pageCount} PNG (${meta.width}x${meta.height}px) to ${meta.path}.\n` +
                            `Note: Active model (${ctx?.model?.id ?? "unknown"}) does not accept image inputs directly; switch to a multimodal model to inspect the rendered PNG, or inspect the extracted page text below:\n\n` +
                            (fallbackText || "(No extracted page text available.)"),
                    },
                ],
                details: { ...meta, degradedToText: true },
            };
        },
    });

    // 6. Per-book/paper persistent memory: READ
    pi.registerTool({
        name: "paper_memory_get",
        label: "Get Reading Memory",
        description:
            "Read persistent reading memory (symbol glossary, chapter summaries, key takeaways) saved for the active paper/book across sessions.",
        promptSnippet: "Read saved symbol glossary, chapter summaries, and notes for the active book/paper.",
        parameters: Type.Object({
            kind: Type.Optional(
                Type.Union([Type.Literal("glossary"), Type.Literal("summary"), Type.Literal("note"), Type.Literal("question")], {
                    description: "Optional filter by memory category.",
                })
            ),
            paperId: Type.Optional(Type.String({ description: "Optional paper ID or Zotero key; defaults to active paper." })),
        }),
        async execute(_callId, params) {
            const paperRow = resolvePaperRow(params.paperId);
            if (!paperRow) {
                return { content: [{ type: "text", text: "No matching paper found in local index." }], details: { count: 0 } };
            }
            const rows = loadMemoryRows(paperRow.id, params.kind, 60);
            if (rows.length === 0) {
                return {
                    content: [{ type: "text", text: `No reading memory saved yet for "${paperRow.title}".` }],
                    details: { paperID: paperRow.id, count: 0 },
                };
            }
            const text = rows
                .map((r) => `- [${r.kind}] **${r.entry_key}**${r.page_number ? ` (p.${r.page_number})` : ""}: ${r.content}`)
                .join("\n");
            return {
                content: [{ type: "text", text: `Saved reading memory for "${paperRow.title}":\n${text}` }],
                details: { paperID: paperRow.id, count: rows.length },
            };
        },
    });

    // 7. Per-book/paper persistent memory: SAVE
    pi.registerTool({
        name: "paper_memory_save",
        label: "Save Reading Memory",
        description:
            "Save or update a persistent reading memory entry (e.g., symbol definition in glossary, chapter summary, or takeaway note) for the active book/paper so future sessions remember it automatically.",
        promptSnippet: "Persist a symbol definition, chapter summary, or note into this document's cross-session reading memory.",
        parameters: Type.Object({
            kind: Type.Union([Type.Literal("glossary"), Type.Literal("summary"), Type.Literal("note"), Type.Literal("question")], {
                description: "Entry category: `glossary` for symbols/terms, `summary` for chapter/section recaps, `note` for key takeaways.",
            }),
            key: Type.String({ description: "Short unique key (e.g., 'alpha', 'ch3-method', 'core-claim')." }),
            content: Type.String({ description: "Concise, accurate explanation or summary grounded in the document." }),
            page: Type.Optional(Type.Integer({ minimum: 1, description: "Optional 1-based page number where this appears." })),
            paperId: Type.Optional(Type.String({ description: "Optional paper ID or Zotero key; defaults to active paper." })),
        }),
        async execute(_callId, params) {
            const paperRow = resolvePaperRow(params.paperId);
            if (!paperRow) {
                return { content: [{ type: "text", text: "No matching paper found to attach reading memory." }], details: { saved: false } };
            }
            const cleanKey = params.key.trim();
            const cleanContent = params.content.trim();
            if (!cleanKey || !cleanContent) {
                return { content: [{ type: "text", text: "Both `key` and `content` must be non-empty." }], details: { saved: false } };
            }
            const nowSec = Date.now() / 1000;
            const pageSQL = typeof params.page === "number" ? String(Math.max(1, params.page)) : "NULL";
            const ok = execSQLiteWrite(
                `INSERT INTO paper_memory (paper_id, kind, entry_key, content, page_number, updated_at)
                 VALUES (${sqlLiteral(paperRow.id)}, ${sqlLiteral(params.kind)}, ${sqlLiteral(cleanKey)}, ${sqlLiteral(cleanContent)}, ${pageSQL}, ${nowSec})
                 ON CONFLICT(paper_id, kind, entry_key) DO UPDATE SET
                   content = excluded.content,
                   page_number = excluded.page_number,
                   updated_at = excluded.updated_at;`
            );
            if (!ok) {
                return { content: [{ type: "text", text: "Failed to persist reading memory to SQLite." }], details: { saved: false } };
            }
            invalidatePaperCache(paperRow.id);
            return {
                content: [
                    {
                        type: "text",
                        text: `Saved [${params.kind}] "${cleanKey}"${params.page ? ` (p.${params.page})` : ""} to reading memory for "${paperRow.title}".`,
                    },
                ],
                details: { saved: true, paperID: paperRow.id, kind: params.kind, key: cleanKey },
            };
        },
    });

    // 8. Cross-library Zotero search
    pi.registerTool({
        name: "library_search",
        label: "Search Zotero Library",
        description:
            "Search the local paper_term SQLite index (synced from Zotero) across titles, authors, abstracts, tags, notes, and indexed pages (English + Chinese/CJK). Also queries Zotero Local API fulltext.",
        promptSnippet: "Search across all papers and books synced from Zotero (titles, authors, notes, and fulltext).",
        parameters: Type.Object({
            query: Type.String({ description: "Search query (title, author, concept, tag, or fulltext keywords)." }),
            limit: Type.Optional(Type.Integer({ minimum: 1, maximum: 25, description: "Max papers to return (default: 10)." })),
        }),
        async execute(_callId, params) {
            const limit = Math.min(25, Math.max(1, params.limit ?? 10));
            const raw = params.query.trim();
            const fts = buildFTSQuery(raw);

            interface SearchRow {
                id: string;
                source_item_key: string | null;
                title: string;
                authors_text: string;
                year: string | null;
                venue: string | null;
                indexed_page_count: number;
                page_count: number;
                snippet: string;
            }

            let rows: SearchRow[] = [];
            if (fts && !containsCJK(raw)) {
                rows = querySQLite<SearchRow>(
                    `SELECT p.id, p.source_item_key, p.title, p.authors_text, p.year, p.venue, p.indexed_page_count, p.page_count,
                            snippet(papers_fts, -1, '[', ']', '…', 20) AS snippet
                     FROM papers_fts
                     JOIN papers p ON p.id = papers_fts.paper_id
                     WHERE papers_fts MATCH ${sqlLiteral(fts)}
                     ORDER BY bm25(papers_fts, 0.0, 5.0, 2.0, 1.5, 2.5, 2.0) ASC
                     LIMIT ${limit};`
                );

                if (rows.length < limit) {
                    const pageRows = querySQLite<SearchRow & { page_number: number }>(
                        `SELECT p.id, p.source_item_key, p.title, p.authors_text, p.year, p.venue, p.indexed_page_count, p.page_count,
                                CAST(paper_pages_fts.page_number AS INTEGER) AS page_number,
                                snippet(paper_pages_fts, 2, '[', ']', '…', 20) AS snippet
                         FROM paper_pages_fts
                         JOIN papers p ON p.id = paper_pages_fts.paper_id
                         WHERE paper_pages_fts MATCH ${sqlLiteral(fts)}
                         ORDER BY bm25(paper_pages_fts) ASC
                         LIMIT ${limit};`
                    );
                    const seen = new Set(rows.map((r) => r.id));
                    for (const pr of pageRows) {
                        if (!seen.has(pr.id)) {
                            seen.add(pr.id);
                            rows.push({ ...pr, snippet: `(p.${pr.page_number}) ${pr.snippet}` });
                        }
                    }
                }
            }

            // Trigram search for CJK or symbol substrings across indexed pages
            if ((containsCJK(raw) || rows.length === 0) && raw.length >= 3) {
                const triMatch = `"${raw.replace(/"/g, '""')}"`;
                const triRows = querySQLite<SearchRow & { page_number: number }>(
                    `SELECT p.id, p.source_item_key, p.title, p.authors_text, p.year, p.venue, p.indexed_page_count, p.page_count,
                            CAST(paper_pages_trigram.page_number AS INTEGER) AS page_number,
                            snippet(paper_pages_trigram, 2, '[', ']', '…', 20) AS snippet
                     FROM paper_pages_trigram
                     JOIN papers p ON p.id = paper_pages_trigram.paper_id
                     WHERE paper_pages_trigram MATCH ${sqlLiteral(triMatch)}
                     ORDER BY bm25(paper_pages_trigram) ASC
                     LIMIT ${limit};`
                );
                const seen = new Set(rows.map((r) => r.id));
                for (const tr of triRows) {
                    if (!seen.has(tr.id)) {
                        seen.add(tr.id);
                        rows.push({ ...tr, snippet: `(p.${tr.page_number}) ${tr.snippet}` });
                    }
                }
            }

            if (rows.length === 0 && raw.length > 0) {
                const like = sqlLiteral(`%${raw}%`);
                rows = querySQLite<SearchRow>(
                    `SELECT id, source_item_key, title, authors_text, year, venue, indexed_page_count, page_count, COALESCE(venue, year, '') AS snippet
                     FROM papers
                     WHERE title LIKE ${like} OR authors_text LIKE ${like} OR tags_text LIKE ${like} OR abstract_text LIKE ${like} OR notes LIKE ${like}
                     ORDER BY updated_at DESC
                     LIMIT ${limit};`
                );
            }

            const liveItems = await fetchZoteroJSON<Array<{ key: string; data?: { title?: string; date?: string; itemType?: string } }>>(
                `items/top?q=${encodeURIComponent(raw)}&qmode=everything&limit=${Math.min(limit, 8)}`
            );
            const seenKeys = new Set(rows.map((r) => r.source_item_key).filter(Boolean));
            const liveExtras: string[] = [];
            if (Array.isArray(liveItems)) {
                for (const it of liveItems) {
                    if (!seenKeys.has(it.key) && it.data?.title) {
                        liveExtras.push(`- [zotero:${it.key}] ${it.data.title} (${it.data.date ?? ""}) [Zotero live fulltext match]`);
                    }
                }
            }

            const lines = rows.slice(0, limit).map((r) => {
                const meta = [r.year, r.venue].filter(Boolean).join(" · ");
                return `- [${r.id}] ${r.title}${meta ? ` (${meta})` : ""}\n  Authors: ${r.authors_text || "—"} | Indexed: ${r.indexed_page_count}/${r.page_count}p\n  Match: ${r.snippet}`;
            });
            lines.push(...liveExtras);

            if (lines.length === 0) {
                return {
                    content: [{ type: "text", text: `No papers matched "${raw}" in local library or Zotero.` }],
                    details: { count: 0 },
                };
            }

            return {
                content: [{ type: "text", text: `Library matches for "${raw}":\n${lines.join("\n")}` }],
                details: { count: lines.length },
            };
        },
    });

    // 9. Control left MuPDF viewer
    pi.registerTool({
        name: "paper_jump",
        label: "Jump PDF Viewer",
        description: "Navigate the left MuPDF reader directly to a 1-based page number or highlight a search phrase in the open paper/book.",
        promptSnippet: "Jump the left PDF viewer to a specific page number or highlight a phrase.",
        parameters: Type.Object({
            page: Type.Optional(Type.Integer({ minimum: 1, description: "1-based page number to jump to." })),
            search: Type.Optional(Type.String({ description: "Optional phrase to highlight/search in the PDF reader." })),
        }),
        async execute(_callId, params) {
            const sent: string[] = [];
            if (typeof params.page === "number") {
                if (appendBridgeCommand({ jumpToPage: { page: params.page } })) {
                    sent.push(`jumpToPage(${params.page})`);
                }
            }
            if (typeof params.search === "string" && params.search.trim().length > 0) {
                if (appendBridgeCommand({ search: { query: params.search.trim() } })) {
                    sent.push(`search("${params.search.trim()}")`);
                }
            }
            if (sent.length === 0) {
                return {
                    content: [{ type: "text", text: "No bridge command queued (provide `page` or `search`)." }],
                    details: { queued: [] },
                };
            }
            return {
                content: [{ type: "text", text: `Queued PDF viewer actions: ${sent.join(", ")}.` }],
                details: { queued: sent },
            };
        },
    });

    // MARK: - Reading Mode Slash Commands (/auto, /fast, /lite, /deep, /max)
    const bootZh = isChineseUI();

    pi.registerCommand("auto", {
        description: bootZh
            ? "智能阅读模式：按提问意图、图表/表格复杂度与多轮上下文自动路由极速/深度（保护 >20K KV 缓存，仅当前会话）"
            : "Smart reading mode: auto-routes Fast/Deep by prompt & figure complexity with >20K KV-cache protection (session-only)",
        async handler(_args, ctx) {
            manualSessionModeOverride = "auto";
            const currentThinking = safeGetThinkingLevel(ctx);
            const preserveWarmCache =
                currentThinking === "high" && lastContextTokensOnPaper >= KV_CACHE_HYSTERESIS_THRESHOLD;
            const targetThinking: SessionThinkingLevel = preserveWarmCache ? "high" : "off";
            lastAutoRouteReason = preserveWarmCache ? "深度·保缓存" : null;
            await applyFastVisionAndThinking(ctx, targetThinking, true);
            refreshUI(ctx);
            const zh = isChineseUI();
            const speed = describeSpeedTier(safeGetThinkingLevel(ctx), ctx.model, {
                isAutoMode: true,
                lastAutoRouteReason,
                isChinese: zh,
            });
            ctx.ui.notify(
                zh
                    ? `已切换为 ${speed.widgetBadge} 自动路由（表格/架构/分析/追问自动深度，看图/简答自动极速；仅当前会话）`
                    : `Switched to ${speed.widgetBadge} auto-routing (Deep for tables/diagrams/analysis/follow-ups, Fast for overviews; session-only)`,
                "info"
            );
        },
    });

    pi.registerCommand("fast", {
        description: bootZh
            ? "极速阅读模式：锁定关闭思考 (thinking: off) + 优先快速视觉模型（仅当前会话）"
            : "Fast reading mode: locks thinking: off + prefers fast vision model (session-only)",
        async handler(_args, ctx) {
            manualSessionModeOverride = "instant";
            lastAutoRouteReason = null;
            await applyFastVisionAndThinking(ctx, "off", true);
            refreshUI(ctx);
            const zh = isChineseUI();
            const speed = describeSpeedTier(safeGetThinkingLevel(ctx), ctx.model, { isAutoMode: false, isChinese: zh });
            ctx.ui.notify(
                zh
                    ? `已锁定 ${speed.widgetBadge}（暂停智能路由，/auto 可恢复；仅当前会话，不改动全局配置）`
                    : `Locked ${speed.widgetBadge} (smart routing paused, use /auto to resume; session-only)`,
                "info"
            );
        },
    });

    pi.registerCommand("lite", {
        description: bootZh
            ? "轻思阅读模式（兼容别名）：锁定轻量思考 (thinking: low) + 优先快速视觉模型（仅当前会话）"
            : "Lite reading mode: locks thinking: low + prefers fast vision model (session-only)",
        async handler(_args, ctx) {
            manualSessionModeOverride = "lite";
            lastAutoRouteReason = null;
            await applyFastVisionAndThinking(ctx, "low", true);
            refreshUI(ctx);
            const zh = isChineseUI();
            const speed = describeSpeedTier(safeGetThinkingLevel(ctx), ctx.model, { isAutoMode: false, isChinese: zh });
            ctx.ui.notify(
                zh
                    ? `已锁定 ${speed.widgetBadge}（暂停智能路由，/auto 可恢复；仅当前会话，不改动全局配置）`
                    : `Locked ${speed.widgetBadge} (smart routing paused, use /auto to resume; session-only)`,
                "info"
            );
        },
    });

    pi.registerCommand("deep", {
        description: bootZh
            ? "深度阅读模式：锁定深度思考 (thinking: high) + 优先快速视觉模型（仅当前会话）"
            : "Deep reading mode: locks thinking: high + prefers fast vision model (session-only)",
        async handler(_args, ctx) {
            manualSessionModeOverride = "deep";
            lastAutoRouteReason = null;
            await applyFastVisionAndThinking(ctx, "high", true);
            refreshUI(ctx);
            const zh = isChineseUI();
            const speed = describeSpeedTier(safeGetThinkingLevel(ctx), ctx.model, { isAutoMode: false, isChinese: zh });
            ctx.ui.notify(
                zh
                    ? `已锁定 ${speed.widgetBadge}（暂停智能路由，/auto 可恢复；仅当前会话，不改动全局配置）`
                    : `Locked ${speed.widgetBadge} (smart routing paused, use /auto to resume; session-only)`,
                "info"
            );
        },
    });

    pi.registerCommand("max", {
        description: bootZh
            ? "极限思考模式：锁定最高思考档位 (thinking: max)，适合附录逐行证明与全面审计（仅当前会话）"
            : "Max thinking mode: locks thinking: max for line-by-line appendix proofs and full audits (session-only)",
        async handler(_args, ctx) {
            manualSessionModeOverride = "max";
            lastAutoRouteReason = null;
            await applyFastVisionAndThinking(ctx, "max", true);
            refreshUI(ctx);
            const zh = isChineseUI();
            const speed = describeSpeedTier(safeGetThinkingLevel(ctx), ctx.model, { isAutoMode: false, isChinese: zh });
            ctx.ui.notify(
                zh
                    ? `已锁定 ${speed.widgetBadge}（暂停智能路由，/auto 可恢复；仅当前会话，不改动全局配置）`
                    : `Locked ${speed.widgetBadge} (smart routing paused, use /auto to resume; session-only)`,
                "info"
            );
        },
    });

    // MARK: - Reading Workflow Slash Commands (/math, /trace, /map, /remember)

    pi.registerCommand("math", {
        description: bootZh
            ? "拆解当前选中/当前页公式：先直觉，再逐项符号表，再代入极简数字演练"
            : "Break down the selected/current equation: intuition, symbol table, concrete numerical example, and edge cases",
        async handler(args, ctx) {
            const zh = isChineseUI();
            const snapshot = readActiveContext();
            if (!snapshot) {
                ctx.ui.notify(zh ? "请先在左侧打开一篇 PDF。" : "Please open a PDF in the left pane first.", "warning");
                return;
            }
            const img = snapshot.imageSelection;
            const hasImageFile = Boolean(img?.imagePath && existsSync(img.imagePath));
            const prompt = zh
                ? [
                      args.trim()
                          ? `补充问题：${args.trim()}`
                          : hasImageFile
                            ? "请直接根据我框选的图片区域里的公式进行拆解。"
                            : "请拆解我当前选中的公式（若未选中，请拆解当前页的核心公式）。",
                      `请严格按下面 4 步用最通俗的中文讲清楚（${
                          hasImageFile
                              ? "优先直接依据附图与本页原文 0 工具调用作答；仅当符号定义不在当前页时再调用 `paper_search`"
                              : "必要时先调用 `paper_search` 或 `paper_render_page` 核对符号定义"
                      }）：`,
                      "1. 原公式与一句话直觉：先用独立段落的 `$$ ... $$` 写出完整公式，再用一句话讲清它本质在算什么；",
                      "2. 符号对照表：按本文档定义逐项列出 `- $符号$：白话含义（p.页码）`（禁止用反引号包裹数学符号）；",
                      "3. 极简数值演练：代入 2–3 个最简单的具体数字算一遍（关键算式也用独立段落 `$$ ... $$` 写出）；",
                      "4. 边界/物理直觉：某一项变大或趋近 0 时会发生什么？",
                  ].join("\n")
                : [
                      args.trim()
                          ? `Follow-up question: ${args.trim()}`
                          : hasImageFile
                            ? "Please break down the equation shown in my cropped image region."
                            : "Please break down my selected equation (or the key equation on the current page if nothing is selected).",
                      `Explain clearly in 4 structured steps (${
                          hasImageFile
                              ? "answer directly from the attached image and current page text with 0 tool calls; only call `paper_search` if a symbol definition is on another page"
                              : "use `paper_search` or `paper_render_page` only if needed to verify symbol definitions"
                      }):`,
                      "1. Equation & one-sentence intuition: write the full equation in a standalone `$$ ... $$` paragraph, then explain in one plain sentence what it computes;",
                      "2. Symbol table: list each term grounded in this document as `- $symbol$: plain meaning (p.N)` (never wrap math symbols in backticks);",
                      "3. Minimal numerical walkthrough: plug in 2–3 tiny concrete numbers (also format key steps in standalone `$$ ... $$`);",
                      "4. Limiting / physical intuition: what happens as a key term grows large or approaches 0?",
                  ].join("\n");
            if (hasImageFile && img) {
                const visionCheck = await ensureVisionModelForImage(ctx, img);
                if (visionCheck.ok) {
                    try {
                        const base64 = readFileSync(img.imagePath).toString("base64");
                        lastAttachedImagePath = img.imagePath;
                        refreshUI(ctx);
                        pi.sendUserMessage(
                            [
                                { type: "text", text: prompt },
                                { type: "image", data: base64, mimeType: "image/png" },
                            ],
                            { deliverAs: ctx.isIdle() ? undefined : "followUp" }
                        );
                        return;
                    } catch {}
                }
            }
            pi.sendUserMessage(prompt, { deliverAs: ctx.isIdle() ? undefined : "followUp" });
        },
    });

    pi.registerCommand("trace", {
        description: bootZh
            ? "跨章节溯源某个概念/符号/定理在全书或全文的来龙去脉（例：/trace active perception）"
            : "Trace a concept, symbol, or theorem across the entire paper or book (e.g. /trace active perception)",
        async handler(args, ctx) {
            const zh = isChineseUI();
            const snapshot = readActiveContext();
            if (!snapshot) {
                ctx.ui.notify(zh ? "请先在左侧打开一篇 PDF。" : "Please open a PDF in the left pane first.", "warning");
                return;
            }
            const topic = args.trim() || snapshot.selection?.text?.slice(0, 80)?.trim();
            if (!topic) {
                ctx.ui.notify(
                    zh
                        ? "用法：/trace <概念或符号>，或先在左侧选中一个术语。"
                        : "Usage: /trace <concept or symbol>, or select a term in the PDF first.",
                    "info"
                );
                return;
            }
            const prompt = zh
                ? [
                      `请帮我在整篇文档/整本书中溯源：「${topic}」。`,
                      "要求：先用 `paper_outline` 和 `paper_search` 定位所有关键章节，再用 `paper_read_pages` 核对原文，按时间线输出：",
                      "1. 首次定义/提出（页码 + 白话解释）；",
                      "2. 核心机制/公式或关键论证（页码）；",
                      "3. 后续实验/应用/局限（页码）。",
                      "最后如果这是本书核心概念，顺手调用 `paper_memory_save` 记入 `glossary`。",
                  ].join("\n")
                : [
                      `Please trace "${topic}" across the entire paper/book.`,
                      "Use `paper_outline` and `paper_search` to locate key sections, verify exact wording with `paper_read_pages`, and present a timeline:",
                      "1. First definition / introduction (page citation + plain explanation);",
                      "2. Core mechanism / equations or key arguments (page citations);",
                      "3. Downstream experiments, applications, and limitations (page citations).",
                      "If this is a core term of the document, save a concise entry to `glossary` via `paper_memory_save`.",
                  ].join("\n");
            pi.sendUserMessage(prompt, { deliverAs: ctx.isIdle() ? undefined : "followUp" });
        },
    });

    pi.registerCommand("map", {
        description: bootZh
            ? "为当前论文或长书生成一页纸导读地图（核心问题、主线逻辑、精读/略读建议）"
            : "Generate a one-page reading roadmap for the current paper or book (core problem, storyline, read/skim guide)",
        async handler(args, ctx) {
            const zh = isChineseUI();
            const snapshot = readActiveContext();
            if (!snapshot) {
                ctx.ui.notify(zh ? "请先在左侧打开一篇 PDF。" : "Please open a PDF in the left pane first.", "warning");
                return;
            }
            const prompt = zh
                ? [
                      `请为当前文档生成一份低理解成本的「一页纸导读地图」。${args.trim() ? `聚焦范围：${args.trim()}。` : ""}`,
                      "请先调用 `paper_outline` 获取完整章节结构，再按需用 `paper_read_pages` 读取前言/摘要/结论，然后简洁输出：",
                      "1. 一句话定位：它到底想解决什么痛点？",
                      "2. 全文/全书逻辑主线（3–5 步串联各章节，每步附页码范围）；",
                      "3. 阅读策略建议：哪几章/哪几页必须精读，哪些可以先跳过？",
                  ].join("\n")
                : [
                      `Generate a concise one-page reading roadmap for this document.${args.trim() ? ` Focus scope: ${args.trim()}.` : ""}`,
                      "Call `paper_outline` first to inspect the full structure, then use `paper_read_pages` on abstract/intro/conclusion as needed, and output:",
                      "1. One-sentence framing: what exact problem does it solve?",
                      "2. Logical storyline (3–5 steps connecting sections with page ranges);",
                      "3. Reading strategy: which sections/pages are must-read vs. skimmable?",
                  ].join("\n");
            pi.sendUserMessage(prompt, { deliverAs: ctx.isIdle() ? undefined : "followUp" });
        },
    });

    pi.registerCommand("remember", {
        description: bootZh
            ? "查看或保存当前书/论文的跨会话阅读记忆（例：/remember α: 步长超参；无参数则查看已存记忆）"
            : "View or save cross-session reading memory for the current document (e.g. /remember alpha: step size)",
        async handler(args, ctx) {
            const zh = isChineseUI();
            const snapshot = readActiveContext();
            if (!snapshot) {
                ctx.ui.notify(zh ? "请先在左侧打开一篇 PDF。" : "Please open a PDF in the left pane first.", "warning");
                return;
            }
            const trimmed = args.trim();
            if (!trimmed) {
                pi.sendUserMessage(
                    zh
                        ? "请调用 `paper_memory_get` 展示当前文档已保存的所有符号表和阅读记忆，按类别简洁列出。"
                        : "Call `paper_memory_get` to display all saved glossary entries and reading notes for this document, grouped cleanly by category.",
                    { deliverAs: ctx.isIdle() ? undefined : "followUp" }
                );
                return;
            }
            const prompt = zh
                ? [
                      `请把下面内容精炼并调用 \`paper_memory_save\` 存入当前文档的阅读记忆（当前页 p.${snapshot.currentPage}）：`,
                      trimmed,
                      "存完后用一句话确认已保存的分类、key 和页码。",
                  ].join("\n")
                : [
                      `Distill the following note and persist it with \`paper_memory_save\` for this document (current page p.${snapshot.currentPage}):`,
                      trimmed,
                      "Confirm the saved category, key, and page in one sentence.",
                  ].join("\n");
            pi.sendUserMessage(prompt, { deliverAs: ctx.isIdle() ? undefined : "followUp" });
        },
    });

    pi.registerCommand("math-render", {
        description: bootZh
            ? "切换终端公式渲染模式：image（高清 LaTeX 图片，默认）或 unicode（纯字符）"
            : "Toggle terminal math rendering: image (high-DPI LaTeX graphics, default) or unicode (plain characters)",
        async handler(args, ctx) {
            const zh = isChineseUI();
            const arg = args.trim().toLowerCase();
            if (arg === "image" || arg === "png" || arg === "on") {
                setSessionMathRenderMode("image");
                ctx.ui.notify(
                    zh
                        ? "终端公式渲染已切换为：高清 LaTeX 图片（Kitty Graphics）"
                        : "Terminal math rendering switched to: High-DPI LaTeX images (Kitty Graphics)",
                    "info"
                );
                return;
            }
            if (arg === "unicode" || arg === "text" || arg === "off") {
                setSessionMathRenderMode("unicode");
                ctx.ui.notify(
                    zh
                        ? "终端公式渲染已切换为：纯 Unicode 文本模式"
                        : "Terminal math rendering switched to: Unicode text mode",
                    "info"
                );
                return;
            }
            const next = getEffectiveMathRenderMode() === "image" ? "unicode" : "image";
            setSessionMathRenderMode(next);
            ctx.ui.notify(
                next === "image"
                    ? zh
                        ? "终端公式渲染已切换为：高清 LaTeX 图片（Kitty Graphics）"
                        : "Terminal math rendering switched to: High-DPI LaTeX images (Kitty Graphics)"
                    : zh
                      ? "终端公式渲染已切换为：纯 Unicode 文本模式"
                      : "Terminal math rendering switched to: Unicode text mode",
                "info"
            );
        },
    });
}
