-- One path-resolution rule, reused everywhere: expand `~`/absolute as-is,
-- otherwise resolve relative to `base`.
local M = {}

function M.resolve(path, base)
  path = vim.trim(path)
  if path:sub(1, 1) == "~" or path:sub(1, 1) == "/" then
    return vim.fn.expand(path)
  end
  return vim.fs.normalize(vim.fs.joinpath(base, path))
end

return M
