-- Conductor request pipeline: assemble a prompt (skill, or hook/action override),
-- run it (streaming chat or the agentic tool loop), and apply the reply via a
-- named applier. Plus the permission gate, providers, context assembly, actions.
-- Attached to M by init.lua AFTER ui (so M.api / M.cursor_marker exist).
local llm = require("conductor.llm")
local tools = require("conductor.tools")
local permissions = require("conductor.permissions")
local paths = require("conductor.paths")
local shell = require("conductor.shell")

return function(M)
  ---Build an OpenAI function-call spec.
  local function function_spec(name, description, params)
    return { type = "function", ["function"] = { name = name, description = description, parameters = params } }
  end

  ---Resolve a skill name to a prompt file, searching the config's skill dirs.
  function M.resolve_skill(name, config)
    if name:find("/") or name:match("%.md$") then
      return paths.resolve(name, config.dir)
    end
    local dirs = { vim.fs.joinpath(config.dir, "skills") }
    for _, skill_dir in ipairs(config.global.skills or {}) do
      dirs[#dirs + 1] = vim.fn.expand(skill_dir)
    end
    for _, dir in ipairs(dirs) do
      local path = vim.fs.joinpath(dir, name .. ".md")
      if vim.fn.filereadable(path) == 1 then
        return path
      end
    end
    return nil
  end

  ---The instructions sent as the system prompt: most-specific wins —
  ---agent override → repo override → global default. Empty list inherits.
  local function effective_instructions(n)
    local agent = n.agent_config and n.agent_config.instructions
    if agent and #agent > 0 then
      return agent
    end
    local repo = n.repo_config and n.repo_config.instructions
    if repo and #repo > 0 then
      return repo
    end
    return M.state.config.global.instructions or {}
  end

  ---The node a send targets: the focused chat buffer, else the marker at the cursor.
  local function target_address()
    local buf = vim.api.nvim_get_current_buf()
    for _, entry in pairs(M.state.buffers) do
      if entry.buf == buf then
        return entry.address
      end
    end
    local address, id = M.cursor_marker()
    if address then
      M.state.ids[address] = id
    end
    return address
  end

  -- Built-in appliers, registered through the public M.define (same path users use).
  M.define("replace_buffer", function(req, api, text)
    api.set(req.address, text)
  end)
  M.define("append_buffer", function(req, api, text)
    api.append(req.address, "--- assistant ---\n" .. text .. "\n")
  end)
  M.define("prepend_buffer", function(req, api, text)
    api.prepend(req.address, text .. "\n")
  end)

  ---Run a tool through the permission policy: banned → refuse, ask → prompt,
  ---approved → run. Returns the result string fed back to the model.
  function M.gate(name, input, cwd)
    local config = M.state.config
    local script = tools.resolve(name, config)
    if not script then
      return "[tool not found: " .. tostring(name) .. "]"
    end
    local op = name .. (input ~= "" and (" " .. tostring(input)) or "")
    local verdict = M.session_approved[op] and "approved" or permissions.classify(name, input, config.permissions)
    if verdict == "banned" then
      return "[blocked: '" .. op .. "' is a banned operation]"
    elseif verdict == "ask" then
      local choice = M.confirm(op)
      if choice == "always" then
        M.session_approved[op] = true
      elseif choice ~= "yes" then
        return "[denied by user: '" .. op .. "']"
      end
    end
    return tools.run(script, input, cwd, config.permissions)
  end

  ---Run a context provider's `gather` command in cwd; return its raw output.
  ---(Config-authored, so not permission-gated — providers should be read-only.)
  function M.run_provider(name, cwd)
    local provider = (M.state.config.providers or {})[name]
    if not (provider and provider.gather) then
      return "[unknown provider: " .. tostring(name) .. "]"
    end
    return shell.run({ "bash", "-c", provider.gather }, { cwd = cwd })
  end

  ---Run a request against a node. opts.intent tags it for hooks; opts.action runs
  ---a declarative action. A hook/action may set req.system/req.prompt (overriding
  ---skill assembly), req.use_tools, req.apply. The core does no feature-specific work.
  function M.request(address, opts)
    opts = opts or {}
    if not (M.state.config and address) then
      return vim.notify("Conductor: build the doc / put the cursor on a [split <id>] line", vim.log.levels.WARN)
    end
    local n = M.resolve_node(address)
    -- Agentless nodes (e.g. a top-level "Vim_Config" context with a chat split,
    -- not a repo/phase) are fine: no phase skills/tools, cwd defaults to Neovim's,
    -- system falls back to global instructions. Context comes from {{file:}}/{{skill:}}.
    local agent = n.agent_config or {}

    local req = {
      address = address,
      intent = opts.intent,
      repo = n.repo,
      worktree = n.worktree,
      phase = n.phase,
      node = n.node,
      cwd = n.cwd,
      skills = agent.skills or {},
      tools = agent.tools or {},
      input = table.concat(M.api.get(address), "\n"),
      use_skill = true,
      use_tools = true,
      apply = "append",
    }
    for _, hook in ipairs(M.hooks.before_send) do
      hook(req, M.api)
    end

    -- Declarative action: instruction → system, buffer → user message, reply
    -- handled by the named applier function (no feature-specific core code).
    local action = opts.action and (M.opts.actions or {})[opts.action]
    if action then
      req.system = action.instruction or req.system
      req.prompt = req.prompt or req.input
      req.use_skill = false
      req.use_tools = action.tools == true
      req.apply = action.apply or "replace_buffer"
    end

    -- An explicit caller-supplied prompt (e.g. compose's expanded template) wins.
    if opts.prompt then
      req.prompt = opts.prompt
    end
    if opts.system then
      req.system = opts.system
    end

    -- System prompt: an explicit action/opts `system` wins; otherwise the
    -- effective instructions (agent > repo > global), filled with context. Always
    -- sent as the system role — never written to the chat pane.
    local system = req.system
    if not system then
      system = (llm.assemble({ instructions = effective_instructions(n), context = req }))
    end
    system = system or ""

    -- Prompt: an explicit caller prompt (compose's expanded template) wins; else
    -- assemble it from the phase's skill files.
    local prompt = req.prompt
    if not prompt then
      local prompt_files = {}
      if req.use_skill then
        for _, name in ipairs(req.skills or {}) do
          local resolved = M.resolve_skill(name, M.state.config)
          if resolved then
            prompt_files[#prompt_files + 1] = resolved
          end
        end
      end
      prompt = select(2, llm.assemble({ prompt_files = prompt_files, context = req }))
    end

    -- Reply applier: a registered M.fn (accumulate the full reply, then apply it
    -- once — the node is untouched until success, so it's inherently safe) or the
    -- default live "append" stream into the node.
    local applier = M.fn[req.apply]
    vim.notify("Conductor: " .. (opts.action or req.intent or "send") .. " " .. address .. " → " .. M.opts.adapter)

    local collected = {}
    local call = {
      base_url = M.opts.base_url,
      model = M.opts.model,
      api_key = M.opts.api_key,
      think = M.opts.think,
      max_tokens = M.opts.max_tokens,
      on_stats = function(stats)
        M.set_stats(address, stats)
      end,
    }
    if applier then
      call.on_chunk = function(text)
        collected[#collected + 1] = text
      end
      call.on_done = function(err)
        if err then
          return vim.notify("Conductor: " .. (opts.action or "request") .. " failed (" .. err .. ")", vim.log.levels.WARN)
        end
        applier(req, M.api, vim.trim(table.concat(collected)))
        if opts.on_sent then
          opts.on_sent(address)
        end
      end
    else
      M.api.append_text(address, "--- assistant ---\n")
      call.on_chunk = function(text)
        M.api.append_text(address, text)
      end
      call.on_done = function(err)
        M.api.append_text(address, err and ("\n[error: " .. err .. "]") or "\n")
        if not err and opts.on_sent then
          opts.on_sent(address)
        end
      end
    end

    -- LLM-callable capabilities for this phase: each name resolves to a bash TOOL
    -- (parameterized, stdin, gated) or a context PROVIDER (fixed fetch). The model
    -- only sees names + descriptions and picks; we route.
    local specs, dispatch = {}, {}
    if req.use_tools then
      for _, name in ipairs(req.tools or {}) do
        local script = tools.resolve(name, M.state.config)
        local provider = (M.state.config.providers or {})[name]
        if script then
          specs[#specs + 1] = function_spec(
            name,
            tools.describe(script) or ("Run the " .. name .. " tool. `input` is its argument string."),
            { type = "object", properties = { input = { type = "string" } }, required = { "input" } }
          )
          dispatch[name] = function(arg)
            return M.gate(name, arg, req.cwd)
          end
        elseif provider then
          specs[#specs + 1] = function_spec(
            name,
            provider.description or provider.summarize or ("Fetch context: " .. name),
            { type = "object", properties = {} }
          )
          dispatch[name] = function()
            return M.run_provider(name, req.cwd)
          end
        end
      end
    end

    if #specs > 0 and M.opts.adapter == "openai" then
      call.messages = {}
      if system ~= "" then
        call.messages[#call.messages + 1] = { role = "system", content = system }
      end
      call.messages[#call.messages + 1] = { role = "user", content = prompt }
      call.tool_specs = specs
      call.execute_tool = function(name, arg)
        local fn = dispatch[name]
        return fn and fn(arg) or ("[unknown capability: " .. tostring(name) .. "]")
      end
      llm.run_loop(call)
    else
      call.adapter = M.opts.adapter
      call.system = system
      call.prompt = prompt
      llm.send(call)
    end
  end

  ---Send the focused node's prompt (normal chat).
  function M.send()
    M.flush_all()
    M.request(target_address(), {})
  end

  local CTX_START, CTX_END = "<!-- conductor:context -->", "<!-- /conductor:context -->"

  ---Assemble the focused phase's baseline context: run each provider's `gather`
  ---in the worktree cwd, then one principal-engineer summarize pass composes a
  ---terse `## Context` block, prepended to the node.
  function M.assemble_context(address)
    address = address or target_address()
    if not (M.state.config and address) then
      return vim.notify("Conductor: build the doc / select a node", vim.log.levels.WARN)
    end
    local n = M.resolve_node(address)
    local provider_names = n.agent_config and n.agent_config.context or {}
    if #provider_names == 0 then
      return vim.notify("Conductor: no context providers for phase '" .. tostring(n.phase) .. "'", vim.log.levels.WARN)
    end

    local sections, count = {}, 0
    for _, name in ipairs(provider_names) do
      local provider = (M.state.config.providers or {})[name]
      if provider and provider.gather then
        vim.list_extend(sections, {
          "### " .. name,
          "Instruction: " .. (provider.summarize or "Include the key lines verbatim; terse."),
          "Raw output:",
          M.run_provider(name, n.cwd),
          "",
        })
        count = count + 1
      end
    end
    if count == 0 then
      return vim.notify("Conductor: no providers resolved", vim.log.levels.WARN)
    end

    local system = "You assemble a terse, principal-engineer context briefing. For each section, follow its "
      .. "Instruction exactly using its Raw output. Be terse: one line where possible, signatures as stubs, "
      .. "filenames without paths, no fluff. Output ONLY the sections, each under a short '## Title' header, in order."
    local user = "Assemble the context from these sections:\n\n" .. table.concat(sections, "\n")

    vim.notify("Conductor: assembling context for " .. address .. " …")
    llm.complete({
      base_url = M.opts.base_url,
      model = M.opts.model,
      api_key = M.opts.api_key,
      think = false,
      max_tokens = 900,
      messages = { { role = "system", content = system }, { role = "user", content = user } },
    }, function(result, err)
      if err then
        return vim.notify("Conductor: context failed (" .. err .. ")", vim.log.levels.WARN)
      end
      local body = (result.message and type(result.message.content) == "string") and result.message.content or ""
      local header = "## Context — " .. n.phase .. " · " .. n.repo .. "/" .. n.worktree .. "  (auto)\n\n"
      M.api.prepend_region(address, CTX_START, CTX_END, vim.trim(header .. body))
    end)
  end

  ---Invoke a named action (from M.opts.actions) on the focused node.
  function M.run_action(name, address)
    M.flush_all()
    address = address or target_address()
    if not (M.opts.actions or {})[name] then
      return vim.notify("Conductor: unknown action '" .. tostring(name) .. "'", vim.log.levels.WARN)
    end
    M.request(address, { action = name })
  end

  ---Compact text in the current buffer: a visual range `[line1, line2]`, or the
  ---whole buffer when no range is given. The compacted reply replaces those lines.
  ---Reuses the `compact` action's instruction as the system prompt.
  function M.compact(line1, line2)
    local bufnr = vim.api.nvim_get_current_buf()
    local total = vim.api.nvim_buf_line_count(bufnr)
    local first = line1 or 1
    local last = line2 or total
    local source = vim.api.nvim_buf_get_lines(bufnr, first - 1, last, false)
    if vim.trim(table.concat(source, "\n")) == "" then
      return vim.notify("Conductor: nothing to compact", vim.log.levels.WARN)
    end
    local action = (M.opts.actions or {}).compact or {}
    local system = action.instruction
      or "You compact a working note. Preserve every decision, the current plan, agreed points, and open "
        .. "questions; drop the chatter. Output ONLY the compacted note — no preamble."

    vim.notify("Conductor: compacting " .. (line1 and ("lines " .. first .. "-" .. last) or "the whole buffer") .. " …")
    llm.complete({
      base_url = M.opts.base_url,
      model = M.opts.model,
      api_key = M.opts.api_key,
      think = false,
      max_tokens = M.opts.max_tokens,
      messages = { { role = "system", content = system }, { role = "user", content = table.concat(source, "\n") } },
    }, function(result, err)
      if err then
        return vim.notify("Conductor: compact failed (" .. err .. ")", vim.log.levels.WARN)
      end
      local body = (result.message and type(result.message.content) == "string") and result.message.content or ""
      if not vim.api.nvim_buf_is_valid(bufnr) then
        return
      end
      vim.api.nvim_buf_set_lines(bufnr, first - 1, last, false, vim.split(vim.trim(body), "\n", { plain = true }))
    end)
  end

  ---Create the git worktree for the worktree line under the tree cursor. The
  ---worktree name is a branch: if it exists (local or remote) it's checked out at
  ---`<root>/<name>`; otherwise a new branch is created off origin/main (fetched
  ---first). The worktree dir IS the node cwd. Confirmed before mutating the repo.
  function M.create_worktree()
    local repo, worktree = M.worktree_at_cursor()
    if not (repo and worktree) then
      return vim.notify("Conductor: put the cursor on a worktree line", vim.log.levels.WARN)
    end
    local repo_config = M.state.config and M.state.config.repos[repo]
    if not (repo_config and repo_config.root) then
      return vim.notify("Conductor: unknown repo '" .. tostring(repo) .. "'", vim.log.levels.WARN)
    end
    local root = repo_config.root
    local path = vim.fs.joinpath(root, worktree)
    if vim.fn.isdirectory(root) == 0 then
      return vim.notify("Conductor: repo root not found: " .. root, vim.log.levels.ERROR)
    end

    -- The git repo/worktree to run commands from. `root` may be a CONTAINER of
    -- sibling worktrees (e.g. ~/ydev/ypf holding main/, origin/, branches…), so
    -- prefer an explicit `git:`, else root if it's itself a repo, else a child
    -- worktree (.git file/dir) or bare repo (main/origin/master first).
    local function is_git(dir)
      if vim.fn.isdirectory(dir) == 0 then
        return false
      end
      if vim.fn.isdirectory(dir .. "/.git") == 1 or vim.fn.filereadable(dir .. "/.git") == 1 then
        return true
      end
      local bare = vim.trim(vim.fn.system({ "git", "-C", dir, "rev-parse", "--is-bare-repository" }))
      return vim.v.shell_error == 0 and bare == "true"
    end
    local anchor = repo_config.git
    if not anchor then
      if is_git(root) then
        anchor = root
      else
        for _, name in ipairs({ "main", "origin", "master" }) do
          if is_git(vim.fs.joinpath(root, name)) then
            anchor = vim.fs.joinpath(root, name)
            break
          end
        end
        for _, name in ipairs(anchor and {} or vim.fn.readdir(root)) do
          if is_git(vim.fs.joinpath(root, name)) then
            anchor = vim.fs.joinpath(root, name)
            break
          end
        end
      end
    end
    if not anchor then
      return vim.notify(
        "Conductor: no git repo found under " .. root .. " — set the repo's `git:` to a worktree or bare dir",
        vim.log.levels.ERROR
      )
    end

    local function git(args)
      local out = vim.fn.system(vim.list_extend({ "git", "-C", anchor }, args))
      return vim.v.shell_error, out
    end
    local function ref_exists(ref)
      return (git({ "show-ref", "--verify", "--quiet", ref })) == 0
    end
    -- A linked worktree has a `.git` *file* (a plain subdir of root does not — so
    -- this distinguishes a real worktree from any nested directory).
    if vim.fn.isdirectory(path) == 1 then
      if vim.fn.filereadable(vim.fs.joinpath(path, ".git")) == 1 then
        return vim.notify("Conductor: '" .. worktree .. "' is already a worktree", vim.log.levels.INFO)
      end
      if #vim.fn.readdir(path) > 0 then
        return vim.notify("Conductor: " .. path .. " exists and isn't a worktree — remove it first", vim.log.levels.ERROR)
      end
    end

    local choice = M.confirm("git worktree add  " .. path .. "   (branch '" .. worktree .. "')")
    if choice ~= "yes" and choice ~= "always" then
      return
    end

    -- A leftover empty dir (e.g. from an older build) blocks `worktree add`.
    if vim.fn.isdirectory(path) == 1 then
      vim.fn.delete(path, "d")
    end

    vim.notify("Conductor: fetching + creating worktree '" .. worktree .. "' …")
    git({ "fetch", "--all", "--quiet" }) -- best effort

    local code, out
    if ref_exists("refs/heads/" .. worktree) or ref_exists("refs/remotes/origin/" .. worktree) then
      code, out = git({ "worktree", "add", path, worktree }) -- existing branch (git DWIMs remote tracking)
    else
      local base = "HEAD"
      for _, candidate in ipairs({ "origin/main", "origin/master", "main", "master" }) do
        local ref = candidate:match("^origin/") and ("refs/remotes/" .. candidate) or ("refs/heads/" .. candidate)
        if ref_exists(ref) then
          base = candidate
          break
        end
      end
      code, out = git({ "worktree", "add", "-b", worktree, path, base }) -- new branch off base
    end
    if code ~= 0 then
      return vim.notify("Conductor: worktree add failed —\n" .. out, vim.log.levels.ERROR)
    end
    vim.notify("Conductor: worktree '" .. worktree .. "' ready at " .. path)
    M.sync()
  end
end
