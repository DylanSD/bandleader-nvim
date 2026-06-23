local M = {}

local _uv = vim.uv or vim.loop
local log = require("bandleader.log")

-- Module-level connection state
local _handle = nil
local _connected = false
local _pending = ""
local _on_message = nil
local _timer = nil
local _reconnect_delay = 2000
local _host = nil
local _port = nil

-- ── Reconnection ────────────────────────────────────────────────────────

-- Stop and close any existing reconnect timer.
local function stop_existing_timer()
	if _timer then
		_timer:stop()
		_timer:close()
		_timer = nil
	end
end

-- Schedule a reconnect with exponential back-off (capped at 30s).
local function schedule_reconnect()
	stop_existing_timer()
	_timer = _uv.new_timer()
	_timer:start(_reconnect_delay, 0, function()
		_reconnect_delay = math.min(_reconnect_delay * 2, 30000)
		_timer:close()
		_timer = nil
		M._do_connect()
	end)
end

-- ── TCP cleanup ─────────────────────────────────────────────────────────

-- Close the TCP handle and reset connection state.
local function close_connection()
	if _handle then
		_handle:close()
		_handle = nil
	end
	_connected = false
	_pending = ""
end

-- ── Read handling ───────────────────────────────────────────────────────

-- Handle a read error by closing the connection and scheduling reconnect.
local function handle_read_error(err)
	_connected = false
	if _handle then _handle:close(); _handle = nil end
	log.warn("tcp", err and ("read error: " .. err) or "disconnected")
	schedule_reconnect()
end

-- Check whether a line from the socket is non-empty and has a message handler.
local function should_process(line)
	return line ~= "" and _on_message ~= nil
end

-- Parse a JSON line into a message table. Returns true if successful.
local function parse_json_message(line)
	local ok, msg = pcall(vim.json.decode, line)
	if ok then
		vim.schedule(function()
			_on_message(msg)
		end)
	end
	return ok
end

-- Process one complete newline-delimited message from the buffer.
local function process_message(line)
	if should_process(line) then
		parse_json_message(line)
	end
end

-- Extract and process all complete messages from the pending buffer.
local function process_pending_buffer()
	while true do
		local nl = _pending:find("\n")
		if not nl then break end
		local line = _pending:sub(1, nl - 1)
		_pending = _pending:sub(nl + 1)
		process_message(line)
	end
end

-- Handle data received from the TCP socket.
local function _on_read(err, data)
	if err or not data then
		handle_read_error(err)
		return
	end
	_pending = _pending .. data
	process_pending_buffer()
end

-- ── Connection ──────────────────────────────────────────────────────────

-- Send a CONNECT message after a successful TCP connection.
local function send_connect_message()
	local core = require("bandleader")
	local rid = core.send("CONNECT", {
		cwd = core.opts.cwd or vim.fn.getcwd(),
		neovimVersion = tostring(vim.version()),
	})
	log.info("tcp", "CONNECT sent requestId=" .. (rid or "nil"))
end

-- Called when the TCP connection is successfully established.
local function on_connection_established()
	_connected = true
	_reconnect_delay = 2000
	_handle:read_start(_on_read)
	log.info("tcp", "connected to " .. _host .. ":" .. _port .. ", sending CONNECT")
	vim.schedule(send_connect_message)
end

-- Execute the actual TCP connection attempt.
local function _do_connect()
	close_connection()
	_handle = _uv.new_tcp()
	_handle:connect(_host, _port, function(err)
		if err then
			_handle:close()
			_handle = nil
			log.warn("tcp", "connect failed: " .. err)
			schedule_reconnect()
			return
		end
		on_connection_established()
	end)
end

function M._do_connect()
	_do_connect()
end

-- Connect to a WebSocket server at the given host and port.
function M.connect(host, port, on_message)
	_host = host
	_port = port
	_on_message = on_message
	M._do_connect()
end

-- ── Disconnection ───────────────────────────────────────────────────────

-- Stop the reconnect timer and close the connection.
function M.disconnect()
	stop_existing_timer()
	close_connection()
end

-- ── Connection state queries ────────────────────────────────────────────

-- Check whether the TCP connection is currently active.
function M.connected()
	return _connected
end

-- Check whether a connection attempt is in progress but not yet established.
function M.connecting()
	return _handle ~= nil and not _connected
end

-- ── Sending ─────────────────────────────────────────────────────────────

-- Encode a message table as JSON and append a newline delimiter.
local function encode_message(msg)
	return vim.json.encode(msg) .. "\n"
end

-- Log a write error with a helpful message.
local function log_write_error(err, context)
	log.warn("tcp", context and (context .. ": " .. err) or ("write error: " .. err))
end

-- Check whether the connection is ready to send messages.
local function can_send()
	return _connected and _handle ~= nil
end

-- Send a message over the TCP socket. Returns true on success, false on failure.
function M.send(msg)
	if not can_send() then
		log.warn("tcp", "not connected")
		return false
	end

	local ok, err = pcall(function()
		_handle:write(encode_message(msg), function(write_err)
			if write_err then log_write_error(write_err) end
		end)
	end)

	if not ok then log_write_error(err) end
	return ok
end

return M
