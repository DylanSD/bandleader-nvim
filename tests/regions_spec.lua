local T = require("tests.harness")
local regions = require("bandleader.regions")

T.test("is_user / is_assistant tolerate dash count and spacing", function()
  T.ok(regions.is_user("--- user ---"))
  T.ok(regions.is_user("----  user ----"))
  T.ok(regions.is_assistant("--- assistant ---"))
  T.ok(not regions.is_user("--- assistant ---"))
  T.ok(not regions.is_user("just some text"))
end)

T.test("split separates template (above ---) from chat (below)", function()
  local r = regions.split({ "## Title", "Goal: x", "---", "--- user ---", "hello" })
  T.eq(r.divider_row, 3)
  T.eq(r.template, { "## Title", "Goal: x" })
  T.eq(r.chat, { "--- user ---", "hello" })
end)

T.test("last_user_text returns text after the final user marker", function()
  local lines = { "--- user ---", "first", "--- assistant ---", "reply", "--- user ---", "second line" }
  T.eq(regions.last_user_text(lines), "second line")
end)

T.test("build_conversation pairs each turn's text in order", function()
  local lines = { "--- user ---", "hi", "--- assistant ---", "yo" }
  T.eq(regions.build_conversation(lines), { "hi", "yo" })
end)

T.test("ASSISTANT_MARK is recognized as an assistant turn", function()
  T.ok(regions.is_assistant(regions.ASSISTANT_MARK))
  T.ok(regions.is_turn(regions.ASSISTANT_MARK))
  T.ok(not regions.is_user(regions.ASSISTANT_MARK))
end)
