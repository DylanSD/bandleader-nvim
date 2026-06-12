local M = {}

local _log_path = vim.fn.stdpath("state") .. "/bandleader.log"
local _file = nil

local function _ensure_file()
  if _file then return _file end
  _file = io.open(_log_path, "a")
  return _file
end

local function _timestamp()
  return os.date("%H:%M:%S")
end

local function _write(level, category, msg)
  local f = _ensure_file()
  if f then
    f:write(string.format("[%s] %-8s %s\n", _timestamp(), category, msg))
    f:flush()
  end
end

function M.info(category, msg)
  _write("INFO", category, msg)
end

function M.warn(category, msg)
  _write("WARN", category, msg)
  vim.schedule(function()
    vim.notify("BandLeader: " .. msg, vim.log.levels.WARN)
  end)
end

function M.error(category, msg)
  _write("ERROR", category, msg)
  vim.schedule(function()
    vim.notify("BandLeader: " .. msg, vim.log.levels.ERROR)
  end)
end

-- Like info but also shows a vim.notify popup.
function M.notify(category, msg)
  _write("INFO", category, msg)
  vim.schedule(function()
    vim.notify("BandLeader: " .. msg, vim.log.levels.INFO)
  end)
end

return M
