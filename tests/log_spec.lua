local T = require("tests.harness")
local log = require("bandleader.log")

-- The log buffer is a scratch buffer, which always retains a leading blank line,
-- so we assert on content rather than exact line counts.
local function nonblank()
  local buf = vim.fn.bufnr("bandleader://log")
  local out = {}
  for _, l in ipairs(buf ~= -1 and vim.api.nvim_buf_get_lines(buf, 0, -1, false) or {}) do
    if l ~= "" then out[#out + 1] = l end
  end
  return out
end

T.test("append writes a tagged, timestamped entry", function()
  log.clear()
  log.append("send", "hello world")
  local lines = nonblank()
  T.eq(#lines, 1)
  T.ok(lines[1]:find("send"), "missing tag")
  T.ok(lines[1]:find("hello world"), "missing message")
end)

T.test("a multi-line message produces one entry per text line", function()
  log.clear()
  log.append("sse", "line one\nline two")
  T.eq(#nonblank(), 2)
end)

T.test("clear removes all entries", function()
  log.append("x", "stuff")
  log.clear()
  T.eq(nonblank(), {})
end)
