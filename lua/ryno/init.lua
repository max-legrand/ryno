local client = require("ryno.client")
local review = require("ryno.review")

local M = {}

local defaults = {
  auto_connect = true, -- poll for an agent whose cwd matches ours and connect
  poll_ms = 3000,
  match_cwd = true, -- only auto-connect to agents running in (a parent/child of) our cwd
  auto_accept = false, -- accept everything without review (toggle with :RynoAuto)
  focus = true, -- jump to the reviewed window
  focus_pane = true, -- in Rex, focus this nvim's pane when a review opens (only within the active tab)
  open = "current", -- where the review opens: "current" window, "split", "vsplit", or a new "tab"
  review_in_file = false, -- preview in the loaded, unmodified file buffer instead of a .ryno preview buffer
  -- "unified": removed and added lines in one buffer; "split": original | proposed in native diff mode.
  -- Switch during a review with keys.layout.
  layout = "unified",
  -- Pair mode (/ryno-mode pair): agent edits land directly in your buffers. save = write them to disk
  -- right away (buffers holding your own unsaved changes always ask first); false = leave them unsaved.
  pair = { save = true },
  ask_reason = false, -- prompt for a reason when rejecting everything
  -- After deciding the last hunk one by one, wait for keys.send instead of sending right away
  -- (accept all / reject all always send immediately).
  confirm_send = false,
  -- merge hunks separated by at most this many unchanged lines when both are at least twice that size,
  -- so a rewritten block reads as one old block then one new block (0 = never merge)
  merge_gap = 3,
  -- Lines that only changed indentation (a block wrapped in `with lock():`, `if`, `try`...) are not shown
  -- as removed + added: the old copy is hidden and the new line keeps its normal background, with an
  -- indent sign and only the added/removed indentation tinted. false = show them like any other change.
  fold_reindent = true,
  unified_line_numbers = true,
  unified_folds = true,
  unified_style = "classic", -- or "pierre"
  -- Don't auto-connect nvims that were opened as a throwaway $EDITOR (`jj desc`, `git commit`, rebase
  -- todo...), so they never steal a review. Decided once from the files nvim was started with.
  -- Manual :RynoConnect / :RynoLink still work. Also off when $RYNO_DISABLE is set.
  exclude_filetypes = { "jjdescription", "gitcommit", "gitrebase" },
  exclude_patterns = { "%.jjdescription$", "COMMIT_EDITMSG$", "MERGE_MSG$", "TAG_EDITMSG$", "git%-rebase%-todo$", "/pi%-editor%-", "rex%-scrollback%.txt$", "command%-line%.fish$" }, -- Lua patterns on the full path
  exclude = nil, -- optional function() -> boolean for custom rules (true = don't auto-connect)
  hl = {}, -- override highlight groups, e.g. { RynoAdd = { bg = "#223322" }, RynoAddText = { bg = "#335533" } }
  -- Buffer-local while visiting files with review comments. Set a key to false to disable it.
  -- Chat sidebar (:RynoChat): a live mirror of the agent's conversation with a prompt box.
  chat = {
    position = "right", -- or "left"
    width = 0.38, -- fraction of the screen (< 1) or columns
    input_height = 5,
    thinking = false, -- show the model's thinking text (dimmed) instead of a "…thinking" line
    focus = true, -- jump to the prompt box when the sidebar opens
    start_insert = true,
    keys = {
      send = "<C-s>", -- prompt box, normal + insert
      send_normal = "<CR>", -- prompt box, normal mode
      abort = "<C-c>", -- stop the agent's current run
      close = "q",
      focus_input = "i", -- in the transcript: jump to the prompt box
      terminal = "T", -- in the transcript: show/hide the terminal of an agent :RynoChat started
    },
    -- No agent for this cwd: offer to start one in a hidden terminal (:RynoChatTerm shows its TUI).
    spawn = {
      enabled = true,
      confirm = true, -- ask first
      cmd = { "pi" }, -- e.g. { "pi", "--model", "sonnet" }
      env = nil, -- e.g. { RYNO_MODE = "pair" }
      load_extension = true, -- add `-e <ryno>/extension/ryno.ts` when ryno isn't installed in pi
      timeout_ms = 30000, -- give up waiting for its socket after this long
      -- "auto": a Rex pane when this nvim runs in Rex ($REX_BLOCK), else a hidden terminal;
      -- "rex" or "terminal" to force one.
      via = "auto",
      rex = {
        placement = "split", -- or "tab" (rex run)
        split = "right", -- right | left | above | below, relative to this nvim's pane
        ratio = 40, -- percent of the split for the agent
        focus = false, -- focus the agent's pane when it opens
        label = "agent",
        cmd = "rex", -- or a list, e.g. { "rex", "-S", "host" }
      },
    },
  },
  findings_display = "virtual_text", -- "virtual_text" inline blocks or a scrollable "popup"
  findings_popup_position = "center", -- "center" or "above" the source anchor (falls back below)
  findings_keys = {
    open = "<leader>io",
    next = "]r",
    prev = "[r",
    list = "<leader>if",
    toggle = "<leader>ih",
    hide = "<leader>iH",
    dismiss = "<leader>id",
    clear = "<leader>iD",
  },
  keys = {
    accept = "<leader>ia",
    reject = "<leader>ir",
    accept_all = "<leader>iA",
    reject_all = "<leader>iR",
    next = "]c",
    prev = "[c",
    undo = "<leader>iu",
    comment = "<leader>ic", -- comment on the line under the cursor (visual: the selected lines)
    comment_hunk = "<leader>iC", -- comment on the whole hunk and reject it
    send = "<leader>is", -- send the decision (with confirm_send)
    layout = "<leader>il", -- switch between the unified and split layouts
  },
}

