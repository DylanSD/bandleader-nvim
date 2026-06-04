-- Conductor UI layer: the master-detail panes.
--   * One detail split, cursor-driven; one buffer per `[split <id>]` marker.
--   * The node-content API (M.api) — pure `lines` transforms + store-write + refresh.
--   * Marker/tree parsing helpers, token-stats ghost text, autocmd wiring.
-- Attached to the shared module table M by init.lua.
local store = require("conductor.store")
local lines = require("conductor.lines")
local regions = require("conductor.regions")

return function(M)
  local function indent_of(line)
    return #(line:match("^%s*") or "")
  end

  ---The id inside a `[split <id>]` marker line, or nil.
  local function marker_id(line)
    return line:match("%[split%s+([%w%-_]+)%]")
  end

  ---Build a node address from a line's heading ancestors plus its own id/token.
  local function address_of_line(buf_lines, row)
    local base = indent_of(buf_lines[row])
    local segments = {}
    for target = base - 2, 0, -2 do
      for index = row, 1, -1 do
        local line = buf_lines[index]
        if vim.trim(line) ~= "" and indent_of(line) == target then
          local token = vim.trim(line):match("^(%S+)")
          if token ~= "---" then
            table.insert(segments, 1, token)
          end
          break
        end
      end
    end
    segments[#segments + 1] = marker_id(buf_lines[row]) or vim.trim(buf_lines[row]):match("^(%S+)")
    return segments
  end

  ---The marker (address, id) under the tree cursor, or nil if not on a marker.
  function M.cursor_marker()
    local bufnr = M.state.bufnr
    if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
      return nil
    end
    local win = vim.fn.bufwinid(bufnr)
    if win == -1 then
      return nil
    end
    local buf_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local id = buf_lines[row] and marker_id(buf_lines[row])
    if not id then
      return nil
    end
    return table.concat(address_of_line(buf_lines, row), "/"), id
  end

  ---The (repo, worktree) under the tree cursor — derived from the indent-0 and
  ---indent-2 ancestors of the cursor line. nil if the cursor isn't on/under a
  ---worktree (e.g. on a bare repo line or the frontmatter).
  function M.worktree_at_cursor()
    local bufnr = M.state.bufnr
    local win = bufnr and vim.api.nvim_buf_is_valid(bufnr) and vim.fn.bufwinid(bufnr)
    if not win or win == -1 then
      return nil
    end
    local buf_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local row = vim.api.nvim_win_get_cursor(win)[1]
    if not buf_lines[row] or indent_of(buf_lines[row]) < 2 then
      return nil -- on a repo line or frontmatter
    end
    local function ancestor(target_indent)
      for index = row, 1, -1 do
        local line = buf_lines[index]
        if vim.trim(line) ~= "" and indent_of(line) == target_indent then
          return vim.trim(line):match("^(%S+)")
        end
      end
    end
    local repo, worktree = ancestor(0), ancestor(2)
    if repo and worktree then
      return repo, worktree
    end
  end

  -- ── node-content API ──────────────────────────────────────────────────────
  local function node_path(address)
    return store.path(M.state.config.name, address)
  end

  ---Reload a node's CHAT region (below `---`) from its store, preserving the
  ---marker + template above. Skipped if the user has unsaved edits.
  local function refresh_node(address)
    local id = M.state.ids[address]
    local entry = id and M.state.buffers[id]
    if not (entry and vim.api.nvim_buf_is_valid(entry.buf) and not vim.bo[entry.buf].modified) then
      return
    end
    local chat = store.read(node_path(address))
    local r = regions.split(vim.api.nvim_buf_get_lines(entry.buf, 0, -1, false))
    local base = r.divider_row or 0 -- 0-based start of the chat region
    -- Replace only the changed tail (the reply appends at the end) so extmarks on
    -- unchanged lines — context marks, the render — survive the streaming refresh.
    local current = vim.api.nvim_buf_get_lines(entry.buf, base, -1, false)
    local common = 0
    while common < #current and common < #chat and current[common + 1] == chat[common + 1] do
      common = common + 1
    end
    if common < #current or #chat ~= #current then
      local tail = {}
      for i = common + 1, #chat do
        tail[#tail + 1] = chat[i]
      end
      vim.api.nvim_buf_set_lines(entry.buf, base + common, -1, false, tail)
    end
    vim.bo[entry.buf].modified = false
    if M.render_context then -- repaint the (possibly extended) buffer
      M.render_context(entry.buf)
    end
  end

  M.api = {}
  function M.api.get(address)
    return store.read(node_path(address))
  end
  function M.api.set(address, content)
    store.write(node_path(address), type(content) == "table" and content or vim.split(content, "\n", { plain = true }))
    refresh_node(address)
  end
  function M.api.append(address, content)
    M.api.set(address, lines.append(M.api.get(address), content))
  end
  function M.api.prepend(address, content)
    M.api.set(address, lines.prepend(M.api.get(address), content))
  end
  function M.api.insert(address, at, content)
    M.api.set(address, lines.insert(M.api.get(address), at, content))
  end
  function M.api.prepend_region(address, open, close, body)
    M.api.set(address, lines.prepend_region(M.api.get(address), open, close, body))
  end
  function M.api.append_text(address, text) -- raw char append; the streaming hot path
    store.append_raw(node_path(address), text)
    refresh_node(address)
  end
  M.api.notify = vim.notify

  -- ── buffers / windows ─────────────────────────────────────────────────────
  ---Save a node buffer: the template region (above `---`) to the SHARED template
  ---file, the chat region (below `---`) to the per-node store.
  local function flush_buffer(id)
    local entry = M.state.buffers[id]
    if not (entry and M.state.config and vim.api.nvim_buf_is_valid(entry.buf) and vim.bo[entry.buf].modified) then
      return
    end
    local r = regions.split(vim.api.nvim_buf_get_lines(entry.buf, 0, -1, false))
    if entry.template_path and r.divider_row then
      store.write(entry.template_path, r.template)
    end
    store.write(node_path(entry.address), r.chat)
    vim.bo[entry.buf].modified = false
  end

  function M.flush_all()
    for id in pairs(M.state.buffers) do
      flush_buffer(id)
    end
  end

  local function new_node_buf(id)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].buftype = "acwrite"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].filetype = "markdown"
    vim.api.nvim_buf_set_name(buf, "conductor://" .. id)
    vim.api.nvim_create_autocmd("BufWriteCmd", {
      buffer = buf,
      callback = function()
        flush_buffer(id)
        if M.on_node_saved then -- compose layer: scan tokens + gated send
          M.on_node_saved(buf)
        end
      end,
    })
    vim.keymap.set("n", "<localleader>cc", function()
      M.send()
    end, { buffer = buf, desc = "Conductor: send to LLM" })
    vim.keymap.set("n", "<localleader>ck", function()
      M.compact()
    end, { buffer = buf, desc = "Conductor: compact this buffer" })
    if M.node_attached then -- compose layer wires token scan / expand / send gate
      M.node_attached(buf)
    end
    return buf
  end

  ---Create (or rebind) the composer buffer for an id: marker + shared template
  ---(from the phase's template file) + `---` + this node's chat (from its store).
  local function ensure_buffer(id, address)
    local entry = M.state.buffers[id]
    if entry and vim.api.nvim_buf_is_valid(entry.buf) then
      entry.address = address
      return entry
    end
    local node = M.resolve_node(address)
    local template_path = node.agent_config and node.agent_config.template
    -- The whole buffer is the context by default; include/exclude regions
    -- (<localleader>c+ / c- on a selection) narrow it. See core/compose.
    local content = {}
    vim.list_extend(content, template_path and store.read(template_path) or {})
    content[#content + 1] = regions.DIVIDER
    local chat = store.read(node_path(address))
    if #chat == 0 then
      chat = { regions.USER_MARK, "" } -- a place to type the first message
    end
    vim.list_extend(content, chat)

    local buf = new_node_buf(id)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, content)
    vim.bo[buf].modified = false
    M.state.buffers[id] = { buf = buf, address = address, template_path = template_path }
    if M.scan_tokens then -- compose layer: run {{skill:…}} tokens for this buffer
      M.scan_tokens(buf)
    end
    return M.state.buffers[id]
  end

  local function ensure_window()
    if M.state.detail_win and vim.api.nvim_win_is_valid(M.state.detail_win) then
      return
    end
    local origin = vim.api.nvim_get_current_win()
    vim.cmd("rightbelow vsplit")
    M.state.detail_win = vim.api.nvim_get_current_win()
    vim.api.nvim_set_current_win(origin)
  end

  local function show_node(id, address)
    if M.state.current_id and M.state.current_id ~= id then
      local prev = M.state.buffers[M.state.current_id]
      if prev and M.capture_folds then -- remember fold state before leaving
        pcall(M.capture_folds, prev.buf)
      end
      flush_buffer(M.state.current_id)
    end
    M.state.ids[address] = id
    local entry = ensure_buffer(id, address)
    ensure_window()
    vim.api.nvim_win_set_buf(M.state.detail_win, entry.buf)
    M.state.current_id = id
    if M.node_shown then -- compose layer: restore remembered folds
      pcall(M.node_shown, entry.buf)
    end
    M.refresh_winbar(entry.buf)
  end

  ---Set the detail window's winbar: `id · address   ⟨context summary⟩`.
  function M.refresh_winbar(bufnr)
    local win = vim.fn.bufwinid(bufnr)
    if win == -1 then
      return
    end
    local id, address
    for marker_id_, entry in pairs(M.state.buffers) do
      if entry.buf == bufnr then
        id, address = marker_id_, entry.address
      end
    end
    if not id then
      return
    end
    local ctx = M.context_summary and ("   " .. M.context_summary(bufnr)) or ""
    pcall(function()
      vim.wo[win].winbar = id .. " · " .. address .. ctx
    end)
  end

  ---Follow the cursor: if it's on a `[split <id>]` line, show that buffer.
  function M.show_at_cursor()
    if not M.state.config then
      return
    end
    local address, id = M.cursor_marker()
    if address then
      show_node(id, address)
    end
  end

  ---Render token stats as ghost text on a node's `[split <id>]` line, in place.
  function M.set_stats(address, stats)
    local id = M.state.ids[address]
    local bufnr = M.state.bufnr
    if not (id and bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
      return
    end
    M.state.stats_ns = M.state.stats_ns or vim.api.nvim_create_namespace("conductor-stats")
    local buf_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local row
    for index, line in ipairs(buf_lines) do
      if marker_id(line) == id then
        row = index
        break
      end
    end
    if not row then
      return
    end
    local function human(n)
      if not n then
        return "?"
      end
      return n >= 1000 and string.format("%.1fk", n / 1000) or tostring(n)
    end
    local label = string.format("  ^%s v%s", human(stats.sent), human(stats.recv))
    if stats.tps then
      label = label .. string.format(" %d t/s", math.floor(stats.tps + 0.5))
    end
    M.state.stats_marks[id] = vim.api.nvim_buf_set_extmark(bufnr, M.state.stats_ns, row - 1, 0, {
      id = M.state.stats_marks[id],
      virt_text = { { label, "Comment" } },
      virt_text_pos = "eol",
    })
  end

  -- ── tree decoration: per-depth icons + colors ────────────────────────────
  local tree_ns = vim.api.nvim_create_namespace("conductor-tree")
  local DEPTH_HL = { "ConductorRepo", "ConductorWorktree", "ConductorPhase", "ConductorNode" }

  local function setup_highlights()
    local defaults = {
      ConductorRepo = "Directory",
      ConductorWorktree = "Function",
      ConductorPhase = "Type",
      ConductorNode = "String",
    }
    for group, link in pairs(defaults) do
      pcall(vim.api.nvim_set_hl, 0, group, { link = link, default = true })
    end
  end

  ---Decorate the tree: an inline icon + line highlight per depth (repo → worktree
  ---→ phase → node). Skips the frontmatter and blank lines. Non-destructive
  ---(extmarks only — never edits the .ccw).
  function M.decorate_tree()
    local bufnr = M.state.bufnr
    if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
      return
    end
    setup_highlights()
    vim.api.nvim_buf_clear_namespace(bufnr, tree_ns, 0, -1)
    local icons = M.opts.icons or {}
    local icon_by_depth = { icons.repo, icons.worktree, icons.phase, icons.node }
    local buf_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local in_frontmatter, seen_fence = false, false
    for row, line in ipairs(buf_lines) do
      local trimmed = vim.trim(line)
      -- Skip the leading `--- … ---` frontmatter (conductor: pointer).
      if trimmed == "---" then
        in_frontmatter = not seen_fence
        seen_fence = true
      elseif trimmed ~= "" and not in_frontmatter then
        local indent = #(line:match("^%s*") or "")
        local depth = math.min(math.floor(indent / 2), 3)
        if marker_id(line) then
          depth = 3
        end
        local group = DEPTH_HL[depth + 1]
        local icon = icon_by_depth[depth + 1]
        if icon and icon ~= "" then
          vim.api.nvim_buf_set_extmark(bufnr, tree_ns, row - 1, indent, {
            virt_text = { { icon .. " ", group } },
            virt_text_pos = "inline",
          })
        end
        vim.api.nvim_buf_set_extmark(bufnr, tree_ns, row - 1, indent, {
          end_row = row - 1,
          end_col = #line,
          hl_group = group,
        })
      end
    end
  end

  ---Scan the doc for `[split <id>]` markers and stand up a chat buffer for each.
  function M.sync()
    if not (M.state.config and M.state.bufnr and vim.api.nvim_buf_is_valid(M.state.bufnr)) then
      return
    end
    local buf_lines = vim.api.nvim_buf_get_lines(M.state.bufnr, 0, -1, false)
    local count = 0
    for row, line in ipairs(buf_lines) do
      local id = marker_id(line)
      if id then
        local address = table.concat(address_of_line(buf_lines, row), "/")
        M.state.ids[address] = id
        ensure_buffer(id, address)
        count = count + 1
      end
    end
    M.decorate_tree()
    return count
  end

  function M.reset_detail()
    if M.state.detail_win and vim.api.nvim_win_is_valid(M.state.detail_win) then
      pcall(vim.api.nvim_win_close, M.state.detail_win, true)
    end
    for _, entry in pairs(M.state.buffers) do
      if vim.api.nvim_buf_is_valid(entry.buf) then
        pcall(vim.api.nvim_buf_delete, entry.buf, { force = true })
      end
    end
    if M.state.stats_ns and M.state.bufnr and vim.api.nvim_buf_is_valid(M.state.bufnr) then
      vim.api.nvim_buf_clear_namespace(M.state.bufnr, M.state.stats_ns, 0, -1)
    end
    M.state.buffers, M.state.ids, M.state.detail_win, M.state.current_id, M.state.stats_marks = {}, {}, nil, nil, {}
  end

  ---Re-open / focus the detail split for the marker under the cursor.
  function M.open_split()
    M.show_at_cursor()
    if M.state.detail_win and vim.api.nvim_win_is_valid(M.state.detail_win) then
      vim.api.nvim_set_current_win(M.state.detail_win)
    end
  end

  ---Wire the tree buffer's autocmds: cursor-follow, save-sync, win-close + exit flush.
  function M.attach(bufnr)
    local group = vim.api.nvim_create_augroup("Conductor", { clear = true })
    vim.api.nvim_create_autocmd("CursorMoved", {
      group = group,
      buffer = bufnr,
      callback = function()
        M.show_at_cursor()
      end,
    })
    vim.api.nvim_create_autocmd("BufWritePost", {
      group = group,
      buffer = bufnr,
      callback = function()
        M.sync()
      end,
    })
    vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
      group = group,
      buffer = bufnr,
      callback = function()
        M.decorate_tree() -- keep icons/colors live as you edit the doc
      end,
    })
    vim.api.nvim_create_autocmd("WinClosed", {
      group = group,
      callback = function(args)
        if M.state.detail_win and tonumber(args.match) == M.state.detail_win then
          if M.state.current_id then
            flush_buffer(M.state.current_id)
          end
          M.state.detail_win = nil
        end
      end,
    })
    vim.api.nvim_create_autocmd("VimLeavePre", {
      group = group,
      callback = function()
        if M.state.current_id and M.capture_folds then
          local entry = M.state.buffers[M.state.current_id]
          if entry then
            pcall(M.capture_folds, entry.buf)
          end
        end
        M.flush_all()
      end,
    })
  end
end
