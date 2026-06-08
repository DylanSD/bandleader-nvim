-- BandLeader debug log: append-only scratch buffer at bandleader://log, also
-- tee'd to a file on disk so it's inspectable outside nvim (tail -f).
--   Usage: require("bandleader.log").append("tag", "message")
--          :BandLeaderLog  to open the buffer · :BandLeaderLogClear to wipe it
local M = {}

local MAX_LINES = 2000
local _buf = nil

-- On-disk mirror. stdpath("state") falls back to "cache" on older Neovim.
local LOGFILE = (function()
  local ok, dir = pcall(vim.fn.stdpath, "state")
  if not ok or type(dir) ~= "string" or dir == "" then
    dir = vim.fn.stdpath("cache")
  end
  vim.fn.mkdir(dir, "p")
  return vim.fs.joinpath(dir, "bandleader.log")
end)()

---Absolute path of the on-disk log (for `tail -f` / external inspection).
function M.file()
  return LOGFILE
end

local function get_buf()
  if _buf and vim.api.nvim_buf_is_valid(_buf) then return _buf end
  -- Find an existing buffer with this name (survives module reload).
  local existing = vim.fn.bufnr("bandleader://log")
  if existing ~= -1 and vim.api.nvim_buf_is_valid(existing) then
    _buf = existing
    return _buf
  end
  _buf = vim.api.nvim_create_buf(false, true)
  vim.bo[_buf].buftype = "nofile"
  vim.bo[_buf].bufhidden = "hide"
  vim.bo[_buf].swapfile = false
  vim.bo[_buf].filetype = "markdown"
  vim.api.nvim_buf_set_name(_buf, "bandleader://log")
  return _buf
end

local function ts()
  return os.date("%H:%M:%S")
end

---Append one or more lines to the log buffer (and the on-disk mirror).
---tag: short category string ("send", "recv", "sse", "session", ...)
---msg: string (newlines produce multiple entries)
function M.append(tag, msg)
  local buf = get_buf()
  local prefix = string.format("[%s] %-8s ", ts(), tag)
  local lines = {}
  for _, line in ipairs(vim.split(tostring(msg), "\n", { plain = true })) do
    lines[#lines + 1] = prefix .. line
    prefix = string.rep(" ", #prefix) -- indent continuation lines
  end
  local count = vim.api.nvim_buf_line_count(buf)
  vim.api.nvim_buf_set_lines(buf, count, count, false, lines)
  -- Trim oldest lines if the buffer grows too large.
  local new_count = vim.api.nvim_buf_line_count(buf)
  if new_count > MAX_LINES then
    vim.api.nvim_buf_set_lines(buf, 0, new_count - MAX_LINES, false, {})
  end
  -- Mirror to disk (append). Best-effort; never let logging raise.
  pcall(function()
    local fh = io.open(LOGFILE, "a")
    if fh then
      fh:write(table.concat(lines, "\n"), "\n")
      fh:close()
    end
  end)
end

---Open the log buffer in a horizontal split.
function M.open()
  local buf = get_buf()
  local existing = vim.fn.bufwinid(buf)
  if existing ~= -1 then
    vim.api.nvim_set_current_win(existing)
    return
  end
  vim.cmd("botright 12split")
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  -- Keep cursor at the bottom as new entries arrive.
  vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(buf), 0 })
  vim.wo[win].wrap = false
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = buf, silent = true })
end

---Clear the log buffer and truncate the on-disk mirror.
function M.clear()
  local buf = get_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
  pcall(function()
    local fh = io.open(LOGFILE, "w")
    if fh then fh:close() end
  end)
end

return M
