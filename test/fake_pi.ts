// A stand-in for `pi` that test/chat_test.lua spawns from :RynoChat: hosts the real extension, answers
// each prompt with a streamed reply ("echo: <prompt>") and stays up until killed.
import ryno from "../extension/ryno.ts";

const h: Record<string, Function> = {};
const entries: any[] = [];
let n = 0;
const ctx: any = {
  cwd: process.cwd(), hasUI: true, isIdle: () => true, abort: () => {}, model: { id: "fake-model" },
  ui: { setStatus: () => {}, notify: () => {} },
  sessionManager: { getSessionId: () => "fake", getBranch: () => entries },
};
async function prompt(text: string) {
  const user = { role: "user", content: text };
  entries.push({ type: "message", id: String(++n), message: user });
  await h.agent_start?.({}, ctx);
  await h.message_start?.({ message: user }, ctx);
  const reply: any = { role: "assistant", model: "fake-model", content: [{ type: "text", text: "echo: " + text }] };
  await h.message_start?.({ message: reply }, ctx);
  await h.message_end?.({ message: reply }, ctx);
  entries.push({ type: "message", id: String(++n), message: reply });
  await h.agent_end?.({}, ctx);
}
ryno({
  on: (name: string, f: Function) => (h[name] = f),
  registerCommand() {}, registerTool() {}, getSettings: () => ({}), appendEntry() {},
  sendUserMessage: (text: string) => void setTimeout(() => prompt(text), 10),
} as any);
await h.session_start({}, ctx);
console.log("fake pi ready in " + process.cwd());
setInterval(() => {}, 1 << 30);
