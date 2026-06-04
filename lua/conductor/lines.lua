-- Pure line-array transforms (no I/O, no buffers). The small reusable core that
-- M.api composes with store-write + buffer-refresh. Every node edit funnels
-- through these, so insertion logic lives in exactly one place.
local M = {}

local function clone(list)
  local out = {}
  for i = 1, #list do
    out[i] = list[i]
  end
  return out
end

local function as_lines(value)
  if type(value) == "table" then
    return value
  end
  return vim.split(value or "", "\n", { plain = true })
end

---Return `lines` with `add` (string or list) appended.
function M.append(lines, add)
  local out = clone(lines)
  for _, line in ipairs(as_lines(add)) do
    out[#out + 1] = line
  end
  return out
end

---Return `lines` with `add` inserted at the front.
function M.prepend(lines, add)
  local out = clone(as_lines(add))
  for _, line in ipairs(lines) do
    out[#out + 1] = line
  end
  return out
end

---Return `lines` with `add` inserted before 1-based index `at`.
function M.insert(lines, at, add)
  at = math.max(1, math.min(at or (#lines + 1), #lines + 1))
  local out = {}
  for i = 1, at - 1 do
    out[#out + 1] = lines[i]
  end
  for _, line in ipairs(as_lines(add)) do
    out[#out + 1] = line
  end
  for i = at, #lines do
    out[#out + 1] = lines[i]
  end
  return out
end

---Replace any existing [open..close] region (markers inclusive) and place a
---fresh one at the top; if absent, just prepend it. Idempotent.
function M.prepend_region(lines, open, close, body)
  local kept, skipping = {}, false
  for _, line in ipairs(lines) do
    if line == open then
      skipping = true
    elseif line == close then
      skipping = false
    elseif not skipping then
      kept[#kept + 1] = line
    end
  end
  while kept[1] == "" do
    table.remove(kept, 1)
  end
  local region = M.append({ open }, body)
  region[#region + 1] = close
  region[#region + 1] = ""
  return M.prepend(kept, region)
end

return M
