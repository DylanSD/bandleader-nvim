-- Classifies a tool operation against the conductor's approved/banned lists.
--   banned   -> refuse (never run); the model is told it was blocked.
--   approved -> run without asking.
--   ask      -> everything else (treated as potentially destructive) -> prompt.
-- A pattern matches if it equals the tool name, or is a prefix of the input
-- (approved), or appears anywhere in the input (banned, so dangerous fragments
-- like "rm -rf" are caught wherever they sit).
local M = {}

---@param name string tool name
---@param input string the tool's input/argument string
---@param policy { approved: string[], banned: string[] }
---@return "approved"|"banned"|"ask" verdict, string? matched
function M.classify(name, input, policy)
  policy = policy or {}
  local op = vim.trim(input or "")
  for _, banned in ipairs(policy.banned or {}) do
    if name == banned or (op ~= "" and op:find(banned, 1, true)) then
      return "banned", banned
    end
  end
  for _, approved in ipairs(policy.approved or {}) do
    if name == approved or (op ~= "" and op:sub(1, #approved) == approved) then
      return "approved", approved
    end
  end
  return "ask"
end

return M
