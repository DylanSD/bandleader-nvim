if vim.g.loaded_bandleader then
  return
end
vim.g.loaded_bandleader = true

local function bl()
  return require("bandleader")
end

-- ── User commands ─────────────────────────────────────────────────────────

vim.api.nvim_create_user_command("BandLeaderStart", function()
  bl().start()
end, { desc = "Start server binary or connect to existing" })


vim.api.nvim_create_user_command("BandLeaderSend", function(o)
  bl().send_buffer(vim.api.nvim_get_current_buf(), o.args ~= "" and o.args or "CHAT_REQUEST")
end, { nargs = "?", desc = "Send current buffer to server" })

vim.api.nvim_create_user_command("BandLeaderDisconnect", function()
  bl().shutdown()
end, { desc = "Disconnect from server" })

-- ── Autocommands ──────────────────────────────────────────────────────────

vim.api.nvim_create_autocmd("BufEnter", {
  pattern = "*.ccw",
  once = true,
  callback = function()
    bl().start()
  end,
  desc = "Auto-start BandLeader server when opening a .ccw file",
})

vim.api.nvim_create_autocmd("BufWritePost", {
  pattern = "*.ccw",
  callback = function(ev)
    bl().send_buffer(ev.buf, "CONTEXT_SYNC")
  end,
  desc = "Send .ccw buffer to BandLeader server on save",
})

vim.api.nvim_create_autocmd("BufWritePost", {
  pattern = "*/bandleader/chats/sessions/*",
  callback = function(ev)
    local lines = vim.api.nvim_buf_get_lines(ev.buf, 0, -1, false)
    if require("bandleader.logic.common").last_section(lines) == "user" then
      bl().send_buffer(ev.buf, "CHAT_REQUEST")
    end
  end,
  desc = "Send session buffer on save, only when it ends on a --- user --- turn",
})

-- Debounce CursorMoved: coalesce rapid moves into a single open after the cursor
-- settles, and skip if it's still on the same tag. Single-threaded event loop, so
-- a plain timer + last-sid guard is all the synchronization there is to do.
local _cursor_timer = (vim.uv or vim.loop).new_timer()
local _last_sid = nil

vim.api.nvim_create_autocmd("CursorMoved", {
  pattern = "*.ccw",
  callback = function()
    _cursor_timer:stop()
    _cursor_timer:start(80, 0, vim.schedule_wrap(function()
      local sid = require("bandleader.logic.common").session_id_at_cursor()
      if not sid or sid == _last_sid then return end
      _last_sid = sid
      require("bandleader.log").info("cursor", "tag=" .. sid)
      bl().open_session(sid)
    end))
  end,
  desc = "Open session buffer when cursor lands on {{sessionId}}",
})

-- ── Keymaps ───────────────────────────────────────────────────────────────

require("bandleader.keymaps")
