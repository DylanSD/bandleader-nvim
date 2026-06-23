local M = {}

local log = require("bandleader.log")
local common = require("bandleader.logic.common")

-- ── Message dispatch ────────────────────────────────────────────────────

-- Dispatch a message to the appropriate handler based on its type.
local function dispatch_message(state, send_fn, msg)
	local t = msg.type or ""
	log.info("recv", t .. (msg.requestId and (" [" .. msg.requestId .. "]") or ""))

	if t == "SESSION_READY" then
		M.handle_session_ready(state, msg)
	elseif t == "LLM_COMPLETE" then
		M.handle_llm_complete(state, msg)
	elseif t == "LLM_ERROR" then
		M.handle_terminal_error(state, msg, "llm")
	elseif t == "ERROR" then
		M.handle_terminal_error(state, msg, "server")
	elseif t == "AGENT_STATUS" then
		M.handle_agent_status(msg)
	elseif t == "CONTEXT_UPDATE" then
		M.handle_context_update(msg)
	elseif t == "QUESTION" then
		M.handle_question(send_fn, msg)
	elseif t == "DESTRUCTIVE_CONFIRM" then
		M.handle_destructive_confirm(send_fn, msg)
	end
end

-- Public message router: dispatches the message and executes any actions.
function M.route(state, send_fn, msg)
	dispatch_message(state, send_fn, msg)
	M.execute_actions(msg.actions or {}, state)
end

-- ── Action execution ────────────────────────────────────────────────────

-- Log an action with its key properties.
local function log_action(action)
	log.info(
		"action",
		string.format(
			"%s bufnr=%s len=%d line=%s key=%s",
			tostring(action.type),
			tostring(action.bufnr),
			#(action.content or ""),
			tostring(action.line),
			action.key or ""
		)
	)
end

-- Split action content into lines using plain string splitting.
local function split_content_lines(content)
	return vim.split(content or "", "\n", { plain = true })
end

-- Execute a REPLACE_BUFFER action: replace all buffer lines with new content.
local function execute_replace_buffer(bufnr, content_lines)
	vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, content_lines)
end

-- Execute an APPEND_BUFFER action: append content to the last line.
local function execute_append_buffer(bufnr, content)
	local last = vim.api.nvim_buf_line_count(bufnr)
	local current = vim.api.nvim_buf_get_lines(bufnr, last - 1, last, false)[1] or ""
	local parts = vim.split(current .. (content or ""), "\n", { plain = true })
	vim.api.nvim_buf_set_lines(bufnr, last - 1, last, false, parts)
end

-- Execute an INSERT_AT action: insert content at a specific line.
local function execute_insert_at(bufnr, line, content_lines)
	vim.api.nvim_buf_set_lines(bufnr, line, line, false, content_lines)
end

-- Execute a MOVE_CURSOR action: move cursor to a specific position.
local function execute_move_cursor(bufnr, line, col)
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		if vim.api.nvim_win_get_buf(win) == bufnr then
			pcall(vim.api.nvim_win_set_cursor, win, { math.max(1, line), col or 0 })
			break
		end
	end
end

-- Execute a STORE action: save a key-value pair in state.
local function execute_store(state, key, value)
	state.kv[key] = value
	local sid = key:match("^session/(.+)$")
	if sid and not state.sessions[sid] then
		state.sessions[sid] = common.make_buf({
			address = sid,
			filetype = "markdown",
		})
	end
end

-- Execute a single action of a given type.
local function execute_single_action(t, bufnr, action, state)
	if t == "REPLACE_BUFFER" then
		if common.buf_is_valid(bufnr) then
			execute_replace_buffer(bufnr, split_content_lines(action.content))
		end
	elseif t == "APPEND_BUFFER" then
		if common.buf_is_valid(bufnr) then
			execute_append_buffer(bufnr, action.content)
		end
	elseif t == "INSERT_AT" then
		if common.buf_is_valid(bufnr) then
			execute_insert_at(bufnr, action.line, split_content_lines(action.content))
		end
	elseif t == "MOVE_CURSOR" then
		if common.buf_is_valid(bufnr) then
			execute_move_cursor(bufnr, action.line, action.col)
		end
	elseif t == "STORE" then
		if action.key and action.key ~= "" then
			execute_store(state, action.key, action.value)
		end
	else
		log.warn("actions", "unknown action type: " .. tostring(t))
	end
end

-- Execute a list of actions from a server message.
function M.execute_actions(actions, state)
	for _, action in ipairs(actions) do
		log_action(action)
		execute_single_action(action.type, action.bufnr, action, state)
	end
end

-- ── Message handlers ────────────────────────────────────────────────────

-- Handle SESSION_READY: store the session ID and notify the user.
function M.handle_session_ready(state, msg)
	local p = msg.payload or {}
	state.sessionId = p.sessionId
	log.notify("session", "connected (session " .. (state.sessionId or "?") .. ")")
end

-- Handle LLM_COMPLETE: clear the pending request and log completion.
function M.handle_llm_complete(state, msg)
	if state and state.pending then
		state.pending[msg.requestId] = nil
	end
	log.info("llm", "complete")
end

-- Handle terminal errors (LLM_ERROR or ERROR): clear pending and log.
function M.handle_terminal_error(state, msg, src)
	if state and state.pending then
		state.pending[msg.requestId] = nil
	end
	log.error(src, (msg.payload or {}).error or "unknown")
end

-- Handle CONTEXT_UPDATE: log each changed context key.
function M.handle_context_update(msg)
	local p = msg.payload or {}
	for _, key in ipairs(p.changed or {}) do
		log.info("context", key .. ": " .. tostring(p[key]))
	end
end

-- Check whether an agent status string represents a running state.
local function is_active_agent_status(s)
	return s == "Starting" or s == "Running" or s == "ToolCalling"
end

-- Handle AGENT_STATUS: log the status if it's active.
function M.handle_agent_status(msg)
	local p = msg.payload or {}
	local s = p.status or ""
	if is_active_agent_status(s) then
		log.info("agent", s:lower())
	end
end

-- Present options to the user via vim.ui.select and send the answer.
local function present_options(send_fn, question, options, questionId)
	vim.ui.select(options, { prompt = "BandLeader: " .. question }, function(choice)
		if choice then
			send_fn("ANSWER", { questionId = questionId, answer = choice })
		end
	end)
end

-- Present a text input prompt and send the answer.
local function prompt_input(send_fn, question, questionId)
	vim.ui.input({ prompt = "BandLeader: " .. question .. " " }, function(input)
		if input then
			send_fn("ANSWER", { questionId = questionId, answer = input })
		end
	end)
end

-- Handle QUESTION: present options or free-text input to the user.
function M.handle_question(send_fn, msg)
	local p = msg.payload or {}
	local qid = p.questionId
	if p.options and #p.options > 0 then
		present_options(send_fn, p.question or "?", p.options, qid)
	else
		prompt_input(send_fn, p.question or "?", qid)
	end
end

-- Handle DESTRUCTIVE_CONFIRM: ask the user to confirm before proceeding.
function M.handle_destructive_confirm(send_fn, msg)
	local p = msg.payload or {}
	local prompt = "BandLeader: confirm " .. (p.operation or "op") .. " on " .. (p.path or "?")
	vim.ui.select({ "yes", "no" }, { prompt = prompt }, function(choice)
		send_fn("ANSWER", { questionId = p.questionId, answer = choice or "no" })
	end)
end

return M
