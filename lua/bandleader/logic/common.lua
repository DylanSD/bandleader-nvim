local M = {}

local function sessions_dir()
  return require("bandleader").opts.sessions_dir
end

local function ensure_sessions_dir()
  local dir = sessions_dir()
  if not vim.uv.fs_stat(dir) then
    vim.fn.mkdir(dir, "p")
  end
end

-- opts: { address?: string, filetype?: string }
-- If address is given, the buffer is backed by a file at sessions_dir/<address>.md
function M.make_buf(opts)
  opts = opts or {}
  if opts.address then
    ensure_sessions_dir()
    local filename = sessions_dir() .. "/" .. opts.address .. ".md"
    local id = vim.fn.bufnr(filename)
    if id ~= -1 and vim.api.nvim_buf_is_valid(id) then return id end
    local buf = vim.api.nvim_create_buf(false, false)
    vim.bo[buf].buftype   = ""
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile  = false
    if opts.filetype then vim.bo[buf].filetype = opts.filetype end
    vim.api.nvim_buf_set_name(buf, filename)
    if vim.fn.filereadable(filename) == 1 then
      vim.fn.bufload(buf)
    else
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
    end
    return buf
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype  = ""
  vim.bo[buf].swapfile = false
  if opts.filetype then vim.bo[buf].filetype = opts.filetype end
  return buf
end

-- Name of the last open section in a CCW buffer, or nil. `--- name ---` opens a
-- named section; a bare `---` toggles it closed. Used to gate CHAT_REQUEST: only
-- send when the buffer ends on a pending `--- user ---` turn.
function M.last_section(lines)
  local name = nil
  for _, line in ipairs(lines) do
    local n = line:match("^%-%-%-%s+(%S+)%s+%-%-%-%s*$")
    if n then
      name = n
    elseif line:match("^%-%-%-%s*$") then
      name = nil
    end
  end
  return name
end

function M.buf_for(address)
  if not address then return nil end
  ensure_sessions_dir()
  local filename = sessions_dir() .. "/" .. address .. ".md"
  local id = vim.fn.bufnr(filename)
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
