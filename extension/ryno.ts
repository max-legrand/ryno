/**
 * ryno — editor-side review of agent edits (pi / prime-agent extension; the core of the Claude Code /
 * Codex hook daemon in ./hooks)
 *
 * Intercepts `edit` and `write` tool calls, sends the proposed change to a
 * connected editor (nvim / vis) over a unix socket, and waits for the user to
 * accept, reject, or partially accept (per hunk) before the tool runs.
 *
 * Install (symlink or copy):
 *   pi:           ~/.pi/agent/extensions/ryno.ts
 *   prime-agent:  ~/.prime/agent/extensions/ryno.ts
 *
 * Env:
 *   RYNO_MODE=edit|review|pair  edit with approval, research/review only, or pair: edits land straight in
 *                               the user's Neovim buffers as undoable changes (default: edit)
 *   RYNO_NO_EDITOR=allow|block   what to do when no editor is connected (default: allow)
 *   RYNO_DIR=<dir>               discovery dir (default: /tmp/ryno-<uid>)
 *   RYNO_TIMEOUT_MS=<ms>         give up on a review after this long and reject (default: none)
 *
 * Wire protocol (NDJSON, one JSON object per line) — see README.md.
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { spawn, spawnSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import * as fs from "node:fs";
import * as net from "node:net";
import * as os from "node:os";
import * as path from "node:path";

const PROTOCOL = 1;

/**
 * Alert the user that a review is waiting. On macOS, play a sound (Rex records a terminal bell but
 * doesn't make it audible): RYNO_SOUND=<path>, else Rex's own attention sound if it was recorded with
 * rex/record-rex-sounds.sh, else the system alert sound. RYNO_SOUND=off disables it. Elsewhere, ring
 * the terminal bell. Returns true when it handled the alert without the bell.
 */
const REX_ATTENTION_SOUND = path.join(os.homedir(), ".config", "ryno", "sounds", "attention.caf");
function playReviewSound(): boolean {
    const sound = process.env.RYNO_SOUND;
    if (sound === "off") return true;
    if (process.platform !== "darwin") return false;
    try {
        const file = sound || (fs.existsSync(REX_ATTENTION_SOUND) ? REX_ATTENTION_SOUND : "");
        const [cmd, args] = file ? ["afplay", [file]] : ["osascript", ["-e", "beep"]];
        const child = spawn(cmd, args, { detached: true, stdio: "ignore" });
        child.on("error", () => { });
        child.unref();
        return true;
    } catch {
        return false;
    }
}

/** In Rex, ring only when this terminal's pane belongs to the session's active tab. */
function shouldRingForActiveRexTab(): boolean {
    const sessionId = process.env.REX_SESSION;
    const blockId = process.env.REX_BLOCK;
    if (!sessionId || !blockId) return true; // Outside Rex, retain the normal terminal bell.
    try {
        const r = spawnSync("rex", ["session", "inspect", sessionId, "--json"], { encoding: "utf8", timeout: 1000, maxBuffer: 1 << 20 });
        if (r.status !== 0 || !r.stdout) return false;
        const view = JSON.parse(r.stdout);
        const active = (view.windows ?? []).find((window: any) => window.window_id === view.active_window_id);
        return !!active?.layers?.some((layer: any) => layer.blocks?.some((block: any) => block.block_id === blockId));
    } catch {
        return false;
    }
}

// ───────────────────────────── pure helpers ─────────────────────────────

const lf = (s: string) => s.replace(/\r\n/g, "\n");

/** Same normalisation the edit tools use for their fuzzy fallback. */
export function normalizeForFuzzyMatch(text: string): string {
    return text
        .normalize("NFKC")
        .split("\n")
        .map((l) => l.replace(/[\s\uFEFF\u2028\u2029]+$/u, ""))
        .join("\n")
        .replace(/[\u2018\u2019\u201A\u201B]/g, "'")
        .replace(/[\u201C\u201D\u201E\u201F]/g, '"')
        .replace(/[\u2010\u2011\u2012\u2013\u2014\u2015\u2212]/g, "-")
        .replace(/[\u00A0\u2002-\u200A\u202F\u205F\u3000]/g, " ");
}

function countOccurrences(hay: string, needle: string): number {
    if (!needle) return 0;
    let n = 0;
    for (let i = hay.indexOf(needle); i >= 0; i = hay.indexOf(needle, i + needle.length)) n++;
    return n;
}

/**
 * Reproduce what the built-in edit tool will write (mirrors its semantics: every oldText is
 * matched against the ORIGINAL, must be unique and non-overlapping; if any edit needs the fuzzy
 * fallback the whole file is matched in fuzzy-normalised space).
 * Returns null when the tool itself would reject the edit — we then stay out of the way.
 */
export function applyEdits(original: string, edits: Array<{ oldText: string; newText: string }>): string | null {
    if (!Array.isArray(edits) || edits.length === 0) return null;
    const es: Array<{ old: string; text: string }> = [];
    for (const ed of edits) {
        if (typeof ed?.oldText !== "string" || typeof ed?.newText !== "string") return null;
        const old = lf(ed.oldText);
        if (old === "") return null;
        es.push({ old, text: lf(ed.newText) });
    }

    const needsFuzzy = es.some((e) => original.indexOf(e.old) < 0 && normalizeForFuzzyMatch(original).includes(normalizeForFuzzyMatch(e.old)));
    const base = needsFuzzy ? normalizeForFuzzyMatch(original) : original;
    const fbase = needsFuzzy ? base : normalizeForFuzzyMatch(base);

    const spans: Array<{ s: number; e: number; text: string }> = [];
    for (const e of es) {
        let s = base.indexOf(e.old);
        let len = e.old.length;
        if (s < 0) {
            const fo = normalizeForFuzzyMatch(e.old);
            s = fbase.indexOf(fo);
            len = fo.length;
            if (s < 0 || base !== fbase) return null;
        }
        if (countOccurrences(fbase, normalizeForFuzzyMatch(e.old)) > 1) return null;
        spans.push({ s, e: s + len, text: e.text });
    }
    spans.sort((a, b) => a.s - b.s);
    let out = "";
    let pos = 0;
    for (const sp of spans) {
        if (sp.s < pos) return null; // overlap
        out += base.slice(pos, sp.s) + sp.text;
        pos = sp.e;
    }
    out += base.slice(pos);
    return out === base ? null : out;
}

/** Accept the shapes the tools accept: `edits` as a JSON string, and legacy top-level oldText/newText. */
export function normalizeEdits(input: any): Array<{ oldText: string; newText: string }> {
    let edits: any = input?.edits;
    if (typeof edits === "string") {
        try { edits = JSON.parse(edits); } catch { edits = undefined; }
    }
    const out = Array.isArray(edits) ? [...edits] : [];
    if (typeof input?.oldText === "string" && typeof input?.newText === "string") {
        out.push({ oldText: input.oldText, newText: input.newText });
    }
    return out;
}

interface DiskFile {
    text: string; // LF-normalised, BOM stripped
    bom: boolean;
    crlf: boolean;
}

export function readDisk(abs: string): DiskFile | null {
    try {
        let raw = fs.readFileSync(abs, "utf8");
        const bom = raw.charCodeAt(0) === 0xfeff;
        if (bom) raw = raw.slice(1);
        return { text: lf(raw), bom, crlf: raw.includes("\r\n") };
    } catch {
        return null;
    }
}

export function encode(text: string, like: { bom: boolean; crlf: boolean }): string {
    return (like.bom ? "\ufeff" : "") + (like.crlf ? text.replace(/\n/g, "\r\n") : text);
}

export function resolvePath(cwd: string, p: string): string {
    if (p.startsWith("@")) p = p.slice(1);
    if (p === "~" || p.startsWith("~/")) p = path.join(os.homedir(), p.slice(1));
    return path.resolve(cwd, p);
}

export function runtimeDir(): string {
    return process.env.RYNO_DIR || path.join("/tmp", `ryno-${process.getuid?.() ?? "u"}`);
}

// ─────────────────── working-tree snapshots (changes made by bash / python) ───────────────────
//
// Commands like `python3 - <<EOF … open(p,'w')` or `sed -i` change files in ways no structured tool
// call describes. For those we snapshot the git-visible working tree before the command, diff after,
// and review what actually changed (applying first, rolling back on rejection).

const MAX_FILE_BYTES = 1 << 20;
const MAX_DIRTY_SNAPSHOT = 2000;
export const MAX_REVIEW_FILES = 20;

export interface Snapshot {
    root: string;
    /** raw content (string), missing (null) or unreviewable (undefined) for files that were dirty at snapshot time */
    before: Map<string, string | null | undefined>;
    dirtyAll: Set<string>;
}

export interface Change {
    abs: string;
    rel: string;
    original: string | null; // raw
    proposed: string | null; // raw; null = deleted
}

/** realpath that tolerates missing files (macOS: /tmp is a symlink to /private/tmp) */
function rp(p: string): string {
    try { return fs.realpathSync(p); } catch { return p; }
}

function git(root: string, args: string[]): string | null {
    const r = spawnSync("git", args, { cwd: root, encoding: "utf8", maxBuffer: 256 << 20, timeout: 10000 });
    return r.status === 0 ? r.stdout : null;
}

