local M = {}

-- opts: { address?: string, filetype?: string, buftype?: string }
-- If address is given, the buffer is named "bandleader://<address>".
function M.make_buf(opts)
  opts = opts or {}
  if opts.address then
    local id = vim.fn.bufnr("bandleader://" .. opts.address)
    if id ~= -1 and vim.api.nvim_buf_is_valid(id) then return id end
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype  = opts.buftype  or "acwrite"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  if opts.filetype then vim.bo[buf].filetype = opts.filetype end
  if opts.address  then vim.api.nvim_buf_set_name(buf, "bandleader://" .. opts.address) end
  return buf
end

function M.buf_for(address)
  if not address then return nil end
  local id = vim.fn.bufnr("bandleader://" .. address)
  if id ~= -1 and vim.api.nvim_buf_is_valid(id) then return id end
  return nil
end

function M.show_in_detail(state, bufnr)
  if state.detail_win and vim.api.nvim_win_is_valid(state.detail_win) then
    if vim.api.nvim_win_get_buf(state.detail_win) ~= bufnr then
      vim.api.nvim_win_set_buf(state.detail_win, bufnr)
    end
    return state.detail_win
  end
  local origin = vim.api.nvim_get_current_win()
  vim.cmd("rightbelow vsplit")
  state.detail_win = vim.api.nvim_get_current_win()
  vim.api.nvim_set_current_win(origin)
  vim.api.nvim_win_set_buf(state.detail_win, bufnr)
  return state.detail_win
end

-- Returns the sessionId inside {{...}} if the cursor is within one, else nil.
function M.session_id_at_cursor()
  local line = vim.api.nvim_get_current_line()
  local col  = vim.api.nvim_win_get_cursor(0)[2] + 1  -- convert to 1-indexed
  local pos  = 1
  while true do
    local s, e, id = line:find("{{([^:}]+)[^}]*}}", pos)
    if not s then break end
    if col >= s and col <= e then return id:match("^%s*(.-)%s*$") end
    pos = e + 1
  end
  return nil
end

function M.close_detail(state)
  if state.detail_win and vim.api.nvim_win_is_valid(state.detail_win) then
    vim.api.nvim_win_close(state.detail_win, true)
    state.detail_win = nil
  end
end

return M
