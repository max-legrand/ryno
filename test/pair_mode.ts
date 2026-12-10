// bun test/pair_mode.ts - pair mode: edits applied in the editor's buffers, buffer-authoritative reads,
// editor state, :RynoAsk prompts. A fake editor answers on the socket.
import * as fs from "node:fs";
import * as net from "node:net";
import * as path from "node:path";
import ryno, { PAIR_PROMPT, loadRynoMode } from "../extension/ryno.ts";

const tmp = fs.realpathSync(fs.mkdtempSync("/tmp/ryno-pair-"));
process.env.RYNO_DIR = path.join(tmp, "rt");
process.env.RYNO_SETTINGS = path.join(tmp, "settings.json");
process.env.RYNO_SOUND = "off";
process.env.RYNO_BASH = "off";
delete process.env.RYNO_MODE;
let failed = 0;
const ok = (c: any, m: string) => { if (!c) failed++; console.log(c ? "  ok  " : "  FAIL", m); };

process.env.RYNO_MODE = "pair";
ok(loadRynoMode() === "pair", "RYNO_MODE=pair is a valid mode");
delete process.env.RYNO_MODE;

const handlers: Record<string, Function> = {}, commands: Record<string, any> = {}, tools: Record<string, any> = {};
const messages: Array<{ text: string; opts: any }> = [], notices: string[] = [];
let idle = true, status = "";
const entries: any[] = [];
const ctx = {
  cwd: tmp, isIdle: () => idle, signal: undefined,
  ui: { setStatus: (_: string, s: string) => status = s, notify: (m: string) => notices.push(m) },
  sessionManager: { getSessionId: () => "pair-test", getBranch: () => entries },
};
ryno({
  on: (n: string, h: Function) => handlers[n] = h,
  registerCommand: (n: string, c: any) => commands[n] = c,
  registerTool: (t: any) => tools[t.name] = t,
  sendUserMessage: (text: string, opts?: any) => messages.push({ text, opts }),
  getSettings: () => ({}),
  appendEntry: (customType: string, data: any) => entries.push({ type: "custom", customType, data }),
} as any);
await handlers.session_start({}, ctx);
await Bun.sleep(50);

await commands["ryno-mode"].handler("pair", ctx);
ok(entries.at(-1)?.data?.mode === "pair", "/ryno-mode pair is saved in the session");
ok(notices.at(-1)?.includes("ryno mode: pair"), "and announced");
const sp = await handlers.before_agent_start({ systemPrompt: "BASE" });
ok(sp?.systemPrompt === "BASE\n\n" + PAIR_PROMPT, "the pair prompt is added");

// ── fake editor ──
const file = path.join(tmp, "a.ts");
const disk = "const a = 1;\nconst b = 2;\n";
fs.writeFileSync(file, disk);
let buffer: string | null = "const a = 1;\nconst b = 2; // user\n"; // unsaved
const got: any[] = [];
let applyReply: (m: any) => any = () => ({ ok: true, saved: true });
const sock = net.connect(path.join(process.env.RYNO_DIR!, `${process.pid}.sock`));
await new Promise((r) => sock.once("connect", r));
let rbuf = "";
sock.setEncoding("utf8");
sock.on("data", (chunk: string) => {
  rbuf += chunk;
  let nl: number;
  while ((nl = rbuf.indexOf("\n")) >= 0) {
    const m = JSON.parse(rbuf.slice(0, nl));
    rbuf = rbuf.slice(nl + 1);
    got.push(m);
    const reply = (x: any) => sock.write(JSON.stringify({ type: "reply", id: m.id, ...x }) + "\n");
    if (m.type === "buffer") reply({ text: buffer, modified: buffer !== null });
    else if (m.type === "apply") reply(applyReply(m));
    else if (m.type === "pair_state") reply({ file, cursor: { line: 2, col: 1 }, selection: { start_line: 1, end_line: 2, text: "x" } });
  }
});
const tell = (x: any) => sock.write(JSON.stringify(x) + "\n");
tell({ type: "editor", cwd: tmp, files: [file], modified: [file], active: true, focused: true });
await Bun.sleep(50);
ok(status.includes("PAIR") && status.includes("1 editor"), "status shows PAIR and the editor");

const call = (toolName: string, input: any, id = "t" + Math.random()) => handlers.tool_call({ toolName, toolCallId: id, input }, ctx);

// edit is matched against the unsaved buffer and applied in the editor
let r = await call("edit", { path: "a.ts", edits: [{ oldText: "const b = 2; // user", newText: "const b = 3; // user" }] });
const apply = got.find((m) => m.type === "apply");
ok(apply && apply.original === buffer && apply.proposed === "const a = 1;\nconst b = 3; // user\n", "edit is applied to the unsaved buffer text, not disk");
ok(apply?.turn === 1 && apply?.relpath === "a.ts", "apply carries the turn and relative path");
ok(r?.block && /APPLIED/.test(r.reason) && /saved to disk/.test(r.reason), "the tool is blocked with an APPLIED (saved) message");
ok(fs.readFileSync(file, "utf8") === disk, "the extension itself never writes the file");

