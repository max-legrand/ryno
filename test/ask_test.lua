-- :RynoAsk floating prompt and selection highlight: nvim -l test/ask_test.lua
vim.opt.rtp:prepend(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h"))
vim.o.swapfile = false
vim.o.columns, vim.o.lines = 120, 40
vim.env.RYNO_DIR = vim.fn.tempname()
local ryno = require("ryno")
local api = vim.api
local fails = 0
local function ok(c, m)
  if not c then
    fails = fails + 1
  end
  print((c and "ok   " or "FAIL ") .. m)
end

local sent = {}
local conn = { desc = { pid = 9001, agent = "pi", cwd = vim.fn.getcwd() }, send = function(m) sent[#sent + 1] = m end }
ryno._conns[9001] = conn
vim.notify = function() end

local src_win = api.nvim_get_current_win()
local src_buf = api.nvim_get_current_buf()
api.nvim_buf_set_lines(src_buf, 0, -1, false, { "line 1", "line 2", "line 3", "line 4", "line 5" })
vim.bo[src_buf].filetype = "lua"
local ask_ns = api.nvim_create_namespace("ryno_ask")

local function ask_marks()
  return api.nvim_buf_get_extmarks(src_buf, ask_ns, 0, -1, { details = true })
end

-- 1. Opens floating prompt with highlighted lines and sends multi-line comment on <C-s>
ryno.ask(2, 4, "")
local float_win = api.nvim_get_current_win()
local cfg = api.nvim_win_get_config(float_win)
ok(float_win ~= src_win and cfg.relative == "editor", "ask opens a floating prompt window")
ok(cfg.width >= 56 and cfg.height >= 6, "prompt window is roomy")
local marks = ask_marks()
ok(#marks == 3 and marks[1][2] == 1 and marks[3][2] == 3 and marks[1][4].line_hl_group == "RynoAskSelection", "selected lines 2..4 are highlighted while prompt is open")

local pbuf = api.nvim_win_get_buf(float_win)
api.nvim_buf_set_lines(pbuf, 0, -1, false, { "first line", "second line" })
api.nvim_feedkeys(api.nvim_replace_termcodes("<C-s>", true, false, true), "x", false)

ok(not api.nvim_win_is_valid(float_win) and api.nvim_get_current_win() == src_win, "submit closes float and restores source window")
ok(#ask_marks() == 0, "highlight is cleared after submit")
ok(#sent == 1 and sent[1].type == "ask", "ask message sent")
ok(sent[1].prompt == "first line\nsecond line", "multi-line prompt preserved")
ok(sent[1].start_line == 2 and sent[1].end_line == 4 and sent[1].text == "line 2\nline 3\nline 4", "selected line range and text sent")

-- 2. Cancel via normal-mode q clears highlight and sends nothing
sent = {}
ryno.ask(1, 2, "")
float_win = api.nvim_get_current_win()
ok(#ask_marks() == 2, "selected lines 1..2 highlighted")
vim.cmd("stopinsert")
api.nvim_feedkeys("q", "x", false)
ok(not api.nvim_win_is_valid(float_win) and api.nvim_get_current_win() == src_win, "cancel closes float and restores source window")
ok(#ask_marks() == 0, "highlight cleared on cancel")
ok(#sent == 0, "nothing sent on cancel")

-- 3. Normal-mode <CR> submits
sent = {}
ryno.ask(5, 5, "")
float_win = api.nvim_get_current_win()
pbuf = api.nvim_win_get_buf(float_win)
api.nvim_buf_set_lines(pbuf, 0, -1, false, { "check line 5" })
vim.cmd("stopinsert")
api.nvim_feedkeys(api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
ok(#sent == 1 and sent[1].prompt == "check line 5" and sent[1].start_line == 5 and sent[1].end_line == 5, "normal-mode <CR> submits single-line ask")
ok(#ask_marks() == 0, "highlight cleared after <CR> submit")

-- 4. Inline prompt skips float and sends immediately
sent = {}
ryno.ask(3, 4, "inline comment")
ok(api.nvim_get_current_win() == src_win, "inline prompt does not open float")
ok(#sent == 1 and sent[1].prompt == "inline comment" and sent[1].start_line == 3 and sent[1].end_line == 4, "inline prompt sends directly")
ok(#ask_marks() == 0, "no stray highlight for inline prompt")

ryno._conns[9001] = nil
if fails > 0 then
  print(("FAILED (%d)"):format(fails))
  os.exit(1)
end
print("ALL OK")
