-- BandLeader UI layer: the master-detail panes.
--   * One detail split, cursor-driven; one buffer per `{{label: summary}}` marker.
--   * The node-content API (M.api) — direct buffer reads/writes; no local store.
--   * Marker/tree parsing helpers, session ghost text, autocmd wiring.
-- Attached to the shared module table M by init.lua.
local regions = require("bandleader.regions")

return function(M)
  local function indent_of(line)
    return #(line:match("^%s*") or "")
  end

  ---Parse a `{{label: summary}}` marker. Returns (label_slug, raw_label, summary) or nil.
  local function parse_marker(line)
    -- Full form: {{label: summary text}}
    local raw_label, summary = line:match("{{%s*([^:}]+):%s*([^}]*)}}")
    if raw_label and vim.trim(raw_label) ~= "" then
      local label = vim.trim(raw_label)
      local slug = label:lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
      return slug, label, vim.trim(summary or "")
    end
    -- Bare form: {{label}} (no colon) — treat entire content as label, empty summary
    local bare = line:match("{{%s*([^}]+)%s*}}")
    if bare and vim.trim(bare) ~= "" and not bare:find(":") then
      local label = vim.trim(bare)
      local slug = label:lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
      return slug, label, ""
    end
  end

  ---The stable slug id inside a `{{label: ...}}` marker line, or nil.
  local function marker_id(line)
    local slug = parse_marker(line)
    return slug
  end

  -- Expose so compose.lua can check lines without duplicating the pattern.
  M.marker_id = marker_id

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

  -- ── node-content API ─────────────────────────────────────────────────────
  -- All operations go directly to the in-memory buffer. opencode is the source
  -- of truth; the store is only used for metadata (sessions.json, folds, times).

  local function buf_for(address)
    local id = M.state.ids[address]
    local entry = id and M.state.buffers[id]
    return (entry and vim.api.nvim_buf_is_valid(entry.buf)) and entry.buf or nil
  end

  ---The node entry (with .buf / .address / .id) whose buffer is `buf`, or nil.
  ---Single source of truth for "which node owns this buffer?".
  function M.entry_of(buf)
    for _, entry in pairs(M.state.buffers) do
      if entry.buf == buf then return entry end
    end
  end

  M.api = {}

  ---Return the chat lines (below `---`) from the node's live buffer.
  function M.api.get(address)
    local buf = buf_for(address)
    if not buf then return {} end
    local all = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    return regions.split(all).chat
  end

  ---Replace the chat region of the node's buffer with new lines.
  function M.api.set(address, chat_lines)
    local buf = buf_for(address)
    if not buf then return end
    local all = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local r = regions.split(all)
    -- divider_row is 1-indexed; lines after it start at 0-indexed divider_row.
    local base = r.divider_row or 0
    vim.api.nvim_buf_set_lines(buf, base, -1, false, chat_lines)
    vim.bo[buf].modified = false
    M.decorate_turns(address)
  end

  ---Append raw text to the last line of the node's buffer (streaming hot path).
  function M.api.append_text(address, text)
    local buf = buf_for(address)
    if not buf then return end
    local parts = vim.split(text, "\n", { plain = true })
    local lc = vim.api.nvim_buf_line_count(buf)
    local last = vim.api.nvim_buf_get_lines(buf, lc - 1, lc, false)[1] or ""
    if #parts == 1 then
      vim.api.nvim_buf_set_lines(buf, lc - 1, lc, false, { last .. parts[1] })
    else
      local new_lines = { last .. parts[1] }
      for i = 2, #parts do new_lines[#new_lines + 1] = parts[i] end
      vim.api.nvim_buf_set_lines(buf, lc - 1, -1, false, new_lines)
    end
    vim.bo[buf].modified = false
  end

  M.api.notify = vim.notify

  -- ── session info header ───────────────────────────────────────────────────
  -- Per-address cache: { summary?, commit_subject?, commit_body?, files? }
  M._header_cache = {}

  -- "   # a · b · c …" listing up to `cap` options, or "" when none discovered.
  local function hint(options, cap)
    if not options or #options == 0 then return "" end
    cap = cap or 6
    local shown = {}
    for i = 1, math.min(cap, #options) do shown[i] = options[i] end
    if #options > cap then shown[#shown + 1] = "…" end
    return "   # " .. table.concat(shown, " · ")
  end

  -- Skills can number in the dozens (global library), so we suggest just ONE
  -- example — the configured `hint_skill` if it's available, else the first —
  -- and leave the full list to the picker (<localleader>bls).
  local function skill_hint(options)
    if #options == 0 then return "" end
    local preferred = M.opts.opencode.hint_skill
    local pick
    for _, name in ipairs(options) do
      if name == preferred then pick = name; break end
    end
    return "   # e.g. " .. (pick or options[1]) .. " — and more"
  end

  local function build_header_lines(address, info)
    local n = M.resolve_node(address)
    local lines = { "## " .. (n.node or n.worktree or address), "" }
    if info.summary and info.summary ~= "" then
      lines[#lines + 1] = "Goal: " .. info.summary
    end
    -- Seed the routing directives: Agent prefilled with the effective default
    -- (config default, else the phase segment), Skill blank. The "# …" hints are
    -- stripped when the value is read, and these lines never leak into context.
    local agents = M.available_agents and M.available_agents(address) or {}
    local skills = M.available_skills and M.available_skills(address) or {}
    local default_agent = M.opts.opencode.agent or n.phase or ""
    lines[#lines + 1] = "Agent: " .. default_agent .. hint(agents)
    lines[#lines + 1] = "Skill: " .. skill_hint(skills)
    lines[#lines + 1] = ""
    return lines
  end

  ---Write the header region (above `---`) once on first visit. Never overwrites.
  function M.update_header(address, info)
    local cache = M._header_cache[address] or {}
    if cache._header_written then return end
    local buf = buf_for(address)
    if not buf then return end
    local all = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local r = regions.split(all)
    local divider_row = r.divider_row or 1
    local header = build_header_lines(address, info)
    vim.api.nvim_buf_set_lines(buf, 0, divider_row - 1, false, header)
    cache._header_written = true
    M._header_cache[address] = cache
    vim.bo[buf].modified = false
  end

  -- Header directive lines (routing, not context): `Agent:`, `Model:`, `Skill:`.
  local function is_directive_line(line)
    return line:match("^Agent:%s") or line:match("^Model:%s") or line:match("^Skill:%s")
  end

  ---A node buffer's header region: every line, and the count above the `---`
  ---divider (the header is `all[1 .. count]`). count is 0 when there's no divider.
  local function header_region(buf)
    local all = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    return all, (regions.split(all).divider_row or 1) - 1
  end

  ---Read the user-editable header area of a node buffer as a context string.
  ---Returns nil if the header only contains the auto title/goal/directive lines.
  function M.header_context(address)
    local buf = buf_for(address)
    if not buf then return nil end
    local all, count = header_region(buf)
    local lines = {}
    for i = 1, count do
      local line = all[i] or ""
      -- Skip the auto title, Goal, and routing directives; keep everything else.
      if not line:match("^##%s") and not line:match("^Goal:%s") and not is_directive_line(line) then
        lines[#lines + 1] = line
      end
    end
    while lines[1] == "" do table.remove(lines, 1) end
    while lines[#lines] == "" do table.remove(lines) end
    if #lines == 0 then return nil end
    return table.concat(lines, "\n")
  end

  ---Read a single header directive value (e.g. "Agent", "Model"), or nil.
  function M.header_directive(address, key)
    local buf = buf_for(address)
    if not buf then return nil end
    local all, count = header_region(buf)
    for i = 1, count do
      local v = (all[i] or ""):match("^" .. key .. ":%s*(.+)$")
      if v then
        v = vim.trim(v:gsub("%s*#.*$", "")) -- drop the trailing "# a · b · c" hint
        if v ~= "" then return v end
      end
    end
    return nil
  end

  ---Upsert a `Key: value` directive line into the node's header (above `---`).
  ---Replaces an existing line for that key, else inserts after the last header
  ---content line (e.g. just below `Goal:`). The picker writes here; users can
  ---also type the same line by hand — both feed M.header_directive / send().
  function M.set_header_directive(address, key, value)
    local buf = buf_for(address)
    if not buf then return end
    local all, count = header_region(buf)
    local found, last_content = nil, 0
    for i = 1, count do
      if (all[i] or ""):match("^" .. key .. ":%s") then found = i end
      if vim.trim(all[i] or "") ~= "" then last_content = i end
    end
    local at = found and (found - 1) or last_content
    vim.api.nvim_buf_set_lines(buf, at, found and found or last_content, false, { key .. ": " .. value })
    vim.bo[buf].modified = false
    M.refresh_winbar(buf)
    M.decorate_header(address) -- the rewrite cleared the line's hint; restore it
  end

  -- ── header keymap hints (ghost text) ─────────────────────────────────────
  local hint_ns = vim.api.nvim_create_namespace("bandleader-hints")

  ---The resolved <localleader> key, for display in hints.
  local function localleader()
    local ll = vim.g.maplocalleader
    if not ll or ll == "" then ll = "\\" end
    return ll == " " and "<Space>" or ll
  end

  ---Right-aligned ghost text on the Agent:/Skill: lines showing how to change them.
  function M.decorate_header(address)
    local buf = buf_for(address)
    if not buf then return end
    vim.api.nvim_buf_clear_namespace(buf, hint_ns, 0, -1)
    local all, count = header_region(buf)
    local ll = localleader()
    local hints = { Agent = ll .. "bla to pick agent", Skill = ll .. "bls to pick skill" }
    for i = 1, count do
      local key = (all[i] or ""):match("^(%u%l+):")
      if hints[key] then
        vim.api.nvim_buf_set_extmark(buf, hint_ns, i - 1, 0, {
          virt_text = { { "⌨ " .. hints[key], "Comment" } },
          virt_text_pos = "right_align",
        })
      end
    end
  end


  -- ── queued attachments (ghost text) ──────────────────────────────────────
  local attach_ns = vim.api.nvim_create_namespace("bandleader-attach")

  ---Show queued file attachments as ghost text on the trailing user-turn line.
  function M.decorate_attachments(address)
    local buf = buf_for(address)
    if not buf then return end
    vim.api.nvim_buf_clear_namespace(buf, attach_ns, 0, -1)
    local list = M._attachments and M._attachments[address]
    if not list or #list == 0 then return end
    local names = {}
    for _, a in ipairs(list) do names[#names + 1] = a.name end
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local row
    for i = #lines, 1, -1 do
      if regions.is_user(lines[i]) then row = i; break end
    end
    if not row then return end
    vim.api.nvim_buf_set_extmark(buf, attach_ns, row - 1, 0, {
      virt_text = { { "  📎 " .. table.concat(names, " · "), "Comment" } },
      virt_text_pos = "eol",
    })
  end

  -- ── buffers / windows ─────────────────────────────────────────────────────
  local function flush_buffer(id)
    local entry = M.state.buffers[id]
    if not (entry and vim.api.nvim_buf_is_valid(entry.buf) and vim.bo[entry.buf].modified) then return end
    vim.bo[entry.buf].modified = false
  end

  function M.flush_all()
    for id in pairs(M.state.buffers) do
      flush_buffer(id)
    end
  end

  local function new_node_buf(id)
    -- Reuse an existing buffer with this name if the module was reloaded.
    local existing = vim.fn.bufnr("bandleader://" .. id)
    if existing ~= -1 and vim.api.nvim_buf_is_valid(existing) then
      return existing
    end
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].buftype = "acwrite"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].filetype = "markdown"
    vim.api.nvim_buf_set_name(buf, "bandleader://" .. id)
    vim.api.nvim_create_autocmd("BufWriteCmd", {
      buffer = buf,
      callback = function()
        flush_buffer(id)
        if M.on_node_saved then -- compose layer: scan tokens + gated send
          M.on_node_saved(buf)
        end
      end,
    })
    local function address_of_buf()
      return (M.entry_of(buf) or {}).address
    end
    vim.keymap.set("n", "<localleader>blc", function()
      M.send()
    end, { buffer = buf, desc = "BandLeader: send to LLM" })
    vim.keymap.set("n", "<localleader>blk", function()
      M.compact()
    end, { buffer = buf, desc = "BandLeader: compact this buffer" })
    vim.keymap.set("n", "<localleader>blr", function()
      local address = address_of_buf()
      if address and M.refresh_session_info then M.refresh_session_info(address) end
    end, { buffer = buf, desc = "BandLeader: refresh session info header" })
    vim.keymap.set("n", "<localleader>bla", function()
      if M.pick_agent then M.pick_agent(address_of_buf()) end
    end, { buffer = buf, desc = "BandLeader: pick opencode agent" })
    vim.keymap.set("n", "<localleader>bls", function()
      if M.pick_skill then M.pick_skill(address_of_buf()) end
    end, { buffer = buf, desc = "BandLeader: pick skill (prompt injection)" })
    vim.keymap.set("n", "<localleader>blh", function()
      if M.resync_session then M.resync_session(address_of_buf()) end
    end, { buffer = buf, desc = "BandLeader: resync buffer from opencode session" })
    vim.keymap.set("n", "<localleader>bld", function()
      if M.diff then M.diff({ vs_main = true }) end
    end, { buffer = buf, desc = "BandLeader: diff worktree vs main" })
    vim.keymap.set("n", "<localleader>blf", function()
      if M.diff then M.diff({}) end
    end, { buffer = buf, desc = "BandLeader: diff worktree (working tree)" })
    vim.keymap.set("n", "<localleader>blF", function()
      if M.pick_changed then M.pick_changed(address_of_buf()) end
    end, { buffer = buf, desc = "BandLeader: pick changed file in worktree" })
    vim.keymap.set("n", "<localleader>blG", function()
      if M.lazygit then M.lazygit(address_of_buf()) end
    end, { buffer = buf, desc = "BandLeader: lazygit in the worktree" })
    vim.keymap.set("n", "<localleader>bli", function()
      if M.pick_attach then M.pick_attach(address_of_buf()) end
    end, { buffer = buf, desc = "BandLeader: attach files/images to next prompt" })
    return buf
  end

  ---Create (or rebind) the buffer for a node. Starts with just the divider +
  ---a blank user turn; hydration from opencode fills in the conversation.
  local function ensure_buffer(id, address)
    local entry = M.state.buffers[id]
    if entry and vim.api.nvim_buf_is_valid(entry.buf) then
      entry.address = address
      return entry
    end
    local buf = new_node_buf(id)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { regions.DIVIDER, "", regions.USER_MARK, "", "" })
    vim.bo[buf].modified = false
    M.state.buffers[id] = { buf = buf, address = address, id = id }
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
      flush_buffer(M.state.current_id)
    end
    M.state.ids[address] = id
    local entry = ensure_buffer(id, address)
    ensure_window()
    vim.api.nvim_win_set_buf(M.state.detail_win, entry.buf)
    M.state.current_id = id
    -- Connect to (or create) the opencode session and hydrate if buffer is empty.
    if M.ensure_session then
      M.ensure_session(address)
    end
    -- Render minimal header immediately on first visit; opencode may enrich it later.
    if not M._header_cache[address] then
      M._header_cache[address] = {}
      M.update_header(address, M._header_cache[address])
    end
    if M.refresh_session_info then
      M.refresh_session_info(address)
    end
    if M.node_shown then -- compose layer: restore remembered folds
      pcall(M.node_shown, entry.buf)
    end
    M.decorate_turns(address)
    M.decorate_header(address)
    M.decorate_attachments(address)
    M.refresh_winbar(entry.buf)
  end

  ---Set the detail window's winbar: `id · address   ⚙ <agent>`.
  function M.refresh_winbar(bufnr)
    local win = vim.fn.bufwinid(bufnr)
    if win == -1 then
      return
    end
    local entry = M.entry_of(bufnr)
    if not entry then
      return
    end
    local id, address = entry.id, entry.address
    -- The effective agent: header override, else the phase segment of the address.
    local agent = M.header_directive(address, "Agent") or M.resolve_node(address).phase
    pcall(function()
      vim.wo[win].winbar = id .. " · " .. address .. (agent and ("   ⚙ " .. agent) or "")
    end)
  end

  ---Follow the cursor: if it's on a `{{label: ...}}` line, show that buffer.
  function M.show_at_cursor()
    if not M.state.config then
      return
    end
    local address, id = M.cursor_marker()
    if address then
      show_node(id, address)
    end
  end

  -- Compact number: 1234 → "1.2k". nil → "…".
  local function human(n)
    if not n then return "…" end
    n = math.floor(n)
    return n >= 1000 and string.format("%.1fk", n / 1000) or tostring(n)
  end

  -- ── live token / context meter ────────────────────────────────────────────
  -- Event-driven (no polling timer): core/session updates M._usage[address] on
  -- each streamed delta + step event, then calls M.refresh_tokens(address) to
  -- repaint the eol readout (↑in ↓out · ctx% · t/s) and the tree ghost from it.
  local SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
  local assist_ns = vim.api.nvim_create_namespace("bandleader-assist")
  M._spin = { frame = 1, addrs = {} } -- addrs[address] = true while a turn is in flight
  M._usage = M._usage or {} -- address -> { up, down, chars, ctx_used, ctx_total, started } (current turn)
  M._totals = M._totals or {} -- address -> { up, down } cumulative session tokens (from session.tokens)

  function M.spinner_char()
    return SPINNER_FRAMES[M._spin.frame] or SPINNER_FRAMES[1]
  end

  ---Build the usage readout for an address: "↑1.2k ↓340 · ctx 8% · 42t/s".
  ---Returns "" when there's no usage data yet.
  function M.meter_text(address)
    local u = M._usage[address]
    if not u then return "" end
    local parts = { "↑" .. human(u.up) .. " ↓" .. human(u.down) }
    if u.ctx_used and u.ctx_used > 0 then
      if u.ctx_total and u.ctx_total > 0 then
        parts[#parts + 1] = string.format("ctx %d%%", math.floor(u.ctx_used / u.ctx_total * 100 + 0.5))
      else
        parts[#parts + 1] = "ctx " .. human(u.ctx_used)
      end
    end
    if M._spin.addrs[address] and u.started then -- in flight: show rate or elapsed
      local secs = ((vim.uv or vim.loop).now() - u.started) / 1000
      if u.down and u.down > 0 and secs > 0.5 then
        parts[#parts + 1] = math.floor(u.down / secs + 0.5) .. "t/s"
      else
        parts[#parts + 1] = string.format("%.0fs", secs)
      end
    end
    return table.concat(parts, " · ")
  end

  ---Place/refresh the eol meter on the last assistant marker line of a node.
  local function render_meter(address)
    local buf = buf_for(address)
    if not buf then return end
    vim.api.nvim_buf_clear_namespace(buf, assist_ns, 0, -1)
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local row
    for i = #lines, 1, -1 do
      if regions.is_assistant(lines[i]) then row = i; break end
    end
    if not row then return end
    local text = M.meter_text(address)
    vim.api.nvim_buf_set_extmark(buf, assist_ns, row - 1, 0, {
      virt_text = { { "  " .. (text ~= "" and text or "working…"), "Comment" } },
      virt_text_pos = "eol",
    })
  end

  ---Tree-pane ghost on the `{{label}}` line: ↑sent ↓recv as the SESSION totals
  ---(cumulative session.tokens) plus the current turn's live count. No id/status —
  ---busy vs idle is obvious from the reply streaming in.
  local function render_ghost(address)
    local id = M.state.ids[address]
    local bufnr = M.state.bufnr
    if not (id and bufnr and vim.api.nvim_buf_is_valid(bufnr)) then return end
    M.state.stats_ns = M.state.stats_ns or vim.api.nvim_create_namespace("bandleader-stats")
    local row
    for index, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
      if marker_id(line) == id then row = index; break end
    end
    if not row then return end
    local tot, cur = M._totals[address] or {}, M._usage[address] or {}
    local up, down = (tot.up or 0) + (cur.up or 0), (tot.down or 0) + (cur.down or 0)
    if up == 0 and down == 0 then
      if M.state.stats_marks[id] then
        pcall(vim.api.nvim_buf_del_extmark, bufnr, M.state.stats_ns, M.state.stats_marks[id])
        M.state.stats_marks[id] = nil
      end
      return
    end
    M.state.stats_marks[id] = vim.api.nvim_buf_set_extmark(bufnr, M.state.stats_ns, row - 1, 0, {
      id = M.state.stats_marks[id],
      virt_text = { { "  ↑" .. human(up) .. " ↓" .. human(down), "Comment" } },
      virt_text_pos = "eol",
    })
  end

  ---Set the cumulative session totals (from session.tokens) for the tree ghost.
  function M.set_totals(address, up, down)
    M._totals[address] = { up = up or 0, down = down or 0 }
    render_ghost(address)
  end

  ---Repaint the right-pane eol meter (current turn) AND the left-pane tree ghost
  ---(session total + current turn). Event-driven — core/session calls this on each
  ---token event, so no polling timer is needed.
  function M.refresh_tokens(address)
    render_meter(address)
    render_ghost(address)
  end

  ---Mark a turn in flight (renders the meter). stop_spinner ends it.
  function M.start_spinner(address)
    M._spin.addrs[address] = true
    render_meter(address)
  end

  ---Stop the meter and clear the in-buffer readout for an address.
  function M.stop_spinner(address)
    M._spin.addrs[address] = nil
    local buf = buf_for(address)
    if buf then vim.api.nvim_buf_clear_namespace(buf, assist_ns, 0, -1) end
  end

  -- ── turn-marker color coding ──────────────────────────────────────────────
  -- Tint the `--- user ---` / `--- assistant ---` lines in distinct accent
  -- colors so the two sides of the conversation are easy to scan. Extmarks
  -- only — never touches the text, and rides along as the reply streams in.
  local turn_ns = vim.api.nvim_create_namespace("bandleader-turns")
  local TURN_HL = { BandLeaderUserTurn = "Function", BandLeaderAssistantTurn = "String" }

  local function setup_turn_highlights()
    for group, link in pairs(TURN_HL) do
      pcall(vim.api.nvim_set_hl, 0, group, { link = link, default = true })
    end
  end

  ---Re-highlight every turn marker line in a node buffer.
  function M.decorate_turns(address)
    local buf = buf_for(address)
    if not buf then return end
    setup_turn_highlights()
    vim.api.nvim_buf_clear_namespace(buf, turn_ns, 0, -1)
    for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
      local group = regions.is_user(line) and "BandLeaderUserTurn"
        or regions.is_assistant(line) and "BandLeaderAssistantTurn"
        or nil
      if group then
        vim.api.nvim_buf_set_extmark(buf, turn_ns, i - 1, 0, {
          end_row = i - 1,
          end_col = #line,
          hl_group = group,
          hl_eol = true,
        })
      end
    end
  end

  ---Populate the summary field in a `{{label:}}` marker if it is blank.
  ---Called by session layer when it discovers a title from opencode.
  function M.maybe_populate_summary(address, summary_text)
    if type(summary_text) ~= "string" or vim.trim(summary_text) == "" then return end
    local bufnr = M.state.bufnr
    if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then return end
    local id = M.state.ids[address]
    if not id then return end
    local buf_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    for row, line in ipairs(buf_lines) do
      local slug, raw_label, existing_summary = parse_marker(line)
      if slug == id then
        if not existing_summary or vim.trim(existing_summary) == "" then
          local indent = line:match("^%s*") or ""
          local new_line = indent .. "{{" .. raw_label .. ": " .. vim.trim(summary_text) .. "}}"
          vim.api.nvim_buf_set_lines(bufnr, row - 1, row, false, { new_line })
        end
        return
      end
    end
  end

  -- ── tree-pane help footer (virtual lines, non-destructive) ────────────────
  -- A cheatsheet of keymaps + commands rendered below the .ccw content. Set
  -- opts.show_help = false to hide it.
  local help_ns = vim.api.nvim_create_namespace("bandleader-help")

  function M.render_help(bufnr)
    bufnr = bufnr or M.state.bufnr
    if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then return end
    vim.api.nvim_buf_clear_namespace(bufnr, help_ns, 0, -1)
    if M.opts.show_help == false then return end
    local ll = localleader()
    -- One binding per line: keybinding (accent) + a short description (comment).
    local function hdr(s) return { { "  " .. s, "Title" } } end
    local function kb(key, desc)
      return { { "   ", "Comment" }, { string.format("%-6s", ll .. key), "Special" }, { desc, "Comment" } }
    end
    local lines = {
      { { "", "Comment" } },
      { { "── BandLeader ──────────────────────────────", "NonText" } },
      hdr("tree"),
      kb("blb", "build the doc → open the detail pane"),
      kb("blo", "focus the detail split for this node"),
      kb("bln", "jump to another node"),
      kb("blg", "insert a git branch name"),
      kb("blw", "create the git worktree under the cursor"),
      kb("bla", "pick the opencode agent for this node"),
      kb("bls", "pick a skill to inject into the prompt"),
      hdr("chat (right pane)"),
      kb("blc", "send this turn to the agent"),
      kb("blr", "refresh the session info header"),
      kb("blk", "compact / summarize the session"),
      kb("blh", "resync the buffer from the session"),
      kb("bli", "attach files / images to the next prompt"),
      hdr("git (worktree)"),
      kb("bld", "diff the worktree vs main (Diffview)"),
      kb("blf", "diff the working tree (uncommitted)"),
      kb("blF", "pick a changed file to open"),
      kb("blG", "open lazygit in the worktree"),
    }
    local last = math.max(0, vim.api.nvim_buf_line_count(bufnr) - 1)
    vim.api.nvim_buf_set_extmark(bufnr, help_ns, last, 0, {
      virt_lines = lines,
      virt_lines_above = false,
    })
  end

  -- ── worktree status ghost: created? + branch/base ────────────────────────
  local wt_ns = vim.api.nvim_create_namespace("bandleader-worktree")
  M._wt_status = M._wt_status or {} -- cwd -> { created, branch, base, ahead }

  ---Visit every worktree line (depth 1) in the tree, skipping the frontmatter
  ---`repos:` block, yielding (row, repo, worktree, cwd).
  local function iter_worktrees(fn)
    local bufnr = M.state.bufnr
    if not (bufnr and vim.api.nvim_buf_is_valid(bufnr) and M.state.config) then return end
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local in_frontmatter, seen_fence, repo = false, false, nil
    for row, line in ipairs(lines) do
      local trimmed = vim.trim(line)
      if trimmed == "---" then
        in_frontmatter = not seen_fence
        seen_fence = true
      elseif trimmed ~= "" and not in_frontmatter then
        local indent = #(line:match("^%s*") or "")
        if indent == 0 then
          repo = trimmed:match("^(%S+)")
        elseif indent == 2 and repo and not marker_id(line) then
          local wt = trimmed:match("^(%S+)")
          local rc = M.state.config.repos[repo]
          if rc and rc.root and wt then
            fn(row, repo, wt, vim.fs.joinpath(rc.root, wt))
          end
        end
      end
    end
  end

  ---Paint each worktree line with an eol ghost from the cached status:
  ---`✓ <base>` (on the base branch), `✓ <branch> ⇢ <base> ↑N` (feature branch),
  ---or `○ not created`. Cheap (cache read only) — safe to call from decorate_tree.
  function M.render_worktrees()
    local bufnr = M.state.bufnr
    if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then return end
    vim.api.nvim_buf_clear_namespace(bufnr, wt_ns, 0, -1)
    iter_worktrees(function(row, _, _, cwd)
      local st = M._wt_status[cwd]
      local text, hl
      if st == nil then
        text, hl = "…", "BandLeaderWtReady"
      elseif not st.created then
        text, hl = "○ not created", "BandLeaderWtMissing"
      else
        local base = st.base or "?"
        if st.branch and st.branch ~= base then
          text = "✓ " .. st.branch .. " ⇢ " .. base
          if st.ahead and st.ahead > 0 then text = text .. " ↑" .. st.ahead end
        else
          text = "✓ " .. base
        end
        hl = "BandLeaderWtReady"
      end
      vim.api.nvim_buf_set_extmark(bufnr, wt_ns, row - 1, 0, {
        virt_text = { { "   " .. text, hl } },
        virt_text_pos = "eol",
      })
    end)
  end

  ---Refresh the worktree-status cache via git (async), then re-render. The dir
  ---existing flips created on/off; for created worktrees we read the branch and
  ---how far ahead of the base branch it is. Called on sync (build/save/worktree add).
  function M.scan_worktrees()
    local base_default = (M.opts and M.opts.diff_base) or "main"
    iter_worktrees(function(_, _, _, cwd)
      if vim.fn.isdirectory(cwd) ~= 1 then
        M._wt_status[cwd] = { created = false }
        return
      end
      vim.system({ "git", "-C", cwd, "rev-parse", "--abbrev-ref", "HEAD" }, { text = true }, function(b)
        local branch = vim.trim(b.stdout or "")
        vim.system({ "git", "-C", cwd, "rev-list", "--count", base_default .. "..HEAD" }, { text = true }, function(r)
          local base, ahead = base_default, tonumber(vim.trim(r.stdout or "")) or 0
          if r.code ~= 0 then -- base branch absent here → just show the branch
            base, ahead = (branch ~= "" and branch) or base_default, 0
          end
          M._wt_status[cwd] = { created = true, branch = branch ~= "" and branch or nil, base = base, ahead = ahead }
          vim.schedule(function() M.render_worktrees() end)
        end)
      end)
    end)
    M.render_worktrees() -- paint cached state (…/not-created) now; async fills in
  end

  -- ── tree decoration: per-depth icons + colors ────────────────────────────
  local tree_ns = vim.api.nvim_create_namespace("bandleader-tree")
  local DEPTH_HL = { "BandLeaderRepo", "BandLeaderWorktree", "BandLeaderPhase", "BandLeaderNode" }

  local function setup_highlights()
    local defaults = {
      BandLeaderRepo = "Directory",
      BandLeaderWorktree = "Function",
      BandLeaderPhase = "Type",
      BandLeaderNode = "String",
      BandLeaderWtReady = "Comment",
      BandLeaderWtMissing = "WarningMsg",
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
    M.render_help(bufnr)
    M.render_worktrees()
  end

  ---Scan the doc for `{{label: ...}}` markers and stand up a chat buffer for each.
  ---Also detaches sessions for any markers removed since the last sync.
  function M.sync()
    if not (M.state.config and M.state.bufnr and vim.api.nvim_buf_is_valid(M.state.bufnr)) then
      return
    end
    -- Snapshot current known addresses before scan.
    local prev_addresses = {}
    for addr in pairs(M.state.ids) do prev_addresses[addr] = true end

    local buf_lines = vim.api.nvim_buf_get_lines(M.state.bufnr, 0, -1, false)
    local count = 0
    local seen = {}
    for row, line in ipairs(buf_lines) do
      local id = marker_id(line)
      if id then
        local address = table.concat(address_of_line(buf_lines, row), "/")
        M.state.ids[address] = id
        seen[address] = true
        ensure_buffer(id, address)
        count = count + 1
      end
    end

    -- Detach sessions for any markers that are now gone.
    for addr in pairs(prev_addresses) do
      if not seen[addr] then
        if M.detach_session then
          M.detach_session(addr)
        else
          M.state.ids[addr] = nil
        end
      end
    end

    M.decorate_tree()
    if M.scan_worktrees then M.scan_worktrees() end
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
    -- Buffers are recreated on the next build, so their per-buffer caches must
    -- reset too — otherwise the write-once header guard skips the fresh buffers
    -- and the `## title / Goal / Agent / Skill` header never re-renders.
    M._header_cache, M._usage, M._totals, M._attachments = {}, {}, {}, {}
    M._wt_status = {}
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
    local group = vim.api.nvim_create_augroup("BandLeader", { clear = true })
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
        -- Re-read the frontmatter on save so newly-added repos/nodes are picked up.
        if M.rescan then M.rescan() else M.sync() end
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
        M.flush_all()
        if M.cleanup then M.cleanup() end -- cancel SSE + kill opencode serve
      end,
    })
  end
end
