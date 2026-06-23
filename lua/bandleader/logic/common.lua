local M = {}

-- Configuration --------------------------------------------------------

-- Return the base directory where session files are stored.
local function sessions_dir()
  return require("bandleader").opts.sessions_dir
end

-- Create the sessions directory if it does not already exist.
local function ensure_sessions_dir()
  local dir = sessions_dir()
  if not vim.uv.fs_stat(dir) then
    vim.fn.mkdir(dir, "p")
  end
end

-- Filename helpers ------------------------------------------------------

-- Build the full path to a session file: sessions_dir/<address>.md
local function resolve_session_filename(address)
  return sessions_dir() .. "/" .. address .. ".md"
end

-- Check whether a filename looks like a session file path.
local function is_session_file(filename)
  return type(filename) == "string" and filename:match("%.md$") ~= nil
end

-- Buffer lookup helpers -------------------------------------------------

-- Return a buffer number for the given filename, or -1 if no such buffer exists.
local function buffer_number_for_filename(filename)
  return vim.fn.bufnr(filename)
end

-- Exported buffer validity check: handles nil, -1 (from vim.fn.bufnr), and invalid buffers.
function M.buf_is_valid(bufnr)
  return bufnr ~= nil and bufnr ~= -1 and vim.api.nvim_buf_is_valid(bufnr)
end

-- Check whether a buffer number refers to an existing, valid buffer.
local function buffer_exists(bufnr)
  return M.buf_is_valid(bufnr)
end

-- Module-level map: address → bufnr for file-backed buffers.
local _file_backed_buffers = {}

-- Try to find an existing buffer for the given session address. Returns the
-- buffer number if one exists and is valid, or nil otherwise.
local function find_existing_session_buf(address)
  local bufnr = _file_backed_buffers[address]
  if buffer_exists(bufnr) then return bufnr end
  -- Cleanup stale entry
  _file_backed_buffers[address] = nil
  return nil
end

-- Buffer creation helpers -----------------------------------------------

-- Create a new buffer.
-- When `scratch` is true, the buffer starts without a backing file (non-persistent).
-- When `scratch` is false, the buffer is persistent (can be saved).
local function create_new_buffer(scratch)
  local buf = vim.api.nvim_create_buf(scratch, false)
  return buf
end

-- Set standard buffer options: no swap file, normal buftype.
local function disable_swap_and_set_normal_buftype(buf)
  vim.bo[buf].buftype  = ""
  vim.bo[buf].swapfile = false
end

-- Set the filetype on a buffer if one was provided.
local function apply_filetype_to_buf(buf, opts)
  if opts.filetype then
    vim.bo[buf].filetype = opts.filetype
  end
end

