local T = require("tests.harness")
local store = require("bandleader.store")

-- Pin a temp config home so path()/meta_path() don't touch the real ~/.config.
local TMP = vim.fn.tempname()
vim.env.XDG_CONFIG_HOME = TMP

T.test("path slugifies the board name and lands under bandleader/<slug>", function()
  local p = store.path("My Board!", "ypf/wt/plan/discussion")
  T.ok(vim.endswith(p, "/bandleader/my-board/ypf/wt/plan/discussion.md"), "unexpected path: " .. p)
end)

T.test("meta_path puts metadata files beside the node dir, not under it", function()
  local p = store.meta_path("Demo", "sessions.json")
  T.ok(vim.endswith(p, "/bandleader/demo/sessions.json"), "unexpected meta path: " .. p)
end)

T.test("write then read round-trips a line array", function()
  local p = store.meta_path("Demo", "rt.txt")
  store.write(p, { "alpha", "beta", "gamma" })
  T.eq(store.read(p), { "alpha", "beta", "gamma" })
end)
