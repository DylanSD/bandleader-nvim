-- Compose layer: the right-pane editor experience.
--   * per-turn timestamps (ghost text, persisted across restarts).
--   * save → send gate; reply streams in from opencode via SSE.
--   * vim.ui.select pickers for node / branch navigation.
-- Attached to the shared M by init (after ui + session, so M.api / M.send exist).
local store = require("bandleader.store")
local regions = require("bandleader.regions")
local log = require("bandleader.log")

return function(M)
	-- Forward declaration so closures below can reference it before its definition.
	local entry_of

	-- ── per-turn timestamps (ghost text, persisted across restarts) ──────────
	local TIME_NS = vim.api.nvim_create_namespace("bandleader-times")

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

	function M.stamp_turn(address)
		if not (M.state.config and address) then
			return
		end
		local times = load_times()
		times[address] = times[address] or {}
		times[address][#times[address] + 1] = os.time()
		save_times()
	end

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

	-- ── per-node helpers ──────────────────────────────────────────────────
	-- buf → entry lookup lives in core/ui (M.entry_of); alias it here.
	entry_of = M.entry_of

	---Fuzzy-jump to any {{label: ...}} node.
	function M.pick_node()
		if not (M.state.config and M.state.bufnr) then return end
		local items = {}
		for id, entry in pairs(M.state.buffers) do
			items[#items + 1] = { id = id, address = entry.address }
		end
		table.sort(items, function(a, b) return a.address < b.address end)
		vim.ui.select(items, {
			prompt = "Jump to node",
			format_item = function(item)
				return item.address:gsub("/", " / ") .. "   [" .. item.id .. "]"
			end,
		}, function(choice)
			if not choice then return end
			local tree_win = vim.fn.bufwinid(M.state.bufnr)
			for row, line in ipairs(vim.api.nvim_buf_get_lines(M.state.bufnr, 0, -1, false)) do
				if M.marker_id and M.marker_id(line) == choice.id then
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

	---Search git branches in the current worktree.
	local function current_cwd()
		local entry = entry_of(vim.api.nvim_get_current_buf())
		if entry then return M.resolve_node(entry.address).cwd end
		local address = M.cursor_marker and M.cursor_marker()
		return address and M.resolve_node(address).cwd or nil
	end

	function M.pick_branch()
		local cwd = current_cwd()
		if not cwd then
			return vim.notify("BandLeader: no worktree for the current node", vim.log.levels.WARN)
		end
		vim.notify("BandLeader: fetching branches …")
		vim.system({ "git", "fetch", "--all", "--quiet" }, { cwd = cwd }, function()
			vim.system({ "git", "branch", "-a", "--no-color" }, { cwd = cwd }, function(r2)
				local lines = vim.split(r2.stdout or "", "\n", { plain = true })
				local items = {}
				for _, line in ipairs(lines) do
					local is_current = line:match("^%s*%*") ~= nil
					local name = vim.trim((line:gsub("^%s*%*?%s*", "")))
					if name ~= "" and not name:find("%->") and not name:find("^%[") then
						local kind = name:match("^remotes/") and "remote" or (is_current and "current" or "local")
						items[#items + 1] = { name = name, kind = kind }
					end
				end
				if #items == 0 then
					return vim.notify("BandLeader: no branches found", vim.log.levels.WARN)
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

	-- ── worktree diff / changed files ─────────────────────────────────────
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
		local cwd = current_cwd()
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

	---Pick a changed file in the node's worktree (working tree + vs base) and open it.
	function M.pick_changed(address)
		local cwd = (address and M.resolve_node(address).cwd) or current_cwd()
		if not cwd then
			return vim.notify("BandLeader: put the cursor on a node first", vim.log.levels.WARN)
		end
		local base = (M.opts.diff_base or "main") .. "...HEAD"
		vim.system({ "git", "-C", cwd, "status", "--porcelain" }, { text = true }, function(s)
			vim.system({ "git", "-C", cwd, "diff", "--name-status", base }, { text = true }, function(d)
				local items = M._parse_changed(s.stdout, d.stdout)
				vim.schedule(function()
					if #items == 0 then
						return vim.notify("BandLeader: no changed files in " .. cwd, vim.log.levels.INFO)
					end
					vim.ui.select(items, {
						prompt = "Changed files",
						format_item = function(it) return string.format("%-3s %s", it.status, it.path) end,
					}, function(choice)
						if choice then
							vim.cmd("edit " .. vim.fn.fnameescape(vim.fs.joinpath(cwd, choice.path)))
						end
					end)
				end)
			end)
		end)
	end

	---Launch lazygit rooted at the node's worktree, without leaving nvim. Prefers
	---the lazygit.nvim plugin (uses its float config) if installed; otherwise opens
	---our own floating terminal. Requires the `lazygit` binary on PATH.
	function M.lazygit(address)
		local cwd = (address and M.resolve_node(address).cwd) or current_cwd()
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
		-- Self-contained floating terminal scoped to the worktree.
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

	-- ── agent / skill discovery ───────────────────────────────────────────
	-- opencode reads `.opencode/<kind>/*.md` from the project (walking up to the
	-- repo root) plus the global `~/.config/opencode/<kind>/`. We read the same
	-- files so the pickers always match what opencode accepts; the configured
	-- `opts.opencode.<kind>s` list is a fallback when no files exist.

	---Read frontmatter `description:` from a markdown file, or nil.
	local function read_description(path)
		local f = io.open(path, "r")
		if not f then return nil end
		local in_fm, desc = false, nil
		for line in f:lines() do
			if line:match("^%-%-%-%s*$") then
				if in_fm then break end
				in_fm = true
			elseif in_fm then
				local d = line:match("^description:%s*(.+)$")
				if d then desc = vim.trim(d):gsub('^"(.*)"$', "%1"); break end
			end
		end
		f:close()
		return desc
	end

	---Project config search path: cwd up toward the root, but stopping before the
	---home directory — `~/.claude` and `~/.config/opencode` are global locations,
	---not project ones, and are searched separately (after project dirs).
	local function ancestors(cwd)
		local out, dir, home = {}, cwd, vim.fn.expand("~")
		while dir and dir ~= "" and dir ~= home do
			out[#out + 1] = dir
			local parent = vim.fn.fnamemodify(dir, ":h")
			if parent == dir then break end
			dir = parent
		end
		return out
	end

	-- opencode discovers agents from `<conv>/agents/*.md` (and legacy `agent/`) and
	-- skills from `<conv>/skills/<name>/SKILL.md`, where <conv> is .opencode|.claude|
	-- .agents in the project (cwd→root) plus the matching global dirs.
	local AGENT_SUBS = { ".opencode/agents", ".opencode/agent" }
	local SKILL_SUBS = { ".opencode/skills", ".claude/skills", ".agents/skills" }
	local GLOBAL_AGENTS = { "~/.config/opencode/agents", "~/.config/opencode/agent" }
	local GLOBAL_SKILLS = { "~/.config/opencode/skills", "~/.claude/skills", "~/.agents/skills" }

	---All search dirs for a kind: each ancestor × project subdirs, then globals.
	local function bases(cwd, subs, globals)
		local out = {}
		for _, d in ipairs(ancestors(cwd)) do
			for _, s in ipairs(subs) do out[#out + 1] = vim.fs.joinpath(d, s) end
		end
		for _, g in ipairs(globals) do out[#out + 1] = vim.fn.expand(g) end
		return out
	end

	---Collect unique `{name, desc, path}` from `glob` across `search` dirs, then
	---append configured `fallback` names. `name_of(path)` derives the identifier.
	local function collect(search, glob, name_of, fallback)
		local seen, items = {}, {}
		for _, base in ipairs(search) do
			for _, path in ipairs(vim.fn.globpath(base, glob, false, true)) do
				local name = name_of(path)
				if name ~= "" and not seen[name] then
					seen[name] = true
					items[#items + 1] = { name = name, desc = read_description(path), path = path }
				end
			end
		end
		for _, name in ipairs(fallback or {}) do
			if not seen[name] then
				seen[name] = true
				items[#items + 1] = { name = name, desc = "(configured)" }
			end
		end
		table.sort(items, function(a, b) return a.name < b.name end)
		return items
	end

	local stem = function(p) return vim.fn.fnamemodify(p, ":t:r") end
	local parent_name = function(p) return vim.fn.fnamemodify(p, ":h:t") end

	local function discover_agents(cwd, fallback)
		return collect(bases(cwd, AGENT_SUBS, GLOBAL_AGENTS), "*.md", stem, fallback)
	end
	local function discover_skills(cwd, fallback)
		return collect(bases(cwd, SKILL_SUBS, GLOBAL_SKILLS), "*/SKILL.md", parent_name, fallback)
	end
	local function find_skill_path(cwd, name)
		for _, base in ipairs(bases(cwd, SKILL_SUBS, GLOBAL_SKILLS)) do
			local p = vim.fs.joinpath(base, name, "SKILL.md")
			if vim.fn.filereadable(p) == 1 then return p end
		end
	end

	---Names only, for header hints / external callers (ui seeds these into the header).
	local function names_of(items)
		local out = {}
		for _, it in ipairs(items) do out[#out + 1] = it.name end
		return out
	end
	function M.available_agents(address)
		return names_of(discover_agents(M.resolve_node(address).cwd, M.opts.opencode and M.opts.opencode.agents))
	end
	function M.available_skills(address)
		return names_of(discover_skills(M.resolve_node(address).cwd, M.opts.opencode and M.opts.opencode.skills))
	end

	---Resolve a node address to a target for the pickers; nil if not on a node.
	local function picker_address(address)
		return address
			or (entry_of(vim.api.nvim_get_current_buf()) or {}).address
			or (M.cursor_marker and M.cursor_marker())
	end

	-- ── agent / skill pickers ──────────────────────────────────────────────
	-- Resolve the node, discover candidates, select one, stamp the header directive.
	-- `allow_none` adds a "(none)" entry that clears the directive.
	local function pick_directive(o)
		local address = picker_address(o.address)
		if not address then
			return vim.notify("BandLeader: put the cursor on a node first", vim.log.levels.WARN)
		end
		local items = o.discover(M.resolve_node(address).cwd, M.opts.opencode and M.opts.opencode[o.fallback_key])
		if #items == 0 then
			return vim.notify(o.empty_msg, vim.log.levels.WARN)
		end
		if o.allow_none then table.insert(items, 1, { name = "(none)", desc = "clear " .. o.label }) end
		vim.ui.select(items, {
			prompt = o.prompt,
			format_item = function(it)
				return it.desc and string.format("%-18s %s", it.name, it.desc) or it.name
			end,
		}, function(choice)
			if not choice then return end
			local value = choice.name == "(none)" and "" or choice.name
			M.set_header_directive(address, o.key, value)
			vim.notify("BandLeader: " .. o.label .. " → " .. (value == "" and "(cleared)" or value), vim.log.levels.INFO)
		end)
	end

	---Pick an opencode agent → `Agent:` header directive.
	function M.pick_agent(address)
		pick_directive({
			address = address, key = "Agent", label = "agent", prompt = "Agent for this node",
			discover = discover_agents, fallback_key = "agents",
			empty_msg = "BandLeader: no agents in .opencode/agents/ — create one or set opts.opencode.agents",
		})
	end

	---Pick a skill → `Skill:` header directive (body injected as a `<skill>` part by send()).
	function M.pick_skill(address)
		pick_directive({
			address = address, key = "Skill", label = "skill", prompt = "Skill to inject for this node",
			discover = discover_skills, fallback_key = "skills", allow_none = true,
			empty_msg = "BandLeader: no skills in .opencode/skills/<name>/SKILL.md — create one or set opts.opencode.skills",
		})
	end

	---Render the node's selected skill into prompt text (frontmatter stripped,
	---`${repo}`/`${worktree}`/`${cwd}`/`${input}` substituted). nil if no skill set.
	function M.render_skill(address, input)
		local name = M.header_directive and M.header_directive(address, "Skill")
		if not name or name == "" then return nil end
		local n = M.resolve_node(address)
		local path = find_skill_path(n.cwd, name)
		if not path then
			vim.notify("BandLeader: skill '" .. name .. "' not found", vim.log.levels.WARN)
			return nil
		end
		local raw = table.concat(require("bandleader.store").read(path), "\n")
		-- Strip a leading YAML frontmatter block.
		local body = raw:gsub("^%-%-%-\n.-\n%-%-%-\n", "")
		local vars = {
			repo = n.repo or "",
			worktree = n.worktree or "",
			cwd = n.cwd or "",
			input = input or "",
		}
		body = body:gsub("%${(%w+)}", function(k) return vars[k] or ("${" .. k .. "}") end)
		return vim.trim(body)
	end

	---Save→send gate: sends only when the trailing --- user --- turn has text.
	function M.maybe_send(bufnr)
		local entry = entry_of(bufnr)
		if not entry then
			log.append("gate", "save: no node bound to buffer " .. tostring(bufnr))
			return
		end
		local chat = M.api.get(entry.address)
		if not chat then return end

		local last_user
		for i, line in ipairs(chat) do
			if regions.is_user(line) then last_user = i end
		end
		if not last_user then
			log.append("gate", entry.address .. ": no user turn — not sending")
			return
		end

		local has_text = false
		for i = last_user + 1, #chat do
			if vim.trim(chat[i]) ~= "" then
				has_text = true
				break
			end
		end
		if not has_text then
			log.append("gate", entry.address .. ": empty user turn — plain save, not sending")
			return
		end

		log.append("gate", entry.address .. ": user turn has text → send")
		M.stamp_turn(entry.address)
		-- Surface any send error into the log instead of only :messages.
		local ok, err = pcall(M.send)
		if not ok then
			log.append("error", "send failed for " .. entry.address .. ": " .. tostring(err))
			vim.notify("BandLeader: send failed — see :BandLeaderLog", vim.log.levels.ERROR)
		end
		-- The SSE session.status idle event appends the next --- user --- turn.
		M.render_times(entry.address)
	end

	---Called by ui on :w of a node buffer (after flush): maybe send.
	function M.on_node_saved(bufnr)
		M.maybe_send(bufnr)
	end

	---Called by ui when a node buffer is shown.
	function M.node_shown(bufnr)
		local entry = entry_of(bufnr)
		if entry then
			M.render_times(entry.address)
		end
	end
end
