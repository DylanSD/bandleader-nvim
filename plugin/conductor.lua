if vim.g.loaded_conductor then
  return
end
vim.g.loaded_conductor = true

vim.filetype.add({
  extension = {
    ccdef = "ccdef", -- conductor config
    ccw = "ccw", -- conductor working doc
    ccwork = "ccw",
  },
})

local function conductor()
  return require("conductor")
end

vim.api.nvim_create_user_command("ConductorBuild", function()
  conductor().build()
end, { desc = "Expand the working doc, open the detail pane, and spawn worktree agents" })

vim.api.nvim_create_user_command("ConductorOpen", function()
  conductor().open_split()
end, { desc = "Focus the detail split for the marker under the cursor" })

vim.api.nvim_create_user_command("ConductorSync", function()
  conductor().sync()
end, { desc = "Rescan the working doc for [split <id>] markers and create chat buffers" })

vim.api.nvim_create_user_command("ConductorSend", function()
  conductor().send()
end, { desc = "Send the focused node's prompt to the LLM" })

vim.api.nvim_create_user_command("ConductorCompact", function(o)
  if o.range > 0 then
    conductor().compact(o.line1, o.line2)
  else
    conductor().compact()
  end
end, { range = true, desc = "Compact the buffer in place (visual range, or all)" })

vim.api.nvim_create_user_command("ConductorContext", function()
  conductor().assemble_context()
end, { desc = "Assemble the focused phase's baseline context (providers → summary)" })

vim.api.nvim_create_user_command("ConductorWorktree", function()
  conductor().create_worktree()
end, { desc = "Create the git worktree for the worktree under the cursor" })

vim.api.nvim_create_user_command("Conductor", function(o)
  conductor().run_action(o.args)
end, {
  nargs = 1,
  complete = function()
    return vim.tbl_keys(conductor().opts.actions or {})
  end,
  desc = "Run a named conductor action on the focused node",
})
