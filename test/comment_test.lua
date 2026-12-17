-- Line comments in the review buffer: nvim -l test/comment_test.lua
vim.opt.rtp:prepend(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h"))
local review = require("ryno.review")
local api = vim.api
local fails = 0
local function ok(c, m)
  if not c then fails = fails + 1 end
  print((c and "ok   " or "FAIL ") .. m)
end

local cfg = vim.deepcopy({ focus = true, open = "current", keys = {
  accept = "<leader>ia", reject = "<leader>ir", accept_all = "<leader>iA", reject_all = "<leader>iR",
  next = "]c", prev = "[c", undo = "<leader>iu", comment = "<leader>ic", comment_hunk = "<leader>iC", send = "<leader>is",
} })
local sent
review.setup(cfg, function(m) sent = m end)

local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
local function start(id, original, proposed)
  sent = nil
  review.enqueue({ type = "review", id = id, tool = "edit", path = dir .. "/x.lua", relpath = "x.lua", isNew = false,
    original = original, proposed = proposed })
  return review.active
end

-- type a comment into the popup and submit it
local function type_comment(text)
  local win = api.nvim_get_current_win()
  ok(api.nvim_win_get_config(win).relative ~= "", "comment popup opened")
  api.nvim_buf_set_lines(api.nvim_win_get_buf(win), 0, -1, false, vim.split(text, "\n"))
  api.nvim_feedkeys(api.nvim_replace_termcodes("<C-s>", true, false, true), "x", false)
end

local function note_lines(buf)
  local n = 0
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, api.nvim_create_namespace("ryno"), 0, -1, { details = true })) do
    for _, vl in ipairs(m[4].virt_lines or {}) do
      if vl[2] and vl[2][2] == "RynoNote" then n = n + 1 end
    end
  end
  return n
end

vim.g.mapleader = " "

