// bun test/chat_mirror.ts - the chat mirror (:RynoChat): history, streaming, tools, prompts, abort.
import * as fs from "node:fs";
import * as net from "node:net";
import * as path from "node:path";
import ryno, { chatHistory, toolOutcome, toolSummary } from "../extension/ryno.ts";

const tmp = fs.realpathSync(fs.mkdtempSync("/tmp/ryno-chat-"));
process.env.RYNO_DIR = path.join(tmp, "rt");
process.env.RYNO_SETTINGS = path.join(tmp, "settings.json");
process.env.RYNO_SOUND = "off";
process.env.RYNO_BASH = "off";
delete process.env.RYNO_MODE;
let failed = 0;
const ok = (c: any, m: string) => { if (!c) failed++; console.log(c ? "  ok  " : "  FAIL", m); };

// ── pure helpers ──
const entries: any[] = [
  { type: "message", id: "1", message: { role: "user", content: "hello" } },
  { type: "message", id: "2", message: { role: "assistant", model: "m1", content: [
    { type: "thinking", thinking: "hmm" }, { type: "text", text: "Hi!" },
    { type: "toolCall", id: "c1", name: "bash", arguments: { command: "ls\n-la" } },
    { type: "toolCall", id: "c2", name: "edit", arguments: { path: "a.ts" } },
  ] } },
  { type: "message", id: "3", message: { role: "toolResult", toolCallId: "c1", content: [{ type: "text", text: "boom\nline2" }], isError: true } },
  { type: "message", id: "4", message: { role: "toolResult", toolCallId: "c2", content: [{ type: "text", text: "[ryno pair] APPLIED: yes" }], isError: true } },
  { type: "custom", customType: "x", data: {} },
  { type: "compaction", id: "5" },
];
const h = chatHistory(entries);
ok(h.length === 5, "history: user, assistant, two tools, compaction");
ok(h[0].kind === "user" && h[0].text === "hello", "user text");
ok(h[1].kind === "assistant" && h[1].text === "Hi!" && h[1].thinking === "hmm" && h[1].model === "m1", "assistant text, thinking, model");
ok(h[2].kind === "tool" && h[2].status === "error" && h[2].result === "boom\nline2" && h[2].args === "ls ⏎ -la", "failed tool with output and one-line args");
ok(h[3].status === "applied", "a pair-mode edit counts as applied, not failed");
ok(h[4].kind === "info", "compaction marker");
ok(toolSummary({ path: "x", offset: 10, limit: 5 }) === "x:10+5", "read range summary");
ok(toolOutcome(false, "fine").status === "ok", "ok tool");

// ── wired up ──
const handlers: Record<string, Function> = {};
const messages: Array<{ text: string; opts: any }> = [];
let aborted = 0;
const ctx = {
  cwd: tmp, isIdle: () => true, signal: undefined, abort: () => aborted++, model: { id: "model-x" },
  ui: { setStatus: () => {}, notify: () => {} },
  sessionManager: { getSessionId: () => "chat-test", getBranch: () => entries },
};
ryno({
  on: (n: string, f: Function) => handlers[n] = f,
  registerCommand: () => {}, registerTool: () => {},
  sendUserMessage: (text: string, opts?: any) => messages.push({ text, opts }),
  getSettings: () => ({}), appendEntry: () => {},
} as any);
await handlers.session_start({}, ctx);
await Bun.sleep(50);

const got: any[] = [];
const sock = net.connect(path.join(process.env.RYNO_DIR!, `${process.pid}.sock`));
await new Promise((r) => sock.once("connect", r));
let rbuf = "";
sock.setEncoding("utf8");
sock.on("data", (chunk: string) => {
  rbuf += chunk;
  let nl: number;
  while ((nl = rbuf.indexOf("\n")) >= 0) {
    got.push(JSON.parse(rbuf.slice(0, nl)));
    rbuf = rbuf.slice(nl + 1);
  }
});
const tell = (x: any) => sock.write(JSON.stringify(x) + "\n");
const chats = () => got.filter((m) => m.type === "chat");
await Bun.sleep(50);
ok(got.find((m) => m.type === "hello")?.chat === true, "hello advertises chat support");

// nothing is streamed before subscribing
await handlers.message_start({ message: { role: "user", content: "early" } }, ctx);
await Bun.sleep(30);
ok(chats().length === 0, "no chat traffic without a subscriber");

