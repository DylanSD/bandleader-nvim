local T = require("tests.harness")
local M = require("bandleader")

T.test("_diff_cmd builds a worktree-scoped DiffviewOpen (working tree vs ranged)", function()
  T.eq(M._diff_cmd("/tmp/wt"), "DiffviewOpen -C/tmp/wt")
  T.eq(M._diff_cmd("/tmp/wt", "main...HEAD"), "DiffviewOpen -C/tmp/wt main...HEAD")
end)

T.test("_diff_cmd escapes spaces in the worktree path", function()
  local cmd = M._diff_cmd("/tmp/my wt")
  T.ok(cmd:find("-C/tmp/my\\ wt", 1, true), "space should be escaped: " .. cmd)
end)

T.test("_parse_changed merges porcelain + name-status into a unique, sorted list", function()
  local status = " M app/B.kt\n?? notes.md\nA  app/A.kt\n"
  local namestatus = "M\tapp/B.kt\nD\tinfra/Old.kt\n"
  local items = M._parse_changed(status, namestatus)
  -- app/B.kt appears in both sources → once; sorted by path
  T.eq(#items, 4)
  T.eq(items[1].path, "app/A.kt")
  T.eq(items[2].path, "app/B.kt")
  T.eq(items[3].path, "infra/Old.kt")
  T.eq(items[4].path, "notes.md")
  T.eq(items[3].status, "D")
end)

T.test("_parse_changed takes the new path for renames", function()
  local items = M._parse_changed("R  app/Old.kt -> app/New.kt\n", "")
  T.eq(#items, 1)
  T.eq(items[1].path, "app/New.kt")
end)

T.test("_parse_changed handles empty inputs", function()
  T.eq(M._parse_changed("", ""), {})
  T.eq(M._parse_changed(nil, nil), {})
end)

T.test("lazygit warns instead of throwing when not on a node", function()
  -- No registered node / tree cursor → no worktree to resolve; must not error.
  T.ok(pcall(M.lazygit), "lazygit should no-op gracefully without a node")
end)
