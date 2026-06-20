local T   = require("tests.harness")
local hud = require("bandleader.ui.hud")

local function ev(t, payload, actions)
  hud.on_event(t, { type = t, payload = payload or {}, actions = actions or {} })
end

-- HUD state machine is independent of where it renders; assert on the rendered
-- line string via M._line(). begin("x") finds no .ccw anchor here, which is fine
-- — the stats still track and _line() reflects them.
local function L() return hud._line() end

T.test("starting → thinking → done lifecycle renders", function()
  hud.begin("x")
  T.ok(L():find("🎵 starting"), "shows starting")
  ev("AGENT_STATUS", { status = "Starting" })
  ev("LLM_CALL", { phase = "pre", model = "large" })
  T.ok(L():find("🧠 thinking"), "shows thinking")
  ev("LLM_COMPLETE", { fullResponse = "hi" })
  T.ok(L():find("✅ done"), "shows done")
  hud.clear()
end)

T.test("token burst counts output and reports a rate", function()
  hud.begin("x")
  for _ = 1, 5000 do ev("LLM_TOKEN", { token = "x" }) end
  local l = L()
  T.ok(l:find("⬇ 5.0k"), "counts 5000 tokens as 5.0k: " .. tostring(l))
  T.ok(l:find("tok/s"), "shows a rate")
  hud.clear()
end)

T.test("LLM_CALL post adds input tokens", function()
  hud.begin("x")
  ev("LLM_CALL", { phase = "post", promptTokens = 1234, completionTokens = 0 })
  T.ok(L():find("⬆ 1.2k"), "shows input tokens")
  hud.clear()
end)

T.test("tool call shows mapped emoji then clears on post", function()
  hud.begin("x")
  ev("TOOL_CALL", { phase = "pre", tool = "read_file" })
  T.ok(L():find("📖 read_file"), "shows tool")
  ev("TOOL_CALL", { phase = "post", tool = "read_file", result = "ok" })
  T.ok(not L():find("read_file"), "tool cleared after post")
  hud.clear()
end)

T.test("STORE action increments memory put counter", function()
  hud.begin("x")
  ev("LLM_TOKEN", { token = "x" })
  ev("ACTION", {}, { { type = "STORE", key = "k", value = "v" } })
  T.ok(L():find("💾1"), "shows one put")
  hud.clear()
end)

T.test("ALGO_STEP inject increments memory get counter", function()
  hud.begin("x")
  ev("LLM_TOKEN", { token = "x" })
  ev("ALGO_STEP", { phase = "pre", op = "inject", line = "inject(buffer)" })
  T.ok(L():find("📥1"), "shows one get")
  hud.clear()
end)

T.test("QUESTION puts HUD into WAITING ON YOU state", function()
  hud.begin("x")
  ev("LLM_TOKEN", { token = "x" })
  ev("QUESTION", { questionId = "q1", question = "pick one?" })
  T.ok(L():find("WAITING ON YOU"), "shows waiting state")
  hud.clear()
end)

T.test("LLM_ERROR shows error with message", function()
  hud.begin("x")
  ev("LLM_ERROR", { error = "boom" })
  T.ok(L():find("❌ boom"), "shows error text")
  hud.clear()
end)

T.test("renders virt_text on the {{sid}} line of a .ccw buffer", function()
  local b = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_buf_set_name(b, vim.fn.tempname() .. ".ccw")
  vim.api.nvim_buf_set_lines(b, 0, -1, false, { "header", "  {{durable-link: foo}}", "tail" })
  hud.begin("durable-link")
  ev("LLM_TOKEN", { token = "x" })
  local nsid = vim.api.nvim_get_namespaces()["bandleader_hud"]
  local marks = vim.api.nvim_buf_get_extmarks(b, nsid, 0, -1, { details = true })
  T.eq(#marks, 1, "one HUD mark")
  T.eq(marks[1][2], 1, "anchored to the tag line (0-indexed line 1)")
  T.ok(marks[1][4].virt_text[1][1]:find("🧠"), "virt_text carries the HUD line")
  hud.clear()
  vim.api.nvim_buf_delete(b, { force = true })
end)

T.test("on_event is a no-op when no run is active", function()
  hud.clear()
  ev("LLM_TOKEN", { token = "x" })  -- must not throw
  T.eq(L(), "", "no line without active run")
end)
