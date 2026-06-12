local M = {}

local log = require("bandleader.log")

function M.send_buffer(bufnr, msg_type, state, opts, send_fn)
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
    log.warn("send", "invalid buffer")
    return
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  log.info("send", "buf " .. bufnr .. " (" .. (name ~= "" and vim.fn.fnamemodify(name, ":t") or "unnamed") .. ") type=" .. msg_type)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local requestId = send_fn(msg_type, {
    content = table.concat(lines, "\n"),
    cwd     = opts.cwd or vim.fn.getcwd(),
    agent   = opts.agent or "default",
  })
  if requestId and state.address then
    state.pending[requestId] = state.address
  end
  return requestId
end

return M
