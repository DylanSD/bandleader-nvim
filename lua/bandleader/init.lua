local M = {}

M.state = { address = nil, sessionId = nil, pending = {}, sessions = {}, kv = {} }
M._request_counter = 0

vim.filetype.add({ extension = { ccw = "ccw", ccdef = "ccdef" } })

M.opts = {
  host         = "127.0.0.1",
  port         = 4096,
  cwd          = nil,
  model        = nil,
  agent        = nil,
  sessions_dir = vim.fn.expand("~/.config/bandleader/chats/sessions"),
}

function M.setup(opts)
  M.opts = vim.tbl_deep_extend("force", M.opts, opts or {})
end

-- ── WebSocket ─────────────────────────────────────────────────────────────

function M.connect(host, port)
  require("bandleader.tcp").connect(host, port, M.route)
end

function M.disconnect()
  require("bandleader.tcp").disconnect()
end

function M.connected()
  return require("bandleader.tcp").connected()
end

function M.send(msg_type, payload)
  M._request_counter = M._request_counter + 1
  local requestId = "req-" .. M._request_counter
  local msg = {
    type      = msg_type,
    sessionId = M.state.sessionId or "",
    requestId = requestId,
    payload   = payload or {},
  }
  local ok = require("bandleader.tcp").send(msg)
  return ok and requestId or nil
end

-- ── Server ────────────────────────────────────────────────────────────────

function M.start()
  local tcp = require("bandleader.tcp")
  if tcp.connected() or tcp.connecting() then return end
  require("bandleader.server").spawn(M.opts)
end

function M.shutdown()
  M.disconnect()
end

-- ── Message routing ───────────────────────────────────────────────────────

function M.route(msg)
  require("bandleader.logic.response").route(M.state, M.send, msg)
  if msg.type == "SESSION_READY" then
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(buf) and vim.api.nvim_buf_get_name(buf):match("%.ccw$") then
        M.send_buffer(buf, "CONTEXT_SYNC")
        break
      end
    end
  end
end

-- ── Send actions ──────────────────────────────────────────────────────────

function M.send_buffer(bufnr, msg_type)
  return require("bandleader.logic.request").send_buffer(bufnr, msg_type, M.state, M.opts, M.send)
end

-- ── Buffer helpers ────────────────────────────────────────────────────────

function M.make_buf(opts)
  return require("bandleader.logic.common").make_buf(opts)
end

function M.buf_for(address)
  return require("bandleader.logic.common").buf_for(address)
end

-- ── Session helpers ───────────────────────────────────────────────────────

function M.open_session(session_id)
  local log = require("bandleader.log")
  local bufnr = M.state.sessions[session_id]
  log.info("open_session", "sid=" .. session_id .. " bufnr=" .. tostring(bufnr) .. " valid=" .. tostring(bufnr ~= nil and vim.api.nvim_buf_is_valid(bufnr)))
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then return end
  if vim.api.nvim_buf_line_count(bufnr) <= 1
      and (vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1] or "") == "" then
    local template = M.state.kv["session/" .. session_id]
    if template then
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, vim.split(template, "\n", { plain = true }))
    end
  end
  require("bandleader.logic.common").show_in_detail(M.state, bufnr)
end

-- ── Window helpers ────────────────────────────────────────────────────────

function M.show_in_detail(bufnr)
  return require("bandleader.logic.common").show_in_detail(M.state, bufnr)
end

function M.close_detail()
  require("bandleader.logic.common").close_detail(M.state)
end

return M
