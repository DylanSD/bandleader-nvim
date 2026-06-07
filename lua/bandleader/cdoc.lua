-- Parses a working doc (.ccw): frontmatter (bandleader name + inline repo roots)
-- plus the ordered repo/worktree tree. Deeper lines (phase scaffold) are ignored
-- here — the phase structure comes from the tree itself.
local M = {}

local function indent_of(line)
  return #(line:match("^(%s*)") or "")
end

---@param lines string[] buffer lines
---@return {
---  bandleader: string?,
---  inline_repos: table<string, string>,   -- repo name -> expanded root path
---  repos: { name: string, worktrees: string[] }[]
---}
function M.parse(lines)
  local doc = { bandleader = nil, inline_repos = {}, repos = {} }
  local current_repo
  local fence_count = 0
  local in_frontmatter = false
  local in_repos_block = false -- inside `repos:` within the frontmatter

  for _, raw in ipairs(lines) do
    local content = vim.trim(raw)

    if content == "---" then
      fence_count = fence_count + 1
      in_frontmatter = fence_count == 1
      if fence_count == 2 then
        in_repos_block = false
      end

    elseif in_frontmatter then
      -- `bandleader: <name>` (or legacy `conductor: <name>`)
      local pointer = content:match("^bandleader:%s+(.+)$") or content:match("^conductor:%s+(.+)$")
      if pointer then
        doc.bandleader = vim.trim(pointer)
        in_repos_block = false
      elseif content == "repos:" then
        in_repos_block = true
      elseif in_repos_block and indent_of(raw) >= 2 then
        -- `  <repo>: <path>`
        local repo_name, repo_root = content:match("^(%S+):%s+(.+)$")
        if repo_name and repo_root then
          doc.inline_repos[repo_name] = vim.fn.expand(vim.trim(repo_root))
        end
      else
        in_repos_block = false
      end

    elseif fence_count >= 2 and content ~= "" and content:sub(1, 1) ~= "#" then
      -- Body: repo (indent 0) and worktree (indent 2) lines only.
      local ind = indent_of(raw)
      if ind == 0 then
        current_repo = { name = content:match("^(%S+)"), worktrees = {} }
        table.insert(doc.repos, current_repo)
      elseif ind == 2 and current_repo then
        table.insert(current_repo.worktrees, content:match("^(%S+)"))
      end
    end
  end

  return doc
end

return M
