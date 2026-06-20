-- Live smoke test against a running london-nvim-server on 127.0.0.1:4096.
-- Opens demo.ccw, syncs it, chats a real session, and prints the HUD virt_text
-- as it streams next to that session's {{tag}}.
-- Run: nvim --headless -u NONE --cmd "set rtp+=$PWD" -l tests/live_smoke.lua
vim.opt.runtimepath:append(vim.fn.getcwd())

local bl = require("bandleader")
bl.setup({ host = "127.0.0.1", port = 4096 })

-- open demo.ccw as a real buffer so CONTEXT_SYNC + tag anchoring work
vim.cmd("edit examples/demo.ccw")
local ccw = vim.api.nvim_get_current_buf()

bl.connect("127.0.0.1", 4096)
print("connecting...")
if not vim.wait(8000, function() return bl.state.sessionId ~= nil end, 50) then
  print("FAIL: no SESSION_READY (is the server up on 4096?)"); os.exit(1)
end
print("session: " .. bl.state.sessionId)

-- M.route auto-sends CONTEXT_SYNC for loaded .ccw bufs on SESSION_READY;
-- wait for the STORE templates to seed state.sessions.
if not vim.wait(8000, function() return next(bl.state.sessions) ~= nil end, 50) then
  print("FAIL: no sessions seeded from CONTEXT_SYNC"); os.exit(1)
end
local sid = "durable-link"
local sbuf = bl.state.sessions[sid]
if not sbuf then
  sid = next(bl.state.sessions); sbuf = bl.state.sessions[sid]
end
print("chatting session: " .. sid)

vim.api.nvim_buf_set_lines(sbuf, 0, -1, false, {
  "--- user ---",
  "List the files in the current directory, then say hello in one short sentence.",
})

local nsid = vim.api.nvim_get_namespaces()["bandleader_hud"]
local function hud_line()
  local marks = vim.api.nvim_buf_get_extmarks(ccw, nsid, 0, -1, { details = true })
  if #marks == 0 then return nil end
  return ("[ccw L%d] "):format(marks[1][2]) .. marks[1][4].virt_text[1][1]
end

print("CHAT_REQUEST sent: " .. tostring(bl.send_buffer(sbuf, "CHAT_REQUEST")))

local seen, done = {}, false
vim.wait(90000, function()
  local l = hud_line()
  if l and not seen[l] then
    seen[l] = true
    print("HUD │ " .. l)
    if l:find("✅ done") or l:find("❌") then done = true end
  end
  return done
end, 80)

print(done and "OK: run completed" or "WARN: timed out before done")
bl.disconnect()
os.exit(done and 0 or 2)
