local M = {}

local log = require("bandleader.log")

function M.route(state, send_fn, msg)
	local t = msg.type or ""
	log.info("recv", t .. (msg.requestId and (" [" .. msg.requestId .. "]") or ""))
	require("bandleader.ui.hud").on_event(t, msg)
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
	M.execute_actions(msg.actions or {}, state)
end

function M.execute_actions(actions, state)
	for _, action in ipairs(actions) do
		local t = action.type
		local bufnr = action.bufnr
		log.info(
			"action",
			string.format(
				"%s bufnr=%s len=%d line=%s key=%s",
				tostring(t),
				tostring(bufnr),
				#(action.content or ""),
				tostring(action.line),
				action.key or ""
			)
		)
		if t == "REPLACE_BUFFER" then
			if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
				local lines = vim.split(action.content or "", "\n", { plain = true })
				vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
			end
		elseif t == "APPEND_BUFFER" then
			if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
				local last = vim.api.nvim_buf_line_count(bufnr)
				local cur = vim.api.nvim_buf_get_lines(bufnr, last - 1, last, false)[1] or ""
				local parts = vim.split(cur .. (action.content or ""), "\n", { plain = true })
				vim.api.nvim_buf_set_lines(bufnr, last - 1, last, false, parts)
			end
		elseif t == "INSERT_AT" then
			if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
				local lines = vim.split(action.content or "", "\n", { plain = true })
				vim.api.nvim_buf_set_lines(bufnr, action.line, action.line, false, lines)
			end
		elseif t == "MOVE_CURSOR" then
			for _, win in ipairs(vim.api.nvim_list_wins()) do
				if vim.api.nvim_win_get_buf(win) == bufnr then
					pcall(vim.api.nvim_win_set_cursor, win, { math.max(1, action.line), action.col or 0 })
					break
				end
			end
		elseif t == "STORE" then
			if state and action.key and action.key ~= "" then
				state.kv[action.key] = action.value
				local sid = action.key:match("^session/(.+)$")
				if sid and not state.sessions[sid] then
					local common = require("bandleader.logic.common")
					state.sessions[sid] = common.make_buf({
						address = sid,
						filetype = "markdown",
					})
				end
			end
		else
			log.warn("actions", "unknown action type: " .. tostring(t))
		end
	end
end

function M.handle_session_ready(state, msg)
	local p = msg.payload or {}
	state.sessionId = p.sessionId
	log.notify("session", "connected (session " .. (state.sessionId or "?") .. ")")
end

-- Terminal frame. Buffer is rendered by ACTION frames (emit_buffer), not here;
-- fullResponse is just the completion signal. ponytail: clear pending, don't touch buffer.
function M.handle_llm_complete(state, msg)
	if state and state.pending then
		state.pending[msg.requestId] = nil
	end
	log.info("llm", "complete")
end

-- LLM_ERROR and ERROR both carry LlmErrorPayload { error }.
function M.handle_terminal_error(state, msg, src)
	if state and state.pending then
		state.pending[msg.requestId] = nil
	end
	log.error(src, (msg.payload or {}).error or "unknown")
end

function M.handle_context_update(msg)
	local p = msg.payload or {}
	for _, key in ipairs(p.changed or {}) do
		log.info("context", key .. ": " .. tostring(p[key]))
	end
end

function M.handle_agent_status(msg)
	local p = msg.payload or {}
	local s = p.status or ""
	if s == "Starting" or s == "Running" or s == "ToolCalling" then
		log.info("agent", s:lower())
	end
end

function M.handle_question(send_fn, msg)
	local p = msg.payload or {}
	local qid = p.questionId
	if p.options and #p.options > 0 then
		vim.ui.select(p.options, { prompt = "BandLeader: " .. (p.question or "?") }, function(choice)
			if choice then
				send_fn("ANSWER", { questionId = qid, answer = choice })
			end
		end)
	else
		vim.ui.input({ prompt = "BandLeader: " .. (p.question or "?") .. " " }, function(input)
			if input then
				send_fn("ANSWER", { questionId = qid, answer = input })
			end
		end)
	end
end

function M.handle_destructive_confirm(send_fn, msg)
	local p = msg.payload or {}
	local prompt = "BandLeader: confirm " .. (p.operation or "op") .. " on " .. (p.path or "?")
	vim.ui.select({ "yes", "no" }, { prompt = prompt }, function(choice)
		send_fn("ANSWER", { questionId = p.questionId, answer = choice or "no" })
	end)
end

return M
