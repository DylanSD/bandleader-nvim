local M = {}

local log = require("bandleader.log")

function M.spawn(opts)
	local host = opts.host or "127.0.0.1"
	local port = opts.port or 4096
	log.notify("serve", "connecting to " .. host .. ":" .. port)
	require("bandleader.server.tcp").connect(host, port, require("bandleader").route)
end

return M
