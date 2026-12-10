-- Pair mode: the agent's edits land directly in Neovim buffers as undoable changes (no approval diff),
-- the agent reads unsaved buffers, and can ask where the cursor and selection are.
--
-- Messages from the agent (all answered with { type = "reply", id = ... }):
--   apply       { path, relpath, original, proposed, turn }  -> { ok, saved } | { ok = false, reason, declined }
--   buffer      { path }                                      -> { text, modified }   (text nil when not loaded)
--   pair_state  {}                                            -> { file, cursor, selection, modified, open, cwd }
local uv = vim.uv or vim.loop

local M = {}

local ns = vim.api.nvim_create_namespace("ryno-pair")
local turns = {} ---@type table<string, table<integer, {seq: integer, clean: boolean, saved: boolean, new: boolean, path: string, eol: boolean, fixeol: boolean}>>
local order = {} ---@type string[]  turn keys, oldest first
-- buf -> state right after an agent edit left it unsaved. mixed = it also holds the user's unsaved
-- changes (they chose "keep unsaved"), so later agent edits must not save it either.
local agent_tick = {} ---@type table<integer, {tick: integer, mixed: boolean}>

vim.api.nvim_set_hl(0, "RynoPairChange", { default = true, link = "DiffAdd" })

local diff = (vim.text and vim.text.diff) or vim.diff

local function real(p)
  return uv.fs_realpath(p) or p
end

local function notify(msg, level)
  vim.notify("ryno: " .. msg, level or vim.log.levels.INFO)
end

--- Loaded file buffer for `path`, if any.
function M.find_buf(path)
  local r = real(path)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.bo[b].buftype == "" then
      local n = vim.api.nvim_buf_get_name(b)
      if n ~= "" and real(n) == r then
        return b
      end
    end
  end
end

--- Buffer contents the way the agent sees files: LF line endings, trailing newline when the file has one.
function M.text(b)
  local lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
  if #lines == 1 and lines[1] == "" then
    return ""
  end
  local t = table.concat(lines, "\n")
  if vim.bo[b].eol or (vim.bo[b].fixeol and not vim.bo[b].binary) then
    t = t .. "\n"
  end
  return t
end

