local M = {}

local log = require("bandleader.log")
local common = require("bandleader.logic.common")

-- ── Logging ─────────────────────────────────────────────────────────────

-- Get a human-readable short name for a buffer.
local function buffer_short_name(bufnr)
	local name = vim.api.nvim_buf_get_name(bufnr)
	if name == "" then return "unnamed" end
	return vim.fn.fnamemodify(name, ":t")
end

-- Log a send action with buffer info.
local function log_send_action(bufnr, msg_type)
	log.info(
		"send",
		"buf " .. bufnr .. " (" .. buffer_short_name(bufnr) .. ") type=" .. msg_type
	)
end

-- ── Message building ────────────────────────────────────────────────────

-- Read all lines from a buffer and concatenate them.
local function get_buffer_content(bufnr)
	local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
	return table.concat(lines, "\n")
end

-- Get the current cursor position from the active window.
local function get_active_cursor()
	local cursor = vim.api.nvim_win_get_cursor(0)
	return { line = cursor[1], col = cursor[2] }
end

-- Build the payload to send to the server for a buffer.
local function build_buffer_payload(bufnr, msg_type)
	local name = vim.api.nvim_buf_get_name(bufnr)
	return {
		content = get_buffer_content(bufnr),
		name = name,
		bufnr = bufnr,
		cursor = get_active_cursor(),
	}
end

-- ── State management ────────────────────────────────────────────────────

-- Record a pending request, keyed by requestId, with the session address as value.
local function track_pending_request(state, requestId, address)
	if requestId and state.address then
		state.pending[requestId] = address
	end
end

-- Look up the session ID for a given buffer number.
local function find_session_id_for_buf(state, bufnr)
	for sid, buf in pairs(state.sessions or {}) do
		if buf == bufnr then
			return sid
		end
	end
	return nil
end

-- Start the HUD for a new chat session.
local function begin_hud_session(state, bufnr)
	local sid = find_session_id_for_buf(state, bufnr)
	if sid then
		require("bandleader.ui.hud").begin(sid)
	end
end

-- ── Public API ──────────────────────────────────────────────────────────

-- Send a buffer's content to the server as a chat message.
function M.send_buffer(bufnr, msg_type, state, opts, send_fn)
	if not common.buf_is_valid(bufnr) then
		log.warn("send", "invalid buffer")
		return
	end

	log_send_action(bufnr, msg_type)

	local requestId = send_fn(msg_type, build_buffer_payload(bufnr, msg_type))

	if requestId then
		track_pending_request(state, requestId, state.address)
		if msg_type == "CHAT_REQUEST" then
			begin_hud_session(state, bufnr)
		end
	end

	return requestId
end

return M
