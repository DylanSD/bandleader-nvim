-- Live ghost-text HUD for the streaming agent run.
-- Renders as virtual text right next to the live session's {{sessionId}} tag in
-- the .ccw buffer (left pane), driven by the server event stream.
-- ponytail: one active chat at a time (one detail window), so a single
-- module-level state is enough — no per-request map.
local M = {}

local uv = vim.uv or vim.loop
local ns = vim.api.nvim_create_namespace("bandleader_hud")

-- ── HUD state ───────────────────────────────────────────────────────────

-- Module-level HUD state: the buffer holding the tag, the line number,
-- a one-shot clear timer, and current run statistics.
local _buf = nil
local _line = nil
local _clear = nil
local _s = nil

-- ── Tool icons ──────────────────────────────────────────────────────────

-- Map tool names to display icons.
local TOOL_ICON = {
	bash = "💻",
	read_file = "📖",
	write_file = "✍️",
	list_dir = "📁",
	ask_user = "❓",
}

-- ── Run statistics ──────────────────────────────────────────────────────

-- Create a fresh run statistics table with initial values.
local function new_run_stats()
	return {
		status = "starting", -- starting|thinking|tool|waiting|done|error
		started = uv.now(),
		in_tok = 0,
		out_tok = 0,
		out_t0 = nil,
		out_tn = nil,
		tool = nil,
		puts = 0,
		gets = 0,
		msg = nil,
	}
end

-- Reset HUD state to a clean slate for a new run.
local function reset()
	_s = new_run_stats()
end

-- ── Formatting ──────────────────────────────────────────────────────────

-- Format a token count as "123" or "1.2k".
local function format_token_count(n)
	if n >= 1000 then
		return string.format("%.1fk", n / 1000)
	end
	return tostring(n)
end

-- ── Anchor finding ──────────────────────────────────────────────────────

-- Build the search needle for finding a session tag line.
local function build_session_tag_needle(sid)
	return "{{" .. sid
end

-- Search all loaded buffers for a line containing the session tag.
local function find_line_in_buffer(bufnr, needle)
	local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
	for i, line in ipairs(lines) do
		if line:find(needle, 1, true) then
			return bufnr, i - 1
		end
	end
end

-- Find the .ccw buffer line holding the live session's {{sid}} tag.
local function find_anchor(sid)
	local common = require("bandleader.logic.common")
	local needle = build_session_tag_needle(sid)
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if common.is_ccw_buffer(buf) then
			local found_buf, found_line = find_line_in_buffer(buf, needle)
			if found_buf then return found_buf, found_line end
		end
	end
end

-- ── Rendering ───────────────────────────────────────────────────────────

-- Render based on the current status field.
local function render_status_header(s)
	if s.status == "waiting" then return "⏳ WAITING ON YOU" end
	if s.status == "done" then return "✅ done" end
	if s.status == "error" then return "❌ " .. (s.msg or "error") end
	if s.status == "starting" then return "🎵 starting" end
	if s.status == "tool" then return (TOOL_ICON[s.tool] or "🔧") .. " " .. (s.tool or "tool") end
	return "🧠 thinking"
end

-- Format output throughput: "⬇ 1.2k @ 45 tok/s".
local function render_throughput(s)
	local secs = s.out_t0 and ((s.out_tn or uv.now()) - s.out_t0) / 1000 or 0
	local rate = secs > 0 and math.floor(s.out_tok / secs + 0.5) or 0
	return string.format("⬇ %s @ %d tok/s", format_token_count(s.out_tok), rate)
end

-- Format total run duration when done.
local function render_duration(s)
	return string.format("%.1fs", (uv.now() - s.started) / 1000)
end

