local M = {}

local log = require("bandleader.log")

function M.send_buffer(bufnr, msg_type, state, opts, send_fn)
	if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
		log.warn("send", "invalid buffer")
		return
	end
	local name = vim.api.nvim_buf_get_name(bufnr)
	log.info(
		"send",
		"buf " .. bufnr .. " (" .. (name ~= "" and vim.fn.fnamemodify(name, ":t") or "unnamed") .. ") type=" .. msg_type
	)
	local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local cursor = vim.api.nvim_win_get_cursor(0)
	local requestId = send_fn(msg_type, {
		content = table.concat(lines, "\n"),
		name = name,
		bufnr = bufnr,
		cursor = { line = cursor[1], col = cursor[2] },
	})
	if requestId and state.address then
		state.pending[requestId] = state.address
	end
	if requestId and msg_type == "CHAT_REQUEST" then
		local sid
		for s, b in pairs(state.sessions or {}) do
			if b == bufnr then
				sid = s
				break
			end
		end
		if sid then
			require("bandleader.ui.hud").begin(sid)
		end
	end
	return requestId
end

return M
