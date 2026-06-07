local T = require("tests.harness")
local M = require("bandleader")

-- Register a fake node buffer so buf_for(address) resolves. Returns (address, buf).
local function fake_node(lines)
  local buf = T.register_node(M, "a/b/plan/n", lines)
  return "a/b/plan/n", buf
end

T.test("set_header_directive inserts a new Agent line under the header content", function()
  local addr = fake_node({ "## n", "Goal: do x", "", "---", "--- user ---", "", "" })
  M.set_header_directive(addr, "Agent", "build")
  T.eq(M.header_directive(addr, "Agent"), "build")
end)

T.test("set_header_directive replaces an existing directive rather than duplicating", function()
  local addr, buf = fake_node({ "## n", "Goal: do x", "Agent: plan", "", "---", "--- user ---", "" })
  M.set_header_directive(addr, "Agent", "review")
  T.eq(M.header_directive(addr, "Agent"), "review")
  -- exactly one Agent: line remains
  local all = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local count = 0
  for _, l in ipairs(all) do if l:match("^Agent:") then count = count + 1 end end
  T.eq(count, 1)
end)

T.test("header_context excludes routing directives but keeps free-text context", function()
  local addr = fake_node({
    "## n", "Goal: do x", "Agent: build", "Model: opus",
    "remember the rate limit is 5rps", "",
    "---", "--- user ---", "",
  })
  T.eq(M.header_context(addr), "remember the rate limit is 5rps")
end)

T.test("header_directive returns nil when the key is absent", function()
  local addr = fake_node({ "## n", "Goal: do x", "", "---", "--- user ---", "" })
  T.is_nil(M.header_directive(addr, "Agent"))
end)

T.test("header_directive strips the seeded '# a · b · c' hint from the value", function()
  local addr = fake_node({ "## n", "Agent: build   # build · plan · review", "---", "--- user ---", "" })
  T.eq(M.header_directive(addr, "Agent"), "build")
end)

T.test("a Skill line that is only a hint reads as no skill selected", function()
  local addr = fake_node({ "## n", "Skill:   # kotlin-implementation · testing", "---", "--- user ---", "" })
  T.is_nil(M.header_directive(addr, "Skill"))
end)

T.test("decorate_header adds keymap ghost text on the Agent and Skill lines", function()
  local addr, buf = fake_node({ "## n", "Agent: build", "Skill:", "---", "--- user ---", "" })
  M.decorate_header(addr)
  local ns = vim.api.nvim_get_namespaces()["bandleader-hints"]
  local rows = {} -- row(0-indexed) -> virt_text string
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
    rows[m[2]] = m[4].virt_text[1][1]
  end
  T.ok(rows[1] and rows[1]:find("bla"), "Agent line should hint <ll>bla")
  T.ok(rows[2] and rows[2]:find("bls"), "Skill line should hint <ll>bls")
end)