-- 1. comment on proposed line 3 of a 1-hunk change, then reject
local r = start("c1", "a\nb\nc\nd\n", "a\nB1\nB2\nB3\nd\n")
ok(r and #r.hunks == 1, "one hunk")
api.nvim_win_set_cursor(r.win, { 6, 0 }) -- unified buffer: a, b, c (removed), B1, B2, B3, d -> row 6 = B3
require("ryno.review") -- keep local
api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>ic", true, false, true), "x", false)
type_comment("use a constant here")
ok(r.hunks[1].state == "pending", "line comment keeps hunk pending")
ok(r.hunks[1].notes and #r.hunks[1].notes == 1, "note stored")
ok(r.hunks[1].notes[1].side == "new" and r.hunks[1].notes[1].i == 3, "note anchored to proposed line 3")
ok(note_lines(r.buf) == 1, "note rendered as a virtual line")

-- accepting a commented hunk is refused
review.accept_hunk()
ok(review.active == r and r.hunks[1].state == "pending", "accept refused for commented hunk")

-- comment on a removed line: removed line 2 ("c") is buffer row 3
api.nvim_win_set_cursor(r.win, { 3, 0 })
api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>ic", true, false, true), "x", false)
type_comment("why remove c?")
ok(#r.hunks[1].notes == 2 and r.hunks[1].notes[2].side == "old" and r.hunks[1].notes[2].i == 2, "note on removed line")

api.nvim_win_set_cursor(r.win, { 2, 0 })
review.reject_hunk()
ok(sent and sent.action == "reject", "decision sent")
local rj = sent and sent.rejected and sent.rejected[1]
ok(rj and rj.notes and #rj.notes == 2, "notes in decision")
ok(rj and rj.notes[1].side == "new" and rj.notes[1].line == 4 and rj.notes[1].code == "B3" and rj.notes[1].comment == "use a constant here", "proposed-line note payload")
ok(rj and rj.notes[2].side == "old" and rj.notes[2].line == 3 and rj.notes[2].code == "c", "original-line note payload")

-- 2. visual range comment + accept all rejects commented hunks only
r = start("c2", "a\nb\nc\nd\ne\nf\ng\n", "a\nB\nc\nd\ne\nF1\nF2\ng\n")
ok(r and #r.hunks == 2, "two hunks")
api.nvim_win_set_cursor(r.win, { 8, 0 }) -- a, b, B, c, d, e, f, F1, F2, g -> row 8 = F1
api.nvim_feedkeys(api.nvim_replace_termcodes("Vj<leader>ic", true, false, true), "x", false)
type_comment("split this")
local n = r.hunks[2].notes and r.hunks[2].notes[1]
ok(n and n.i == 1 and n.j == 2, "visual range note covers both lines")
review.accept_all()
ok(sent and sent.action == "partial" and sent.accepted == 1, "accept all: commented hunk rejected, other accepted")
ok(sent and sent.rejected and sent.rejected[1].notes[1].endLine == 7, "range note end line")

-- 3. empty comment deletes a note
r = start("c3", "a\nb\n", "a\nX\n")
api.nvim_win_set_cursor(r.win, { 3, 0 }) -- a, b, X
api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>ic", true, false, true), "x", false)
type_comment("hmm")
api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>ic", true, false, true), "x", false)
type_comment("")
ok(#r.hunks[1].notes == 0, "empty comment deletes the note")
-- whole-hunk comment still rejects
api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>iC", true, false, true), "x", false)
type_comment("no")
ok(sent and sent.action == "reject" and sent.rejected[1].comment == "no", "hunk comment rejects")

-- 4. unified layout: removed lines are real buffer lines; re-indented lines are folded
cfg.keys.layout = "<leader>il"
r = start("l1", "def f():\n    a = 1\n    b = 2\n    return a\n",
  "def f():\n    with lock():\n        a = 1\n        b = 2\n    return a\n")
local text = table.concat(api.nvim_buf_get_lines(r.buf, 0, -1, false), "|")
ok(text == "def f():|    with lock():|        a = 1|        b = 2|    return a", "re-indent folded: " .. text)
local long = string.rep("x", 300)
review.reject_all()
r = start("l2", "a\n" .. long .. "\nc\n", "a\nB\nc\n")
local lines = api.nvim_buf_get_lines(r.buf, 0, -1, false)
ok(lines[2] == long and lines[3] == "B", "removed line is a real (scrollable) buffer line")

-- 5. switch to split: native diff of original | proposed, keys work in both panes
api.nvim_win_set_cursor(r.win, { 3, 0 })
api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>il", true, false, true), "x", false)
ok(r.layout == "split" and r.left and api.nvim_win_is_valid(r.left.win), "split opened")
ok(vim.wo[r.win].diff and vim.wo[r.left.win].diff, "both panes in diff mode")
ok(table.concat(api.nvim_buf_get_lines(r.buf, 0, -1, false), "|") == "a|B|c", "proposed pane holds the proposed text")
ok(table.concat(api.nvim_buf_get_lines(r.left.buf, 0, -1, false), "|") == "a|" .. long .. "|c", "original pane holds the original")
ok(api.nvim_win_get_cursor(r.win)[1] == 2, "cursor kept on the same line")
-- comment on the original pane
api.nvim_set_current_win(r.left.win)
api.nvim_win_set_cursor(r.left.win, { 2, 0 })
api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>ic", true, false, true), "x", false)
type_comment("keep this")
ok(r.hunks[1].notes and r.hunks[1].notes[1].side == "old" and r.hunks[1].notes[1].i == 1, "comment from the original pane")
ok(note_lines(r.left.buf) == 1, "note shown in the original pane")
-- back to unified
local left_win = r.left.win
api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>il", true, false, true), "x", false)
ok(r.layout == "unified" and not r.left and not api.nvim_win_is_valid(left_win), "split closed")
ok(not vim.wo[r.win].diff, "diff mode off")
ok(note_lines(r.buf) == 1, "note follows into unified")
review.reject_hunk()
ok(sent and sent.action == "reject" and sent.rejected[1].notes[1].code == long, "decision carries the note")

-- 6. configured split layout; decide from the split, and the panes are cleaned up
cfg.layout = "split"
r = start("l3", "a\nb\nc\n", "a\nB\nc\n")
ok(r.layout == "split" and r.left, "starts split")
left_win = r.left.win
review.accept_all()
ok(sent and sent.action == "accept", "accepted from split")
ok(not api.nvim_win_is_valid(left_win), "original pane closed after the review")
cfg.layout = nil

-- 7. An insertion before an edited line precedes both copies of that line in unified view.
local old_sig = "def retime(plan, first_new_leg, remaining_duration):"
local new_sig = "def retime(plan, first_new_leg, remaining_duration, *, minimum=None):"
local helper = "def check_stride_pace(seconds, minimum, maximum):\n    return minimum <= seconds <= maximum\n\n\n"
local body = "\n    future = plan['legs'][first_new_leg:]\n"
r = start("l4", old_sig .. body, helper .. new_sig .. body)
ok(#r.hunks == 1, "insertion and signature edit are still one review hunk")
ok(table.concat(api.nvim_buf_get_lines(r.buf, 0, -1, false), "\n") .. "\n"
  == helper .. old_sig .. "\n" .. new_sig .. body, "helper shown above adjacent retime signatures")
review.accept_all()
ok(sent and sent.action == "accept", "aligned hunk can be accepted")

-- 8. An accepted hunk shows only the kept text, and undo restores both sides.
cfg.confirm_send = true
r = start("l5", "before\nold value\nafter\n", "before\nnew value\nafter\n")
review.accept_hunk()
ok(review.active == r and r.hunks[1].state == "accepted", "accepted hunk remains open for confirmation")
ok(vim.deep_equal(api.nvim_buf_get_lines(r.buf, 0, -1, false), { "before", "new value", "after" }),
  "accepted replacement hides its removed line")
api.nvim_win_set_cursor(r.win, { 2, 0 })
api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>iu", true, false, true), "x", false)
ok(vim.deep_equal(api.nvim_buf_get_lines(r.buf, 0, -1, false), { "before", "old value", "new value", "after" }),
  "undo restores both sides of the replacement")
review.reject_all()

r = start("l6", "before\nremove me\n", "before\n")
review.accept_hunk()
ok(vim.deep_equal(api.nvim_buf_get_lines(r.buf, 0, -1, false), { "before" }), "accepted deletion hides all deleted lines")
api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>iu", true, false, true), "x", false)
ok(r.hunks[1].state == "pending", "accepted deletion can be undone from its anchor")
review.reject_all()

-- 9. Coalesced hunk keeps one accept/reject unit, but collapses identical paired lines into
--    unhighlighted context rows in unified view.
cfg.confirm_send = nil
local coalesced_old = "head\no1\no2\no3\no4\nreturn x(\nok=False,\no5\no6\no7\no8\ntail\n"
local coalesced_new = "head\nn1\nn2\nn3\nn4\nn5\nreturn x(\nok=False,\nn6\nn7\nn8\nn9\ntail\n"
r = start("l7", coalesced_old, coalesced_new)
ok(#r.hunks == 1, "coalesced changes stay a single review hunk")
local want_lines = {
  "head",
  "o1", "o2", "o3", "o4",
  "n1", "n2", "n3", "n4", "n5",
  "return x(", "ok=False,",
  "o5", "o6", "o7", "o8",
  "n6", "n7", "n8", "n9",
  "tail",
}
ok(vim.deep_equal(api.nvim_buf_get_lines(r.buf, 0, -1, false), want_lines),
  "identical paired lines inside coalesced hunk collapse to a single row")
local ryno_ns = api.nvim_create_namespace("ryno")
local function row_marks(buf, row1)
  return api.nvim_buf_get_extmarks(buf, ryno_ns, { row1 - 1, 0 }, { row1 - 1, -1 }, { details = true })
end
ok(#row_marks(r.buf, 11) == 0 and #row_marks(r.buf, 12) == 0,
  "collapsed context rows inside coalesced hunk have no diff highlights or signs")
ok(#row_marks(r.buf, 2) > 0 and #row_marks(r.buf, 6) > 0,
  "changed rows inside coalesced hunk stay highlighted")
-- cursor on a collapsed context row still targets the coalesced hunk and survives split toggle
api.nvim_win_set_cursor(r.win, { 11, 0 })
api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>il", true, false, true), "x", false)
ok(r.layout == "split" and api.nvim_win_get_cursor(r.win)[1] == 7, "split toggle from context row keeps line")
api.nvim_set_current_win(r.left.win)
api.nvim_win_set_cursor(r.left.win, { 6, 0 })
api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>il", true, false, true), "x", false)
ok(r.layout == "unified" and api.nvim_win_get_cursor(r.win)[1] == 11, "unified toggle from original gap line lands on context row")
review.accept_hunk()
ok(sent and sent.action == "accept" and sent.accepted == 1 and sent.total == 1,
  "accepting from a collapsed context row accepts the whole coalesced hunk")

-- 10. Unified gutter uses actual file coordinates, and folds hide only unchanged stretches.
local function source_numbers(row)
  local rendered = api.nvim_eval_statusline(vim.wo[r.win].statuscolumn, {
    winid = r.win, use_statuscol_lnum = row,
  }).str
  return rendered:sub(-(r.old_width + r.new_width + 2))
end
local win = api.nvim_get_current_win()
local saved_diffopt = vim.o.diffopt
vim.opt.diffopt:append("context:2")
vim.wo[win].number, vim.wo[win].statuscolumn = false, "%l"
vim.wo[win].foldmethod, vim.wo[win].foldenable = "marker", false
local old = {}
for i = 1, 40 do old[i] = "line " .. i end
local new = vim.deepcopy(old)
new[20] = "replacement"
table.insert(new, 21, "extra line")
r = start("l8", table.concat(old, "\n") .. "\n", table.concat(new, "\n") .. "\n")
ok(source_numbers(19) == "19 19 " and source_numbers(20) == "20    "
  and source_numbers(21) == "   20 " and source_numbers(23) == "21 22 ", "unified gutter shows source numbers")
ok(vim.fn.foldclosedend(1) == 17 and vim.fn.foldclosed(18) == -1 and vim.fn.foldclosed(21) == -1
  and vim.fn.foldclosed(25) == 25, "unified context folds respect diffopt and keep changes visible")
vim.cmd("normal! zR")
ok(vim.fn.foldclosed(1) == -1, "ordinary fold commands reveal the original buffer text")
api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>il", true, false, true), "x", false)
ok(r.layout == "split" and vim.wo[r.win].statuscolumn == "%l" and not vim.wo[r.win].number,
  "split does not use the unified gutter")
api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>il", true, false, true), "x", false)
ok(r.layout == "unified" and vim.fn.foldclosedend(1) == 17, "returning to unified restores context folds")
review.reject_all()
ok(vim.wo[win].statuscolumn == "%l" and not vim.wo[win].number, "review restores the window gutter")
ok(vim.wo[win].foldmethod == "marker" and not vim.wo[win].foldenable, "review restores window folding options")

cfg.confirm_send = true
new = vim.deepcopy(old)
table.remove(new, 20)
r = start("l9", table.concat(old, "\n") .. "\n", table.concat(new, "\n") .. "\n")
review.accept_hunk()
ok(vim.fn.foldclosed(20) == -1 and source_numbers(20) == "21 20 ",
  "accepted deletion has a visible anchor and retains source numbering")
api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>iu", true, false, true), "x", false)
ok(r.hunks[1].state == "pending" and source_numbers(20) == "20    ", "undo restores the deleted source row")
review.reject_all()

-- 11. Pierre is a unified-only preset; it doesn't change what is being reviewed.
local function has_mark(buf, row, field, value)
  for _, mark in ipairs(row_marks(buf, row)) do
    if mark[4][field] == value then return true end
  end
  return false
end
local function toggle()
  api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>il", true, false, true), "x", false)
end
local saved_foldtext = vim.wo[win].foldtext
vim.wo[win].fillchars = "fold:.,diff:-"
cfg.unified_style = "pierre"
-- A theme with identical sign colors still needs visibly distinct row backgrounds.
api.nvim_set_hl(0, "Added", { fg = 0x808080 })
api.nvim_set_hl(0, "Removed", { fg = 0x808080 })
new = vim.deepcopy(old)
new[20] = "line twenty"
r = start("l10", table.concat(old, "\n") .. "\n", table.concat(new, "\n") .. "\n")
ok(vim.fn.foldtextresult(1) == " ⋯ 17 unchanged lines " and vim.opt_local.fillchars:get().fold == " ",
  "Pierre uses a compact label for folded context")
ok(has_mark(r.buf, 20, "sign_text", "▎ ") and has_mark(r.buf, 21, "sign_text", "▎ "), "Pierre renders colored bars")
ok(has_mark(r.buf, 20, "hl_group", "RynoPierreDelete") and has_mark(r.buf, 20, "hl_group", "RynoPierreDeleteText")
  and has_mark(r.buf, 21, "hl_group", "RynoPierreAdd") and has_mark(r.buf, 21, "hl_group", "RynoPierreAddText"),
  "Pierre uses separate whole-line and inline highlights")
local add_hl = api.nvim_get_hl(0, { name = "RynoPierreAdd" })
local del_hl = api.nvim_get_hl(0, { name = "RynoPierreDelete" })
local function channel(rgb, shift) return bit.band(bit.rshift(rgb, shift), 0xff) end
ok(channel(add_hl.bg, 8) - channel(del_hl.bg, 8) >= 10 and channel(del_hl.bg, 16) - channel(add_hl.bg, 16) >= 10
  and not add_hl.fg and not del_hl.fg, "Pierre row backgrounds distinguish add/delete without changing syntax colors")
toggle()
ok(vim.wo[r.win].foldtext == saved_foldtext, "split keeps its normal fold text")
ok(vim.opt_local.fillchars:get().fold ~= " ", "split does not use the Pierre fill character")
ok(has_mark(r.buf, 20, "sign_text", "+ "), "split keeps its regular sign")
toggle()
ok(vim.fn.foldtextresult(1) == " ⋯ 17 unchanged lines ", "Pierre fold label returns in unified")
review.accept_all()
ok(sent and sent.action == "accept" and vim.wo[win].foldtext == saved_foldtext and vim.opt_local.fillchars:get().fold == ".",
  "Pierre leaves the review decision and normal window options intact")
vim.o.diffopt = saved_diffopt
cfg.unified_style = nil
cfg.confirm_send = nil

-- 12. Breaking a line across multiple lines keeps the removed line above the whole added block,
--     even when a middle or trailing parameter line matches the original line's tokens.
local single_call = "return compute(first_arg, very_long_middle_parameter_name, last_arg)"
local wrapped_call = table.concat({
  "return compute(",
  "    first_arg,",
  "    very_long_middle_parameter_name,",
  "    last_arg,",
  ")",
}, "\n")
r = start("l11", single_call .. "\n", wrapped_call .. "\n")
ok(table.concat(api.nvim_buf_get_lines(r.buf, 0, -1, false), "\n") == single_call .. "\n" .. wrapped_call,
  "wrapped function params keep removed line above all added lines")
review.reject_all()

local tail_single = "return compute(a, b, very_long_trailing_parameter_name_here)"
local tail_wrapped = table.concat({
  "return compute(",
  "    a,",
  "    b,",
  "    very_long_trailing_parameter_name_here)",
}, "\n")
r = start("l12", tail_single .. "\n", tail_wrapped .. "\n")
ok(table.concat(api.nvim_buf_get_lines(r.buf, 0, -1, false), "\n") == tail_single .. "\n" .. tail_wrapped,
  "wrapped params with long final line still keep removed line first")
review.reject_all()

-- Unwrapping multiple lines into one keeps all removed lines grouped above the added line.
r = start("l13", wrapped_call .. "\n", single_call .. "\n")
ok(table.concat(api.nvim_buf_get_lines(r.buf, 0, -1, false), "\n") == wrapped_call .. "\n" .. single_call,
  "unwrapped function params keep all removed lines above added line")
review.reject_all()

-- Multi-line block replacement groups removed lines before added lines instead of interleaving.
local block_old = "local a = foo(1)\nlocal b = bar(2)\nlocal c = baz(3)"
local block_new = "local a = foo(1, true)\nlocal mid = check(a)\nlocal b = bar(2, true)\nlocal c = baz(3, true)"
r = start("l14", block_old .. "\n", block_new .. "\n")
ok(table.concat(api.nvim_buf_get_lines(r.buf, 0, -1, false), "\n") == block_old .. "\n" .. block_new,
  "multi-line replacement groups removed block before added block")
review.reject_all()

print(fails == 0 and "ALL OK" or (fails .. " FAILED"))
os.exit(fails == 0 and 0 or 1)
