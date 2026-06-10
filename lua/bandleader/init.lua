-- BandLeader: a master-detail orchestration UI over many git worktrees.
--   * Left panel = the working doc (.ccw): a hand-authored index tree. You type
--     `{{label: summary}}` wherever you want a chat session; the plugin reads
--     the doc, scans the markers, and gives each its own chat buffer.
--   * One detail split on the right whose content follows the cursor.
-- This file is the entry point: shared state + config + the two composed layers
-- (core/ui = panes & node-content API, core/session = the opencode pipeline).
local cdoc = require("bandleader.cdoc")

local M = {}

-- ── config / shared state ───────────────────────────────────────────────────
M.opts = {
  opencode = {
    cmd = "opencode",   -- binary to spawn
    host = "127.0.0.1", -- bind host for auto-served instance
    port = nil,         -- nil = try 4096 then auto-discover; or set a fixed port
    base_url = nil,     -- nil = auto-discovered; or point at an existing server
    auto_serve = true,  -- connect to existing or spawn `opencode serve` on build
    cwd = nil,          -- working dir for the serve process; nil = common repo root
    model = nil,        -- opencode model name (nil = opencode's own default)
    agent = nil,        -- default agent; phase name used as agent when nil
    agents = {},        -- fallback agent names for the picker when no .opencode/agent/*.md files exist
    skills = {},        -- fallback skill names for the picker when no .opencode/skill/*.md files exist
    hint_skill = "problem-solving", -- the single example skill shown in the header hint (picker shows all)
    context_limit = nil, -- model context window (tokens) for the "ctx N%" meter; nil shows raw token count
    history = "compacted", -- buffer view of a session: "compacted" (from the latest summary) | "full" (entire transcript)
  },
  auto_build = true, -- open a .ccw → build automatically
  show_help = true,  -- render the keymap/command cheatsheet at the bottom of the tree pane
  diff_base = "main", -- base ref for "diff vs main" (`<diff_base>...HEAD`); e.g. "origin/main"
  icons = { repo = "", worktree = "", phase = "", node = "" },
}

function M.setup(opts)
  M.opts = vim.tbl_deep_extend("force", M.opts, opts or {})
end

M.state = {
  bufnr = nil, config = nil, doc = nil,
  buffers = {}, ids = {}, detail_win = nil, current_id = nil,
  stats_ns = nil, stats_marks = {},
}

---Split an address into its parts + resolved repo/agent config + worktree cwd.
---The address is repo/worktree/phase/node, but a worktree (= git branch) name may
---itself contain slashes (e.g. `feature/login`), which git stores as a nested dir.
---So anchor from both ends — repo first, node last, phase second-last — and let the
---worktree absorb everything in between. (Node is always a slug; phase is one token.)
function M.resolve_node(address)
  local parts = vim.split(address, "/", { plain = true })
  local repo = parts[1]
  local node = parts[#parts]
  local phase = #parts >= 3 and parts[#parts - 1] or nil
  local worktree = #parts >= 4 and table.concat({ unpack(parts, 2, #parts - 2) }, "/")
    or parts[2]
  local repo_config = M.state.config and M.state.config.repos[repo]
  return {
    address = address,
    repo = repo,
    worktree = worktree,
    phase = phase,
    node = node,
    repo_config = repo_config,
    agent_config = repo_config and repo_config.agents and repo_config.agents[phase],
    cwd = repo_config and worktree and vim.fs.joinpath(repo_config.root, worktree) or nil,
  }
end

M.session_approved = {}

---Start the opencode server and store its base_url.
function M.serve()
  -- Default cwd: common prefix of all configured repo roots.
  if not M.opts.opencode.cwd and M.state.config then
    local roots = {}
    for _, repo in pairs(M.state.config.repos) do
      if repo.root then roots[#roots + 1] = vim.fn.expand(repo.root) end
    end
    if #roots == 1 then
      M.opts.opencode.cwd = roots[1]
    elseif #roots > 1 then
      -- Walk up until all paths share the prefix.
      local parts = vim.split(roots[1], "/", { plain = true })
      for i = 2, #roots do
        local other = vim.split(roots[i], "/", { plain = true })
        local j = 1
        while j <= math.min(#parts, #other) and parts[j] == other[j] do j = j + 1 end
        parts = vim.list_slice(parts, 1, j - 1)
      end
      local prefix = table.concat(parts, "/")
      if prefix ~= "" then M.opts.opencode.cwd = prefix end
    end
  end
  -- on_ready fires (async, scheduled) once the server URL is known.
  M.opts.opencode.on_ready = function(url)
    M.opts.opencode.base_url = url
    if M.reconnect_sessions then M.reconnect_sessions() end
  end
  local served = require("bandleader.opencode").serve(M.state, M.opts.opencode)
  if served then
    M.opts.opencode.base_url = served
  end
  return served
end

---Prompt before a destructive operation. Returns "yes" | "no" | "always".
function M.confirm(operation)
  local choice = vim.fn.confirm("BandLeader — run this operation?\n  " .. operation, "&Yes\n&No\n&Always", 2)
  return (choice == 1 and "yes") or (choice == 3 and "always") or "no"
end

M.hooks = { before_send = {} }
function M.on(event, fn)
  M.hooks[event] = M.hooks[event] or {}
  M.hooks[event][#M.hooks[event] + 1] = fn
end

-- ── layer composition ─────────────────────────────────────────────────────────
require("bandleader.core.ui")(M)
require("bandleader.core.session")(M)
require("bandleader.core.compose")(M)
require("bandleader.core.worktree")(M) -- diff / changed-files / lazygit / attachments

-- ── build ─────────────────────────────────────────────────────────────────────

---Build a config from the inline `repos:` block in the .ccw frontmatter.
function M.make_config(doc)
  local config = {
    name = doc.bandleader or "bandleader",
    repos = {},
    repo_order = {},
  }
  for repo_name, root in pairs(doc.inline_repos or {}) do
    config.repos[repo_name] = { name = repo_name, root = root, git = nil, agents = {} }
    table.insert(config.repo_order, repo_name)
  end
  return config
end

---Re-read the working doc's frontmatter + tree and rescan markers, WITHOUT tearing
---down the detail pane. Triggered on save so newly-added `repos:` / nodes appear.
function M.rescan()
  local bufnr = M.state.bufnr
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then return end
  local doc = cdoc.parse(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
  M.state.doc = doc
  M.state.config = M.make_config(doc)
  M.sync()
end

---Read the working doc and stand up the UI.
function M.build()
  local bufnr = vim.api.nvim_get_current_buf()
  local doc = cdoc.parse(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))

  if not next(doc.inline_repos or {}) then
    return vim.notify(
      "BandLeader: add a `repos:` block to the frontmatter (see examples/demo.ccw)",
      vim.log.levels.ERROR
    )
  end

  if M.opts.opencode.base_url == nil and M.opts.opencode.auto_serve then
    M.serve()
  end

  M.flush_all()
  M.reset_detail()
  M.state.bufnr = bufnr
  M.state.config = M.make_config(doc)
  M.state.doc = doc
  M.attach(bufnr)

  local chats = M.sync() or 0

  -- Reconnect SSE subscriptions for any sessions persisted from a previous run.
  if M.reconnect_sessions then
    M.reconnect_sessions()
  end

  M.show_at_cursor()
  vim.notify("BandLeader: " .. chats .. " chat splits ready")
end

---Load a fixed set of config files into the quickfix list (idempotent).
function M.load_configs()
  local home = vim.env.HOME or "~"
  local configs = {
    -- neovim
    vim.fn.expand(home .. "/.config/nvim/init.lua"),
    vim.fn.expand(home .. "/.config/nvim/lua/"),
    -- opencode
    vim.fn.expand(home .. "/.config/opencode/opencode.json"),
    vim.fn.expand(home .. "/.config/opencode/AGENTS.md"),
    -- bandleader.nvim
    vim.fn.expand(vim.fn.getcwd() .. "/lua/bandleader/init.lua"),
  }
  -- Keep only files that actually exist
  local entries = {}
  for _, f in ipairs(configs) do
    if vim.loop.fs_stat(f) then
      entries[#entries + 1] = { filename = f, col = 1, text = f }
    end
  end
  if #entries == 0 then
    return vim.notify("BandLeader: no config files found", vim.log.levels.WARN)
  end
  local winid = vim.api.nvim_get_current_win()
  vim.fn.setqflist(winid, entries, "r")
  vim.cmd("copen")
  vim.notify("BandLeader: loaded " .. #entries .. " config file(s) into quickfix")
end

return M