M.config = vim.deepcopy(defaults)
M._asks = {} ---@type table<string, string>  :RynoAsk id -> location, until the agent acknowledges it
local ask_ns = vim.api.nvim_create_namespace("ryno_ask")
local conns = {} ---@type table<integer, RynoConn>  pid -> connection (one per matching agent)
M._conns = conns
local links = {} ---@type table<integer, boolean>  pids this nvim was manually linked to (exclusive when non-empty)
local ignored = {} ---@type table<integer, number|boolean>  pids explicitly disconnected (pid -> startedAt or true)
local timer
local ready = false
local auto_connect_paused = false
local has_focus = nil -- does nvim's terminal pane have focus (FocusGained/FocusLost)? nil = unknown

local function notify(msg, level)
  vim.notify("ryno: " .. msg, level or vim.log.levels.INFO)
end

local function label(d)
  return ("%s (pid %s) in %s"):format(d.agent or "agent", tostring(d.pid or "?"), vim.fn.fnamemodify(d.cwd or "?", ":~"))
end

local function on_msg(c, msg)
  if msg.type == "hello" then
    c.desc = vim.tbl_extend("force", c.desc, msg)
    notify("connected to " .. label(c.desc))
  elseif msg.type == "findings" then
    local ok, err = pcall(require("ryno.findings").show, c.desc.pid, msg.findings or {}, M.config)
    if not ok then notify("could not display review comments: " .. tostring(err), vim.log.levels.ERROR) end
  elseif msg.type == "review" then
    if M.config.auto_accept then
      c.send({ type = "decision", id = msg.id, action = "accept" })
    else
      msg._send, msg._conn = c.send, c -- decisions go back to the agent that asked
      review.enqueue(msg)
    end
  elseif msg.type == "chat" then
    require("ryno.chat").handle(c, msg)
  elseif msg.type == "ask_result" then
    if package.loaded["ryno.chat"] and require("ryno.chat").on_ask_result(msg) then
      return
    end
    local pending = M._asks[msg.id]
    M._asks[msg.id] = nil
    if pending then
      if msg.ok then
        notify("sent to " .. label(c.desc) .. " (" .. pending .. ")")
      else
        notify("the agent could not take the prompt: " .. tostring(msg.error), vim.log.levels.ERROR)
      end
    end
  elseif msg.type == "apply" or msg.type == "buffer" or msg.type == "pair_state" then
    require("ryno.pair").handle(c, msg, M.config)
  elseif msg.type == "resolved" then
    review.drop(msg.id)
  elseif msg.type == "applied" then
    review.on_applied(msg.id, msg.path)
  end
