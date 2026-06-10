local T = require("tests.harness")
local M = require("bandleader") -- composing init wires M.marker_id (from core/ui)

T.test("marker_id slugifies a {{Label: summary}} marker", function()
  T.eq(M.marker_id("  {{Plan: design the data flow}}"), "plan")
  T.eq(M.marker_id("{{loan-issue: x}}"), "loan-issue")
end)

T.test("marker_id handles the bare {{label}} form (no colon)", function()
  T.eq(M.marker_id("{{durable link}}"), "durable-link")
end)

T.test("marker_id returns nil on a non-marker line", function()
  T.is_nil(M.marker_id("ypf/worktree-a"))
end)

T.test("spinner_char advances with the frame counter", function()
  M._spin.frame = 1
  local a = M.spinner_char()
  M._spin.frame = 5
  local b = M.spinner_char()
  T.ok(a ~= b, "expected a different frame char")
end)

T.test("start_spinner marks an address in flight; stop_spinner clears it", function()
  M._spin.addrs = {}
  M.start_spinner("ypf/wt/plan/x")
  T.ok(M._spin.addrs["ypf/wt/plan/x"], "address should be marked in flight")
  M.stop_spinner("ypf/wt/plan/x")
  T.is_nil(M._spin.addrs["ypf/wt/plan/x"])
end)

T.test("render_help adds a virtual-line cheatsheet, and show_help=false clears it", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "ypf", "  wt", "    {{x: y}}" })
  local ns = vim.api.nvim_get_namespaces()["bandleader-help"]
  M.opts.show_help = true
  M.render_help(buf)
  local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
  T.eq(#marks, 1)
  T.ok(marks[1][4].virt_lines and #marks[1][4].virt_lines >= 4, "expected several help lines")
  M.opts.show_help = false
  M.render_help(buf)
  T.eq(#vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}), 0)
  M.opts.show_help = true
end)

T.test("tree ghost shows session totals + current turn (set_totals + _usage)", function()
  local addr = "g/wt/plan/n"
  T.register_node(M, addr, { "## n", "---", "--- user ---" })
  -- Put a marker line in the tree buffer so render_ghost can find the row.
  M.state.bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(M.state.bufnr, 0, -1, false, { "g", "  wt", "    plan", "      {{n: x}}" })
  M.state.ids[addr] = "n"
  M.state.stats_marks = M.state.stats_marks or {}
  M._totals[addr] = { up = 1000, down = 200 } -- cumulative session
  M._usage[addr] = { up = 50, down = 30 } -- current turn
  M.refresh_tokens(addr)
  local ns = vim.api.nvim_get_namespaces()["bandleader-stats"]
  local m = vim.api.nvim_buf_get_extmarks(M.state.bufnr, ns, 0, -1, { details = true })
  local txt = m[1] and m[1][4].virt_text[1][1] or ""
  T.ok(txt:find("↑1.1k"), "shows total+turn up (1050): " .. txt) -- 1000+50=1050 → 1.1k
  T.ok(txt:find("↓230"), "shows total+turn down (230): " .. txt)
  T.ok(not txt:find("idle") and not txt:find("busy"), "no status text")
end)

T.test("render_worktrees ghosts each worktree line: created (branch ⇢ base ↑N) vs not", function()
  M.state.config = { repos = { ypf = { name = "ypf", root = "/tmp/ypf" } } }
  M.state.bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(M.state.bufnr, 0, -1, false, {
    "---", "bandleader: x", "repos:", "  ypf: ~/ydev/ypf", "---",
    "ypf", "  yfuds_108", "    plan", "      {{n: x}}", "  not_made",
  })
  M._wt_status = {
    ["/tmp/ypf/yfuds_108"] = { created = true, branch = "yfuds_108", base = "main", ahead = 3 },
    ["/tmp/ypf/not_made"] = { created = false },
  }
  M.render_worktrees()
  local ns = vim.api.nvim_get_namespaces()["bandleader-worktree"]
  local by_row = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(M.state.bufnr, ns, 0, -1, { details = true })) do
    by_row[m[2]] = m[4].virt_text[1][1]
  end
  T.ok((by_row[6] or ""):find("✓ yfuds_108 ⇢ main ↑3"), "created feature branch: " .. (by_row[6] or "nil"))
  T.ok((by_row[9] or ""):find("○ not created"), "missing worktree: " .. (by_row[9] or "nil"))
  -- the `repos:` frontmatter line (row 4, `  ypf: …`) must NOT be ghosted as a worktree
  T.is_nil(by_row[3], "frontmatter repos block is skipped")
end)

T.test("reset_detail clears the header cache so rebuilt buffers re-render headers", function()
  -- Simulate a prior session: header marked written, then a rebuild.
  M._header_cache = { ["a/b/c/d"] = { _header_written = true } }
  M.state.buffers, M.state.detail_win = {}, nil
  M.reset_detail()
  T.eq(M._header_cache, {}) -- write-once guard reset → fresh buffers get headers
end)

T.test("meter_text formats tokens, raw context, and context percentage", function()
  M.opts.opencode.context_limit = nil
  M._usage["m/n/o/p"] = { up = 1200, down = 300, ctx_used = 1500 }
  T.eq(M.meter_text("m/n/o/p"), "↑1.2k ↓300 · ctx 1.5k")
  M._usage["m/n/o/p"].ctx_total = 200000 -- 1500/200000 → 1%
  T.eq(M.meter_text("m/n/o/p"), "↑1.2k ↓300 · ctx 1%")
  T.eq(M.meter_text("no-such-address"), "")
end)

T.test("decorate_turns highlights user and assistant marker lines distinctly", function()
  local buf = T.register_node(M, "a/b/c/d", {
    "---", "", "--- user ---", "", "hi", "", "--- assistant ---", "", "yo",
  })

  M.decorate_turns("a/b/c/d")

  local ns = vim.api.nvim_get_namespaces()["bandleader-turns"]
  local groups = {} -- row(0-indexed) -> hl_group
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
    groups[m[2]] = m[4].hl_group
  end
  T.eq(groups[2], "BandLeaderUserTurn") -- "--- user ---" is row 2
  T.eq(groups[6], "BandLeaderAssistantTurn") -- "--- assistant ---" is row 6
end)
