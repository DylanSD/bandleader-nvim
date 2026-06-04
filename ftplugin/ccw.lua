vim.bo.shiftwidth = 2
vim.bo.tabstop = 2
vim.bo.expandtab = true
vim.bo.commentstring = "# %s"
vim.wo.foldmethod = "indent"
vim.wo.foldlevel = 99

-- Auto-build when a working doc opens, so you don't have to run :ConductorBuild
-- each time. Deferred so the window layout is ready; skipped if it's already the
-- active doc, or if `auto_build = false` in setup().
local conductor = require("conductor")
if conductor.opts.auto_build ~= false then
  local bufnr = vim.api.nvim_get_current_buf()
  if conductor.state.bufnr ~= bufnr then
    vim.schedule(function()
      if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_get_current_buf() == bufnr then
        conductor.build()
      end
    end)
  end
end

local opts = { buffer = true, silent = true }
vim.keymap.set("n", "<localleader>cb", "<cmd>ConductorBuild<cr>", vim.tbl_extend("force", opts, { desc = "Conductor: build" }))
vim.keymap.set("n", "<localleader>co", "<cmd>ConductorOpen<cr>", vim.tbl_extend("force", opts, { desc = "Conductor: open split for node" }))
vim.keymap.set("n", "<localleader>cx", "<cmd>ConductorContext<cr>", vim.tbl_extend("force", opts, { desc = "Conductor: assemble phase context" }))
vim.keymap.set("n", "<localleader>cc", "<cmd>ConductorSend<cr>", vim.tbl_extend("force", opts, { desc = "Conductor: send node to LLM" }))
vim.keymap.set("n", "<localleader>cw", "<cmd>ConductorWorktree<cr>", vim.tbl_extend("force", opts, { desc = "Conductor: create git worktree under cursor" }))
vim.keymap.set("n", "<localleader>cn", function()
  require("conductor").pick_node()
end, vim.tbl_extend("force", opts, { desc = "Conductor: jump to node" }))
vim.keymap.set("n", "<localleader>ca", function()
  require("conductor").pick_action()
end, vim.tbl_extend("force", opts, { desc = "Conductor: run action" }))
vim.keymap.set("n", "<localleader>cg", function()
  require("conductor").pick_branch()
end, vim.tbl_extend("force", opts, { desc = "Conductor: search git branches" }))
