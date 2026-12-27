import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { appendFileSync, existsSync, mkdirSync, readFileSync, statSync, watch, type FSWatcher } from "node:fs";
import { createRequire } from "node:module";
import { homedir, tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
    type MathTheme,
    getEffectiveMathRenderMode,
    prewarmMathRenderer,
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
    adjacentPageContext?: string;
    currentSectionPath?: string[];
    currentSectionPageRange?: string;
    outlinePreview?: string[];
    currentChapterOutline?: string[];
    indexedPageCount?: number;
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
    isSameTopic?: boolean;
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
// Anchor Chinese `表 N` so CS compound nouns (`词表 1`, `链表 1`, `哈希表 2`, `页表 1`) never false-trigger table routing.
const TABLE_QUANT_KEYWORD_RE =
    /\bTable\s*\d+|(?<![词链希散顺线符页由接查值态转度引段位列图代])表\s*\d+(?:[.\-]\d+)?(?!\s*(?:个|次|项|条|层|级|字节|位|种))|消融|ablation|benchmark|baseline|指标对比|排行榜/i;
const TABLE_ROMAN_KEYWORD_RE = /\b[Tt](?:able|ABLE)\s+[IVX]+\b/;
const METRIC_ARROW_ADJACENT_NUM_RE = /[↑↓]\s*[-+]?\d|\d(?:\.\d+)?\s*%?\s*[↑↓]/;
const METRIC_ARROW_RE = /[↑↓]/;
const METRIC_DECIMAL_OR_PCT_RE = /\b\d+\.\d+\b|\b\d+(?:\.\d+)?%/g;
const MULTI_PANEL_CAPTION_RE = /\(a\)[\s\S]{0,600}\(b\)[\s\S]{0,600}\(c\)/i;
const QUICK_GLANCE_CUE_RE = /(快速抓住|大意|概览|简单介绍|overview|at a glance|high[- ]level|briefly explain)/i;
const ARCH_WIRING_PROMPT_RE =
    /(箭头|流向|输入输出|Query|Key|Value|Q\/K|损失|loss|逐模块|拆解|公式.*核对|第\s*\d+\s*页|arrow|data flow|input\/output|block by block|module by module|equation.*check|\bpage\s+\d+\b)/i;
const ANALYTICAL_PROMPT_RE =
    /(为什么|为何|原理|本质|推导|证明|数学|必要性|边界条件|失效|去掉|如果没有|局限|缺陷|不足|漏洞|批判|质疑|假设|前提|对比|区别|优缺点|复杂度|主定理|递推(?:式|关系)?|渐近|最坏情况|平均情况|均摊|退化|收敛(?:性|速度)?|数值稳定|在线\s*softmax|O\([^)]+\)|手动模拟|手动推演|模拟(?:一下|执行)|走一遍|执行过程|推演|演练|追踪|指针变化|逐步(?:模拟|推演|执行|计算|分析|展开)|状态转移|循环不变式|矩阵维度|维度检查|维度(?:是否)?匹配|维度推导|公式\s*[（(]?[\d.\-]+[）)]?\s*(?:是否|怎么|如何)|归纳法|反证|反例|正确性|完备性|竞态|会不会.*(?:死锁|竞态|冲突|退化|溢|错)|是否会.*(?:死锁|竞态|冲突|退化)|习题|练习题|怎么解|怎么算|算一下|求(?:解|出|证|导)|计算(?:一下|过程)|公式.*(?:怎么来|来源|含义|拆解)|第\s*[0-9一二三四五六七八九十]+\s*章.*(?:和|与|到|对比|联系|区别)|跨章|全书.*(?:联系|脉络|演进|对比|总结)|trade-?off|limitation|derive|derivation|proof|why does|what breaks|compare|caveat|complexity|recurrence|asymptotic|amortized|worst[- ]case|dry[- ]?run|\btrace\b|simulate|step through|walk through|invariant|counterexample|induction|correctness|race condition|exercise|\bsolve\b|calculate|compute|chapter\s+\d+.*(?:and|vs|compare|connect))/i;
const FOLLOWUP_ESCALATION_RE =
    /(追问|进一步|展开|具体(?:说说|解释|分析)|详细(?:说说|讲|解释)|可是|但是|如果.*(?:会|呢|怎么)|万一|怎么保证|靠什么|真的(?:吗|能)|合理吗|凭什么|再深入|为什么会|follow[- ]?up|elaborate|expand on|specifically|however|what if|how does it guarantee|why then)/i;
const SIMPLE_LOOKUP_RE =
    /^(?:什么是|啥是|请问什么是|这(?:段话|句话|个词|个术语|个概念|段代码|一页|页|里|个)?(?:是|啥|什么|怎么|干嘛|讲|写)|那个?.*(?:意思|翻译|定义)|翻到第|跳到第|下一[节章页]|把这.*(?:列一下|列出|翻译)|解释一下这(?:个词|句话)|what is\b|define\b|translate\b|show me page\b)/i;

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

    // 3. Analytical / Mathematical / Algorithmic / Critical Prompt Signals
    if (ANALYTICAL_PROMPT_RE.test(text)) {
        return { thinkingLevel: "high", reason: "深度·分析" };
    }

    // 4. Turn 2+ Analytical Follow-Up Escalation (only on same topic/page and never on trivial lookups)
    const sameTopic = input.isSameTopic !== false;
    if (priorAssistantTurnsOnPaper >= 1 && sameTopic && !SIMPLE_LOOKUP_RE.test(text)) {
        const longFollowUpThreshold = containsCJK(text) ? 42 : 90;
        if (FOLLOWUP_ESCALATION_RE.test(text) || text.length >= longFollowUpThreshold) {
            return { thinkingLevel: "high", reason: "深度·追问" };
        }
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
    dbIdentity: string | null;
    dataVersion: string | null;
    paperRow?: PaperRow | null;
    outlineRows?: OutlineRow[];
    outlineCount?: number;
    memoryRows?: MemoryRow[];
    memoryCount?: number;
    memoryMaxUpdatedAt?: number;
}

interface StaticPromptCacheEntry {
    hasOutline: boolean;
    block: string;
    emittedToSession: boolean;
}

interface TurnDeltaState {
    lastPageSig: string | null;
    lastCaptionSig: string | null;
    lastAdjacentSig: string | null;
    lastSubtreeSig: string | null;
    lastMemorySig: string | null;
    notifiedLateOutline: boolean;
}

type SqliteParam = string | number | null;
type SqliteStatementSync = {
    all(...params: unknown[]): unknown[];
    get(...params: unknown[]): unknown;
    run(...params: unknown[]): unknown;
};
type SqliteDatabaseSync = {
    exec(sql: string): void;
    prepare(sql: string): SqliteStatementSync;
    close(): void;
};
type NodeSqliteModule = {
    DatabaseSync: new (location: string, options?: { open?: boolean; readOnly?: boolean }) => SqliteDatabaseSync;
};

const THIS_DIR = dirname(fileURLToPath(import.meta.url));
const DEFAULT_AGENT_MODE_FILE = join(homedir(), "Library", "Application Support", "PaperTerm", "agent-mode.json");
const MAX_PAPER_CACHE_ENTRIES = 16;

const paperCache = new Map<string, PaperCacheEntry>();
const staticPromptCache = new Map<string, StaticPromptCacheEntry>();
let zoteroApiCircuitOpen = false;
let nodeSqliteModCache: NodeSqliteModule | null | undefined;
let readDbHandle: { path: string; ino: number; db: SqliteDatabaseSync } | null = null;
let cachedSchemaVersion: { dbIdentity: string; version: number; dataVersion: string | null } | null = null;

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

