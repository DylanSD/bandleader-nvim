local M = {}

local common = require("bandleader.logic.common")
local log    = require("bandleader.log")

function M.route(state, send_fn, msg)
  local t = msg.type or ""
  log.info("recv", t .. (msg.requestId and (" [" .. msg.requestId .. "]") or ""))
  if t == "SESSION_READY"       then M.handle_session_ready(state, msg)
  elseif t == "LLM_COMPLETE"        then M.handle_llm_complete(state, msg)
  elseif t == "LLM_TOKEN"           then M.handle_llm_token(state, msg)
  elseif t == "LLM_ERROR"           then M.handle_llm_error(msg)
  elseif t == "AGENT_STATUS"        then M.handle_agent_status(msg)
  elseif t == "QUESTION"            then M.handle_question(send_fn, msg)
  elseif t == "DESTRUCTIVE_CONFIRM" then M.handle_destructive_confirm(send_fn, msg)
  elseif t == "ERROR"               then M.handle_error({ message = (msg.payload or {}).message })
  end
  M.update_sessions(state, msg)
end

function M.update_sessions(state, msg)
  local sessions = (msg.payload or {}).sessions
  if not sessions then return end
  local common = require("bandleader.logic.common")
  for _, sess in ipairs(sessions) do
    local sid = type(sess) == "table" and (sess.sessionId or sess.id) or sess
    if sid and not state.sessions[sid] then
      state.sessions[sid] = common.make_buf({
        address  = "session/" .. sid,
        filetype = "markdown",
        buftype  = "nofile",
      })
    end
  end
end

function M.handle_session_ready(state, msg)
  local p = msg.payload or {}
  state.sessionId = p.sessionId
  log.notify("session", "connected (session " .. (state.sessionId or "?") .. ")")
end

function M.handle_llm_complete(state, msg)
  local p = msg.payload or {}
  local address = state.pending[msg.requestId or ""]
  state.pending[msg.requestId or ""] = nil
  local bufnr = address and common.buf_for(address)
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then return end
  local lines = vim.split(p.fullResponse or "", "\n", { plain = true })
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
end

function M.handle_llm_token(state, msg)
  local p = msg.payload or {}
  local address = state.pending[msg.requestId or ""]
  local bufnr = address and common.buf_for(address)
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then return end
  local last = vim.api.nvim_buf_line_count(bufnr)
  local cur = vim.api.nvim_buf_get_lines(bufnr, last - 1, last, false)[1] or ""
  local parts = vim.split(cur .. (p.token or ""), "\n", { plain = true })
  vim.api.nvim_buf_set_lines(bufnr, last - 1, last, false, parts)
end

function M.handle_llm_error(msg)
  local p = msg.payload or {}
  log.error("llm", p.error or "unknown")
end

function M.handle_agent_status(msg)
  local p = msg.payload or {}
  local s = p.status or ""
  if s == "Starting" or s == "Running" or s == "ToolCalling" then
    log.info("agent", s:lower())
  end
end

function M.handle_error(msg)
  log.error("server", msg.message or "unknown error")
end

function M.handle_question(send_fn, msg)
  local p = msg.payload or {}
  local qid = p.questionId
  local opts = p.options
  if opts and #opts > 0 then
    vim.ui.select(opts, { prompt = "BandLeader: " .. (p.question or "?") }, function(choice)
      if choice then send_fn("ANSWER", { questionId = qid, answer = choice }) end
    end)
  else
    vim.ui.input({ prompt = "BandLeader: " .. (p.question or "?") .. " " }, function(input)
      if input then send_fn("ANSWER", { questionId = qid, answer = input }) end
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
