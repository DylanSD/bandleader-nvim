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
