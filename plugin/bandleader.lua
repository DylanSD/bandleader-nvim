if vim.g.loaded_bandleader then
  return
end
vim.g.loaded_bandleader = true

vim.filetype.add({
  extension = {
    ccw = "ccw",
    ccwork = "ccw",
  },
})

local function bandleader()
  return require("bandleader")
end

vim.api.nvim_create_user_command("BandLeaderBuild", function()
  bandleader().build()
end, { desc = "Expand the working doc, open the detail pane, and start opencode sessions" })

vim.api.nvim_create_user_command("BandLeaderOpen", function()
  bandleader().open_split()
end, { desc = "Focus the detail split for the marker under the cursor" })

vim.api.nvim_create_user_command("BandLeaderSync", function()
  bandleader().sync()
end, { desc = "Rescan the working doc for {{label: ...}} markers and create chat buffers" })

vim.api.nvim_create_user_command("BandLeaderSend", function()
  bandleader().send()
end, { desc = "Send the focused node's prompt to its opencode session" })

vim.api.nvim_create_user_command("BandLeaderCompact", function(o)
  if o.range > 0 then
    bandleader().compact(o.line1, o.line2)
  else
    bandleader().compact()
  end
end, { range = true, desc = "Compact the buffer in place (stub — opencode agent)" })

vim.api.nvim_create_user_command("BandLeaderWorktree", function()
  bandleader().create_worktree()
end, { desc = "Create the git worktree for the worktree under the cursor" })

vim.api.nvim_create_user_command("BandLeaderResync", function()
  bandleader().resync_session()
end, { desc = "Resync the focused node's buffer from its opencode session (e.g. after compaction)" })

vim.api.nvim_create_user_command("BandLeaderDiff", function()
  bandleader().diff({ vs_main = true })
end, { desc = "Diff the node's worktree vs the base branch (Diffview, scoped with -C)" })

vim.api.nvim_create_user_command("BandLeaderChanged", function()
  bandleader().pick_changed()
end, { desc = "Pick a changed file in the node's worktree (working tree + vs base)" })

vim.api.nvim_create_user_command("BandLeaderGit", function()
  bandleader().lazygit()
end, { desc = "Open lazygit rooted at the node's worktree (floating terminal)" })

vim.api.nvim_create_user_command("BandLeaderAttach", function()
  bandleader().pick_attach()
end, { desc = "Attach files/images (worktree + Desktop + Downloads) to the node's next prompt" })

vim.api.nvim_create_user_command("BandLeaderAttachClear", function()
  bandleader().clear_attachments()
end, { desc = "Clear the node's queued attachments" })

vim.api.nvim_create_user_command("BandLeaderDeleteSession", function()
  bandleader().delete_session()
end, { desc = "Delete the focused node's opencode session (both locally and on the server)" })

vim.api.nvim_create_user_command("BandLeaderPrune", function()
  bandleader().prune_sessions()
end, { desc = "Forget orphaned session links (no marker) — keeps opencode's data" })

vim.api.nvim_create_user_command("BandLeaderLog", function()
  require("bandleader.log").open()
end, { desc = "Open the BandLeader debug log (bandleader://log)" })

vim.api.nvim_create_user_command("BandLeaderLogClear", function()
  require("bandleader.log").clear()
end, { desc = "Clear the BandLeader debug log" })

-- ── load config files into quickfix ──────────────────────────────────────────

vim.api.nvim_create_user_command("BandLeaderLoadConfigs", function()
  require("bandleader").load_configs()
end, { desc = "Load editor config files into the quickfix list" })

vim.keymap.set("n", "<leader>lcf", function()
  require("bandleader").load_configs()
end, { desc = "Load editor config files into quickfix", noremap = true, silent = true })
