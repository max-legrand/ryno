-- Chat sidebar (:RynoChat): a live, read-only mirror of the agent's conversation plus a prompt box.
--
-- Agent -> nvim (only while subscribed):
--   { type = "chat", op = "reset",  items }               the whole conversation (current branch)
--   { type = "chat", op = "upsert", item }                add an item, or merge fields into the one with item.id
--   { type = "chat", op = "status", busy, model, mode }
-- nvim -> agent: chat_subscribe, chat_unsubscribe, chat_abort, and ask { id, prompt } (answered by ask_result).
local api = vim.api
local uv = vim.uv or vim.loop

local M = {}

local ns = api.nvim_create_namespace("ryno-chat")
local MAX_ITEMS = 1000

local S = {
  conn = nil, ---@type RynoConn|nil
  pid = nil, ---@type integer|nil  the agent this sidebar follows (survives reconnects)
  connected = false,
  got_reset = false,
  items = {}, ---@type table[]
  index = {}, ---@type table<string, integer>  item id -> position in items
  counts = {}, ---@type integer[]  rendered line count per item
  busy = false,
  model = nil,
  mode = nil,
  chat_buf = nil,
  input_buf = nil,
  chat_win = nil,
  input_win = nil,
  dirty_from = nil, ---@type integer|nil  first item that needs re-rendering
  timer = nil,
  asks = {}, ---@type table<string, string>  ask id -> prompt text, until the agent acknowledges it
}

local function cfg()
  return require("ryno").config.chat or {}
end

local function notify(msg, level)
  vim.notify("ryno: " .. msg, level or vim.log.levels.INFO)
end

local function valid_win(w)
  return w and api.nvim_win_is_valid(w)
end

local function valid_buf(b)
  return b and api.nvim_buf_is_valid(b)
end

-- ── highlights ──

local HL = {
  RynoChatUser = { link = "Title" },
  RynoChatAgent = { link = "Function" },
  RynoChatThinking = { link = "Comment" },
  RynoChatTool = { link = "Comment" },
  RynoChatToolRunning = { link = "DiagnosticWarn" },
  RynoChatToolError = { link = "DiagnosticError" },
  RynoChatToolApplied = { link = "DiagnosticOk" },
  RynoChatInfo = { link = "NonText" },
}
local function highlights()
  local user = require("ryno").config.hl or {}
  for name, val in pairs(HL) do
    api.nvim_set_hl(0, name, user[name] or vim.tbl_extend("force", { default = true }, val))
  end
end
highlights()
api.nvim_create_autocmd("ColorScheme", { group = api.nvim_create_augroup("RynoChatHl", { clear = true }), callback = highlights })

-- ── rendering ──

local ICON = { running = "◌", ok = "✓", error = "✗", applied = "✎" }
local TOOL_HL = { running = "RynoChatToolRunning", error = "RynoChatToolError", applied = "RynoChatToolApplied" }

