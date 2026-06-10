-- Opencode transport layer: HTTP helpers + SSE subscription + serve lifecycle.
-- Mirrors the streaming style of the old llm.lua (curl via vim.system).

local log = require("bandleader.log")
local M = {}

local HTTP_TIMEOUT = 10000 -- ms for HTTP helpers
local SSE_RECONNECT_MS = 2000 -- backoff on reconnect

-- ── common state ────────────────────────────────────────────────────────────

M.state = {
  server_pid = nil,
  server_url = nil, -- base_url from serve call
}

-- ── serve lifecycle ─────────────────────────────────────────────────────────

---Connect to an existing opencode server or spawn a new one.
---Strategy: try the configured port (or opencode's default 4096) first;
---if something responds, reuse it. Otherwise pick a free port and spawn.
---opts: the M.opts.opencode table from init.lua.
function M.serve(state, opts)
  opts = opts or {}
  if state.served then
    return state.server_url
  end
  -- If caller already knows the URL, use it directly.
  if opts.base_url then
    state.server_url = opts.base_url
    state.served = true
    vim.schedule(function()
      if opts.on_ready then opts.on_ready(opts.base_url) end
    end)
    return state.server_url
  end

  local cmd = opts.cmd or "opencode"
  local host = opts.host or "127.0.0.1"
  local cwd = opts.cwd and vim.fn.expand(opts.cwd) or nil

  local function notify_ready(found_url)
    if state.served then return end
    state.server_url = found_url
    state.served = true
    log.append("serve", "ready → " .. found_url)
    vim.schedule(function()
      if opts.on_ready then opts.on_ready(found_url) end
    end)
  end

  local function spawn(port)
    local uv = vim.uv or vim.loop
    local stdout_lines = {}
    local timer = uv.new_timer()
    state.server_pid = vim.system({
      cmd, "serve", "--hostname", host, "--port", tostring(port),
    }, {
      cwd = cwd,
      stdout = function(_, data)
        if not data then return end
        for line in data:gmatch("[^\n]+") do
          stdout_lines[#stdout_lines + 1] = line
          local found = line:match("http://[%d%.]+:%d+")
          if found then notify_ready(found) end
        end
      end,
    }, function(result)
      state.server_pid = nil
      if result.code ~= 0 then
        vim.schedule(function()
          vim.notify("BandLeader: opencode serve exited (code " .. result.code .. "): " ..
            (result.stderr or ""):sub(1, 200), vim.log.levels.WARN)
        end)
      end
    end)
    -- Fallback: after timeout assume the port is ready.
    timer:start(HTTP_TIMEOUT, 0, function()
      local raw = table.concat(stdout_lines, "\n")
      local found = raw:match("http://[%d%.]+:%d+") or ("http://" .. host .. ":" .. port)
      notify_ready(found)
      timer:stop()
      timer:close()
    end)
  end

  -- Try to connect to an already-running instance first.
  -- Check the user-configured port, then opencode's default (4096).
  local probe_ports = {}
  if opts.port then probe_ports[#probe_ports + 1] = opts.port end
  if opts.port ~= 4096 then probe_ports[#probe_ports + 1] = 4096 end

  for _, try_port in ipairs(probe_ports) do
    local probe_url = "http://" .. host .. ":" .. try_port
    log.append("serve", "probing " .. probe_url .. "/session")
    local result = vim.fn.systemlist({
      "curl", "-s", "-m", "1", probe_url .. "/session",
    })
    if vim.v.shell_error == 0 and result and #result > 0 then
      log.append("serve", "connected to existing server at " .. probe_url)
      notify_ready(probe_url)
      return state.server_url
    end
    log.append("serve", "no server at port " .. try_port)
  end

  -- Nothing listening — find a free port and spawn.
  local free_port = opts.port
  if not free_port then
    for try_port = 4096, 4196 do
      local sock = vim.uv.new_tcp()
      local ok = pcall(function() sock:bind(host, try_port) end)
      sock:close()
      if ok then free_port = try_port; break end
    end
  end
  if not free_port then return nil end
  log.append("serve", "spawning opencode on port " .. free_port .. (cwd and (" cwd=" .. cwd) or ""))
  spawn(free_port)
  return state.server_url
end

-- Reset the server (kills the background process).
function M.reset()
  if M.state.server_pid then
    pcall(function()
      M.state.server_pid:kill(9)
    end)
    M.state.server_pid = nil
  end
end

-- ── HTTP helpers (curl via vim.system) ───────────────────────────────────────

local function curl(url, method, body, timeout, tag)
  timeout = timeout or HTTP_TIMEOUT
  -- curl -m is in SECONDS; our timeouts are in ms.
  local args = { "curl", "-s", "-m", tostring(math.max(1, math.floor(timeout / 1000))) }
  if method then
    vim.list_extend(args, { "-X", method })
  end
  vim.list_extend(args, { "-H", "content-type: application/json" })
  if body then
    vim.list_extend(args, { "-d", body })
  end
  -- Print the HTTP status on a trailing line so it can be logged without
  -- polluting the JSON body returned to callers.
  vim.list_extend(args, { "-w", "\n__status__:%{http_code}", url })
  local direction = method and ("http→-" .. tag) or ("http←-" .. tag)
  local resp_direction = "http←-" .. tag
  log.append(direction, (method or "GET") .. " " .. url .. (body and ("\n" .. body:sub(1, 600)) or ""))
  local lines = vim.fn.systemlist(args)
  local status = "?"
  if lines[#lines] and tostring(lines[#lines]):match("^__status__:") then
    status = tostring(lines[#lines]):match(":(%d+)") or "?"
    lines[#lines] = nil
  end
  local resp = table.concat(lines, "\n")
  log.append(resp_direction, "[" .. status .. "] " .. (resp ~= "" and resp:sub(1, 600) or "(empty)"))
  return lines
end

---Create a session. cb(session_table, err).
function M.create_session(base_url, dir, title, cb)
  local url = base_url .. "/session?directory=" .. vim.fn.fnameescape(dir)
  local body = vim.json.encode({ title = title })
  local lines = curl(url, "POST", body, nil, "create_session")
  if not lines or #lines == 0 then
    return cb(nil, "empty response")
  end
  local ok, data = pcall(vim.json.decode, table.concat(lines, "\n"))
  if not ok then
    return cb(nil, "bad JSON: " .. table.concat(lines, "\n"):sub(1, 100))
  end
  cb(data, nil)
end

---Send a prompt to a session asynchronously (fire-and-forget; 204 = success).
---parts: array of {type, text} objects.  agent, model: optional top-level fields.
function M.prompt_async(base_url, session_id, dir, parts, agent, model)
  local url = base_url .. "/session/" .. session_id .. "/prompt_async?directory=" .. vim.fn.fnameescape(dir)
  local body = { parts = parts or { { type = "text", text = "send" } }, stream = true }
  if agent then body.agent = agent end
  -- Don't send model here; opencode uses the session's existing model. Model can only
  -- be changed via summarize (which has provider) or by creating a new session.
  curl(url, "POST", vim.json.encode(body), nil, "prompt_async")
end

---List messages for a session. cb(messages_table, err).
function M.list_messages(base_url, session_id, dir, cb)
  local url = base_url .. "/session/" .. session_id .. "/message?directory=" .. vim.fn.fnameescape(dir)
  local lines = curl(url, "GET", nil, nil, "list_messages")
  if not lines or #lines == 0 then
    return cb(nil, "empty response")
  end
  local ok, data = pcall(vim.json.decode, table.concat(lines, "\n"))
  if not ok then
    return cb(nil, "bad JSON: " .. table.concat(lines, "\n"):sub(1, 100))
  end
  cb(data, nil)
end

---Compact/summarize a session's context (opencode runs its compaction agent).
---Requires the provider + model to summarize with. Fire-and-forget; the session
---emits busy/idle SSE events as it works.
function M.summarize(base_url, session_id, dir, provider, model)
  local url = base_url .. "/session/" .. session_id .. "/summarize?directory=" .. vim.fn.fnameescape(dir)
  curl(url, "POST", vim.json.encode({ providerID = provider, modelID = model }), nil, "summarize")
end

---Fetch a single session by ID. cb(session_table, err).
function M.get_session(base_url, session_id, cb)
  local url = base_url .. "/session/" .. session_id
  local lines = curl(url, "GET", nil, nil, "get_session")
  if not lines or #lines == 0 then return cb(nil, "empty response") end
  local ok, data = pcall(vim.json.decode, table.concat(lines, "\n"))
  if not ok then return cb(nil, "bad JSON") end
  cb(data, nil)
end

---Delete a session (fire-and-forget; best-effort).
function M.delete_session(base_url, session_id)
  local url = base_url .. "/session/" .. session_id
  vim.fn.systemlist({ "curl", "-s", "-X", "DELETE", url })
end

-- ── SSE subscription ────────────────────────────────────────────────────────

---Subscribe to /event for a directory. Returns a cancel function.
---on_event is called per decoded JSON event.
local _subscriptions = {} -- dir -> { handle, on_event }

function M.subscribe(base_url, dir, on_event)
  local escaped_dir = vim.fn.fnameescape(dir)
  local url = base_url .. "/event?directory=" .. escaped_dir

  -- Check if already subscribed for this directory.
  if _subscriptions[dir] then
    _subscriptions[dir].on_event = on_event
    return _subscriptions[dir].cancel
  end

  local uv = vim.uv or vim.loop
  local pending = ""
  local running = true
  local timer = uv.new_timer()
  local reconnect_delay = SSE_RECONNECT_MS
  local max_reconnect = 30000

  local function process_stdout(data)
    if not data or not running then return end
    pending = pending .. data
    while true do
      local newline = pending:find("\n")
      if not newline then return end
      local line = pending:sub(1, newline - 1)
      pending = pending:sub(newline + 1)
      local json = line:match("^data: (.+)$")
      if json and json ~= "[DONE]" then
        local ok, event = pcall(vim.json.decode, json)
        if ok then
          vim.schedule(function()
            if running and on_event then
              -- Per-token delta events would flood the log; skip logging them
              -- (they're still processed below and reflected as "render" lines).
              if event.type ~= "message.part.delta" then
                if event.type == "server.connected" then
                  log.append("connected", json:sub(1, 600))
                elseif event.type ~= "server.heartbeat" then
                  log.append("sse", json:sub(1, 600))
                end
              end
              on_event(event)
            end
          end)
        end
      end
    end
  end

  local function start_stream()
    if not running then return end
    local handle = vim.system({ "curl", "-sN", "-m", "300", url }, {
      stdout = function(_, data)
        process_stdout(data)
      end,
    }, function(result)
      if not running then return end
      if result.code ~= 0 then
        -- Reconnect with backoff.
        timer:start(reconnect_delay, 0, function()
          reconnect_delay = math.min(reconnect_delay * 2, max_reconnect)
          start_stream()
        end)
      end
    end)
    _subscriptions[dir].handle = handle
  end

  _subscriptions[dir] = { handle = nil, on_event = on_event, started = false }
  timer:start(SSE_RECONNECT_MS, 0, function()
    timer:stop()
    start_stream()
  end)

  local cancel = function()
    running = false
    if _subscriptions[dir] and _subscriptions[dir].handle then
      pcall(function()
        _subscriptions[dir].handle:kill(9)
      end)
    end
    timer:stop()
    timer:close()
    _subscriptions[dir] = nil
  end

  return cancel
end

return M