-- Build display parts array from stats.
local function build_display_parts(s)
	local parts = { render_status_header(s) }
	if s.out_tok > 0 then
		parts[#parts + 1] = render_throughput(s)
	end
	if s.in_tok > 0 then
		parts[#parts + 1] = "⬆ " .. format_token_count(s.in_tok)
	end
	if s.puts > 0 or s.gets > 0 then
		parts[#parts + 1] = string.format("💾%d 📥%d", s.puts, s.gets)
	end
	if s.status == "done" then
		parts[#parts + 1] = render_duration(s)
	end
	return parts
end

-- Check whether all required state exists for rendering.
local function is_render_ready()
	return _s and _buf and _line and vim.api.nvim_buf_is_valid(_buf)
end

-- Get the highlight group for the current status.
local function get_hl_group()
	if _s.status == "waiting" then return "WarningMsg" end
	if _s.status == "error" then return "ErrorMsg" end
	if _s.status == "done" then return "DiagnosticOk" end
	return "Comment"
end

-- Render the HUD line as a human-readable string from stats.
function M._render_line(s)
	if not s then return "" end
	return table.concat(build_display_parts(s), "  ")
end

-- Render the HUD overlay on the buffer.
local function render()
	if not is_render_ready() then return end
	if _line >= vim.api.nvim_buf_line_count(_buf) then return end

	vim.api.nvim_buf_clear_namespace(_buf, ns, 0, -1)
	vim.api.nvim_buf_set_extmark(_buf, ns, _line, 0, {
		virt_text = { { "  " .. M._render_line(_s), get_hl_group() } },
		virt_text_pos = "eol",
	})
end

-- ── Public API ──────────────────────────────────────────────────────────

-- Stop and close a one-shot clear timer if one exists.
local function stop_clear_timer()
	if _clear then
		_clear:stop()
		_clear:close()
		_clear = nil
	end
end

-- Clear the virtual text overlay from the buffer.
local function clear_overlay()
	if _buf and vim.api.nvim_buf_is_valid(_buf) then
		vim.api.nvim_buf_clear_namespace(_buf, ns, 0, -1)
	end
end

-- Start a fresh run for the given session id (called when a CHAT_REQUEST is sent).
function M.begin(session_id)
	stop_clear_timer()
	reset()
	_buf, _line = find_anchor(session_id)
	render()
end

-- Clear the HUD: remove overlay and reset all state.
function M.clear()
	stop_clear_timer()
	clear_overlay()
	_s, _buf, _line = nil, nil, nil
end

-- ── Event-driven HUD updates ────────────────────────────────────────────

-- Check whether there is an active run to update.
local function has_active_run()
	return _s ~= nil
end

-- Get the message payload, defaulting to an empty table.
local function get_payload(msg)
	return msg.payload or {}
end

-- Update HUD state when a tool call starts.
local function handle_tool_call_start(p)
	_s.status, _s.tool = "tool", p.tool
end

-- Update HUD state when a tool call ends.
local function handle_tool_call_end()
	_s.status, _s.tool = "thinking", nil
end

-- Update token counts and timing from an LLM call completion.
local function handle_llm_call_post(p)
	_s.in_tok = _s.in_tok + (p.promptTokens or 0)
	local ct = p.completionTokens or 0
	if ct > _s.out_tok then
		_s.out_tok = ct
		_s.out_t0 = _s.out_t0 or _s.started
		_s.out_tn = uv.now()
	end
end

-- Update a single token from streamed LLM output.
local function handle_llm_token()
	local n = uv.now()
	_s.out_t0 = _s.out_t0 or n
	_s.out_tn = n
	_s.out_tok = _s.out_tok + 1
	if _s.status == "starting" then
		_s.status = "thinking"
	end
end

-- Detect memory operations from algorithm steps.
local function handle_algo_step(p)
	local op = (p.op or ""):lower()
	if p.phase ~= "post" and (op:find("inject") or op:find("recall")) then
		_s.gets = _s.gets + 1
	end
end

-- Count STORE actions to track memory writes.
local function count_store_actions(actions)
	for _, a in ipairs(actions or {}) do
		if a.type == "STORE" then
			_s.puts = _s.puts + 1
		end
	end
end

-- Set the HUD to "waiting" for user input.
local function set_waiting_status()
	_s.status = "waiting"
end

-- Handle AGENT_STATUS events.
function M._update_from_agent_status(p)
	local st = p.status
	if st == "Completed" then
		_s.status = "done"
	elseif st == "Failed" then
		_s.status, _s.msg = "error", p.message
	elseif _s.status ~= "tool" then
		_s.status = "thinking"
	end
end

-- Handle LLM_CALL events.
function M._update_from_llm_call(p)
	if p.phase == "post" then
		handle_llm_call_post(p)
	elseif _s.status ~= "tool" then
		_s.status = "thinking"
	end
end

-- Handle TOOL_CALL events (pre/post phase).
function M._update_from_tool_call(p)
	if p.phase == "pre" then
		handle_tool_call_start(p)
	else
		handle_tool_call_end()
	end
end

-- Update HUD from a server event.
local function update_from_event(t, p, msg)
	if t == "AGENT_STATUS" then
		M._update_from_agent_status(p)
	elseif t == "LLM_CALL" then
		M._update_from_llm_call(p)
	elseif t == "LLM_TOKEN" then
		handle_llm_token()
	elseif t == "TOOL_CALL" then
		M._update_from_tool_call(p)
	elseif t == "ALGO_STEP" then
		handle_algo_step(p)
	elseif t == "ACTION" then
		count_store_actions(msg.actions)
	elseif t == "QUESTION" or t == "DESTRUCTIVE_CONFIRM" then
		set_waiting_status()
	elseif t == "LLM_COMPLETE" then
		_s.status = "done"
	elseif t == "LLM_ERROR" or t == "ERROR" then
		_s.status, _s.msg = "error", p.error
	end
end

-- Drive the HUD from the server event stream. Called for every ServerMessage.
function M.on_event(t, msg)
	if not has_active_run() then return end
	local p = get_payload(msg)
	update_from_event(t, p, msg)
	render()
end

return M
