-- Tiny dependency-free test harness. Run specs under `nvim --headless -l`.
-- Each spec file calls T.test("name", fn); assertions are T.eq / T.ok / T.is_nil.
-- tests/run.lua loads every *_spec.lua and calls T.report() (sets exit code).
local T = { passed = 0, failed = 0, failures = {}, _file = "?" }

---Deep-equal for the line-array / table values these modules produce.
local function deep_eq(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  for k, v in pairs(a) do
    if not deep_eq(v, b[k]) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

local function fmt(v)
  if type(v) == "table" then
    local ok, s = pcall(vim.inspect, v)
    return ok and s or tostring(v)
  end
  return tostring(v)
end

function T.test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    T.passed = T.passed + 1
    print(string.format("  ok   %s", name))
  else
    T.failed = T.failed + 1
    T.failures[#T.failures + 1] = T._file .. " :: " .. name .. "  →  " .. tostring(err)
    print(string.format("  FAIL %s\n       %s", name, tostring(err)))
  end
end

function T.eq(actual, expected, msg)
  if not deep_eq(actual, expected) then
    error((msg or "values differ") .. "\n       expected: " .. fmt(expected) .. "\n       actual:   " .. fmt(actual), 2)
  end
end

function T.ok(cond, msg)
  if not cond then error(msg or "expected truthy value", 2) end
end

function T.is_nil(v, msg)
  if v ~= nil then error((msg or "expected nil") .. ", got " .. fmt(v), 2) end
end

---Create a scratch buffer with `lines` and register it as a node at `address`
---in M.state (ids + buffers), so buf_for / entry_of / header_* resolve it.
---Returns the buffer handle.
function T.register_node(M, address, lines)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  local id = "id-" .. address:gsub("/", "-")
  M.state.ids[address] = id
  M.state.buffers[id] = { buf = buf, address = address, id = id }
  return buf
end

function T.report()
  print(string.format("\n%d passed, %d failed", T.passed, T.failed))
  if T.failed > 0 then
    vim.cmd("cquit 1")
  else
    vim.cmd("quit")
  end
end

return T
