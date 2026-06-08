local T = require("tests.harness")
local M = require("bandleader")

-- Isolate HOME to an empty dir so discovery only sees this temp repo's files
-- (no real ~/.config/opencode or ~/.claude skills leaking in) — keeps tests deterministic.
vim.env.HOME = vim.fn.tempname()

-- Build a throwaway repo with a native opencode skill + agent, point a node at it.
-- Native layout: <repo>/.opencode/skills/<name>/SKILL.md  (discovery walks up from cwd).
local ROOT = vim.fn.tempname()
vim.fn.mkdir(ROOT .. "/.opencode/skills/demo", "p")
vim.fn.mkdir(ROOT .. "/.opencode/agents", "p")
vim.fn.mkdir(ROOT .. "/wt1", "p")
local f = io.open(ROOT .. "/.opencode/skills/demo/SKILL.md", "w")
f:write("---\nname: demo\ndescription: demo skill\n---\nRepo is ${repo}, cwd ${cwd}.\n\nDo: ${input}\n")
f:close()
local a = io.open(ROOT .. "/.opencode/agents/demo-agent.md", "w")
a:write("---\ndescription: demo agent\n---\nYou are a demo agent.\n")
a:close()

M.state.config = { repos = { myrepo = { name = "myrepo", root = ROOT } } }

local function fake_node(skill_line)
  T.register_node(M, "myrepo/wt1/plan/n", {
    "## n", "Goal: g", skill_line or "", "---", "--- user ---", "",
  })
  return "myrepo/wt1/plan/n"
end

T.test("render_skill returns nil when no Skill directive is set", function()
  local addr = fake_node("")
  T.is_nil(M.render_skill(addr, "hello"))
end)

T.test("render_skill strips frontmatter and substitutes placeholders", function()
  local addr = fake_node("Skill: demo")
  local body = M.render_skill(addr, "add locking")
  T.ok(not body:find("description:"), "frontmatter should be stripped")
  T.ok(body:find("Repo is myrepo, cwd " .. ROOT .. "/wt1%."), "repo/cwd not substituted: " .. body)
  T.ok(body:find("Do: add locking"), "${input} not substituted: " .. body)
end)

T.test("render_skill warns + returns nil for an unknown skill name", function()
  local addr = fake_node("Skill: nope")
  T.is_nil(M.render_skill(addr, "x"))
end)

T.test("render_history rebuilds the chat from opencode messages + a fresh user turn", function()
  -- Simulates a resync (e.g. after server-side compaction) without hitting opencode.
  T.register_node(M, "myrepo/wt1/plan/hist", { "---", "", "--- user ---", "", "stale buffer text" })
  local msgs = {
    { role = "user", parts = { { type = "text", text = "summary so far" } } },
    -- multi-line text must be split (nvim_buf_set_lines rejects embedded newlines)
    { role = "assistant", parts = { { type = "text", text = "line one\nline two" } } },
  }
  T.ok(M.render_history("myrepo/wt1/plan/hist", msgs), "should report it rendered")
  local chat = M.api.get("myrepo/wt1/plan/hist")
  T.eq(chat[1], "--- user ---")
  T.eq(chat[3], "summary so far")
  T.eq(chat[5], "--- assistant ---")
  T.eq(chat[7], "line one")
  T.eq(chat[8], "line two")
  T.eq(chat[#chat - 1], "--- user ---") -- ends with a fresh user turn (+ trailing blank)
end)

T.test("render_history returns false (no clobber) when the session has no messages", function()
  T.register_node(M, "myrepo/wt1/plan/empty", { "---", "", "--- user ---", "", "keep me" })
  T.ok(not M.render_history("myrepo/wt1/plan/empty", {}))
  T.eq(M.api.get("myrepo/wt1/plan/empty"), { "", "--- user ---", "", "keep me" })
end)

T.test("available_skills / available_agents discover the project's files", function()
  T.eq(M.available_skills("myrepo/wt1/plan/n"), { "demo" })
  T.eq(M.available_agents("myrepo/wt1/plan/n"), { "demo-agent" })
end)

T.test("update_header seeds the phase as Agent default + a one-example Skill hint; write-once", function()
  local addr = "myrepo/wt1/plan/seed"
  local buf = T.register_node(M, addr, { "---", "", "--- user ---", "", "" })
  M.update_header(addr, {})
  T.eq(M.header_directive(addr, "Agent"), "plan") -- phase is the seeded default
  T.is_nil(M.header_directive(addr, "Skill")) -- value blank; hint only
  local skill_line
  for _, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if l:match("^Skill:") then skill_line = l end
  end
  T.ok(skill_line:find("e.g. demo"), "skill hint should suggest one example: " .. tostring(skill_line))
  -- write-once: user edits, a second update_header must not clobber it
  M.set_header_directive(addr, "Agent", "custom")
  M.update_header(addr, { summary = "ignored" })
  T.eq(M.header_directive(addr, "Agent"), "custom")
end)
