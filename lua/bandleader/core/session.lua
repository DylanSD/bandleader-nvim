-- Session pipeline.
-- Maps each node address → opencode session (scoped to that worktree's directory),
-- sends prompts, routes SSE events back into the node buffer, hydrates on open.
-- Attached to M by init.lua AFTER ui (so M.api / M.cursor_marker exist).

local store = require("bandleader.store")
local opencode = require("bandleader.opencode")
local regions = require("bandleader.regions")
local vim_api = require("bandleader.vim_api")
local log = require("bandleader.log")

return function(M)
  -- ── session map ───────────────────────────────────────────────────────
  -- address → { id, dir } ; reverse: id → address. Persisted across restarts.
  local _session_map = {}   -- address → { id, dir }
  local _id_map = {}        -- sessionId → address
  local _subscribers = {}   -- dir → cancel function
  local _status = {}        -- address → "busy" | "idle" | "error"
  local _sent = {}          -- address → { skill, ctx } last injected (dedup re-sends)
  local _compacting = {}    -- address → true while a summarize/compact is in flight
  local _pending = {}       -- addresses visited before server was ready
  local _info_timers = {}   -- address → debounce timer for refresh_session_info
  local _info_coalesce = {} -- address → { last_call, count, last_logged } for debounced GET coalescing
  local _part_text = {}     -- part_id → #bytes already appended (snapshot dedup)
  local _msg_role = {}      -- messageID → "user" | "assistant" (from message.updated)
  local _msg_addr = {}      -- messageID → address (so parts route even w/o sessionID)

  ---Load persisted session map.
  ---Bind an address ↔ opencode session id (both lookup directions). The single
  ---place the session maps are written; exposed as M._register_session for tests.
  local function register_session(address, id, dir)
    _session_map[address] = { id = id, dir = dir }
    _id_map[id] = address
  end
  M._register_session = register_session

  local function load_session_map()
    if M._session_loaded then
      return
    end
    M._session_loaded = true
    local raw = table.concat(
      store.read(store.meta_path(M.state.config.name, "sessions.json")),
      "\n"
    )
    local ok, data = pcall(vim.json.decode, raw)
    if ok and type(data) == "table" then
      -- data is { [address] = { id, dir }, ... }
      for addr, info in pairs(data) do
        register_session(addr, info.id, info.dir)
      end
    end
  end

  ---Persist session map.
  local function save_session_map()
    local dump = {}
    for addr, info in pairs(_session_map) do
      dump[addr] = info
    end
    store.write(
      store.meta_path(M.state.config.name, "sessions.json"),
      { vim.json.encode(dump) }
    )
  end

  ---Ensure an SSE subscription is live for a directory.
  local function ensure_subscribe(base_url, dir)
    if not _subscribers[dir] then
      _subscribers[dir] = opencode.subscribe(base_url, dir, M.route_event)
    end
  end

  ---Hydrate the node buffer from opencode message history (when buffer is empty).
  -- Render opencode message history into chat lines (blank-line separated turns,
  -- so reply markdown highlights survive). Returns {} when there's no text.
  local function messages_to_lines(msgs)
    msgs = msgs or {}
    -- opencode retains the whole transcript, but after a compaction the active
    -- context begins at the latest summary message (info.summary == true). With
    -- opts.opencode.history = "compacted" (default) render from there so the
    -- buffer mirrors what the model sees; "full" shows the entire transcript.
    local start = 1
    if (M.opts.opencode.history or "compacted") ~= "full" then
      for i, msg in ipairs(msgs) do
        if (msg.info or msg).summary == true then start = i end
      end
    end
    local lines = {}
    for i = start, #msgs do
      local msg = msgs[i]
      -- opencode nests role under `info`; tolerate a flat shape too (tests).
      local role = (msg.info or msg).role
      local mark = role == "user" and regions.USER_MARK or regions.ASSISTANT_MARK
      for _, p in ipairs(msg.parts or {}) do
        if p.type == "text" and p.text and p.text ~= "" then
          lines[#lines + 1] = mark
          lines[#lines + 1] = ""
          -- nvim_buf_set_lines forbids embedded newlines, so split into lines.
          for _, tl in ipairs(vim.split(p.text, "\n", { plain = true })) do
            lines[#lines + 1] = tl
          end
          lines[#lines + 1] = ""
        end
      end
    end
    return lines
  end

  ---Replace the node's chat region with the session's message history + a fresh
  ---user turn, then re-decorate. Shared by hydrate (auto) and resync (manual).
  function M.render_history(address, msgs)
    local lines = messages_to_lines(msgs)
    if #lines == 0 then return false end
    lines[#lines + 1] = regions.USER_MARK
    lines[#lines + 1] = ""
    M.api.set(address, lines)
    if M.decorate_turns then M.decorate_turns(address) end
    return true
  end

  local function hydrate(base_url, id, dir, address)
    -- Only fetch if the buffer has no real content yet (just the blank user turn).
    local current = M.api.get(address)
    for _, line in ipairs(current) do
      if vim.trim(line) ~= "" and not regions.is_user(line) then return end
    end
    opencode.list_messages(base_url, id, dir, function(msgs, err)
      if err or not msgs then return end
      local count = type(msgs) == "table" and #msgs or 0
      log.append("hydrate", address .. " messages=" .. count .. (count > 0 and " (rendering)" or " (empty)"))
      if count > 0 then
        M.render_history(address, msgs)
      end
    end)
  end

  ---Manually resync the buffer from the opencode session — use after a server-side
  ---compaction so the rendered transcript matches the (now compacted) history.
  function M.resync_session(address)
    address = address or M.target_address()
    load_session_map()
    local info = address and _session_map[address]
    local base_url = M.opts.opencode.base_url
    if not (info and info.id and base_url) then
      return vim.notify("BandLeader: no opencode session for this node", vim.log.levels.WARN)
    end
    opencode.list_messages(base_url, info.id, info.dir, function(msgs, err)
      if err then
        return vim.notify("BandLeader: resync failed: " .. err, vim.log.levels.WARN)
      end
      local count = type(msgs) == "table" and #msgs or 0
      log.append("resync", address .. " messages=" .. count .. (count > 0 and " (rendering)" or " (empty)"))
      if count > 0 then
        if M.render_history(address, msgs) then
          vim.notify("BandLeader: resynced buffer from opencode session", vim.log.levels.INFO)
        else
          vim.notify("BandLeader: resync completed but no changes", vim.log.levels.INFO)
        end
      else
        vim.notify("BandLeader: resync found no messages", vim.log.levels.INFO)
      end
    end)
  end

  ---Get or create the opencode session for an address. Returns {id, dir} or nil.
  function M.ensure_session(address)
    load_session_map()
    local base_url = M.opts.opencode.base_url
    if not base_url then
      _pending[address] = true  -- retry when server becomes ready
      return nil
    end

    -- The worktree directory must EXIST before we touch opencode — creating a
    -- session (or subscribing) against a missing dir breaks the pipeline. Require
    -- the worktree to be created first (<localleader>blw / :BandLeaderWorktree).
    local existing = _session_map[address]
    local dir = existing and existing.dir or (M.resolve_node(address) or {}).cwd
    if not dir then return nil end
    if vim.fn.isdirectory(dir) ~= 1 then
      log.append("session", "worktree missing for " .. address .. " (" .. dir .. ") — not creating a session")
      return nil
    end

    if existing then
      ensure_subscribe(base_url, existing.dir)
      -- Persisted session (e.g. after a restart): pull its history into the
      -- empty buffer. hydrate() is a no-op once the buffer already has content.
      hydrate(base_url, existing.id, existing.dir, address)
      return existing
    end

    -- create_session uses vim.fn.systemlist (synchronous), so the callback fires
    -- before create_session returns. Read _session_map after the call.
    log.append("session", "create " .. address .. " dir=" .. dir)
    opencode.create_session(base_url, dir, address, function(data, err)
      if err then
        log.append("session", "create FAILED " .. address .. ": " .. err)
        vim.notify("BandLeader: opencode session create failed: " .. err, vim.log.levels.WARN)
        return
      end
      local id = data and data.id
      if not id then return end
      log.append("session", "created " .. address .. " → id=" .. id)
      register_session(address, id, dir)
      save_session_map()
      ensure_subscribe(base_url, dir)
      hydrate(base_url, id, dir, address)
      -- Populate blank summary from the session title opencode assigned.
      local title = data.title or data.summary
      if type(title) == "string" and title ~= "" and M.maybe_populate_summary then
        M.maybe_populate_summary(address, title)
      end
      -- Pull the session's cumulative token totals into the tree ghost.
      M.refresh_session_info(address)
    end)

    return _session_map[address] -- populated synchronously, or nil on error
  end

  ---Append an `--- assistant ---` turn unless the chat already ends with one.
  ---Idempotent, so send() (immediate) and the SSE busy event (authoritative)
  ---can both call it without producing a duplicate marker.
  local function ensure_assistant_turn(address)
    local chat = M.api.get(address)
    local last
    for _, line in ipairs(chat) do
      if regions.is_user(line) then last = "user"
      elseif regions.is_assistant(line) then last = "assistant" end
    end
    if last ~= "assistant" then
      -- Blank lines flank the marker so each turn stays a separate markdown
      -- block — otherwise the whole conversation collapses into one paragraph
      -- and the reply loses code-fence / heading / list highlighting.
      M.api.append_text(address, "\n\n" .. regions.ASSISTANT_MARK .. "\n\n")
      if M.decorate_turns then M.decorate_turns(address) end
    end
  end

  ---Fold a message's exact token usage into the live meter. The counts are
  ---MONOTONIC — exact step totals only correct the running estimate *upward*,
  ---never overwrite/reset it downward (so the streamed count keeps climbing).
  ---tokens = { input, output, reasoning, cache = { read, write } } (opencode schema).
  local function record_usage(address, info)
    local t = info.tokens
    if type(t) ~= "table" then return end
    local up = t.input or 0 -- match session.tokens.input (cache reads are counted separately)
    local down = (t.output or 0) + (t.reasoning or 0)
    local u = M._usage[address] or {}
    u.up = math.max(u.up or 0, up)
    u.down = math.max(u.down or 0, down)
    u.ctx_used = u.up + u.down
    u.ctx_total = M.opts.opencode.context_limit
    u.started = u.started or (vim.uv or vim.loop).now()
    M._usage[address] = u
    if M.refresh_tokens then M.refresh_tokens(address) end
  end

  -- ── event routing ─────────────────────────────────────────────────────

  -- Events from opencode wrap all data under a `properties` field.
  -- e.g. { type = "session.status", properties = { sessionID = "ses_...", status = { type = "busy" } } }

  ---Extract the opencode session ID from an SSE event.
  local function sid_from_event(event)
    local props = event.properties or {}
    return props.sessionID
      or event.sessionID
      or event.session_id
      or (props.info and props.info.sessionID)
      or (props.part and props.part.sessionID)
      or (event.data and (event.data.id or event.data.sessionID))
  end

  ---Route an SSE event to the right node buffer via _id_map.
  function M.route_event(event)
    local etype = event.type or ""
    local sid = sid_from_event(event)
    local address = sid and _id_map[sid]
    local props = event.properties or {}

    if etype == "message.updated" then
      -- Learn each message's role + address; assistant token usage feeds the meter.
      -- Parts are routed by this role map, NOT by busy-timing (which races).
      local info = props.info or {}
      local mid = info.id or props.messageID
      if mid then
        if info.role then _msg_role[mid] = info.role end
        if address then _msg_addr[mid] = address end
      end
      if info.role == "assistant" and address then
        record_usage(address, info)
      end
      return
    end

    if etype == "message.part.updated" then
      -- opencode sends snapshots (full text so far), not deltas; append the suffix.
      local part = props.part or {}
      local mid = part.messageID
      local addr = address or _msg_addr[mid]
      -- Skip the echo of our own prompt; render assistant text. An unknown role
      -- only renders if we're mid-turn (busy), so a stray pre-role part isn't lost.
      if _msg_role[mid] == "user" then return end
      if _msg_role[mid] ~= "assistant" and not (addr and _status[addr] == "busy") then
        return
      end
      if not addr then
        log.append("sse", "part has no resolvable address (msg " .. tostring(mid) .. ")")
        return
      end
      if part.type == "text" and type(part.text) == "string" and part.text ~= "" then
        local part_id = part.id or mid or ""
        local rendered = _part_text[part_id] or 0
        if #part.text > rendered then
          M.api.append_text(addr, part.text:sub(rendered + 1))
          log.append("render", addr .. " +" .. (#part.text - rendered) .. " chars (msg " .. tostring(mid) .. ")")
          _part_text[part_id] = #part.text
        end
      end
      return
    end

    if etype == "message.part.delta" then
      -- Incremental streaming deltas (opencode's per-token text events). Append
      -- the delta directly; track bytes so a trailing snapshot (message.part.updated)
      -- won't re-render the same text.
      if props.field ~= "text" then return end
      local mid = props.messageID
      local addr = address or _msg_addr[mid]
      if _msg_role[mid] == "user" then return end
      if _msg_role[mid] ~= "assistant" and not (addr and _status[addr] == "busy") then return end
      if not addr then return end
      local delta = props.delta
      if type(delta) == "string" and delta ~= "" then
        M.api.append_text(addr, delta)
        local pid = props.partID or mid or ""
        _part_text[pid] = (_part_text[pid] or 0) + #delta
        -- Live output-token estimate (~4 chars/token) from the streamed text;
        -- session.next.step.ended replaces it with the exact count at each step.
        local u = M._usage[addr]
        if u then
          u.chars = (u.chars or 0) + #delta
          u.down = math.max(u.down or 0, math.floor(u.chars / 4))
          u.ctx_used = (u.up or 0) + u.down
          if M.refresh_tokens then M.refresh_tokens(addr) end
        end
      end
      return
    end

    if etype == "session.status" then
      local evstatus = props.status and props.status.type
      local info = address and _session_map[address]
      local session_id = info and info.id

      if evstatus then
        log.append("status", (address or tostring(session_id)) .. " " .. evstatus)
      end

      if evstatus == "busy" and address then
        _status[address] = "busy"
        -- send() seeds a live estimate for our prompts; only initialize here if a
        -- send didn't (e.g. an externally-driven turn), so we don't wipe it.
        local u = M._usage[address] or { up = 0, down = 0, chars = 0,
          ctx_total = M.opts.opencode.context_limit, started = (vim.uv or vim.loop).now() }
        M._usage[address] = u
        -- Open the assistant turn (no-op if send() already did) + start the meter.
        ensure_assistant_turn(address)
        M.start_spinner(address)
        M.refresh_tokens(address) -- eol meter + tree ghost (total + this turn)

      elseif evstatus == "idle" and address then
        _status[address] = "idle"
        M.stop_spinner(address)
        if _compacting[address] then
          -- The turn that just finished was a compaction; rebuild the buffer
          -- from the now-summarized history instead of opening a new user turn.
          _compacting[address] = nil
          _sent[address] = nil -- summary may drop the skill/context → let them re-inject
          M.resync_session(address)
        else
          M.api.append_text(address, "\n\n" .. regions.USER_MARK .. "\n\n")
          if M.decorate_turns then M.decorate_turns(address) end
        end
        -- refresh_session_info folds this turn into the cumulative tree-ghost total.
        M.refresh_session_info(address)
      end
      return
    end

    if etype == "session.next.step.ended" then
      -- opencode reports per-step token usage here (not on message.updated).
      -- This is what drives the ↑in ↓out / ctx meter; it lands as each step ends.
      local addr = address or (props.assistantMessageID and _msg_addr[props.assistantMessageID])
      if addr and type(props.tokens) == "table" then
        record_usage(addr, { tokens = props.tokens })
      end
      return
    end

    if etype == "session.error" then
      -- Surface errors from opencode (bad agent, missing model, etc.) as
      -- a user-visible notification so the user knows something went wrong
      -- instead of getting silent silence.
      local err = props.error or {}
      local msg = err.data and err.data.message or err.message or tostring(err.name or "Unknown error")
      local sid = sid_from_event(event)
      local addr = _id_map[sid]
      local session_ref = addr and ("addr=" .. addr .. " sid=" .. sid) or ("sid=" .. sid)
      log.append("error", "[session.error] " .. msg .. " (" .. session_ref .. ")")
      if addr then _status[addr] = "error" end
      if type(msg) == "string" and msg ~= "" then
        vim.notify("BandLeader: " .. msg, vim.log.levels.ERROR)
      end
      return
    end

    if etype == "session.updated" then
      local upd_sid = props.id or (props.session and props.session.id)
      local upd_addr = upd_sid and _id_map[upd_sid]
      if upd_addr then
        local title = props.summary or props.title
        if type(title) == "string" and title ~= "" and M.maybe_populate_summary then
          M.maybe_populate_summary(upd_addr, title)
        end
        M.refresh_session_info(upd_addr) -- refresh the tree-ghost totals
      end
    end
  end

  -- ── send ──────────────────────────────────────────────────────────────

  ---Send the focused node's prompt to its opencode session.
  function M.send()
    M.flush_all()
    local address = M.target_address()
    if not (M.state.config and address) then
      log.append("send", "skip: no config / not on a {{label}} node")
      return vim.notify("BandLeader: build the doc / put the cursor on a {{label: ...}} line",
        vim.log.levels.WARN)
    end
    local n = M.resolve_node(address)
    -- The worktree must exist before a session is created/used.
    if n.cwd and vim.fn.isdirectory(n.cwd) ~= 1 then
      log.append("send", "skip: worktree not created for " .. address .. " (" .. n.cwd .. ")")
      return vim.notify(
        "BandLeader: worktree not created — run <localleader>blw (:BandLeaderWorktree) on '"
          .. tostring(n.worktree) .. "' first",
        vim.log.levels.WARN)
    end
    local info = M.ensure_session(address)
    if not info or not info.id then
      log.append("send", "skip: session not ready for " .. address)
      return vim.notify("BandLeader: session not yet ready for " .. address,
        vim.log.levels.WARN)
    end
    -- Read user text from the node buffer (last --- user --- turn).
    local buf_lines = M.api.get(address)
    local user_text = regions.last_user_text(buf_lines)
    if not user_text or vim.trim(user_text) == "" then
      log.append("send", "skip: empty user turn for " .. address)
      return -- nothing to send
    end
    local base_url = M.opts.opencode.base_url
    if not base_url then
      log.append("send", "skip: no opencode base_url (server not ready)")
      return vim.notify("BandLeader: opencode server not available", vim.log.levels.ERROR)
    end
    -- Header `Agent:`/`Model:` directives win; then per-phase config, the
    -- global default, and finally the phase segment of the address.
    local agent = (M.header_directive and M.header_directive(address, "Agent"))
      or (n.agent_config and n.agent_config.agent)
      or M.opts.opencode.agent
      or n.phase
    local model = (M.header_directive and M.header_directive(address, "Model"))
      or M.opts.opencode.model
    -- Assemble prompt parts: queued file attachments, then skill, then header
    -- context, then the user's message. opencode keeps the conversation history,
    -- so skill/context are re-sent ONLY when they change — repeating them every
    -- turn just bloats the session (the model already saw them).
    local files = (M._attachments and M._attachments[address]) or {}
    local skill_name = M.header_directive and M.header_directive(address, "Skill")
    local ctx = M.header_context and M.header_context(address)
    local prev = _sent[address] or {}

    local parts = {}
    for _, att in ipairs(files) do
      parts[#parts + 1] = { type = "file", mime = att.mime, url = att.url, filename = att.name }
    end
    local sent_skill = false
    if skill_name and skill_name ~= prev.skill then
      local body = M.render_skill and M.render_skill(address, user_text)
      if body then
        parts[#parts + 1] = { type = "text", text = "<skill>\n" .. body .. "\n</skill>" }
        sent_skill = true
      end
    end
    local sent_ctx = ctx ~= nil and ctx ~= prev.ctx
    if sent_ctx then
      parts[#parts + 1] = { type = "text", text = "<context>\n" .. ctx .. "\n</context>" }
    end
    parts[#parts + 1] = { type = "text", text = user_text }
    _sent[address] = { skill = skill_name, ctx = ctx } -- remember what's now in the session

    -- Seed a live token estimate for this turn from what we're sending (~4 chars/
    -- token); the exact input/output land via session.next.step.ended and replace it.
    local est_chars = 0
    for _, p in ipairs(parts) do if p.text then est_chars = est_chars + #p.text end end
    M._usage[address] = {
      up = math.floor(est_chars / 4), down = 0, chars = 0,
      ctx_total = M.opts.opencode.context_limit, started = (vim.uv or vim.loop).now(),
    }

    log.append("send", address .. " session=" .. info.id
      .. " agent=" .. tostring(agent) .. " model=" .. tostring(model)
      .. (#files > 0 and ("\n[files] " .. #files) or "")
      .. (sent_skill and ("\n[skill] " .. skill_name) or "")
      .. (sent_ctx and ("\n[ctx] " .. ctx:sub(1, 200)) or "")
      .. "\n" .. user_text:sub(1, 800))
    opencode.prompt_async(base_url, info.id, info.dir, parts, agent, model)
    -- Attachments are one-shot: clear the queue (and its ghost) after sending.
    if M._attachments and M._attachments[address] then
      M._attachments[address] = nil
      if M.decorate_attachments then M.decorate_attachments(address) end
    end
    -- Show the assistant turn + animated running indicator immediately, before
    -- the SSE busy event round-trips back. The busy handler re-affirms both.
    ensure_assistant_turn(address)
    M.start_spinner(address)
    M.refresh_tokens(address) -- eol meter (this turn's estimate) + tree ghost (total + turn)
    vim.notify("BandLeader: sent to " .. address, vim.log.levels.INFO)
  end

  ---Get the target address for send.
  local function target_address()
    local entry = M.entry_of(vim.api.nvim_get_current_buf())
    if entry then return entry.address end
    local address = M.cursor_marker and M.cursor_marker()
    if address then
      M.state.ids[address] = address
    end
    return address
  end
  M.target_address = target_address

  -- ── worktree creation (moved from request.lua) ────────────────────────

  function M.create_worktree()
    local repo, worktree = M.worktree_at_cursor()
    if not (repo and worktree) then
      return vim.notify("BandLeader: put the cursor on a worktree line", vim.log.levels.WARN)
    end
    local repo_config = M.state.config and M.state.config.repos[repo]
    if not (repo_config and repo_config.root) then
      return vim.notify("BandLeader: unknown repo '" .. tostring(repo) .. "'", vim.log.levels.ERROR)
    end
    local root = repo_config.root
    local path = vim.fs.joinpath(root, worktree)
    if not vim_api.is_dir(root) then
      return vim.notify("BandLeader: repo root not found: " .. root, vim.log.levels.ERROR)
    end

    local anchor = repo_config.git
    if not anchor then
      if vim_api.is_git(root) then
        anchor = root
      else
        for _, name in ipairs({ "main", "origin", "master" }) do
          if vim_api.is_git(vim.fs.joinpath(root, name)) then
            anchor = vim.fs.joinpath(root, name)
            break
          end
        end
        for _, name in ipairs(anchor and {} or vim.fn.readdir(root)) do
          if vim_api.is_git(vim.fs.joinpath(root, name)) then
            anchor = vim.fs.joinpath(root, name)
            break
          end
        end
      end
    end
    if not anchor then
      return vim.notify(
        "BandLeader: no git repo found under " .. root .. " — set the repo's `git:` to a worktree or bare dir",
        vim.log.levels.ERROR
      )
    end

    local function ref_exists(ref)
      return (vim_api.git(anchor, { "show-ref", "--verify", "--quiet", ref })) == 0
    end

    if vim_api.is_dir(path) then
      if vim_api.is_file(vim.fs.joinpath(path, ".git")) then
        return vim.notify("BandLeader: '" .. worktree .. "' is already a worktree", vim.log.levels.INFO)
      end
      if #vim.fn.readdir(path) > 0 then
        return vim.notify("BandLeader: " .. path .. " exists and isn't a worktree — remove it first", vim.log.levels.ERROR)
      end
    end

    -- Always fetch FIRST, so a branch that only exists on the remote is seen
    -- before we decide whether to reuse it or branch fresh.
    vim.notify("BandLeader: fetching " .. repo .. " …")
    vim_api.git(anchor, { "fetch", "--all", "--prune", "--quiet" })

    -- Prefer an existing branch named after the worktree (local, then remote).
    local from
    if ref_exists("refs/heads/" .. worktree) then
      from = worktree
    elseif ref_exists("refs/remotes/origin/" .. worktree) then
      from = worktree -- `worktree add <path> <name>` DWIMs a local branch tracking origin/<name>
    end

    -- Otherwise pick a base to branch off (first existing of these).
    local base
    if not from then
      base = "HEAD"
      for _, candidate in ipairs({ "origin/main", "origin/master", "main", "master" }) do
        local ref = candidate:match("^origin/") and ("refs/remotes/" .. candidate) or ("refs/heads/" .. candidate)
        if ref_exists(ref) then base = candidate; break end
      end
    end

    local choice = M.confirm(from
      and ("git worktree add  " .. path .. "   (check out existing branch '" .. worktree .. "')")
      or ("git worktree add -b " .. worktree .. "  " .. path .. "   (new branch off " .. base .. ")"))
    if choice ~= "yes" and choice ~= "always" then
      return
    end

    if vim_api.is_dir(path) then
      vim_api.delete(path, "d")
    end

    local code, out
    if from then
      code, out = vim_api.git(anchor, { "worktree", "add", path, from })
    else
      code, out = vim_api.git(anchor, { "worktree", "add", "-b", worktree, path, base })
    end
    if code ~= 0 then
      return vim.notify("BandLeader: worktree add failed —\n" .. out, vim.log.levels.ERROR)
    end
    vim.notify("BandLeader: worktree '" .. worktree .. "' ready at " .. path
      .. (from and "  (existing branch)" or ("  (new branch off " .. base .. ")")))
    M.sync()
  end

  -- ── detach (marker deleted from .ccw) ────────────────────────────────

  ---Detach a removed marker's node: tear down the buffer + live turn state, but
  ---KEEP the address→session mapping (and opencode's data) so re-adding the marker
  ---reconnects to the same session. Orphaned mappings are cleared via prune_sessions.
  function M.detach_session(address)
    load_session_map()
    -- Clear transient per-turn state (NOT the session mapping).
    _status[address] = nil
    _sent[address] = nil
    _compacting[address] = nil
    M._usage[address] = nil
    M._totals[address] = nil
    if M._attachments then M._attachments[address] = nil end
    if _info_timers[address] then
      pcall(function() _info_timers[address]:stop(); _info_timers[address]:close() end)
      _info_timers[address] = nil
    end
    if M.stop_spinner then M.stop_spinner(address) end
    -- Delete the node buffer.
    local id = M.state.ids[address]
    M.state.ids[address] = nil
    local entry = id and M.state.buffers[id]
    if entry and vim.api.nvim_buf_is_valid(entry.buf) then
      pcall(vim.api.nvim_buf_delete, entry.buf, { force = true })
    end
    if id then M.state.buffers[id] = nil end
    -- Cancel the dir's SSE only if no VISIBLE node still uses it (the mapping is
    -- kept, so a future re-add re-subscribes via ensure_session).
    local info = _session_map[address]
    if info then
      local dir_used = false
      for _, e in pairs(M.state.buffers) do
        if (M.resolve_node(e.address) or {}).cwd == info.dir then dir_used = true; break end
      end
      if not dir_used and _subscribers[info.dir] then
        pcall(_subscribers[info.dir])
        _subscribers[info.dir] = nil
      end
    end
  end

  ---Delete the current node's opencode session (both locally and on the server),
  ---then clear the buffer so a fresh session is created on next send.
  function M.delete_session()
    local address = M.target_address()
    load_session_map()
    local info = address and _session_map[address]
    local base_url = M.opts.opencode.base_url
    if not (info and info.id) then
      log.append("delete", "no session for " .. tostring(address))
      return vim.notify("BandLeader: no session for this node", vim.log.levels.WARN)
    end
    log.append("delete", "confirmed for " .. address .. " id=" .. info.id)
    local choice = M.confirm("delete opencode session for " .. address .. " (id=" .. info.id .. ")")
    if choice ~= "yes" and choice ~= "always" then
      log.append("delete", "cancelled by user")
      return
    end
    log.append("delete", "deleting " .. address .. " id=" .. info.id)
    if base_url then
      opencode.delete_session(base_url, info.id)
    end
    -- Tear down local state + cancel SSE for this dir.
    M.detach_session(address)
    _session_map[address] = nil
    _id_map[info.id] = nil
    save_session_map()
    -- Re-open a blank user turn so the buffer is ready for a fresh session.
    M.api.set(address, { regions.USER_MARK, "" })
    if M.decorate_turns then M.decorate_turns(address) end
    log.append("delete", "completed for " .. address)
    vim.notify("BandLeader: session deleted — next send will create a fresh one", vim.log.levels.INFO)
  end

  ---Forget the local links for orphaned sessions — those in our index with no
  ---current marker. Local-only: opencode keeps every session and its transcript.
  function M.prune_sessions()
    load_session_map()
    local removed = 0
    for addr, info in pairs(_session_map) do
      if not M.state.ids[addr] then
        _session_map[addr] = nil
        _id_map[info.id] = nil
        removed = removed + 1
      end
    end
    if removed > 0 then save_session_map() end
    vim.notify("BandLeader: pruned " .. removed .. " orphaned session link(s) — opencode data kept",
      vim.log.levels.INFO)
  end

  -- ── session info refresh ─────────────────────────────────────────────
  -- Session info (tokens, title, cost) is updated via SSE events (session.updated,
  -- session.next.step.ended, session.status→idle). No polling timer needed.

  -- ── reconnect on build ────────────────────────────────────────────────

  ---Called after M.sync() to resubscribe SSE for any sessions persisted from
  ---a previous run, so events arrive without waiting for the first send.
  function M.reconnect_sessions()
    load_session_map()
    local base_url = M.opts.opencode.base_url
    if not base_url then return end
    -- Resubscribe and refresh the header + token totals for persisted sessions.
    for address, info in pairs(_session_map) do
      ensure_subscribe(base_url, info.dir)
      M.refresh_session_info(address)
    end
    -- Hydrate only the node in view (others hydrate lazily on visit) so the
    -- server becoming ready after a restart fills the current buffer. Avoids a
    -- burst of blocking message fetches for every persisted session.
    local cur = M.state.current_id and M.state.buffers[M.state.current_id]
    if cur and _session_map[cur.address] then
      local info = _session_map[cur.address]
      hydrate(base_url, info.id, info.dir, cur.address)
    end
    -- Create sessions for any markers visited before the server was ready.
    local pending = _pending
    _pending = {}
    for address in pairs(pending) do
      if not _session_map[address] then
        M.ensure_session(address)
      end
    end
  end

  ---Fetch the opencode session summary and write it into the node buffer header.
  ---Git context (commits, changed files) will be requested via LLM prompts in future.
  local function fetch_session_info(address)
    local base_url = M.opts.opencode.base_url
    local session_info = _session_map[address]
    if not (base_url and session_info and session_info.id) then return end

    opencode.get_session(base_url, session_info.id, function(data, err)
      if err or not data then return end
      local info = vim.tbl_extend("force", M._header_cache[address] or {}, {})
      local title = data.summary or data.title
      if type(title) == "string" and title ~= "" then
        info.summary = title
        if M.maybe_populate_summary then
          M.maybe_populate_summary(address, title)
        end
      end
      M._header_cache[address] = info
      -- session.tokens is cumulative → drive the tree ghost's running totals.
      local tk = data.tokens
      vim.schedule(function()
        if M.update_header then M.update_header(address, info) end
        if type(tk) == "table" and M.set_totals then
          -- Fold the just-finished turn into the total (unless still mid-turn),
          -- so the live current-turn count isn't double-added on top of it.
          if _status[address] ~= "busy" then M._usage[address] = nil end
          M.set_totals(address, tk.input or 0, tk.output or 0)
        end
      end)
    end)
  end

  ---Debounced: coalesce bursts of refreshes for the same address into one fetch
  ---(reconnect + show_node + the timer used to fire ~8 blocking GETs at once).
  function M.refresh_session_info(address)
    if not address then return end
    local uv = vim.uv or vim.loop
    local co = _info_coalesce[address]
    if not co then co = { last_call = 0, count = 0, last_logged = 0 } _info_coalesce[address] = co end
    co.count = co.count + 1
    co.last_call = uv.now()
    local t = _info_timers[address]
    if t then pcall(function() t:stop(); t:close() end) end
    t = uv.new_timer()
    _info_timers[address] = t
    t:start(250, 0, vim.schedule_wrap(function()
      pcall(function() t:stop(); t:close() end)
      if _info_timers[address] == t then _info_timers[address] = nil end
      local c = _info_coalesce[address]
      _info_coalesce[address] = nil
      if c and c.count > 1 then
        log.append("refresh_session_info", address .. " coalesced " .. c.count .. " calls → 1 fetch")
      else
        log.append("refresh_session_info", address .. " fetch")
      end
      fetch_session_info(address)
    end))
  end

  -- ── lifecycle cleanup ─────────────────────────────────────────────────

  ---Stop all SSE subscriptions, timers (debounce + spinner), and kill opencode serve.
  function M.cleanup()
    for _, cancel in pairs(_subscribers) do pcall(cancel) end
    _subscribers = {}
    if M._spin then M._spin.addrs = {} end
    for _, t in pairs(_info_timers) do
      pcall(function() t:stop(); t:close() end)
    end
    _info_timers = {}
    _info_coalesce = {}
    opencode.reset()
  end

  -- ── compact (opencode summarize) ──────────────────────────────────────
  ---Ask opencode to compact/summarize the focused node's session. The buffer
  ---resyncs automatically when the compaction turn reaches idle.
  function M.compact()
    local address = M.target_address()
    load_session_map()
    local info = address and _session_map[address]
    local base_url = M.opts.opencode.base_url
    if not (info and info.id and base_url) then
      return vim.notify("BandLeader: no opencode session to compact", vim.log.levels.WARN)
    end
    -- summarize needs the provider + model to run the compaction with; read them
    -- off the session (set from its last prompt).
    opencode.get_session(base_url, info.id, function(data)
      local model = (data and data.model) or {}
      local provider, model_id = model.providerID, model.id or M.opts.opencode.model
      if not provider then
        log.append("compact", "no provider/model on session — send a prompt first")
        return vim.notify("BandLeader: can't compact yet — session has no model (send a prompt first)",
          vim.log.levels.WARN)
      end
      log.append("compact", "summarize " .. address .. " provider=" .. provider .. " model=" .. tostring(model_id))
      opencode.summarize(base_url, info.id, info.dir, provider, model_id)
      _compacting[address] = true
      vim.notify("BandLeader: compaction requested — buffer refreshes when it completes (or " ..
        "<localleader>blh to resync)", vim.log.levels.INFO)
    end)
  end
end
