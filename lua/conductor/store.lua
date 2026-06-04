-- Persists per-node content under $XDG_CONFIG_HOME/conductor/<conductor>/<address>.md
-- The working doc (.ccw) is just an index; the real chat/plan bodies live here
-- so they survive restarts and are git-able.
local M = {}

local function base_dir()
  local config_home = vim.env.XDG_CONFIG_HOME
  if not config_home or config_home == "" then
    config_home = vim.fn.expand("~/.config")
  end
  return vim.fs.joinpath(config_home, "conductor")
end

local function slug(name)
  return (name or "conductor"):lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
end

---Path to a node's content file, creating the parent directory if missing.
---@param conductor_name string
---@param address string e.g. "ypf/worktree1/plan/discussion"
---@return string
function M.path(conductor_name, address)
  local path = vim.fs.joinpath(base_dir(), slug(conductor_name), address .. ".md")
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  return path
end

---Path to a conductor-level metadata file (e.g. "folds.json"), not a node body.
---@param conductor_name string
---@param file string
---@return string
function M.meta_path(conductor_name, file)
  local path = vim.fs.joinpath(base_dir(), slug(conductor_name), file)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  return path
end

function M.read(path)
  local lines = {}
  local handle = io.open(path, "r")
  if not handle then
    return lines
  end
  for line in handle:lines() do
    table.insert(lines, line)
  end
  handle:close()
  return lines
end

function M.append(path, line)
  local handle = io.open(path, "a")
  if not handle then
    return
  end
  handle:write(line .. "\n")
  handle:close()
end

---Append raw text (no implicit newline) -- used for streaming LLM output.
function M.append_raw(path, text)
  local handle = io.open(path, "a")
  if not handle then
    return
  end
  handle:write(text)
  handle:close()
end

function M.write(path, lines)
  local handle = io.open(path, "w")
  if not handle then
    return
  end
  handle:write(table.concat(lines, "\n"))
  if #lines > 0 then
    handle:write("\n")
  end
  handle:close()
end

return M
