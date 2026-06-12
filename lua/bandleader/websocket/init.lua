local M = {}

local _uv = vim.uv or vim.loop
local log = require("bandleader.log")
local _relay_pid = nil
local _relay_connected = false
local _relay_reconnect_delay = 2000
local _disconnect_fn = nil

local _pid_file = vim.fn.stdpath("state") .. "/bandleader-relay.pid"

local function _kill_orphan()
  local f = io.open(_pid_file, "r")
  if not f then return end
  local pid = tonumber(f:read("*l"))
  f:close()
  if pid then
    log.info("websocket", "killing orphan relay pid=" .. pid)
    pcall(function() _uv.kill(pid, 9) end)
  end
  os.remove(_pid_file)
end

local function _write_pid(pid)
  local f = io.open(_pid_file, "w")
  if f then f:write(tostring(pid) .. "\n"); f:close() end
end

local function _clear_pid()
  os.remove(_pid_file)
end

local function _find_relay()
  local this_dir = vim.fs.dirname(debug.getinfo(1).source:sub(2))
  local found = vim.fs.find("london-relay.cjs", {
    path = this_dir,
    upward = false,
    type = "file",
  })
  return found[1] or vim.fs.joinpath(this_dir, "london-relay.cjs")
end

function M.connect(base_url, on_message)
  if not base_url then return function() end end
  if _disconnect_fn then _disconnect_fn() end
  _kill_orphan()

  local relay_script = _find_relay()
  if not relay_script then
    log.error("websocket", "relay script not found")
    return function() end
  end

  local pending = ""

  local function process_stdout(data)
    if not data then return end
    pending = pending .. data
    while true do
      local nl = pending:find("\n")
      if not nl then return end
      local line = pending:sub(1, nl - 1)
      pending = pending:sub(nl + 1)
      if line == "__connected__" then
        _relay_connected = true
        log.info("websocket", "relay connected, sending CONNECT")
        vim.schedule(function()
          local core = require("bandleader")
          local rid = core.send("CONNECT", {
            cwd = core.opts.cwd or vim.fn.getcwd(),
            neovimVersion = tostring(vim.version()),
          })
          log.info("websocket", "CONNECT sent requestId=" .. (rid or "nil"))
        end)
      elseif line ~= "" and on_message then
        local ok, msg = pcall(vim.json.decode, line)
        if ok then
          vim.schedule(function() on_message(msg) end)
        end
      end
    end
  end

  local reconnect_timer = _uv.new_timer()

  local function start_relay()
    reconnect_timer:stop()
    _relay_pid = vim.system({ "node", relay_script, base_url }, {
      stdout = function(_, data) process_stdout(data) end,
      stderr = function(_, data)
        if data and data ~= "" then
          log.warn("relay", data:gsub("\n$", ""))
        end
      end,
    }, function(result)
      _relay_connected = false
      _relay_pid = nil
      _clear_pid()
      if result.code ~= 0 then
        log.warn("websocket", "relay disconnected (code " .. result.code .. ")")
      end
      reconnect_timer:start(_relay_reconnect_delay, 0, function()
        _relay_reconnect_delay = math.min(_relay_reconnect_delay * 2, 30000)
        start_relay()
      end)
    end)
    if _relay_pid and _relay_pid.pid then
      _write_pid(_relay_pid.pid)
    end
  end

  start_relay()

  _disconnect_fn = function()
    _relay_connected = false
    if _relay_pid then
      pcall(function() _relay_pid:kill(9) end)
      _relay_pid = nil
    end
    _clear_pid()
    reconnect_timer:stop()
    reconnect_timer:close()
    _relay_reconnect_delay = 2000
    _disconnect_fn = nil
  end

  return _disconnect_fn
end

function M.disconnect()
  if _disconnect_fn then _disconnect_fn() end
end

function M.connected()
  return _relay_connected
end

function M.connecting()
  return _relay_pid ~= nil
end

function M.send(msg)
  if not _relay_pid then
    log.warn("websocket", "not connected to server")
    return false
  end
  local ok = pcall(function()
    _relay_pid:write(vim.json.encode(msg) .. "\n")
  end)
  return ok
end

return M
