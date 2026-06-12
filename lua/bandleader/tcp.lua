local M = {}

local _uv = vim.uv or vim.loop
local log = require("bandleader.log")

local _handle = nil
local _connected = false
local _pending = ""
local _on_message = nil
local _timer = nil
local _reconnect_delay = 2000
local _host = nil
local _port = nil

local function _schedule_reconnect()
  if _timer then _timer:stop(); _timer:close() end
  _timer = _uv.new_timer()
  _timer:start(_reconnect_delay, 0, function()
    _reconnect_delay = math.min(_reconnect_delay * 2, 30000)
    _timer:close(); _timer = nil
    M._do_connect()
  end)
end

local function _on_read(err, data)
  if err or not data then
    _connected = false
    if _handle then _handle:close(); _handle = nil end
    log.warn("tcp", err and ("read error: " .. err) or "disconnected")
    _schedule_reconnect()
    return
  end
  _pending = _pending .. data
  while true do
    local nl = _pending:find("\n")
    if not nl then break end
    local line = _pending:sub(1, nl - 1)
    _pending = _pending:sub(nl + 1)
    if line ~= "" and _on_message then
      local ok, msg = pcall(vim.json.decode, line)
      if ok then vim.schedule(function() _on_message(msg) end) end
    end
  end
end

function M._do_connect()
  if _handle then _handle:close(); _handle = nil end
  _connected = false
  _pending = ""
  _handle = _uv.new_tcp()
  _handle:connect(_host, _port, function(err)
    if err then
      _handle:close(); _handle = nil
      log.warn("tcp", "connect failed: " .. err)
      _schedule_reconnect()
      return
    end
    _connected = true
    _reconnect_delay = 2000
    _handle:read_start(_on_read)
    log.info("tcp", "connected to " .. _host .. ":" .. _port .. ", sending CONNECT")
    vim.schedule(function()
      local core = require("bandleader")
      local rid = core.send("CONNECT", {
        cwd = core.opts.cwd or vim.fn.getcwd(),
        neovimVersion = tostring(vim.version()),
      })
      log.info("tcp", "CONNECT sent requestId=" .. (rid or "nil"))
    end)
  end)
end

function M.connect(host, port, on_message)
  _host = host
  _port = port
  _on_message = on_message
  M._do_connect()
end

function M.disconnect()
  if _timer then _timer:stop(); _timer:close(); _timer = nil end
  if _handle then _handle:close(); _handle = nil end
  _connected = false
  _reconnect_delay = 2000
end

function M.connected()
  return _connected
end

function M.connecting()
  return _handle ~= nil and not _connected
end

function M.send(msg)
  if not _connected or not _handle then
    log.warn("tcp", "not connected")
    return false
  end
  local ok, err = pcall(function()
    _handle:write(vim.json.encode(msg) .. "\n", function(write_err)
      if write_err then log.warn("tcp", "write error: " .. write_err) end
    end)
  end)
  if not ok then log.warn("tcp", "write error: " .. tostring(err)) end
  return ok
end

return M
