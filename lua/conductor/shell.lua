-- One process runner: run argv (or {"bash","-c",cmd}) with optional stdin/cwd/env.
-- `run` is synchronous (returns the combined output); `run_async` is non-blocking
-- (calls `cb(output)` on the main loop), mirroring llm.lua's vim.system pattern.
local M = {}

local function combine(result)
  local out = result.stdout or ""
  if result.stderr and result.stderr ~= "" then
    out = out .. "\n[stderr] " .. result.stderr
  end
  if result.code ~= 0 then
    out = out .. "\n[exit " .. tostring(result.code) .. "]"
  end
  if vim.trim(out) == "" then
    out = "(no output)"
  end
  return out
end

function M.run(argv, opts)
  opts = opts or {}
  return combine(vim.system(argv, { stdin = opts.stdin, cwd = opts.cwd, env = opts.env, text = true }):wait(opts.timeout or 20000))
end

function M.run_async(argv, opts, cb)
  opts = opts or {}
  vim.system(argv, { stdin = opts.stdin, cwd = opts.cwd, env = opts.env, text = true }, function(result)
    vim.schedule(function()
      cb(combine(result))
    end)
  end)
end

return M