-- Mark a buffer as hidden when it is no longer displayed (don't delete it).
local function set_buf_hidden(buf)
  vim.bo[buf].bufhidden = "hide"
end

-- Set the internal buffer name so vim knows which file it corresponds to.
local function assign_buffer_name(buf, filename)
  vim.api.nvim_buf_set_name(buf, filename)
end

-- Load file contents into a buffer if the file exists on disk.
-- Otherwise, initialize the buffer with a single empty line.
local function load_or_initialize_buf(buf, filename)
  if vim.fn.filereadable(filename) == 1 then
    vim.fn.bufload(buf)
  else
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
  end
end

-- Decide whether a buffer request is for a file-backed session.
-- An `address` gives the buffer a persistent identity tied to a session file.
local function buffer_request_has_address(opts)
  return opts and opts.address ~= nil and opts.address ~= ""
end

-- Create a file-backed buffer for the given session address.
-- If a buffer for that address already exists, return it. Otherwise, create
-- a new one, load its contents from disk (if the file exists), and return it.
local function make_file_backed_buf(opts)
  ensure_sessions_dir()

  local filename = resolve_session_filename(opts.address)

  -- Reuse an existing buffer if one is already loaded.
  local existing = find_existing_session_buf(opts.address)
  if existing then return existing end

  -- Create a new buffer.
  local buf = create_new_buffer(false)
  set_buf_hidden(buf)
  disable_swap_and_set_normal_buftype(buf)
  apply_filetype_to_buf(buf, opts)
  assign_buffer_name(buf, filename)
  load_or_initialize_buf(buf, filename)

  -- Register the buffer so we can find it by address next time.
  _file_backed_buffers[opts.address] = buf

  return buf
end

-- Create a scratch (non-persistent, not backed by a file) buffer.
local function make_scratch_buf(opts)
  local buf = create_new_buffer(true)
  disable_swap_and_set_normal_buftype(buf)
  apply_filetype_to_buf(buf, opts)
  return buf
end

-- opts: { address?: string, filetype?: string }
-- If address is given, the buffer is backed by a file at sessions_dir/<address>.md
function M.make_buf(opts)
  opts = opts or {}

  if buffer_request_has_address(opts) then
    return make_file_backed_buf(opts)
  end

  return make_scratch_buf(opts)
end

-- Section helpers -------------------------------------------------------

-- Check whether a line matches the pattern for a named section header
-- (e.g. `--- user ---`). Returns the section name if it matches, or nil.
local function is_named_section_header(line)
  return line:match("^%-%-%-%s+(%S+)%s+%-%-%-%s*$")
end

-- Check whether a line is a bare section separator (`---`) with no name.
local function is_bare_section_separator(line)
  return line:match("^%-%-%-%s*$") ~= nil
end

-- Name of the last open section in a CCW buffer, or nil. `--- name ---` opens a
-- named section; a bare `---` toggles it closed. Used to gate CHAT_REQUEST: only
-- send when the buffer ends on a pending `--- user ---` turn.
function M.last_section(lines)
  local open_section_name = nil
  for _, line in ipairs(lines) do
    local name = is_named_section_header(line)
    if name then
      open_section_name = name
    elseif is_bare_section_separator(line) then
      open_section_name = nil
    end
  end
  return open_section_name
end

-- Session buffer lookup -------------------------------------------------

-- Look up an existing file-backed buffer by session address. Returns the
-- buffer number if found, or nil otherwise.
function M.buf_for(address)
  if not address then return nil end
  ensure_sessions_dir()
  return find_existing_session_buf(address)
end

-- Window helpers --------------------------------------------------------

-- Check whether the detail window is already open and valid.
local function is_detail_win_open(state)
  return state.detail_win and vim.api.nvim_win_is_valid(state.detail_win)
end

-- Check whether the detail window is displaying a different buffer than
-- the one we want to show.
local function detail_win_has_different_buf(state, bufnr)
  return vim.api.nvim_win_get_buf(state.detail_win) ~= bufnr
end

-- Open a new vertical split for the detail panel and assign the buffer to it.
local function open_new_detail_win(state, bufnr)
  local origin = vim.api.nvim_get_current_win()
  vim.cmd("rightbelow vsplit")
  state.detail_win = vim.api.nvim_get_current_win()
  vim.api.nvim_set_current_win(origin)
  vim.api.nvim_win_set_buf(state.detail_win, bufnr)
  return state.detail_win
end

-- Open (or reuse) a vertical split for the detail panel, and display the
-- given buffer in it.
function M.show_in_detail(state, bufnr)
  if is_detail_win_open(state) then
    if detail_win_has_different_buf(state, bufnr) then
      vim.api.nvim_win_set_buf(state.detail_win, bufnr)
    end
    return state.detail_win
  end

  return open_new_detail_win(state, bufnr)
end

-- Session ID extraction -------------------------------------------------

-- Extract the current line of text from the active window.
local function get_current_line()
  return vim.api.nvim_get_current_line()
end

-- Extract the current cursor column (1-indexed) from the active window.
local function get_current_col()
  return vim.api.nvim_win_get_cursor(0)[2] + 1
end

-- Find all session ID markers `{{...}}` on a line. Returns the starting
-- position, ending position, and captured id for each match, or nil when
-- no more matches exist.
local function find_session_id_markers(line, pos)
  return line:find("{{([^:}]+)[^}]*}}", pos)
end

-- Check whether a cursor position falls within a session ID marker range.
local function cursor_within_marker(col, match_start, match_end)
  return col >= match_start and col <= match_end
end

-- Strip leading/trailing whitespace from a captured session ID string.
local function trim_session_id(raw_id)
  return raw_id:match("^%s*(.-)%s*$")
end

-- Returns the sessionId inside {{...}} if the cursor is within one, else nil.
function M.session_id_at_cursor()
  local line = get_current_line()
  local col = get_current_col()
  local pos = 1

  while true do
    local s, e, id = find_session_id_markers(line, pos)
    if not s then break end
    if cursor_within_marker(col, s, e) then return trim_session_id(id) end
    pos = e + 1
  end

  return nil
end

-- Detail window management ----------------------------------------------

-- Check whether a detail window reference exists and is valid.
local function has_valid_detail_win(state)
  return state.detail_win and vim.api.nvim_win_is_valid(state.detail_win)
end

-- Close the detail window (if open) and clear the stored reference.
function M.close_detail(state)
  if has_valid_detail_win(state) then
    vim.api.nvim_win_close(state.detail_win, true)
    state.detail_win = nil
  end
end

-- Check whether a buffer is loaded and its filename ends with .ccw.
function M.is_ccw_buffer(bufnr)
  return vim.api.nvim_buf_is_loaded(bufnr)
    and vim.api.nvim_buf_get_name(bufnr):match("%.ccw$") ~= nil
end

return M
