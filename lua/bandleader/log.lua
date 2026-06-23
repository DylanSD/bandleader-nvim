local M = {}

-- Path to the persistent log file.
local _log_path = vim.fn.stdpath("state") .. "/bandleader.log"
local _file = nil

-- Open the log file on disk if it isn't already open.
local function ensure_log_file()
	if _file then return _file end
	_file = io.open(_log_path, "a")
	return _file
end

-- Generate a timestamp string in HH:MM:SS format.
local function timestamp()
	return os.date("%H:%M:%S")
end

-- Format a log line as: [HH:MM:SS] LEVEL   message\n
local function format_log_line(category, msg)
	return string.format("[%s] %-8s %s\n", timestamp(), category, msg)
end

-- Write a formatted log line to the file and flush.
local function write_to_log(category, msg)
	local f = ensure_log_file()
	if f then
		f:write(format_log_line(category, msg))
		f:flush()
	end
end

-- Show a user-facing notification in neovim.
local function notify_user(msg)
	vim.schedule(function()
		vim.notify("BandLeader: " .. msg, vim.log.levels.INFO)
	end)
end

-- Log an informational message (file only).
function M.info(category, msg)
	write_to_log("INFO", category .. ": " .. msg)
end

-- Log a warning (file + user notification).
function M.warn(category, msg)
	write_to_log("WARN", category .. ": " .. msg)
	vim.schedule(function()
		vim.notify("BandLeader: " .. msg, vim.log.levels.WARN)
	end)
end

-- Log an error (file + user notification).
function M.error(category, msg)
	write_to_log("ERROR", category .. ": " .. msg)
	vim.schedule(function()
		vim.notify("BandLeader: " .. msg, vim.log.levels.ERROR)
	end)
end

-- Like info but also shows a vim.notify popup.
function M.notify(category, msg)
	write_to_log("INFO", category .. ": " .. msg)
	notify_user(msg)
end

return M
