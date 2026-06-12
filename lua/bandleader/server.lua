local M = {}

local _uv = vim.uv or vim.loop
local log = require("bandleader.log")

function M.spawn(opts)
  local host = opts.host or "127.0.0.1"
  local port = opts.port

  local function try_connect(p)
    local tcp = _uv.new_tcp()
    tcp:connect(host, p, function(err)
      tcp:close()
      if err then return end
      vim.schedule(function()
        local core = require("bandleader")
        local ws   = require("bandleader.websocket")
        log.notify("serve", "server found on port " .. p .. ", connecting")
        ws.connect("ws://" .. host .. ":" .. p .. "/ws", core.route)
      end)
    end)
  end

  local ws = require("bandleader.websocket")
  if ws.connected() or ws.connecting() then return end
  -- Always connect to port 4096.
  try_connect(4096)
end

return M
