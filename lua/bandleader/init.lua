local M = {}

-- ── Module-level state ──────────────────────────────────────────────────

-- Create a fresh application state table with all default fields.
local function new_state()
	return { address = nil, sessionId = nil, pending = {}, sessions = {}, kv = {} }
end

M.state = new_state()
M._request_counter = 0

-- ── Plugin configuration ────────────────────────────────────────────────

-- Register filetypes for .ccw and .ccdef files so vim recognizes them.
local function register_filetypes()
	vim.filetype.add({ extension = { ccw = "ccw", ccdef = "ccdef" } })
end
register_filetypes()

-- Default plugin options with sensible values.
local function default_opts()
	return {
		host = "127.0.0.1",
		port = 4096,
		cwd = nil,
		model = nil,
		agent = nil,
		sessions_dir = vim.fn.expand("~/.config/bandleader/chats/sessions"),
	}
end

M.opts = default_opts()

-- Merge user-provided options into the defaults.
function M.setup(opts)
	M.opts = vim.tbl_deep_extend("force", M.opts, opts or {})
end

-- ── WebSocket connection helpers ────────────────────────────────────────

-- Get the TCP connection module.
local function tcp_module()
	return require("bandleader.server.tcp")
end

-- Connect to a WebSocket server at the given host and port.
function M.connect(host, port)
	tcp_module().connect(host, port, M.route)
end

-- Disconnect from the WebSocket server.
function M.disconnect()
	tcp_module().disconnect()
end

-- Check whether the WebSocket connection is currently active.
function M.connected()
	return tcp_module().connected()
end

-- Build and send a message with an auto-incremented request ID.
-- Returns the requestId on success, or nil if the send failed.
local function build_and_send(msg_type, payload)
	M._request_counter = M._request_counter + 1
	local requestId = "req-" .. M._request_counter

	local message = {
		type = msg_type,
		sessionId = M.state.sessionId or "",
		requestId = requestId,
		payload = payload or {},
	}

	local ok = tcp_module().send(message)
	return ok and requestId or nil
end

function M.send(msg_type, payload)
	return build_and_send(msg_type, payload)
end

-- ── Server management ───────────────────────────────────────────────────

-- Check whether the server is already connected or currently connecting.
local function is_server_already_connected()
	local tcp = tcp_module()
	return tcp.connected() or tcp.connecting()
end

-- Start the embedded server and connect to it.
function M.start()
	if is_server_already_connected() then return end
	require("bandleader.server.server").spawn(M.opts)
end

-- Disconnect and shut down the server.
function M.shutdown()
	M.disconnect()
end

-- ── Message routing ─────────────────────────────────────────────────────

-- Load the response router module.
local function response_router()
	return require("bandleader.logic.response")
end

-- Find the first loaded .ccw buffer and send a CONTEXT_SYNC to it.
function M.sync_context_to_ccw_buffer()
	local common = require("bandleader.logic.common")
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if common.is_ccw_buffer(buf) then
			M.send_buffer(buf, "CONTEXT_SYNC")
			break
		end
	end
end

-- Route an incoming server message to the appropriate handler.
function M.route(msg)
	response_router().route(M.state, M.send, msg)

	if msg.type == "SESSION_READY" then
		M.sync_context_to_ccw_buffer()
	end
end

-- ── Send actions ────────────────────────────────────────────────────────

function M.send_buffer(bufnr, msg_type)
	return require("bandleader.logic.request").send_buffer(
		bufnr, msg_type, M.state, M.opts, M.send
	)
end

-- ── Buffer helpers ──────────────────────────────────────────────────────

function M.make_buf(opts)
	return require("bandleader.logic.common").make_buf(opts)
end

function M.buf_for(address)
	return require("bandleader.logic.common").buf_for(address)
end

-- ── Session management ──────────────────────────────────────────────────

-- Load the logging module.
local function log()
	return require("bandleader.log")
end

-- Check whether a session buffer reference is valid and usable.
local function is_valid_session_buf(session_id)
	local bufnr = M.state.sessions[session_id]
	local valid = bufnr ~= nil and vim.api.nvim_buf_is_valid(bufnr)
	log().info(
		"open_session",
		"sid=" .. session_id
			.. " bufnr=" .. tostring(bufnr)
			.. " valid=" .. tostring(valid)
	)
	return valid, bufnr
end

-- Check whether a buffer appears empty (single empty line).
local function is_buffer_empty(bufnr)
	local line_count = vim.api.nvim_buf_line_count(bufnr)
	if line_count <= 1 then
		local first_line = vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1] or ""
		return first_line == ""
	end
	return false
end

-- Populate an empty session buffer from a stored template.
local function fill_session_from_template(session_id, bufnr)
	local template = M.state.kv["session/" .. session_id]
	if template then
		local lines = vim.split(template, "\n", { plain = true })
		vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
	end
end

-- Open a session: find its buffer, populate it from a template if empty, and show it.
function M.open_session(session_id)
	local bufnr = M.state.sessions[session_id]
	local valid, _ = is_valid_session_buf(session_id)
	if not valid then return end

	if is_buffer_empty(bufnr) then
		fill_session_from_template(session_id, bufnr)
	end

	require("bandleader.logic.common").show_in_detail(M.state, bufnr)
end

-- ── Window helpers ──────────────────────────────────────────────────────

function M.show_in_detail(bufnr)
	return require("bandleader.logic.common").show_in_detail(M.state, bufnr)
end

function M.close_detail()
	require("bandleader.logic.common").close_detail(M.state)
end

return M
