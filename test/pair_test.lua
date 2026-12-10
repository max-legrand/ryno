-- Pair mode, editor side (ryno.pair): nvim -l test/pair_test.lua
vim.opt.rtp:prepend(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h"))
vim.o.swapfile = false
local pair = require("ryno.pair")
local api = vim.api
local fails = 0
local function ok(c, m)
  if not c then
    fails = fails + 1
  end
  print((c and "ok   " or "FAIL ") .. m)
end

local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
dir = (vim.uv or vim.loop).fs_realpath(dir) -- macOS: /var -> /private/var
local function path(name)
  return dir .. "/" .. name
end
local function disk(p)
  local f = io.open(p, "r")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end
local function put(p, s)
  local f = assert(io.open(p, "w"))
  f:write(s)
  f:close()
end

local sent = {}
local conn = { desc = { pid = 4242 }, send = function(m) sent[#sent + 1] = m end }
local cfg = { pair = { save = true } }
local function call(msg)
  sent = {}
  msg.id = msg.id or ("id" .. tostring(math.random(1e9)))
  pair.handle(conn, msg, cfg)
  return sent[#sent]
end
local select_choice, select_calls = nil, 0
vim.ui.select = function(items, _, cb)
  select_calls = select_calls + 1
  cb(select_choice and items[select_choice] or nil)
end

-- 1. apply to a file that is not loaded: loads it, applies, saves.
local a = path("a.txt")
put(a, "one\ntwo\nthree\nfour\nfive\n")
local r = call({ type = "apply", path = a, relpath = "a.txt", turn = 1, original = "one\ntwo\nthree\nfour\nfive\n", proposed = "ONE\ntwo\nthree\nfour\nFIVE\n" })
ok(r and r.type == "reply" and r.ok == true and r.saved == true, "apply to an unloaded file replies ok + saved")
ok(disk(a) == "ONE\ntwo\nthree\nfour\nFIVE\n", "the change is written to disk")
local b = pair.find_buf(a)
ok(b and not vim.bo[b].modified, "the buffer is loaded and clean")
ok(#api.nvim_buf_get_extmarks(b, -1, 0, -1, {}) == 2, "the two changed lines are highlighted")

-- 2. both hunks are one undo step
api.nvim_buf_call(b, function() vim.cmd("silent undo") end)
ok(pair.text(b) == "one\ntwo\nthree\nfour\nfive\n", "one undo reverts the whole multi-hunk edit")
api.nvim_buf_call(b, function() vim.cmd("silent redo") end)
ok(pair.text(b) == "ONE\ntwo\nthree\nfour\nFIVE\n", "redo restores it")

-- 3. stale original is refused
r = call({ type = "apply", path = a, turn = 1, original = "something else\n", proposed = "x\n" })
ok(r.ok == false and r.reason:find("changed since you read it"), "a stale original is refused")
ok(pair.text(b) == "ONE\ntwo\nthree\nfour\nFIVE\n", "and the buffer is untouched")

-- 4. buffer request
api.nvim_buf_set_lines(b, 1, 2, false, { "TWO (user)" })
r = call({ type = "buffer", path = a })
ok(r.text == "ONE\nTWO (user)\nthree\nfour\nFIVE\n" and r.modified == true, "buffer request returns unsaved text")
r = call({ type = "buffer", path = path("nope.txt") })
ok(r.text == nil and r.modified == false, "buffer request for an unloaded file returns no text")

-- 5. user-dirty buffer asks first; decline leaves it alone
select_choice, select_calls = 3, 0
local user_text = pair.text(b)
r = call({ type = "apply", path = a, turn = 2, original = user_text, proposed = user_text:gsub("three", "THREE") })
ok(select_calls == 1 and r.ok == false and r.declined == true, "unsaved user changes: asks, decline refuses")
ok(pair.text(b) == user_text, "declined edit changed nothing")

-- 6. keep unsaved
select_choice, select_calls = 1, 0
r = call({ type = "apply", path = a, turn = 2, original = user_text, proposed = (user_text:gsub("three", "THREE")) })
ok(select_calls == 1 and r.ok == true and r.saved == false, "keep unsaved: applied without saving")
ok(vim.bo[b].modified and disk(a) == "ONE\ntwo\nthree\nfour\nFIVE\n", "buffer dirty, disk unchanged")

-- 7. the agent's own unsaved edit doesn't prompt again
select_calls = 0
local cur = pair.text(b)
r = call({ type = "apply", path = a, turn = 2, original = cur, proposed = (cur:gsub("four", "FOUR")) })
ok(select_calls == 0 and r.ok == true and r.saved == false, "after 'keep unsaved', follow-up edits apply without asking and stay unsaved")
ok(disk(a) == "ONE\ntwo\nthree\nfour\nFIVE\n", "so the user's unsaved change is never written behind their back")

-- 8. no trailing newline
local c = path("c.txt")
put(c, "x\ny\n")
r = call({ type = "apply", path = c, turn = 2, original = "x\ny\n", proposed = "x\nz" })
ok(r.ok and disk(c) == "x\nz", "a proposal without a final newline is written without one")

-- 9. new file
local n = path("sub/new.txt")
r = call({ type = "apply", path = n, turn = 3, original = nil, proposed = "hello\n" })
ok(r.ok and disk(n) == "hello\n", "a new file (and its directory) is created")

-- 10. undo turn: turn 3 deletes the new file, then turn 2 restores a.txt
pair.undo_turn()
ok(disk(n) == nil and pair.find_buf(n) == nil, "undo turn deletes a file the agent created")
pair.undo_turn()
ok(pair.text(b) == user_text and vim.bo[b].modified, "undo turn restores the buffer to before the turn (user change kept unsaved)")
ok(disk(a) == "ONE\ntwo\nthree\nfour\nFIVE\n", "a buffer that was dirty before the turn is not rewritten")
ok(disk(c) == "x\ny\n", "a file that was clean before the turn is restored on disk too")

-- 11. editor state
api.nvim_set_current_buf(b)
api.nvim_win_set_cursor(0, { 3, 2 })
api.nvim_buf_set_mark(b, "<", 2, 0, {})
api.nvim_buf_set_mark(b, ">", 4, 0, {})
r = call({ type = "pair_state" })
ok(r.file == a and r.cursor.line == 3 and r.cursor.col == 3, "state reports file and cursor")
ok(r.selection and r.selection.start_line == 2 and r.selection.end_line == 4 and r.selection.active == false, "state reports the last visual selection")
ok(r.selection.text == "TWO (user)\nthree\nfour", "with its text")
ok(vim.tbl_contains(r.modified, a), "and which buffers are unsaved")

vim.fn.delete(dir, "rf")
print(fails == 0 and "ALL OK" or (fails .. " FAILED"))
vim.cmd(fails == 0 and "qa!" or "cq!")
