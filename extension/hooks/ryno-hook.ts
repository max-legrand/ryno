/**
 * ryno hook for Claude Code, Codex and Antigravity (node >= 23.6 or bun).
 *
 *   node ryno-hook.ts claude|codex             read a hook event from stdin
 *   node ryno-hook.ts antigravity <event>      read an Antigravity hook event from stdin
 *   node ryno-hook.ts --start claude|codex     start the review socket now (bin/ryno-codex)
 *   node ryno-hook.ts --config <agent>         print the hooks configuration
 *
 * Kept free of heavy imports: it runs on every tool call. The work happens in ryno-daemon.ts, one per
 * agent process, which this starts on demand and talks to over a unix socket.
 */
import { loadRynoMode } from "../ryno.ts";
import { ANTIGRAVITY_TIMEOUT, antigravityConfig, antigravityInput, antigravityOutput, type AntigravityEvent } from "./antigravity.ts";
import { spawn, spawnSync } from "node:child_process";
import * as fs from "node:fs";
import * as net from "node:net";
import * as path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const dir = process.env.RYNO_DIR || path.join("/tmp", `ryno-${process.getuid?.() ?? "u"}`);
const ctlPath = (pid: number) => path.join(dir, `hook-${pid}.sock`);
const TOOLS = new Set(["Write", "Edit", "MultiEdit", "Bash", "apply_patch", "shell", "exec_command", "local_shell"]);
const SHELLS = new Set(["sh", "bash", "zsh", "dash", "fish", "ksh", "mksh", "tcsh", "csh", "nu", "elvish", "xonsh"]);

function connect(sock: string, payload: unknown, timeoutMs?: number): Promise<any> {
	return new Promise((resolve) => {
		const c = net.createConnection(sock);
		let buf = "";
		const t = timeoutMs ? setTimeout(() => { c.destroy(); resolve(null); }, timeoutMs) : undefined;
		c.setEncoding("utf8");
		c.on("connect", () => c.write(JSON.stringify(payload) + "\n"));
		c.on("data", (d: string) => {
			buf += d;
			const nl = buf.indexOf("\n");
			if (nl < 0) return;
			clearTimeout(t);
			c.end();
			try { resolve(JSON.parse(buf.slice(0, nl))); } catch { resolve(null); }
		});
		c.on("error", () => { clearTimeout(t); resolve(null); });
		c.on("close", () => { clearTimeout(t); resolve(null); });
	});
}
const ping = async (pid: number) => !!(await connect(ctlPath(pid), { ping: true }, 1000))?.pong;

/**
 * The agent process this hook belongs to: $RYNO_AGENT_PID (set by bin/ryno-codex) if it is our
 * ancestor, else the nearest ancestor that is not a shell. Walking stops at a shell found *above* the
 * agent, so an agent started from another agent's tool shell does not borrow the outer one's socket.
 */
function agentPid(): number {
	const ppid = process.ppid;
	if (fs.existsSync(ctlPath(ppid))) return ppid; // the common case, without spawning ps
	const tree = new Map<number, { ppid: number; comm: string }>();
	const ps = spawnSync("ps", ["-A", "-o", "pid=,ppid=,comm="], { encoding: "utf8", timeout: 3000 });
	for (const line of (ps.stdout ?? "").split("\n")) {
		const m = /^\s*(\d+)\s+(\d+)\s+(.*)$/.exec(line);
		if (m) tree.set(Number(m[1]), { ppid: Number(m[2]), comm: path.basename(m[3].trim()).replace(/^-/, "") });
	}
	const wanted = Number(process.env.RYNO_AGENT_PID) || 0;
	let first = 0;
	for (let pid = ppid, i = 0; pid > 1 && i < 5; i++) {
		if (pid === wanted) return wanted;
		const p = tree.get(pid);
		if (!p) break;
		const shell = SHELLS.has(p.comm);
		if (!shell && !first) first = pid;
		else if (shell && first) break;
		pid = p.ppid;
	}
	return first || ppid;
}

async function ensureDaemon(agent: string, pid: number, cwd: string, wait: boolean): Promise<boolean> {
	if (await ping(pid)) return true;
	fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
	spawn(process.execPath, [path.join(here, "ryno-daemon.ts"), "--agent", agent, "--pid", String(pid), "--cwd", cwd], {
		detached: true,
		stdio: "ignore",
	}).unref();
	if (!wait) return true;
	for (let i = 0; i < 60; i++) {
		await new Promise((r) => setTimeout(r, 50));
		if (await ping(pid)) return true;
	}
	return false;
}

