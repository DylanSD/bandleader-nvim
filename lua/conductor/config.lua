-- Loads and normalizes a .conductor config file into a config object.
-- Applies the replace semantics: an agent's tools/skills/instructions replace
-- the global defaults when present (most-specific wins: agent > repo > global).
local format = require("conductor.format")
local paths = require("conductor.paths")

local M = {}

local function read(path)
  local handle = io.open(vim.fn.expand(path), "r")
  if not handle then
    return nil
  end
  local text = handle:read("*a")
  handle:close()
  return text
end

---Resolve a list of paths against the config dir, or nil if the list is absent.
local function resolve_list(list, dir)
  if not list then
    return nil
  end
  local out = {}
  for _, path in ipairs(list) do
    out[#out + 1] = paths.resolve(path, dir)
  end
  return out
end

---@param path string Path to a .conductor file
---@return table? config, string? error
function M.load(path)
  local text = read(path)
  if not text then
    return nil, "cannot read " .. path
  end

  local raw = format.parse(text)
  local dir = vim.fn.fnamemodify(vim.fn.expand(path), ":p:h")

  local global_raw = raw.global or {}
  local global = {
    instructions = resolve_list(global_raw.instructions, dir) or {},
    tools = global_raw.tools or {},
    skills = global_raw.skills or {},
  }
  local permissions_raw = global_raw.permissions or {}
  local permissions = {
    approved = permissions_raw.approved or {},
    banned = permissions_raw.banned or {},
  }

  -- Context providers: name -> { gather = <shell cmd>, summarize = <instruction?> }.
  local providers = {}
  local providers_raw = global_raw.providers or {}
  for _, name in ipairs(format.keys(providers_raw)) do
    local provider = providers_raw[name]
    providers[name] = {
      gather = format.scalar(provider.gather),
      summarize = provider.summarize and format.scalar(provider.summarize) or nil,
      description = provider.description and format.scalar(provider.description) or nil,
    }
  end

  local config = {
    name = format.scalar(raw.conductor),
    path = vim.fn.expand(path),
    dir = dir,
    global = global,
    permissions = permissions,
    providers = providers,
    repos = {},
    repo_order = {},
  }

  local repos_raw = raw.repos or {}
  for _, repo_name in ipairs(format.keys(repos_raw)) do
    local raw_repo = repos_raw[repo_name]
    local repo = {
      name = repo_name,
      root = paths.resolve(format.scalar(raw_repo.root), dir),
      git = raw_repo.git and paths.resolve(format.scalar(raw_repo.git), dir) or nil, -- explicit git anchor (else auto)
      instructions = resolve_list(raw_repo.instructions, dir), -- repo override of global (nil = inherit)
      agents = {},
      agent_order = {},
    }
    local agents_raw = raw_repo.agents or {}
    for _, agent_name in ipairs(format.keys(agents_raw)) do
      local raw_agent = agents_raw[agent_name]
      local skills = (raw_agent.skills and #raw_agent.skills > 0) and raw_agent.skills or global.skills
      repo.agents[agent_name] = {
        name = agent_name,
        template = raw_agent.template and paths.resolve(raw_agent.template, dir) or nil,
        instructions = resolve_list(raw_agent.instructions, dir), -- agent override (nil = inherit)
        skills = skills,
        tools = raw_agent.tools or {}, -- tool NAMES for this agent; no global fallback (global.tools holds dirs)
        context = raw_agent.context or {}, -- provider names whose output pre-loads this phase
      }
      table.insert(repo.agent_order, agent_name)
    end
    config.repos[repo_name] = repo
    table.insert(config.repo_order, repo_name)
  end

  return config
end

return M
