-- Parses a working doc (.cdoc): the `conductor:` pointer plus the ordered
-- repos and their worktrees. Deeper lines (expanded phase scaffold) are
-- ignored here -- the phase structure comes from the config's templates.
local M = {}

local function indent_of(line)
  return #(line:match("^(%s*)") or "")
end

---@param lines string[] buffer lines
---@return { conductor: string?, repos: { name: string, worktrees: string[] }[] }
function M.parse(lines)
  local doc = { conductor = nil, repos = {} }
  local current_repo

  for _, raw in ipairs(lines) do
    local content = vim.trim(raw)
    if content ~= "" and content ~= "---" and content:sub(1, 1) ~= "#" then
      local pointer = content:match("^conductor:%s+(.+)$")
      local indent = indent_of(raw)
      if pointer then
        doc.conductor = vim.trim(pointer)
      elseif indent == 0 then
        current_repo = { name = content:match("^(%S+)"), worktrees = {} }
        table.insert(doc.repos, current_repo)
      elseif indent == 2 and current_repo then
        table.insert(current_repo.worktrees, content:match("^(%S+)"))
      end
    end
  end

  return doc
end

return M
