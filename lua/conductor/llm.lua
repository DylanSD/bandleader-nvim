-- LLM interaction: assemble a prompt from skill/instruction files + context,
-- then stream a response through a swappable adapter. Adapters receive
-- { system, prompt, model, base_url, api_key, think, max_tokens,
--   on_chunk(text), on_done(err?) }.
--
-- Default adapter is `openai`, a generic OpenAI-compatible client (llama.cpp
-- server, oMLX, mlx_lm.server, LM Studio, Ollama /v1). Reasoning models emit
-- `reasoning_content` (thinking) before `content` (answer); the openai adapter
-- streams both, wrapping the thinking in a <thinking>…</thinking> block, and
-- can disable thinking via `think = false`.
local M = {}

M.opts = {
  adapter = "openai",
  base_url = "https://llm.londonary.com/v1",
  model = "local-model", -- llama.cpp ignores this and serves its loaded model
  think = false,
  max_tokens = 1024,
}

local function read_file(path)
  local handle = io.open(vim.fn.expand(path), "r")
  if not handle then
    return nil
  end
  local text = handle:read("*a")
  handle:close()
  return text
end

---Substitute ${var} placeholders from a context table (lists join with ", ").
local function fill(text, context)
  return (text:gsub("%${([%w_]+)}", function(key)
    local value = context[key]
    if type(value) == "table" then
      return table.concat(value, ", ")
    end
    return value ~= nil and tostring(value) or ""
  end))
end