function readRaw(abs: string): string | null | undefined {
    try {
        const st = fs.statSync(abs);
        if (!st.isFile() || st.size > MAX_FILE_BYTES) return undefined;
        const raw = fs.readFileSync(abs, "utf8");
        return raw.includes("\0") ? undefined : raw;
    } catch (e: any) {
        return e?.code === "ENOENT" || e?.code === "ENOTDIR" ? null : undefined;
    }
}

function indexRaw(root: string, rel: string): string | null | undefined {
    const r = spawnSync("git", ["show", ":" + rel], { cwd: root, encoding: "utf8", maxBuffer: 64 << 20, timeout: 5000 });
    if (r.status !== 0) return null; // not in the index: an untracked file
    return r.stdout.includes("\0") || r.stdout.length > MAX_FILE_BYTES ? undefined : r.stdout;
}

function dirtyList(root: string): string[] | null {
    const out = git(root, ["ls-files", "-z", "-m", "-o", "--exclude-standard"]);
    return out === null ? null : [...new Set(out.split("\0").filter(Boolean))];
}

export function takeSnapshot(cwd: string): Snapshot | null {
    const root = git(cwd, ["rev-parse", "--show-toplevel"])?.trim();
    if (!root) return null;
    const list = dirtyList(root);
    if (!list) return null;
    const before = new Map<string, string | null | undefined>();
    for (const rel of list.slice(0, MAX_DIRTY_SNAPSHOT)) before.set(rel, readRaw(path.join(root, rel)));
    return { root, before, dirtyAll: new Set(list) };
}

/** Files whose content differs from the snapshot. `approved` = abs path -> LF content already reviewed. */
export function changesSince(snap: Snapshot, approved?: Map<string, string>): { changes: Change[]; skipped: number } {
    const now = dirtyList(snap.root) ?? [];
    const approvedReal = new Map([...(approved ?? [])].map(([k, v]) => [rp(k), v]));
    const changes: Change[] = [];
    let skipped = 0;
    for (const rel of new Set([...snap.dirtyAll, ...now])) {
        const abs = path.join(snap.root, rel);
        const nw = readRaw(abs);
        let old: string | null | undefined;
        if (snap.before.has(rel)) old = snap.before.get(rel);
        else if (snap.dirtyAll.has(rel)) old = undefined; // was dirty but beyond the snapshot cap
        else old = indexRaw(snap.root, rel);
        if (nw === undefined || old === undefined) { if (nw !== old) skipped++; continue; }
        if (nw === old) continue;
        if (nw !== null && approvedReal.get(rp(abs)) === lf(nw.replace(/^\ufeff/, ""))) continue; // reviewed already
        changes.push({ abs, rel, original: old, proposed: nw });
    }
    return { changes, skipped };
}

// ───────────────────────────── bash policy ─────────────────────────────
//
//   review  bash may change files; each change is applied, then reviewed in the editor (reject = roll back)
//   block   bash may NOT change project files: writes are denied up front where possible (macOS
//           sandbox-exec), anything that still changed is reverted, and the agent is told to use the
//           edit/write tools — which are reviewed *before* they apply
//   off     ryno ignores bash
//
// Source: RYNO_BASH env, else ~/.config/ryno/settings.json {"bash": "..."}, else "review".

export type BashMode = "review" | "block" | "off";
const BASH_MODES: BashMode[] = ["review", "block", "off"];

export function settingsPath(): string {
    return process.env.RYNO_SETTINGS ?? path.join(os.homedir(), ".config", "ryno", "settings.json");
}

export function loadBashMode(): BashMode {
    const env = process.env.RYNO_BASH as BashMode | undefined;
    if (env && BASH_MODES.includes(env)) return env;
    try {
        const s = JSON.parse(fs.readFileSync(settingsPath(), "utf8"));
        if (BASH_MODES.includes(s?.bash)) return s.bash;
    } catch { }
    return "review";
}

export type RynoMode = "edit" | "review" | "pair";
const RYNO_MODES: RynoMode[] = ["edit", "review", "pair"];

export function loadRynoMode(): RynoMode {
    const env = process.env.RYNO_MODE as RynoMode | undefined;
    if (env && RYNO_MODES.includes(env)) return env;
    try {
        const s = JSON.parse(fs.readFileSync(settingsPath(), "utf8"));
        if (RYNO_MODES.includes(s?.mode)) return s.mode;
    } catch { }
    return "edit";
}

/** Persist only the mode, keeping unrelated settings and refusing to overwrite invalid JSON. */
export function saveRynoMode(mode: RynoMode): void {
    const file = settingsPath();
    let settings: Record<string, unknown> = {};
    try {
        settings = JSON.parse(fs.readFileSync(file, "utf8"));
        if (!settings || typeof settings !== "object" || Array.isArray(settings)) {
            throw new Error("settings must be a JSON object");
        }
    } catch (err: any) {
        if (err?.code !== "ENOENT") throw err;
    }
    fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
    const temp = `${file}.${randomUUID()}.tmp`;
    try {
        fs.writeFileSync(temp, JSON.stringify({ ...settings, mode }, null, 2) + "\n", { mode: 0o600, flag: "wx" });
        fs.renameSync(temp, file);
    } finally {
        try { fs.unlinkSync(temp); } catch { }
    }
}

export const REVIEW_PROMPT =
    "Ryno review mode (enforced): you are a researcher and code reviewer, NOT an editor. " +
    "The user wants to practice implementing changes themselves. Never create, modify, delete, or apply files, " +
    "propose patches/diffs or complete replacement implementations, delegate implementation, or bypass the tool gate. " +
    "Research the code, then explain: Where (file paths, symbols and relevant lines), Why (cause or design tradeoffs), " +
    "What to change (small conceptual steps, not copy-paste solutions), and How to verify (tests and edge cases). " +
    "Give focused hints first, with more explanation when requested. Leave implementation to the user and wait. " +
    "When the user asks for review after saving their changes, re-read the current files from disk rather than relying on earlier reads. " +
    "Compare with the intended behavior and previous guidance, report actionable findings with paths/lines, explain what is correct, " +
    "and suggest the next step without fixing anything. Distinguish verified behavior from unrun tests. " +
    "Only read/search/list tools and, where supported, a strictly read-only shell are available; " +
    "ask the user to run tests that need writable caches or outputs. " +
    "Annotation delivery is required, not an optional extra: when ryno_findings is available, you MUST call it before your " +
    "final chat answer whenever you give file-specific implementation guidance, explain a bug in the user's code, or review changes. " +
    "This includes ordinary questions such as 'how do I deep-copy this map?' or requests for hints, even if the user never says " +
    "'review' or 'annotate'. Do not wait for a separate request to add Ryno annotations. Read the relevant current source and anchor " +
    "your guidance to its actual lines, so the user sees read-only comment blocks beside the code in Neovim. Include the reasoning, " +
    "conceptual next steps, and verification in each block, not just a title. Publish one complete batch for the answer; it replaces " +
    "previous findings. Then give only a short chat summary, rather than duplicating the full guidance in chat. " +
    "Purely general questions with no relevant project source, clarification questions, and brief acknowledgements need no annotations. " +
    "These are comments, never proposed edits or approval diffs. If the tool is unavailable, or it reports no connected editor, " +
    "give feedback in chat instead. Do not assume the editor is disconnected without trying the available tool.";

export const PAIR_PROMPT =
    "Ryno pair mode: you are pairing live with the user, who is in Neovim. Your edit and write calls are applied directly " +
    "into the user's Neovim buffers, one undoable change per call (the user undoes with `u`, or a whole turn with :RynoUndoTurn), " +
    "and saved to disk unless the buffer holds the user's own unsaved work. The edit/write tool then reports as blocked with a " +
    "'[ryno pair] ... APPLIED' message: that means success, so do not retry it. A 'NOT applied' message means nothing changed. " +
    "read returns the user's unsaved buffer text when it differs from disk; treat that text as authoritative. " +
    "When the user says 'this', 'here', 'the selection' or 'this function', call ryno_editor_state to see their current file, " +
    "cursor and visual selection instead of guessing. If an edit was left unsaved, say so: shell commands (tests, builds) see " +
    "the disk version. Keep each edit small and focused so it is easy to follow and undo. ryno_findings is available for " +
    "source-anchored explanations or walkthroughs that should not change code.";

export const REVIEW_REQUEST =
    "I have made and saved my changes. Stay in ryno review mode: re-read the relevant files from disk and review my implementation " +
    "against our previous discussion. Identify correctness issues, regressions, and missing tests with file/line references. " +
    "Explain your reasoning and give hints for anything left to change, but do not edit files or provide a replacement patch. " +
    "If the scope is unclear, ask which files to review. Unsaved editor buffers are not available.";

export const REVIEW_BLOCK_REASON =
    "ryno: review mode is research/review only. This call was NOT run. Explain where, why, and what the user should change, " +
    "then wait for them to implement it. Do not retry via another tool or delegate edits.";

// Deliberately closed: unknown/custom tools can write or delegate, even if their name sounds read-only.
// Include the read-only fast-file search tools explicitly, rather than matching names by prefix.
const REVIEW_READ_TOOLS = new Set(["read", "grep", "find", "ls", "fffind", "ffgrep"]);

export const BLOCK_PROMPT =
    "File-change policy (enforced): do NOT create, modify or delete project files from bash or python " +
    "(no heredoc rewrites, `sed -i`, `open(…, 'w')`, `>` redirects, `mv`/`rm` of project files, formatters that rewrite files). " +
    "Shell commands run with project files read-only and any file changes they make are reverted. " +
    "Make every file change with the edit tool (or write for new files): the user reviews those in their editor before they apply.";

