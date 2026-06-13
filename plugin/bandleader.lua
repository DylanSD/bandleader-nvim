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
    bl().send_buffer(ev.buf, "CHAT_REQUEST")
  end,
  desc = "Send bandleader session buffer to server on save",
})

vim.api.nvim_create_autocmd("CursorMoved", {
  pattern = "*.ccw",
  callback = function()
    local sid = require("bandleader.logic.common").session_id_at_cursor()
    if sid then
      require("bandleader.log").info("cursor", "tag=" .. sid .. " sessions=" .. vim.inspect(vim.tbl_keys(bl().state.sessions)))
      bl().open_session(sid)
    end
  end,
  desc = "Open session buffer when cursor lands on {{sessionId}}",
})

-- ── Keymaps ───────────────────────────────────────────────────────────────

require("bandleader.keymaps")
