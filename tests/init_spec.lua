local T = require("tests.harness")
local M = require("bandleader")

-- resolve_node only reads M.state.config, so we can stub it directly.
M.state.config = {
  repos = {
    ypf = { name = "ypf", root = "/tmp/ypf", agents = { plan = { agent = "planner" } } },
  },
}

T.test("resolve_node splits the address and resolves repo cwd", function()
  local n = M.resolve_node("ypf/wt1/plan/discussion")
  T.eq(n.repo, "ypf")
  T.eq(n.worktree, "wt1")
  T.eq(n.phase, "plan")
  T.eq(n.node, "discussion")
  T.eq(n.cwd, "/tmp/ypf/wt1")
  T.eq(n.agent_config, { agent = "planner" })
end)

T.test("resolve_node returns nil cwd for an unknown repo", function()
  local n = M.resolve_node("nope/wt/plan/x")
  T.is_nil(n.repo_config)
  T.is_nil(n.cwd)
end)

T.test("rescan re-reads the frontmatter so a newly-added repo appears (save-to-rebuild)", function()
  M.state.bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(M.state.bufnr, 0, -1, false, {
    "---", "bandleader: x", "repos:", "  ypf: ~/ydev/ypf", "---", "ypf",
  })
  M.rescan()
  T.ok(M.state.config.repos.ypf ~= nil, "ypf present after first scan")
  -- add a repo (as a save would) and rescan → picked up without a full rebuild
  vim.api.nvim_buf_set_lines(M.state.bufnr, 4, 4, false, { "  nimbus: ~/ydev/nimbus" })
  M.rescan()
  T.ok(M.state.config.repos.nimbus ~= nil, "newly-added repo picked up on rescan")
end)
