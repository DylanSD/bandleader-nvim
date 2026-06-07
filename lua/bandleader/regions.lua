-- Pure split of a node buffer into its regions:
--   a movable start-of-context marker, a `---` divider, the template above it,
--   and the per-node chat below it. No I/O — composed by ui/compose.
local M = {}

M.CTX_MARK = "--- ctx start"
M.DIVIDER = "---"
M.USER_MARK = "--- user ---"
M.ASSISTANT_MARK = "--- assistant ---"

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

---Return the text of the last --- user --- turn (between turns or end of buffer).
---@param lines string[]
function M.last_user_text(lines)
  local user_start, user_end = #lines, #lines
  for i = #lines, 1, -1 do
    if M.is_user(lines[i]) then
      user_start = i + 1
      break
    end
  end
  -- Walk forward to find the next turn or divider.
  for i = user_start, #lines do
    if M.is_turn(lines[i]) or lines[i] == M.DIVIDER then
      user_end = i - 1
      break
    end
    user_end = i
  end
  if user_start > user_end then return nil end
  local parts = {}
  for i = user_start, user_end do
    parts[#parts + 1] = lines[i]
  end
  return table.concat(parts, "\n")
end

---Build a conversation array from lines: { "--- user ---\ntext", "--- assistant ---\ntext", ... }.
---@param lines string[]
function M.build_conversation(lines)
  local turns = {}
  local current_role, current_lines = nil, {}
  for i, line in ipairs(lines) do
    if M.is_user(line) then
      if current_role and #current_lines > 0 then
        turns[#turns + 1] = table.concat(current_lines, "\n")
      end
      current_role = "user"
      current_lines = {}
    elseif M.is_assistant(line) then
      if current_role and #current_lines > 0 then
        turns[#turns + 1] = table.concat(current_lines, "\n")
      end
      current_role = "assistant"
      current_lines = {}
    else
      if current_role and #line > 0 then
        current_lines[#current_lines + 1] = line
      end
    end
  end
  if current_role and #current_lines > 0 then
    turns[#turns + 1] = table.concat(current_lines, "\n")
  end
  return turns
end

return M
