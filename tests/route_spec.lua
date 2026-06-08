local T = require("tests.harness")
local M = require("bandleader") -- composes ui + session

M.state.config = { repos = { r = { name = "r", root = "/tmp/r" } } }
local SID = "ses_route_test"
local ADDR = "r/wt/plan/n"

-- Fresh node buffer (divider + an open assistant turn) bound to a session.
local function fresh()
  local buf = T.register_node(M, ADDR, { "---", "", "--- assistant ---", "" })
  M._register_session(ADDR, SID, "/tmp/r/wt")
  return buf
end
local function chat() return table.concat(M.api.get(ADDR), "\n") end

local function msg_updated(id, role)
  M.route_event({ type = "message.updated", properties = { info = { id = id, role = role, sessionID = SID } } })
end
local function part(id, mid, text, with_sid)
  M.route_event({ type = "message.part.updated", properties = {
    part = { id = id, messageID = mid, type = "text", text = text, sessionID = with_sid and SID or nil },
  } })
end
local function delta(pid, mid, d)
  M.route_event({ type = "message.part.delta", properties = {
    sessionID = SID, messageID = mid, partID = pid, field = "text", delta = d,
  } })
end

T.test("assistant part renders even when the part event carries no sessionID", function()
  fresh()
  msg_updated("m1", "assistant") -- learns role + address for m1
  part("p1", "m1", "Hello world", false) -- no sessionID on the part
  T.ok(chat():find("Hello world"), "should route via the messageID→address map: " .. chat())
end)

T.test("assistant part renders before the session.status busy event (the regression)", function()
  fresh()
  -- Reproduce the original bug: text part arrives, no busy event yet.
  msg_updated("m2", "assistant")
  part("p2", "m2", "Streamed early", true)
  T.ok(chat():find("Streamed early"), "must not be skipped just because busy hasn't arrived")
end)

T.test("streaming message.part.delta events append incrementally", function()
  fresh()
  msg_updated("md", "assistant")
  delta("pd", "md", "Hel")
  delta("pd", "md", "lo, ")
  delta("pd", "md", "world")
  T.ok(chat():find("Hello, world"), "deltas should accumulate live: " .. chat())
end)

T.test("a trailing snapshot after deltas does not double-render", function()
  fresh()
  msg_updated("md2", "assistant")
  delta("pd2", "md2", "Hello")
  -- opencode may finalize with a full snapshot under the same partID
  part("pd2", "md2", "Hello", true)
  local c = chat()
  local _, n = c:gsub("Hello", "")
  T.eq(n, 1) -- not "HelloHello"
end)

T.test("user-role parts (our own prompt echo) are not rendered", function()
  fresh()
  msg_updated("mu", "user")
  part("pu", "mu", "echo of my prompt", true)
  T.ok(not chat():find("echo of my prompt"), "user echo should be skipped")
end)

T.test("snapshot parts append only the new suffix (no duplication)", function()
  fresh()
  msg_updated("m3", "assistant")
  part("p3", "m3", "Hello", true)
  part("p3", "m3", "Hello, world", true) -- snapshot grows; only ", world" should append
  local c = chat()
  local _, n = c:gsub("Hello", "")
  T.eq(n, 1) -- "Hello" appears once (inside "Hello, world"), not "HelloHello, world"
  T.ok(c:find("Hello, world"))
end)
