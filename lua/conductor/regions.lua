-- Pure split of a node buffer into its regions:
--   a movable start-of-context marker, a `---` divider, the template above it,
--   and the per-node chat below it. No I/O — composed by ui/compose.
local M = {}

M.CTX_MARK = "--- ctx start"
M.DIVIDER = "---"
M.USER_MARK = "--- user ---"

---True if a line is a user-turn marker, tolerant of dash count and spacing
---(matches "-- user --", "--- user ---", "----  user ----", …).
function M.is_user(line)
  return vim.trim(line):match("^%-%-+%s*user%s*%-%-+$") ~= nil
end

---True if a line is an assistant-turn marker (same dash tolerance as is_user).
function M.is_assistant(line)
  return vim.trim(line):match("^%-%-+%s*assistant%s*%-%-+$") ~= nil
end

---True if a line is either turn marker (user or assistant).
function M.is_turn(line)
  return M.is_user(line) or M.is_assistant(line)
end

---@param lines string[]
---@return { marker_row: integer, divider_row: integer?, template: string[], chat: string[] }
function M.split(lines)
  local marker_row, divider_row
  for i, line in ipairs(lines) do
    if not marker_row and line == M.CTX_MARK then
      marker_row = i
    end
    if not divider_row and line == M.DIVIDER then
      divider_row = i
    end
  end

  local template, chat = {}, {}
  if divider_row then
    for i = 1, divider_row - 1 do
      if lines[i] ~= M.CTX_MARK then
        template[#template + 1] = lines[i]
      end
    end
    for i = divider_row + 1, #lines do
      chat[#chat + 1] = lines[i]
    end
  else
    -- No divider (legacy/edge): the whole buffer is chat; template is empty.
    for i = 1, #lines do
      if lines[i] ~= M.CTX_MARK then
        chat[#chat + 1] = lines[i]
      end
    end
  end

  return { marker_row = marker_row or 1, divider_row = divider_row, template = template, chat = chat }
end

return M