// edit that only matches disk, not the buffer: refused without asking the editor to apply
got.length = 0;
r = await call("edit", { path: "a.ts", edits: [{ oldText: "const b = 2;\n", newText: "const b = 9;\n" }] });
ok(r?.block && /NOT applied/.test(r.reason) && /unsaved buffer/.test(r.reason), "an edit that does not match the buffer is refused");
ok(!got.some((m) => m.type === "apply"), "and nothing is sent to apply");

// unsaved result and declined result
applyReply = () => ({ ok: true, saved: false });
r = await call("write", { path: "a.ts", content: "x\n" });
ok(/UNSAVED/.test(r?.reason), "an edit left unsaved is reported as such");
applyReply = () => ({ ok: false, declined: true, reason: "the user declined" });
r = await call("write", { path: "a.ts", content: "y\n" });
ok(/NOT applied/.test(r?.reason) && /do not retry/.test(r.reason), "a declined edit tells the agent not to retry");

// file not modified in the editor: read from disk, no buffer round trip
const other = path.join(tmp, "b.ts");
fs.writeFileSync(other, "b\n");
got.length = 0;
applyReply = () => ({ ok: true, saved: true });
r = await call("write", { path: "b.ts", content: "B\n" });
ok(!got.some((m) => m.type === "buffer") && got.find((m) => m.type === "apply")?.original === "b\n", "clean files are read from disk");

// new file
r = await call("write", { path: "new/c.ts", content: "c\n" });
ok(got.find((m) => m.type === "apply" && m.path.endsWith("new/c.ts"))?.original === null, "a new file has original null");

// read returns the unsaved buffer
const res = await handlers.tool_result({ toolName: "read", toolCallId: "r1", input: { path: "a.ts" }, content: [{ type: "text", text: disk }] });
ok(res?.content?.[0]?.text.startsWith("const a = 1;\nconst b = 2; // user") && /UNSAVED/.test(res.content[0].text), "read returns the unsaved buffer");
const res2 = await handlers.tool_result({ toolName: "read", toolCallId: "r2", input: { path: "a.ts", offset: 2, limit: 1 }, content: [] });
ok(res2?.content?.[0]?.text.startsWith("const b = 2; // user\n\n[ryno]"), "read honours offset/limit on the buffer");
const res3 = await handlers.tool_result({ toolName: "read", toolCallId: "r3", input: { path: "b.ts" }, content: [{ type: "text", text: "b\n" }] });
ok(res3 === undefined, "reads of clean files are untouched");

// editor state tool
const st = await tools.ryno_editor_state.execute("s", {}, undefined);
ok(!st.isError && JSON.parse(st.content[0].text).cursor.line === 2, "ryno_editor_state returns the editor's reply");

// findings are allowed in pair mode
const fr = await tools.ryno_findings.execute("f", { findings: [{ path: "a.ts", line: 1, title: "t", body: "b" }] }, undefined, undefined, ctx);
ok(!fr.isError, "ryno_findings works in pair mode");

// :RynoAsk
tell({ type: "ask", id: "ask-1", prompt: "why is this here?", path: file, start_line: 2, end_line: 2, filetype: "typescript", text: "const b = 2; // ```", modified: true });
await Bun.sleep(50);
const ask = messages.at(-1);
ok(ask?.text.startsWith("why is this here?") && ask.text.includes("a.ts:2 (unsaved buffer)") && ask.text.includes("````typescript"), "ask becomes a user message with the selection, fenced safely");
ok(ask?.opts?.deliverAs === "followUp", "always sent with deliverAs followUp (ignored when idle, queues while busy)");
ok(got.some((m) => m.type === "ask_result" && m.id === "ask-1" && m.ok === true), "the editor gets an acknowledgement");
tell({ type: "ask", id: "ask-2", prompt: "and this?" });
await Bun.sleep(50);
ok(messages.at(-1)?.text === "and this?", "a prompt without a selection is sent as-is");
tell({ type: "ask", id: "ask-3", prompt: "   " });
await Bun.sleep(50);
ok(got.some((m) => m.type === "ask_result" && m.id === "ask-3" && m.ok === false), "an empty prompt is refused with an answer");

// edit mode is unaffected
await commands["ryno-mode"].handler("edit", ctx);
got.length = 0;
const pending = call("write", { path: "b.ts", content: "E\n" }, "edit-1");
await Bun.sleep(50);
const review = got.find((m) => m.type === "review");
ok(review && !got.some((m) => m.type === "apply"), "edit mode still sends reviews");
tell({ type: "decision", id: review?.id, action: "accept" });
ok((await pending) === undefined, "and an accepted review lets the tool run");

// pair mode without an editor falls back to the normal tool
await commands["ryno-mode"].handler("pair", ctx);
sock.destroy();
await Bun.sleep(50);
ok((await call("write", { path: "b.ts", content: "F\n" })) === undefined, "with no editor connected the tool runs normally");

await handlers.session_shutdown?.({}, ctx);
fs.rmSync(tmp, { recursive: true, force: true });
console.log(failed ? `${failed} FAILED` : "ALL OK");
process.exit(failed ? 1 : 0);
