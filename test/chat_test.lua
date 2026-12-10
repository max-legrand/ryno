-- Chat sidebar, editor side (ryno.chat): nvim -l test/chat_test.lua
vim.opt.rtp:prepend(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h"))
vim.o.swapfile = false
vim.o.columns, vim.o.lines = 160, 50
vim.env.RYNO_DIR = vim.fn.tempname() -- no real agents
vim.env.REX_BLOCK = nil -- the tests may run inside Rex; only the Rex section below uses (a fake) rex
local ryno = require("ryno")
local chat = require("ryno.chat")
local api = vim.api
local fails = 0
local function ok(c, m)
  if not c then
    fails = fails + 1
  end
  print((c and "ok   " or "FAIL ") .. m)
end

local sent = {}
local conn = { desc = { pid = 777, agent = "pi" }, send = function(m) sent[#sent + 1] = m end }
local notes = {}
vim.notify = function(m) notes[#notes + 1] = m end

local function lines()
  chat._render()
  return api.nvim_buf_get_lines(chat._state().chat_buf, 0, -1, false)
end
local function text()
  return table.concat(lines(), "\n")
end

local source = api.nvim_get_current_win()
chat.open(conn)
local S = chat._state()
ok(sent[1] and sent[1].type == "chat_subscribe", "opening subscribes")
ok(chat.is_open() and api.nvim_get_current_win() == S.input_win, "sidebar open, prompt focused")
ok(#api.nvim_list_wins() == 3, "transcript + prompt windows next to the source")
vim.cmd("stopinsert")

chat.handle(conn, { type = "chat", op = "reset", items = {
  { id = "e1", kind = "user", text = "hello\nthere" },
  { id = "e2", kind = "assistant", text = "Hi!", model = "m1" },
  { id = "t1", kind = "tool", name = "bash", args = "ls", status = "error", result = "boom" },
  { id = "t2", kind = "tool", name = "edit", args = "a.ts", status = "applied" },
  { id = "e3", kind = "assistant", text = "" }, -- tool-only message
} })
chat.handle(conn, { type = "chat", op = "status", busy = false, model = "m1" })
ok(text() == table.concat({ "▍You", "hello", "there", "", "▍m1", "Hi!", "  ✗ bash ls", "    │ boom", "  ✎ edit a.ts" }, "\n"), "reset renders the transcript")
ok(vim.wo[S.chat_win].winbar:find("○ idle", 1, true), "winbar shows idle")
local marks = api.nvim_buf_get_extmarks(S.chat_buf, -1, 0, -1, { details = true })
local groups = {}
for _, m in ipairs(marks) do
  groups[m[4].hl_group] = true
end
ok(groups.RynoChatUser and groups.RynoChatAgent and groups.RynoChatToolError and groups.RynoChatToolApplied, "headers and tools are highlighted")

-- streaming: a new assistant item, then updates to it
chat.handle(conn, { type = "chat", op = "status", busy = true })
chat.handle(conn, { type = "chat", op = "upsert", item = { id = "u1", kind = "user", text = "more" } })
chat.handle(conn, { type = "chat", op = "upsert", item = { id = "a1", kind = "assistant", text = "" } })
ok(lines()[#lines()] == "…" and vim.wo[S.chat_win].winbar:find("working", 1, true), "an empty reply while busy shows a placeholder")
chat.handle(conn, { type = "chat", op = "upsert", item = { id = "a1", kind = "assistant", text = "Part", model = "m2" } })
chat.handle(conn, { type = "chat", op = "upsert", item = { id = "a1", kind = "assistant", text = "Part one\nPart two", model = "m2" } })
local l = lines()
ok(l[#l - 2] == "▍m2" and l[#l - 1] == "Part one" and l[#l] == "Part two", "updates replace the item in place")
chat.handle(conn, { type = "chat", op = "upsert", item = { id = "t3", kind = "tool", name = "read", args = "b.ts", status = "running" } })
chat.handle(conn, { type = "chat", op = "upsert", item = { id = "t3", kind = "tool", status = "ok" } })
ok(lines()[#lines()] == "  ✓ read b.ts", "tool end merges into the started tool")
ok(api.nvim_win_get_cursor(S.chat_win)[1] == #lines(), "the transcript follows the end")

-- ignores other agents
chat.handle({ desc = { pid = 1 }, send = function() end }, { type = "chat", op = "upsert", item = { id = "x", kind = "user", text = "other" } })
ok(not text():find("other", 1, true), "messages from other agents are ignored")

-- sending a prompt
sent = {}
api.nvim_buf_set_lines(S.input_buf, 0, -1, false, { "do the", "thing" })
chat.send()
ok(sent[1] and sent[1].type == "ask" and sent[1].prompt == "do the\nthing" and not sent[1].path, "send turns the prompt box into an ask")
ok(table.concat(api.nvim_buf_get_lines(S.input_buf, 0, -1, false), "") == "", "and clears the box")
ok(chat.on_ask_result({ id = sent[1].id, ok = false, error = "nope" }), "the ack is ours")
ok(api.nvim_buf_get_lines(S.input_buf, 0, -1, false)[2] == "thing", "a refused prompt goes back into the box")
ok(not chat.on_ask_result({ id = "other" }), "other asks are left to :RynoAsk")

-- abort
sent = {}
chat.abort()
ok(sent[1] and sent[1].type == "chat_abort", "abort")

-- disconnect / reconnect
chat.on_close(conn)
chat._render()
ok(vim.wo[S.chat_win].winbar:find("disconnected", 1, true), "winbar shows a disconnect")
sent = {}
api.nvim_buf_set_lines(S.input_buf, 0, -1, false, { "kept" })
chat.send()
ok(#sent == 0 and api.nvim_buf_get_lines(S.input_buf, 0, 1, false)[1] == "kept", "no sending while disconnected; text kept")
local conn2 = { desc = { pid = 777, agent = "pi" }, send = function(m) sent[#sent + 1] = m end }
chat.on_open(conn2)
ok(sent[1] and sent[1].type == "chat_subscribe", "reconnecting resubscribes")

-- closing either window closes both and unsubscribes
sent = {}
api.nvim_win_close(S.chat_win, true)
vim.wait(100, function() return not chat.is_open() end)
vim.wait(50)
ok(not chat.is_open() and #api.nvim_list_wins() == 1 and api.nvim_get_current_win() == source, "closing the transcript closes the prompt too")
ok(sent[1] and sent[1].type == "chat_unsubscribe", "and unsubscribes")

-- the :RynoChat entry point with no agent: offers to start one
local asked
vim.ui.select = function(items, o, cb)
  asked = { items = items, prompt = o.prompt }
  cb(nil, nil) -- cancel
end
ryno.config.chat.spawn.cmd = { "bun", vim.fn.fnamemodify("test/fake_pi.ts", ":p") }
ryno.config.chat.spawn.load_extension = false
ryno.chat({ toggle = true })
ok(asked and asked.prompt:find("no agent for", 1, true) and asked.items[1]:find("fake_pi.ts", 1, true), "without an agent, :RynoChat offers to start one")
ok(not chat.is_open() and not chat.spawned_running(), "cancel starts nothing")
ryno.config.chat.spawn.enabled = false
notes = {}
ryno.chat({ toggle = true })
ok(notes[1] and notes[1]:find("not connected", 1, true), "with spawning off, it just warns")

-- ...and accepting starts it in a hidden terminal, connects and opens the chat
ryno.config.chat.spawn.enabled = true
ryno.config.chat.spawn.confirm = false
ryno.config.chat.spawn.via = "terminal"
local cwd = vim.fn.tempname()
vim.fn.mkdir(cwd, "p")
local home = vim.fn.getcwd()
vim.cmd.cd(cwd)
ryno.chat({ toggle = true })
ok(chat.spawned_running(), "the agent was started")
ok(vim.wait(15000, function() return chat.is_open() end, 100), "the chat opens once its socket is up")
S = chat._state()
ok(S.conn and ryno.connected(), "connected to the spawned agent")
vim.wait(2000, function() return S.got_reset end, 50)
api.nvim_buf_set_lines(S.input_buf, 0, -1, false, { "ping" })
chat.send()
ok(vim.wait(5000, function() return text():find("echo: ping", 1, true) ~= nil end, 50), "a prompt round-trips through the spawned agent")
chat.terminal()
local term_win
for _, w in ipairs(api.nvim_list_wins()) do
  if vim.bo[api.nvim_win_get_buf(w)].buftype == "terminal" then
    term_win = w
  end
end
ok(term_win ~= nil, ":RynoChatTerm shows its terminal")
chat.terminal()
ok(not api.nvim_win_is_valid(term_win), "and hides it again")
ryno.disconnect()
vim.fn.jobstop(chat._spawned_job())
chat.close()
vim.wait(500)

-- inside Rex: the agent starts in a Rex pane beside this nvim
local first_pid = S.pid
local rexlog = vim.fn.tempname()
vim.env.FAKE_REX_LOG = rexlog
vim.env.REX_BLOCK = "block:nvim-test"
local sp = ryno.config.chat.spawn
sp.via = "auto"
sp.rex.cmd = { "bun", home .. "/test/fake_rex.ts" }
sp.env = { RYNO_MODE = "pair" }
ok(chat.via_rex(), "in Rex, via=auto starts agents through rex")
local cwd2 = vim.fn.tempname()
vim.fn.mkdir(cwd2, "p")
vim.cmd.cd(cwd2)
ryno.chat({})
ok(vim.wait(15000, function() return chat.is_open() and chat._state().pid ~= first_pid end, 100), "the chat opens for the agent in the Rex pane")
local calls = {}
for _, l in ipairs(vim.fn.readfile(rexlog)) do
  calls[#calls + 1] = vim.json.decode(l)
end
local split = calls[1] or {}
local o = table.concat(split.opts or {}, " ")
ok(split.sub == "split" and o:find("-b block:nvim-test", 1, true) and o:find("--split right", 1, true) and o:find("--focus=false", 1, true), "rex split beside this nvim's pane, without focus")
local c_at = vim.fn.index(split.opts or {}, "-c")
ok(c_at >= 0 and (vim.uv or vim.loop).fs_realpath(split.opts[c_at + 2]) == (vim.uv or vim.loop).fs_realpath(cwd2), "in nvim's cwd")
ok(o:find("--env RYNO_MODE=pair", 1, true) and o:find("--env RYNO_DIR=", 1, true), "with spawn.env and the discovery dir")
ok(split.cmd and split.cmd[1] == "bun" and split.cmd[2]:find("fake_pi.ts", 1, true), "running spawn.cmd")
vim.wait(2000, function() return chat._state().mode == "pair" end, 50)
ok(chat._state().mode == "pair", "the env reached the agent (pair mode)")
chat.terminal()
vim.wait(3000, function() return #vim.fn.readfile(rexlog) >= 2 end, 50)
local focus = vim.json.decode(vim.fn.readfile(rexlog)[2] or "{}")
ok(focus.sub == "focus" and focus.args[1] == "block:fake-agent", ":RynoChatTerm focuses the agent's Rex pane")
ryno.disconnect()
if split.pid then
  pcall((vim.uv or vim.loop).kill, split.pid, "sigterm")
end
chat.close()
vim.wait(500)

-- rex failing is reported
vim.env.FAKE_REX_FAIL = "1"
local cwd3 = vim.fn.tempname()
vim.fn.mkdir(cwd3, "p")
vim.cmd.cd(cwd3)
notes = {}
ryno.chat({})
ok(vim.wait(5000, function()
  return vim.iter(notes):any(function(n) return n:find("rex failed: rex: no server", 1, true) ~= nil end)
end, 50), "a failing rex is reported")
vim.env.FAKE_REX_FAIL = nil
vim.cmd.cd(home)

print(fails == 0 and "ALL OK" or (fails .. " FAILED"))
os.exit(fails == 0 and 0 or 1)
