-- Tools are executable scripts (bash or anything with a shebang). The agent
-- requests one by name with an `input` string; we run the script with that
-- string on stdin, in the worktree's cwd, and return its stdout as the result.
-- Define a new tool = drop a script in a tools dir. No plugin code changes.
local paths = require("conductor.paths")
local shell = require("conductor.shell")

local M = {}

---Directories searched for tool scripts: each `global.tools` entry plus the
---conventional `<config>/tools`.
local function tool_dirs(config)
  local dirs = {}
  for _, entry in ipairs(config.global.tools or {}) do
    dirs[#dirs + 1] = paths.resolve(entry, config.dir)
  end
  dirs[#dirs + 1] = vim.fs.joinpath(config.dir, "tools")
  return dirs
end

---List all tool script names across the configured tool dirs (for pickers).
function M.list(config)
  local names, seen = {}, {}
  for _, dir in ipairs(tool_dirs(config)) do
    for _, file in ipairs(vim.fn.globpath(dir, "*", false, true)) do
      local name = vim.fn.fnamemodify(file, ":t")
      if vim.fn.filereadable(file) == 1 and not seen[name] then
        seen[name] = true
        names[#names + 1] = name
      end
    end
  end
  return names
end

---Resolve a tool name to a script path.
function M.resolve(name, config)
  for _, dir in ipairs(tool_dirs(config)) do
    local path = vim.fs.joinpath(dir, name)
    if vim.fn.filereadable(path) == 1 then
      return path
    end
  end
  return nil
end

---First `# ` comment line of a script, used as the tool description.
function M.describe(script)
  local handle = io.open(script, "r")
  if not handle then
    return nil
  end
  for line in handle:lines() do
    if not line:match("^#!") then
      local description = line:match("^#%s*(.+)")
      handle:close()
      return description
    end
  end
  handle:close()
  return nil
end

---Run a tool script with `input` on stdin, in `cwd`; return its stdout.
---The approved/banned policy is exposed via env so a tool can self-check.
function M.run(script, input, cwd, policy)
  local env = vim.tbl_extend("force", vim.fn.environ(), {
    CONDUCTOR_APPROVED = table.concat((policy and policy.approved) or {}, "\n"),
    CONDUCTOR_BANNED = table.concat((policy and policy.banned) or {}, "\n"),
  })
  return shell.run({ script }, { stdin = input or "", cwd = cwd, env = env })
end

return M
