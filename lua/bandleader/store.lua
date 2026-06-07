-- File I/O and per-board metadata store: holds session maps and turn times
-- under $XDG_CONFIG_HOME/bandleader/<name>/. The working doc (.ccw) is just an
-- index; chat bodies live in opencode, so only metadata is persisted here.
local M = {}

local function base_dir()
  local config_home = vim.env.XDG_CONFIG_HOME
  if not config_home or config_home == "" then
    config_home = vim.fn.expand("~/.config")
  end
  return vim.fs.joinpath(config_home, "bandleader")
end

local function slug(name)
  return (name or "bandleader"):lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
end

---Path to a node's content file, creating the parent directory if missing.
---@param name string the board (bandleader) name
---@param address string e.g. "ypf/worktree1/plan/discussion"
---@return string
function M.path(name, address)
  local path = vim.fs.joinpath(base_dir(), slug(name), address .. ".md")
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  return path
end

---Path to a board-level metadata file (e.g. "sessions.json"), not a node body.
---@param name string the board (bandleader) name
---@param file string
---@return string
function M.meta_path(name, file)
  local path = vim.fs.joinpath(base_dir(), slug(name), file)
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