function getLibraryDBIdentity(): { path: string; ino: number; identity: string } | null {
    const dbPath = getLibraryDBPath();
    if (!dbPath || !existsSync(dbPath)) return null;
    try {
        const mainStat = statSync(dbPath);
        return { path: dbPath, ino: mainStat.ino, identity: `${dbPath}|${mainStat.ino}` };
    } catch {
        return null;
    }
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

function loadNodeSqlite(): NodeSqliteModule | null {
    if (nodeSqliteModCache !== undefined) {
        return nodeSqliteModCache;
    }
    const origEmitWarning = process.emitWarning;
    process.emitWarning = ((warning: string | Error, ...args: unknown[]) => {
        const msg = typeof warning === "string" ? warning : warning?.message ?? "";
        const typeArg =
            typeof args[0] === "string"
                ? args[0]
                : typeof args[0] === "object" && args[0] !== null
                  ? String((args[0] as { type?: unknown }).type ?? "")
                  : "";
        if (/sqlite/i.test(msg) && (typeArg === "ExperimentalWarning" || /experimental/i.test(msg) || /sqlite/i.test(msg))) {
            return;
        }
        return (origEmitWarning as (...a: unknown[]) => void).apply(process, [warning, ...args]);
    }) as typeof process.emitWarning;
    try {
        const req = createRequire(import.meta.url);
        const mod = req("node:sqlite") as Partial<NodeSqliteModule>;
        nodeSqliteModCache = typeof mod?.DatabaseSync === "function" ? (mod as NodeSqliteModule) : null;
    } catch {
        nodeSqliteModCache = null;
    } finally {
        process.emitWarning = origEmitWarning;
    }
    return nodeSqliteModCache;
}

export function closeLibraryDB(): void {
    if (readDbHandle) {
        try {
            readDbHandle.db.close();
        } catch {
            // Ignore close errors during shutdown.
        }
        readDbHandle = null;
    }
    cachedSchemaVersion = null;
}

function getReadDatabaseSync(): SqliteDatabaseSync | null {
    const mod = loadNodeSqlite();
    if (!mod) return null;
    const info = getLibraryDBIdentity();
    if (!info) {
        closeLibraryDB();
        return null;
    }
    if (readDbHandle && readDbHandle.path === info.path && readDbHandle.ino === info.ino) {
        return readDbHandle.db;
    }
    closeLibraryDB();
    try {
        // Open readOnly: false + PRAGMA query_only=ON (WAL-safe even when -shm isn't mapped yet).
        const db = new mod.DatabaseSync(info.path, { readOnly: false });
        db.exec("PRAGMA busy_timeout=3000; PRAGMA query_only=ON;");
        readDbHandle = { path: info.path, ino: info.ino, db };
        return db;
    } catch {
        closeLibraryDB();
        return null;
    }
}

function getLibraryDataVersion(): string | null {
    const info = getLibraryDBIdentity();
    if (!info) return null;
    const db = getReadDatabaseSync();
    if (db) {
        try {
            const row = db.prepare("PRAGMA data_version;").get() as { data_version?: number } | undefined;
            if (typeof row?.data_version === "number") {
                return `${info.identity}|v${row.data_version}`;
            }
        } catch {
            // Fall through to stat-based stamp.
        }
    }
    return getLibraryDBStamp();
}

function getLibrarySchemaVersion(): number {
    const info = getLibraryDBIdentity();
    if (!info) return 0;
    const dataVersion = getLibraryDataVersion();
    if (
        cachedSchemaVersion &&
        cachedSchemaVersion.dbIdentity === info.identity &&
        (cachedSchemaVersion.version >= 2 || cachedSchemaVersion.dataVersion === dataVersion)
    ) {
        return cachedSchemaVersion.version;
    }
    const rows = querySQLite<{ user_version: number }>("PRAGMA user_version;");
    const version = Number(rows[0]?.user_version ?? 0) || 0;
    cachedSchemaVersion = { dbIdentity: info.identity, version, dataVersion };
    return version;
}

function getOrCreatePaperCache(paperKey: string): PaperCacheEntry {
    const dbIdentity = getLibraryDBIdentity()?.identity ?? null;
    const existing = paperCache.get(paperKey);
    if (existing && existing.dbIdentity === dbIdentity) {
        return existing;
    }
    const fresh: PaperCacheEntry = { dbIdentity, dataVersion: null };
    paperCache.delete(paperKey);
    paperCache.set(paperKey, fresh);
    if (paperCache.size > MAX_PAPER_CACHE_ENTRIES) {
        const oldestKey = paperCache.keys().next().value;
        if (oldestKey !== undefined) paperCache.delete(oldestKey);
    }
    return fresh;
}

function syncPaperCacheFreshness(paperID: string, cacheEntry: PaperCacheEntry): void {
    const currentVersion = getLibraryDataVersion();
    if (currentVersion === cacheEntry.dataVersion) {
        return;
    }
    cacheEntry.dataVersion = currentVersion;
    if (!currentVersion) {
        cacheEntry.paperRow = undefined;
        cacheEntry.outlineRows = undefined;
        cacheEntry.outlineCount = undefined;
        cacheEntry.memoryRows = undefined;
        cacheEntry.memoryCount = undefined;
        cacheEntry.memoryMaxUpdatedAt = undefined;
        return;
    }
    if (
        cacheEntry.paperRow === undefined &&
        cacheEntry.outlineRows === undefined &&
        cacheEntry.memoryRows === undefined
    ) {
        return;
    }
    // Single sub-0.1ms probe decouples outline/memory cache invalidation from Stage 2 page-indexing WAL commits.
    const probe = querySQLite<{
        indexed_pages: number | null;
        total_pages: number | null;
        outline_count: number | null;
        memory_count: number | null;
        memory_max_ts: number | null;
    }>(
        `SELECT
            (SELECT indexed_page_count FROM papers WHERE id = ?) AS indexed_pages,
            (SELECT page_count FROM papers WHERE id = ?) AS total_pages,
            (SELECT COUNT(*) FROM paper_outline WHERE paper_id = ?) AS outline_count,
            (SELECT COUNT(*) FROM paper_memory WHERE paper_id = ?) AS memory_count,
            (SELECT COALESCE(MAX(updated_at), 0) FROM paper_memory WHERE paper_id = ?) AS memory_max_ts;`,
        [paperID, paperID, paperID, paperID, paperID]
    )[0];
    if (!probe) return;
    if (cacheEntry.paperRow) {
        if (typeof probe.indexed_pages === "number") {
            cacheEntry.paperRow = {
                ...cacheEntry.paperRow,
                indexed_page_count: probe.indexed_pages,
                page_count: typeof probe.total_pages === "number" && probe.total_pages > 0 ? probe.total_pages : cacheEntry.paperRow.page_count,
            };
        }
    }
    const nextOutlineCount = Number(probe.outline_count ?? 0);
    if (cacheEntry.outlineRows !== undefined && cacheEntry.outlineCount !== nextOutlineCount) {
        cacheEntry.outlineRows = undefined;
        cacheEntry.outlineCount = undefined;
    }
    const nextMemCount = Number(probe.memory_count ?? 0);
    const nextMemMax = Number(probe.memory_max_ts ?? 0);
    if (
        cacheEntry.memoryRows !== undefined &&
        (cacheEntry.memoryCount !== nextMemCount || cacheEntry.memoryMaxUpdatedAt !== nextMemMax)
    ) {
        cacheEntry.memoryRows = undefined;
        cacheEntry.memoryCount = undefined;
        cacheEntry.memoryMaxUpdatedAt = undefined;
    }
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

function sqlParamLiteral(value: SqliteParam): string {
    if (value === null || value === undefined) return "NULL";
    if (typeof value === "number") return Number.isFinite(value) ? String(value) : "NULL";
    return sqlLiteral(String(value));
}

function interpolateSqlParams(sql: string, params: SqliteParam[]): string {
    if (params.length === 0) return sql;
    let out = "";
    let paramIdx = 0;
    let inSingleQuote = false;
    for (let i = 0; i < sql.length; i++) {
        const ch = sql[i];
        if (ch === "'") {
            out += ch;
            if (inSingleQuote && sql[i + 1] === "'") {
                out += "'";
                i++;
            } else {
                inSingleQuote = !inSingleQuote;
            }
            continue;
        }
        if (ch === "?" && !inSingleQuote && paramIdx < params.length) {
            out += sqlParamLiteral(params[paramIdx++]);
            continue;
        }
        out += ch;
    }
    return out;
}

function escapeLikePattern(value: string): string {
    return value.replace(/\\/g, "\\\\").replace(/%/g, "\\%").replace(/_/g, "\\_");
}

function containsCJK(value: string): boolean {
    return /[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uac00-\ud7af]/.test(value);
}

const CJK_UNIFIED_RE = /[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]/;
const CJK_UNIFIED_GLOBAL_RE = /([\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff])/g;
const CJK_NEWLINE_RE = /([\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff])\r?\n([\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff])/g;
const SYMBOL_OR_HYPHEN_RE = /[+*\/=<>()#\[\]{}_~^\\]|::|->|[A-Za-z0-9]-[A-Za-z0-9]/;

/**
 * Matches PaperLibraryStore Schema v2 CJK-char-spaced normalization:
 * collapses single CJK-to-CJK newlines and inserts spaces around each CJK Unified Ideograph
 * while keeping Latin words/digits intact so `Transformer块` and `Transformer 块` match identically.
 */
export function cjkSpaceNormalize(text: string): string {
    return text
        .replace(CJK_NEWLINE_RE, "$1$2")
        .replace(CJK_UNIFIED_GLOBAL_RE, " $1 ")
        .replace(/[ \t]+/g, " ")
        .trim();
}

export function hasSymbolOrHyphenQuery(raw: string): boolean {
    if (SYMBOL_OR_HYPHEN_RE.test(raw)) return true;
    // Detect isolated 1-character Latin tokens like "O n" or "C" where unicode61 prefix `"O"*` explodes to noise.
    const parts = raw.trim().split(/\s+/).filter(Boolean);
    return parts.some((p) => /^[A-Za-z]$/.test(p));
}

export function splitMixedScriptTokens(raw: string): string[] {
    const out: string[] = [];
    for (const chunk of raw.trim().split(/\s+/).filter(Boolean)) {
        // Split boundaries between CJK runs and non-CJK (Latin/digit/symbol) runs: "TCP三次握手" -> ["TCP", "三次握手"]
        const parts = chunk
            .replace(/([\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\u3040-\u30ff\uac00-\ud7af])([^\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\u3040-\u30ff\uac00-\ud7af])/g, "$1 $2")
            .replace(/([^\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\u3040-\u30ff\uac00-\ud7af])([\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\u3040-\u30ff\uac00-\ud7af])/g, "$1 $2")
            .split(/\s+/)
            .filter(Boolean);
        out.push(...parts);
    }
    return out;
}

function buildFTSQuery(raw: string): string | null {
    const tokens = raw
        .split(/[^\p{L}\p{N}]+/u)
        .map((t) => t.trim())
        .filter((t) => t.length > 0);
    if (tokens.length === 0) return null;
    return tokens.map((t) => (t.length === 1 ? `"${t}"` : `"${t}"*`)).join(" AND ");
}

function buildV2CJKFTSQuery(tokens: string[], joiner: "AND" | "OR"): string | null {
    const clauses: string[] = [];
    for (const rawTok of tokens) {
        const cleaned = rawTok.trim();
        if (!cleaned) continue;
        if (CJK_UNIFIED_RE.test(cleaned)) {
            const spaced = cjkSpaceNormalize(cleaned).replace(/"/g, '""');
            if (spaced) clauses.push(`"${spaced}"`);
        } else {
            const words = cleaned
                .split(/[^\p{L}\p{N}]+/u)
                .map((w) => w.trim())
                .filter(Boolean);
            for (const w of words) {
                const esc = w.replace(/"/g, '""');
                clauses.push(w.length === 1 ? `"${esc}"` : `"${esc}"*`);
            }
        }
    }
    return clauses.length > 0 ? clauses.join(` ${joiner} `) : null;
}

function resolveSQLiteBinary(): string {
    if (process.platform === "darwin" && existsSync("/usr/bin/sqlite3")) {
        return "/usr/bin/sqlite3";
    }
    return "sqlite3";
}

function querySQLite<T>(sql: string, params: SqliteParam[] = []): T[] {
    const dbPath = getLibraryDBPath();
    if (!dbPath || !existsSync(dbPath)) return [];
    const db = getReadDatabaseSync();
    if (db) {
        try {
            return db.prepare(sql).all(...params) as T[];
        } catch {
            // Re-try once via CLI fallback if handle encountered a transient state/syntax difference.
            closeLibraryDB();
        }
    }
    try {
        const finalSql = interpolateSqlParams(sql, params);
        // Use PRAGMA query_only=ON instead of CLI `-readonly` because macOS SQLite 3.54 fails
        // `-readonly` with error 14 on WAL databases whose `-shm` file isn't currently mapped.
        const output = execFileSync(
            resolveSQLiteBinary(),
            ["-json", "-cmd", ".timeout 3000", "-cmd", "PRAGMA query_only=ON;", dbPath, finalSql],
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

function execSQLiteWrite(sql: string, params: SqliteParam[] = []): boolean {
    const dbPath = getLibraryDBPath();
    if (!dbPath || !existsSync(dbPath)) return false;
    const mod = loadNodeSqlite();
    if (mod) {
        let writeDb: SqliteDatabaseSync | null = null;
        try {
            writeDb = new mod.DatabaseSync(dbPath, { readOnly: false });
            writeDb.exec("PRAGMA busy_timeout=4000;");
            writeDb.prepare(sql).run(...params);
            return true;
        } catch {
            // Fall back to sqlite3 CLI below.
        } finally {
            try {
                writeDb?.close();
            } catch {}
        }
    }
    try {
        const finalSql = interpolateSqlParams(sql, params);
        execFileSync(resolveSQLiteBinary(), ["-cmd", ".timeout 4000", dbPath, finalSql], {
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
             WHERE id = ?
                OR source_item_key = ?
                OR source_attachment_key = ?
             LIMIT 1;`,
            [target, target, target]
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
         WHERE pdf_path = ? OR resolved_pdf_path = ?
         LIMIT 1;`,
        [ctx.pdfPath, ctx.pdfPath]
    );
    return rows[0] ?? null;
}

function resolvePaperRowCached(paperIdOrKey?: string): { paperRow: PaperRow | null; cacheEntry: PaperCacheEntry | null } {
    const target = paperIdOrKey?.trim();
    if (target) {
        const cacheEntry = getOrCreatePaperCache(target);
        if (cacheEntry.paperRow !== undefined) {
            if (cacheEntry.paperRow) {
                syncPaperCacheFreshness(cacheEntry.paperRow.id, cacheEntry);
            }
            return { paperRow: cacheEntry.paperRow ?? null, cacheEntry };
        }
        const row = resolvePaperRow(target);
        cacheEntry.paperRow = row;
        cacheEntry.dataVersion = getLibraryDataVersion();
        return { paperRow: row, cacheEntry };
    }
    const ctx = readActiveContext();
    if (!ctx) return { paperRow: null, cacheEntry: null };
    const key = ctx.paperID || ctx.pdfPath;
    const cacheEntry = getOrCreatePaperCache(key);
    const row = getPaperRowCached(ctx, cacheEntry);
    return { paperRow: row, cacheEntry };
}

function loadOutlineRows(paperID: string): OutlineRow[] {
    return querySQLite<OutlineRow>(
        `SELECT order_index, level, title, start_page, end_page
         FROM paper_outline
         WHERE paper_id = ?
         ORDER BY order_index ASC;`,
        [paperID]
    );
}

function loadMemoryRows(paperID: string, kind?: string, limit = 200): MemoryRow[] {
    if (kind) {
        return querySQLite<MemoryRow>(
            `SELECT kind, entry_key, content, page_number, updated_at
             FROM paper_memory
             WHERE paper_id = ? AND kind = ?
             ORDER BY updated_at DESC
             LIMIT ?;`,
            [paperID, kind, limit]
        );
    }
    return querySQLite<MemoryRow>(
        `SELECT kind, entry_key, content, page_number, updated_at
         FROM paper_memory
         WHERE paper_id = ?
         ORDER BY updated_at DESC
         LIMIT ?;`,
        [paperID, limit]
    );
}

function resolveSectionFromOutline(
    nodes: OutlineRow[],
    pageNumber: number
): { path: string[]; range: string; startPage: number; endPage: number } | null {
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
    return { path, range, startPage: deepest.start_page, endPage: deepest.end_page };
}

function stratifiedSample<T>(items: T[], maxCount: number): T[] {
    if (items.length <= maxCount) return items;
    if (maxCount <= 1) return items.slice(0, maxCount);
    const out: T[] = [];
    const lastIdx = items.length - 1;
    for (let i = 0; i < maxCount; i++) {
        const idx = Math.round((i * lastIdx) / (maxCount - 1));
        out.push(items[idx]);
    }
    return out;
}

function countChildSubsections(nodes: OutlineRow[]): Map<number, number> {
    const counts = new Map<number, number>();
    for (let i = 0; i < nodes.length; i++) {
        const parent = nodes[i];
        let count = 0;
        for (let j = i + 1; j < nodes.length; j++) {
            if (nodes[j].level <= parent.level) break;
            count++;
        }
        counts.set(parent.order_index, count);
    }
    return counts;
}

/**
 * Builds a compact, KV-cache-stable full-book outline map covering Early, Mid, and Late chapters.
 * Normalizes `minLevel`; when top level has `< 8` nodes (e.g. 5 Parts in a 600p textbook), automatically
 * expands `minLevel + 1` chapters so ALL chapters across the entire book appear with `[#order_index]`.
 */
export function buildFullBookOutlineMap(
    nodes: OutlineRow[],
    options?: { maxEntries?: number; pageCount?: number; includeChildCounts?: boolean }
): string[] {
    if (nodes.length === 0) return [];
    const maxEntries = Math.max(8, options?.maxEntries ?? 72);
    const minLevel = nodes.reduce((acc, n) => Math.min(acc, n.level), nodes[0].level);
    const topNodes = nodes.filter((n) => n.level === minLevel);
    const l01Nodes = nodes.filter((n) => n.level <= minLevel + 1);

    let source: OutlineRow[];
    if (topNodes.length < 8 && l01Nodes.length > topNodes.length) {
        source = l01Nodes;
    } else if (topNodes.length >= 4 && l01Nodes.length <= maxEntries) {
        source = l01Nodes;
    } else {
        source = topNodes.length > 0 ? topNodes : nodes;
    }

    let selected: OutlineRow[];
    if (source.length <= maxEntries) {
        selected = source;
    } else if (source === l01Nodes && topNodes.length < 8 && topNodes.length < maxEntries) {
        // Keep all Parts (minLevel) plus stratified sample of chapters (minLevel + 1) across the entire book.
        const chapterNodes = l01Nodes.filter((n) => n.level === minLevel + 1);
        const sampledChapters = new Set(stratifiedSample(chapterNodes, maxEntries - topNodes.length));
        selected = l01Nodes.filter((n) => n.level === minLevel || sampledChapters.has(n));
    } else {
        selected = stratifiedSample(source, maxEntries);
    }

    const childCounts = options?.includeChildCounts ? countChildSubsections(nodes) : null;
    const lines = selected.map((n) => {
        const span = n.start_page === n.end_page ? `p.${n.start_page}` : `pp.${n.start_page}-${n.end_page}`;
        const indent = "  ".repeat(Math.min(Math.max(0, n.level - minLevel), 2));
        const subCount = childCounts?.get(n.order_index) ?? 0;
        const subNote = childCounts && subCount > 0 ? ` · ${subCount} sub` : "";
        return `${indent}[#${n.order_index}] ${n.title} (${span}${subNote})`;
    });

    if (selected.length < nodes.length) {
        const lastPage = options?.pageCount ?? nodes[nodes.length - 1].end_page;
        lines.push(
            `… (showing ${selected.length}/${nodes.length} entries spanning pp.1-${lastPage}; call paper_outline(parentOrderIndex=...) to expand any chapter)`
        );
    }
    return lines;
}

/**
 * Extracts the active chapter's local L1/L2/L3 section subtree around `anchorPage` for volatile turn context
 * (giving Mid/Late subsection awareness with 0 static systemPrompt mutation).
 */
export function buildLocalChapterOutline(nodes: OutlineRow[], anchorPage: number, maxEntries = 16): string[] {
    if (nodes.length === 0) return [];
    const minLevel = nodes.reduce((acc, n) => Math.min(acc, n.level), nodes[0].level);
    const totalSpan = Math.max(1, nodes[nodes.length - 1].end_page);
    const topNodes = nodes.filter((n) => n.level === minLevel);
    // If top level has few coarse Parts (<8), anchor at chapter level (minLevel + 1) when available.
    const chapterLevel = topNodes.length < 8 && nodes.some((n) => n.level === minLevel + 1) ? minLevel + 1 : minLevel;

    let chapterIdx = -1;
    for (let i = 0; i < nodes.length; i++) {
        const n = nodes[i];
        if (n.level === chapterLevel && n.start_page <= anchorPage && anchorPage <= n.end_page) {
            chapterIdx = i;
        }
    }
    if (chapterIdx < 0) {
        for (let i = 0; i < nodes.length; i++) {
            const n = nodes[i];
            if (n.level === minLevel && n.start_page <= anchorPage && anchorPage <= n.end_page) {
                chapterIdx = i;
            }
        }
    }
    if (chapterIdx < 0) return [];

    const chapter = nodes[chapterIdx];
    const subtree: OutlineRow[] = [chapter];
    for (let i = chapterIdx + 1; i < nodes.length; i++) {
        if (nodes[i].level <= chapter.level) break;
        // Skip overly deep L4 leaves unless the chapter is small; keep L2/L3 structure crisp.
        if (nodes[i].level <= chapter.level + 2 || totalSpan < 80) {
            subtree.push(nodes[i]);
        }
    }
    if (subtree.length <= 1) return [];

    // Center window around active page if subtree exceeds maxEntries.
    let activeIdx = 0;
    for (let i = 0; i < subtree.length; i++) {
        if (subtree[i].start_page <= anchorPage && anchorPage <= subtree[i].end_page) {
            activeIdx = i;
        }
    }

    let chosen: OutlineRow[];
    if (subtree.length <= maxEntries) {
        chosen = subtree;
    } else {
        const bodyBudget = maxEntries - 1;
        const half = Math.floor(bodyBudget / 2);
        let lo = Math.max(1, activeIdx - half);
        let hi = Math.min(subtree.length, lo + bodyBudget);
        lo = Math.max(1, hi - bodyBudget);
        chosen = [subtree[0], ...subtree.slice(lo, hi)];
    }

    return chosen.map((n) => {
        const span = n.start_page === n.end_page ? `p.${n.start_page}` : `pp.${n.start_page}-${n.end_page}`;
        const indent = "  ".repeat(Math.min(Math.max(0, n.level - chapter.level), 2));
        const isDeepestActive = subtree[activeIdx]?.order_index === n.order_index && n !== chapter;
        return `${indent}[#${n.order_index}] ${n.title} (${span})${isDeepestActive ? " ◀ current" : ""}`;
    });
}

function formatOutlineCompact(nodes: OutlineRow[], limit = 72): string[] {
    return buildFullBookOutlineMap(nodes, { maxEntries: limit });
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
            const batch = Array.isArray(args?.queries) ? args.queries.filter((x) => typeof x === "string" && x.trim().length > 0) : [];
            if (batch.length > 1) {
                return isChinese
                    ? `正在批量检索 ${Math.min(4, batch.length)} 个主题…`
                    : `Batch-searching ${Math.min(4, batch.length)} topics…`;
            }
            const q = typeof args?.query === "string" ? args.query.trim() : typeof batch[0] === "string" ? batch[0].trim() : "";
            const shortQ = q.length > 18 ? `${q.slice(0, 17)}…` : q;
            if (isChinese) {
                return shortQ ? `正在检索文档「${shortQ}」…` : "正在检索文档内容…";
            }
            return shortQ ? `Searching document for "${shortQ}"…` : "Searching document…";
        }
        case "paper_read_pages": {
            const ranges = Array.isArray(args?.ranges) ? args.ranges : [];
            const pages = Array.isArray(args?.pages) ? args.pages.filter((p) => typeof p === "number") : [];
            if (ranges.length > 0) {
                const spans = ranges
                    .slice(0, 3)
                    .map((r) => {
                        const obj = r as { startPage?: unknown; endPage?: unknown };
                        const rs = typeof obj?.startPage === "number" ? obj.startPage : undefined;
                        const re = typeof obj?.endPage === "number" ? obj.endPage : rs;
                        if (rs === undefined) return "";
                        return re !== undefined && re !== rs ? `pp.${rs}-${re}` : `p.${rs}`;
                    })
                    .filter(Boolean);
                if (spans.length > 0) {
                    const label = spans.join(", ") + (ranges.length > 3 ? "…" : "");
                    return isChinese ? `正在批量翻阅原文 ${label}…` : `Reading pages ${label}…`;
                }
            }
            if (pages.length > 0) {
                const label = pages.slice(0, 4).map((p) => `p.${p}`).join(", ") + (pages.length > 4 ? "…" : "");
                return isChinese ? `正在翻阅原文 ${label}…` : `Reading pages ${label}…`;
            }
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

function shortHash(text: string): string {
    return createHash("sha1").update(text).digest("hex").slice(0, 16);
}

function getPaperRowCached(snapshot: PaperContextSnapshot, cacheEntry: PaperCacheEntry): PaperRow | null {
    if (cacheEntry.paperRow !== undefined) {
        if (cacheEntry.paperRow) {
            syncPaperCacheFreshness(cacheEntry.paperRow.id, cacheEntry);
        }
        return cacheEntry.paperRow;
    }
    cacheEntry.paperRow = resolvePaperRow(snapshot.paperID);
    cacheEntry.dataVersion = getLibraryDataVersion();
    return cacheEntry.paperRow;
}

function getOutlineRowsCached(paperID: string, cacheEntry: PaperCacheEntry): OutlineRow[] {
    syncPaperCacheFreshness(paperID, cacheEntry);
    if (cacheEntry.outlineRows !== undefined) {
        return cacheEntry.outlineRows;
    }
    const rows = loadOutlineRows(paperID);
    cacheEntry.outlineRows = rows;
    cacheEntry.outlineCount = rows.length;
    cacheEntry.dataVersion = getLibraryDataVersion();
    return rows;
}

function getMemoryRowsCached(paperID: string, cacheEntry: PaperCacheEntry): MemoryRow[] {
    syncPaperCacheFreshness(paperID, cacheEntry);
    if (cacheEntry.memoryRows !== undefined) {
        return cacheEntry.memoryRows;
    }
    const rows = loadMemoryRows(paperID, undefined, 200);
    cacheEntry.memoryRows = rows;
    cacheEntry.memoryCount = rows.length;
    cacheEntry.memoryMaxUpdatedAt = rows.reduce((acc, r) => Math.max(acc, Number(r.updated_at || 0)), 0);
    cacheEntry.dataVersion = getLibraryDataVersion();
    return rows;
}

function getIndexCoverage(
    snapshot: PaperContextSnapshot | null,
    paperRow: PaperRow | null
): { indexed: number; total: number; isPartial: boolean } {
    const total = Math.max(snapshot?.pageCount ?? 0, paperRow?.page_count ?? 0);
    const snapIdx =
        typeof snapshot?.indexedPageCount === "number" && Number.isFinite(snapshot.indexedPageCount)
            ? snapshot.indexedPageCount
            : -1;
    const rowIdx =
        typeof paperRow?.indexed_page_count === "number" && Number.isFinite(paperRow.indexed_page_count)
            ? paperRow.indexed_page_count
            : -1;
    const indexed = Math.max(snapIdx, rowIdx);
    if (total <= 0 || indexed < 0) {
        return { indexed: Math.max(0, indexed), total, isPartial: false };
    }
    return {
        indexed: Math.min(indexed, total),
        total,
        isPartial: indexed < total,
    };
}

export function rankMemoriesForTurn(
    memories: MemoryRow[],
    options: {
        userText?: string;
        pageText?: string;
        selectionText?: string;
        anchorPage?: number;
        chapterStartPage?: number;
        chapterEndPage?: number;
        limit?: number;
    }
): MemoryRow[] {
    if (memories.length === 0) return [];
    const limit = Math.max(1, options.limit ?? 14);
    if (memories.length <= limit) return memories;

    const userText = (options.userText ?? "").trim();
    const haystack = `${userText}\n${options.selectionText ?? ""}\n${(options.pageText ?? "").slice(0, 3200)}`.toLowerCase();
    const userTokens = splitMixedScriptTokens(userText.toLowerCase()).filter((t) => t.length >= 2);
    const anchorPage = options.anchorPage ?? 0;
    const chLo = options.chapterStartPage ?? 0;
    const chHi = options.chapterEndPage ?? 0;
    const maxTs = memories.reduce((acc, m) => Math.max(acc, Number(m.updated_at || 0)), 1);
    const minTs = memories.reduce((acc, m) => Math.min(acc, Number(m.updated_at || 0)), maxTs);
    const tsSpan = Math.max(1, maxTs - minTs);

    const scored = memories.map((m) => {
        let score = 0;
        const keyLower = m.entry_key.trim().toLowerCase();
        const contentLower = m.content.toLowerCase();

        // 1. Glossary / key matches active user question or current page text
        if (keyLower.length >= 1 && haystack.includes(keyLower)) {
            score += m.kind === "glossary" ? 120 : 95;
        }
        // 2. Query token overlap
        for (const tok of userTokens) {
            if (keyLower.includes(tok)) {
                score += 55;
            } else if (contentLower.includes(tok)) {
                score += 25;
            }
        }
        // 3. Same-chapter or nearby-page proximity
        if (typeof m.page_number === "number" && anchorPage > 0) {
            const dist = Math.abs(m.page_number - anchorPage);
            if (dist <= 15) {
                score += 45 - Math.min(20, dist);
            } else if (chLo > 0 && chHi >= chLo && m.page_number >= chLo && m.page_number <= chHi) {
                score += 32;
            }
        }
        // 4. Preserve global chapter summaries spine across Early/Mid/Late reading
        if (m.kind === "summary") {
            score += 24;
        } else if (m.kind === "glossary") {
            score += 12;
        }
        // 5. Recency tiebreaker (0..10)
        score += ((Number(m.updated_at || 0) - minTs) / tsSpan) * 10;
        return { m, score };
    });

    scored.sort((a, b) => b.score - a.score || Number(b.m.updated_at || 0) - Number(a.m.updated_at || 0));
    return scored.slice(0, limit).map((x) => x.m);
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
            "   - 仅当回答明确依赖**当前页未给出的跨页内容**（如前文符号定义、他页公式编号 Eq./Theorem、跨章对比或全书结构）时，再按需最小化调用工具：小论文可直接 `paper_search` 或 `paper_read_pages`；长书直接参考下方完整章节地图（含 `[#order_index]`），需要某章细分小节时用 `paper_outline(parentOrderIndex=...)`，再 `paper_search(startPage, endPage)` / `paper_read_pages`。禁止用 bash 解析 PDF。",
            "   - 跨章对比或多主题综合时，优先单次批量调用 `paper_search(queries: [...])` 与 `paper_read_pages(ranges: [...])` 减少工具轮次。",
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
        "   - Only invoke tools minimally when the answer genuinely requires **cross-page context not present on the current page** (earlier symbol definitions, other-page Eq./Theorem citations, cross-section comparisons, or whole-book structure): for papers use `paper_search` or `paper_read_pages`; for long books use the full chapter map below (with `[#order_index]`), call `paper_outline(parentOrderIndex=...)` for subsections, then `paper_search(startPage, endPage)` / `paper_read_pages`. Never parse PDFs via bash.",
        "   - When comparing multiple chapters or topics, batch lookups in a single call with `paper_search(queries: [...])` and `paper_read_pages(ranges: [...])` to save round-trips.",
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
    language: PaperTermLanguage,
    options?: { allowOutlineUpgrade?: boolean }
): { block: string; hasOutline: boolean } {
    const paperKey = snapshot.paperID || snapshot.pdfPath;
    const cacheKey = `${paperKey}|${language}`;
    const allowUpgrade = options?.allowOutlineUpgrade ?? false;
    const cached = staticPromptCache.get(cacheKey);
    // KV-Cache Freeze: once emitted to an active session, NEVER mutate staticPrompt mid-session.
    if (cached && (cached.emittedToSession || cached.hasOutline || !allowUpgrade)) {
        cached.emittedToSession = true;
        return { block: cached.block, hasOutline: cached.hasOutline };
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

    const paperRow = getPaperRowCached(snapshot, cacheEntry);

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

    // Prefer full SQLite outlineRows (with [#order_index] and all Early/Mid/Late chapters);
    // never let a tiny 5-Part / 24-entry snapshot.outlinePreview hide late chapters!
    const dbOutlineRows = paperID ? getOutlineRowsCached(paperID, cacheEntry) : [];
    const tocPreview =
        dbOutlineRows.length > 0
            ? buildFullBookOutlineMap(dbOutlineRows, {
                  maxEntries: 72,
                  pageCount: Math.max(snapshot.pageCount, paperRow?.page_count ?? 0) || undefined,
              })
            : snapshot.outlinePreview && snapshot.outlinePreview.length > 0
              ? snapshot.outlinePreview.slice(0, 72)
              : [];

    if (tocPreview.length > 0) {
        lines.push("- Document Outline Map (full book chapters; use `paper_outline(parentOrderIndex=...)` for deeper subsections):");
        for (const item of tocPreview) {
            lines.push(`  ${item}`);
        }
    }

    lines.push("", buildReadingCompanionProtocol(language));
    const block = lines.join("\n");
    const entry: StaticPromptCacheEntry = {
        hasOutline: tocPreview.length > 0,
        block,
        emittedToSession: true,
    };
    staticPromptCache.set(cacheKey, entry);
    if (staticPromptCache.size > MAX_PAPER_CACHE_ENTRIES) {
        const oldestKey = staticPromptCache.keys().next().value;
        if (oldestKey !== undefined) staticPromptCache.delete(oldestKey);
    }
    return { block, hasOutline: entry.hasOutline };
}

function buildVolatileTurnContext(
    snapshot: PaperContextSnapshot,
    cacheEntry: PaperCacheEntry,
    imageState: { attached: boolean; blockedReason?: string },
    options?: {
        userText?: string;
        deltaState?: TurnDeltaState;
        staticHasOutline?: boolean;
    }
): string {
    const paperKey = snapshot.paperID || snapshot.pdfPath;
    const anchorPage = snapshot.imageSelection?.page ?? snapshot.selection?.page ?? snapshot.currentPage;
    const delta = options?.deltaState;

    const lines: string[] = [
        "[paper_term Turn Context]",
        `- Viewer Position: p.${snapshot.currentPage} / ${snapshot.pageCount}`,
    ];

    const paperRow =
        snapshot.indexedPageCount === undefined || snapshot.indexedPageCount < snapshot.pageCount || !snapshot.paperID
            ? getPaperRowCached(snapshot, cacheEntry)
            : cacheEntry.paperRow ?? null;
    const effectivePaperID = snapshot.paperID || paperRow?.id;
    const coverage = getIndexCoverage(snapshot, paperRow);
    if (coverage.total > 0 && coverage.isPartial) {
        lines.push(
            `- Index Coverage: ${coverage.indexed}/${coverage.total} pages indexed (background indexing in progress — full-book \`paper_search\` is incomplete, but \`paper_read_pages\` extracts unindexed pages on the fly using chapter page spans from the outline; avoid multi-page \`paper_render_page\`).`
        );
    }

    const outlineRows = effectivePaperID ? getOutlineRowsCached(effectivePaperID, cacheEntry) : [];

    // Notify model once if heuristic outline finished after static prompt was frozen without outline.
    if (options?.staticHasOutline === false && outlineRows.length > 0 && delta && !delta.notifiedLateOutline) {
        delta.notifiedLateOutline = true;
        lines.push(
            `- Outline Update: Full document outline is now indexed (${outlineRows.length} entries across pp.1-${snapshot.pageCount}); call \`paper_outline\` to browse all chapters.`
        );
    }

    let sectionPath = snapshot.currentSectionPath ?? [];
    let sectionRange = snapshot.currentSectionPageRange;
    const resolvedSection = outlineRows.length > 0 ? resolveSectionFromOutline(outlineRows, anchorPage) : null;
    if (sectionPath.length === 0 && resolvedSection) {
        sectionPath = resolvedSection.path;
        sectionRange = resolvedSection.range;
    }
    if (sectionPath.length > 0) {
        lines.push(`- Current Section: ${sectionPath.join(" > ")}${sectionRange ? ` (${sectionRange})` : ""}`);
    }

    // Local L1/L2/L3 chapter subtree around active page (zero KV-cache churn in systemPrompt).
    const chapterSubtree =
        snapshot.currentChapterOutline && snapshot.currentChapterOutline.length > 0
            ? snapshot.currentChapterOutline.slice(0, 16)
            : outlineRows.length > 0
              ? buildLocalChapterOutline(outlineRows, anchorPage, 16)
              : [];
    if (chapterSubtree.length > 0) {
        const subtreeSig = `${paperKey}|${shortHash(chapterSubtree.join("\n"))}`;
        if (delta && delta.lastSubtreeSig === subtreeSig) {
            lines.push(`- Active Chapter Subtree: (unchanged from earlier turn).`);
        } else {
            if (delta) delta.lastSubtreeSig = subtreeSig;
            lines.push("- Active Chapter Subtree:");
            for (const item of chapterSubtree) {
                lines.push(`  ${item}`);
            }
        }
    }

    // Immediate local viewport / figure / text selection context -> 0-tool-call answers (delta-deduplicated across turns).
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
            const capSlice = snapshot.imageCaptionContext.slice(0, 3000);
            const capSig = `${paperKey}|cap|${img.page}|${shortHash(capSlice)}`;
            if (delta && delta.lastCaptionSig === capSig) {
                lines.push(`- Caption & Referencing Context (p.${img.page}): (unchanged from earlier turn in this conversation).`);
            } else {
                if (delta) delta.lastCaptionSig = capSig;
                lines.push(`- Caption & Referencing Context (p.${img.page}):`);
                lines.push(`"""\n${capSlice}\n"""`);
            }
        }
        if (snapshot.currentPageExcerpt && snapshot.currentPageExcerpt.trim().length > 0) {
            const pageSlice = snapshot.currentPageExcerpt.slice(0, 8000);
            const pageSig = `${paperKey}|imgpage|${img.page}|${shortHash(pageSlice)}`;
            if (delta && delta.lastPageSig === pageSig) {
                lines.push(
                    `- Accompanying Full Page Text on p.${img.page}: (unchanged from earlier turn in this conversation — already provided; do not re-read p.${img.page}).`
                );
            } else {
                if (delta) delta.lastPageSig = pageSig;
                lines.push(`- Accompanying Full Page Text on p.${img.page} (already provided — do not re-read p.${img.page}):`);
                lines.push(`"""\n${pageSlice}\n"""`);
            }
        }
    } else if (snapshot.selection?.text) {
        const selSlice = snapshot.selection.text.slice(0, 2000);
        lines.push(`- Active User Selection (p.${snapshot.selection.page}):`);
        lines.push(`"""\n${selSlice}\n"""`);
        if (snapshot.selectionContext) {
            const ctxSlice = snapshot.selectionContext.slice(0, 3200);
            const pageSig = `${paperKey}|selctx|${snapshot.selection.page}|${shortHash(ctxSlice)}`;
            if (delta && delta.lastPageSig === pageSig) {
                lines.push(`- Surrounding Paragraph Context on p.${snapshot.selection.page}: (unchanged from earlier turn).`);
            } else {
                if (delta) delta.lastPageSig = pageSig;
                lines.push(`- Surrounding Paragraph Context on p.${snapshot.selection.page}:`);
                lines.push(`"""\n${ctxSlice}\n"""`);
            }
        } else if (snapshot.currentPageExcerpt) {
            const pageSlice = snapshot.currentPageExcerpt.slice(0, 6000);
            const pageSig = `${paperKey}|page|${snapshot.currentPage}|${shortHash(pageSlice)}`;
            if (delta && delta.lastPageSig === pageSig) {
                lines.push(`- Current Page Text (p.${snapshot.currentPage}): (unchanged from earlier turn).`);
            } else {
                if (delta) delta.lastPageSig = pageSig;
                lines.push(`- Current Page Text (p.${snapshot.currentPage}):`);
                lines.push(`"""\n${pageSlice}\n"""`);
            }
        }
    } else if (snapshot.currentPageExcerpt) {
        const pageSlice = snapshot.currentPageExcerpt.slice(0, 6000);
        const pageSig = `${paperKey}|page|${snapshot.currentPage}|${shortHash(pageSlice)}`;
        if (delta && delta.lastPageSig === pageSig) {
            lines.push(
                `- Current Page Text (p.${snapshot.currentPage}): (unchanged from earlier turn in this conversation — already provided; do not re-read p.${snapshot.currentPage}).`
            );
        } else {
            if (delta) delta.lastPageSig = pageSig;
            lines.push(`- Current Page Text (p.${snapshot.currentPage}):`);
            lines.push(`"""\n${pageSlice}\n"""`);
        }
    }

    // Cross-page continuity: prefer live snapshot.adjacentPageContext, or smart sub-0.1ms SQLite prev-page tail fallback.
    const explicitAdjacent = snapshot.adjacentPageContext?.trim();
    if (explicitAdjacent) {
        const adjSlice = explicitAdjacent.slice(0, 1800);
        const adjSig = `${paperKey}|adj|${anchorPage}|${shortHash(adjSlice)}`;
        if (delta && delta.lastAdjacentSig === adjSig) {
            lines.push(`- Adjacent Page Context (around p.${anchorPage}): (unchanged from earlier turn).`);
        } else {
            if (delta) delta.lastAdjacentSig = adjSig;
            lines.push(`- Adjacent Page Context (around p.${anchorPage}):`);
            lines.push(`"""\n${adjSlice}\n"""`);
        }
    } else if (
        effectivePaperID &&
        anchorPage > 1 &&
        snapshot.currentPageExcerpt &&
        needsBackwardContinuity(snapshot.currentPageExcerpt, options?.userText)
    ) {
        const prevRow = querySQLite<{ text: string }>(
            `SELECT text FROM paper_pages WHERE paper_id = ? AND page_number = ? LIMIT 1;`,
            [effectivePaperID, anchorPage - 1]
        )[0];
        if (prevRow?.text && prevRow.text.trim().length > 0) {
            const prevTail = extractPreviousPageContinuityTail(prevRow.text, 650);
            if (prevTail.length > 0) {
                const adjSig = `${paperKey}|prevtail|${anchorPage - 1}|${shortHash(prevTail)}`;
                if (delta && delta.lastAdjacentSig === adjSig) {
                    lines.push(`- Previous Page Continuity Tail (p.${anchorPage - 1}): (unchanged from earlier turn).`);
                } else {
                    if (delta) delta.lastAdjacentSig = adjSig;
                    lines.push(`- Previous Page Continuity Tail (p.${anchorPage - 1}):`);
                    lines.push(`"""\n${prevTail}\n"""`);
                }
            }
        }
    }

    // Persistent reading memory: relevance-ranked across the full book + delta-deduplicated!
    if (effectivePaperID) {
        const allMemories = getMemoryRowsCached(effectivePaperID, cacheEntry);
        if (allMemories.length > 0) {
            const ranked = rankMemoriesForTurn(allMemories, {
                userText: options?.userText,
                pageText: snapshot.currentPageExcerpt,
                selectionText: snapshot.selection?.text ?? snapshot.imageCaptionContext,
                anchorPage,
                chapterStartPage: resolvedSection?.startPage,
                chapterEndPage: resolvedSection?.endPage,
                limit: 14,
            });
            const formattedMem = ranked.map((m) => {
                const pg = m.page_number ? ` (p.${m.page_number})` : "";
                const clipped = m.content.length > 240 ? `${m.content.slice(0, 239)}…` : m.content;
                return `  [${m.kind}] ${m.entry_key}${pg}: ${clipped}`;
            });
            const memSig = `${paperKey}|mem|${allMemories.length}|${shortHash(formattedMem.join("\n"))}`;
            if (delta && delta.lastMemorySig === memSig) {
                lines.push(
                    `- Saved Reading Memory: (unchanged from earlier turn — ${allMemories.length} saved; use \`paper_memory_get\` for full list).`
                );
            } else {
                if (delta) delta.lastMemorySig = memSig;
                const countNote =
                    ranked.length < allMemories.length
                        ? `showing ${ranked.length}/${allMemories.length} relevant entries; use \`paper_memory_get\` for more`
                        : `${allMemories.length} entries`;
                lines.push(`- Saved Reading Memory (${countNote}):`);
                lines.push(...formattedMem);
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
    const coverage = getIndexCoverage(ctx, paper);
    const covNote = coverage.total > 0 && coverage.isPartial ? ` | indexed=${coverage.indexed}/${coverage.total}p` : "";
    if (ctx) {
        const sec = ctx.currentSectionPath?.length
            ? ` | section=${ctx.currentSectionPath.join(" > ")}${ctx.currentSectionPageRange ? ` (${ctx.currentSectionPageRange})` : ""}`
            : "";
        lines.push(`Viewer: page ${ctx.currentPage}/${ctx.pageCount}${sec}${covNote} | pdf=${ctx.pdfPath}`);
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

export function isLikelyTocPage(text: string, pageNumber: number): boolean {
    if (/[.…·]{5,}/.test(text)) return true;
    if (pageNumber <= 15) {
        const dotCount = (text.match(/[.…]/g) ?? []).length;
        if (dotCount >= 35) return true;
    }
    return false;
}

export function isLikelyIndexPage(text: string): boolean {
    const lines = text
        .split(/\r?\n/)
        .map((l) => l.trim())
        .filter(Boolean);
    if (lines.length === 0) return false;

    let hasIndexHeading = false;
    for (const line of lines.slice(0, 3)) {
        if (
            /^(?:(?:索引|术语索引|名词索引|主题索引|subject\s+index|author\s+index|index)(?:[\s·—\-–:|]*\d+)?|\d+\s+(?:索引|index))$/i.test(
                line
            )
        ) {
            hasIndexHeading = true;
            break;
        }
    }

    let entryLines = 0;
    for (const line of lines) {
        if (
            /^[^\d].{1,120}[,，]\s*\d{1,4}(?:\s*[,，\-–]\s*\d{1,4})*\s*$/.test(line) ||
            (line.match(/[,，]\s*\d{1,4}(?:\s*[,，]\s*\d{1,4})*(?=\s|$)/g)?.length ?? 0) >= 2
        ) {
            entryLines++;
        }
    }

    if (hasIndexHeading) {
        return entryLines >= 3;
    }
    return lines.length >= 10 && entryLines >= 8 && entryLines / lines.length >= 0.45;
}

export function isLikelyReferencesPage(text: string): boolean {
    const lines = text
        .split(/\r?\n/)
        .map((l) => l.trim())
        .filter(Boolean);
    if (lines.length === 0) return false;

    let hasBibHeading = false;
    for (const line of lines.slice(0, 3)) {
        if (
            /^(?:(?:参考文献|参考资料|引用文献|references|bibliography|works\s+cited)(?:[\s·—\-–:|]*\d+)?|\d+\s+(?:参考文献|references|bibliography))$/i.test(
                line
            )
        ) {
            hasBibHeading = true;
            break;
        }
    }

    let numberedRefs = 0;
    let bibLines = 0;
    for (const line of lines) {
        if (/^\[\d{1,4}\]\s+[A-Z\u4e00-\u9fff]/.test(line)) {
            numberedRefs++;
        }
        if (
            /\[(?:J|C|M|D|R|EB\/OL)\](?:\/\/|\.)/.test(line) ||
            /^[A-Z][A-Za-z'\-]+\s+[A-Z](?:\.|\s)[^.]{0,90}\b(?:19|20)\d{2}[a-z]?[.)]/.test(line) ||
            /^[A-Z][A-Za-z'\-]+,\s+[A-Z]\.[^.]{0,90}\b(?:19|20)\d{2}[a-z]?[.)]/.test(line) ||
            /\b(?:arXiv:\d{4}\.\d{4,5}|doi:\s*10\.\d{4,})\b/i.test(line)
        ) {
            bibLines++;
        }
    }

    if (hasBibHeading) {
        return numberedRefs + bibLines >= 2;
    }
    return numberedRefs >= 5 || bibLines >= 5;
}

export function isCitationOrAuthorQuery(rawQuery: string): boolean {
    const q = rawQuery.trim();
    if (!q) return false;
    return (
        /\b(?:19\d{2}|20[0-3]\d)\b/.test(q) ||
        /\bet\s+al\.?\b/i.test(q) ||
        /\b(?:arXiv[:\s]?\d{4}\.\d{4,5}|doi[:\s]?10\.\d{4,}|ISBN|ISSN)\b/i.test(q) ||
        /^\[\d{1,4}\]$/.test(q) ||
        /(?:参考文献|引用文献|\breferences\b|\bbibliography\b|\bcitation\b)/i.test(q)
    );
}

function hasExactTopHeadingMatch(text: string, rawQuery: string): boolean {
    const normalizedQuery = rawQuery.trim().toLowerCase().replace(/\s+/g, " ");
    if (!normalizedQuery || normalizedQuery.length > 64) return false;
    const topLines = text
        .split(/\r?\n/)
        .map((l) => l.trim())
        .filter(Boolean)
        .slice(0, 4);
    for (const line of topLines) {
        const stripped = line
            .replace(/^(?:第\s*[0-9一二三四五六七八九十百]+\s*[章节部分篇]|chapter\s+\d+|section\s+\d+(?:\.\d+)*|appendix\s+[a-z\d]+|附录\s*[a-z\d]+|\d+(?:\.\d+)*|[A-Z]\.\d+(?:\.\d+)*)[\s.:：·\-–—]+/i, "")
            .trim()
            .toLowerCase()
            .replace(/\s+/g, " ");
        if (stripped === normalizedQuery) {
            return true;
        }
    }
    return false;
}

const NEW_CHAPTER_TOP_RE =
    /^(?:第\s*[0-9一二三四五六七八九十百]+\s*[章部分篇]|chapter\s+\d+|part\s+[ivx\d]+|appendix\s+[a-z\d]|附录\s*[a-z\d]|参考文献|references|bibliography|目录|contents|table\s+of\s+contents|前言|preface|索引|index)(?:[\s.:：·\-–—]|$)/i;
const RUNNING_DATE_OR_PAGE_RE =
    /^(?:\d{1,4}|\d{4}\s*年\s*\d{1,2}\s*月\s*\d{1,2}\s*日(?:\s+\d{1,4})?|p(?:age)?\.?\s*\d{1,4})$/i;
const NUMBERED_SUBSECTION_HEADING_RE = /^(?:\d+(?:\.\d+){1,4}|[A-Z]\.\d+(?:\.\d+)*)\s+\S/;
const CONTINUATION_OPEN_RE =
    /^(?:[a-z]|[,;:\])，、。．；：—–=≈≤≥≠+\-×÷·⋅]|后[，,、]|因此|所以|从而|于是|进而|由此|同理|类似地|其中|此外|另外|同时|但是|然而|不过|接着|然后|最后|综上|可见|即|也就是说|换言之|代入|结合|根据(?:上式|上述|公式|式)|由(?:上式|上述|公式|式)|步骤\s*[2-9二三四五六七八九]|where\b|therefore\b|thus\b|hence\b|consequently\b|moreover\b|furthermore\b|however\b|similarly\b|analogously\b|substituting\b|combining\b|note\s+that\b|from\s+(?:eq\.?|equation|\()|in\s+(?:eq\.?|equation)|then\b|next\b|step\s+[2-9]\b)/i;

function isEquationDefinedBefore(text: string, eqNum: string, beforeIndex: number): boolean {
    const escaped = eqNum.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const defRe = new RegExp(`(?<!(?:公式|式|方程|Eq\\.?|Equation|由|根据|代入|结合|参见|见|如)\\s*)[（(]\\s*${escaped}\\s*[）)](?:\\s|$|\\n)`, "gi");
    let m: RegExpExecArray | null;
    while ((m = defRe.exec(text)) !== null) {
        if (m.index < beforeIndex) return true;
    }
    return false;
}

/**
 * Detects whether a page opens mid-derivation/mid-sentence or references an equation/figure/table/algorithm
 * not defined earlier on the current page (used for sub-0.1ms previous-page continuity tail lookup).
 */
export function needsBackwardContinuity(pageExcerpt: string, userText?: string): boolean {
    const rawLines = pageExcerpt
        .split(/\r?\n/)
        .map((l) => l.trim())
        .filter(Boolean);
    if (rawLines.length === 0) return false;

    // Never pull previous chapter's tail onto a new chapter/appendix opener.
    if (NEW_CHAPTER_TOP_RE.test(rawLines[0])) {
        return false;
    }

    // Skip up to 2 running-header lines (e.g. "8.5 现代Transformer 的常见优化" + "2026 年11 月13 日 232").
    let bodyIdx = 0;
    if (rawLines.length >= 2 && RUNNING_DATE_OR_PAGE_RE.test(rawLines[1])) {
        bodyIdx = 2;
    } else if (RUNNING_DATE_OR_PAGE_RE.test(rawLines[0])) {
        bodyIdx = 1;
    }
    const firstBody = rawLines[bodyIdx] ?? rawLines[0];
    if (!firstBody || NEW_CHAPTER_TOP_RE.test(firstBody)) {
        return false;
    }

    const startsNewSubsection = NUMBERED_SUBSECTION_HEADING_RE.test(firstBody);
    if (!startsNewSubsection) {
        if (CONTINUATION_OPEN_RE.test(firstBody)) {
            return true;
        }
        // Short leading sentence fragment closing a sentence from the previous page (e.g. "坐标轴上一个样本．").
        if (
            /^[\u4e00-\u9fffA-Za-z0-9\-–—（）()]{1,18}[。．]/.test(firstBody) &&
            !/^(?:图|表|算法|例|定理|引理|命题|定义|注|思考|习题|第|\d)/.test(firstBody)
        ) {
            return true;
        }
    }

    // Signal B: references an equation (e.g. 式(8.55), Eq.(8.55), or userText "(8.55)") not defined earlier on this page.
    const headWindow = pageExcerpt.slice(0, 1800);
    const eqRefRe = /(?:公式|式|方程|Eq\.?|Equation)\s*[（(]\s*(\d+(?:\.\d+)+)\s*[）)]/gi;
    let m: RegExpExecArray | null;
    while ((m = eqRefRe.exec(headWindow)) !== null) {
        const eqNum = m[1];
        if (!isEquationDefinedBefore(pageExcerpt, eqNum, m.index)) {
            return true;
        }
    }
    if (userText) {
        const userEqRe = /[（(]\s*(\d+\.\d+(?:\.\d+)?)\s*[）)]/g;
        while ((m = userEqRe.exec(userText)) !== null) {
            const eqNum = m[1];
            if (!isEquationDefinedBefore(pageExcerpt, eqNum, pageExcerpt.length)) {
                return true;
            }
        }
    }

    // Signal C: references a figure/table/algorithm not captioned on this page.
    const refSource = `${pageExcerpt.slice(0, 1200)}\n${userText ?? ""}`;
    const objRefRe = /(图|表|算法|Fig\.?|Figure|Table|Algorithm)\s*(\d+(?:\.\d+)+)/gi;
    while ((m = objRefRe.exec(refSource)) !== null) {
        const kind = m[1].replace(/\.$/, "");
        const num = m[2];
        const escapedKind = kind.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
        const escapedNum = num.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
        const captionRe = new RegExp(
            `(?:^|\\n)\\s*${escapedKind}\\.?\\s*${escapedNum}(?:\\s+(?!(?:展示|给出|列出|所示|中|可见|可知|说明|以|显示|比较|对比|如|为|是))|\\s*[:：])`,
            "i"
        );
        if (!captionRe.test(pageExcerpt)) {
            return true;
        }
    }

    // Signal D: sequential equation jump right near the top of a continuation page (e.g. starts with (8.56) without (8.55)).
    if (!startsNewSubsection) {
        const topEqMatch = /[（(]\s*(\d+)\.(\d+)\s*[）)](?:\s|$|\n)/.exec(pageExcerpt.slice(0, 500));
        if (topEqMatch) {
            const major = topEqMatch[1];
            const minor = Number(topEqMatch[2]);
            if (minor >= 2) {
                const prevEq = `${major}.${minor - 1}`;
                if (!pageExcerpt.includes(`(${prevEq})`) && !pageExcerpt.includes(`（${prevEq}）`)) {
                    return true;
                }
            }
        }
    }

    return false;
}

/**
 * Extracts a compact, sentence-snapped tail (~650 chars) from the bottom of the previous page,
 * stripping trailing URL/page-number footers while keeping equations and lead-in sentences intact.
 */
export function extractPreviousPageContinuityTail(prevPageText: string, maxChars = 650): string {
    const lines = prevPageText.replace(/\r\n/g, "\n").split("\n");
    while (lines.length > 0) {
        const tail = lines[lines.length - 1].trim();
        if (
            tail === "" ||
            /^https?:\/\/\S+$/i.test(tail) ||
            RUNNING_DATE_OR_PAGE_RE.test(tail)
        ) {
            lines.pop();
        } else {
            break;
        }
    }
    const cleaned = lines.join("\n").trim();
    if (!cleaned) return "";
    if (cleaned.length <= maxChars) return cleaned;

    const rawStart = cleaned.length - maxChars;
    const minKeep = Math.min(cleaned.length, Math.floor(maxChars * 0.6));
    const maxSnapStart = cleaned.length - minKeep;
    const snapWindow = cleaned.slice(rawStart, Math.min(cleaned.length, maxSnapStart));

    let start = rawStart;
    // Prefer snapping forward to a clean sentence boundary or line start after sentence punctuation.
    const sentBreak = /[。．！？.!?]\s*\n?/.exec(snapWindow);
    if (sentBreak) {
        start = rawStart + sentBreak.index + sentBreak[0].length;
    } else {
        const nlIdx = snapWindow.indexOf("\n");
        if (nlIdx >= 0) {
            start = rawStart + nlIdx + 1;
        }
    }
    const sliced = cleaned.slice(start).trim();
    return sliced ? `…${sliced}` : cleaned.slice(rawStart).trim();
}

export function coalescePageRanges(pages: number[]): Array<{ startPage: number; endPage: number }> {
    const sorted = Array.from(new Set(pages.filter((p) => Number.isInteger(p) && p >= 1))).sort((a, b) => a - b);
    if (sorted.length === 0) return [];
    const ranges: Array<{ startPage: number; endPage: number }> = [];
    let startPage = sorted[0];
    let endPage = sorted[0];
    for (let i = 1; i < sorted.length; i++) {
        if (sorted[i] === endPage + 1) {
            endPage = sorted[i];
        } else {
            ranges.push({ startPage, endPage });
            startPage = sorted[i];
            endPage = sorted[i];
        }
    }
    ranges.push({ startPage, endPage });
    return ranges;
}

export function extractPagesViaCLI(
    pdfPath: string,
    startPage: number,
    endPage: number,
    appBinaryPath: string | null = resolveAppBinaryPath()
): Map<number, string> {
    const out = new Map<number, string>();
    if (!appBinaryPath || !existsSync(appBinaryPath) || !pdfPath || !existsSync(pdfPath)) {
        return out;
    }
    const lo = Math.max(1, Math.floor(startPage));
    const hi = Math.max(lo, Math.floor(endPage));
    try {
        const stdout = execFileSync(
            appBinaryPath,
            ["--extract-text", pdfPath, String(lo), String(hi)],
            {
                encoding: "utf8",
                timeout: 5000,
                maxBuffer: 8 * 1024 * 1024,
                stdio: ["ignore", "pipe", "pipe"],
            }
        ).trim();
        if (!stdout) return out;
        const parsed = JSON.parse(stdout) as {
            pageCount?: unknown;
            pages?: Array<{ page?: unknown; page_number?: unknown; text?: unknown }>;
        };
        if (!Array.isArray(parsed?.pages)) return out;
        for (const item of parsed.pages) {
            const pNum =
                typeof item?.page === "number"
                    ? item.page
                    : typeof item?.page_number === "number"
                      ? item.page_number
                      : NaN;
            if (Number.isInteger(pNum) && pNum >= lo && pNum <= hi && typeof item?.text === "string") {
                out.set(pNum, item.text);
            }
        }
    } catch {
        // Gracefully degrade to partial-index fallback when CLI binary is unavailable or unsupported.
    }
    return out;
}

/**
 * Extracts a rich 180–240 char sentence-aware highlighted snippet from full page text,
 * replacing FTS5 trigram's 33–37 char CJK snippets with readable sentence context.
 */
export function extractRichSnippet(pageText: string, highlightTerms: string[], targetLen = 220): string {
    const clean = pageText.replace(CJK_NEWLINE_RE, "$1$2").replace(/\s+/g, " ").trim();
    if (!clean) return "";
    const terms = Array.from(
        new Set(
            highlightTerms
                .map((t) => t.trim())
                .filter((t) => t.length > 0)
        )
    ).sort((a, b) => b.length - a.length);

    const lower = clean.toLowerCase();
    let bestPos = -1;
    let bestTermLen = 0;

    // Prefer the cluster containing the most matched terms (or earliest exact hit if single term).
    if (terms.length > 1) {
        const positions: Array<{ pos: number; len: number; termIdx: number }> = [];
        for (let ti = 0; ti < terms.length; ti++) {
            const needle = terms[ti].toLowerCase();
            let from = 0;
            let count = 0;
            while (count < 8) {
                const idx = lower.indexOf(needle, from);
                if (idx < 0) break;
                positions.push({ pos: idx, len: needle.length, termIdx: ti });
                from = idx + Math.max(1, needle.length);
                count++;
            }
        }
        if (positions.length > 0) {
            positions.sort((a, b) => a.pos - b.pos);
            let bestScore = -1;
            for (let i = 0; i < positions.length; i++) {
                const seenTerms = new Set<number>([positions[i].termIdx]);
                for (let j = i + 1; j < positions.length && positions[j].pos - positions[i].pos <= targetLen; j++) {
                    seenTerms.add(positions[j].termIdx);
                }
                if (seenTerms.size > bestScore) {
                    bestScore = seenTerms.size;
                    bestPos = positions[i].pos;
                    bestTermLen = positions[i].len;
                }
            }
        }
    }
    if (bestPos < 0) {
        for (const t of terms) {
            const idx = lower.indexOf(t.toLowerCase());
            if (idx >= 0) {
                bestPos = idx;
                bestTermLen = t.length;
                break;
            }
        }
    }

    if (bestPos < 0) {
        return clean.length <= targetLen ? clean : `${clean.slice(0, targetLen)}…`;
    }

    const lead = Math.floor(targetLen * 0.35);
    let start = Math.max(0, bestPos - lead);
    let end = Math.min(clean.length, start + targetLen);
    if (end - start < targetLen && start > 0) {
        start = Math.max(0, end - targetLen);
    }

    // Snap window boundaries to nearest sentence punctuation within ±40 chars.
    if (start > 0) {
        const searchStart = Math.max(0, start - 36);
        const searchSlice = clean.slice(searchStart, Math.min(bestPos, start + 24));
        const m = /[。！？；.!?\n][^。！？；.!?\n]*$/.exec(searchSlice);
        if (m) {
            const candidate = searchStart + m.index + 1;
            if (candidate <= bestPos) start = candidate;
        }
    }
    if (end < clean.length) {
        const searchSlice = clean.slice(Math.max(bestPos + bestTermLen, end - 24), Math.min(clean.length, end + 40));
        const m = /[。！？；.!?\n]/.exec(searchSlice);
        if (m) {
            end = Math.max(bestPos + bestTermLen, end - 24) + m.index + 1;
        }
    }

    let windowText = clean.slice(start, end).trim();
    if (terms.length > 0) {
        const escaped = terms.slice(0, 6).map((t) => t.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"));
        try {
            const hlRe = new RegExp(`(${escaped.join("|")})`, "gi");
            let highlights = 0;
            windowText = windowText.replace(hlRe, (match) => {
                if (highlights >= 6) return match;
                highlights++;
                return `[${match}]`;
            });
        } catch {
            // Leave unhighlighted if regex construction fails.
        }
    }

    return `${start > 0 ? "…" : ""}${windowText}${end < clean.length ? "…" : ""}`;
}

interface RawSearchHit {
    page_number: number;
    text: string;
    score: number;
    tier: number;
}

function runScoredLikeSearch(
    paperID: string,
    tokens: string[],
    lo: number,
    hi: number,
    mode: "AND" | "OR",
    limit: number
): RawSearchHit[] {
    const cleanTokens = Array.from(new Set(tokens.map((t) => t.trim()).filter(Boolean)));
    if (cleanTokens.length === 0) return [];

    const params: SqliteParam[] = [];
    const scoreTerms: string[] = [];

    for (const tok of cleanTokens) {
        const lowerTok = tok.toLowerCase();
        const tokLen = Math.max(1, lowerTok.length);
        // Diminishing-return TF score (capped at 12 per token) + heading/top-220-char boost + token match bonus
        scoreTerms.push(
            `(MIN(12.0, CAST(LENGTH(LOWER(text)) - LENGTH(REPLACE(LOWER(text), ?, '')) AS REAL) / ${tokLen}.0) + CASE WHEN INSTR(LOWER(SUBSTR(text, 1, 220)), ?) > 0 THEN 4.0 ELSE 0.0 END + CASE WHEN INSTR(LOWER(text), ?) > 0 THEN 20.0 ELSE 0.0 END)`
        );
        params.push(lowerTok, lowerTok, lowerTok);
    }

    const whereClauses: string[] = [];
    params.push(paperID, lo, hi);
    for (const tok of cleanTokens) {
        whereClauses.push(`LOWER(text) LIKE ? ESCAPE '\\'`);
        params.push(`%${escapeLikePattern(tok.toLowerCase())}%`);
    }
    params.push(Math.max(limit * 2, 16));

    const whereExpr = whereClauses.join(mode === "AND" ? " AND " : " OR ");
    const tocPenaltyExpr = `CASE WHEN text LIKE '%....%' OR text LIKE '%……%' THEN -8.0 ELSE 0.0 END`;
    const scoreExpr = `(${scoreTerms.join(" + ")} + ${tocPenaltyExpr})`;

    const rows = querySQLite<{ page_number: number; text: string; score: number }>(
        `SELECT page_number, text, ${scoreExpr} AS score
         FROM paper_pages
         WHERE paper_id = ?
           AND page_number BETWEEN ? AND ?
           AND (${whereExpr})
         ORDER BY score DESC, page_number ASC
         LIMIT ?;`,
        params
    );

    return rows.map((r) => ({
        page_number: Number(r.page_number),
        text: r.text ?? "",
        // Negate so lower rank = better, matching bm25() ordering convention
        score: -Number(r.score || 0),
        tier: mode === "AND" ? 1 : 2,
    }));
}

export function searchPagesInSQLite(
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
    const schemaVersion = getLibrarySchemaVersion();
    const isSymbol = hasSymbolOrHyphenQuery(trimmed);
    const wsTokens = trimmed.split(/\s+/).filter(Boolean);
    const scriptTokens = splitMixedScriptTokens(trimmed);
    const highlightTerms = Array.from(new Set([...wsTokens, ...scriptTokens]));
    const backfillFloor = Math.min(limit, 3);
    const fetchLimit = Math.max(limit * 2, 16);

    const exemptReferences = isCitationOrAuthorQuery(trimmed);
    const collected = new Map<number, RawSearchHit>();
    const addHits = (rows: Array<{ page_number: number; text: string; rank?: number; score?: number }>, tier: number) => {
        for (const r of rows) {
            const pNum = Number(r.page_number);
            if (!Number.isFinite(pNum) || pNum < lo || pNum > hi) continue;
            const text = r.text ?? "";
            const baseRank = Number(r.rank ?? r.score ?? 0);
            const isBackMatter =
                isLikelyTocPage(text, pNum) ||
                isLikelyIndexPage(text) ||
                (!exemptReferences && isLikelyReferencesPage(text));
            const backMatterBump = isBackMatter ? (tier === 0 ? 2.5 : 8.0) : 0;
            const headingTiebreaker = !isBackMatter && tier === 0 && hasExactTopHeadingMatch(text, trimmed) ? -0.35 : 0;
            const adjusted = baseRank + backMatterBump + headingTiebreaker;
            const existing = collected.get(pNum);
            if (!existing || tier < existing.tier || (tier === existing.tier && adjusted < existing.score)) {
                collected.set(pNum, { page_number: pNum, text, score: adjusted, tier });
            }
        }
    };

    if (schemaVersion >= 2) {
        // Schema v2: contentless CJK-char-spaced `paper_pages_fts` + external-content `paper_pages_trigram`
        if (!isSymbol) {
            const andFts = buildV2CJKFTSQuery(wsTokens, "AND");
            if (andFts) {
                const rows = querySQLite<{ page_number: number; text: string; rank: number }>(
                    `SELECT p.page_number, p.text, bm25(paper_pages_fts) AS rank
                     FROM paper_pages_fts
                     CROSS JOIN paper_pages p ON p.rowid = paper_pages_fts.rowid
                     WHERE paper_pages_fts MATCH ?
                       AND p.paper_id = ?
                       AND p.page_number BETWEEN ? AND ?
                     ORDER BY rank ASC
                     LIMIT ?;`,
                    [andFts, paperID, lo, hi, fetchLimit]
                );
                addHits(rows, 0);
            }
            if (collected.size < backfillFloor && wsTokens.length > 1) {
                const orFts = buildV2CJKFTSQuery(wsTokens, "OR");
                if (orFts) {
                    const rows = querySQLite<{ page_number: number; text: string; rank: number }>(
                        `SELECT p.page_number, p.text, bm25(paper_pages_fts) AS rank
                         FROM paper_pages_fts
                         CROSS JOIN paper_pages p ON p.rowid = paper_pages_fts.rowid
                         WHERE paper_pages_fts MATCH ?
                           AND p.paper_id = ?
                           AND p.page_number BETWEEN ? AND ?
                         ORDER BY rank ASC
                         LIMIT ?;`,
                        [orFts, paperID, lo, hi, fetchLimit]
                    );
                    addHits(rows, 2);
                }
            }
        }

        // Symbol/hyphen queries (CD-1, Q-Learning, O(n log n), C++, B+树) or empty FTS fallback -> external trigram + scored LIKE
        if (isSymbol || collected.size === 0) {
            const triTokens = wsTokens.filter((t) => t.length >= 3);
            const shortTokens = wsTokens.filter((t) => t.length < 3);
            if (triTokens.length > 0) {
                const andMatch = triTokens.map((t) => `"${t.replace(/"/g, '""')}"`).join(" AND ");
                const params: SqliteParam[] = [andMatch, paperID, lo, hi];
                let shortSql = "";
                for (const st of shortTokens) {
                    shortSql += ` AND LOWER(p.text) LIKE ? ESCAPE '\\'`;
                    params.push(`%${escapeLikePattern(st.toLowerCase())}%`);
                }
                params.push(fetchLimit);
                const rows = querySQLite<{ page_number: number; text: string; rank: number }>(
                    `SELECT p.page_number, p.text, bm25(paper_pages_trigram) AS rank
                     FROM paper_pages_trigram
                     CROSS JOIN paper_pages p ON p.rowid = paper_pages_trigram.rowid
                     WHERE paper_pages_trigram MATCH ?
                       AND p.paper_id = ?
                       AND p.page_number BETWEEN ? AND ?${shortSql}
                     ORDER BY rank ASC
                     LIMIT ?;`,
                    params
                );
                addHits(rows, 0);
            }
            // Mixed symbol+CJK spacing tolerance (e.g. `B+树` matching `B+ 树`)
            if (collected.size < backfillFloor && scriptTokens.length > wsTokens.length) {
                addHits(runScoredLikeSearch(paperID, scriptTokens, lo, hi, "AND", limit), 1);
            }
            if (collected.size === 0) {
                addHits(runScoredLikeSearch(paperID, wsTokens, lo, hi, "AND", limit), 1);
            }
            if (collected.size < backfillFloor && (wsTokens.length > 1 || scriptTokens.length > 1)) {
                const orTokens = scriptTokens.length > wsTokens.length ? scriptTokens : wsTokens;
                addHits(runScoredLikeSearch(paperID, orTokens, lo, hi, "OR", limit), 2);
            }
        }
    } else {
        // Legacy Schema v0/v1 path (backwards-compatible with existing DBs prior to v2 migration)
        if (!containsCJK(trimmed) && !isSymbol) {
            const fts = buildFTSQuery(trimmed);
            if (fts) {
                const rows = querySQLite<{ page_number: number; text: string; rank: number }>(
                    `SELECT CAST(f.page_number AS INTEGER) AS page_number,
                            COALESCE(p.text, f.text) AS text,
                            bm25(paper_pages_fts) AS rank
                     FROM paper_pages_fts f
                     LEFT JOIN paper_pages p ON p.paper_id = f.paper_id AND p.page_number = CAST(f.page_number AS INTEGER)
                     WHERE f.paper_id = ?
                       AND CAST(f.page_number AS INTEGER) BETWEEN ? AND ?
                       AND paper_pages_fts MATCH ?
                     ORDER BY rank ASC
                     LIMIT ?;`,
                    [paperID, lo, hi, fts, fetchLimit]
                );
                addHits(rows, 0);
            }
        }

        if (collected.size < backfillFloor) {
            const triTokens = wsTokens.filter((t) => t.length >= 3);
            const shortTokens = wsTokens.filter((t) => t.length < 3);
            if (triTokens.length > 0) {
                const andMatch = triTokens.map((t) => `"${t.replace(/"/g, '""')}"`).join(" AND ");
                const params: SqliteParam[] = [paperID, lo, hi, andMatch];
                let shortSql = "";
                for (const st of shortTokens) {
                    shortSql += ` AND LOWER(t.text) LIKE ? ESCAPE '\\'`;
                    params.push(`%${escapeLikePattern(st.toLowerCase())}%`);
                }
                params.push(fetchLimit);
                const rows = querySQLite<{ page_number: number; text: string; rank: number }>(
                    `SELECT CAST(t.page_number AS INTEGER) AS page_number,
                            t.text AS text,
                            bm25(paper_pages_trigram) AS rank
                     FROM paper_pages_trigram t
                     WHERE t.paper_id = ?
                       AND CAST(t.page_number AS INTEGER) BETWEEN ? AND ?
                       AND paper_pages_trigram MATCH ?${shortSql}
                     ORDER BY rank ASC
                     LIMIT ?;`,
                    params
                );
                addHits(rows, 0);
            }

            // Mixed Latin/CJK boundary tolerance (`Transformer块` -> `["Transformer", "块"]`, `TCP三次握手` -> `["TCP", "三次握手"]`)
            if (collected.size < backfillFloor && scriptTokens.length > wsTokens.length) {
                addHits(runScoredLikeSearch(paperID, scriptTokens, lo, hi, "AND", limit), 1);
            }
            // Scored TF + heading-boost LIKE fallback (fixes 1–2 char CJK `栈`/`死锁`/`卷积`/`采样`!)
            if (collected.size === 0) {
                addHits(runScoredLikeSearch(paperID, wsTokens, lo, hi, "AND", limit), 1);
            }
            if (collected.size < backfillFloor && (wsTokens.length > 1 || scriptTokens.length > 1)) {
                const orTokens = scriptTokens.length > wsTokens.length ? scriptTokens : wsTokens;
                addHits(runScoredLikeSearch(paperID, orTokens, lo, hi, "OR", limit), 2);
            }
        }
    }

    const sorted = Array.from(collected.values())
        .sort((a, b) => a.tier - b.tier || a.score - b.score || a.page_number - b.page_number)
        .slice(0, limit);

    return sorted.map((h) => ({
        page_number: h.page_number,
        snippet: extractRichSnippet(h.text, highlightTerms, 220),
    }));
}

export default function (pi: ExtensionAPI) {
    let contextWatcher: FSWatcher | null = null;
    let watchTimer: ReturnType<typeof setTimeout> | null = null;
    let contextWatchRetryTimer: ReturnType<typeof setTimeout> | null = null;
    let agentModeWatcher: FSWatcher | null = null;
    let modeWatchTimer: ReturnType<typeof setTimeout> | null = null;
    let modeWatchRetryTimer: ReturnType<typeof setTimeout> | null = null;
    let mathPrewarmTimer: ReturnType<typeof setTimeout> | null = null;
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
    let lastTurnAnchorPage: number | null = null;
    let lastTurnChapter: string | null = null;
    const turnDeltaState: TurnDeltaState = {
        lastPageSig: null,
        lastCaptionSig: null,
        lastAdjacentSig: null,
        lastSubtreeSig: null,
        lastMemorySig: null,
        notifiedLateOutline: false,
    };

    const resetTurnDeltaState = () => {
        turnDeltaState.lastPageSig = null;
        turnDeltaState.lastCaptionSig = null;
        turnDeltaState.lastAdjacentSig = null;
        turnDeltaState.lastSubtreeSig = null;
        turnDeltaState.lastMemorySig = null;
        turnDeltaState.notifiedLateOutline = false;
    };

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
        lastTurnAnchorPage = null;
        lastTurnChapter = null;
        resetTurnDeltaState();
        for (const entry of staticPromptCache.values()) {
            entry.emittedToSession = false;
        }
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

        // Idle pre-warm MathJax bundle ONLY in interactive TUI sessions (0ms impact on headless --mode rpc).
        if (mathPrewarmTimer) {
            clearTimeout(mathPrewarmTimer);
            mathPrewarmTimer = null;
        }
        if (ctx?.hasUI) {
            mathPrewarmTimer = setTimeout(() => {
                mathPrewarmTimer = null;
                if (!isSessionShutdown) {
                    prewarmMathRenderer();
                }
            }, 1500);
            mathPrewarmTimer.unref?.();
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

    pi.on("session_compact", async () => {
        resetTurnDeltaState();
        lastContextTokensOnPaper = 0;
        lastTurnAnchorPage = null;
        lastTurnChapter = null;
        for (const entry of staticPromptCache.values()) {
            entry.emittedToSession = false;
        }
    });

    pi.on("session_shutdown", async () => {
        isSessionShutdown = true;
        if (watchTimer) clearTimeout(watchTimer);
        if (modeWatchTimer) clearTimeout(modeWatchTimer);
        if (contextWatchRetryTimer) clearTimeout(contextWatchRetryTimer);
        if (modeWatchRetryTimer) clearTimeout(modeWatchRetryTimer);
        if (mathPrewarmTimer) clearTimeout(mathPrewarmTimer);
        watchTimer = null;
        modeWatchTimer = null;
        contextWatchRetryTimer = null;
        modeWatchRetryTimer = null;
        mathPrewarmTimer = null;
        contextWatcher?.close();
        contextWatcher = null;
        agentModeWatcher?.close();
        agentModeWatcher = null;
        closeLibraryDB();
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

        const anchorPage = snapshot
            ? (hasValidImage && img ? img.page : snapshot.selection?.page ?? snapshot.currentPage)
            : null;
        const currentTopChapter =
            snapshot?.currentSectionPath && snapshot.currentSectionPath.length > 0
                ? snapshot.currentSectionPath.slice(0, Math.min(2, snapshot.currentSectionPath.length)).join(" > ")
                : null;
        const sameChapterKey = Boolean(lastTurnChapter && currentTopChapter && lastTurnChapter === currentTopChapter);
        const isSameTopic =
            lastTurnAnchorPage === null ||
            anchorPage === null ||
            sameChapterKey ||
            Math.abs(anchorPage - lastTurnAnchorPage) <= 10;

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
                isSameTopic,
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
        const { block: staticBlock, hasOutline: staticHasOutline } = buildStaticSystemPromptBlock(
            snapshot,
            cacheEntry,
            activeLanguage,
            { allowOutlineUpgrade: priorAssistantTurnsOnPaper === 0 }
        );
        const volatileBlock = buildVolatileTurnContext(
            snapshot,
            cacheEntry,
            {
                attached: imageAttached,
                blockedReason: imageAttachmentBlockedReason ?? undefined,
            },
            {
                userText,
                deltaState: turnDeltaState,
                staticHasOutline,
            }
        );
        if (anchorPage !== null) {
            lastTurnAnchorPage = anchorPage;
            lastTurnChapter = currentTopChapter;
        }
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

            const { paperRow } = resolvePaperRowCached();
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
                     WHERE paper_id = ? AND page_number BETWEEN ? AND ?
                     ORDER BY page_number ASC;`,
                    [paperRow.id, lo, hi]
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
            const { paperRow, cacheEntry } = resolvePaperRowCached(params.paperId);
            if (!paperRow) {
                return {
                    content: [{ type: "text", text: "Paper not found in local index." }],
                    details: { found: false },
                };
            }
            const allNodes = cacheEntry ? getOutlineRowsCached(paperRow.id, cacheEntry) : loadOutlineRows(paperRow.id);
            if (allNodes.length === 0) {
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

            const hasParent = typeof params.parentOrderIndex === "number";
            const hasMaxLevel = typeof params.maxLevel === "number";
            const hasQuery = Boolean(params.query && params.query.trim().length > 0);

            // On large books (>120 nodes) with no filters, return the full-book chapter map covering pp.1..N
            // with [#order_index] and child counts instead of silently truncating at node #120 (which cut off Mid/Late chapters!).
            if (!hasParent && !hasMaxLevel && !hasQuery && allNodes.length > 120) {
                const mapLines = buildFullBookOutlineMap(allNodes, {
                    maxEntries: 120,
                    pageCount: paperRow.page_count,
                    includeChildCounts: true,
                });
                return {
                    content: [
                        {
                            type: "text",
                            text: `Full-book chapter outline for "${paperRow.title}" (${paperRow.page_count}p, ${allNodes.length} total nodes — pass parentOrderIndex=<id> to expand any chapter's subsections, or query="..." to filter):\n${mapLines.join("\n")}`,
                        },
                    ],
                    details: { paperID: paperRow.id, count: allNodes.length, mode: "chapter_map" },
                };
            }

            let nodes = allNodes;
            if (hasParent) {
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
            if (hasMaxLevel) {
                nodes = nodes.filter((n) => n.level <= params.maxLevel!);
            }
            if (hasQuery) {
                const needle = params.query!.trim().toLowerCase();
                nodes = nodes.filter((n) => n.title.toLowerCase().includes(needle));
            }

            const maxItems = hasParent ? 150 : 120;
            const sliced = nodes.slice(0, maxItems);
            const baseLevel = sliced.length > 0 ? sliced.reduce((acc, n) => Math.min(acc, n.level), sliced[0].level) : 0;
            const formatted = sliced
                .map((n) => {
                    const indent = "  ".repeat(Math.min(Math.max(0, n.level - baseLevel), 4));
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

    // 3. Exact page reader (SQLite + zero-vision-waste MuPDF --extract-text fallback + multi-range batching)
    pi.registerTool({
        name: "paper_read_pages",
        label: "Read Paper Pages",
        description:
            "Read exact page-numbered text from the active paper/book or any paper in the local SQLite index. Supports a single range (`startPage`/`endPage`, up to 8 pages) OR batched multi-chapter `ranges` / explicit `pages` (up to 12 pages total, ~24K char budget). Automatically extracts unindexed pages on the fly via native MuPDF when the PDF is available locally.",
        promptSnippet: "Read exact page-numbered text (single range or batched `ranges`/`pages`, up to 12 pages; extracts unindexed pages on the fly).",
        parameters: Type.Object({
            startPage: Type.Optional(Type.Integer({ minimum: 1, description: "1-based start page number (use with optional endPage for a single contiguous range)." })),
            endPage: Type.Optional(Type.Integer({ minimum: 1, description: "1-based inclusive end page number (defaults to startPage, max 8 pages for single range)." })),
            ranges: Type.Optional(
                Type.Array(
                    Type.Object({
                        startPage: Type.Integer({ minimum: 1, description: "1-based range start page." }),
                        endPage: Type.Optional(Type.Integer({ minimum: 1, description: "1-based inclusive range end page (defaults to startPage)." })),
                    }),
                    {
                        minItems: 1,
                        maxItems: 6,
                        description: "Optional batch of page ranges to read in one call (e.g. comparing chapters; max 12 total pages, ~24K char budget).",
                    }
                )
            ),
            pages: Type.Optional(
                Type.Array(Type.Integer({ minimum: 1 }), {
                    minItems: 1,
                    maxItems: 12,
                    description: "Optional explicit list of 1-based page numbers to read in one call (max 12 pages).",
                })
            ),
            paperId: Type.Optional(Type.String({ description: "Optional paper ID or Zotero item/attachment key. Defaults to the currently open paper." })),
        }),
        async execute(_callId, params) {
            const { paperRow, cacheEntry } = resolvePaperRowCached(params.paperId);
            const activeCtx = readActiveContext();
            const hasActiveDirectPdf = Boolean(!params.paperId && activeCtx?.pdfPath && existsSync(activeCtx.pdfPath));
            if (!paperRow && !hasActiveDirectPdf) {
                return {
                    content: [{ type: "text", text: "Paper not found in local index. Open a PDF or pass a valid paperId / Zotero key from `library_search`." }],
                    details: { found: false },
                };
            }

            const isActivePaper = Boolean(
                activeCtx &&
                    (!paperRow || activeCtx.paperID === paperRow.id || activeCtx.pdfPath === paperRow.pdf_path)
            );
            const coverage = getIndexCoverage(isActivePaper ? activeCtx : null, paperRow);
            const docTitle = paperRow?.title || activeCtx?.documentTitle || "Document";
            const maxBookPage = Math.max(paperRow?.page_count ?? 0, isActivePaper ? (activeCtx?.pageCount ?? 0) : 0);

            const hasBatchRanges = Array.isArray(params.ranges) && params.ranges.length > 0;
            const hasBatchPages = Array.isArray(params.pages) && params.pages.length > 0;
            const isBatchMode = hasBatchRanges || hasBatchPages;
            const maxPagesBudget = isBatchMode ? 12 : 8;

            const requestedSet = new Set<number>();
            const outOfRangePages: number[] = [];
            const addPage = (rawPage: number) => {
                if (requestedSet.size >= maxPagesBudget) return;
                const floored = Math.floor(rawPage);
                if (!Number.isInteger(floored) || floored < 1) {
                    if (Number.isFinite(rawPage)) outOfRangePages.push(floored);
                    return;
                }
                if (maxBookPage > 0 && floored > maxBookPage) {
                    outOfRangePages.push(floored);
                    return;
                }
                requestedSet.add(floored);
            };

            if (typeof params.startPage === "number" && Number.isFinite(params.startPage)) {
                const start = Math.floor(params.startPage);
                if (start < 1 || (maxBookPage > 0 && start > maxBookPage)) {
                    outOfRangePages.push(start);
                } else {
                    const rawEnd =
                        typeof params.endPage === "number" && Number.isFinite(params.endPage)
                            ? Math.floor(params.endPage)
                            : start;
                    const capEnd =
                        maxBookPage > 0
                            ? Math.min(maxBookPage, Math.min(start + 7, Math.max(start, rawEnd)))
                            : Math.min(start + 7, Math.max(start, rawEnd));
                    for (let p = start; p <= capEnd; p++) addPage(p);
                }
            }
            if (hasBatchRanges) {
                for (const r of params.ranges!) {
                    if (requestedSet.size >= maxPagesBudget) break;
                    if (!r || typeof r.startPage !== "number" || !Number.isFinite(r.startPage)) continue;
                    const rs = Math.floor(r.startPage);
                    if (rs < 1 || (maxBookPage > 0 && rs > maxBookPage)) {
                        outOfRangePages.push(rs);
                        continue;
                    }
                    const re =
                        typeof r.endPage === "number" && Number.isFinite(r.endPage)
                            ? Math.max(rs, Math.floor(r.endPage))
                            : rs;
                    const cappedEnd = maxBookPage > 0 ? Math.min(maxBookPage, re) : re;
                    for (let p = rs; p <= cappedEnd && requestedSet.size < maxPagesBudget; p++) {
                        addPage(p);
                    }
                }
            }
            if (hasBatchPages) {
                for (const p of params.pages!) {
                    if (requestedSet.size >= maxPagesBudget) break;
                    if (typeof p === "number" && Number.isFinite(p)) addPage(p);
                }
            }

            const requestedPages = Array.from(requestedSet).sort((a, b) => a - b);
            if (requestedPages.length === 0) {
                if (outOfRangePages.length > 0 && maxBookPage > 0) {
                    const uniqueOor = Array.from(new Set(outOfRangePages)).sort((a, b) => a - b);
                    return {
                        content: [
                            {
                                type: "text",
                                text: `Requested page(s) ${uniqueOor.join(", ")} are out of range for "${docTitle}" (valid pages: 1-${maxBookPage}).`,
                            },
                        ],
                        details: {
                            paperID: paperRow?.id ?? activeCtx?.paperID,
                            found: false,
                            outOfRange: true,
                            pageCount: maxBookPage,
                            outOfRangePages: uniqueOor,
                        },
                    };
                }
                return {
                    content: [{ type: "text", text: "Provide `startPage` (with optional `endPage`), `ranges`, or `pages`." }],
                    details: { found: false },
                };
            }

            const pageTextMap = new Map<number, string>();
            if (paperRow) {
                const placeholders = requestedPages.map(() => "?").join(", ");
                const sqliteRows = querySQLite<{ page_number: number; text: string }>(
                    `SELECT page_number, text FROM paper_pages
                     WHERE paper_id = ? AND page_number IN (${placeholders})
                     ORDER BY page_number ASC;`,
                    [paperRow.id, ...requestedPages]
                );
                for (const r of sqliteRows) {
                    const pNum = Number(r.page_number);
                    if (Number.isInteger(pNum) && typeof r.text === "string") {
                        pageTextMap.set(pNum, r.text);
                    }
                }
            }

            // Transparent zero-vision-waste fallback: extract missing pages on the fly via native MuPDF `--extract-text`.
            const initialMissing = requestedPages.filter((p) => !pageTextMap.has(p));
            const extractedOnTheFly: number[] = [];
            if (initialMissing.length > 0) {
                const pdfPath = paperRow?.pdf_path || (isActivePaper ? activeCtx?.pdfPath : undefined);
                const appBin = resolveAppBinaryPath();
                if (pdfPath && existsSync(pdfPath) && appBin && existsSync(appBin)) {
                    for (const span of coalescePageRanges(initialMissing)) {
                        const extracted = extractPagesViaCLI(pdfPath, span.startPage, span.endPage, appBin);
                        for (const [pNum, txt] of extracted.entries()) {
                            if (requestedSet.has(pNum) && !pageTextMap.has(pNum)) {
                                pageTextMap.set(pNum, txt);
                                extractedOnTheFly.push(pNum);
                            }
                        }
                    }
                }
            }
            extractedOnTheFly.sort((a, b) => a - b);

            const missingPages = requestedPages.filter((p) => !pageTextMap.has(p));
            const orderedRows = requestedPages
                .filter((p) => pageTextMap.has(p))
                .map((p) => ({ page_number: p, text: pageTextMap.get(p)! }));

            if (orderedRows.length > 0) {
                const outline = paperRow
                    ? cacheEntry
                        ? getOutlineRowsCached(paperRow.id, cacheEntry)
                        : loadOutlineRows(paperRow.id)
                    : [];

                const MAX_READ_CHARS = 24000;
                const blocks: string[] = [];
                const includedPages: number[] = [];
                let totalChars = 0;
                let truncatedAtIdx = -1;

                for (let idx = 0; idx < orderedRows.length; idx++) {
                    const r = orderedRows[idx];
                    const pNum = r.page_number;
                    const sec = resolveSectionFromOutline(outline, pNum);
                    const secTag = sec ? ` | § ${sec.path.join(" > ")} (${sec.range})` : "";
                    const block = `=== ${docTitle} — Page ${pNum}${secTag} ===\n${r.text}`;
                    if (blocks.length > 0 && totalChars + block.length > MAX_READ_CHARS) {
                        truncatedAtIdx = idx;
                        break;
                    }
                    blocks.push(block);
                    includedPages.push(pNum);
                    totalChars += block.length + 2;
                }

                const remainingPages = truncatedAtIdx >= 0 ? orderedRows.slice(truncatedAtIdx).map((r) => r.page_number) : [];
                const truncatedFromPage = remainingPages.length > 0 ? remainingPages[0] : null;

                const headerNotes: string[] = [];
                if (missingPages.length > 0) {
                    headerNotes.push(
                        `[Partial Read: requested pages ${missingPages.join(", ")} are not indexed yet (${coverage.indexed}/${coverage.total} pages indexed; background indexing in progress — retry shortly or call paper_render_page(page) for a single urgent page).]`
                    );
                }
                const footerNotes: string[] = [];
                if (truncatedFromPage !== null) {
                    const remainingSpans = coalescePageRanges(remainingPages);
                    const continueHint =
                        remainingSpans.length === 1
                            ? `paper_read_pages(${remainingSpans[0].startPage}, ${remainingSpans[0].endPage})`
                            : `paper_read_pages(pages=[${remainingPages.join(",")}])`;
                    footerNotes.push(
                        `[Output capped at ~24K chars on clean page boundary; call ${continueHint} to read remaining pages.]`
                    );
                }

                const text = [...headerNotes, ...blocks, ...footerNotes].join("\n\n");
                return {
                    content: [{ type: "text", text }],
                    details: {
                        paperID: paperRow?.id ?? activeCtx?.paperID,
                        pages: includedPages,
                        ...(extractedOnTheFly.length > 0 ? { extractedOnTheFly } : {}),
                        ...(missingPages.length > 0 ? { missingPages } : {}),
                        ...(truncatedFromPage !== null ? { truncatedFromPage, remainingPages } : {}),
                    },
                };
            }

            const firstPage = requestedPages[0];
            const lastPage = requestedPages[requestedPages.length - 1];
            const spanDesc = firstPage === lastPage ? `${firstPage}` : `${firstPage}-${lastPage}`;

            if (paperRow?.source_attachment_key && paperRow.indexed_page_count === 0 && !zoteroApiCircuitOpen) {
                const ft = await fetchZoteroJSON<{ content?: string; indexedPages?: number; totalPages?: number }>(
                    `items/${paperRow.source_attachment_key}/fulltext`
                );
                if (ft?.content) {
                    const totalPages = Math.max(1, ft.totalPages || ft.indexedPages || 1);
                    const charsPerPage = Math.ceil(ft.content.length / totalPages);
                    const sliceStart = Math.max(0, (firstPage - 1) * charsPerPage);
                    const sliceEnd = Math.min(ft.content.length, lastPage * charsPerPage);
                    const excerpt = ft.content.slice(sliceStart, sliceEnd);
                    return {
                        content: [
                            {
                                type: "text",
                                text: `[Zotero fulltext fallback — approximate pages ${spanDesc} of ${totalPages} for "${docTitle}"]\n\n${excerpt}`,
                            },
                        ],
                        details: { paperID: paperRow.id, fallback: "zotero_fulltext" },
                    };
                }
            }

            if (isActivePaper || coverage.isPartial) {
                return {
                    content: [
                        {
                            type: "text",
                            text: `Pages ${spanDesc} of "${docTitle}" are not indexed yet (${coverage.indexed}/${coverage.total} pages indexed; background indexing is in progress). Wait briefly and retry \`paper_read_pages\`, or call \`paper_render_page(page)\` for a single urgent page.`,
                        },
                    ],
                    details: {
                        paperID: paperRow?.id ?? activeCtx?.paperID,
                        indexedPages: coverage.indexed,
                        totalPages: coverage.total,
                        indexingInProgress: true,
                    },
                };
            }

            return {
                content: [
                    {
                        type: "text",
                        text: `No indexed page text found for "${docTitle}" (pages ${spanDesc}). Open the PDF in paper_term to populate exact MuPDF page indexing.`,
                    },
                ],
                details: { paperID: paperRow?.id, indexedPages: paperRow?.indexed_page_count ?? 0 },
            };
        },
    });

    // 4. Section-scoped hybrid search (v2 CJK-spaced FTS5 + trigram + scored LIKE + multi-topic batching)
    pi.registerTool({
        name: "paper_search",
        label: "Search Current Paper",
        description:
            "Fast hybrid SQLite FTS5 search (English + Chinese/CJK BM25 + symbol trigram + scored substring, demoting ToC/Index/References) inside the active paper/book or a specified paperId. Supports single `query` OR batched `queries` (up to 4 queries in one call) plus optional `startPage`/`endPage` chapter scoping.",
        promptSnippet: "Search inside the active paper/book (supports single `query` or batch `queries` up to 4, CJK/English/formulas, and chapter page ranges).",
        parameters: Type.Object({
            query: Type.Optional(Type.String({ description: "Keywords, Chinese terms, theorem name, symbol, or phrase to search." })),
            queries: Type.Optional(
                Type.Array(Type.String(), {
                    minItems: 1,
                    maxItems: 4,
                    description: "Optional batch of up to 4 queries to execute in a single tool call (returns compact top hits per query, ideal for cross-chapter comparison).",
                })
            ),
            startPage: Type.Optional(Type.Integer({ minimum: 1, description: "Optional 1-based start page to scope search to a chapter/section." })),
            endPage: Type.Optional(Type.Integer({ minimum: 1, description: "Optional 1-based inclusive end page to scope search to a chapter/section." })),
            paperId: Type.Optional(Type.String({ description: "Optional paper ID or Zotero key; defaults to active paper." })),
            limit: Type.Optional(Type.Integer({ minimum: 1, maximum: 20, description: "Maximum page hits to return (default: 8 for single query, 4 per query in batch mode)." })),
        }),
        async execute(_callId, params) {
            const { paperRow, cacheEntry } = resolvePaperRowCached(params.paperId);
            if (!paperRow) {
                return {
                    content: [{ type: "text", text: "No matching paper found in local index." }],
                    details: { found: false },
                };
            }
            const activeCtx = readActiveContext();
            const isActivePaper = Boolean(
                activeCtx && (activeCtx.paperID === paperRow.id || activeCtx.pdfPath === paperRow.pdf_path)
            );
            const coverage = getIndexCoverage(isActivePaper ? activeCtx : null, paperRow);
            const partialBanner =
                coverage.total > 0 && coverage.isPartial
                    ? `[Partial Index Warning: ${coverage.indexed}/${coverage.total} pages indexed so far; background indexing is in progress, so matches on unindexed pages may not appear yet.]`
                    : null;

            const rawBatch = Array.isArray(params.queries) ? params.queries : [];
            const batchSpecs: Array<{ query: string; startPage?: number; endPage?: number; limit?: number }> = [];
            for (const entry of rawBatch) {
                if (batchSpecs.length >= 4) break;
                if (typeof entry === "string" && entry.trim().length > 0) {
                    batchSpecs.push({
                        query: entry.trim(),
                        startPage: params.startPage,
                        endPage: params.endPage,
                    });
                } else if (entry && typeof entry === "object") {
                    const obj = entry as { query?: unknown; startPage?: unknown; endPage?: unknown; limit?: unknown };
                    if (typeof obj.query === "string" && obj.query.trim().length > 0) {
                        batchSpecs.push({
                            query: obj.query.trim(),
                            startPage: typeof obj.startPage === "number" ? obj.startPage : params.startPage,
                            endPage: typeof obj.endPage === "number" ? obj.endPage : params.endPage,
                            limit: typeof obj.limit === "number" ? obj.limit : undefined,
                        });
                    }
                }
            }
            const singleQuery = typeof params.query === "string" ? params.query.trim() : "";

            if (batchSpecs.length > 0) {
                if (singleQuery && batchSpecs.length < 4 && !batchSpecs.some((b) => b.query === singleQuery)) {
                    batchSpecs.unshift({ query: singleQuery, startPage: params.startPage, endPage: params.endPage });
                }
                const outline = cacheEntry ? getOutlineRowsCached(paperRow.id, cacheEntry) : loadOutlineRows(paperRow.id);
                const defaultPerLimit = Math.min(8, Math.max(1, params.limit ?? 4));
                const sections: string[] = [];
                const perQueryHits: Array<{ query: string; hits: number; pages: number[] }> = [];
                let totalHits = 0;

                for (let idx = 0; idx < batchSpecs.length; idx++) {
                    const spec = batchSpecs[idx];
                    const qLimit = Math.min(8, Math.max(1, spec.limit ?? defaultPerLimit));
                    const hits = searchPagesInSQLite(paperRow.id, spec.query, spec.startPage, spec.endPage, qLimit);
                    totalHits += hits.length;
                    perQueryHits.push({ query: spec.query, hits: hits.length, pages: hits.map((h) => h.page_number) });
                    const scopeNote =
                        spec.startPage || spec.endPage
                            ? ` [pp.${spec.startPage ?? 1}-${spec.endPage ?? paperRow.page_count}]`
                            : "";
                    if (hits.length === 0) {
                        sections.push(`### [${idx + 1}] "${spec.query}"${scopeNote} (0 hits)`);
                    } else {
                        const lines = hits.map((h) => {
                            const sec = resolveSectionFromOutline(outline, h.page_number);
                            const secTag = sec ? ` [§ ${sec.path[sec.path.length - 1]}]` : "";
                            const compactSnippet = h.snippet.length > 180 ? `${h.snippet.slice(0, 179)}…` : h.snippet;
                            return `- p.${h.page_number}${secTag}: ${compactSnippet}`;
                        });
                        sections.push(`### [${idx + 1}] "${spec.query}"${scopeNote} (${hits.length} hits)\n${lines.join("\n")}`);
                    }
                }

                const prefix = partialBanner ? `${partialBanner}\n` : "";
                return {
                    content: [
                        {
                            type: "text",
                            text: `${prefix}Batch search in "${paperRow.title}" (${batchSpecs.length} queries, ${totalHits} hits):\n\n${sections.join("\n\n")}`,
                        },
                    ],
                    details: {
                        paperID: paperRow.id,
                        batch: true,
                        queryCount: batchSpecs.length,
                        hits: totalHits,
                        perQueryHits,
                        indexedPages: coverage.indexed,
                        totalPages: coverage.total,
                        partialIndex: coverage.isPartial,
                    },
                };
            }

            if (!singleQuery) {
                return {
                    content: [{ type: "text", text: "Provide `query` or `queries` (array of up to 4 search strings)." }],
                    details: { paperID: paperRow.id, hits: 0 },
                };
            }

            const limit = Math.min(20, Math.max(1, params.limit ?? 8));
            const hits = searchPagesInSQLite(paperRow.id, singleQuery, params.startPage, params.endPage, limit);

            if (hits.length === 0) {
                const lo = Math.max(1, params.startPage ?? 1);
                const hi = Math.max(lo, params.endPage ?? (paperRow.page_count || 1_000_000));
                const scopeDesc =
                    params.startPage || params.endPage ? ` in pp.${lo}-${params.endPage ?? paperRow.page_count}` : "";
                let scopeCoverageNote = "";
                if (coverage.isPartial && (params.startPage || params.endPage)) {
                    const scopedCount =
                        querySQLite<{ c: number }>(
                            `SELECT COUNT(*) AS c FROM paper_pages WHERE paper_id = ? AND page_number BETWEEN ? AND ?;`,
                            [paperRow.id, lo, hi]
                        )[0]?.c ?? 0;
                    scopeCoverageNote = ` (${scopedCount} indexed pages in pp.${lo}-${params.endPage ?? paperRow.page_count})`;
                }
                const lines = [
                    ...(partialBanner ? [partialBanner] : []),
                    `No hits for "${singleQuery}"${scopeDesc} inside "${paperRow.title}" (${coverage.indexed}/${coverage.total || paperRow.page_count} indexed pages${scopeCoverageNote}).`,
                ];
                return {
                    content: [{ type: "text", text: lines.join("\n") }],
                    details: { paperID: paperRow.id, hits: 0, indexedPages: coverage.indexed, totalPages: coverage.total },
                };
            }

            const outline = cacheEntry ? getOutlineRowsCached(paperRow.id, cacheEntry) : loadOutlineRows(paperRow.id);
            const formatted = hits
                .map((h) => {
                    const sec = resolveSectionFromOutline(outline, h.page_number);
                    const secTag = sec ? ` [§ ${sec.path[sec.path.length - 1]}]` : "";
                    return `- p.${h.page_number}${secTag}: ${h.snippet}`;
                })
                .join("\n");
            const prefix = partialBanner ? `${partialBanner}\n` : "";
            return {
                content: [{ type: "text", text: `${prefix}Matches in "${paperRow.title}":\n${formatted}` }],
                details: {
                    paperID: paperRow.id,
                    hits: hits.length,
                    indexedPages: coverage.indexed,
                    totalPages: coverage.total,
                    partialIndex: coverage.isPartial,
                },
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
            const { paperRow } = resolvePaperRowCached(params.paperId);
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
                    `SELECT text FROM paper_pages WHERE paper_id = ? AND page_number = ? LIMIT 1;`,
                    [paperRow.id, params.page]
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
            query: Type.Optional(
                Type.String({ description: "Optional case-insensitive substring filter on memory key or content." })
            ),
            paperId: Type.Optional(Type.String({ description: "Optional paper ID or Zotero key; defaults to active paper." })),
        }),
        async execute(_callId, params) {
            const { paperRow, cacheEntry } = resolvePaperRowCached(params.paperId);
            if (!paperRow) {
                return { content: [{ type: "text", text: "No matching paper found in local index." }], details: { count: 0 } };
            }
            let rows = cacheEntry ? getMemoryRowsCached(paperRow.id, cacheEntry) : loadMemoryRows(paperRow.id, undefined, 200);
            if (params.kind) {
                rows = rows.filter((r) => r.kind === params.kind);
            }
            if (params.query && params.query.trim().length > 0) {
                const needle = params.query.trim().toLowerCase();
                rows = rows.filter(
                    (r) => r.entry_key.toLowerCase().includes(needle) || r.content.toLowerCase().includes(needle)
                );
            }
            const shown = rows.slice(0, 60);
            if (shown.length === 0) {
                const filterNote = params.query ? ` matching "${params.query}"` : "";
                return {
                    content: [{ type: "text", text: `No reading memory saved${filterNote} for "${paperRow.title}".` }],
                    details: { paperID: paperRow.id, count: 0 },
                };
            }
            const text = shown
                .map((r) => `- [${r.kind}] **${r.entry_key}**${r.page_number ? ` (p.${r.page_number})` : ""}: ${r.content}`)
                .join("\n");
            const moreNote = rows.length > shown.length ? `\n… (${rows.length - shown.length} more; pass kind or query to narrow.)` : "";
            return {
                content: [{ type: "text", text: `Saved reading memory for "${paperRow.title}" (${shown.length}/${rows.length}):\n${text}${moreNote}` }],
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
            const { paperRow } = resolvePaperRowCached(params.paperId);
            if (!paperRow) {
                return { content: [{ type: "text", text: "No matching paper found to attach reading memory." }], details: { saved: false } };
            }
            const normalizedKey = params.key.trim().replace(/\s+/g, " ");
            const cleanContent = params.content.trim();
            if (!normalizedKey || !cleanContent) {
                return { content: [{ type: "text", text: "Both `key` and `content` must be non-empty." }], details: { saved: false } };
            }
            // Deduplicate case-insensitively against an existing key in the same (paper_id, kind).
            const existingKey = querySQLite<{ entry_key: string }>(
                `SELECT entry_key FROM paper_memory
                 WHERE paper_id = ? AND kind = ? AND LOWER(entry_key) = LOWER(?)
                 LIMIT 1;`,
                [paperRow.id, params.kind, normalizedKey]
            )[0]?.entry_key;
            const cleanKey = existingKey ?? normalizedKey;
            const nowSec = Date.now() / 1000;
            const pageParam: number | null = typeof params.page === "number" ? Math.max(1, params.page) : null;
            const ok = execSQLiteWrite(
                `INSERT INTO paper_memory (paper_id, kind, entry_key, content, page_number, updated_at)
                 VALUES (?, ?, ?, ?, ?, ?)
                 ON CONFLICT(paper_id, kind, entry_key) DO UPDATE SET
                   content = excluded.content,
                   page_number = excluded.page_number,
                   updated_at = excluded.updated_at;`,
                [paperRow.id, params.kind, cleanKey, cleanContent, pageParam, nowSec]
            );
            if (!ok) {
                return { content: [{ type: "text", text: "Failed to persist reading memory to SQLite." }], details: { saved: false } };
            }
            invalidatePaperCache(paperRow.id);
            turnDeltaState.lastMemorySig = null;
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
            const schemaVersion = getLibrarySchemaVersion();
            const wsTokens = raw.split(/\s+/).filter(Boolean);
            const highlightTerms = Array.from(new Set([...wsTokens, ...splitMixedScriptTokens(raw)]));
            const isSymbol = hasSymbolOrHyphenQuery(raw);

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
            if (fts && !containsCJK(raw) && !isSymbol) {
                rows = querySQLite<SearchRow>(
                    `SELECT p.id, p.source_item_key, p.title, p.authors_text, p.year, p.venue, p.indexed_page_count, p.page_count,
                            snippet(papers_fts, -1, '[', ']', '…', 20) AS snippet
                     FROM papers_fts
                     JOIN papers p ON p.id = papers_fts.paper_id
                     WHERE papers_fts MATCH ?
                     ORDER BY bm25(papers_fts, 0.0, 5.0, 2.0, 1.5, 2.5, 2.0) ASC
                     LIMIT ?;`,
                    [fts, limit]
                );
            }

            // Full-text page search across all indexed books/papers (Schema v2 CJK-spaced FTS5 + legacy fallback)
            if (rows.length < limit && raw.length > 0) {
                const seen = new Set(rows.map((r) => r.id));
                if (schemaVersion >= 2 && !isSymbol) {
                    const v2Match = buildV2CJKFTSQuery(wsTokens, "AND");
                    if (v2Match) {
                        const pageRows = querySQLite<SearchRow & { page_number: number; text: string }>(
                            `SELECT p.id, p.source_item_key, p.title, p.authors_text, p.year, p.venue, p.indexed_page_count, p.page_count,
                                    pp.page_number, pp.text, '' AS snippet
                             FROM paper_pages_fts
                             CROSS JOIN paper_pages pp ON pp.rowid = paper_pages_fts.rowid
                             JOIN papers p ON p.id = pp.paper_id
                             WHERE paper_pages_fts MATCH ?
                             ORDER BY bm25(paper_pages_fts) ASC
                             LIMIT ?;`,
                            [v2Match, limit * 2]
                        );
                        for (const pr of pageRows) {
                            if (!seen.has(pr.id)) {
                                seen.add(pr.id);
                                rows.push({
                                    ...pr,
                                    snippet: `(p.${pr.page_number}) ${extractRichSnippet(pr.text ?? "", highlightTerms, 180)}`,
                                });
                                if (rows.length >= limit) break;
                            }
                        }
                    }
                } else if (schemaVersion < 2 && fts && !containsCJK(raw) && !isSymbol) {
                    const pageRows = querySQLite<SearchRow & { page_number: number }>(
                        `SELECT p.id, p.source_item_key, p.title, p.authors_text, p.year, p.venue, p.indexed_page_count, p.page_count,
                                CAST(paper_pages_fts.page_number AS INTEGER) AS page_number,
                                snippet(paper_pages_fts, 2, '[', ']', '…', 20) AS snippet
                         FROM paper_pages_fts
                         JOIN papers p ON p.id = paper_pages_fts.paper_id
                         WHERE paper_pages_fts MATCH ?
                         ORDER BY bm25(paper_pages_fts) ASC
                         LIMIT ?;`,
                        [fts, limit * 2]
                    );
                    for (const pr of pageRows) {
                        if (!seen.has(pr.id)) {
                            seen.add(pr.id);
                            rows.push({ ...pr, snippet: `(p.${pr.page_number}) ${pr.snippet}` });
                            if (rows.length >= limit) break;
                        }
                    }
                }

                // Multi-token trigram search across indexed pages (supports multi-word CJK & symbols like "操作系统 死锁", "CD-1")
                if (rows.length < limit) {
                    const triTokens = wsTokens.filter((t) => t.length >= 3);
                    const shortTokens = wsTokens.filter((t) => t.length < 3);
                    if (triTokens.length > 0) {
                        const triMatch = triTokens.map((t) => `"${t.replace(/"/g, '""')}"`).join(" AND ");
                        const paramsSql: SqliteParam[] = [triMatch];
                        let shortSql = "";
                        const textCol = schemaVersion >= 2 ? "pp.text" : "paper_pages_trigram.text";
                        for (const st of shortTokens) {
                            shortSql += ` AND LOWER(${textCol}) LIKE ? ESCAPE '\\'`;
                            paramsSql.push(`%${escapeLikePattern(st.toLowerCase())}%`);
                        }
                        paramsSql.push(limit * 2);
                        const triSql =
                            schemaVersion >= 2
                                ? `SELECT p.id, p.source_item_key, p.title, p.authors_text, p.year, p.venue, p.indexed_page_count, p.page_count,
                                          pp.page_number, pp.text, '' AS snippet
                                   FROM paper_pages_trigram
                                   CROSS JOIN paper_pages pp ON pp.rowid = paper_pages_trigram.rowid
                                   JOIN papers p ON p.id = pp.paper_id
                                   WHERE paper_pages_trigram MATCH ?${shortSql}
                                   ORDER BY bm25(paper_pages_trigram) ASC
                                   LIMIT ?;`
                                : `SELECT p.id, p.source_item_key, p.title, p.authors_text, p.year, p.venue, p.indexed_page_count, p.page_count,
                                          CAST(paper_pages_trigram.page_number AS INTEGER) AS page_number,
                                          paper_pages_trigram.text AS text, '' AS snippet
                                   FROM paper_pages_trigram
                                   JOIN papers p ON p.id = paper_pages_trigram.paper_id
                                   WHERE paper_pages_trigram MATCH ?${shortSql}
                                   ORDER BY bm25(paper_pages_trigram) ASC
                                   LIMIT ?;`;
                        const triRows = querySQLite<SearchRow & { page_number: number; text: string }>(triSql, paramsSql);
                        for (const tr of triRows) {
                            if (!seen.has(tr.id)) {
                                seen.add(tr.id);
                                rows.push({
                                    ...tr,
                                    snippet: `(p.${tr.page_number}) ${extractRichSnippet(tr.text ?? "", highlightTerms, 180)}`,
                                });
                                if (rows.length >= limit) break;
                            }
                        }
                    }
                }
            }

            if (rows.length === 0 && raw.length > 0) {
                const likePat = `%${escapeLikePattern(raw.toLowerCase())}%`;
                rows = querySQLite<SearchRow>(
                    `SELECT id, source_item_key, title, authors_text, year, venue, indexed_page_count, page_count, COALESCE(venue, year, '') AS snippet
                     FROM papers
                     WHERE LOWER(title) LIKE ? ESCAPE '\\' OR LOWER(authors_text) LIKE ? ESCAPE '\\' OR LOWER(tags_text) LIKE ? ESCAPE '\\' OR LOWER(abstract_text) LIKE ? ESCAPE '\\' OR LOWER(notes) LIKE ? ESCAPE '\\'
                     ORDER BY updated_at DESC
                     LIMIT ?;`,
                    [likePat, likePat, likePat, likePat, likePat, limit]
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
