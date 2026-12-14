// Antigravity's hook protocol differs from the Claude/Codex protocol used by the daemon.
import type { FileChange } from "./edits.ts";
import * as path from "node:path";

export const ANTIGRAVITY_TIMEOUT = 120;
export type AntigravityEvent = "SessionStart" | "PreToolUse" | "PostToolUse";
const FILE_TOOLS = "write_file|edit_file";

export function antigravityConfig(command: string) {
	const h = (event: AntigravityEvent, timeout: number) => [{ type: "command", command: `${command} ${event}`, timeout }];
	return {
		ryno: {
			SessionStart: h("SessionStart", 15),
			PreToolUse: [{ matcher: "*", hooks: h("PreToolUse", ANTIGRAVITY_TIMEOUT) }],
			PostToolUse: [{ matcher: FILE_TOOLS, hooks: h("PostToolUse", 15) }],
		},
	};
}

export function antigravityInput(event: AntigravityEvent, raw: any) {
	if (raw?.hookEventName !== event) throw new Error(`expected Antigravity ${event} payload`);
	if (typeof raw.cwd !== "string" || !path.isAbsolute(raw.cwd)) throw new Error("Antigravity hook did not supply an absolute cwd");
	const tool = raw.toolCall;
	if (event !== "SessionStart" && (typeof tool?.name !== "string" || typeof tool.id !== "string" || !tool.id)) {
		throw new Error("Antigravity hook did not supply a tool call name and ID");
	}
	return {
		hook_event_name: event === "PostToolUse" && raw.error ? "PostToolUseFailure" : event,
		cwd: raw.cwd,
		session_id: typeof raw.conversationId === "string" ? raw.conversationId : undefined,
		tool_name: tool?.name,
		tool_use_id: tool?.id,
		tool_input: tool?.args,
		error: raw.error,
	};
}

export function antigravityOutput(event: AntigravityEvent, output: any) {
	const answer = output?.hookSpecificOutput;
	if (event === "PreToolUse") {
		return answer?.permissionDecision === "deny"
			? { decision: "deny", reason: answer.permissionDecisionReason }
			: { decision: "allow" };
	}
	if (event === "SessionStart" && typeof answer?.additionalContext === "string") {
		return { injectSteps: [{ systemMessage: { systemMessage: answer.additionalContext } }] };
	}
	return {};
}

type Edit = { Target: string; Replacement: string; AllowMultiple?: boolean };
type Match = { start: number; end: number; replacement: string };

function matches(text: string, edit: Edit, allowMultiple: boolean): Match[] {
	const { Target, Replacement } = edit;
	const result: Match[] = [];
	for (let i = text.indexOf(Target); i !== -1; i = text.indexOf(Target, i + Target.length)) {
		if (result.length && !allowMultiple) throw new Error("Target is ambiguous; use a unique Target or explicit AllowMultiple");
		result.push({ start: i, end: i + Target.length, replacement: Replacement });
	}
	if (!result.length) throw new Error("Target not found verbatim");
	return result;
}

function replace(text: string, found: Match[]): string {
	let last = 0;
	const parts: string[] = [];
	for (const m of found.sort((a, b) => a.start - b.start)) {
		if (m.start < last) throw new Error("overlapping Targets");
		parts.push(text.slice(last, m.start), m.replacement);
		last = m.end;
	}
	return parts.join("") + text.slice(last);
}

function editText(before: string, args: any): string {
	const edits: Edit[] = args.Edits === undefined ? [args] : args.Edits;
	if (!Array.isArray(edits) || !edits.length || (args.Edits !== undefined && (args.Target !== undefined || args.Replacement !== undefined || args.AllowMultiple !== undefined)) || edits.some(e => typeof e?.Target !== "string" || !e.Target || typeof e.Replacement !== "string" || (e.AllowMultiple !== undefined && typeof e.AllowMultiple !== "boolean"))) {
		throw new Error("expected Target and Replacement or a nonempty Edits array");
	}
	// Only the sequential schema exposes AllowMultiple. Otherwise a batch can be
	// either sequential or parallel, so require a preview that agrees with both.
	let sequential = before;
	for (const edit of edits) sequential = replace(sequential, matches(sequential, edit, edit.AllowMultiple === true));
	if (edits.length > 1 && edits.every(e => e.AllowMultiple === undefined)) {
		const parallel = replace(before, edits.flatMap(e => matches(before, e, false)));
		if (parallel !== sequential) throw new Error("batch depends on edit order; issue separate edit_file calls");
	}
	return sequential;
}

export function antigravityChanges(tool: string, args: any, read: (abs: string) => string | null): FileChange[] | undefined {
	if (tool !== "write_file" && tool !== "edit_file") return;
	if (typeof args?.Path !== "string" || !path.isAbsolute(args.Path)) throw new Error("expected an absolute Path");
	const abs = args.Path;
	const original = read(abs);
	let proposed: string;
	if (tool === "write_file") {
		if (typeof args.Content !== "string") throw new Error("expected string Content");
		if (args.Append) throw new Error("Append is not supported by Ryno; use edit_file instead");
		proposed = args.Content;
	} else {
		if (original === null) throw new Error("file does not exist");
		proposed = editText(original, args);
	}
	return [{ abs, original, proposed }];
}
