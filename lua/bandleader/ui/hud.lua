-- Live ghost-text HUD for the streaming agent run.
-- Renders as virtual text right next to the live session's {{sessionId}} tag in
-- the .ccw buffer (left pane), driven by the server event stream.
-- ponytail: one active chat at a time (one detail window), so a single
-- module-level state is enough — no per-request map.
local M = {}

local uv = vim.uv or vim.loop
local ns = vim.api.nvim_create_namespace("bandleader_hud")

local _buf = nil -- .ccw buffer holding the tag
local _line = nil -- 0-indexed line of the {{sid}} tag
local _clear = nil -- one-shot timer to wipe the HUD after a run ends
local _s = nil -- current run stats (see reset)

local TOOL_ICON = {
	bash = "💻",
	read_file = "📖",
	write_file = "✍️",
	list_dir = "📁",
	ask_user = "❓",
}

local function reset()
	_s = {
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

local function k(n)
	if n >= 1000 then
		return string.format("%.1fk", n / 1000)
	end
	return tostring(n)
end

-- Locate the .ccw buffer line holding the live session's {{sid}} tag.
local function find_anchor(sid)
	local needle = "{{" .. sid
	for _, b in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(b) and vim.api.nvim_buf_get_name(b):match("%.ccw$") then
			local lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
			for i, line in ipairs(lines) do
				if line:find(needle, 1, true) then
					return b, i - 1
				end
			end
		end
	end
end

-- Pure: stats -> display string. Exposed for tests via M._line().
function M._render_line(s)
	if not s then
		return ""
	end
	if s.status == "waiting" then
		return "⏳ WAITING ON YOU"
	end

	local head
	if s.status == "tool" then
		head = (TOOL_ICON[s.tool] or "🔧") .. " " .. (s.tool or "tool")
	elseif s.status == "done" then
		head = "✅ done"
	elseif s.status == "error" then
		head = "❌ " .. (s.msg or "error")
	elseif s.status == "starting" then
		head = "🎵 starting"
	else
		head = "🧠 thinking"
	end

	local parts = { head }
	if s.out_tok > 0 then
		local secs = s.out_t0 and ((s.out_tn or uv.now()) - s.out_t0) / 1000 or 0
		local rate = secs > 0 and math.floor(s.out_tok / secs + 0.5) or 0
		parts[#parts + 1] = string.format("⬇ %s @ %d tok/s", k(s.out_tok), rate)
	end
	if s.in_tok > 0 then
		parts[#parts + 1] = "⬆ " .. k(s.in_tok)
	end
	if s.puts > 0 or s.gets > 0 then
		parts[#parts + 1] = string.format("💾%d 📥%d", s.puts, s.gets)
	end
	if s.status == "done" then
		parts[#parts + 1] = string.format("%.1fs", (uv.now() - s.started) / 1000)
	end
	return table.concat(parts, " · ")
end

function M._line()
	return M._render_line(_s)
end

local function render()
	if not (_s and _buf and _line and vim.api.nvim_buf_is_valid(_buf)) then
		return
	end
	if _line >= vim.api.nvim_buf_line_count(_buf) then
		return
	end
	local hl = _s.status == "waiting" and "WarningMsg"
		or _s.status == "error" and "ErrorMsg"
		or _s.status == "done" and "DiagnosticOk"
		or "Comment"
	vim.api.nvim_buf_clear_namespace(_buf, ns, 0, -1)
	vim.api.nvim_buf_set_extmark(_buf, ns, _line, 0, {
		virt_text = { { "  " .. M._render_line(_s), hl } },
		virt_text_pos = "eol",
	})
end

-- Start a fresh run for the given session id (called when a CHAT_REQUEST is sent).
function M.begin(session_id)
	if _clear then
		_clear:stop()
		_clear:close()
		_clear = nil
	end
	reset()
	_buf, _line = find_anchor(session_id)
	render()
end

function M.clear()
	if _clear then
		_clear:stop()
		_clear:close()
		_clear = nil
	end
	if _buf and vim.api.nvim_buf_is_valid(_buf) then
		vim.api.nvim_buf_clear_namespace(_buf, ns, 0, -1)
	end
	_s, _buf, _line = nil, nil, nil
end

-- Drive the HUD from the server event stream. Called for every ServerMessage.
function M.on_event(t, msg)
	if not _s then
		return
	end -- no active run
	local p = msg.payload or {}

	if t == "AGENT_STATUS" then
		local st = p.status
		if st == "Completed" then
			_s.status = "done"
		elseif st == "Failed" then
			_s.status, _s.msg = "error", p.message
		elseif _s.status ~= "tool" then
			_s.status = "thinking"
		end
	elseif t == "LLM_CALL" then
		if p.phase == "post" then
			-- Server batches LLM_TOKEN, so the streamed count under-reports; adopt the
			-- authoritative completionTokens and stretch the rate window to the call's
			-- real span (else rate spikes against the short streamed window).
			_s.in_tok = _s.in_tok + (p.promptTokens or 0)
			local ct = p.completionTokens or 0
			if ct > _s.out_tok then
				_s.out_tok = ct
				_s.out_t0 = _s.out_t0 or _s.started
				_s.out_tn = uv.now()
			end
		elseif _s.status ~= "tool" then
			_s.status = "thinking"
		end
	elseif t == "LLM_TOKEN" then
		local n = uv.now()
		_s.out_t0 = _s.out_t0 or n
		_s.out_tn = n
		_s.out_tok = _s.out_tok + 1
		if _s.status == "starting" then
			_s.status = "thinking"
		end
	elseif t == "TOOL_CALL" then
		if p.phase == "pre" then
			_s.status, _s.tool = "tool", p.tool
		else
			_s.status, _s.tool = "thinking", nil
		end
	elseif t == "ALGO_STEP" then
		-- best-effort memory-get: no dedicated event exists in the protocol.
		local op = (p.op or ""):lower()
		if p.phase ~= "post" and (op:find("inject") or op:find("recall")) then
			_s.gets = _s.gets + 1
		end
	elseif t == "ACTION" then
		for _, a in ipairs(msg.actions or {}) do
			if a.type == "STORE" then
				_s.puts = _s.puts + 1
			end
		end
	elseif t == "QUESTION" or t == "DESTRUCTIVE_CONFIRM" then
		_s.status = "waiting"
	elseif t == "LLM_COMPLETE" then
		_s.status = "done"
	elseif t == "LLM_ERROR" or t == "ERROR" then
		_s.status, _s.msg = "error", p.error
	end

	render()
end

return M
