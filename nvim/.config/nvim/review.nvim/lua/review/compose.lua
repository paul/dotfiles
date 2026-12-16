-- Turn a model into display rows. Pure: no buffers, no windows.
--
-- Row kinds: group, gap, more, ctx, foreign, del, add (pair in split).
-- The first row of each file block carries `file_start`.
-- `foreign` is a context line that another group's hunk added: it has no
-- old-side counterpart.
local M = {}

local function span(h)
  -- -U0 hunks: a deletion-only hunk sits after new line `new_start`.
  if h.new_count > 0 then
    return h.new_start, h.new_start + h.new_count - 1
  end
  return h.new_start + 1, h.new_start
end

--- Old line number for new line `n`, or nil when a hunk added that line.
--- `hunks` is every hunk of the file, in any group.
function M.new_to_old(hunks, n)
  local offset = 0
  for _, h in ipairs(hunks) do
    local lo, hi = span(h)
    if h.new_count > 0 and n >= lo and n <= hi then
      return nil
    end
    if hi < n then
      offset = offset + h.old_count - h.new_count
    end
  end
  return n + offset
end

--- New line number for old line `o`, or the new position of the hunk that
--- removed it.
function M.old_to_new(hunks, o)
  local offset = 0
  for _, h in ipairs(hunks) do
    if h.old_count > 0 and o >= h.old_start and o < h.old_start + h.old_count then
      return (span(h))
    end
    local old_hi = h.old_count > 0 and h.old_start + h.old_count - 1 or h.old_start
    if old_hi < o then
      offset = offset + h.new_count - h.old_count
    end
  end
  return o + offset
end

