-- Minimal test harness. Run: nvim --headless --noplugin -u NONE --cmd "set rtp+=$PWD" -l tests/run.lua
local T = { passed = 0, failed = 0, failures = {}, _file = "?" }

local function deep_eq(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  for k, v in pairs(a) do if not deep_eq(v, b[k]) then return false end end
  for k in pairs(b) do if a[k] == nil then return false end end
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

function T.report()
  print(string.format("\n%d passed, %d failed", T.passed, T.failed))
  if T.failed > 0 then vim.cmd("cquit 1") else vim.cmd("quit") end
end

return T
