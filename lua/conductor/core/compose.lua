-- Conductor compose layer: turns the right pane into a prompt composer.
--   * `{{skill:name}}` tokens run async in the background with 📥/✅/⚠️ glyphs.
--   * inline expand/collapse of a token's output.
--   * save = send (gated on all tokens complete); reply appends below `---`.
--   * Telescope/vim.ui.select picker to insert tokens.
-- Attached to the shared M by init (after ui + request, so M.api / M.request exist).
local store = require("conductor.store")
local tools = require("conductor.tools")
local shell = require("conductor.shell")
local regions = require("conductor.regions")
local paths = require("conductor.paths")

return function(M)
	local TOKEN_NS = vim.api.nvim_create_namespace("conductor-tokens")
	local GLYPH = { pending = "📥", done = "✅", error = "⚠️" }
	-- A token is `{{KIND:ARG}}`; the capture is the full `KIND:ARG` ref. KIND is
	-- `skill` (a skill/tool/provider), `file` (inline a file), or `node` (inline
	-- another node's chat). The ref is the key for caching, glyphs, and expansion.
	local TOKEN_PAT = "{{(%w+:[^}]*)}}"
	local timers = {} -- bufnr -> debounce timer

	local function entry_of(bufnr)
		for _, entry in pairs(M.state.buffers) do
			if entry.buf == bufnr then
				return entry
			end
		end
	end

	local function set_glyph(bufnr, row, name, status, prev_id)
		return vim.api.nvim_buf_set_extmark(bufnr, TOKEN_NS, row - 1, 0, {
			id = prev_id,
			virt_text = { { "  " .. (GLYPH[status] or "?") .. " " .. name, "Comment" } },
			virt_text_pos = "eol",
		})
	end

	-- name -> async runner `function(cb)`; tool | provider | skill-file. nil if unknown.
	---Split a skill file's optional `--- … ---` frontmatter from its body. Returns
	---(body_lines, description?) where description is the frontmatter `description:`.
	local function split_skill(path)
		local lines = store.read(path)
		local body_start, desc = 1, nil
		if lines[1] and vim.trim(lines[1]) == "---" then
			for i = 2, #lines do
				if vim.trim(lines[i]) == "---" then
					body_start = i + 1
					break
				end
				local value = lines[i]:match("^%s*description:%s*(.+)$")
				if value then
					desc = vim.trim(value)
				end
			end
		end
		local body = {}
		for i = body_start, #lines do
			body[#body + 1] = lines[i]
		end
		return body, desc
	end

	local function resolve_capability(name, cwd)
		local script = tools.resolve(name, M.state.config)
		if script then
			return function(cb)
				shell.run_async({ script }, { stdin = "", cwd = cwd }, cb)
			end
		end
		local provider = (M.state.config.providers or {})[name]
		if provider and provider.gather then
			return function(cb)
				shell.run_async({ "bash", "-c", provider.gather }, { cwd = cwd }, cb)
			end
		end
		local skill = M.resolve_skill and M.resolve_skill(name, M.state.config)
		if skill then
			return function(cb)
				cb(table.concat((split_skill(skill)), "\n")) -- inject body, not frontmatter
			end
		end
		return nil
	end

	---Resolve a `file`/`node` token synchronously (cheap reads — kept always-fresh,
	---unlike cached capabilities). `file` inlines a file (relative to the worktree);
	---`node` inlines another node's chat by address (e.g. ypf/wt/plan/window2).
	local function resolve_static(kind, arg, cwd)
		if kind == "file" then
			local path = paths.resolve(arg, cwd or M.state.config.dir)
			if vim.fn.filereadable(path) == 0 then
				return "[file not found: " .. arg .. "]"
			end
			return table.concat(store.read(path), "\n")
		elseif kind == "node" then
			local lines = store.read(store.path(M.state.config.name, arg))
			return #lines > 0 and table.concat(lines, "\n") or ("[node empty or not found: " .. arg .. "]")
		end
		return "[unknown token kind: " .. tostring(kind) .. "]"
	end

	---Scan a node buffer for `{{kind:arg}}` tokens, set status glyphs, and resolve
	---them: `skill` capabilities run async + cache per (worktree, ref); `file`/`node`
	---resolve synchronously (always fresh).
	function M.scan_tokens(bufnr)
		local entry = entry_of(bufnr)
		if not (entry and M.state.config and vim.api.nvim_buf_is_valid(bufnr)) then
			return
		end
		entry.tokens = entry.tokens or {}
		local node = M.resolve_node(entry.address)
		local cwd = node.cwd
		local worktree = (node.repo or "?") .. "/" .. (node.worktree or "?")
		local seen = {}

		for row, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
			for ref in line:gmatch(TOKEN_PAT) do
				seen[ref] = true
				local kind, arg = ref:match("^(%w+):(.*)$")
				local tok = entry.tokens[ref]
				if kind == "file" or kind == "node" then
					-- Cheap, always-fresh: resolve synchronously each scan (no cache/async).
					entry.tokens[ref] = {
						status = "done",
						output = resolve_static(kind, arg, cwd),
						mark_id = set_glyph(bufnr, row, ref, "done", tok and tok.mark_id),
					}
				elseif M.state.skill_cache[worktree .. ":" .. ref] ~= nil then
					entry.tokens[ref] = {
						status = "done",
						output = M.state.skill_cache[worktree .. ":" .. ref],
						mark_id = set_glyph(bufnr, row, ref, "done", tok and tok.mark_id),
					}
				elseif tok and tok.status == "pending" then
					entry.tokens[ref] =
						{ status = "pending", mark_id = set_glyph(bufnr, row, ref, "pending", tok.mark_id) }
				else
					local key = worktree .. ":" .. ref
					local mark = set_glyph(bufnr, row, ref, "pending")
					entry.tokens[ref] = { status = "pending", mark_id = mark }
					local run = resolve_capability(arg, cwd) -- skill kind: arg is the capability name
					if not run then
						entry.tokens[ref] = {
							status = "error",
							output = "[unknown capability: " .. arg .. "]",
							mark_id = set_glyph(bufnr, row, ref, "error", mark),
						}
					else
						run(function(output)
							if not vim.api.nvim_buf_is_valid(bufnr) then
								return
							end
							local e = entry_of(bufnr)
							if not (e and e.tokens and e.tokens[ref]) then
								return -- token was removed while running
							end
							M.state.skill_cache[key] = output
							M.scan_tokens(bufnr) -- reposition glyph (cache hit → ✅)
						end)
					end
				end
			end
		end

		for ref, tok in pairs(entry.tokens) do
			if not seen[ref] then
				if tok.mark_id then
					pcall(vim.api.nvim_buf_del_extmark, bufnr, TOKEN_NS, tok.mark_id)
				end
				entry.tokens[ref] = nil
			end
		end
		if M.render_context then
			M.render_context(bufnr) -- keep the context paint live (and green-by-default on open)
		end
	end

	-- ── inline expand / collapse ────────────────────────────────────────────
	local function expand_open(name)
		return "<!-- conductor:expand " .. name .. " -->"
	end
	local function expand_close(name)
		return "<!-- /conductor:expand " .. name .. " -->"
	end

	-- ── per-fold open/closed memory (persisted across restarts) ──────────────
	-- Keyed by node address → token name → "open" | "closed". Captured when a node
	-- buffer is left or saved; re-applied when it's shown (folds are window-local
	-- and lost on buffer switch, so each expand block is re-folded on open).
	local function load_folds()
		if M.state.fold_state then
			return M.state.fold_state
		end
		local raw = table.concat(store.read(store.meta_path(M.state.config.name, "folds.json")), "\n")
		local ok, data = pcall(vim.json.decode, raw)
		M.state.fold_state = (ok and type(data) == "table") and data or {}
		return M.state.fold_state
	end

	local function save_folds()
		store.write(store.meta_path(M.state.config.name, "folds.json"), { vim.json.encode(M.state.fold_state or {}) })
	end

	---Foldtext for the manual expand-block folds: a collapsed indicator showing
	---the token name + how many lines are hidden. Set via `v:lua` where folds live.
	function M.foldtext()
		local first = vim.fn.getline(vim.v.foldstart)
		local name = first:match("conductor:expand (%S+)") or "collapsed"
		local count = vim.v.foldend - vim.v.foldstart + 1
		return "  ▸ " .. name .. "  (" .. count .. " lines collapsed)"
	end
	local FOLDTEXT = "v:lua.require'conductor'.foldtext()"

	-- ── per-turn timestamps (ghost text, persisted across restarts) ──────────
	-- Keyed by node address → array of epoch seconds, in turn order (each
	-- `--- user ---` / `--- assistant ---` marker top-to-bottom gets the next one).
	local TIME_NS = vim.api.nvim_create_namespace("conductor-times")

	local function load_times()
		if M.state.turn_times then
			return M.state.turn_times
		end
		local raw = table.concat(store.read(store.meta_path(M.state.config.name, "times.json")), "\n")
		local ok, data = pcall(vim.json.decode, raw)
		M.state.turn_times = (ok and type(data) == "table") and data or {}
		return M.state.turn_times
	end

	local function save_times()
		store.write(store.meta_path(M.state.config.name, "times.json"), { vim.json.encode(M.state.turn_times or {}) })
	end

	local function fmt_time(epoch)
		local now, when = os.date("*t"), os.date("*t", epoch)
		if now.year == when.year and now.yday == when.yday then
			return os.date("%H:%M", epoch)
		end
		return os.date("%b %d %H:%M", epoch)
	end

	---Append a timestamp for the turn just added (the next marker in order).
	function M.stamp_turn(address)
		if not (M.state.config and address) then
			return
		end
		local times = load_times()
		times[address] = times[address] or {}
		times[address][#times[address] + 1] = os.time()
		save_times()
	end

	---Render `· HH:MM` ghost text on each turn marker of a node's buffer.
	function M.render_times(address)
		local id = M.state.config and M.state.ids[address]
		local entry = id and M.state.buffers[id]
		if not (entry and vim.api.nvim_buf_is_valid(entry.buf)) then
			return
		end
		vim.api.nvim_buf_clear_namespace(entry.buf, TIME_NS, 0, -1)
		local times = load_times()[address] or {}
		local idx = 0
		for row, line in ipairs(vim.api.nvim_buf_get_lines(entry.buf, 0, -1, false)) do
			if regions.is_turn(line) then
				idx = idx + 1
				if times[idx] then
					vim.api.nvim_buf_set_extmark(entry.buf, TIME_NS, row - 1, 0, {
						virt_text = { { "  · " .. fmt_time(times[idx]), "Comment" } },
						virt_text_pos = "eol",
					})
				end
			end
		end
	end

	---Record each expand block's open/closed state for this node.
	function M.capture_folds(bufnr)
		local entry = entry_of(bufnr)
		local win = entry and vim.fn.bufwinid(bufnr)
		if not (entry and M.state.config and win and win ~= -1) then
			return
		end
		local buf_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
		local states = {}
		vim.api.nvim_win_call(win, function()
			for i, line in ipairs(buf_lines) do
				local name = line:match("^<!%-%- conductor:expand (%S+) %-%->$")
				if name then
					states[name] = (vim.fn.foldclosed(i) ~= -1) and "closed" or "open"
				end
			end
		end)
		local folds = load_folds()
		folds[entry.address] = next(states) and states or nil
		save_folds()
	end

	---Re-fold each expand block in this node to its remembered state (default open).
	function M.restore_folds(bufnr)
		local entry = entry_of(bufnr)
		local win = entry and vim.fn.bufwinid(bufnr)
		if not (entry and M.state.config and win and win ~= -1) then
			return
		end
		local saved = load_folds()[entry.address] or {}
		local buf_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
		vim.api.nvim_win_call(win, function()
			vim.wo.foldmethod = "manual"
			vim.wo.foldtext = FOLDTEXT
			pcall(vim.cmd, "normal! zE") -- clear any stale folds before rebuilding
			local i = 1
			while i <= #buf_lines do
				local name = buf_lines[i]:match("^<!%-%- conductor:expand (%S+) %-%->$")
				local close
				if name then
					for j = i + 1, #buf_lines do
						if buf_lines[j] == expand_close(name) then
							close = j
							break
						end
					end
				end
				if name and close then
					pcall(function()
						vim.cmd(i .. "," .. close .. "fold") -- `:fold` creates it closed
						if saved[name] ~= "closed" then
							vim.fn.cursor(i, 1)
							vim.cmd("normal! zo")
						end
					end)
					i = close + 1
				else
					i = i + 1
				end
			end
		end)
	end

	---Expand the `{{skill:name}}` under the cursor: inject its cached output as a
	---foldable, editable block right below the token.
	function M.expand_token()
		local bufnr = vim.api.nvim_get_current_buf()
		local entry = entry_of(bufnr)
		if not entry then
			return
		end
		local row = vim.api.nvim_win_get_cursor(0)[1]
		local line = vim.api.nvim_buf_get_lines(bufnr, row - 1, row, false)[1] or ""
		local name = line:match(TOKEN_PAT)
		if not name then
			return vim.notify("Conductor: cursor is not on a {{skill:…}} token", vim.log.levels.WARN)
		end
		local tok = entry.tokens and entry.tokens[name]
		if not (tok and tok.status == "done") then
			return vim.notify("Conductor: '" .. name .. "' has no result yet", vim.log.levels.WARN)
		end
		local next_line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1]
		if next_line == expand_open(name) then
			return vim.notify("Conductor: already expanded", vim.log.levels.INFO)
		end
		local block = { expand_open(name) }
		vim.list_extend(block, vim.split(tok.output, "\n", { plain = true }))
		block[#block + 1] = expand_close(name)
		vim.api.nvim_buf_set_lines(bufnr, row, row, false, block)
		pcall(function()
			vim.wo.foldmethod = "manual"
			vim.wo.foldtext = FOLDTEXT
			vim.cmd((row + 1) .. "," .. (row + #block) .. "fold")
			vim.cmd("normal! zo")
		end)
	end

	---Collapse the expand-block the cursor is in, saving any edits back to the cache.
	function M.collapse_token()
		local bufnr = vim.api.nvim_get_current_buf()
		local entry = entry_of(bufnr)
		if not entry then
			return
		end
		local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
		local cur = vim.api.nvim_win_get_cursor(0)[1]
		local open_row, name
		for i = cur, 1, -1 do
			local n = lines[i]:match("^<!%-%- conductor:expand (%S+) %-%->$")
			if n then
				open_row, name = i, n
				break
			end
			if lines[i]:match("^<!%-%- /conductor:expand") then
				break
			end
		end
		if not open_row then
			return vim.notify("Conductor: not inside an expanded block", vim.log.levels.WARN)
		end
		local close_row
		for i = open_row + 1, #lines do
			if lines[i] == expand_close(name) then
				close_row = i
				break
			end
		end
		if not close_row then
			return
		end
		local body = {}
		for i = open_row + 1, close_row - 1 do
			body[#body + 1] = lines[i]
		end
		if entry.tokens and entry.tokens[name] then
			entry.tokens[name].output = table.concat(body, "\n") -- keep edits
		end
		vim.api.nvim_buf_set_lines(bufnr, open_row - 1, close_row, false, {})
	end

	-- ── context: everything is sent EXCEPT excluded regions ──────────────────
	-- The whole buffer is the context; you carve out exclude regions. Excludes are
	-- per-line extmarks (they ride edits/streaming; folded lines are covered since
	-- we mark by line range). A separate render namespace paints every line.
	local CTX_EXCLUDE_NS = vim.api.nvim_create_namespace("conductor-ctx-exclude") -- storage (invisible)
	local CTX_RENDER_NS = vim.api.nvim_create_namespace("conductor-ctx-render") -- the visible paint

	local function ctx_highlights()
		-- Explicit colors (don't rely on Diagnostic* groups existing); overridable.
		pcall(vim.api.nvim_set_hl, 0, "ConductorInclude", { fg = "#73c991", default = true })
		pcall(vim.api.nvim_set_hl, 0, "ConductorExclude", { fg = "#e06c75", default = true })
		pcall(vim.api.nvim_set_hl, 0, "ConductorExcludedLine", { link = "Comment", default = true })
		pcall(vim.api.nvim_set_hl, 0, "ConductorUserTurn", { fg = "#61afef", bold = true, default = true })
		pcall(vim.api.nvim_set_hl, 0, "ConductorAssistantTurn", { fg = "#c678dd", bold = true, default = true })
	end

	local function excluded_rows(bufnr)
		local rows = {}
		for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, CTX_EXCLUDE_NS, 0, -1, {})) do
			rows[mark[2] + 1] = true -- 0-based row → 1-based line
		end
		return rows
	end

	local function show_signcolumn(bufnr)
		local win = vim.fn.bufwinid(bufnr)
		if win ~= -1 then
			pcall(function()
				vim.wo[win].signcolumn = "yes"
			end)
		end
	end

	---Paint every line: green ▎ = sent (the default for all lines), red ▎ + dim =
	---excluded.
	function M.render_context(bufnr)
		if not entry_of(bufnr) then
			return
		end
		ctx_highlights()
		vim.api.nvim_buf_clear_namespace(bufnr, CTX_RENDER_NS, 0, -1)
		local exc = excluded_rows(bufnr)
		local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
		for row, line in ipairs(lines) do
			local opts = exc[row]
					and {
						sign_text = "▎",
						sign_hl_group = "ConductorExclude",
						number_hl_group = "ConductorExclude",
						line_hl_group = "ConductorExcludedLine",
					}
				or { sign_text = "▎", sign_hl_group = "ConductorInclude", number_hl_group = "ConductorInclude" }
			-- color the turn markers so the back-and-forth is easy to scan
			local turn_hl = regions.is_user(line) and "ConductorUserTurn"
				or (regions.is_assistant(line) and "ConductorAssistantTurn" or nil)
			if turn_hl then
				opts.hl_group = turn_hl
				opts.end_row = row - 1
				opts.end_col = #line
			end
			vim.api.nvim_buf_set_extmark(bufnr, CTX_RENDER_NS, row - 1, 0, opts)
		end
		show_signcolumn(bufnr)
	end

	---Persisted excludes: address → { rows }.
	local function load_context()
		if M.state.context_marks then
			return M.state.context_marks
		end
		local raw = table.concat(store.read(store.meta_path(M.state.config.name, "context.json")), "\n")
		local ok, data = pcall(vim.json.decode, raw)
		M.state.context_marks = (ok and type(data) == "table") and data or {}
		return M.state.context_marks
	end

	local function save_context()
		store.write(
			store.meta_path(M.state.config.name, "context.json"),
			{ vim.json.encode(M.state.context_marks or {}) }
		)
	end

	---Snapshot the node's excluded rows to the store.
	function M.capture_context(bufnr)
		local entry = entry_of(bufnr)
		if not (entry and M.state.config) then
			return
		end
		local rows = {}
		for row in pairs(excluded_rows(bufnr)) do
			rows[#rows + 1] = row
		end
		table.sort(rows)
		local marks = load_context()
		marks[entry.address] = #rows > 0 and rows or nil
		save_context()
	end

	---Re-apply a node's saved excludes (called when shown).
	function M.restore_context(bufnr)
		local entry = entry_of(bufnr)
		if not (entry and M.state.config) then
			return
		end
		vim.api.nvim_buf_clear_namespace(bufnr, CTX_EXCLUDE_NS, 0, -1)
		local total = vim.api.nvim_buf_line_count(bufnr)
		for _, row in ipairs(load_context()[entry.address] or {}) do
			if row <= total then
				vim.api.nvim_buf_set_extmark(bufnr, CTX_EXCLUDE_NS, row - 1, 0, {})
			end
		end
		M.render_context(bufnr) -- paint (all green if nothing excluded)
	end

	---Exclude the visual selection (or current line) from the context.
	function M.exclude_context()
		local bufnr = vim.api.nvim_get_current_buf()
		if not entry_of(bufnr) then
			return
		end
		local first, last = vim.fn.line("v"), vim.fn.line(".")
		if first > last then
			first, last = last, first
		end
		local total = vim.api.nvim_buf_line_count(bufnr)
		for row = first, math.min(last, total) do
			vim.api.nvim_buf_set_extmark(bufnr, CTX_EXCLUDE_NS, row - 1, 0, {})
		end
		vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", false)
		M.capture_context(bufnr)
		M.render_context(bufnr)
		if M.refresh_winbar then
			M.refresh_winbar(bufnr)
		end
	end

	---Clear excludes in the visual selection, or all of them from normal mode.
	function M.clear_context()
		local bufnr = vim.api.nvim_get_current_buf()
		if not entry_of(bufnr) then
			return
		end
		if vim.fn.mode():match("[vV\22]") then
			local first, last = vim.fn.line("v"), vim.fn.line(".")
			if first > last then
				first, last = last, first
			end
			for _, m in
				ipairs(vim.api.nvim_buf_get_extmarks(bufnr, CTX_EXCLUDE_NS, { first - 1, 0 }, { last - 1, -1 }, {}))
			do
				pcall(vim.api.nvim_buf_del_extmark, bufnr, CTX_EXCLUDE_NS, m[1])
			end
			vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", false)
		else
			vim.api.nvim_buf_clear_namespace(bufnr, CTX_EXCLUDE_NS, 0, -1)
		end
		M.capture_context(bufnr)
		M.render_context(bufnr)
		if M.refresh_winbar then
			M.refresh_winbar(bufnr)
		end
	end

	---A short context summary for the winbar.
	function M.context_summary(bufnr)
		local exc = vim.tbl_count(excluded_rows(bufnr))
		if exc == 0 then
			return "ctx: full buffer"
		end
		return "ctx: full − ✗" .. exc
	end

	-- ── send window, expansion, gate ─────────────────────────────────────────
	---The prompt context: the whole buffer minus excluded regions. Folds are
	---covered naturally since marks are by line range.
	function M.send_window(bufnr)
		local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
		local exc = excluded_rows(bufnr)
		local window = {}
		for i, line in ipairs(lines) do
			if not exc[i] then
				window[#window + 1] = line
			end
		end
		return window
	end

	---Expand a window's `{{skill:name}}` tokens into the final prompt text:
	---an inline expand-region body wins, else the cached output. Delimiter +
	---body lines of the regions are dropped (their content rides the token).
	function M.expand_for_send(window, entry)
		local bodies, drop = {}, {}
		local i = 1
		while i <= #window do
			local name = window[i]:match("^<!%-%- conductor:expand (%S+) %-%->$")
			if name then
				local body, j = {}, i + 1
				while j <= #window and window[j] ~= expand_close(name) do
					body[#body + 1] = window[j]
					j = j + 1
				end
				bodies[name] = table.concat(body, "\n")
				for k = i, math.min(j, #window) do
					drop[k] = true
				end
				i = j + 1
			else
				i = i + 1
			end
		end
		local out = {}
		for idx, line in ipairs(window) do
			if not drop[idx] then
				out[#out + 1] = line:gsub(TOKEN_PAT, function(name)
					local tok = entry.tokens and entry.tokens[name]
					return bodies[name] or (tok and tok.output) or ("{{skill:" .. name .. "}}")
				end)
			end
		end
		return table.concat(out, "\n")
	end

	---Save→send gate. Sends only when the trailing `-- user --` turn has text (so
	---plain saves don't send) and every token in the window is complete. After the
	---reply, a fresh `-- user --` turn is appended for the next message.
	function M.maybe_send(bufnr)
		local entry = entry_of(bufnr)
		if not entry then
			return
		end
		local window = M.send_window(bufnr)

		local last_user
		for i, line in ipairs(window) do
			if regions.is_user(line) then
				last_user = i
			end
		end
		if not last_user then
			return -- no user turn in the window → nothing to send
		end
		local has_text = false
		for i = last_user + 1, #window do
			if vim.trim(window[i]) ~= "" then
				has_text = true
				break
			end
		end
		if not has_text then
			return -- empty user turn → a plain save, don't send
		end

		local inline = {}
		for _, line in ipairs(window) do
			local n = line:match("^<!%-%- conductor:expand (%S+) %-%->$")
			if n then
				inline[n] = true
			end
		end
		-- Wait on genuinely PENDING tokens (result still coming); ERRORED tokens ride
		-- along as-is — their error text becomes part of the prompt — so a bad skill
		-- can't wedge sending forever. Inline-expanded tokens are already resolved.
		local pending, errored, listed = {}, {}, {}
		for _, line in ipairs(window) do
			for name in line:gmatch(TOKEN_PAT) do
				if not inline[name] and not listed[name] then
					listed[name] = true
					local status = entry.tokens and entry.tokens[name] and entry.tokens[name].status
					if status == "error" then
						errored[#errored + 1] = name
					elseif status ~= "done" then
						pending[#pending + 1] = name
					end
				end
			end
		end
		if #pending > 0 then
			return vim.notify(
				"Conductor: waiting on " .. table.concat(pending, ", ") .. " — save again when ✅",
				vim.log.levels.WARN
			)
		end
		if #errored > 0 then
			vim.notify(
				"Conductor: " .. table.concat(errored, ", ") .. " errored — sending with the error text inline",
				vim.log.levels.WARN
			)
		end

		M.stamp_turn(entry.address) -- timestamp the user turn being sent
		M.request(entry.address, {
			prompt = M.expand_for_send(window, entry),
			on_sent = function()
				if not vim.api.nvim_buf_is_valid(bufnr) then
					return
				end
				M.stamp_turn(entry.address) -- timestamp the assistant reply just completed
				-- Append the next turn's typing spot as a buffer edit, then re-sync the
				-- chat store and clear `modified` (so streaming refresh works). The context
				-- marker (if any) stays where you put it — no auto-advance.
				vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { regions.USER_MARK, "" })
				local r = regions.split(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
				store.write(store.path(M.state.config.name, entry.address), r.chat)
				vim.bo[bufnr].modified = false
				M.render_times(entry.address)
				M.render_context(bufnr) -- paint the freshly appended user turn too
			end,
		})
	end

	---Jump to (and enter insert at) the last `--- user ---` turn.
	function M.goto_user()
		local bufnr = vim.api.nvim_get_current_buf()
		local win = vim.fn.bufwinid(bufnr)
		if win == -1 then
			return
		end
		local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
		local row
		for i, line in ipairs(lines) do
			if regions.is_user(line) then
				row = i
			end
		end
		if not row then
			return vim.notify("Conductor: no user turn yet", vim.log.levels.WARN)
		end
		vim.api.nvim_win_set_cursor(win, { math.min(row + 1, #lines), 0 })
		vim.cmd("startinsert!")
	end

	---Called by ui on `:w` of a node buffer (after flush): scan, then maybe send.
	function M.on_node_saved(bufnr)
		pcall(M.capture_folds, bufnr) -- fold memory must never block a send
		pcall(M.capture_context, bufnr) -- snapshot include/exclude marks
		M.scan_tokens(bufnr)
		M.maybe_send(bufnr)
	end

	---Called by ui when a node buffer is shown in the detail window.
	function M.node_shown(bufnr)
		pcall(M.restore_folds, bufnr)
		pcall(M.restore_context, bufnr)
		local entry = entry_of(bufnr)
		if entry then
			pcall(M.render_times, entry.address)
		end
	end

	-- ── capability picker ────────────────────────────────────────────────────
	---A skill's one-line description: the frontmatter `description:` if present,
	---else its first non-blank body line (heading markers stripped).
	local function describe_skill(path)
		local body, desc = split_skill(path)
		if desc then
			return desc
		end
		for _, line in ipairs(body) do
			local t = vim.trim(line)
			if t ~= "" then
				return (t:gsub("^#+%s*", ""))
			end
		end
	end

	---Insert a `{{skill:<name>}}` token at the cursor, chosen from skills + tools +
	---providers. Each candidate carries a one-line description so Telescope shows it
	---and filters on it. Uses vim.ui.select (telescope-backed if telescope-ui-select).
	function M.pick_capability()
		local config = M.state.config
		if not config then
			return
		end
		local items, seen = {}, {}
		local function add(name, kind, desc)
			if name and not seen[name] then
				seen[name] = true
				items[#items + 1] = { name = name, kind = kind, desc = desc }
			end
		end
		local skill_dirs = { vim.fs.joinpath(config.dir, "skills") }
		for _, sd in ipairs(config.global.skills or {}) do
			skill_dirs[#skill_dirs + 1] = vim.fn.expand(sd)
		end
		for _, dir in ipairs(skill_dirs) do
			for _, f in ipairs(vim.fn.globpath(dir, "*.md", false, true)) do
				add(vim.fn.fnamemodify(f, ":t:r"), "skill", describe_skill(f))
			end
		end
		for _, name in ipairs(tools.list(config)) do
			local script = tools.resolve(name, config)
			add(name, "tool", script and tools.describe(script))
		end
		for name, provider in pairs(config.providers or {}) do
			add(name, "provider", provider.description or provider.summarize)
		end
		table.sort(items, function(a, b)
			return a.name < b.name
		end)

		vim.ui.select(items, {
			prompt = "Insert skill token",
			format_item = function(item)
				local label = string.format("%-22s [%s]", item.name, item.kind)
				if item.desc and item.desc ~= "" then
					label = label .. "  — " .. item.desc:sub(1, 80)
				end
				return label
			end,
		}, function(choice)
			if not choice then
				return
			end
			local bufnr = vim.api.nvim_get_current_buf()
			vim.api.nvim_put({ "{{skill:" .. choice.name .. "}}" }, "c", true, true)
			vim.schedule(function()
				M.scan_tokens(bufnr)
			end)
		end)
	end

	---Insert a structural marker on its own line below the cursor.
	function M.pick_marker()
		local markers = {
			{ text = regions.USER_MARK, desc = "your turn — type your message below it" },
			{ text = "--- assistant ---", desc = "assistant reply marker" },
			{ text = regions.DIVIDER, desc = "divider — template above, chat below" },
		}
		vim.ui.select(markers, {
			prompt = "Insert marker",
			format_item = function(m)
				return string.format("%-18s — %s", m.text, m.desc)
			end,
		}, function(choice)
			if choice then
				vim.api.nvim_put({ choice.text }, "l", true, true)
			end
		end)
	end

	---Insert a `${var}` context variable, previewing its value for the current node.
	function M.pick_variable()
		local entry = entry_of(vim.api.nvim_get_current_buf())
		local n = entry and M.resolve_node(entry.address)
		local function value(key)
			if not n then
				return ""
			end
			local map = {
				repo = n.repo,
				worktree = n.worktree,
				phase = n.phase,
				node = n.node,
				cwd = n.cwd,
				address = n.address,
				tools = n.agent_config and table.concat(n.agent_config.tools or {}, ", "),
				skills = n.agent_config and table.concat(n.agent_config.skills or {}, ", "),
			}
			return type(map[key]) == "string" and map[key] or ""
		end
		local vars = { "repo", "worktree", "phase", "node", "cwd", "tools", "skills", "address" }
		local items = {}
		for _, key in ipairs(vars) do
			items[#items + 1] = { key = key, value = value(key) }
		end
		vim.ui.select(items, {
			prompt = "Insert variable",
			format_item = function(item)
				local v = item.value ~= "" and ("  = " .. item.value:sub(1, 60)) or ""
				return string.format("${%s}%s", item.key, v)
			end,
		}, function(choice)
			if choice then
				vim.api.nvim_put({ "${" .. choice.key .. "}" }, "c", true, true)
			end
		end)
	end

	---Fuzzy-jump to any `[split <id>]` node: moves the tree cursor there and shows it.
	function M.pick_node()
		if not (M.state.config and M.state.bufnr) then
			return
		end
		local items = {}
		for id, entry in pairs(M.state.buffers) do
			items[#items + 1] = { id = id, address = entry.address }
		end
		table.sort(items, function(a, b)
			return a.address < b.address
		end)
		vim.ui.select(items, {
			prompt = "Jump to node",
			format_item = function(item)
				return item.address:gsub("/", " / ") .. "   [" .. item.id .. "]"
			end,
		}, function(choice)
			if not choice then
				return
			end
			local tree_win = vim.fn.bufwinid(M.state.bufnr)
			for row, line in ipairs(vim.api.nvim_buf_get_lines(M.state.bufnr, 0, -1, false)) do
				if line:match("%[split%s+" .. vim.pesc(choice.id) .. "%]") then
					if tree_win ~= -1 then
						vim.api.nvim_set_current_win(tree_win)
						vim.api.nvim_win_set_cursor(tree_win, { row, 0 })
					end
					break
				end
			end
			M.show_at_cursor()
		end)
	end

	---Run a named action (M.opts.actions) on the focused node, chosen from a list.
	function M.pick_action()
		local items = {}
		for name, action in pairs(M.opts.actions or {}) do
			items[#items + 1] = { name = name, desc = action.instruction }
		end
		if #items == 0 then
			return vim.notify("Conductor: no actions configured", vim.log.levels.WARN)
		end
		table.sort(items, function(a, b)
			return a.name < b.name
		end)
		vim.ui.select(items, {
			prompt = "Run action",
			format_item = function(item)
				local desc = item.desc and ("  — " .. item.desc:sub(1, 70)) or ""
				return item.name .. desc
			end,
		}, function(choice)
			if choice then
				M.run_action(choice.name)
			end
		end)
	end

	---The worktree cwd for the current context: the focused node buffer, else the
	---marker under the tree cursor.
	local function current_cwd()
		local entry = entry_of(vim.api.nvim_get_current_buf())
		if entry then
			return M.resolve_node(entry.address).cwd
		end
		local address = M.cursor_marker and (M.cursor_marker())
		return address and M.resolve_node(address).cwd or nil
	end

	---Fuzzy-search git branches in the current worktree: `git fetch` then
	---`git branch -a`, with a local/remote/current tag. Selecting inserts the name.
	function M.pick_branch()
		local cwd = current_cwd()
		if not cwd then
			return vim.notify("Conductor: no worktree for the current node", vim.log.levels.WARN)
		end
		vim.notify("Conductor: fetching branches …")
		shell.run_async({ "git", "fetch", "--all", "--quiet" }, { cwd = cwd }, function()
			shell.run_async({ "git", "branch", "-a", "--no-color" }, { cwd = cwd }, function(out)
				local items = {}
				for line in out:gmatch("[^\n]+") do
					local is_current = line:match("^%s*%*") ~= nil
					local name = vim.trim((line:gsub("^%s*%*?%s*", "")))
					if name ~= "" and not name:find("%->") and not name:find("^%[") then
						if name:match("^remotes/") then
							items[#items + 1] = { name = name:gsub("^remotes/", ""), kind = "remote" }
						else
							items[#items + 1] = { name = name, kind = is_current and "current" or "local" }
						end
					end
				end
				if #items == 0 then
					return vim.notify("Conductor: no branches found (not a git repo?)", vim.log.levels.WARN)
				end
				vim.ui.select(items, {
					prompt = "Insert branch",
					format_item = function(item)
						return string.format("%-44s (%s)", item.name, item.kind)
					end,
				}, function(choice)
					if choice then
						vim.api.nvim_put({ choice.name }, "c", true, true)
					end
				end)
			end)
		end)
	end

	---Wire a node buffer's compose autocmds + keymaps.
	function M.node_attached(bufnr)
		vim.keymap.set("n", "<localleader>cz", function()
			M.expand_token()
		end, { buffer = bufnr, desc = "Conductor: expand skill token" })
		vim.keymap.set("n", "<localleader>cZ", function()
			M.collapse_token()
		end, { buffer = bufnr, desc = "Conductor: collapse skill token" })
		vim.keymap.set("n", "<localleader>ci", function()
			M.pick_capability()
		end, { buffer = bufnr, desc = "Conductor: insert skill token" })
		vim.keymap.set("n", "<localleader>cu", function()
			M.goto_user()
		end, { buffer = bufnr, desc = "Conductor: jump to user turn" })
		vim.keymap.set("n", "<localleader>cc", function()
			vim.cmd("silent write") -- save = send (gated)
		end, { buffer = bufnr, desc = "Conductor: save = send" })
		vim.keymap.set(
			"x",
			"<localleader>ck",
			":ConductorCompact<cr>",
			{ buffer = bufnr, desc = "Conductor: compact selection" }
		)
		vim.keymap.set("n", "<localleader>cm", function()
			M.pick_marker()
		end, { buffer = bufnr, desc = "Conductor: insert marker" })
		vim.keymap.set("n", "<localleader>cv", function()
			M.pick_variable()
		end, { buffer = bufnr, desc = "Conductor: insert ${variable}" })
		vim.keymap.set("n", "<localleader>cn", function()
			M.pick_node()
		end, { buffer = bufnr, desc = "Conductor: jump to node" })
		vim.keymap.set("n", "<localleader>ca", function()
			M.pick_action()
		end, { buffer = bufnr, desc = "Conductor: run action" })
		vim.keymap.set("n", "<localleader>cg", function()
			M.pick_branch()
		end, { buffer = bufnr, desc = "Conductor: search git branches" })
		-- Context (everything is sent except excluded regions). `crx` excludes the
		-- visual selection; `crc` clears excludes (selection in visual, all in normal).
		vim.keymap.set("x", "<localleader>crx", function()
			M.exclude_context()
		end, { buffer = bufnr, desc = "Conductor: exclude selection from context" })
		vim.keymap.set({ "x", "n" }, "<localleader>crc", function()
			M.clear_context()
		end, { buffer = bufnr, desc = "Conductor: clear excludes" })
		vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
			buffer = bufnr,
			callback = function()
				if timers[bufnr] then
					timers[bufnr]:stop()
				end
				local timer = (vim.uv or vim.loop).new_timer()
				timers[bufnr] = timer
				timer:start(250, 0, function()
					timer:stop()
					timer:close()
					timers[bufnr] = nil
					vim.schedule(function()
						M.scan_tokens(bufnr)
					end)
				end)
			end,
		})
	end
end
