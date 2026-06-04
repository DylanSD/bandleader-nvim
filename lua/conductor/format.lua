-- Parser for the conductor indent format (see DESIGN.md §3).
-- Indentation is nesting; a colon means "value is on this line".
local M = {}

local function indent(line)
  return #line:match("^%s*")
end

-- A scalar, or an inline list "[a, b]" -> { "a", "b" }.
local function value(raw)
  if not raw:match("^%[.*%]$") then
    return raw
  end
  local items = {}
  for item in raw:gmatch("[^%[%],]+") do
    item = vim.trim(item)
    if item ~= "" then
      items[#items + 1] = item
    end
  end
  return items
end

-- Assign a key, recording encounter order so maps iterate in source order.
local function put(map, key, val)
  map._order = map._order or {}
  map._order[#map._order + 1] = key
  map[key] = val
end

---Parse into nested tables: maps carry `_order`, lists are plain arrays.
function M.parse(text)
  local rows = {}
  for _, line in ipairs(vim.split(text, "\n")) do
    local content = vim.trim(line)
    if content ~= "" and content:sub(1, 1) ~= "#" then
      rows[#rows + 1] = { indent = indent(line), content = content }
    end
  end

  local root = {}
  local stack = { { indent = -1, map = root } }
  for i, row in ipairs(rows) do
    while stack[#stack].indent >= row.indent do
      stack[#stack] = nil
    end
    local parent = stack[#stack].map
    local key, val = row.content:match("^([%w_%.%-]+):%s+(.+)$")
    local next_row = rows[i + 1]
    if key then -- colon: terminal field on this line
      put(parent, key, value(val))
    elseif next_row and next_row.indent > row.indent then -- heading with children
      local child = {}
      put(parent, row.content, child)
      stack[#stack + 1] = { indent = row.indent, map = child }
    else -- bare leaf: a list item
      parent[#parent + 1] = row.content
    end
  end
  return root
end

function M.keys(map)
  return (map and map._order) or {}
end

function M.scalar(node)
  return type(node) == "table" and node[1] or node
end

return M