function config(agent: string) {
	const command = `node ${shq(path.join(here, "ryno-hook.ts"))} ${agent}`;
	const T = Number(process.env.RYNO_HOOK_TIMEOUT) || 600;
	const h = (timeout: number) => [{ type: "command", command, timeout }];
	const matcher = agent === "codex" ? "apply_patch|Bash" : "Edit|MultiEdit|Write|Bash";
	const hooks: Record<string, unknown> = {
		SessionStart: [{ hooks: h(15) }],
		// Review-only mode must also gate delegation, notebooks, MCP tools and future tool names.
		PreToolUse: [{ matcher: "*", hooks: h(T) }],
		PostToolUse: [{ matcher, hooks: h(T) }],
		...(agent === "claude" ? { PostToolUseFailure: [{ matcher, hooks: h(T) }] } : {}),
		Stop: [{ hooks: h(T) }],
	};
	return { hooks };
}
const shq = (s: string) => (/^[\w@%+=:,./-]+$/.test(s) ? s : "'" + s.replace(/'/g, "'\\''") + "'");

async function readStdin(): Promise<string> {
	let s = "";
	for await (const chunk of process.stdin) s += chunk;
	return s;
}

async function main() {
	const [mode, maybeAgent] = process.argv.slice(2);
	if (mode === "--config") {
		if (maybeAgent !== "claude" && maybeAgent !== "codex" && maybeAgent !== "antigravity") {
			throw new Error("usage: ryno-hook.ts --config claude|codex|antigravity");
		}
		const settings = maybeAgent === "antigravity"
			? antigravityConfig(`${shq(process.execPath)} ${shq(path.join(here, "ryno-hook.ts"))} antigravity`)
			: config(maybeAgent);
		process.stdout.write(JSON.stringify(settings, null, 2) + "\n");
		return;
	}
	if (mode === "--start") {
		if (maybeAgent !== "claude" && maybeAgent !== "codex") throw new Error("usage: ryno-hook.ts --start claude|codex");
		const pid = Number(process.env.RYNO_AGENT_PID) || process.ppid;
		await ensureDaemon(maybeAgent, pid, process.cwd(), false);
		return;
	}
	if (mode === "antigravity") {
		if (maybeAgent !== "SessionStart" && maybeAgent !== "PreToolUse" && maybeAgent !== "PostToolUse") {
			throw new Error("usage: ryno-hook.ts antigravity SessionStart|PreToolUse|PostToolUse");
		}
		return runAntigravity(maybeAgent);
	}
	const agent = mode === "codex" ? "codex" : "claude";
	if ((process.env.RYNO_DISABLE ?? "") !== "") return;

	let input: any;
	try { input = JSON.parse(await readStdin()); } catch { return; }
	const ev = input?.hook_event_name;
	if ((ev === "PostToolUse" || ev === "PostToolUseFailure") && !TOOLS.has(input.tool_name)) return;

	const pid = agentPid();
	const startsDaemon = ev === "SessionStart" || ev === "PreToolUse";
	if (startsDaemon) {
		const cwd = process.env.CLAUDE_PROJECT_DIR || input.cwd || process.cwd();
		if (!(await ensureDaemon(agent, pid, cwd, true))) return noDaemon(ev);
	}
	const res = await connect(ctlPath(pid), { input, projectDir: process.env.CLAUDE_PROJECT_DIR });
	if (!res) return startsDaemon ? noDaemon(ev) : undefined;
	if (res.error) {
		process.stderr.write(`ryno: ${res.error}\n`);
		return noDaemon(ev);
	}
	if (res.output) process.stdout.write(JSON.stringify(res.output) + "\n");
}

async function runAntigravity(event: AntigravityEvent) {
	const deadline = Date.now() + (ANTIGRAVITY_TIMEOUT - 2) * 1000;
	let output: unknown = {};
	try {
		if (process.env.RYNO_DISABLE) return;
		const input = antigravityInput(event, JSON.parse(await readStdin()));
		const pid = agentPid();
		if (event !== "PostToolUse" && !(await ensureDaemon("antigravity", pid, input.cwd, true))) {
			throw new Error("the review daemon is unavailable");
		}
		const timeout = event === "PreToolUse" ? Math.max(1, deadline - Date.now()) : 5000;
		const res = await connect(ctlPath(pid), { input }, timeout);
		if (!res || res.error) throw new Error(res?.error ?? "the review daemon did not answer");
		output = antigravityOutput(event, res.output);
	} catch (err: any) {
		const reason = `ryno: ${err?.message ?? err}`;
		process.stderr.write(reason + "\n");
		if (event === "PreToolUse") output = { decision: "deny", reason };
	} finally {
		process.stdout.write(JSON.stringify(output) + "\n");
	}
}

/** Fail closed in review mode even when normal edit approvals are configured to fail open. */
function noDaemon(ev: string) {
	const review = loadRynoMode() === "review";
	if (ev !== "PreToolUse" || (!review && process.env.RYNO_NO_EDITOR !== "block")) return;
	process.stdout.write(JSON.stringify({ hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: `ryno: the review daemon is unavailable (${review ? "review-only mode" : "RYNO_NO_EDITOR=block"}); this call was NOT run` } }) + "\n");
}

main().then(
	() => process.exit(0),
	(err) => {
		process.stderr.write(`ryno hook: ${err?.message ?? err}\n`);
		if (["--config", "--start", "antigravity"].includes(process.argv[2])) process.exit(2);
		noDaemon("PreToolUse");
		process.exit(0);
	},
);
