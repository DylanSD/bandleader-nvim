-- Test entry point. Run with:
--   nvim --headless --noplugin -u NONE --cmd "set rtp+=$PWD" -l tests/run.lua
-- Discovers every tests/*_spec.lua, runs it, and exits non-zero on any failure.
vim.opt.runtimepath:append(vim.fn.getcwd())

local T = require("tests.harness")

local specs = vim.fn.globpath(vim.fn.getcwd() .. "/tests", "*_spec.lua", false, true)
table.sort(specs)

for _, path in ipairs(specs) do
  local mod = "tests." .. vim.fn.fnamemodify(path, ":t:r")
  T._file = mod
  print("\n" .. mod)
  local ok, err = pcall(require, mod)
  if not ok then
    T.failed = T.failed + 1
    T.failures[#T.failures + 1] = mod .. " (load error) → " .. tostring(err)
    print("  FAIL (load error)\n       " .. tostring(err))
  end
end

if #T.failures > 0 then
  print("\n── failures ──")
  for _, f in ipairs(T.failures) do print("  " .. f) end
end

T.report()
