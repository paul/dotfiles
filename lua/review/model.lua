-- The review as review.nvim sees it: dfrn's plan document plus hunk text.
local M = {}

local function by_position(a, b)
  if a.new_start ~= b.new_start then
    return a.new_start < b.new_start
  end
  return a.old_start < b.old_start
end

--- `open` is dfrn's reply to `open`.
function M.new(open)
  local doc = open.document
  local m = {
    generation = open.generation,
    base = open.base,
    head = open.head,
    diff_algorithm = open.diff_algorithm,
    files = {},
    file_order = {},
    hunks = {},
    hunks_of_file = {},
    groups = {},
    grouped = false,
  }
  for i, f in ipairs(doc.files) do
    m.files[f.path] = vim.tbl_extend("force", f, { index = i })
    m.file_order[i] = f.path
    m.hunks_of_file[f.path] = {}
  end
  for _, h in ipairs(doc.hunks) do
    local c = open.content[h.id] or {}
    local hunk = vim.tbl_extend("force", h, { removed = c.removed or {}, added = c.added or {} })
    m.hunks[h.id] = hunk
    table.insert(m.hunks_of_file[h.file], hunk)
  end
  for _, list in pairs(m.hunks_of_file) do
    table.sort(list, by_position)
  end
  local all = {}
  for _, h in ipairs(doc.hunks) do
    all[#all + 1] = h.id
  end
  m.groups = {
    {
      id = "all",
      label = "All changes",
      description = "Grouping has not run yet.",
      effort = "focus",
      hunks = M.order(m, all),
      folded = {},
    },
  }
  return m
end

--- Hunk ids in reading order: file order, then position in the file.
function M.order(m, ids)
  local list = vim.deepcopy(ids)
  table.sort(list, function(a, b)
    local ha, hb = m.hunks[a], m.hunks[b]
    local fa, fb = m.files[ha.file].index, m.files[hb.file].index
    if fa ~= fb then
      return fa < fb
    end
    return by_position(ha, hb)
  end)
  return list
end

--- Apply a grouped document. Returns false when its hunks are not the ones
--- this model holds, which means the review changed under the grouping.
function M.apply_groups(m, doc)
  if #doc.hunks ~= vim.tbl_count(m.hunks) then
    return false
  end
  for _, h in ipairs(doc.hunks) do
    local mine = m.hunks[h.id]
    if not mine or mine.digest ~= h.digest then
      return false
    end
  end
  local classes = {}
  for _, c in ipairs(doc.classes) do
    classes[c.id] = c
  end
  local groups = vim.deepcopy(doc.groups)
  table.sort(groups, function(a, b)
    return a.rank < b.rank
  end)
  m.groups = {}
  for _, g in ipairs(groups) do
    local ids, rest = {}, {}
    for _, cid in ipairs(g.class_ids) do
      local c = classes[cid]
      for _, hid in ipairs(c.hunk_ids) do
        -- Skim: one exemplar per shape is read, the rest are folded away.
        -- Noise: everything is folded.
        if g.effort == "noise" or (g.effort == "skim" and hid ~= c.exemplar) then
          rest[#rest + 1] = hid
        else
          ids[#ids + 1] = hid
        end
      end
    end
    m.groups[#m.groups + 1] = {
      id = g.id,
      label = g.label,
      description = g.description,
      reason = g.reason,
      effort = g.effort,
      role = g.role,
      rank = g.rank,
      hunks = M.order(m, ids),
      folded = M.order(m, rest),
    }
  end
  m.grouped = true
  return true
end

return M
