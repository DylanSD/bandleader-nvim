local M = {}

M.state = { address = nil, sessionId = nil, pending = {}, sessions = {} }
M._request_counter = 0

vim.filetype.add({ extension = { ccw = "ccw", ccdef = "ccdef" } })

M.opts = {
  host    = "127.0.0.1",
  port    = nil,
  base_url = nil,
  cwd     = nil,
  model   = nil,
  agent   = nil,
}

function M.setup(opts)
  M.opts = vim.tbl_deep_extend("force", M.opts, opts or {})
end

-- ── WebSocket ─────────────────────────────────────────────────────────────

function M.connect(base_url, on_message)
  return require("bandleader.websocket").connect(base_url, on_message)
end

function M.disconnect()
  require("bandleader.websocket").disconnect()
end

function M.connected()
  return require("bandleader.websocket").connected()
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
  local ok = require("bandleader.websocket").send(msg)
  return ok and requestId or nil
end

-- ── Server ────────────────────────────────────────────────────────────────

function M.start()
  local ws = require("bandleader.websocket")
  if ws.connected() or ws.connecting() then return end
  if M.opts.base_url then
    require("bandleader.websocket").connect(M.opts.base_url, M.route)
  else
    require("bandleader.server").spawn(M.opts)
  end
end

function M.shutdown()
  M.disconnect()
end

function M.set_base_url(url)
  M.opts.base_url = url
  M.connect(url, M.route)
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
  local bufnr = M.state.sessions[session_id]
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then return end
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