end

--- Tell the agent(s) which files we have open and whether the user is active here, so that with
--- several nvim instances each review goes to the right one (see pickEditors in extension/ryno.ts).
local function state_msg(active)
  local files, seen, modified = {}, {}, {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.bo[b].buftype == "" then
      local name = vim.api.nvim_buf_get_name(b)
      if name ~= "" then
        name = (vim.uv or vim.loop).fs_realpath(name) or name
        if not seen[name] and #files < 500 then
          seen[name] = true
          files[#files + 1] = name
        end
        if vim.bo[b].modified and #modified < 500 then
          modified[#modified + 1] = name -- pair mode: the agent reads these from the buffer, not disk
        end
      end
    end
  end
  return { type = "editor", cwd = vim.fn.getcwd(), files = files, modified = modified, active = active or nil, linked = next(links) ~= nil, focused = has_focus }
end

local function send_state(active)
  if next(conns) == nil then
    return
  end
  local msg = state_msg(active)
  for _, c in pairs(conns) do
    c.send(msg)
  end
end

---@param desc table
function M.connect_to(desc)
  ignored[desc.pid] = nil
  if conns[desc.pid] then
    return
  end
  local c
  c = client.connect(desc, function(m)
    if conns[desc.pid] == c then
      on_msg(c, m)
    end
  end, function(err)
    if conns[desc.pid] ~= c then
      return
    end
    conns[desc.pid] = nil
    review.drop_conn(c)
    require("ryno.findings").clear(c.desc.pid)
    if package.loaded["ryno.chat"] then
      require("ryno.chat").on_close(c)
    end
    notify(("disconnected from %s%s"):format(label(c.desc), err and (": " .. tostring(err)) or ""), err and vim.log.levels.WARN or nil)
  end, function()
    if conns[desc.pid] == c then
      c.send(state_msg(false))
      if package.loaded["ryno.chat"] then
        require("ryno.chat").on_open(c)
      end
    end
  end)
  conns[desc.pid] = c
end

--- Connect to every agent whose cwd matches ours (or, with `pick`, choose one from all agents).
---@return boolean found
function M.connect(pick, automatic)
  if not automatic then
    auto_connect_paused = false
    if not pick then
      ignored = {}
    end
  end
  local cwd = (M.config.match_cwd and not pick) and vim.fn.getcwd() or nil
  local found = client.discover(cwd)
  if next(links) or (automatic and next(ignored)) then
    -- manually linked: only talk to the linked sessions; forget links/ignores for sessions that are gone
    local live = {}
    for _, d in ipairs(client.discover(nil)) do
      live[d.pid] = true
    end
    for pid in pairs(links) do
      if not live[pid] then
        links[pid] = nil
      end
    end
    for pid in pairs(ignored) do
      if not live[pid] then
        ignored[pid] = nil
      end
    end
    if next(links) and not pick then
      found = vim.tbl_filter(function(d)
        return links[d.pid]
      end, client.discover(nil))
    end
  end
  -- An agent that restarted its extension (/new, /resume, /reload) keeps its pid but gets a fresh
  -- socket; our connection then points at an orphan. Drop it so it is re-established below.
  for _, d in ipairs(found) do
    local c = conns[d.pid]
    if c and c.desc.startedAt and d.startedAt and c.desc.startedAt ~= d.startedAt then
      conns[d.pid] = nil
      review.drop_conn(c)
      c.close()
    end
  end
  local list = vim.tbl_filter(function(d)
    if conns[d.pid] then
      return false
    end
    if automatic and ignored[d.pid] then
      if ignored[d.pid] == true or not d.startedAt or ignored[d.pid] == d.startedAt then
        return false
      end
      ignored[d.pid] = nil
    end
    return true
  end, found)
  if #list == 0 then
    return next(conns) ~= nil
  end
  if pick then
    vim.ui.select(list, { prompt = "ryno: agent", format_item = label }, function(d)
      if d then
        M.connect_to(d)
      end
    end)
  else
    for _, d in ipairs(list) do
      M.connect_to(d)
    end
  end
  return true
end

--- Pin this nvim to a pi/prime-agent session, whatever its cwd: reviews from that session go here
--- first, and this nvim stops auto-connecting to other sessions. Undo with unlink().
---@param pid integer|nil  skip the picker
function M.link(pid)
  local function apply(d)
    links[d.pid] = true
    -- exclusive: drop connections to everything else
    for p, c in pairs(conns) do
      if not links[p] then
        conns[p] = nil
        review.drop_conn(c)
        c.close()
      end
    end
    local c = conns[d.pid]
    if c and c.desc.startedAt and d.startedAt and c.desc.startedAt ~= d.startedAt then
      conns[d.pid] = nil
      review.drop_conn(c)
      c.close()
    end
    send_state(false) -- tell already-connected sessions we're linked (a fresh connection sends its own)
    M.connect_to(d)
    notify("linked to " .. label(d))
  end
  local list = client.discover(nil)
  if pid then
    for _, d in ipairs(list) do
      if d.pid == pid then
        return apply(d)
      end
    end
    return notify("no agent with pid " .. tostring(pid), vim.log.levels.WARN)
  end
  if #list == 0 then
    return notify("no agents found in " .. client.runtime_dir(), vim.log.levels.WARN)
  end
  vim.ui.select(list, {
    prompt = "ryno: link this nvim to",
    format_item = function(d)
      return label(d) .. (links[d.pid] and "  [linked]" or "") .. (d.sessionId and d.sessionId ~= "" and ("  " .. d.sessionId:sub(1, 8)) or "")
    end,
  }, function(d)
    if d then
      apply(d)
    end
  end)
end

--- Remove manual links and go back to cwd-based auto-connect.
function M.unlink()
  if next(links) == nil then
    return notify("not linked")
  end
  links = {}
  send_state(false)
  notify("unlinked; auto-connecting by cwd again")
  M.connect(false)
end

--- Disconnect from all agents, or from a specific one (`target = true` to pick, or a pid).
---@param target boolean|integer|nil
function M.disconnect(target)
  if target == nil then
    auto_connect_paused = true
    ignored = {}
    for _, c in pairs(conns) do
      c.close()
    end
    return
  end
  local function disconnect_one(pid)
    local c = conns[pid]
    if not c then
      notify("not connected to pid " .. tostring(pid), vim.log.levels.WARN)
      return
    end
    ignored[pid] = c.desc.startedAt or true
    links[pid] = nil
    c.close()
  end
  if type(target) == "number" then
    return disconnect_one(target)
  end
  if next(conns) == nil then
    return notify("not connected")
  end
  local list = {}
  for _, c in pairs(conns) do
    list[#list + 1] = c.desc
  end
  table.sort(list, function(x, y)
    return (x.startedAt or 0) > (y.startedAt or 0)
  end)
  vim.ui.select(list, {
    prompt = "ryno: disconnect from",
    format_item = function(d)
      return label(d) .. (links[d.pid] and "  [linked]" or "") .. (d.sessionId and d.sessionId ~= "" and ("  " .. d.sessionId:sub(1, 8)) or "")
    end,
  }, function(d)
    if d then
      disconnect_one(d.pid)
    end
  end)
end

function M.connected()
  return next(conns) ~= nil
end

local function highlight_ask(buf, l1, l2)
  local hl = (M.config.hl or {}).RynoAskSelection
  vim.api.nvim_set_hl(0, "RynoAskSelection", hl or { link = "Visual" })
  vim.api.nvim_buf_clear_namespace(buf, ask_ns, 0, -1)
  local count = vim.api.nvim_buf_line_count(buf)
  local first = math.max(1, math.min(l1, count))
  local last = math.max(first, math.min(l2, count))
  for row = first - 1, last - 1 do
    vim.api.nvim_buf_set_extmark(buf, ask_ns, row, 0, {
      line_hl_group = "RynoAskSelection",
      priority = 200,
    })
  end
end

local function clear_ask_highlight(buf)
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_clear_namespace(buf, ask_ns, 0, -1)
  end
end

--- Floating multi-line prompt for :RynoAsk, placed away from the highlighted lines when room permits.
local function open_ask_prompt(src_win, src_buf, l1, l2, title, on_submit)
  local api = vim.api
  local max_w = math.max(20, vim.o.columns - 4)
  local width = math.min(90, math.max(56, math.floor(vim.o.columns * 0.6)), max_w)
  local usable_bottom = math.max(6, vim.o.lines - vim.o.cmdheight - 1)
  local height = math.min(12, math.max(6, math.floor(vim.o.lines * 0.25)), math.max(4, usable_bottom - 3))

  local win_pos = api.nvim_win_get_position(src_win)
  local win_w = api.nvim_win_get_width(src_win)
  local col = math.floor(win_pos[2] + (win_w - width - 2) / 2)
  col = math.max(0, math.min(col, math.max(0, vim.o.columns - width - 2)))

  local top_pos = vim.fn.screenpos(src_win, l1, 1)
  local bot_pos = vim.fn.screenpos(src_win, l2, 1)
  local sel_top = top_pos.row > 0 and top_pos.row or nil
  local sel_bot = bot_pos.row > 0 and bot_pos.row or sel_top
  if not sel_top and sel_bot then
    sel_top = win_pos[1] + 1
  end
  if sel_top and bot_pos.row == 0 then
    sel_bot = win_pos[1] + api.nvim_win_get_height(src_win)
  end

  local row
  if sel_top and sel_bot then
    local above = sel_top - 1
    local below = usable_bottom - sel_bot
    if below >= height + 2 then
      row = sel_bot
    elseif above >= height + 2 then
      row = sel_top - 1 - (height + 2)
    elseif below >= 6 or above >= 6 then
      if below >= above then
        height = math.min(height, below - 2)
        row = sel_bot
      else
        height = math.min(height, above - 2)
        row = sel_top - 1 - (height + 2)
      end
    end
  end
  if not row then
    row = math.floor((usable_bottom - height - 2) / 2)
  end
  row = math.max(0, math.min(row, math.max(0, usable_bottom - height - 2)))

  local pbuf = api.nvim_create_buf(false, true)
  vim.bo[pbuf].buftype = "nofile"
  vim.bo[pbuf].bufhidden = "wipe"
  vim.bo[pbuf].swapfile = false
  vim.bo[pbuf].filetype = "markdown"

  local win = api.nvim_open_win(pbuf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = row,
    col = col,
    style = "minimal",
    border = "rounded",
    title = title,
    title_pos = "left",
    footer = " <C-s> / <CR> send · <Esc> / q cancel ",
    footer_pos = "right",
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].winhighlight = "Normal:Normal,FloatBorder:FloatBorder"
  vim.cmd("startinsert")

  local closed = false
  local function finish(submit)
    if closed then
      return
    end
    closed = true
    local text
    if submit and api.nvim_buf_is_valid(pbuf) then
      text = table.concat(api.nvim_buf_get_lines(pbuf, 0, -1, false), "\n")
    end
    vim.cmd("stopinsert")
    if api.nvim_win_is_valid(win) then
      api.nvim_win_close(win, true)
    end
    clear_ask_highlight(src_buf)
    if api.nvim_win_is_valid(src_win) then
      api.nvim_set_current_win(src_win)
    end
    if submit and text ~= nil then
      on_submit(text)
    end
  end
  api.nvim_create_autocmd({ "BufWipeout", "WinClosed" }, {
    buffer = pbuf,
    once = true,
    callback = function()
      clear_ask_highlight(src_buf)
    end,
  })
  vim.keymap.set({ "n", "i" }, "<C-s>", function() finish(true) end, { buffer = pbuf, nowait = true, silent = true })
  vim.keymap.set("n", "<CR>", function() finish(true) end, { buffer = pbuf, nowait = true, silent = true })
  vim.keymap.set("n", "<Esc>", function() finish(false) end, { buffer = pbuf, nowait = true, silent = true })
  vim.keymap.set("n", "q", function() finish(false) end, { buffer = pbuf, nowait = true, silent = true })
  vim.keymap.set({ "n", "i" }, "<C-c>", function() finish(false) end, { buffer = pbuf, nowait = true, silent = true })
end

--- Send a prompt about lines l1..l2 of the current buffer to an agent, as a user message.
--- Without `prompt`, open a floating comment box while highlighting the selected lines.
--- With several agents connected, linked ones win, else pick.
---@param l1 integer
---@param l2 integer
---@param prompt string|nil
function M.ask(l1, l2, prompt)
  local list = {}
  for pid, c in pairs(conns) do
    if next(links) == nil or links[pid] then
      list[#list + 1] = c
    end
  end
  if #list == 0 then
    return notify("not connected to an agent", vim.log.levels.WARN)
  end
  if l1 > l2 then
    l1, l2 = l2, l1
  end
  local win = vim.api.nvim_get_current_win()
  local b = vim.api.nvim_get_current_buf()
  local name = vim.api.nvim_buf_get_name(b)
  local lines = vim.api.nvim_buf_get_lines(b, l1 - 1, l2, false)
  local where = ("%s:%d%s"):format(name ~= "" and vim.fn.fnamemodify(name, ":~:.") or "[No Name]", l1, l2 ~= l1 and ("-" .. l2) or "")
  local function send(c, text)
    if not text or text:match("^%s*$") then
      return notify("empty prompt, nothing sent")
    end
    local id = tostring(vim.fn.rand()) .. tostring((vim.uv or vim.loop).hrtime())
    M._asks[id] = where
    vim.defer_fn(function()
      if M._asks[id] then
        M._asks[id] = nil
        notify("no answer from " .. label(c.desc) .. "; it may be running an older ryno extension: /reload it in pi", vim.log.levels.WARN)
      end
    end, 2000)
    c.send({
      type = "ask",
      id = id,
      prompt = text,
      path = name ~= "" and ((vim.uv or vim.loop).fs_realpath(name) or name) or nil,
      start_line = l1,
      end_line = l2,
      filetype = vim.bo[b].filetype,
      text = table.concat(lines, "\n"),
      modified = vim.bo[b].modified,
    })
  end
  local function with(c)
    if prompt and prompt ~= "" then
      clear_ask_highlight(b)
      return send(c, prompt)
    end
    highlight_ask(b, l1, l2)
    local title = (" Ask %s (%s) "):format(c.desc.agent or "agent", where)
    open_ask_prompt(win, b, l1, l2, title, function(text)
      send(c, text)
    end)
  end
  if #list == 1 then
    return with(list[1])
  end
  highlight_ask(b, l1, l2)
  vim.ui.select(list, { prompt = "ryno: ask which agent", format_item = function(c) return label(c.desc) end }, function(c)
    if c then
      with(c)
    else
      clear_ask_highlight(b)
    end
  end)
end

--- Open (or focus) the chat sidebar. With several agents connected, linked ones win, else pick;
--- `pick` always asks. `toggle` closes it when it's already open.
---@param opts {pick?: boolean, toggle?: boolean}|nil
function M.chat(opts)
  opts = opts or {}
  local chat = require("ryno.chat")
  if opts.toggle and not opts.pick and chat.is_open() then
    return chat.close()
  end
  local list = {}
  for pid, c in pairs(conns) do
    if (next(links) == nil or links[pid]) and c.desc.chat ~= false then
      list[#list + 1] = c
    end
  end
  if #list == 0 and next(conns) == nil and not opts._retried then
    -- Not connected (auto-connect paused by :RynoDisconnect, or the plugin was reloaded): try once
    -- like :RynoConnect, then look again when the socket has had a moment to open.
    if M.connect(false) then
      return vim.defer_fn(function()
        M.chat(vim.tbl_extend("force", opts, { _retried = true, toggle = false }))
      end, 300)
    end
  end
  if #list == 0 and next(conns) == nil and not opts._spawned then
    local sp = M.config.chat.spawn or {}
    if sp.enabled ~= false then
      return M.spawn_for_chat(opts)
    end
  end
  if #list == 0 then
    return notify(next(conns) and "the connected agent can't stream its chat (pi only)"
      or ("not connected to an agent (none found for %s; :RynoConnect picks any, :RynoStatus shows details)"):format(vim.fn.getcwd()), vim.log.levels.WARN)
  end
  table.sort(list, function(x, y)
    return (x.desc.startedAt or 0) > (y.desc.startedAt or 0)
  end)
  if not opts.pick then
    local cur = chat._state().pid
    for _, c in ipairs(list) do
      if c.desc.pid == cur then
        return chat.open(c)
      end
    end
    if #list == 1 then
      return chat.open(list[1])
    end
  end
  vim.ui.select(list, { prompt = "ryno: chat with", format_item = function(c) return label(c.desc) end }, function(c)
    if c then
      chat.open(c)
    end
  end)
end

local spawn_waiting = false

--- No agent here: start one (after asking) in a Rex pane or a hidden terminal, wait for its socket,
--- then open the chat.
function M.spawn_for_chat(opts)
  if spawn_waiting then
    return notify("the agent is still starting")
  end
  local chat = require("ryno.chat")
  local sp = M.config.chat.spawn or {}
  local cwd = vim.fn.getcwd()
  local function go()
    local known = {}
    for _, d in ipairs(client.discover(nil)) do
      known[d.pid] = true
    end
    local rex = chat.via_rex()
    if not chat.spawn(cwd) then
      return
    end
    notify("starting " .. table.concat(chat.spawn_cmd(cwd), " ") .. " in " .. vim.fn.fnamemodify(cwd, ":~") .. (rex and " (Rex pane)" or "") .. "…")
    local uv = vim.uv or vim.loop
    local started, shown = uv.now(), false
    local t = uv.new_timer()
    spawn_waiting = true
    local function done()
      spawn_waiting = false
      if not t:is_closing() then
        t:stop()
        t:close()
      end
    end
    t:start(250, 250, vim.schedule_wrap(function()
      if t:is_closing() then
        return
      end
      for _, d in ipairs(client.discover(cwd)) do
        if not known[d.pid] then
          done()
          auto_connect_paused = false
          M.connect_to(d)
          vim.defer_fn(function()
            M.chat(vim.tbl_extend("force", opts, { _retried = true, _spawned = true, toggle = false }))
          end, 300)
          return
        end
      end
      if not chat.spawned_running() then
        done()
        return notify(chat.spawned_error() or "the agent exited before it was ready; :RynoChatTerm shows its output", vim.log.levels.ERROR)
      end
      local waited = uv.now() - started
      if not shown and waited > 5000 then
        -- probably waiting for input (a trust prompt, a login...): let the user see it
        shown = true
        chat.terminal(true)
        notify("the agent is still starting; answer any prompt in its " .. (rex and "Rex pane" or "terminal"))
      end
      if waited > (sp.timeout_ms or 30000) then
        done()
        notify("the agent started but never opened its ryno socket (is the extension loaded?); :RynoChatTerm shows it", vim.log.levels.WARN)
      end
    end))
  end
  if chat.spawned_running() and not chat.via_rex() then
    return go() -- our hidden terminal is still running; just wait for it again
  end
  if sp.confirm == false then
    return go()
  end
  vim.ui.select({ "Start " .. table.concat(chat.spawn_cmd(cwd), " "), "Cancel" }, {
    prompt = "ryno: no agent for " .. vim.fn.fnamemodify(cwd, ":~") .. ". Start one here?",
  }, function(_, idx)
    if idx == 1 then
      go()
    end
  end)
end

function M.toggle_auto()
  M.config.auto_accept = not M.config.auto_accept
  notify("auto-accept " .. (M.config.auto_accept and "ON" or "off"), M.config.auto_accept and vim.log.levels.WARN or nil)
end

--- For statuslines.
function M.status()
  local n = vim.tbl_count(conns)
  if n == 0 then
    return ""
  end
  local p = review.pending_count()
  return "ryno" .. (next(links) and "⚭" or "") .. (M.config.auto_accept and "!" or "") .. (n > 1 and ("×" .. n) or "") .. (p > 0 and (" " .. p) or "")
end

function M.info()
  local lines = {}
  for _, c in pairs(conns) do
    lines[#lines + 1] = "  connected: " .. label(c.desc) .. (links[c.desc.pid] and " [linked]" or "")
  end
  if #lines == 0 then
    local list = client.discover(nil)
    lines[1] = "not connected"
    if #list == 0 then
      lines[2] = "  no agents found in " .. client.runtime_dir() .. " (is the extension loaded?)"
    else
      for _, d in ipairs(list) do
        lines[#lines + 1] = "  available (cwd doesn't match? try :RynoConnect!): " .. label(d)
      end
    end
  end
  lines[#lines + 1] = ("  %d review(s) pending%s"):format(review.pending_count(), M.config.auto_accept and "; AUTO-ACCEPT" or "")
  notify(table.concat(lines, "\n"))
end

local excluded_cache
--- True if this nvim looks like a throwaway $EDITOR session (see `exclude_*` options). Cached.
function M.excluded()
  if excluded_cache ~= nil then
    return excluded_cache
  end
  local function compute()
    if (vim.env.RYNO_DISABLE or "") ~= "" then
      return true
    end
    local cfg = M.config
    for _, arg in ipairs(vim.fn.argv()) do
      local p = vim.fn.fnamemodify(arg, ":p")
      for _, pat in ipairs(cfg.exclude_patterns or {}) do
        if p:find(pat) then
          return true
        end
      end
    end
    local fts = {}
    for _, ft in ipairs(cfg.exclude_filetypes or {}) do
      fts[ft] = true
    end
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(b) and fts[vim.bo[b].filetype] then
        return true
      end
    end
    if cfg.exclude then
      local ok, res = pcall(cfg.exclude)
      return ok and res and true or false
    end
    return false
  end
  excluded_cache = compute()
  return excluded_cache
end

local function poll()
  -- explicit links always win over the exclusion
  if ready and not auto_connect_paused and (next(links) or not M.excluded()) then
    M.connect(false, true) -- picks up agents that started later; already-connected ones are skipped
  end
end

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", defaults, opts or {})
  review.setup(M.config, function() end)
  ready = true
  if M.config.auto_connect and not timer then
    timer = (vim.uv or vim.loop).new_timer()
    timer:start(500, M.config.poll_ms, vim.schedule_wrap(poll))
    vim.api.nvim_create_autocmd("VimLeavePre", { callback = function() M.disconnect() end })
  end
  if not M._state_aug then
    M._state_aug = vim.api.nvim_create_augroup("RynoState", { clear = true })
    -- Throttled: at most one state message per 300ms, sent after the last event.
    local t, dirty_active = (vim.uv or vim.loop).new_timer(), false
    local function ping(active)
      dirty_active = dirty_active or active
      if t:is_active() then
        return
      end
      t:start(300, 0, vim.schedule_wrap(function()
        local a = dirty_active
        dirty_active = false
        send_state(a)
      end))
    end
    -- Focus changes are sent at once: the agent uses them to decide whether to play a sound for a
    -- review (only when you're looking at this tab; Rex covers the others).
    vim.api.nvim_create_autocmd({ "FocusGained", "FocusLost" }, {
      group = M._state_aug,
      callback = function(ev)
        has_focus = ev.event == "FocusGained"
        send_state(has_focus)
      end,
    })
    vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter", "CursorMoved", "InsertEnter" }, {
      group = M._state_aug,
      callback = function() ping(true) end,
    })
    local events = { "BufAdd", "BufDelete", "BufWipeout", "BufReadPost", "DirChanged", "BufWritePost" }
    -- Pair mode needs to know which buffers are unsaved. BufModifiedSet isn't in every build; the
    -- (throttled) text-change events cover the same transitions.
    if vim.fn.exists("##BufModifiedSet") == 1 then
      events[#events + 1] = "BufModifiedSet"
    else
      vim.list_extend(events, { "TextChanged", "TextChangedI" })
    end
    vim.api.nvim_create_autocmd(events, {
      group = M._state_aug,
      callback = function() ping(false) end,
    })
  end
end

-- allow use without calling setup()
review.setup(M.config, function() end)

M.review = review
return M