--- Lines and line highlights for one item. `i` is its position (headers after the first get a blank line).
---@return string[] lines, table[] hls  ({ row, group } with row 0-based within the item)
local function item_lines(it, i)
  local lines, hls = {}, {}
  local function add(s, hl)
    lines[#lines + 1] = s
    if hl then
      hls[#hls + 1] = { #lines - 1, hl }
    end
  end
  local function add_text(text, hl, indent)
    for _, l in ipairs(vim.split(text, "\n", { plain = true })) do
      add((indent or "") .. l, hl)
    end
  end
  local function header(s, hl)
    if i > 1 then
      add("")
    end
    add(s, hl)
  end
  if it.kind == "user" then
    header("▍You", "RynoChatUser")
    add_text(it.text or "")
  elseif it.kind == "assistant" then
    local text, thinking = it.text or "", it.thinking or ""
    local show_thinking = cfg().thinking and thinking ~= ""
    local last = i == #S.items
    if text == "" and not show_thinking and not (last and S.busy) then
      return lines, hls -- a message that only called tools: the tool lines say it all
    end
    header("▍" .. (it.model or (S.conn and S.conn.desc.agent) or "agent"), "RynoChatAgent")
    if show_thinking then
      add_text(thinking, "RynoChatThinking")
      if text ~= "" then
        add("")
      end
    elseif text == "" then
      add(thinking ~= "" and "…thinking" or "…", "RynoChatThinking")
    end
    if text ~= "" then
      add_text(text)
    end
  elseif it.kind == "tool" then
    local st = it.status or "ok"
    local line = ("  %s %s %s"):format(ICON[st] or "·", it.name or "tool", it.args or ""):gsub("%s+$", "")
    add(line, TOOL_HL[st] or "RynoChatTool")
    if st == "error" and it.result and it.result ~= "" then
      add_text(it.result, "RynoChatToolError", "    │ ")
    end
  else
    add("  ── " .. (it.text or "") .. " ──", "RynoChatInfo")
  end
  return lines, hls
end

local function winbar_text()
  local who = S.conn and S.conn.desc or {}
  local parts = { ("ryno chat · %s%s"):format(who.agent or "agent", S.pid and (" " .. S.pid) or "") }
  if S.model then
    parts[#parts + 1] = S.model
  end
  if S.mode and S.mode ~= "edit" then
    parts[#parts + 1] = S.mode
  end
  if not S.connected then
    parts[#parts + 1] = "disconnected"
  elseif not S.got_reset then
    parts[#parts + 1] = "loading…"
  else
    parts[#parts + 1] = S.busy and "● working" or "○ idle"
  end
  local s = (" " .. table.concat(parts, " · ")):gsub("%%", "%%%%")
  return s
end

local function update_winbar()
  if valid_win(S.chat_win) then
    vim.wo[S.chat_win].winbar = winbar_text()
  end
end

local function render_now()
  S.timer = nil
  local from = S.dirty_from
  S.dirty_from = nil
  update_winbar()
  if not from or not valid_buf(S.chat_buf) then
    return
  end
  local b = S.chat_buf
  local start = 0
  for j = 1, from - 1 do
    start = start + (S.counts[j] or 0)
  end
  local all_lines, all_hls = {}, {}
  for j = from, #S.items do
    local lines, hls = item_lines(S.items[j], j)
    S.counts[j] = #lines
    for _, h in ipairs(hls) do
      all_hls[#all_hls + 1] = { h[1] + #all_lines, h[2] }
    end
    vim.list_extend(all_lines, lines)
  end
  for j = #S.items + 1, #S.counts do
    S.counts[j] = nil
  end

  -- follow the end of the conversation unless the user scrolled up in the chat window
  local follow = true
  local w = S.chat_win
  if valid_win(w) and api.nvim_get_current_win() == w then
    follow = api.nvim_win_get_cursor(w)[1] >= api.nvim_buf_line_count(b) - 1
  end

  vim.bo[b].modifiable = true
  api.nvim_buf_set_lines(b, math.min(start, api.nvim_buf_line_count(b)), -1, false, all_lines)
  vim.bo[b].modifiable = false
  vim.bo[b].modified = false

  api.nvim_buf_clear_namespace(b, ns, start, -1)
  for _, h in ipairs(all_hls) do
    local row = start + h[1]
    local line = api.nvim_buf_get_lines(b, row, row + 1, false)[1] or ""
    pcall(api.nvim_buf_set_extmark, b, ns, row, 0, { end_col = #line, hl_group = h[2], priority = 200 })
  end

  if follow and valid_win(w) then
    pcall(api.nvim_win_set_cursor, w, { api.nvim_buf_line_count(b), 0 })
  end
end

--- Re-render from item `i` on (throttled).
local function dirty(i)
  S.dirty_from = math.min(S.dirty_from or i, i)
  if not S.timer then
    S.timer = vim.defer_fn(render_now, 30)
  end
end

local function reindex()
  S.index = {}
  for i, it in ipairs(S.items) do
    if it.id then
      S.index[it.id] = i
    end
  end
end

-- ── messages from the agent ──

function M.handle(c, msg)
  if not S.pid or c.desc.pid ~= S.pid then
    return
  end
  S.conn, S.connected = c, true
  if msg.op == "reset" then
    S.items = msg.items or {}
    S.got_reset = true
    reindex()
    S.counts = {}
    dirty(1)
  elseif msg.op == "upsert" and type(msg.item) == "table" and msg.item.id then
    local it = msg.item
    local pos = S.index[it.id]
    if pos then
      for k, v in pairs(it) do
        S.items[pos][k] = v
      end
      dirty(pos)
    else
      S.items[#S.items + 1] = it
      S.index[it.id] = #S.items
      dirty(math.max(1, #S.items - 1)) -- the previous item may render differently now (e.g. "…")
      if #S.items > MAX_ITEMS then
        S.items = vim.list_slice(S.items, #S.items - MAX_ITEMS + 1)
        reindex()
        S.counts = {}
        dirty(1)
      end
    end
  elseif msg.op == "status" then
    local was = S.busy
    S.busy = msg.busy == true
    S.model = msg.model or S.model
    S.mode = msg.mode or S.mode
    if was ~= S.busy and #S.items > 0 then
      dirty(#S.items) -- the trailing "…" placeholder depends on busy
    else
      dirty(#S.items + 1) -- winbar only
    end
  end
end

--- An ask_result from the agent. True when the ask was one of ours.
function M.on_ask_result(msg)
  local text = S.asks[msg.id]
  if not text then
    return false
  end
  S.asks[msg.id] = nil
  if not msg.ok then
    notify("the agent could not take the prompt: " .. tostring(msg.error), vim.log.levels.ERROR)
    M._restore_input(text)
  end
  return true
end

local function subscribe()
  if not S.conn then
    return
  end
  S.got_reset = false
  S.conn.send({ type = "chat_subscribe" })
  local c = S.conn
  vim.defer_fn(function()
    if S.conn == c and S.connected and not S.got_reset and M.is_open() then
      notify("no chat from " .. (c.desc.agent or "the agent") .. "; it may be running an older ryno extension: /reload it in pi", vim.log.levels.WARN)
    end
  end, 3000)
  update_winbar()
end

--- A connection opened (init.lua). Re-attach when it's the agent this sidebar follows.
function M.on_open(c)
  if S.pid and c.desc.pid == S.pid then
    S.conn, S.connected = c, true
    if M.is_open() then
      subscribe()
    end
  end
end

--- A connection closed (init.lua). Keep the transcript; show that we're disconnected.
function M.on_close(c)
  if S.conn == c then
    S.connected = false
    S.busy = false
    update_winbar()
  end
end

-- ── input ──

function M._restore_input(text)
  if not valid_buf(S.input_buf) then
    return
  end
  local cur = api.nvim_buf_get_lines(S.input_buf, 0, -1, false)
  local lines = vim.split(text, "\n", { plain = true })
  if not (#cur == 1 and cur[1] == "") then
    vim.list_extend(lines, cur)
  end
  api.nvim_buf_set_lines(S.input_buf, 0, -1, false, lines)
end

--- Send the prompt box's text to the agent as a user message (a follow-up while it is working).
function M.send()
  if not valid_buf(S.input_buf) then
    return
  end
  local text = table.concat(api.nvim_buf_get_lines(S.input_buf, 0, -1, false), "\n")
  if text:match("^%s*$") then
    return
  end
  if not (S.conn and S.connected) then
    return notify("not connected to the agent; the prompt was kept", vim.log.levels.WARN)
  end
  local id = "chat" .. tostring(vim.fn.rand()) .. tostring(uv.hrtime())
  S.asks[id] = text
  S.conn.send({ type = "ask", id = id, prompt = text })
  api.nvim_buf_set_lines(S.input_buf, 0, -1, false, { "" })
  if S.busy then
    notify("queued; the agent reads it when the current turn ends")
  end
  vim.defer_fn(function()
    if S.asks[id] then
      S.asks[id] = nil
      notify("no answer from the agent; it may be running an older ryno extension: /reload it in pi", vim.log.levels.WARN)
      M._restore_input(text)
    end
  end, 3000)
end

--- Stop the agent's current run (like Escape in pi).
function M.abort()
  if S.conn and S.connected then
    S.conn.send({ type = "chat_abort" })
  else
    notify("not connected to the agent", vim.log.levels.WARN)
  end
end

-- ── windows ──

function M.is_open()
  return valid_win(S.chat_win)
end

local function close_win(w)
  if valid_win(w) then
    if #api.nvim_list_wins() == 1 then
      vim.cmd("enew") -- the last window: just show something else
    else
      pcall(api.nvim_win_close, w, true)
    end
  end
end

function M.close()
  local cw, iw = S.chat_win, S.input_win
  if not cw and not iw then
    return
  end
  S.chat_win, S.input_win = nil, nil
  pcall(api.nvim_del_augroup_by_name, "RynoChatWin")
  close_win(iw)
  close_win(cw)
  if S.conn and S.connected then
    S.conn.send({ type = "chat_unsubscribe" })
  end
end

local function map(buf, modes, lhs, fn, desc)
  if lhs and lhs ~= false and lhs ~= "" then
    vim.keymap.set(modes, lhs, fn, { buffer = buf, nowait = true, silent = true, desc = "ryno chat: " .. desc })
  end
end

local function focus_input(insert)
  if valid_win(S.input_win) then
    api.nvim_set_current_win(S.input_win)
    if insert then
      vim.cmd("startinsert!")
    end
  end
end

local function ensure_bufs()
  local keys = cfg().keys or {}
  if not valid_buf(S.chat_buf) then
    local b = api.nvim_create_buf(false, true)
    S.chat_buf = b
    pcall(api.nvim_buf_set_name, b, "ryno://chat")
    vim.bo[b].buftype = "nofile"
    vim.bo[b].bufhidden = "hide"
    vim.bo[b].swapfile = false
    vim.bo[b].filetype = "markdown"
    vim.bo[b].modifiable = false
    map(b, "n", keys.close, M.close, "close")
    map(b, "n", keys.abort, M.abort, "stop the agent")
    map(b, "n", keys.focus_input, function() focus_input(true) end, "write a prompt")
    map(b, "n", keys.terminal, function() M.terminal() end, "show/hide the agent's terminal")
    S.counts = {}
    dirty(1)
  end
  if not valid_buf(S.input_buf) then
    local b = api.nvim_create_buf(false, true)
    S.input_buf = b
    pcall(api.nvim_buf_set_name, b, "ryno://prompt")
    vim.bo[b].buftype = "nofile"
    vim.bo[b].bufhidden = "hide"
    vim.bo[b].swapfile = false
    vim.bo[b].filetype = "markdown"
    map(b, { "n", "i" }, keys.send, M.send, "send")
    map(b, "n", keys.send_normal, M.send, "send")
    map(b, { "n", "i" }, keys.abort, M.abort, "stop the agent")
    map(b, "n", keys.close, M.close, "close")
  end
end

local function win_opts(w)
  local o = vim.wo[w]
  o.number, o.relativenumber, o.signcolumn, o.foldcolumn = false, false, "no", "0"
  o.wrap, o.linebreak, o.spell, o.list, o.cursorline = true, true, false, false, false
  o.winfixwidth = true
end

local function open_windows()
  local c = cfg()
  local width = c.width or 0.38
  if width < 1 then
    width = math.floor(vim.o.columns * width)
  end
  local prev = api.nvim_get_current_win()
  vim.cmd((c.position == "left" and "topleft" or "botright") .. " vsplit")
  S.chat_win = api.nvim_get_current_win()
  api.nvim_win_set_buf(S.chat_win, S.chat_buf)
  api.nvim_win_set_width(S.chat_win, math.max(30, width))
  win_opts(S.chat_win)
  vim.cmd("belowright split")
  S.input_win = api.nvim_get_current_win()
  api.nvim_win_set_buf(S.input_win, S.input_buf)
  api.nvim_win_set_height(S.input_win, c.input_height or 5)
  win_opts(S.input_win)
  vim.wo[S.input_win].winfixheight = true
  local k = c.keys or {}
  local hint = (" prompt · %s send · %s stop · %s close"):format(k.send or "-", k.abort or "-", k.close or "-"):gsub("%%", "%%%%")
  vim.wo[S.input_win].winbar = hint
  update_winbar()
  -- one window closed (:q) -> close the other too and stop streaming
  local aug = api.nvim_create_augroup("RynoChatWin", { clear = true })
  api.nvim_create_autocmd("WinClosed", {
    group = aug,
    callback = function(ev)
      local w = tonumber(ev.match)
      if w == S.chat_win or w == S.input_win then
        vim.schedule(M.close)
      end
    end,
  })
  if c.focus == false then
    api.nvim_set_current_win(prev)
  else
    focus_input(c.start_insert ~= false)
  end
end

--- Open the sidebar for connection `c` (or focus it if it's already open for that agent).
function M.open(c)
  if S.pid ~= c.desc.pid then
    S.items, S.index, S.counts = {}, {}, {}
    S.busy, S.model, S.mode = false, nil, nil
  end
  S.pid, S.conn, S.connected = c.desc.pid, c, true
  ensure_bufs()
  if M.is_open() then
    subscribe()
    return focus_input(cfg().start_insert ~= false)
  end
  open_windows()
  subscribe()
  dirty(1)
end

-- ── spawning an agent (no agent running for this cwd) ──

-- buf/job: a hidden Neovim terminal; rex: a Rex pane (block = its id once `rex` answered).
-- error: why it could not start or stopped (shown by the caller's wait loop).
local spawned = nil ---@type {buf?: integer, job?: integer, rex?: boolean, block?: string, cwd: string, exited?: integer, error?: string}|nil

local function plugin_root()
  return vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")
end

--- Is the ryno extension installed where pi loads it by itself (global or project extensions)?
local function extension_installed(cwd)
  local agent_dir = vim.env.PI_CODING_AGENT_DIR or ((vim.env.HOME or "~") .. "/.pi/agent")
  for _, base in ipairs({ agent_dir .. "/extensions", cwd .. "/.pi/extensions" }) do
    for _, name in ipairs({ "ryno.ts", "ryno" }) do
      if uv.fs_stat(base .. "/" .. name) then
        return true
      end
    end
  end
  return false
end

--- The command that starts an agent: chat.spawn.cmd (default pi), plus `-e <this repo>/extension/ryno.ts`
--- when the extension isn't installed (it must be loaded, or there is nothing to connect to).
function M.spawn_cmd(cwd)
  local s = cfg().spawn or {}
  local cmd = vim.deepcopy(s.cmd or { "pi" })
  if type(cmd) == "string" then
    cmd = { cmd }
  end
  if s.load_extension ~= false and not extension_installed(cwd) then
    vim.list_extend(cmd, { "-e", plugin_root() .. "/extension/ryno.ts" })
  end
  return cmd
end

local function rex_cmd()
  local c = ((cfg().spawn or {}).rex or {}).cmd or "rex"
  return type(c) == "string" and { c } or vim.deepcopy(c)
end

--- Should the agent start in a Rex pane? spawn.via: "rex", "terminal", or "auto" (Rex when Neovim
--- itself runs in Rex: $REX_BLOCK is set and rex is on PATH).
function M.via_rex()
  local via = (cfg().spawn or {}).via or "auto"
  if via == "terminal" then
    return false
  end
  local usable = vim.fn.executable(rex_cmd()[1]) == 1
  if via == "rex" then
    return usable
  end
  return usable and (vim.env.REX_BLOCK or "") ~= ""
end

--- Started and, as far as we know, still running. (A Rex pane's exit isn't watched; the caller's
--- wait loop times out instead.)
function M.spawned_running()
  if not spawned or spawned.exited ~= nil then
    return false
  end
  return spawned.rex or valid_buf(spawned.buf)
end

function M.spawned_error()
  return spawned and spawned.error
end

--- Start the agent in a Rex pane beside this Neovim (or a new tab), without taking focus.
local function spawn_rex(cwd, cmd)
  local s = cfg().spawn or {}
  local r = s.rex or {}
  local args = rex_cmd()
  if r.placement == "tab" then
    vim.list_extend(args, { "run" })
  else
    vim.list_extend(args, { "split", "--split", r.split or "right", "--ratio", tostring(r.ratio or 40) })
    if (vim.env.REX_BLOCK or "") ~= "" then
      vim.list_extend(args, { "-b", vim.env.REX_BLOCK }) -- beside this nvim, not whatever has focus
    end
  end
  vim.list_extend(args, { "--label", r.label or "agent", "-c", cwd, "--focus=" .. tostring(r.focus == true), "--json" })
  local env = vim.deepcopy(s.env or {})
  if vim.env.RYNO_DIR and env.RYNO_DIR == nil then
    env.RYNO_DIR = vim.env.RYNO_DIR -- Rex panes start from the login environment: keep our discovery dir
  end
  for k, v in pairs(env) do
    vim.list_extend(args, { "--env", k .. "=" .. tostring(v) })
  end
  args[#args + 1] = "--"
  vim.list_extend(args, cmd)
  local me = { rex = true, cwd = cwd }
  spawned = me
  local ok, err = pcall(vim.system, args, { text = true }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        me.exited = res.code
        me.error = "rex failed: " .. vim.trim((res.stderr or "") ~= "" and res.stderr or (res.stdout or ""))
        return
      end
      local okj, out = pcall(vim.json.decode, res.stdout or "")
      me.block = okj and type(out) == "table" and type(out.block_ids) == "table" and out.block_ids[1] or nil
    end)
  end)
  if not ok then
    spawned = nil
    notify("could not run rex: " .. tostring(err), vim.log.levels.ERROR)
    return false
  end
  return true
end

--- Start an agent in `cwd`: in a Rex pane (see via_rex) or a hidden terminal buffer. Returns false
--- when it could not start. A still-running hidden terminal is reused.
function M.spawn(cwd)
  if M.spawned_running() and not spawned.rex then
    return true
  end
  local cmd = M.spawn_cmd(cwd)
  if M.via_rex() then
    return spawn_rex(cwd, cmd)
  end
  if vim.fn.executable(cmd[1]) ~= 1 then
    notify(("can't start an agent: %s is not executable (set chat.spawn.cmd)"):format(cmd[1]), vim.log.levels.ERROR)
    return false
  end
  local buf = api.nvim_create_buf(false, true)
  local s = cfg().spawn or {}
  local me = {}
  local opts = {
    cwd = cwd,
    env = s.env,
    on_exit = function(_, code)
      vim.schedule(function()
        me.exited = code
        if spawned == me then
          notify(("the agent started by :RynoChat exited (%d)"):format(code), code ~= 0 and vim.log.levels.WARN or nil)
        end
      end)
    end,
  }
  local ok, job = pcall(api.nvim_buf_call, buf, function()
    if vim.fn.has("nvim-0.11") == 1 then
      opts.term = true
      return vim.fn.jobstart(cmd, opts)
    end
    return vim.fn.termopen(cmd, opts)
  end)
  if not ok or type(job) ~= "number" or job <= 0 then
    pcall(api.nvim_buf_delete, buf, { force = true })
    notify("could not start the agent: " .. tostring(job), vim.log.levels.ERROR)
    return false
  end
  vim.bo[buf].bufhidden = "hide"
  pcall(api.nvim_buf_set_name, buf, "ryno://agent")
  me.buf, me.job, me.cwd = buf, job, cwd
  spawned = me
  return true
end

--- Show/hide the terminal of the agent :RynoChat started (its full TUI: slash commands, /model...).
--- For a Rex pane: focus it.
function M.terminal(show)
  if spawned and spawned.rex then
    if not spawned.block then
      return notify(spawned.error or "the agent's Rex pane isn't ready yet", vim.log.levels.WARN)
    end
    local args = rex_cmd()
    vim.list_extend(args, { "focus", spawned.block })
    pcall(vim.system, args, { text = true }, function(res)
      if res.code ~= 0 then
        vim.schedule(function()
          notify("could not focus the agent's Rex pane: " .. vim.trim(res.stderr or ""), vim.log.levels.WARN)
        end)
      end
    end)
    return
  end
  if not (spawned and valid_buf(spawned.buf)) then
    return notify("no agent was started from Neovim; its UI is in the terminal where it runs", vim.log.levels.WARN)
  end
  for _, w in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_get_buf(w) == spawned.buf then
      if show then
        return api.nvim_set_current_win(w)
      end
      return pcall(api.nvim_win_close, w, false)
    end
  end
  vim.cmd("botright split")
  api.nvim_win_set_buf(0, spawned.buf)
  api.nvim_win_set_height(0, math.max(10, math.floor(vim.o.lines * 0.4)))
  if spawned.exited == nil then
    vim.cmd("startinsert")
  end
end

--- For tests.
function M._spawned()
  return spawned
end
function M._spawned_job()
  return spawned and spawned.job
end
function M._state()
  return S
end
function M._render()
  if S.timer then
    S.timer:stop()
  end
  render_now()
end

return M