--- Pair removed and added lines so changed lines sit side by side.
--- Returns rows of { r = i|nil, a = j|nil }.
function M.pairs(removed, added)
  local rows = {}
  if #removed == 0 or #added == 0 then
    for i = 1, math.max(#removed, #added) do
      rows[i] = { r = removed[i] and i or nil, a = added[i] and i or nil }
    end
    return rows
  end
  local a = table.concat(removed, "\n") .. "\n"
  local b = table.concat(added, "\n") .. "\n"
  local hunks = vim.text.diff(a, b, { result_type = "indices", linematch = 200, algorithm = "histogram" })
  local i, j = 1, 1
  local function equal_until(si, sj)
    while i < si and j < sj do
      rows[#rows + 1] = { r = i, a = j }
      i, j = i + 1, j + 1
    end
  end
  for _, h in ipairs(hunks) do
    local sa, ca, sb, cb = h[1], h[2], h[3], h[4]
    -- A zero count means "after line s".
    equal_until(ca == 0 and sa + 1 or sa, cb == 0 and sb + 1 or sb)
    for k = 1, math.max(ca, cb) do
      rows[#rows + 1] = { r = k <= ca and i + k - 1 or nil, a = k <= cb and j + k - 1 or nil }
    end
    i, j = i + ca, j + cb
  end
  equal_until(#removed + 1, #added + 1)
  return rows
end

local function windows(own, anchors, hunks, ctx, n_new)
  local ws = {}
  for _, h in ipairs(own) do
    local lo, hi = span(h)
    ws[#ws + 1] = { lo = lo - ctx, hi = hi + ctx }
  end
  for _, a in ipairs(anchors) do
    local n = a.side == "old" and M.old_to_new(hunks, a.line) or a.line
    ws[#ws + 1] = { lo = n - ctx, hi = n + ctx }
  end
  for _, w in ipairs(ws) do
    w.lo = math.max(1, w.lo)
    w.hi = math.min(n_new, w.hi)
  end
  table.sort(ws, function(x, y)
    return x.lo < y.lo
  end)
  local merged = {}
  for _, w in ipairs(ws) do
    local last = merged[#merged]
    if last and w.lo <= last.hi + 2 then
      last.hi = math.max(last.hi, w.hi)
    else
      merged[#merged + 1] = { lo = w.lo, hi = w.hi }
    end
  end
  return merged
end

local Builder = {}
Builder.__index = Builder

function Builder:row(meta, unified, left, right)
  local n = #self.rows + 1
  self.rows[n] = meta
  if self.split then
    self.left[n] = left or unified or ""
    self.right[n] = right or unified or ""
  else
    self.text[n] = unified or ""
  end
  return n
end

function Builder:hunk(g, file, h)
  local base = { group = g.id, file = file, hunk = h.id }
  if self.split then
    for _, p in ipairs(M.pairs(h.removed, h.added)) do
      local l = p.r and { kind = "del", line = h.old_start + p.r - 1 } or { kind = "filler" }
      local r = p.a and { kind = "add", line = h.new_start + p.a - 1 } or { kind = "filler" }
      self:row(
        vim.tbl_extend("force", base, { kind = "pair", l = l, r = r }),
        nil,
        p.r and h.removed[p.r] or "",
        p.a and h.added[p.a] or ""
      )
    end
  else
    for i, line in ipairs(h.removed) do
      self:row(vim.tbl_extend("force", base, { kind = "del", old = h.old_start + i - 1 }), line)
    end
    for i, line in ipairs(h.added) do
      self:row(vim.tbl_extend("force", base, { kind = "add", new = h.new_start + i - 1 }), line)
    end
  end
end

function Builder:context(g, file, sides, all, n)
  local text = sides.new[n] or ""
  local old = M.new_to_old(all, n)
  local kind = old and "ctx" or "foreign"
  if self.split then
    local l = old and { kind = "ctx", line = old } or { kind = "filler" }
    self:row(
      { kind = "pair", group = g.id, file = file, l = l, r = { kind = kind, line = n } },
      nil,
      old and (sides.old and sides.old[old] or text) or "",
      text
    )
  else
    self:row({ kind = kind, group = g.id, file = file, old = old, new = n }, text)
  end
end

function Builder:file_block(g, file, own, anchors)
  local m = self.model
  local all = m.hunks_of_file[file]
  local sides = self.sides(file) or { new = {} }
  local f = m.files[file]
  -- The file's name is drawn above its first row, so mark that row.
  local first = #self.rows + 1
  local function finish()
    if #self.rows < first then
      self:row({ kind = "gap", group = g.id, file = file }, "no content change")
    end
    self.rows[first].file_start = true
  end
  if f.binary then
    self:row({ kind = "gap", group = g.id, file = file }, "binary file")
    return finish()
  end
  local n_new = #(sides.new or {})
  local ws = windows(own, anchors, all, self.ctx, n_new)
  -- A deleted file has no new lines, so its hunks fall outside every window.
  if #ws == 0 then
    ws = { { lo = 1, hi = 0 } }
  end
  local k = 1
  local function emit_at(n)
    while own[k] and (span(own[k])) == n do
      self:hunk(g, file, own[k])
      local _, hi = span(own[k])
      n = hi + 1
      k = k + 1
    end
    return n
  end
  local prev_hi
  for _, w in ipairs(ws) do
    if prev_hi and w.lo > prev_hi + 1 then
      self:row({ kind = "gap", group = g.id, file = file }, ("⋯ %d lines"):format(w.lo - prev_hi - 1))
    end
    local n = w.lo
    while true do
      n = emit_at(n)
      if n > w.hi then
        break
      end
      self:context(g, file, sides, all, n)
      n = n + 1
    end
    emit_at(w.hi + 1)
    prev_hi = w.hi
  end
  finish()
end

function Builder:hunk_list(g, ids, anchors_of)
  local by_file, order = {}, {}
  for _, id in ipairs(ids) do
    local h = self.model.hunks[id]
    if not by_file[h.file] then
      by_file[h.file] = {}
      order[#order + 1] = h.file
    end
    table.insert(by_file[h.file], h)
  end
  for file in pairs(anchors_of) do
    if not by_file[file] then
      by_file[file] = {}
      order[#order + 1] = file
    end
  end
  table.sort(order, function(a, b)
    return self.model.files[a].index < self.model.files[b].index
  end)
  for _, file in ipairs(order) do
    self:file_block(g, file, by_file[file], anchors_of[file] or {})
  end
end

--- opts: layout ("unified"|"split"), context (lines), sides (fun(path) ->
--- {old=lines|nil, new=lines|nil}), anchors ({ [group_id] = { [path] = {
--- {side, line}, ... } } }), groups (the groups to show; default all).
function M.compose(model, opts)
  local b = setmetatable({
    model = model,
    split = opts.layout == "split",
    ctx = opts.context or 3,
    sides = opts.sides,
    rows = {},
    text = {},
    left = {},
    right = {},
    folds = {},
    group_rows = {},
  }, Builder)
  local anchors = opts.anchors or {}
  for _, g in ipairs(opts.groups or model.groups) do
    -- Blank: the winbar names the group, and its description hangs below.
    b.group_rows[g.id] = b:row({ kind = "group", group = g.id }, "")
    b:hunk_list(g, g.hunks, anchors[g.id] or {})
    if #g.folded > 0 then
      local start = b:row(
        { kind = "more", group = g.id },
        g.effort == "noise" and ("%d generated hunks"):format(#g.folded)
          or ("%d more hunks of shapes shown above"):format(#g.folded)
      )
      b:hunk_list(g, g.folded, {})
      b.folds[#b.folds + 1] = { start, #b.rows }
    end
  end
  return {
    rows = b.rows,
    text = (not b.split) and b.text or nil,
    left = b.split and b.left or nil,
    right = b.split and b.right or nil,
    folds = b.folds,
    group_rows = b.group_rows,
  }
end

return M
