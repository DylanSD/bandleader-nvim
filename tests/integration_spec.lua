-- Integration-style unit tests: mock opencode's transport + SSE event stream,
-- then drive the real send / stream / compact / hydrate flows end-to-end.
local T = require("tests.harness")
local M = require("bandleader")
local regions = require("bandleader.regions")
local oc = require("bandleader.opencode")

-- ── mock the opencode transport (same module table session.lua captured) ──
local saved = {}
for _, k in ipairs({ "subscribe", "create_session", "get_session", "list_messages", "prompt_async", "summarize" }) do
  saved[k] = oc[k]
end
local calls = { prompt = {}, summarize = {}, create = {} }
local mock_messages = {} -- what list_messages returns (history for hydrate/resync)
local mock_model = { providerID = "llamacpp", id = "qwen3" }

oc.subscribe = function() return function() end end
oc.create_session = function(_, _, title, cb) calls.create[#calls.create + 1] = title; cb({ id = "ses_mock", title = title }, nil) end
oc.get_session = function(_, id, cb) cb({ id = id, model = mock_model }, nil) end
oc.list_messages = function(_, _, _, cb) cb(mock_messages, nil) end
oc.prompt_async = function(_, id, _, parts, agent, model)
  calls.prompt[#calls.prompt + 1] = { id = id, parts = parts, agent = agent, model = model }
end
oc.summarize = function(_, id, _, provider, model)
  calls.summarize[#calls.summarize + 1] = { id = id, provider = provider, model = model }
end

-- The worktree must exist on disk (ensure_session now requires it), so use a real temp dir.
local ROOT = vim.fn.tempname()
local DIR = ROOT .. "/wt"
vim.fn.mkdir(DIR, "p")
M.opts.opencode.base_url = "http://mock"
M.state.config = { repos = { ypf = { name = "ypf", root = ROOT } } }

local SID = "ses_mock"
local function open_node(address, user_text)
  local buf = T.register_node(M, address, { "---", "", "--- user ---", "", user_text or "" })
  vim.api.nvim_set_current_buf(buf)
  M._register_session(address, SID, DIR)
  return buf
end
local function chat(address) return table.concat(M.api.get(address), "\n") end

-- SSE event drivers (shapes match opencode 1.16.2)
local function ev(t, props) M.route_event({ type = t, properties = props }) end
local function busy() ev("session.status", { sessionID = SID, status = { type = "busy" } }) end
local function idle() ev("session.status", { sessionID = SID, status = { type = "idle" } }) end
local function userm(mid) ev("message.updated", { info = { id = mid, role = "user", sessionID = SID } }) end
local function asst(mid, tokens) ev("message.updated", { info = { id = mid, role = "assistant", sessionID = SID, tokens = tokens } }) end
local function delta(pid, mid, d) ev("message.part.delta", { sessionID = SID, messageID = mid, partID = pid, field = "text", delta = d }) end

T.test("send transmits the latest user turn and the live stream renders + meters", function()
  calls.prompt = {}
  local ADDR = "ypf/wt/plan/send"
  open_node(ADDR, "write a fib function")

  M.send()
  T.eq(#calls.prompt, 1, "exactly one prompt sent")
  T.eq(vim.trim(calls.prompt[1].parts[#calls.prompt[1].parts].text), "write a fib function")
  T.eq(calls.prompt[1].agent, "plan") -- phase default

  -- opencode echoes our prompt (must be skipped), then streams the assistant reply
  userm("mu")
  delta("pu", "mu", "write a fib function") -- echo — should NOT be appended
  busy()
  asst("ma", { input = 120, output = 0, cache = { read = 0, write = 0 } })
  delta("pa", "ma", "Here ")
  delta("pa", "ma", "is ")
  delta("pa", "ma", "fib.")
  asst("ma", { input = 120, output = 9, cache = { read = 0, write = 0 } }) -- final usage
  idle()

  local c = chat(ADDR)
  T.ok(c:find("Here is fib%."), "assistant stream rendered: " .. c)
  local _, echoes = c:gsub("write a fib function", "")
  T.eq(echoes, 1, "the prompt echo was skipped (text appears once)")
  local _, users = c:gsub("%-%-%- user %-%-%-", "")
  T.eq(users, 2, "a fresh user turn opened after idle")
  T.eq(M._usage[ADDR].up, 120)
  T.eq(M._usage[ADDR].down, 9)
end)

T.test("compact summarizes with the session's provider/model, then resyncs on idle", function()
  calls.summarize = {}
  local ADDR = "ypf/wt/plan/compact"
  open_node(ADDR, "")

  M.compact()
  T.eq(#calls.summarize, 1, "summarize was requested")
  T.eq(calls.summarize[1].provider, "llamacpp")
  T.eq(calls.summarize[1].model, "qwen3")

  -- opencode runs the compaction; on idle the buffer resyncs from the new history
  mock_messages = {
    { role = "user", parts = { { type = "text", text = "(earlier discussion)" } } },
    { role = "assistant", parts = { { type = "text", text = "Summary: we covered X and Y." } } },
  }
  busy()
  asst("mc")
  delta("pc", "mc", "Summary: we covered X and Y.")
  idle()

  T.ok(chat(ADDR):find("Summary: we covered X and Y%."), "buffer resynced to compacted history")
end)

T.test("ensure_session hydrates an empty buffer from the persisted session (restart)", function()
  -- Real opencode shape: role nested under `info`, parts top-level.
  mock_messages = {
    { info = { role = "user" }, parts = { { type = "text", text = "earlier question" } } },
    { info = { role = "assistant" }, parts = { { type = "text", text = "earlier\nanswer" } } },
  }
  local ADDR = "ypf/wt/plan/restart"
  T.register_node(M, ADDR, { "---", "", "--- user ---", "" }) -- fresh/empty as after a restart
  M._register_session(ADDR, "ses_restart", DIR)

  M.ensure_session(ADDR)

  local lines = M.api.get(ADDR)
  local c = table.concat(lines, "\n")
  T.ok(c:find("earlier question"), "user history hydrated")
  T.ok(c:find("earlier\nanswer"), "multi-line assistant history hydrated + split safely")
  T.eq(lines[1], "--- user ---") -- role read from info (not mislabeled assistant)
end)

T.test("hydrate renders only from the latest compaction summary, dropping stale history", function()
  -- Mirrors opencode's compaction markers: a `compaction` user part + a summary
  -- assistant message (info.summary == true). Everything before is dropped.
  mock_messages = {
    { info = { role = "user" }, parts = { { type = "text", text = "OLD pre-compaction question" } } },
    { info = { role = "assistant" }, parts = { { type = "text", text = "OLD pre-compaction answer" } } },
    { info = { role = "user" }, parts = { { type = "compaction" } } }, -- marker, no text
    { info = { role = "assistant", summary = true }, parts = { { type = "text", text = "SUMMARY of the convo" } } },
    { info = { role = "user" }, parts = { { type = "text", text = "fresh follow-up" } } },
  }
  local ADDR = "ypf/wt/plan/compacted"
  T.register_node(M, ADDR, { "---", "", "--- user ---", "" })
  M._register_session(ADDR, "ses_comp", DIR)

  M.ensure_session(ADDR)

  local c = chat(ADDR)
  T.ok(c:find("SUMMARY of the convo"), "renders the summary")
  T.ok(c:find("fresh follow%-up"), "renders turns after the summary")
  T.ok(not c:find("OLD pre%-compaction"), "drops everything before the latest summary")
end)

T.test("history='full' renders the entire transcript including pre-compaction turns", function()
  mock_messages = {
    { info = { role = "user" }, parts = { { type = "text", text = "OLD pre-compaction question" } } },
    { info = { role = "assistant", summary = true }, parts = { { type = "text", text = "SUMMARY" } } },
    { info = { role = "user" }, parts = { { type = "text", text = "fresh follow-up" } } },
  }
  M.opts.opencode.history = "full"
  local ADDR = "ypf/wt/plan/full"
  T.register_node(M, ADDR, { "---", "", "--- user ---", "" })
  M._register_session(ADDR, "ses_full", DIR)
  M.ensure_session(ADDR)
  local c = chat(ADDR)
  T.ok(c:find("OLD pre%-compaction question"), "full mode keeps pre-compaction history")
  T.ok(c:find("SUMMARY") and c:find("fresh follow%-up"))
  M.opts.opencode.history = "compacted" -- restore default for other tests
end)

local function part_with(call, needle)
  for _, p in ipairs(call.parts) do
    if p.text and p.text:find(needle, 1, true) then return true end
  end
  return false
end

T.test("header context is injected only when it changes (no per-turn duplication)", function()
  calls.prompt = {}
  local ADDR = "ypf/wt/plan/dedup"
  local buf = T.register_node(M, ADDR, {
    "## dedup", "Agent: build", "remember: rate limit is 5rps", "",
    "---", "--- user ---", "", "first question",
  })
  vim.api.nvim_set_current_buf(buf)
  M._register_session(ADDR, SID, DIR)
  M.send() -- first turn → context included
  M.send() -- second turn, header unchanged → context omitted
  T.ok(part_with(calls.prompt[1], "<context>"), "first send carries <context>")
  T.ok(not part_with(calls.prompt[2], "<context>"), "second send omits unchanged <context>")
end)

T.test("queued attachments are sent as file parts, then the queue is cleared", function()
  calls.prompt = {}
  local ADDR = "ypf/wt/plan/attach"
  local buf = T.register_node(M, ADDR, { "---", "", "--- user ---", "", "look at this" })
  vim.api.nvim_set_current_buf(buf)
  M._register_session(ADDR, SID, DIR)
  M._attachments[ADDR] = { M._attach_item("/tmp/diagram.png", "Desktop") }
  M.send()
  local files = 0
  for _, p in ipairs(calls.prompt[1].parts) do if p.type == "file" then files = files + 1 end end
  T.eq(files, 1)
  T.is_nil(M._attachments[ADDR], "queue cleared after sending")
end)

T.test("ensure_session refuses to create a session when the worktree doesn't exist", function()
  calls.create = {}
  -- "missing-wt" worktree was never created on disk (ROOT/missing-wt absent).
  T.is_nil(M.ensure_session("ypf/missing-wt/plan/x"))
  T.eq(#calls.create, 0, "no session should be created without a worktree")
end)

T.test("detach keeps the session link so a re-added marker reconnects (no new session)", function()
  calls.create = {}
  local ADDR = "ypf/wt/plan/reattach"
  open_node(ADDR, "hi") -- registers session ses_mock + buffer; DIR exists
  M.detach_session(ADDR) -- marker removed → buffer torn down, mapping KEPT
  T.register_node(M, ADDR, { "---", "", "--- user ---", "" }) -- marker re-added
  local info = M.ensure_session(ADDR)
  T.ok(info and info.id == SID, "reconnected to the same opencode session")
  T.eq(#calls.create, 0, "no new session created on reconnect")
end)

T.test("prune_sessions forgets orphaned links (no marker) without deleting opencode data", function()
  calls.create = {}
  local ADDR = "ypf/wt/plan/orphan"
  M._register_session(ADDR, "ses_orphan", DIR)
  M.state.ids[ADDR] = nil -- orphaned: link exists but no current marker
  M.prune_sessions()
  -- link gone → ensure_session must create a NEW session (proves the map entry was dropped)
  T.register_node(M, ADDR, { "---", "", "--- user ---", "" })
  M.ensure_session(ADDR)
  T.eq(#calls.create, 1, "orphaned link pruned → fresh session on next ensure")
end)

-- ── restore the real transport so later specs are unaffected ──────────────
for k, v in pairs(saved) do oc[k] = v end
M.opts.opencode.base_url = nil
