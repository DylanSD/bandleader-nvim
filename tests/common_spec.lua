local T = require("tests.harness")
local common = require("bandleader.logic.common")

local function S(text) return vim.split(text, "\n", { plain = true }) end

T.test("last_section is 'user' when buffer ends on a user turn", function()
  T.eq(common.last_section(S(
    "--- header ---\ngoal: x\n---\n\n--- user ---\nhello there")), "user")
end)

T.test("last_section follows the last opened section", function()
  T.eq(common.last_section(S(
    "--- user ---\nhi\n--- assistant ---\nreply")), "assistant")
end)

T.test("bare --- closes the section back to nil", function()
  T.eq(common.last_section(S("--- header ---\ngoal: x\n---")), nil)
end)

T.test("no section markers yields nil", function()
  T.eq(common.last_section(S("just some text\nno markers")), nil)
end)

T.test("trailing user section after a closed header sends", function()
  T.eq(common.last_section(S(
    "--- header ---\nalgorithm: planner\n---\n--- user ---\nask")), "user")
end)