---Build (system, prompt) from instruction + prompt files and a context table.
---@param opts { instructions: string[], prompt_files: string[], context: table }
---@return string system, string prompt
function M.assemble(opts)
  local function concat_files(paths)
    local parts = {}
    for _, path in ipairs(paths or {}) do
      local text = read_file(path)
      if text then
        parts[#parts + 1] = vim.trim(text)
      end
    end
    return table.concat(parts, "\n\n")
  end
  local system = fill(concat_files(opts.instructions), opts.context)
  local prompt = fill(concat_files(opts.prompt_files), opts.context)
  return system, prompt
end

---Run a streaming curl request, splitting SSE `data:` lines and handing each
---decoded event to `on_event`. Calls request.on_done at the end.
local function stream(curl_args, on_event, request)
  local pending = ""
  vim.system(curl_args, {
    stdout = function(_, data)
      if not data then
        return
      end
      pending = pending .. data
      while true do
        local newline = pending:find("\n")
        if not newline then
          break
        end
        local line = pending:sub(1, newline - 1)
        pending = pending:sub(newline + 1)
        local json = line:match("^data: (.+)$")
        if json and json ~= "[DONE]" then
          local ok, event = pcall(vim.json.decode, json)
          if ok then
            vim.schedule(function()
              on_event(event)
            end)
          end
        end
      end
    end,
  }, function(result)
    vim.schedule(function()
      if result.code ~= 0 then
        request.on_done("server error (curl " .. result.code .. ") — is the LLM server running?")
      else
        request.on_done()
      end
    end)
  end)
end

local function messages_of(request)
  local messages = {}
  if request.system and request.system ~= "" then
    messages[#messages + 1] = { role = "system", content = request.system }
  end
  messages[#messages + 1] = { role = "user", content = request.prompt }
  return messages
end

M.adapters = {}

-- Offline, deterministic adapter for tests and dry runs.
function M.adapters.mock(request)
  vim.schedule(function()
    request.on_chunk("(mock) system " .. #request.system .. " chars, prompt " .. #request.prompt .. " chars\n")
    request.on_chunk("echo> " .. request.prompt:gsub("%s+", " "):sub(1, 80) .. "\n")
    request.on_done()
  end)
end

-- Generic OpenAI-compatible client. Streams `content` and, for reasoning
-- models, `reasoning_content` wrapped in a <thinking> block.
function M.adapters.openai(request)
  local think = request.think
  if think == nil then
    think = M.opts.think
  end
  local body = {
    model = request.model or M.opts.model,
    stream = true,
    max_tokens = request.max_tokens or M.opts.max_tokens,
    stream_options = { include_usage = true },
    messages = messages_of(request),
  }
  if not think then
    body.chat_template_kwargs = { enable_thinking = false }
  end
  local args = { "curl", "-sN", (request.base_url or M.opts.base_url) .. "/chat/completions", "-H", "content-type: application/json" }
  if request.api_key and request.api_key ~= "" then
    vim.list_extend(args, { "-H", "authorization: Bearer " .. request.api_key })
  end
  vim.list_extend(args, { "-d", vim.json.encode(body) })

  local uv = vim.uv or vim.loop
  local in_thinking, answered = false, false
  local sent, recv, start_ns = nil, 0, nil
  local function report(tps)
    if request.on_stats then
      request.on_stats({ sent = sent, recv = recv, tps = tps })
    end
  end
  stream(args, function(event)
    local delta = event.choices and event.choices[1] and event.choices[1].delta
    if delta then
      if type(delta.reasoning_content) == "string" and delta.reasoning_content ~= "" then
        if not in_thinking then
          request.on_chunk("<thinking>\n")
          in_thinking = true
        end
        request.on_chunk(delta.reasoning_content)
      end
      if type(delta.content) == "string" and delta.content ~= "" then
        if in_thinking and not answered then
          request.on_chunk("\n</thinking>\n\n")
        end
        answered = true
        request.on_chunk(delta.content)
        start_ns = start_ns or uv.hrtime()
        recv = recv + 1 -- one content delta ≈ one token (live estimate)
        local secs = (uv.hrtime() - start_ns) / 1e9
        report(secs > 0 and recv / secs or nil)
      end
    end
    if event.usage then -- authoritative totals (final chunk)
      sent = event.usage.prompt_tokens
      recv = event.usage.completion_tokens or recv
    end
    if event.timings and event.timings.predicted_per_second then
      report(event.timings.predicted_per_second)
    end
  end, request)
end

-- Anthropic Messages API (for hosted Claude, when configured).
function M.adapters.anthropic(request)
  local key = request.api_key or vim.env.ANTHROPIC_API_KEY
  if not key or key == "" then
    return vim.schedule(function()
      request.on_done("ANTHROPIC_API_KEY not set")
    end)
  end
  local body = vim.json.encode({
    model = request.model or M.opts.model,
    max_tokens = request.max_tokens or M.opts.max_tokens,
    stream = true,
    system = request.system,
    messages = { { role = "user", content = request.prompt } },
  })
  local args = {
    "curl", "-sN", (request.base_url or "https://api.anthropic.com/v1") .. "/messages",
    "-H", "content-type: application/json",
    "-H", "x-api-key: " .. key,
    "-H", "anthropic-version: 2023-06-01",
    "-d", body,
  }
  stream(args, function(event)
    if event.type == "content_block_delta" and event.delta and type(event.delta.text) == "string" then
      request.on_chunk(event.delta.text)
    end
  end, request)
end

function M.send(request)
  local adapter = M.adapters[request.adapter or M.opts.adapter] or M.adapters.mock
  adapter(request)
end

-- ── Agentic tool loop (OpenAI-compatible function calling) ──────────────────

---One non-streaming completion. callback({ message, usage, timings }) or callback(nil, err).
function M.complete(request, callback)
  local think = request.think
  if think == nil then
    think = M.opts.think
  end
  local body = {
    model = request.model or M.opts.model,
    stream = false,
    max_tokens = request.max_tokens or M.opts.max_tokens,
    messages = request.messages,
  }
  if request.tools and #request.tools > 0 then
    body.tools = request.tools
    body.tool_choice = "auto"
  end
  if not think then
    body.chat_template_kwargs = { enable_thinking = false }
  end
  local args = { "curl", "-s", (request.base_url or M.opts.base_url) .. "/chat/completions", "-H", "content-type: application/json" }
  if request.api_key and request.api_key ~= "" then
    vim.list_extend(args, { "-H", "authorization: Bearer " .. request.api_key })
  end
  vim.list_extend(args, { "-d", vim.json.encode(body) })
  vim.system(args, { text = true }, function(result)
    vim.schedule(function()
      if result.code ~= 0 then
        return callback(nil, "server error (curl " .. result.code .. ")")
      end
      local ok, data = pcall(vim.json.decode, result.stdout or "")
      if not (ok and data.choices and data.choices[1]) then
        return callback(nil, "bad response: " .. ((result.stdout or ""):gsub("%s+", " "):sub(1, 200)))
      end
      callback({ message = data.choices[1].message, usage = data.usage, timings = data.timings })
    end)
  end)
end

---Run the agentic loop: complete → execute any tool_calls → feed results back →
---repeat until the model answers with no tool calls. request adds:
---  tool_specs, execute_tool(name, input) -> output, max_iterations.
function M.run_loop(request)
  local messages = request.messages
  local sent, recv, iterations = 0, 0, 0

  local function step()
    iterations = iterations + 1
    if iterations > (request.max_iterations or 8) then
      request.on_chunk("\n[stopped: max tool iterations]\n")
      return request.on_done()
    end
    M.complete({
      base_url = request.base_url,
      model = request.model,
      api_key = request.api_key,
      think = request.think,
      max_tokens = request.max_tokens,
      messages = messages,
      tools = request.tool_specs,
    }, function(result, err)
      if err then
        request.on_chunk("\n[error: " .. err .. "]\n")
        return request.on_done(err)
      end
      if result.usage then
        sent = result.usage.prompt_tokens or sent
        recv = recv + (result.usage.completion_tokens or 0)
      end
      if request.on_stats then
        request.on_stats({ sent = sent, recv = recv, tps = result.timings and result.timings.predicted_per_second })
      end
      local message = result.message
      local calls = message.tool_calls
      if type(calls) == "table" and #calls > 0 then
        messages[#messages + 1] = {
          role = "assistant",
          content = type(message.content) == "string" and message.content or nil,
          tool_calls = calls,
        }
        for _, call in ipairs(calls) do
          local fn = call["function"] or {}
          local ok, parsed = pcall(vim.json.decode, fn.arguments or "{}")
          local input = (ok and type(parsed) == "table" and type(parsed.input) == "string") and parsed.input or (fn.arguments or "")
          request.on_chunk("\n→ " .. (fn.name or "?") .. "  " .. tostring(input):gsub("%s+", " "):sub(1, 80) .. "\n")
          local output = request.execute_tool(fn.name, input)
          request.on_chunk(output .. "\n")
          messages[#messages + 1] = { role = "tool", tool_call_id = call.id, content = output }
        end
        step()
      else
        if type(message.content) == "string" and message.content ~= "" then
          request.on_chunk(message.content)
        end
        request.on_done()
      end
    end)
  end

  step()
end

return M
