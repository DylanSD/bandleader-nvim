local T = require("tests.harness")
local cdoc = require("bandleader.cdoc")

T.test("parse reads the bandleader name and inline repos from frontmatter", function()
  local doc = cdoc.parse({
    "---",
    "bandleader: My Board",
    "repos:",
    "  ypf: ~/ydev/ypf",
    "---",
  })
  T.eq(doc.bandleader, "My Board")
  T.eq(doc.inline_repos.ypf, vim.fn.expand("~/ydev/ypf"))
end)

T.test("parse still accepts the legacy `conductor:` key", function()
  local doc = cdoc.parse({ "---", "conductor: Legacy", "---" })
  T.eq(doc.bandleader, "Legacy")
end)

T.test("parse builds the repo/worktree tree from indented body lines", function()
  local doc = cdoc.parse({
    "---", "bandleader: x", "---",
    "ypf",
    "  worktree-a",
    "  worktree-b",
    "nimbus",
    "  main",
  })
  T.eq(#doc.repos, 2)
  T.eq(doc.repos[1].name, "ypf")
  T.eq(doc.repos[1].worktrees, { "worktree-a", "worktree-b" })
  T.eq(doc.repos[2].name, "nimbus")
end)
