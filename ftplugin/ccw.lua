vim.bo.shiftwidth = 2
vim.bo.tabstop = 2
vim.bo.expandtab = true
vim.bo.commentstring = "# %s"
vim.wo.foldmethod = "indent"
vim.wo.foldlevel = 99

-- Auto-build when a working doc opens, so you don't have to run :BandLeaderBuild
-- each time. Deferred so the window layout is ready; skipped if it's already the
-- active doc, or if `auto_build = false` in setup().
local bandleader = require("bandleader")
if bandleader.opts.auto_build ~= false then
  local bufnr = vim.api.nvim_get_current_buf()
  if bandleader.state.bufnr ~= bufnr then
    vim.schedule(function()
      if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_get_current_buf() == bufnr then
        bandleader.build()
      end
    end)
  end
end

local opts = { buffer = true, silent = true }
vim.keymap.set("n", "<localleader>blb", "<cmd>BandLeaderBuild<cr>", vim.tbl_extend("force", opts, { desc = "BandLeader: build" }))
vim.keymap.set("n", "<localleader>blo", "<cmd>BandLeaderOpen<cr>", vim.tbl_extend("force", opts, { desc = "BandLeader: open split for node" }))
vim.keymap.set("n", "<localleader>blc", "<cmd>BandLeaderSend<cr>", vim.tbl_extend("force", opts, { desc = "BandLeader: send node to LLM" }))
vim.keymap.set("n", "<localleader>blw", "<cmd>BandLeaderWorktree<cr>", vim.tbl_extend("force", opts, { desc = "BandLeader: create git worktree under cursor" }))
vim.keymap.set("n", "<localleader>bln", function()
  require("bandleader").pick_node()
end, vim.tbl_extend("force", opts, { desc = "BandLeader: jump to node" }))
vim.keymap.set("n", "<localleader>blg", function()
  require("bandleader").pick_branch()
end, vim.tbl_extend("force", opts, { desc = "BandLeader: search git branches" }))
vim.keymap.set("n", "<localleader>bla", function()
  require("bandleader").pick_agent()
end, vim.tbl_extend("force", opts, { desc = "BandLeader: pick opencode agent" }))
vim.keymap.set("n", "<localleader>bls", function()
  require("bandleader").pick_skill()
end, vim.tbl_extend("force", opts, { desc = "BandLeader: pick skill (prompt injection)" }))
vim.keymap.set("n", "<localleader>bld", function()
  require("bandleader").diff({ vs_main = true })
end, vim.tbl_extend("force", opts, { desc = "BandLeader: diff worktree vs main" }))
vim.keymap.set("n", "<localleader>blf", function()
  require("bandleader").diff({})
end, vim.tbl_extend("force", opts, { desc = "BandLeader: diff worktree (working tree)" }))
vim.keymap.set("n", "<localleader>blF", function()
  require("bandleader").pick_changed()
end, vim.tbl_extend("force", opts, { desc = "BandLeader: pick changed file in worktree" }))
vim.keymap.set("n", "<localleader>blG", function()
  require("bandleader").lazygit()
end, vim.tbl_extend("force", opts, { desc = "BandLeader: lazygit in the worktree" }))
vim.keymap.set("n", "<localleader>bli", function()
  require("bandleader").pick_attach()
end, vim.tbl_extend("force", opts, { desc = "BandLeader: attach files/images to next prompt" }))
vim.keymap.set("n", "<localleader>blD", "<cmd>BandLeaderDeleteSession<cr>", vim.tbl_extend("force", opts, { desc = "BandLeader: delete current node's opencode session" }))