const SANDBOX_EXEC = "/usr/bin/sandbox-exec";
const MAX_SANDBOX_FILES = 4000; // the profile compiler gives up somewhere between 5k and 10k rules
const MAX_SANDBOX_PROFILE_BYTES = 60000; // sandbox-exec rejects profiles over 64 KiB ("data object length ... exceeds maximum (65535)")
let sandboxWorks: boolean | undefined;

function canSandbox(): boolean {
    if (process.env.RYNO_SANDBOX === "off") return false;
    if (sandboxWorks === undefined) {
        sandboxWorks =
            process.platform === "darwin" &&
            fs.existsSync(SANDBOX_EXEC) &&
            spawnSync(SANDBOX_EXEC, ["-p", "(version 1)(allow default)", "/usr/bin/true"], { timeout: 5000 }).status === 0; // fails when already sandboxed
    }
    return sandboxWorks;
}

const shq = (s: string) => "'" + s.replace(/'/g, "'\\''") + "'";
const sbq = (s: string) => '"' + s.replace(/\\/g, "\\\\").replace(/"/g, '\\"') + '"';

/** No git dependency, ignored-file exceptions, snapshots, or rollback of the user's own saves. */
export function reviewShellCommand(command: string): string | null {
    if (!canSandbox()) return null;
    const profile = "(version 1)(allow default)(deny file-write*)(deny network*)";
    return `${SANDBOX_EXEC} -p ${shq(profile)} /bin/bash --noprofile --norc -c ${shq(command)}`;
}

/**
 * Wrap a bash command so it cannot write any file git knows about (tracked + untracked, not ignored).
 * Ignored paths (build caches, outputs) stay writable, so builds and tests still work.
 */
export function sandboxCommand(command: string, root: string, profilePath: string): string | null {
    if (!canSandbox()) return null;
    const out = git(root, ["ls-files", "-z", "-c", "-o", "--exclude-standard"]);
    if (out === null) return null;
    const files = [...new Set(out.split("\0").filter(Boolean))];
    if (files.length === 0 || files.length > MAX_SANDBOX_FILES) return null;
    const real = rp(root);
    // Sandboxed processes may not exec setuid programs at all; let the read-only ones run unsandboxed.
    const setuidOk = ["/bin/ps", "/usr/bin/top"].filter((f) => fs.existsSync(f)).map((f) => `(literal ${sbq(f)})`).join(" ");
    const profile = `(version 1)\n(allow default)\n(allow process-exec (with no-sandbox) ${setuidOk})\n(deny file-write*\n${files.map((f) => `  (literal ${sbq(path.join(real, f))})`).join("\n")})\n`;
    // Too big for sandbox-exec: run unsandboxed and rely on revert-after instead of failing every command.
    if (Buffer.byteLength(profile) > MAX_SANDBOX_PROFILE_BYTES) return null;
    fs.writeFileSync(profilePath, profile, { mode: 0o600 });
    return `${SANDBOX_EXEC} -f ${shq(profilePath)} bash -c ${shq(command)}`;
}

/** Undo changes: restore previous content, delete files that did not exist before. */
export function revertChanges(changes: Change[]): { reverted: string[]; failed: string[] } {
    const reverted: string[] = [], failed: string[] = [];
    for (const c of changes) {
        try {
            if (c.original === null) fs.unlinkSync(c.abs);
            else fs.writeFileSync(c.abs, c.original);
            reverted.push(c.original === null ? `${c.rel} (new file, deleted)` : c.rel);
        } catch (err: any) {
            failed.push(`${c.rel} (${err?.message ?? err})`);
        }
    }
    return { reverted, failed };
}

export function blockNote(reverted: string[], failed: string[], skipped: number, sawEperm: boolean): string | null {
    const parts: string[] = [];
    if (sawEperm) parts.push("The \"Operation not permitted\" errors above are expected: project files are read-only for shell commands in this session.");
    if (reverted.length) parts.push(`File changes made by the command were REVERTED: ${reverted.join(", ")}.`);
    if (failed.length) parts.push(`Could not revert: ${failed.join(", ")}.`);
    if (skipped) parts.push(`${skipped} changed file(s) could not be checked (binary or larger than 1 MB).`);
    if (!parts.length) return null;
    return `[ryno] ${parts.join(" ")} Make file changes with the edit/write tools instead; the user reviews them in their editor before they apply.`;
}

// ───────────────────────────── extension ─────────────────────────────

type Decision = {
    type: "decision";
    id: string;
    action: "accept" | "reject" | "partial";
    content?: string;
    reason?: string;
    accepted?: number;
    total?: number;
    rejected?: Array<{ line: number; old: string; new: string; comment?: string; notes?: LineNote[] }>;
};

/** A user comment on specific lines of a rejected hunk: `side` "old" = original file lines, "new" = proposed lines. */
type LineNote = { side: "old" | "new"; line: number; endLine?: number; code?: string; comment: string };

type SystemReject = { action: "reject"; reason: string; system: true }; // timeout, abort, disconnect — not a user choice

/** What an editor tells us about itself, so reviews go to the right one of several. */
interface EditorState {
    files: Set<string>; // real paths of its loaded buffers
    modified?: Set<string>; // real paths of loaded buffers with unsaved changes
    cwd?: string;
    linked?: boolean; // the user explicitly linked this editor to this session (:RynoLink)
    lastActive: number; // when we last heard the user doing something in it (our clock)
    focused?: boolean; // its terminal pane has focus (from terminal focus reports); undefined = unknown
}

interface Pending {
    targets?: Set<net.Socket>; // editors this review was sent to (undefined = all)
    msg: Record<string, unknown>;
    resolve: (d: Decision | SystemReject) => void;
    timer?: ReturnType<typeof setTimeout>;
}

// ───────────────────────────── chat mirror (:RynoChat) ─────────────────────────────

/** One entry of the conversation as Neovim's chat sidebar shows it. Upserts merge fields by `id`. */
export type ChatItem = {
    id: string;
    kind: "user" | "assistant" | "tool" | "info";
    text?: string;
    thinking?: string;
    model?: string;
    name?: string; // tool name
    args?: string; // one-line summary of the tool arguments
    status?: "running" | "ok" | "error" | "applied";
    result?: string; // short error output
};
const CHAT_HISTORY_MAX = 400;
const clipText = (s: string, n: number) => (s.length > n ? s.slice(0, n) + "…" : s);

/** Plain text of a message's content (a string or content blocks). */
export function contentText(content: unknown): string {
    if (typeof content === "string") return content;
    if (!Array.isArray(content)) return "";
    return content
        .map((b: any) => (b?.type === "text" && typeof b.text === "string" ? b.text : b?.type === "image" ? "[image]" : ""))
        .filter(Boolean)
        .join("\n");
}

/** An assistant message (complete or still streaming) as a chat item. Tool calls are separate items. */
export function chatAssistant(id: string, m: any): ChatItem {
    const blocks: any[] = Array.isArray(m?.content) ? m.content : [];
    const text = blocks.filter((b) => b?.type === "text" && typeof b.text === "string").map((b) => b.text).join("\n\n");
    const thinking = blocks.filter((b) => b?.type === "thinking" && typeof b.thinking === "string").map((b) => b.thinking).join("\n\n");
    const tail = m?.stopReason === "error" ? `[error] ${m.errorMessage ?? "the request failed"}` : m?.stopReason === "aborted" ? "[aborted]" : "";
    return {
        id, kind: "assistant",
        text: [text, tail].filter(Boolean).join("\n\n"),
        ...(thinking ? { thinking } : {}),
        ...(typeof m?.model === "string" ? { model: m.model } : {}),
    };
}

/** One line describing a tool call's arguments: the command, path, pattern... */
export function toolSummary(args: any): string {
    if (!args || typeof args !== "object") return "";
    const one = (s: unknown) => clipText(String(s).replace(/\s*\n\s*/g, " ⏎ ").trim(), 160);
    if (typeof args.command === "string") return one(args.command);
    if (typeof args.path === "string") {
        const range = Number(args.offset) > 0 ? `:${args.offset}${Number(args.limit) > 0 ? `+${args.limit}` : ""}` : "";
        return one(args.path + range);
    }
    for (const k of ["pattern", "query", "description", "url"]) if (typeof args[k] === "string") return one(args[k]);
    try { return clipText(JSON.stringify(args), 160); } catch { return ""; }
}

/** How a finished tool call is shown. A pair-mode edit is "blocked" by design but succeeded. */
export function toolOutcome(isError: boolean, text: string): Pick<ChatItem, "status" | "result"> {
    if (text.includes("[ryno pair] APPLIED")) return { status: "applied" };
    if (!isError) return { status: "ok" };
    const result = clipText(text.trim().split("\n").slice(0, 4).join("\n"), 400);
    return result ? { status: "error", result } : { status: "error" };
}

/** The current session branch as chat items (what a newly opened sidebar shows). */
export function chatHistory(entries: any[]): ChatItem[] {
    const items: ChatItem[] = [];
    const tools = new Map<string, ChatItem>();
    for (const e of entries ?? []) {
        if (e?.type === "compaction") {
            items.push({ id: `e${e.id}`, kind: "info", text: "earlier conversation compacted" });
            continue;
        }
        if (e?.type !== "message") continue;
        const m = e.message;
        if (m?.role === "user") {
            const text = contentText(m.content);
            if (text) items.push({ id: `e${e.id}`, kind: "user", text });
        } else if (m?.role === "assistant") {
            const a = chatAssistant(`e${e.id}`, m);
            if (a.text || a.thinking) items.push(a);
            for (const b of Array.isArray(m.content) ? m.content : []) {
                if (b?.type !== "toolCall") continue;
                const t: ChatItem = { id: `t${b.id}`, kind: "tool", name: String(b.name ?? "tool"), args: toolSummary(b.arguments), status: "running" };
                tools.set(b.id, t);
                items.push(t);
            }
        } else if (m?.role === "toolResult") {
            const t = tools.get(m.toolCallId);
            if (t) Object.assign(t, toolOutcome(!!m.isError, contentText(m.content)));
        }
    }
    return items.slice(-CHAT_HISTORY_MAX);
}

export default function ryno(pi: ExtensionAPI) {
    const dir = runtimeDir();
    const sockPath = path.join(dir, `${process.pid}.sock`);
    const descPath = path.join(dir, `${process.pid}.json`);
    const clients = new Set<net.Socket>();
    const editors = new Map<net.Socket, EditorState>();
    const pending = new Map<string, Pending>();
    // Chat mirror: editors that opened the chat sidebar get the conversation streamed to them.
    const chatSubs = new Set<net.Socket>();
    let chatSeq = 0, chatAssistantId = "", chatCurrent: any = null, chatBusy = false, chatModel = "";
    let chatTimer: ReturnType<typeof setTimeout> | null = null;
    let sessionRef: any = null; // ctx.sessionManager, for the history a new subscriber gets
    let abortRef: (() => void) | null = null;

    // Whether this agent's own terminal pane has focus, from the focus reports (CSI I / CSI O) the
    // terminal sends while focus reporting (mode 1004) is on, and from keyboard input, which only the
    // focused pane receives (mouse reports don't count: Rex sends motion to unfocused panes too). Pi
    // enables focus reporting; we only listen alongside pi's own stdin handler and never consume input.
    // undefined = nothing seen yet.
    let terminalFocus: boolean | undefined;
    const onStdin = (chunk: unknown) => {
        const s = String(chunk);
        const i = s.lastIndexOf("\x1b[I");
        const o = s.lastIndexOf("\x1b[O");
        if (i >= 0 || o >= 0) terminalFocus = i > o;
        else if (s && !/^(\x1b\[<[\d;]+[Mm])+$/.test(s)) terminalFocus = true;
    };
    let listeningStdin = false;
    function watchFocus(on: boolean) {
        if (on === listeningStdin || !process.stdin.isTTY) return;
        if (on) process.stdin.on("data", onStdin);
        else process.stdin.off("data", onStdin);
        listeningStdin = on;
    }

    /**
     * Is the user looking at this agent's tab? True when this pane or a connected editor's pane has
     * focus. Rex plays its own sound for tabs you're not looking at, so this is the only case we cover.
     * When that can't be known (no focus information for this pane, or a connected editor that doesn't
     * report its focus, e.g. vis or an nvim started before this was added), fall back to "this pane is
     * in its session's active tab".
     */
    function userIsLooking(): boolean {
        if (terminalFocus === true || [...editors.values()].some((e) => e.focused === true)) return true;
        const editorsReportFocus = [...clients].every((c) => editors.get(c)?.focused !== undefined);
        if (terminalFocus === false && editorsReportFocus) return false;
        return shouldRingForActiveRexTab();
    }

    function reportProgramStatus(ring = false) {
        const current = [...pending.values()].at(-1)?.msg;
        const text = current ? `Reviewing ${String(current.relpath ?? current.path ?? "a change")}`.replace(/[\x00-\x1f\x7f-\x9f]/g, " ").slice(0, 180) : "Ready for input";
        const state = current ? "blocked:kind=question" : "idle";
        const report = `\x1b]7501;state=${state}:app=ryno:msg=${Buffer.from(text, "utf8").toString("base64")}\x1b\\`;
        try {
            const bell = ring && !playReviewSound();
            const write = (globalThis as any).__rynoStatusWrite;
            if (typeof write === "function") {
                write(report);
                if (bell) write("\x07");
            } else {
                fs.writeSync(process.stdout.fd, report);
                if (bell) fs.writeSync(process.stdout.fd, "\x07");
            }
        } catch { }
    }
    const bashSnapshots = new Map<string, { snap: Snapshot | null; profile?: string; sandboxed: boolean; mode: BashMode }>();
    let bashMode: BashMode = loadBashMode();
    let rynoMode: RynoMode = loadRynoMode();
    let turn = 0; // agent turn counter, so the editor can undo one turn's pair edits together
    let server: net.Server | null = null;
    let info = { cwd: process.cwd(), sessionId: "" };
    let uiRef: any = null;
    const startedAt = Date.now();

    const dbg = (...a: unknown[]) => {
        if (process.env.RYNO_DEBUG) fs.appendFileSync("/tmp/ryno-debug.log", `${new Date().toISOString()} [${process.pid}] ${a.map((x) => (typeof x === "string" ? x : JSON.stringify(x))).join(" ")}\n`);
    };


    // ── socket plumbing ──

    const send = (sock: net.Socket, msg: unknown) => {
        if (!sock.destroyed) sock.write(JSON.stringify(msg) + "\n");
    };
    const broadcast = (msg: unknown) => connection().clients.forEach((c) => send(c, msg));
    const chatStatus = () => ({ type: "chat", op: "status", busy: chatBusy, mode: rynoMode, ...(chatModel ? { model: chatModel } : {}) });
    const chatSend = (msg: Record<string, unknown>) => chatSubs.forEach((s) => send(s, { type: "chat", ...msg }));
    const chatUpsert = (item: ChatItem) => { if (chatSubs.size) chatSend({ op: "upsert", item }); };
    function chatSubscribe(sock: net.Socket) {
        chatSubs.add(sock);
        const items = chatHistory(safe(() => sessionRef?.getBranch?.()) ?? []);
        if (chatCurrent) items.push(chatAssistant(chatAssistantId, chatCurrent)); // still streaming: not in the session yet
        send(sock, { type: "chat", op: "reset", items });
        send(sock, chatStatus());
    }
    function chatCapture(ctx: any) {
        if (!ctx) return;
        if (typeof ctx.abort === "function") abortRef = () => ctx.abort();
        const model = safe(() => ctx.model?.id);
        if (typeof model === "string") chatModel = model;
    }
    const realOrSelf = (p: string) => {
        try { return fs.realpathSync(p); } catch { }
        try { return path.join(fs.realpathSync(path.dirname(p)), path.basename(p)); } catch { }
        return p;
    };
    /**
     * Pick which connected editors should see a review of `file`, best tier first:
     *   3 = manually linked to this session (:RynoLink), 2 = has the file open, 1 = its cwd contains the file (deepest cwd wins), 0 = neither.
     * Within a tier the editor the user touched most recently wins. Editors that never reported
     * state (vis, old plugins) tie at the bottom, so with no information we ask everyone. Ties among reporting editors pick one.
     */
    function pickEditors(file: unknown, candidates: Iterable<net.Socket> = clients): Set<net.Socket> {
        const real = typeof file === "string" ? realOrSelf(file) : "";
        const ranked = [...candidates].map((s) => {
            const st = editors.get(s);
            const cwd = st?.cwd ? realOrSelf(st.cwd).replace(/\/+$/, "") : "";
            const inCwd = !!real && !!cwd && real.startsWith(cwd + "/");
            const has = st?.linked ? 3 : st && real && st.files.has(real) ? 2 : inCwd ? 1 : 0;
            return { s, has, depth: has === 1 ? cwd.length : 0, active: st?.lastActive ?? 0 };
        });
        ranked.sort((a, b) => b.has - a.has || b.depth - a.depth || b.active - a.active);
        const top = ranked[0];
        if (!top) return new Set();
        const tied = ranked.filter((r) => r.has === top.has && r.depth === top.depth && r.active === top.active).map((r) => r.s);
        // A genuine tie between editors that reported state: pick one (earliest connected) rather than
        // opening the review everywhere. Editors that reported nothing can't be told apart: ask them all.
        return new Set(editors.has(tied[0]) ? tied.slice(0, 1) : tied);
    }
    function route(p: Pending) {
        p.targets = pickEditors(p.msg.path);
        dbg("route", p.msg.path, "->", p.targets.size, "of", clients.size, "editors");
        p.targets.forEach((s) => send(s, p.msg));
    }
    const hello = () => ({
        type: "hello",
        protocol: PROTOCOL,
        pid: process.pid,
        cwd: info.cwd,
        sessionId: info.sessionId,
        agent: process.env.RYNO_AGENT ?? "pi",
        chat: typeof pi.sendUserMessage === "function", // can mirror the conversation and take prompts (:RynoChat)
    });

    const updateStatus = () => {
        try {
            const parts = [];
            if (clients.size) parts.push(`${clients.size} editor${clients.size > 1 ? "s" : ""}`);
            if (rynoMode === "review") parts.push("REVIEW ONLY");
            else {
                if (rynoMode === "pair") parts.push("PAIR");
                if (bashMode === "block") parts.push("bash read-only");
            }
            uiRef?.setStatus?.("ryno", parts.length ? `ryno: ${parts.join(" · ")}` : undefined);
        } catch { }
        chatSubs.forEach((s) => send(s, chatStatus()));
    };

    function settle(id: string, d: Parameters<Pending["resolve"]>[0]) {
        const p = pending.get(id);
        if (!p) return;
        pending.delete(id);
        reportProgramStatus();
        if (p.timer) clearTimeout(p.timer);
        p.resolve(d);
        broadcast({ type: "resolved", id }); // lets other editors drop the review
    }

    function writeDescriptor() {
        fs.writeFileSync(descPath, JSON.stringify({ ...hello(), socket: sockPath, startedAt: startedAt }), { mode: 0o600 });
    }

    function pruneStale() {
        for (const f of fs.readdirSync(dir)) {
            const m = /^(\d+)\.(json|sock)$/.exec(f);
            if (!m) continue;
            try {
                process.kill(Number(m[1]), 0);
            } catch {
                try { fs.unlinkSync(path.join(dir, f)); } catch { }
            }
        }
    }

    function start() {
        if (server) return;
        fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
        try { fs.chmodSync(dir, 0o700); } catch { }
        pruneStale();
        try { fs.unlinkSync(sockPath); } catch { }

        server = net.createServer((sock) => {
            clients.add(sock);
            dbg("client connected; total", clients.size);
            send(sock, hello());
            for (const p of pending.values()) if (!p.targets?.size) send(sock, p.msg); // late joiner: only reviews nobody has
            updateStatus();

            let buf = "";
            sock.setEncoding("utf8");
            sock.on("data", (chunk: string) => {
                buf += chunk;
                let nl: number;
                while ((nl = buf.indexOf("\n")) >= 0) {
                    const line = buf.slice(0, nl);
                    buf = buf.slice(nl + 1);
                    if (!line.trim()) continue;
                    try {
                        const m = JSON.parse(line);
                        if ((m?.type === "decision" || m?.type === "reply") && typeof m.id === "string") settle(m.id, m as Decision);
                        else if (m?.type === "ask" && typeof m.prompt === "string") send(sock, { type: "ask_result", id: m.id, ...onAsk(m) });
                        else if (m?.type === "chat_subscribe") chatSubscribe(sock);
                        else if (m?.type === "chat_unsubscribe") chatSubs.delete(sock);
                        else if (m?.type === "chat_abort") { try { abortRef?.(); } catch (err) { dbg("abort failed", String(err)); } }
                        else if (m?.type === "editor") {
                            const st = editors.get(sock) ?? { files: new Set<string>(), lastActive: 0 };
                            if (Array.isArray(m.files)) st.files = new Set(m.files.filter((f: unknown) => typeof f === "string"));
                            if (Array.isArray(m.modified)) st.modified = new Set(m.modified.filter((f: unknown) => typeof f === "string"));
                            if (typeof m.cwd === "string") st.cwd = m.cwd;
                            st.linked = m.linked === true;
                            if (m.active) st.lastActive = Date.now();
                            if (typeof m.focused === "boolean") st.focused = m.focused;
                            editors.set(sock, st);
                        }
                    } catch { }
                }
            });
            const gone = () => {
                if (!clients.delete(sock)) return;
                editors.delete(sock);
                chatSubs.delete(sock);
                dbg("client gone; total", clients.size);
                updateStatus();
                if (clients.size === 0) {
                    // Nobody left to answer: fail safe instead of hanging the agent forever.
                    for (const id of [...pending.keys()]) settle(id, { action: "reject", reason: "editor disconnected during review", system: true });
                } else {
                    // Reviews whose editors are all gone move to the best remaining one.
                    for (const p of pending.values()) {
                        if (!p.targets?.has(sock)) continue;
                        p.targets.delete(sock);
                        if (p.targets.size === 0) route(p);
                    }
                }
            };
            sock.on("close", gone);
            sock.on("error", gone);
        });
        server.on("error", () => { });
        server.listen(sockPath, () => {
            try { fs.chmodSync(sockPath, 0o600); } catch { }
            writeDescriptor();
        });
    }

    function stop() {
        for (const id of [...pending.keys()]) settle(id, { action: "reject", reason: "agent session ended", system: true });
        clients.forEach((c) => c.destroy());
        clients.clear();
        editors.clear();
        chatSubs.clear();
        if (chatTimer) clearTimeout(chatTimer);
        chatTimer = null;
        server?.close();
        server = null;
        watchFocus(false);
        process.off("exit", cleanSocket);
        cleanSocket();
        if (host.__rynoConnection === local) {
            delete host.__rynoConnection;
            delete host.__rynoApi;
        }
    }
    const cleanSocket = () => { for (const f of [sockPath, descPath]) try { fs.unlinkSync(f); } catch { } };
    /** :RynoAsk in Neovim: a prompt about a selection, sent to the agent as a user message. */
    function onAsk(m: any): { ok: boolean; error?: string } {
        const prompt = String(m.prompt).trim().slice(0, 20000);
        if (!prompt) return { ok: false, error: "empty prompt" };
        let text = prompt;
        if (typeof m.path === "string" && typeof m.text === "string") {
            const rel = path.relative(info.cwd, m.path) || m.path;
            const l1 = Number(m.start_line) || 1, l2 = Number(m.end_line) || l1;
            const code = m.text.slice(0, 40000);
            const fence = "`".repeat(Math.max(3, ...[...code.matchAll(/`+/g)].map((x) => x[0].length + 1)));
            const lang = typeof m.filetype === "string" ? m.filetype.replace(/[^\w+-]/g, "") : "";
            text += `\n\n[Sent from Neovim about ${rel}:${l1}${l2 !== l1 ? `-${l2}` : ""}${m.modified ? " (unsaved buffer)" : ""}]\n${fence}${lang}\n${code}\n${fence}`;
        }
        try {
            // deliverAs only matters while the agent is streaming (then it's required); when idle the
            // message starts a turn. Always passing it avoids asking a ctx that may be stale after /reload.
            pi.sendUserMessage(text, { deliverAs: "followUp" });
            return { ok: true };
        } catch (err: any) {
            const error = err?.message ?? String(err);
            dbg("ask failed", error);
            try { uiRef?.notify?.(`ryno: could not send the Neovim prompt: ${error}`, "error"); } catch {}
            return { ok: false, error };
        }
    }

    /** Does a connected editor hold unsaved changes to this file? */
    const isModified = (file: string) => {
        const real = realOrSelf(file);
        return [...editors.values()].some((e) => e.modified?.has(real));
    };
    const local = { clients, pickEditors, askEditor, settle, isModified, mode: () => rynoMode, bashMode: () => bashMode, turn: () => turn, stop };
    const host = globalThis as typeof globalThis & { __rynoConnection?: typeof local; __rynoApi?: unknown };
    let parent: typeof local | undefined;
    const connection = () => parent ?? local;
    const childId = randomUUID();
    const reviewId = (toolCallId: string) => parent ? `${childId}:${toolCallId}` : toolCallId;
    const childPending = new Set<string>();

    async function requestReview(msg: { id: string } & Record<string, unknown>, opts?: { signal?: AbortSignal; timeoutMs?: number; quiet?: boolean }) {
        if (!parent) return askEditor(msg, opts);
        childPending.add(msg.id);
        try { return await parent.askEditor(msg, opts); }
        finally { childPending.delete(msg.id); }
    }

    const saveSessionSettings = (mode = rynoMode, bash = bashMode) => {
        pi.appendEntry?.("ryno-settings", { mode, bash });
    };
    function restoreSessionSettings(ctx: any) {
        const defaults = (pi.getSettings?.() as { ryno?: { mode?: RynoMode; bash?: BashMode } } | undefined)?.ryno;
        rynoMode = RYNO_MODES.includes(process.env.RYNO_MODE as RynoMode) ? loadRynoMode()
            : RYNO_MODES.includes(defaults?.mode) ? defaults.mode : loadRynoMode();
        bashMode = BASH_MODES.includes(process.env.RYNO_BASH as BashMode) ? loadBashMode()
            : BASH_MODES.includes(defaults?.bash) ? defaults.bash : loadBashMode();
        let restored = false;
        for (const entry of ctx.sessionManager.getBranch?.() ?? []) {
            if (entry.type !== "custom" || entry.customType !== "ryno-settings") continue;
            if (RYNO_MODES.includes(entry.data?.mode) && BASH_MODES.includes(entry.data?.bash)) {
                rynoMode = entry.data.mode;
                bashMode = entry.data.bash;
                restored = true;
            }
        }
        // Capture defaults once so changing them doesn't change an existing session on resume.
        if (!restored) saveSessionSettings();
        if (rynoMode === "edit") broadcast({ type: "findings", findings: [] });
    }

    /** Ask the best editor for something (buffer text, editor state, a pair edit) and wait for its reply. */
    async function askQuiet(msg: { id: string } & Record<string, unknown>, opts: { signal?: AbortSignal; timeoutMs?: number } = {}): Promise<any> {
        return requestReview(msg, { ...opts, quiet: true });
    }

    /** Text the user sees for `abs`: their unsaved buffer when it differs from disk, else the file. */
    async function currentText(abs: string, signal?: AbortSignal): Promise<{ text: string | null; fromBuffer: boolean }> {
        const disk = readDisk(abs);
        if (connection().isModified(abs)) {
            const r = await askQuiet({ type: "buffer", id: randomUUID(), path: abs }, { signal, timeoutMs: 10000 });
            if (typeof r?.text === "string") return { text: r.text, fromBuffer: true };
        }
        return { text: disk ? disk.text : null, fromBuffer: false };
    }

    /** Pair mode: apply an edit/write in the user's Neovim buffer instead of on disk. */
    async function pairApply(event: any, ctx: any) {
        const input = event.input as any;
        if (typeof input?.path !== "string") return;
        const abs = resolvePath(ctx.cwd, input.path);
        const rel = path.relative(ctx.cwd, abs);
        const { text: original, fromBuffer } = await currentText(abs, ctx.signal);
        let proposed: string;
        if (event.toolName === "edit") {
            if (original === null) return; // the tool fails on its own
            const p = applyEdits(original, normalizeEdits(input));
            if (p === null) {
                return { block: true, reason: `[ryno pair] NOT applied: the edits to ${rel} did not match ${fromBuffer ? "the user's current unsaved buffer" : "the file"} uniquely, overlapped, or changed nothing. Re-read the file and retry.` };
            }
            proposed = p;
        } else {
            if (typeof input.content !== "string") return;
            proposed = lf(input.content);
        }
        if (original === proposed) return { block: true, reason: `[ryno pair] NOT applied: ${rel} already has this content.` };

        const r = await askQuiet(
            { type: "apply", id: reviewId(event.toolCallId), tool: event.toolName, path: abs, relpath: rel, original, proposed, turn: connection().turn() },
            { signal: ctx.signal, timeoutMs: event.timeoutMs },
        );
        if (r?.system) return { block: true, reason: `[ryno pair] NOT applied to ${rel}: ${r.reason}. Nothing changed.` };
        if (r?.ok) {
            return {
                block: true,
                reason: `[ryno pair] APPLIED: your ${event.toolName} to ${rel} is in the user's Neovim buffer` +
                    (r.saved ? " and saved to disk." : " but left UNSAVED at the user's request; disk still has the old content, so tell them before running tests.") +
                    ` The ${event.toolName} tool itself did not run; that is expected. Do not retry.`,
            };
        }
        return { block: true, reason: `[ryno pair] NOT applied to ${rel}: ${r?.reason ?? "the editor refused"}.${r?.declined ? " The user declined; do not retry, ask what they want." : ""}` };
    }

    pi.on("session_tree", async (_e: any, ctx: any) => {
        if (parent) return;
        restoreSessionSettings(ctx);
        updateStatus();
        [...chatSubs].forEach(chatSubscribe); // another branch: resend the conversation
    });

    pi.on("session_start", async (_e: any, ctx: any) => {
        info = { cwd: ctx.cwd, sessionId: safe(() => ctx.sessionManager.getSessionId()) ?? "" };
        const owner = host.__rynoConnection;
        // Pi subagents bind their own headless extensions inside the already-running Pi process.
        // Keep the parent's socket and editor selection, but continue resolving paths in the child.
        if (owner && owner !== local && ctx.hasUI === false) {
            parent = owner;
            return;
        }
        if (owner !== local) {
            owner?.stop(); // replace a stale owner if a new interactive session starts without shutdown
            host.__rynoConnection = local;
            host.__rynoApi = { hasEditors: () => clients.size > 0, reviewChanges, bashMode: local.bashMode, mode: local.mode };
            process.once("exit", cleanSocket);
        }
        uiRef = ctx.ui;
        sessionRef = ctx.sessionManager;
        chatCapture(ctx);
        restoreSessionSettings(ctx);
        start();
        watchFocus(true);
        if (server?.listening) writeDescriptor();
        updateStatus();
    });

    // pi may build a *fresh* extension instance for /new, /resume, /fork and /reload, so this instance
    // must not outlive its session: an orphaned server keeps editors attached to a handler nobody runs.
    pi.on("before_agent_start", async (event: any) => {
        if (typeof event?.systemPrompt !== "string") return;
        turn++;
        const mode = connection().mode();
        const prompt = mode === "review" ? REVIEW_PROMPT
            : mode === "pair" ? PAIR_PROMPT + (connection().bashMode() === "block" ? "\n\n" + BLOCK_PROMPT.replace(/the user reviews those in their editor before they apply\./, "they are applied in the user's editor.") : "")
                : connection().bashMode() === "block" ? BLOCK_PROMPT : null;
        if (prompt) return { systemPrompt: event.systemPrompt + "\n\n" + prompt };
    });

    pi.registerCommand?.("ryno-mode", {
        description: "ryno: set this session's mode (edit | review | pair)",
        handler: async (args: string, ctx: any) => {
            const a = (args ?? "").trim() as RynoMode;
            if (a && !RYNO_MODES.includes(a)) return ctx.ui.notify(`ryno: unknown mode "${a}" (edit | review | pair)`, "error");
            if (a && (pending.size || (ctx.isIdle && !ctx.isIdle()))) {
                return ctx.ui.notify("ryno: wait for the agent to finish or abort it before changing mode", "warning");
            }
            if (a) {
                try { saveSessionSettings(a); }
                catch (err: any) {
                    return ctx.ui.notify(`ryno: could not save session settings: ${err?.message ?? err}. Mode unchanged.`, "error");
                }
                rynoMode = a;
                if (rynoMode === "edit") broadcast({ type: "findings", findings: [] });
            }
            updateStatus();
            ctx.ui.notify(`ryno mode: ${rynoMode}. ` + (rynoMode === "review"
                ? "You implement; the agent posts review comments in Neovim and a summary in chat. Save your changes, then /ryno-review [scope]."
                : rynoMode === "pair"
                    ? "Agent edits land directly in your Neovim buffers (u to undo one, :RynoUndoTurn for a whole turn); it reads your unsaved buffers."
                    : "Normal edit approvals restored.") + " Settings belong to this session. New-session defaults: ryno in Pi settings.json.", "info");
        },
    });

    pi.registerTool?.({
        name: "ryno_findings",
        label: "Review findings",
        promptSnippet: "Publish file-specific guidance and reviews as read-only Neovim annotations",
        promptGuidelines: ["In Ryno review mode, use ryno_findings before answering any file-specific implementation question, hint request, or code review. Do not wait for the user to explicitly request annotations."],
        description: "Required in Ryno review mode for file-specific implementation guidance and hints, not just explicit code reviews. Show read-only, file-anchored review comment blocks in Neovim. Does not edit files or request edit approval. Replaces this session's previous findings; an empty array clears them. Publish the full review in one batch, then summarize in chat.",
        parameters: {
            type: "object",
            properties: {
                findings: {
                    type: "array", maxItems: 100,
                    items: {
                        type: "object",
                        properties: {
                            path: { type: "string", description: "File path relative to the project, or absolute" },
                            line: { type: "integer", minimum: 1, description: "1-based source line" },
                            title: { type: "string", minLength: 1, maxLength: 200 },
                            body: { type: "string", minLength: 1, maxLength: 12000, description: "Reasoning, hints, and how to verify. No replacement implementation." },
                        },
                        required: ["path", "line", "title", "body"], additionalProperties: false,
                    },
                },
            },
            required: ["findings"], additionalProperties: false,
        } as any,
        async execute(_id: string, params: any, _signal: any, _update: any, ctx: any) {
            const editorConnection = connection();
            if (editorConnection.mode() === "edit") return { content: [{ type: "text", text: "Review annotations are disabled in edit mode. Respond in chat instead." }], details: {}, isError: true };
            if (!editorConnection.clients.size) return { content: [{ type: "text", text: "No editor connected. Give the review in chat or retry after connecting Neovim." }], details: {}, isError: true };
            // Validate the entire batch before replacing any existing annotations.
            const findings = params.findings.map((f: any) => {
                const file = resolvePath(ctx.cwd, f.path);
                const text = readRaw(file);
                if (typeof text !== "string") throw new Error(`Cannot annotate unreadable/binary file: ${f.path}`);
                const count = text.replace(/\n$/, "").split("\n").length;
                if (f.line > count) throw new Error(`Line ${f.line} is beyond ${f.path} (${count} lines). Re-read the file.`);
                return { path: file, line: f.line, title: f.title, body: f.body };
            });
            const batches = new Map([...editorConnection.clients].map((c) => [c, [] as any[]]));
            for (const f of findings) for (const editor of editorConnection.pickEditors(f.path)) batches.get(editor)!.push(f);
            for (const [editor, batch] of batches) send(editor, { type: "findings", findings: batch });
            return {
                content: [{ type: "text", text: `Sent ${findings.length} review comment(s) to the connected editor(s). No files changed. Summarize briefly in chat.` }],
                details: { findings },
            };
        },
    });

    pi.registerTool?.({
        name: "ryno_editor_state",
        label: "Editor state",
        promptSnippet: "See the user's current Neovim file, cursor, visual selection and unsaved buffers",
        description: "Read-only. Returns the user's current Neovim file, filetype, cursor (1-based), the active or last visual selection with its text, " +
            "and which open files have unsaved changes. Use it when the user refers to 'this', 'here' or 'the selection'. Does not move the user's view.",
        parameters: { type: "object", properties: {}, additionalProperties: false } as any,
        async execute(_id: string, _params: any, signal: any) {
            if (!connection().clients.size) return { content: [{ type: "text", text: "No editor connected." }], details: {}, isError: true };
            const r = await askQuiet({ type: "pair_state", id: randomUUID() }, { signal, timeoutMs: 10000 });
            if (r?.system) return { content: [{ type: "text", text: `Could not read editor state: ${r.reason}` }], details: {}, isError: true };
            const { type: _t, id: _i, ...state } = r ?? {};
            return { content: [{ type: "text", text: JSON.stringify(state, null, 2) }], details: state };
        },
    });

    pi.registerCommand?.("ryno-review", {
        description: "ryno: review your saved implementation without editing ([files or focus])",
        handler: async (args: string, ctx: any) => {
            if (rynoMode !== "review") return ctx.ui.notify("ryno: first enable /ryno-mode review", "warning");
            if (ctx.isIdle && !ctx.isIdle()) return ctx.ui.notify("ryno: wait for the agent to finish or abort it before requesting review", "warning");
            pi.sendUserMessage(REVIEW_REQUEST + (args?.trim() ? `\n\nReview scope / user note: ${args.trim()}` : ""));
        },
    });

    pi.registerCommand?.("ryno-bash", {
        description: "ryno: how bash may change files — review | block | off (this session)",
        handler: async (args: string, ctx: any) => {
            const a = (args ?? "").trim() as BashMode;
            if (rynoMode === "review") return ctx.ui.notify("ryno: review mode overrides bash policy; use /ryno-mode edit to return to editing", "warning");
            if (a && !BASH_MODES.includes(a)) return ctx.ui.notify(`ryno: unknown mode "${a}" (review | block | off)`, "error");
            if (a && (pending.size || (ctx.isIdle && !ctx.isIdle()))) {
                return ctx.ui.notify("ryno: wait for the agent to finish or abort it before changing bash policy", "warning");
            }
            if (a) {
                try { saveSessionSettings(rynoMode, a); }
                catch (err: any) {
                    return ctx.ui.notify(`ryno: could not save session settings: ${err?.message ?? err}. Bash policy unchanged.`, "error");
                }
                bashMode = a;
            }
            updateStatus();
            ctx.ui.notify(
                `ryno bash mode: ${bashMode}` +
                (bashMode === "block" ? (canSandbox() ? " (sandboxed: project files read-only)" : " (no sandbox here: changes are reverted after the command)") : "") +
                ". Saved in this session; new-session defaults: ryno in Pi settings.json.",
                "info",
            );
        },
    });

    pi.on("session_shutdown", async () => {
        if (parent) {
            for (const id of childPending) parent.settle(id, { action: "reject", reason: "agent session ended", system: true });
        } else if (host.__rynoConnection === local) stop();
    });

    // ── chat mirror: stream the conversation to editors with the chat sidebar open ──
    // Subagents (parent set) run inside the parent's process; their conversation is not the user's.

    pi.on("agent_start", async (_e: any, ctx: any) => {
        if (parent) return;
        chatCapture(ctx);
        chatBusy = true;
        chatSubs.forEach((s) => send(s, chatStatus()));
    });
    const chatIdle = async () => {
        if (parent || !chatBusy) return;
        chatBusy = false;
        chatSubs.forEach((s) => send(s, chatStatus()));
    };
    pi.on("agent_end", chatIdle); // older pi; newer ones may still retry or continue, then agent_start again
    pi.on("agent_settled" as any, chatIdle);

    pi.on("message_start", async (event: any) => {
        if (parent) return;
        const m = event?.message;
        if (m?.role === "user") {
            const text = contentText(m.content);
            if (text) chatUpsert({ id: `u${++chatSeq}`, kind: "user", text });
        } else if (m?.role === "assistant") {
            if (chatTimer) clearTimeout(chatTimer);
            chatTimer = null;
            chatAssistantId = `a${++chatSeq}`;
            chatCurrent = m;
            chatUpsert(chatAssistant(chatAssistantId, m));
        }
    });
    pi.on("message_update", async (event: any) => {
        if (parent || event?.message?.role !== "assistant") return;
        chatCurrent = event.message;
        if (!chatSubs.size || chatTimer) return;
        // Throttled: the editor gets the whole message at most every 60ms, not every token.
        chatTimer = setTimeout(() => {
            chatTimer = null;
            if (chatCurrent) chatUpsert(chatAssistant(chatAssistantId, chatCurrent));
        }, 60);
    });
    pi.on("message_end", async (event: any) => {
        if (parent || event?.message?.role !== "assistant") return;
        if (chatTimer) clearTimeout(chatTimer);
        chatTimer = null;
        chatCurrent = null;
        if (typeof event.message.model === "string") chatModel = event.message.model;
        chatUpsert(chatAssistant(chatAssistantId, event.message));
    });
    pi.on("tool_execution_start", async (event: any) => {
        if (parent || event?.parentToolCallId) return;
        chatUpsert({ id: `t${event.toolCallId}`, kind: "tool", name: String(event.toolName ?? "tool"), args: toolSummary(event.args), status: "running" });
    });
    pi.on("tool_execution_end", async (event: any) => {
        if (parent || event?.parentToolCallId) return;
        chatUpsert({ id: `t${event.toolCallId}`, kind: "tool", ...toolOutcome(!!event.isError, contentText(event.result?.content)) });
    });

    /** Send a review to the connected editors and wait for the first answer. */
    function askEditor(msg: { id: string } & Record<string, unknown>, opts: { signal?: AbortSignal; timeoutMs?: number; quiet?: boolean } = {}) {
        const id = msg.id;
        return new Promise<Decision | SystemReject>((resolve) => {
            if (opts.signal?.aborted) return resolve({ action: "reject", reason: "aborted", system: true });
            const abort = () => settle(id, { action: "reject", reason: "aborted", system: true });
            const p: Pending = {
                msg, resolve: (decision) => {
                    opts.signal?.removeEventListener("abort", abort);
                    resolve(decision);
                }
            };
            const firstPending = pending.size === 0;
            pending.set(id, p);
            if (!opts.quiet) reportProgramStatus(firstPending && userIsLooking()); // quiet: editor queries, not reviews
            opts.signal?.addEventListener("abort", abort, { once: true });
            route(p);
            const ms = Number(opts.timeoutMs ?? process.env.RYNO_TIMEOUT_MS);
            if (ms > 0) {
                const t = setTimeout(
                    () => settle(id, { action: "reject", reason: `no answer from the editor within ${Math.round(ms / 1000)}s; ask the user to review it again`, system: true }),
                    ms,
                );
                t.unref?.();
                pending.get(id)!.timer = t;
            }
        });
    }

    /**
     * Review changes a command has ALREADY made to disk. Accept keeps them; reject restores the
     * previous content (or deletes a file the command created); partial writes the accepted hunks.
     * Answers that are not a user choice (editor gone, timeout) keep the changes.
     */
    async function reviewChanges(changes: Change[], cwd: string, label: string, timeoutMs?: number) {
        if (connection().mode() === "review") return { kept: [], rolledBack: [], partial: [], unreviewed: [], needsAttention: false, text: REVIEW_BLOCK_REASON };
        const kept: string[] = [], rolledBack: string[] = [], partial: string[] = [], unreviewed: string[] = [];
        for (const c of changes) {
            const strip = (t: string) => lf(t.replace(/^\ufeff/, ""));
            const rel = c.rel;
            const id = randomUUID();
            const d = await requestReview(
                {
                    type: "review", id, tool: label, path: c.abs, relpath: path.relative(rp(cwd), c.abs) || rel,
                    isNew: c.original === null, deleted: c.proposed === null, post: true,
                    original: c.original === null ? null : strip(c.original),
                    proposed: c.proposed === null ? "" : strip(c.proposed),
                },
                { timeoutMs },
            );
            const like = { bom: !!c.original?.startsWith("\ufeff"), crlf: !!c.original?.includes("\r\n") };
            try {
                if ("system" in d || d.action === "accept") {
                    ("system" in d ? unreviewed : kept).push(rel);
                } else if (d.action === "partial" && typeof d.content === "string" && c.original !== null) {
                    fs.writeFileSync(c.abs, encode(d.content, like));
                    partial.push(`${rel} (${d.accepted ?? "some"} of ${d.total ?? "its"} hunks kept${d.rejected?.length ? "; " + describeRejected(d.rejected).replace(/\n/g, " ") : ""})`);
                } else if (c.original === null) {
                    fs.unlinkSync(c.abs);
                    rolledBack.push(`${rel} (new file deleted)`);
                } else {
                    fs.writeFileSync(c.abs, c.original);
                    rolledBack.push(rel);
                }
            } catch (err: any) {
                unreviewed.push(`${rel} (could not apply the decision: ${err?.message ?? err})`);
            }
            broadcast({ type: "applied", id, path: c.abs, ok: true });
        }
        const lines: string[] = [];
        if (kept.length) lines.push(`kept: ${kept.join(", ")}`);
        if (rolledBack.length) lines.push(`ROLLED BACK (restored to the content before your command): ${rolledBack.join(", ")}`);
        if (partial.length) lines.push(`PARTIALLY kept: ${partial.join("; ")}`);
        if (unreviewed.length) lines.push(`not reviewed (editor unavailable): ${unreviewed.join(", ")}`);
        const needsAttention = rolledBack.length > 0 || partial.length > 0;
        const text =
            `[ryno] The user reviewed the file changes your command made in their editor — ${lines.join("; ")}.` +
            (needsAttention ? " Output above (e.g. build/test results) may reflect the rolled-back state. Do not redo rolled-back changes unless asked; re-read files before editing them again." : "");
        return { kept, rolledBack, partial, unreviewed, needsAttention, text };
    }

    // ── the interception ──

    pi.on("tool_call", async (event: any, ctx: any) => {
        const editorConnection = connection();
        dbg("tool_call", event.toolName, "editors:", editorConnection.clients.size, "input:", event.input);
        if (parent && host.__rynoConnection !== parent && !REVIEW_READ_TOOLS.has(event.toolName)) {
            return { block: true, reason: "ryno: parent review session ended" };
        }
        if (editorConnection.mode() === "review") {
            if (REVIEW_READ_TOOLS.has(event.toolName) || ((event.toolName === "ryno_findings" || event.toolName === "ryno_editor_state") && pi.registerTool)) return;
            // Adapters whose hosts cannot rewrite commands must refuse shell execution entirely.
            if (event.toolName === "bash" && event.readOnlyShell !== false && typeof event.input?.command === "string") {
                const wrapped = reviewShellCommand(event.input.command);
                if (wrapped) { event.input.command = wrapped; return; }
            }
            return { block: true, reason: REVIEW_BLOCK_REASON + " Use read/search/list tools; shell execution requires an enforceable read-only sandbox." };
        }
        if (event.toolName === "bash") {
            const mode = editorConnection.bashMode();
            if (mode === "off" || typeof event.input?.command !== "string") return;
            if (mode === "review" && editorConnection.clients.size === 0) return; // nobody to review with
            const snap = takeSnapshot(ctx.cwd);
            let profile: string | undefined;
            let sandboxed = false;
            if (mode === "block" && snap) {
                profile = path.join(dir, `sb-${process.pid}-${String(reviewId(event.toolCallId)).replace(/[^\w-]/g, "_")}.sb`);
                const wrapped = sandboxCommand(event.input.command, snap.root, profile);
                if (wrapped) {
                    event.input.command = wrapped; // documented: tool_call may mutate the input in place
                    sandboxed = true;
                } else profile = undefined;
            }
            bashSnapshots.set(event.toolCallId, { snap, profile, sandboxed, mode });
            dbg("bash", mode, snap ? `snapshot ${snap.dirtyAll.size} dirty @ ${snap.root}` : "no snapshot (not a git repo?)", sandboxed ? "sandboxed" : "");
            return;
        }
        if (event.toolName !== "edit" && event.toolName !== "write") return;
        if (editorConnection.mode() === "pair" && editorConnection.clients.size > 0 && !event.deleted) return pairApply(event, ctx);
        const input = event.input as any;
        if (typeof input?.path !== "string") return void dbg("skip: no string path");

        const abs = resolvePath(ctx.cwd, input.path);
        const disk = readDisk(abs);

        let original: string | null;
        let proposed: string;
        if (event.toolName === "edit") {
            if (!disk) return void dbg("skip: cannot read", abs); // tool will fail on its own
            const p = applyEdits(disk.text, normalizeEdits(input));
            if (p === null) return void dbg("skip: edits not reproducible against", abs); // don't second-guess the tool
            original = disk.text;
            proposed = p;
        } else {
            if (typeof input.content !== "string") return;
            original = disk ? disk.text : null;
            proposed = lf(input.content);
        }
        if (original === proposed) return void dbg("skip: no-op"); // no-op

        if (editorConnection.clients.size === 0) {
            dbg("skip: no editor connected");
            if ((process.env.RYNO_NO_EDITOR ?? "allow") === "block") {
                return { block: true, reason: "ryno: no editor connected to review this change (RYNO_NO_EDITOR=block)" };
            }
            return;
        }

        const id = reviewId(event.toolCallId);
        const msg = {
            type: "review",
            id,
            tool: event.toolLabel ?? event.toolName, // adapters may relabel (e.g. an edit found inside a REPL cell)
            path: abs,
            relpath: path.relative(ctx.cwd, abs),
            isNew: original === null,
            ...(event.deleted ? { deleted: true } : {}), // adapters: the tool deletes the file (proposed is "")
            original,
            proposed,
        };

        const decision = await requestReview(msg, { signal: ctx.signal, timeoutMs: event.timeoutMs });

        const rel = msg.relpath;
        if (decision.action === "accept") return;

        if (decision.action === "partial" && typeof (decision as Decision).content === "string" && disk) {
            const d = decision as Decision;
            try {
                fs.writeFileSync(abs, encode(d.content!, disk));
                broadcast({ type: "applied", id, path: abs, ok: true });
            } catch (err: any) {
                return { block: true, reason: `ryno: user accepted a subset of the edit but writing ${rel} failed: ${err?.message ?? err}` };
            }
            return {
                block: true,
                reason:
                    `The user reviewed your change to ${rel} and accepted only ${d.accepted ?? "some"} of ${d.total ?? "its"} hunks. ` +
                    `The accepted hunks HAVE been written to disk; the rejected ones were not. ` +
                    describeRejected(d.rejected) +
                    `Do not re-apply the rejected hunks unless asked. Re-read the file before further edits to it.` +
                    (d.reason ? ` User note: ${d.reason}` : ""),
            };
        }

        const why = (decision as any).reason ? ` Reason: ${(decision as any).reason}` : "";
        const rejected = describeRejected((decision as Decision).rejected);
        return { block: true, reason: `The user rejected this change to ${rel} in their editor. Nothing was written.${why}${rejected ? `\n${rejected}` : ""} Ask what they want instead of retrying the same change.` };
    });

    // Tell editors when an accepted change landed, so they can reload the buffer.
    pi.on("tool_result", async (event: any) => {
        // Pair mode: the user's unsaved buffer is the truth, not the file on disk.
        if (event.toolName === "read" && !event.isError && connection().mode() === "pair" && typeof event.input?.path === "string") {
            const abs = resolvePath(info.cwd, event.input.path);
            if (!connection().isModified(abs)) return;
            const { text, fromBuffer } = await currentText(abs);
            if (!fromBuffer || text === null) return;
            const lines = text.replace(/\n$/, "").split("\n");
            const start = Math.max(1, Number(event.input.offset) || 1);
            const limit = Number(event.input.limit) > 0 ? Number(event.input.limit) : 2000;
            const slice = lines.slice(start - 1, start - 1 + limit);
            const more = start - 1 + slice.length < lines.length ? `\n\n[${lines.length - (start - 1 + slice.length)} more lines. Use offset=${start + slice.length} to continue.]` : "";
            return { content: [{ type: "text", text: slice.join("\n") + more + "\n\n[ryno] This is the user's UNSAVED Neovim buffer, which differs from disk. Edits apply to this text." }] };
        }
        if (event.toolName === "bash") {
            const st = bashSnapshots.get(event.toolCallId);
            bashSnapshots.delete(event.toolCallId);
            if (!st) return;
            if (st.profile) try { fs.unlinkSync(st.profile); } catch { }
            if (!st.snap) return;
            const { changes, skipped } = changesSince(st.snap);
            dbg("bash changes", changes.map((c) => c.rel), "skipped", skipped);
            const out = (event.content ?? []).map((c: any) => c?.text ?? "").join("\n");

            if (st.mode === "block") {
                // With the sandbox, known files could not have been written by the command: a change there is
                // someone else's (the user saving in the editor) and must not be reverted. Only new files are.
                const toRevert = st.sandboxed ? changes.filter((c) => c.original === null) : changes;
                const { reverted, failed } = revertChanges(toRevert);
                for (const c of toRevert) broadcast({ type: "applied", id: randomUUID(), path: c.abs, ok: true });
                const note = blockNote(reverted, failed, skipped, st.sandboxed && /Operation not permitted/.test(out));
                return note ? { content: [...(event.content ?? []), { type: "text", text: note }] } : undefined;
            }

            if (changes.length === 0 || connection().clients.size === 0) return;
            if (changes.length > MAX_REVIEW_FILES) {
                return { content: [...(event.content ?? []), { type: "text", text: `[ryno] ${changes.length} files changed; too many to review in the editor, so none were.` }] };
            }
            const r = await reviewChanges(changes, info.cwd, "bash");
            return { content: [...(event.content ?? []), { type: "text", text: r.text }] };
        }
        if (event.toolName !== "edit" && event.toolName !== "write") return;
        const p = (event.input as any)?.path;
        if (typeof p !== "string") return;
        broadcast({ type: "applied", id: reviewId(event.toolCallId), path: resolvePath(info.cwd, p), ok: !event.isError });
    });
}

function describeRejected(r: Decision["rejected"]): string {
    if (!Array.isArray(r) || r.length === 0) return "";
    const clip = (s: string) => (s.length > 300 ? s.slice(0, 300) + "…" : s);
    const note = (n: LineNote) => {
        const where = n.endLine && n.endLine !== n.line ? `lines ${n.line}-${n.endLine}` : `line ${n.line}`;
        const side = n.side === "old" ? `original ${where}` : `your proposed ${where}`;
        return `\n      · on ${side}${n.code != null ? ` (${JSON.stringify(clip(n.code))})` : ""}: ${n.comment}`;
    };
    const items = r.slice(0, 10).map(
        (h) =>
            `  - near line ${h.line}: wanted to replace ${JSON.stringify(clip(h.old))} with ${JSON.stringify(clip(h.new))}${h.comment ? ` — User comment: ${h.comment}` : ""}` +
            (Array.isArray(h.notes) && h.notes.length ? `\n    User comments on specific lines:${h.notes.map(note).join("")}` : ""),
    );
    return `Rejected hunks:\n${items.join("\n")}\n` + (r.length > 10 ? `  (+${r.length - 10} more)\n` : "");
}

function safe<T>(f: () => T): T | undefined {
    try { return f(); } catch { return undefined; }
}
