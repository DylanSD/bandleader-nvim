-- Conductor: a master-detail orchestration UI over many git worktrees.
--   * Left panel = the working doc (.ccw): a hand-authored index tree. You type
--     `[split <id>]` wherever you want a chat; the plugin reads the doc (never
--     rewrites it), scans the markers, and gives each its own chat buffer.
--   * One detail split on the right whose content follows the cursor.
-- This file is the entry point: shared state + config + the two composed layers
-- (core/ui = panes & node-content API, core/request = the LLM pipeline).
local config_loader = require("conductor.config")
local cdoc = require("conductor.cdoc")

local M = {}

-- ── config / shared state ───────────────────────────────────────────────────
M.opts = {
  adapter = "openai",
  base_url = "https://llm.londonary.com/v1", -- llama.cpp server (OpenAI-compatible)
  model = "local-model", -- llama.cpp ignores this; serves its loaded model
  api_key = nil,
  think = false,
  max_tokens = 1024,
  auto_build = true, -- open a .ccw → build automatically (no :ConductorBuild needed)
  -- Tree icons (nerd font) by depth: repo → worktree → phase → node. Set to ""
  -- to drop an icon. Colors are the ConductorRepo/Worktree/Phase/Node highlight
  -- groups (linked to sensible defaults; override with :highlight).
  icons = { repo = "", worktree = "", phase = "", node = "" },
  -- Declarative actions: name -> { instruction, apply = <registered M.fn name>, tools }.
  -- Add your own in setup() without writing code (reuse the built-in appliers).
  actions = {
    compact = {
      instruction = "You compact a working note. Preserve every decision, the current plan, agreed points, and open questions; drop chatter and redundancy. Output ONLY the compacted note.",
      apply = "replace_buffer",
    },
    tldr = {
      instruction = "Write a one-line TL;DR of the note. Output only the single sentence.",
      apply = "replace_buffer",
    },
  },
}

function M.setup(opts)
  M.opts = vim.tbl_deep_extend("force", M.opts, opts or {})
end

-- buffers: id -> { buf, address };  ids: address -> id;  detail_win: the one split.
-- skill_cache: "<worktree>:<name>" -> output (session cache for {{skill:…}} tokens).
M.state = { bufnr = nil, config = nil, doc = nil, buffers = {}, ids = {}, detail_win = nil, current_id = nil, stats_ns = nil, stats_marks = {}, skill_cache = {} }

---Split an address into its parts + resolved repo/agent config + worktree cwd.
---Shared by ui, request, and compose.
function M.resolve_node(address)
  local parts = vim.split(address, "/", { plain = true })
  local repo_config = M.state.config and M.state.config.repos[parts[1]]
  return {
    address = address,
    repo = parts[1],
    worktree = parts[2],
    phase = parts[3],
    node = parts[4],
    repo_config = repo_config,
    agent_config = repo_config and repo_config.agents[parts[3]],
    cwd = repo_config and vim.fs.joinpath(repo_config.root, parts[2]) or nil,
  }
end

-- Operations the user approved with "Always" this session.
M.session_approved = {}

---Prompt before a destructive operation. Returns "yes" | "no" | "always".
---Reassign M.confirm to customize (or stub in tests).
function M.confirm(operation)
  local choice = vim.fn.confirm("Conductor — run this operation?\n  " .. operation, "&Yes\n&No\n&Always", 2)
  return (choice == 1 and "yes") or (choice == 3 and "always") or "no"
end

-- ── extension registries ─────────────────────────────────────────────────────
-- Hooks: before_send handlers, fn(req, api). Features live here, not in core.
M.hooks = { before_send = {} }
function M.on(event, fn)
  M.hooks[event] = M.hooks[event] or {}
  M.hooks[event][#M.hooks[event] + 1] = fn
end

-- Named functions (appliers), invocable from action configs: fn(req, api, text).
M.fn = {}
function M.define(name, fn)
  M.fn[name] = fn
end

-- ── compose the layers onto M (ui first; request uses M.api / M.cursor_marker) ──
require("conductor.core.ui")(M)
require("conductor.core.request")(M)
require("conductor.core.compose")(M)

-- ── entry points ─────────────────────────────────────────────────────────────
---Resolve a working doc's `conductor:` pointer to a .ccdef file path.
local function find_config(pointer, doc_dir)
  local function expand_relative(path)
    if path:sub(1, 1) == "~" or path:sub(1, 1) == "/" then
      return vim.fn.expand(path)
    end
    return vim.fs.normalize(vim.fs.joinpath(doc_dir, path))
  end

  if pointer:match("%.ccdef$") then
    return expand_relative(pointer)
  end

  local search_dirs = {
    doc_dir,
    vim.fs.joinpath(doc_dir, "conductors"),
    vim.fs.normalize(vim.fs.joinpath(doc_dir, "..", "conductors")),
  }
  for _, dir in ipairs(search_dirs) do
    for _, file in ipairs(vim.fn.globpath(dir, "*.ccdef", false, true)) do
      local config = config_loader.load(file)
      if config and config.name == pointer then
        return file
      end
    end
  end
  return nil
end

---Read the working doc, ensure its worktree dirs exist, and scan its markers.
---The tree itself is hand-authored and is never rewritten.
function M.build()
  local bufnr = vim.api.nvim_get_current_buf()
  local doc = cdoc.parse(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
  if not doc.conductor then
    return vim.notify("Conductor: working doc has no `conductor:` pointer", vim.log.levels.ERROR)
  end

  local doc_dir = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":h")
  local config_path = find_config(doc.conductor, doc_dir)
  if not config_path then
    return vim.notify("Conductor: no config named '" .. doc.conductor .. "'", vim.log.levels.ERROR)
  end
  local config, err = config_loader.load(config_path)
  if not config then
    return vim.notify("Conductor: " .. err, vim.log.levels.ERROR)
  end

  M.flush_all()
  M.reset_detail()
  M.state.bufnr, M.state.config, M.state.doc = bufnr, config, doc
  M.attach(bufnr)

  -- Worktrees are created explicitly (`:ConductorWorktree` / <localleader>cw) as
  -- real git worktrees — build no longer pre-creates empty dirs.
  local chats = M.sync() or 0
  M.show_at_cursor()
  vim.notify("Conductor: " .. chats .. " chat splits ready")
end

return M