local function split(text)
  local lines = vim.split(text, "\n", { plain = true })
  local eol = #lines > 1 and lines[#lines] == ""
  if eol then
    lines[#lines] = nil
  end
  return lines, eol
end

--- True when the buffer has unsaved changes that the agent did not make.
local function user_dirty(b)
  local t = agent_tick[b]
  return vim.bo[b].modified and not (t and t.tick == vim.api.nvim_buf_get_changedtick(b))
end

--- The buffer's unsaved state is only agent edits made on top of the user's kept unsaved changes.
local function mixed(b)
  local t = agent_tick[b]
  return vim.bo[b].modified and t and t.tick == vim.api.nvim_buf_get_changedtick(b) and t.mixed
end

local function seq_cur(b)
  return vim.api.nvim_buf_call(b, function()
    return vim.fn.undotree().seq_cur
  end)
end

--- Write without format-on-save hooks (the agent must get exactly what it proposed), then let
--- BufWritePost listeners (LSP, gitsigns...) know.
local function write(b)
  local name = vim.api.nvim_buf_get_name(b)
  vim.fn.mkdir(vim.fn.fnamemodify(name, ":h"), "p")
  vim.api.nvim_buf_call(b, function()
    vim.cmd("silent noautocmd keepalt write!")
  end)
  agent_tick[b] = nil
  pcall(vim.api.nvim_exec_autocmds, "BufWritePost", { buffer = b, modeline = false })
end

--- Replace the buffer text with `new_text` hunk by hunk (marks, folds and the cursor outside the
--- changed lines stay put), as a single undo step. Returns the number of changed lines.
local function apply_text(b, old_text, new_text)
  local new_lines, eol = split(new_text)
  local a = old_text:sub(-1) == "\n" and old_text or (old_text .. "\n")
  local z = new_text:sub(-1) == "\n" and new_text or (new_text .. "\n")
  local hunks = diff(a, z, { result_type = "indices" }) or {}
  vim.bo[b].undolevels = vim.bo[b].undolevels -- undo break: keep this apart from the user's typing
  local changed = {}
  for i = #hunks, 1, -1 do
    local sa, ca, sb, cb = unpack(hunks[i])
    local repl = {}
    for j = sb, sb + cb - 1 do
      repl[#repl + 1] = new_lines[j]
    end
    local first = ca == 0 and sa or sa - 1
    if i < #hunks then
      vim.api.nvim_buf_call(b, function()
        pcall(vim.cmd, "undojoin")
      end)
    end
    vim.api.nvim_buf_set_lines(b, first, first + ca, false, repl)
    if cb > 0 then
      changed[#changed + 1] = { sb, cb }
    end
  end
  if vim.bo[b].eol ~= eol then
    vim.bo[b].eol = eol
    if not eol then
      vim.bo[b].fixeol = false
    end
  end
  local n, count = vim.api.nvim_buf_line_count(b), 0
  for _, h in ipairs(changed) do
    for row = h[1] - 1, math.min(h[1] + h[2] - 2, n - 1) do
      pcall(vim.api.nvim_buf_set_extmark, b, ns, row, 0, { line_hl_group = "RynoPairChange", priority = 50 })
      count = count + 1
    end
  end
  return count
end

local function start_turn(key)
  if turns[key] then
    return turns[key]
  end
  -- A new turn: earlier highlights are old news.
  local prev = order[#order]
  for b in pairs(prev and turns[prev] or {}) do
    if vim.api.nvim_buf_is_valid(b) then
      vim.api.nvim_buf_clear_namespace(b, ns, 0, -1)
    end
  end
  turns[key] = {}
  order[#order + 1] = key
  if #order > 50 then
    turns[table.remove(order, 1)] = nil
  end
  return turns[key]
end

local function handle_apply(c, msg, cfg, reply)
  local path = msg.path
  if type(path) ~= "string" or type(msg.proposed) ~= "string" then
    return reply({ ok = false, reason = "malformed apply request" })
  end
  local b = M.find_buf(path)
  local existed = b ~= nil
  local on_disk = uv.fs_stat(path) ~= nil
  if not b then
    b = vim.fn.bufadd(path)
    vim.fn.bufload(b)
    vim.bo[b].buflisted = true
  end
  if M.text(b) ~= (msg.original or "") then
    return reply({ ok = false, reason = "the buffer changed since you read it (the user may be typing); re-read the file and retry" })
  end
  local rel = msg.relpath or vim.fn.fnamemodify(path, ":~:.")
  local function go(save, with_user)
    local ok, res = pcall(function()
      local turn = start_turn(tostring(c.desc.pid) .. ":" .. tostring(msg.turn or "?"))
      turn[b] = turn[b] or {
        seq = seq_cur(b), clean = not vim.bo[b].modified, saved = false, new = not on_disk, path = path,
        eol = vim.bo[b].eol, fixeol = vim.bo[b].fixeol, -- options are not part of undo history
      }
      local n = apply_text(b, msg.original or "", msg.proposed)
      if save then
        write(b)
        turn[b].saved = true
      else
        agent_tick[b] = { tick = vim.api.nvim_buf_get_changedtick(b), mixed = with_user or false }
      end
      return n
    end)
    if not ok then
      return reply({ ok = false, reason = "editor error: " .. tostring(res) })
    end
    reply({ ok = true, saved = save })
    vim.api.nvim_echo({ { ("ryno: agent edited %s (%d line%s%s)"):format(rel, res, res == 1 and "" or "s", save and "" or ", unsaved"), "Comment" } }, false, {})
  end
  local save = not (cfg.pair and cfg.pair.save == false)
  if existed and user_dirty(b) then
    local keep, both, no = "Apply, keep unsaved", "Apply and save (includes your changes)", "Decline"
    vim.ui.select({ keep, both, no }, { prompt = ("ryno: the agent wants to edit %s, which has your unsaved changes"):format(rel) }, function(choice)
      if choice == keep then
        go(false, true)
      elseif choice == both then
        go(true)
      else
        reply({ ok = false, declined = true, reason = "the user declined because the buffer holds their unsaved changes" })
      end
    end)
  elseif existed and mixed(b) then
    go(false, true) -- the user already chose to keep this buffer unsaved
  else
    go(save)
  end
end

local function selection(b, win)
  local mode = vim.api.nvim_get_mode().mode
  local active = mode:match("^[vV\22]") ~= nil
  local s, e
  if active and vim.api.nvim_get_current_win() == win then
    s, e = vim.fn.getpos("v"), vim.fn.getpos(".")
  else
    s, e = vim.api.nvim_buf_get_mark(b, "<"), vim.api.nvim_buf_get_mark(b, ">")
    s, e = { 0, s[1] }, { 0, e[1] }
  end
  if not s[2] or s[2] < 1 or not e[2] or e[2] < 1 then
    return nil
  end
  local l1, l2 = math.min(s[2], e[2]), math.max(s[2], e[2])
  local lines = vim.api.nvim_buf_get_lines(b, l1 - 1, math.min(l2, l1 + 199), false)
  return { start_line = l1, end_line = l2, active = active, text = table.concat(lines, "\n"), truncated = l2 - l1 + 1 > 200 or nil }
end

local function handle_state(reply)
  local win = vim.api.nvim_get_current_win()
  local b = vim.api.nvim_win_get_buf(win)
  -- Skip floating windows and ryno's own review buffers: report the file the user is working in.
  if vim.bo[b].buftype ~= "" then
    local alt = vim.fn.bufnr("#")
    if alt > 0 and vim.bo[alt].buftype == "" then
      b = alt
      win = vim.fn.bufwinid(alt) ~= -1 and vim.fn.bufwinid(alt) or win
    end
  end
  local name = vim.api.nvim_buf_get_name(b)
  local cursor = vim.api.nvim_win_get_buf(win) == b and vim.api.nvim_win_get_cursor(win) or nil
  local open, modified = {}, {}
  for _, x in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(x) and vim.bo[x].buftype == "" and vim.api.nvim_buf_get_name(x) ~= "" then
      local n = real(vim.api.nvim_buf_get_name(x))
      if #open < 200 then
        open[#open + 1] = n
      end
      if vim.bo[x].modified then
        modified[#modified + 1] = n
      end
    end
  end
  reply({
    cwd = vim.fn.getcwd(),
    file = name ~= "" and real(name) or nil,
    filetype = vim.bo[b].filetype,
    mode = vim.api.nvim_get_mode().mode,
    cursor = cursor and { line = cursor[1], col = cursor[2] + 1 } or nil,
    selection = selection(b, win),
    modified = modified,
    open = open,
  })
end

---@param c RynoConn
function M.handle(c, msg, cfg)
  local function reply(t)
    t.type, t.id = "reply", msg.id
    c.send(t)
  end
  if msg.type == "apply" then
    handle_apply(c, msg, cfg, reply)
  elseif msg.type == "buffer" then
    local b = type(msg.path) == "string" and M.find_buf(msg.path) or nil
    reply({ text = b and M.text(b) or nil, modified = b and vim.bo[b].modified or false })
  elseif msg.type == "pair_state" then
    handle_state(reply)
  end
end

--- Undo every agent edit from the most recent turn that changed something (one turn per call).
function M.undo_turn()
  local key = table.remove(order)
  if not key then
    return notify("no agent edits to undo")
  end
  local files = 0
  for b, rec in pairs(turns[key]) do
    if vim.api.nvim_buf_is_valid(b) then
      files = files + 1
      vim.api.nvim_buf_clear_namespace(b, ns, 0, -1)
      if rec.new then
        os.remove(rec.path)
        pcall(vim.api.nvim_buf_delete, b, { force = true })
      else
        vim.api.nvim_buf_call(b, function()
          vim.cmd("silent undo " .. rec.seq)
        end)
        vim.bo[b].eol, vim.bo[b].fixeol = rec.eol, rec.fixeol
        agent_tick[b] = nil
        if rec.saved and rec.clean then
          write(b)
        end
      end
    end
  end
  turns[key] = nil
  notify(("undid the agent's last turn in %d file%s; tell the agent, it does not know"):format(files, files == 1 and "" or "s"))
end

--- Clear the highlights on agent-changed lines.
function M.clear()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    vim.api.nvim_buf_clear_namespace(b, ns, 0, -1)
  end
end

return M
