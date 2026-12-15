if vim.g.loaded_ryno then
  return
end
vim.g.loaded_ryno = 1

local function r()
  return require("ryno")
end

local function cmd(name, fn, desc, opts)
  vim.api.nvim_create_user_command(name, fn, vim.tbl_extend("force", { desc = desc }, opts or {}))
end

cmd("RynoConnect", function(a)
  local ok = r().connect(not a.bang)
  if not ok then
    local msg = a.bang and ("ryno: no agent found for " .. vim.fn.getcwd()) or "ryno: no agents found"
    vim.notify(msg, vim.log.levels.WARN)
  end
end, "Connect to a pi/prime-agent instance (! = all in cwd)", { bang = true })
cmd("RynoLink", function(a)
  r().link(tonumber(a.args))
end, "Link this nvim to a pi/prime-agent session (optional arg: pid)", { nargs = "?" })
cmd("RynoUnlink", function() r().unlink() end, "Remove the manual link; auto-connect by cwd again")
cmd("RynoDisconnect", function(a)
  if a.args ~= "" then
    local pid = tonumber(a.args)
    if not pid then
      return vim.notify("ryno: invalid pid: " .. a.args, vim.log.levels.WARN)
    end
    r().disconnect(pid)
  elseif a.bang then
    r().disconnect()
  else
    r().disconnect(true)
  end
end, "Disconnect from an agent (! = all, optional arg: pid)", { bang = true, nargs = "?" })
cmd("RynoStatus", function() r().info() end, "Show connection status")
cmd("RynoFindings", function() require("ryno.findings").list() end, "List research/review comments")
cmd("RynoOpenFinding", function() require("ryno.findings").open() end, "Open review comment in a scrollable popup")
cmd("RynoClearFindings", function() require("ryno.findings").dismiss_all() end, "Dismiss all review comments (restorable with hide/show)")
cmd("RynoNextFinding", function() require("ryno.findings").next() end, "Jump to next review comment")
cmd("RynoPrevFinding", function() require("ryno.findings").prev() end, "Jump to previous review comment")
cmd("RynoToggleFindings", function() require("ryno.findings").toggle() end, "Hide/show review comments")
cmd("RynoHideFindings", function() require("ryno.findings").hide() end, "Hide all review comments")
cmd("RynoShowFindings", function() require("ryno.findings").show_all() end, "Show all review comments, including dismissed ones")
cmd("RynoDismissFinding", function() require("ryno.findings").dismiss() end, "Dismiss review comment at cursor")
cmd("RynoAuto", function() r().toggle_auto() end, "Toggle auto-accept (skip review)")
cmd("RynoAsk", function(a)
  r().ask(a.line1, a.line2, a.args)
end, "Ask the agent about the selected lines (optional arg: the prompt)", { range = true, nargs = "*" })
cmd("RynoChat", function(a)
  r().chat({ pick = a.bang, toggle = true })
end, "Toggle the chat sidebar (live agent conversation + prompt; ! = choose the agent)", { bang = true })
cmd("RynoChatTerm", function() require("ryno.chat").terminal() end, "Show/hide the terminal of the agent :RynoChat started")
cmd("RynoChatStop", function() require("ryno.chat").abort() end, "Stop the agent's current run")
cmd("RynoUndoTurn", function() require("ryno.pair").undo_turn() end, "Pair mode: undo every agent edit from its last turn")
cmd("RynoPairClear", function() require("ryno.pair").clear() end, "Pair mode: clear highlights on agent-changed lines")
cmd("RynoAccept", function() r().review.accept_hunk() end, "Accept hunk under cursor")
cmd("RynoReject", function() r().review.reject_hunk() end, "Reject hunk under cursor")
cmd("RynoAcceptAll", function() r().review.accept_all() end, "Accept all pending hunks")
cmd("RynoRejectAll", function() r().review.reject_all() end, "Reject all pending hunks")
cmd("RynoNext", function() r().review.next_hunk() end, "Jump to next hunk")
cmd("RynoPrev", function() r().review.prev_hunk() end, "Jump to previous hunk")
cmd("RynoSend", function() r().review.send_review() end, "Send the review decision (all hunks decided)")
cmd("RynoLayout", function() r().review.toggle_layout() end, "Switch the review between unified and split layouts")
