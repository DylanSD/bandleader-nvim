-- Worktree-scoped git actions: diff (Diffview), changed-files picker, lazygit,
-- and file/image attachments for the next opencode prompt. Each action resolves
-- the node under the cursor → its worktree directory, and runs git there.
-- Attached to the shared M by init.lua (after core/ui, so M.entry_of exists).
local log = require("bandleader.log")

return function(M)
  -- The node under the cursor (or bound to the current buffer) → its address/cwd.
  local function node_address(address)
    return address
      or (M.entry_of(vim.api.nvim_get_current_buf()) or {}).address
      or (M.cursor_marker and M.cursor_marker())
  end
  local function node_cwd(address)
    local a = node_address(address)
    return a and M.resolve_node(a).cwd or nil
  end

  -- ── diff (Diffview, scoped with -C) ───────────────────────────────────
  -- Diffview keys off the current repo, but each node lives in its own worktree.
  -- `:DiffviewOpen -C<dir>` runs git "as if started in <dir>", so we can point it
  -- at any node's worktree regardless of nvim's cwd.

  ---Build the :DiffviewOpen ex-command for a worktree + optional rev range.
  function M._diff_cmd(cwd, range)
    local cmd = "DiffviewOpen -C" .. vim.fn.fnameescape(cwd)
    if range and range ~= "" then cmd = cmd .. " " .. range end
    return cmd
  end

  ---Merge `git status --porcelain` (working tree) and `git diff --name-status`
  ---(vs base) into a unique, path-sorted list of { status, path }.
  function M._parse_changed(status_text, namestatus_text)
    local seen, items = {}, {}
    local function add(status, path)
      path = vim.trim(path or "")
      if path == "" or seen[path] then return end
      seen[path] = true
      items[#items + 1] = { status = vim.trim(status or "?"), path = path }
    end
    -- porcelain: "XY <path>"; renames are "R  old -> new" (take the new path).
    for _, line in ipairs(vim.split(status_text or "", "\n", { plain = true })) do
      if line ~= "" then
        local rest = line:sub(4)
        rest = rest:match("%->%s*(.+)$") or rest
        add(line:sub(1, 2), rest)
      end
    end
    -- name-status: "M\tpath" or "R100\told\tnew" (last column is the path).
    for _, line in ipairs(vim.split(namestatus_text or "", "\n", { plain = true })) do
      if line ~= "" then
        local cols = vim.split(line, "\t", { plain = true })
        add((cols[1] or "?"):sub(1, 1), cols[#cols])
      end
    end
    table.sort(items, function(a, b) return a.path < b.path end)
    return items
  end

  ---Open Diffview scoped to the node's worktree. opts.vs_main = true diffs against
  ---`<diff_base>...HEAD`; otherwise the working tree. Falls back to the changed-files
  ---picker when diffview.nvim isn't installed.
  function M.diff(opts)
    opts = opts or {}
    local cwd = node_cwd()
    if not cwd then
      return vim.notify("BandLeader: put the cursor on a node first", vim.log.levels.WARN)
    end
    if vim.fn.exists(":DiffviewOpen") ~= 2 then
      vim.notify("BandLeader: diffview.nvim not found — listing changed files instead", vim.log.levels.WARN)
      return M.pick_changed()
    end
    local range = opts.vs_main and ((M.opts.diff_base or "main") .. "...HEAD") or nil
    vim.cmd(M._diff_cmd(cwd, range))
  end

  -- A large, horizontally-laid-out picker so long paths aren't truncated; the
  -- preview pane shows the full file. Telescope if available, else vim.ui.select.
  local LAYOUT = {
    layout_strategy = "horizontal",
    layout_config = { width = 0.92, height = 0.85, preview_width = 0.55 },
  }

  ---Open files in a wide Telescope picker. items: { {status?, path, abs}, ... }.
  ---on_choose(item) handles a single selection.
  local function file_picker(title, items, format, on_choose)
    local ok, pickers = pcall(require, "telescope.pickers")
    if not ok then
      return vim.ui.select(items, { prompt = title, format_item = format },
        function(c) if c then on_choose(c) end end)
    end
    local finders = require("telescope.finders")
    local conf = require("telescope.config").values
    local actions = require("telescope.actions")
    local astate = require("telescope.actions.state")
    pickers.new(LAYOUT, {
      prompt_title = title,
      finder = finders.new_table({
        results = items,
        entry_maker = function(it)
          return { value = it, display = format(it), ordinal = it.path, path = it.abs, filename = it.abs }
        end,
      }),
      sorter = conf.generic_sorter({}),
      previewer = conf.file_previewer({}),
      attach_mappings = function(bufnr)
        actions.select_default:replace(function()
          local e = astate.get_selected_entry()
          actions.close(bufnr)
          if e then on_choose(e.value) end
        end)
        return true
      end,
    }):find()
  end

  ---Pick a changed file in the node's worktree (working tree + vs base) and open it.
  function M.pick_changed(address)
    local cwd = node_cwd(address)
    if not cwd then
      return vim.notify("BandLeader: put the cursor on a node first", vim.log.levels.WARN)
    end
    local base = (M.opts.diff_base or "main") .. "...HEAD"
    vim.system({ "git", "-C", cwd, "status", "--porcelain" }, { text = true }, function(s)
      vim.system({ "git", "-C", cwd, "diff", "--name-status", base }, { text = true }, function(d)
        local items = M._parse_changed(s.stdout, d.stdout)
        for _, it in ipairs(items) do it.abs = vim.fs.joinpath(cwd, it.path) end
        vim.schedule(function()
          if #items == 0 then
            return vim.notify("BandLeader: no changed files in " .. cwd, vim.log.levels.INFO)
          end
          file_picker("Changed files", items,
            function(it) return string.format("%-3s %s", it.status, it.path) end,
            function(it) vim.cmd("edit " .. vim.fn.fnameescape(it.abs)) end)
        end)
      end)
    end)
  end

  -- ── lazygit (rooted at the worktree) ──────────────────────────────────
  ---Launch lazygit rooted at the node's worktree, without leaving nvim. Prefers
  ---the lazygit.nvim plugin (uses its float config) if installed; otherwise opens
  ---our own floating terminal. Requires the `lazygit` binary on PATH.
  function M.lazygit(address)
    local cwd = node_cwd(address)
    if not cwd then
      return vim.notify("BandLeader: put the cursor on a node first", vim.log.levels.WARN)
    end
    if vim.fn.executable("lazygit") ~= 1 then
      return vim.notify("BandLeader: lazygit not found on PATH", vim.log.levels.ERROR)
    end
    log.append("lazygit", "open " .. cwd)
    local ok, lz = pcall(require, "lazygit")
    if ok and type(lz) == "table" and lz.lazygit then
      return lz.lazygit(cwd) -- lazygit.nvim: passes -p <cwd> to the binary
    end
    -- `-p <cwd>` pins lazygit to the worktree regardless of the terminal's
    -- inherited cwd (a `cwd` opt alone isn't always honored for term jobs).
    local cmd = { "lazygit", "-p", cwd }
    local buf = vim.api.nvim_create_buf(false, true)
    local cols, rows = vim.o.columns, vim.o.lines
    local w, h = math.floor(cols * 0.9), math.floor(rows * 0.9)
    local win = vim.api.nvim_open_win(buf, true, {
      relative = "editor", width = w, height = h,
      row = math.floor((rows - h) / 2), col = math.floor((cols - w) / 2),
      style = "minimal", border = "rounded",
      title = " lazygit · " .. vim.fn.fnamemodify(cwd, ":t") .. " ",
    })
    local function close()
      if vim.api.nvim_win_is_valid(win) then pcall(vim.api.nvim_win_close, win, true) end
      if vim.api.nvim_buf_is_valid(buf) then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
    end
    local jobopts = { cwd = cwd, on_exit = vim.schedule_wrap(close) }
    if vim.fn.has("nvim-0.11") == 1 then
      jobopts.term = true
      vim.fn.jobstart(cmd, jobopts)
    else
      vim.fn.termopen(cmd, jobopts)
    end
    vim.cmd("startinsert")
  end

  -- ── attachments (files / images sent to opencode) ─────────────────────
  -- Pick files vim-side; they queue per node and send() turns them into `file`
  -- parts, then clears the queue. Candidates aggregate the worktree's recent
  -- files + ~/Desktop and ~/Downloads (recent screenshots / downloads), newest first.
  M._attachments = M._attachments or {} -- address → { { path, url, mime, name, src }, … }

  local IMG = { png = true, jpg = true, jpeg = true, gif = true, webp = true, bmp = true, svg = true }
  function M._mime_for(path)
    local ext = (path:match("%.([%w]+)$") or ""):lower()
    if IMG[ext] then return "image/" .. (ext == "jpg" and "jpeg" or ext) end
    if ext == "pdf" then return "application/pdf" end
    return "text/plain"
  end

  ---Build an attachment record { path, url=file://abs, mime, name, src }.
  function M._attach_item(path, src)
    return {
      path = path,
      url = "file://" .. path,
      mime = M._mime_for(path),
      name = vim.fn.fnamemodify(path, ":t"),
      src = src,
    }
  end

  local function recent_in(dir, src, limit)
    dir = vim.fn.expand(dir)
    if vim.fn.isdirectory(dir) ~= 1 then return {} end
    local out = {}
    for name, t in vim.fs.dir(dir) do
      if t == "file" and name:sub(1, 1) ~= "." then
        local p = vim.fs.joinpath(dir, name)
        local st = vim.uv.fs_stat(p)
        out[#out + 1] = { path = p, mtime = (st and st.mtime.sec) or 0, src = src }
      end
    end
    table.sort(out, function(a, b) return a.mtime > b.mtime end)
    while #out > limit do table.remove(out) end
    return out
  end

  ---Worktree's recent files: working-tree changes + last ~100 committed, by mtime.
  local function worktree_recent(cwd, limit)
    local items, seen = {}, {}
    local function add(rel)
      rel = vim.trim(rel or "")
      if rel == "" or seen[rel] then return end
      seen[rel] = true
      local p = vim.fs.joinpath(cwd, rel)
      if vim.fn.filereadable(p) == 1 then
        local st = vim.uv.fs_stat(p)
        items[#items + 1] = { path = p, mtime = (st and st.mtime.sec) or 0, src = "worktree" }
      end
    end
    for _, l in ipairs(vim.fn.systemlist({ "git", "-C", cwd, "status", "--porcelain" })) do
      add((l:sub(4)):match("%->%s*(.+)$") or l:sub(4))
    end
    for _, l in ipairs(vim.fn.systemlist({ "git", "-C", cwd, "log", "-n", "100", "--name-only", "--pretty=format:" })) do
      add(l)
    end
    table.sort(items, function(a, b) return a.mtime > b.mtime end)
    while #items > limit do table.remove(items) end
    return items
  end

  local function attach_candidates(cwd)
    local all = {}
    vim.list_extend(all, worktree_recent(cwd, 100))
    vim.list_extend(all, recent_in("~/Desktop", "Desktop", 20))
    vim.list_extend(all, recent_in("~/Downloads", "Downloads", 30))
    table.sort(all, function(a, b) return a.mtime > b.mtime end)
    return all
  end

  ---Pick files to attach to the node's next prompt (Tab multi-selects in Telescope).
  function M.pick_attach(address)
    address = node_address(address)
    if not address then
      return vim.notify("BandLeader: put the cursor on a node first", vim.log.levels.WARN)
    end
    local cwd = M.resolve_node(address).cwd or vim.fn.getcwd()
    local items = attach_candidates(cwd)
    if #items == 0 then
      return vim.notify("BandLeader: no candidate files found", vim.log.levels.INFO)
    end
    local function label(it)
      return string.format("%-10s %s", "[" .. it.src .. "]", vim.fn.fnamemodify(it.path, ":~:."))
    end
    local function queue(chosen)
      if not chosen or #chosen == 0 then return end
      M._attachments[address] = M._attachments[address] or {}
      for _, it in ipairs(chosen) do
        table.insert(M._attachments[address], M._attach_item(it.path, it.src))
      end
      if M.decorate_attachments then M.decorate_attachments(address) end
      vim.notify("BandLeader: attached " .. #chosen .. " file(s) — sent with your next prompt",
        vim.log.levels.INFO)
    end
    local ok, pickers = pcall(require, "telescope.pickers")
    if not ok then
      return vim.ui.select(items, { prompt = "Attach file", format_item = label },
        function(c) queue(c and { c } or nil) end)
    end
    local finders = require("telescope.finders")
    local conf = require("telescope.config").values
    local actions = require("telescope.actions")
    local astate = require("telescope.actions.state")
    pickers.new(LAYOUT, {
      prompt_title = "Attach to opencode (Tab to multi-select)",
      finder = finders.new_table({
        results = items,
        entry_maker = function(it)
          return { value = it, display = label(it), ordinal = it.path, path = it.path, filename = it.path }
        end,
      }),
      sorter = conf.generic_sorter({}),
      previewer = conf.file_previewer({}),
      attach_mappings = function(bufnr)
        actions.select_default:replace(function()
          local picker = astate.get_current_picker(bufnr)
          local multi = picker:get_multi_selection()
          local chosen = {}
          if #multi > 0 then
            for _, e in ipairs(multi) do chosen[#chosen + 1] = e.value end
          else
            local e = astate.get_selected_entry()
            if e then chosen[1] = e.value end
          end
          actions.close(bufnr)
          queue(chosen)
        end)
        return true
      end,
    }):find()
  end

  ---Clear the node's queued attachments.
  function M.clear_attachments(address)
    address = node_address(address)
    if not address then return end
    M._attachments[address] = nil
    if M.decorate_attachments then M.decorate_attachments(address) end
    vim.notify("BandLeader: attachments cleared", vim.log.levels.INFO)
  end
end
