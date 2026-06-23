local M = {}

local log = require("bandleader.log")

-- Get the connection module.
local function tcp_module()
	return require("bandleader.server.tcp")
end

-- Spawn the embedded server and connect to it.
function M.spawn(opts)
	local host = opts.host or "127.0.0.1"
	local port = opts.port or 4096
	log.notify("serve", "connecting to " .. host .. ":" .. port)
	tcp_module().connect(host, port, require("bandleader").route)
end

return M
