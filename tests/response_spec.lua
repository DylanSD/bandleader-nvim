local T = require("tests.harness")
local response = require("bandleader.logic.response")

local function make_state()
  return { sessions = {}, kv = {} }
end

local function make_buf(lines)
  local buf = vim.api.nvim_create_buf(false, true)
  if lines then vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines) end
  return buf
end

-- ── STORE ─────────────────────────────────────────────────────────────────────

T.test("STORE writes value to state.kv", function()
  local state = make_state()
  response.execute_actions({ { type = "STORE", key = "foo", value = "bar" } }, state)
  T.eq(state.kv["foo"], "bar")
end)

T.test("STORE with session/ key creates buffer in state.sessions", function()
  local state = make_state()
  response.execute_actions({ { type = "STORE", key = "session/my-sess", value = "tmpl" } }, state)
  T.ok(state.sessions["my-sess"] ~= nil, "session buffer should exist")
  T.ok(vim.api.nvim_buf_is_valid(state.sessions["my-sess"]), "buffer should be valid")
end)

T.test("STORE with non-session key does not create session buffer", function()
  local state = make_state()
  response.execute_actions({ { type = "STORE", key = "config/foo", value = "bar" } }, state)
  T.eq(next(state.sessions), nil, "sessions table should be empty")
end)

T.test("STORE with empty key is ignored", function()
  local state = make_state()
  response.execute_actions({ { type = "STORE", key = "", value = "bar" } }, state)
  T.eq(next(state.kv), nil, "kv should remain empty")
end)

T.test("second STORE for same session key updates kv but reuses buffer", function()
  local state = make_state()
  response.execute_actions({ { type = "STORE", key = "session/s1", value = "v1" } }, state)
  local first_buf = state.sessions["s1"]
  response.execute_actions({ { type = "STORE", key = "session/s1", value = "v2" } }, state)
  T.eq(state.sessions["s1"], first_buf, "buffer should be reused")
  T.eq(state.kv["session/s1"], "v2", "kv value should be updated")
end)

-- ── REPLACE_BUFFER ────────────────────────────────────────────────────────────

T.test("REPLACE_BUFFER overwrites buffer content", function()
  local state = make_state()
  local buf = make_buf({ "old line" })
  response.execute_actions({ { type = "REPLACE_BUFFER", bufnr = buf, content = "new\ncontent" } }, state)
  T.eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "new", "content" })
  vim.api.nvim_buf_delete(buf, { force = true })
end)

T.test("REPLACE_BUFFER is a no-op for invalid bufnr", function()
  local state = make_state()
  response.execute_actions({ { type = "REPLACE_BUFFER", bufnr = 99999, content = "x" } }, state)
end)

-- ── APPEND_BUFFER ───────────────────────────────────────────────────────────────

T.test("APPEND_BUFFER concatenates onto last line", function()
  local state = make_state()
  local buf = make_buf({ "hello" })
  response.execute_actions({ { type = "APPEND_BUFFER", bufnr = buf, content = " world" } }, state)
  T.eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "hello world" })
  vim.api.nvim_buf_delete(buf, { force = true })
end)

T.test("APPEND_BUFFER with newline in content splits into lines", function()
  local state = make_state()
  local buf = make_buf({ "start" })
  response.execute_actions({ { type = "APPEND_BUFFER", bufnr = buf, content = "\nnext line" } }, state)
  T.eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "start", "next line" })
  vim.api.nvim_buf_delete(buf, { force = true })
end)

-- ── INSERT_AT ─────────────────────────────────────────────────────────────────

T.test("INSERT_AT inserts lines at given position", function()
  local state = make_state()
  local buf = make_buf({ "line1", "line3" })
  response.execute_actions({ { type = "INSERT_AT", bufnr = buf, content = "line2", line = 1 } }, state)
  T.eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "line1", "line2", "line3" })
  vim.api.nvim_buf_delete(buf, { force = true })
end)