tell({ type: "chat_subscribe" });
await Bun.sleep(50);
const reset = chats().find((m) => m.op === "reset");
ok(reset?.items?.length === 5 && reset.items[0].text === "hello", "subscribing sends the session history");
ok(chats().find((m) => m.op === "status")?.model === "model-x", "and the status");

got.length = 0;
await handlers.agent_start({}, ctx);
await handlers.message_start({ message: { role: "user", content: [{ type: "text", text: "fix it" }] } }, ctx);
const msg: any = { role: "assistant", content: [] };
await handlers.message_start({ message: msg }, ctx);
for (const t of ["Look", "Looking at", "Looking at it"]) {
  msg.content = [{ type: "text", text: t }];
  await handlers.message_update({ message: msg }, ctx);
}
await Bun.sleep(120);
let c = chats();
ok(c.some((m) => m.op === "status" && m.busy === true), "agent_start -> busy");
ok(c.some((m) => m.op === "upsert" && m.item.kind === "user" && m.item.text === "fix it"), "user message streamed");
const ups = c.filter((m) => m.op === "upsert" && m.item.kind === "assistant");
ok(ups.length >= 2 && ups.length <= 3 && ups.at(-1).item.text === "Looking at it", "streaming updates are throttled and end with the latest text");
const aid = ups[0].item.id;

// a late subscriber mid-stream gets the partial message in its reset
const late = net.connect(path.join(process.env.RYNO_DIR!, `${process.pid}.sock`));
await new Promise((r) => late.once("connect", r));
let lbuf = "";
late.setEncoding("utf8");
late.on("data", (d: string) => lbuf += d);
late.write(JSON.stringify({ type: "chat_subscribe" }) + "\n");
await Bun.sleep(50);
const lreset = lbuf.split("\n").filter(Boolean).map((l) => JSON.parse(l)).find((m) => m.op === "reset");
ok(lreset?.items.at(-1)?.text === "Looking at it" && lreset.items.at(-1).id === aid, "a mid-stream subscriber sees the partial reply");
late.destroy();

got.length = 0;
msg.content = [{ type: "text", text: "Done." }, { type: "toolCall", id: "c9", name: "read", arguments: { path: "a.ts" } }];
msg.model = "model-y";
await handlers.message_end({ message: msg }, ctx);
await handlers.tool_execution_start({ toolCallId: "c9", toolName: "read", args: { path: "a.ts" } }, ctx);
await handlers.tool_execution_start({ toolCallId: "n1", toolName: "read", args: { path: "b" }, parentToolCallId: "c9" }, ctx);
await handlers.tool_execution_end({ toolCallId: "c9", toolName: "read", result: { content: [{ type: "text", text: "x" }] }, isError: false }, ctx);
await handlers.agent_end({}, ctx);
await Bun.sleep(30);
c = chats();
ok(c[0]?.op === "upsert" && c[0].item.id === aid && c[0].item.text === "Done." && c[0].item.model === "model-y", "message_end sends the final text under the same id");
ok(c.some((m) => m.op === "upsert" && m.item.id === "tc9" && m.item.status === "running" && m.item.args === "a.ts"), "tool start");
ok(!c.some((m) => m.op === "upsert" && m.item.id === "tn1"), "nested tool calls are not shown");
ok(c.some((m) => m.op === "upsert" && m.item.id === "tc9" && m.item.status === "ok"), "tool end");
ok(c.some((m) => m.op === "status" && m.busy === false), "agent_end -> idle");

// prompts and abort
got.length = 0;
tell({ type: "ask", id: "q1", prompt: "next please" });
tell({ type: "chat_abort" });
await Bun.sleep(50);
ok(got.find((m) => m.type === "ask_result" && m.id === "q1")?.ok === true && messages.at(-1)?.text === "next please", "a chat prompt becomes a user message");
ok(aborted === 1, "chat_abort aborts the run");

// unsubscribe stops the stream
tell({ type: "chat_unsubscribe" });
await Bun.sleep(30);
got.length = 0;
await handlers.message_start({ message: { role: "user", content: "quiet" } }, ctx);
await Bun.sleep(30);
ok(chats().length === 0, "nothing after unsubscribing");

sock.destroy();
await handlers.session_shutdown({}, ctx);
fs.rmSync(tmp, { recursive: true, force: true });
console.log(failed ? `${failed} FAILED` : "ALL OK");
process.exit(failed ? 1 : 0);
