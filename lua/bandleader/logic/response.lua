local M = {}

local log = require("bandleader.log")

function M.route(state, send_fn, msg)
  local t = msg.type or ""
  log.info("recv", t .. (msg.requestId and (" [" .. msg.requestId .. "]") or ""))
  if     t == "SESSION_READY"       then M.handle_session_ready(state, msg)
  elseif t == "LLM_ERROR"           then log.error("llm", (msg.payload or {}).error or "unknown")
  elseif t == "AGENT_STATUS"        then M.handle_agent_status(msg)
  elseif t == "QUESTION"            then M.handle_question(send_fn, msg)
  elseif t == "DESTRUCTIVE_CONFIRM" then M.handle_destructive_confirm(send_fn, msg)
  elseif t == "ERROR"               then log.error("server", (msg.payload or {}).message or "unknown")
  end
  M.update_sessions(state, msg)
  M.execute_actions(msg.actions or {})
end

function M.execute_actions(actions)
  for _, action in ipairs(actions) do
    local t = action.type
    local bufnr = action.bufnr
    if t == "REPLACE_BUFFER" then
      if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
        local lines = vim.split(action.content or "", "\n", { plain = true })
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
      end
    elseif t == "APPEND_TEXT" then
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
    else
      log.warn("actions", "unknown action type: " .. tostring(t))
    end
  end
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
