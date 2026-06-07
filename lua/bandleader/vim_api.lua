-- Filesystem + git helpers used by the worktree-creation flow in core/session.
-- (Trimmed to the surface session.lua actually calls.)

local M = {}

---Check if a path is a readable file.
function M.is_file(path)
  return vim.fn.filereadable(path) == 1
end

---Check if a path is a directory.
function M.is_dir(path)
  return vim.fn.isdirectory(path) == 1
end

---Delete a file or directory. flags: "" = file, "d" = empty dir, "rf" = recursive.
function M.delete(path, flags)
  return vim.fn.delete(path, flags or "") == 0
end

---Check if a directory is a git repo or linked worktree (has .git file or dir,
---or is a bare repo).
function M.is_git(path)
  if vim.fn.isdirectory(path) == 0 then
    return false
  end
  if vim.fn.isdirectory(path .. "/.git") == 1 or vim.fn.filereadable(path .. "/.git") == 1 then
    return true
  end
  local result = vim.fn.system({ "git", "-C", path, "rev-parse", "--is-bare-repository" })
  return vim.v.shell_error == 0 and vim.trim(result) == "true"
end

---Run a git command in a directory. Returns (exit_code, stdout_text).
function M.git(cwd, args)
  local cmd = vim.list_extend({ "git", "-C", cwd }, args)
  local out = vim.fn.system(cmd)
  return vim.v.shell_error, out
end

return M
