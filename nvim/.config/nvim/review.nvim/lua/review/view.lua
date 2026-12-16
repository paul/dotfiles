-- The review tab: a sidebar of groups, and the diff of the current group.
--
-- Each group has its own buffer (two in split layout), so quickfix entries
-- and jumps can point into any group, and showing a group is showing its
-- buffer.
local compose = require("review.compose")
local model_mod = require("review.model")
local paint = require("review.paint")
local rpc = require("review.rpc")
local threads = require("review.threads")

local M = {}

local ns_hl = vim.api.nvim_create_namespace("review.hl")
local ns_deco = vim.api.nvim_create_namespace("review.deco")
local ns_side = vim.api.nvim_create_namespace("review.sidebar")

---@type table<integer, table> tabpage -> state
M.states = {}
---@type table<integer, {state: table, side: string, group: string}> buffer -> owner
local by_buf = {}

local function hl_defaults()
  local links = {
    ReviewGroupTitle = "Title",
    ReviewGap = "Comment",
    ReviewMeta = "Comment",
    ReviewProse = "Normal",
    ReviewAdd = "DiffAdd",
    ReviewDelete = "DiffDelete",
    ReviewAddText = "DiffText",
    ReviewDeleteText = "DiffText",
    ReviewAddSign = "Added",
    ReviewDeleteSign = "Removed",
    ReviewFiller = "NonText",
    ReviewLineNr = "LineNr",
    ReviewFileRule = "WinSeparator",
    ReviewFilePath = "Directory",
    ReviewDir = "Comment",
    ReviewCurrent = "CursorLine",
    ReviewThreadBorder = "FloatBorder",
    ReviewThreadAuthor = "Title",
    ReviewActionRequired = "DiagnosticWarn",
    ReviewWaitingReview = "DiagnosticInfo",
    ReviewResolved = "DiagnosticOk",
    ReviewOrphaned = "DiagnosticError",
    ReviewFocus = "DiagnosticWarn",
    ReviewSkim = "DiagnosticInfo",
    ReviewNoise = "Comment",
  }
  for k, v in pairs(links) do
    vim.api.nvim_set_hl(0, k, { link = v, default = true })
  end
  -- A file header is a band across the pane, so it needs a background.
  local band = vim.api.nvim_get_hl(0, { name = "CursorLine", link = false })
  vim.api.nvim_set_hl(0, "ReviewFileHeader", { bg = band.bg, bold = true, default = true })
end

local STATUS_HL = {
  ["action-required"] = "ReviewActionRequired",
  ["waiting-review"] = "ReviewWaitingReview",
  resolved = "ReviewResolved",
}
local EFFORT_HL = { focus = "ReviewFocus", skim = "ReviewSkim", noise = "ReviewNoise" }
local DISPOSITION = { A = "added", D = "deleted", M = "modified" }

local function split_text(text)
  if not text then
    return nil
  end
  local t = vim.split(text, "\n", { plain = true })
  if t[#t] == "" then
    t[#t] = nil
  end
  return t
end

--- Greedy word wrap to `width` display cells. Keeps paragraphs.
local function wrap(text, width)
  width = math.max(width, 20)
  local out = {}
  for _, para in ipairs(vim.split(text, "\n", { plain = true })) do
    local line = ""
    for word in para:gmatch("%S+") do
      while vim.fn.strdisplaywidth(word) > width do
        if line ~= "" then
          out[#out + 1] = line
          line = ""
        end
        out[#out + 1] = word:sub(1, width)
        word = word:sub(width + 1)
      end
      if line == "" then
        line = word
      elseif vim.fn.strdisplaywidth(line) + 1 + vim.fn.strdisplaywidth(word) <= width then
        line = line .. " " .. word
      else
        out[#out + 1] = line
        line = word
      end
    end
    out[#out + 1] = line
  end
  return out
end
M._wrap = wrap

--- Markdown prose, wrapped, as virt_lines with a fixed prefix on each line.
local function prose(text, width, prefix)
  local lines = wrap(text, width - vim.fn.strdisplaywidth(prefix[1]))
  local out = {}
  for i, chunks in ipairs(paint.markdown(lines, "ReviewProse")) do
    out[i] = vim.list_extend({ { prefix[1], prefix[2] } }, chunks)
  end
  return out
end

-- Groups --------------------------------------------------------------------

local function group_index(S, gid)
  for i, g in ipairs(S.model.groups) do
    if g.id == gid then
      return i, g
    end
  end
end

local function current_group(S)
  local _, g = group_index(S, S.current)
  return g
end

--- Files, hunk count and +/- lines of a group, including folded hunks.
local function group_stats(S, g)
  local files, order = {}, {}
  local added, removed = 0, 0
  for _, list in ipairs({ g.hunks, g.folded }) do
    for _, id in ipairs(list) do
      local h = S.model.hunks[id]
      if not files[h.file] then
        files[h.file] = { added = 0, removed = 0 }
        order[#order + 1] = h.file
      end
      files[h.file].added = files[h.file].added + #h.added
      files[h.file].removed = files[h.file].removed + #h.removed
      added, removed = added + #h.added, removed + #h.removed
    end
  end
  table.sort(order, function(a, b)
    return S.model.files[a].index < S.model.files[b].index
  end)
  return { files = files, order = order, hunks = #g.hunks + #g.folded, added = added, removed = removed }
end

-- Rows ------------------------------------------------------------------------

--- The code location a row shows in a given buffer side.
--- Returns { file, side = "old"|"new", line } or nil.
local function locate(V, row, bufside)
  local r = V.out.rows[row]
  if not r or not r.file then
    return nil
  end
  if r.kind == "pair" then
    local cell = bufside == "left" and r.l or r.r
    if cell.kind == "filler" then
      return nil
    end
    return { file = r.file, side = bufside == "left" and "old" or "new", line = cell.line }
  end
  if r.kind == "del" then
    return { file = r.file, side = "old", line = r.old }
  elseif r.kind == "add" or r.kind == "ctx" or r.kind == "foreign" then
    return { file = r.file, side = "new", line = r.new }
  end
end

local function index_rows(V)
  local idx, files = {}, {}
  local function add(file, side, line, row)
    if not line then
      return
    end
    local k = file .. "\0" .. side .. "\0" .. line
    idx[k] = idx[k] or row
  end
  for i, r in ipairs(V.out.rows) do
    if r.file_start then
      files[r.file] = files[r.file] or i
    end
    if r.kind == "pair" then
      if r.l.kind ~= "filler" then
        add(r.file, "old", r.l.line, i)
      end
      if r.r.kind ~= "filler" then
        add(r.file, "new", r.r.line, i)
      end
    elseif r.kind == "del" then
      add(r.file, "old", r.old, i)
    elseif r.kind == "add" or r.kind == "foreign" then
      add(r.file, "new", r.new, i)
    elseif r.kind == "ctx" then
      add(r.file, "new", r.new, i)
      add(r.file, "old", r.old, i)
    end
  end
  V.row_index, V.file_rows = idx, files
end

local function find_row(V, file, side, line)
  return V.row_index[file .. "\0" .. side .. "\0" .. line]
end

-- Threads ---------------------------------------------------------------------

local function hunk_distance(h, side, line)
  local lo, n
  if side == "new" then
    lo, n = h.new_start, h.new_count
  else
    lo, n = h.old_start, h.old_count
  end
  local hi = lo + math.max(n, 1) - 1
  if line >= lo and line <= hi then
    return 0
  end
  return math.min(math.abs(line - lo), math.abs(line - hi))
end

--- Load threads, re-anchor each against the review's text, and pick the
--- group that shows it: the one owning the nearest hunk in its file.
local function place_threads(S)
  local group_of = {}
  for _, g in ipairs(S.model.groups) do
    for _, list in ipairs({ g.hunks, g.folded }) do
      for _, id in ipairs(list) do
        group_of[id] = g.id
      end
    end
  end
  S.threads = threads.load(S.root)
  S.placed = {}
  S.anchors = {}
  for _, t in ipairs(S.threads) do
    local p = { thread = t }
    local f = S.model.files[t.file]
    local sides = S.sides[t.file]
    if not f or (sides and sides.binary) then
      p.state = "outside"
      p.line_start, p.line_end = t.line_start, t.line_end
    else
      local a = threads.anchor(t, sides and sides[t.side])
      p.state, p.line_start, p.line_end = a.state, a.line_start, a.line_end
      if a.state ~= "orphaned" then
        local best, dist
        for _, h in ipairs(S.model.hunks_of_file[t.file]) do
          local d = hunk_distance(h, t.side, p.line_start)
          if not dist or d < dist then
            best, dist = h, d
          end
        end
        p.group = best and group_of[best.id]
        if p.group then
          S.anchors[p.group] = S.anchors[p.group] or {}
          local list = S.anchors[p.group][t.file] or {}
          list[#list + 1] = { side = t.side, line = p.line_start }
          list[#list + 1] = { side = t.side, line = p.line_end }
          S.anchors[p.group][t.file] = list
        end
      end
    end
    S.placed[#S.placed + 1] = p
  end
end

local function thread_box(p, width)
  local t = p.thread
  local hl = STATUS_HL[t.status] or "ReviewProse"
  local state = p.state == "moved" and " · moved" or ""
  local lines = {}
  for n, c in ipairs(t.comments) do
    local head = n == 1 and "╭ " or "├ "
    local tag = n == 1 and { { "  " .. t.status .. state, hl } } or {}
    lines[#lines + 1] = vim.list_extend(
      { { head, "ReviewThreadBorder" }, { c.author, "ReviewThreadAuthor" }, { "  " .. c.time, "ReviewMeta" } },
      tag
    )
    vim.list_extend(lines, prose(c.text, width, { "│ ", "ReviewThreadBorder" }))
  end
  lines[#lines + 1] = { { "╰", "ReviewThreadBorder" } }
  return lines
end

-- Windows and buffers -----------------------------------------------------------

--- The diff panes: { {side, win}, ... } in left-to-right order.
local function panes(S)
  if S.layout == "split" then
    return { { side = "left", win = S.wins.left }, { side = "right", win = S.wins.right } }
  end
  return { { side = "main", win = S.wins.main } }
end

local function sides_of(S)
  return S.layout == "split" and { "left", "right" } or { "main" }
end

--- Cells the status column takes: "old new " in unified, "line " in each
--- split pane. getwininfo's textoff lags a fresh window, so compute.
local function gutter(S, side)
  local w = S.numw or 4
  return side == "main" and w * 2 + 2 or w + 1
end

--- Where prose wraps in a pane: the pane's text width, capped so a wide
--- terminal does not stretch a paragraph across it.
--- `leftcol`: the text starts at the window's left edge, not after the gutter.
local function prose_width(S, side, leftcol)
  local win = S.wins[side]
  if not win or not vim.api.nvim_win_is_valid(win) then
    return S.opts.prose_width
  end
  local avail = vim.api.nvim_win_get_width(win) - (leftcol and 0 or gutter(S, side)) - 1
  return math.min(avail, S.opts.prose_width)
end

local function pane_width(S, side)
  local win = S.wins[side]
  return win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_width(win) or 120
end

local function new_buf(S, gid, side)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].modifiable = false
  pcall(vim.api.nvim_buf_set_name, buf, ("review://%d/%s/%s"):format(S.tab, gid, side))
  by_buf[buf] = { state = S, side = side, group = gid }
  M.keymaps(S, buf)
  vim.api.nvim_create_autocmd("BufWinEnter", {
    buffer = buf,
    callback = function()
      M.on_enter(S, buf)
    end,
  })
  return buf
end

local function set_lines(buf, lines)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
end

-- Highlights ----------------------------------------------------------------------

local function syntax_for(S, file, side)
  local key = file .. "\0" .. side
  if S.syntax[key] == nil then
    local sides = S.sides[file]
    S.syntax[key] = paint.syntax(file, sides and sides[side]) or {}
  end
  return S.syntax[key]
end

local function mark(buf, row, col, opts)
  pcall(vim.api.nvim_buf_set_extmark, buf, ns_hl, row - 1, col, opts)
end

local LINE_HL = {
  gap = "ReviewGap",
  more = "ReviewGap",
  del = "ReviewDelete",
  add = "ReviewAdd",
}

local function paint_syntax(S, buf, row, loc)
  local caps = syntax_for(S, loc.file, loc.side)[loc.line]
  for _, c in ipairs(caps or {}) do
    mark(buf, row, c[1], { end_col = c[2], hl_group = c[3], priority = c[4] })
  end
end

local function paint_words(buf, row, ranges, hl)
  for _, r in ipairs(ranges) do
    mark(buf, row, r[1], { end_col = r[2], hl_group = hl, priority = 200 })
  end
end

local function highlight(S, V)
  local rows = V.out.rows
  if S.layout == "split" then
    for i, r in ipairs(rows) do
      if r.kind == "pair" then
        for _, side in ipairs({ "left", "right" }) do
          local buf = V.bufs[side]
          local cell = side == "left" and r.l or r.r
          if cell.kind == "filler" then
            mark(buf, i, 0, { virt_text = { { string.rep("╱", 300), "ReviewFiller" } }, virt_text_pos = "overlay" })
          else
            local lh = cell.kind == "del" and "ReviewDelete" or cell.kind == "add" and "ReviewAdd" or nil
            if lh then
              mark(buf, i, 0, { line_hl_group = lh, priority = 10 })
            end
            paint_syntax(S, buf, i, locate(V, i, side))
          end
        end
        if r.l.kind == "del" and r.r.kind == "add" then
          local w = paint.words(V.out.left[i], V.out.right[i])
          paint_words(V.bufs.left, i, w.old, "ReviewDeleteText")
          paint_words(V.bufs.right, i, w.new, "ReviewAddText")
        end
      elseif LINE_HL[r.kind] then
        mark(V.bufs.left, i, 0, { line_hl_group = LINE_HL[r.kind], priority = 10 })
        mark(V.bufs.right, i, 0, { line_hl_group = LINE_HL[r.kind], priority = 10 })
      end
    end
    return
  end
  local buf = V.bufs.main
  local first = {} -- hunk id -> { del = row of first removed line, add = ... }
  for i, r in ipairs(rows) do
    if LINE_HL[r.kind] then
      mark(buf, i, 0, { line_hl_group = LINE_HL[r.kind], priority = 10 })
    end
    local loc = locate(V, i, "main")
    if loc then
      paint_syntax(S, buf, i, loc)
    end
    if r.hunk and (r.kind == "del" or r.kind == "add") then
      first[r.hunk] = first[r.hunk] or {}
      first[r.hunk][r.kind] = first[r.hunk][r.kind] or i
    end
  end
  for id, f in pairs(first) do
    if f.del and f.add then
      local h = S.model.hunks[id]
      for _, p in ipairs(compose.pairs(h.removed, h.added)) do
        if p.r and p.a then
          local w = paint.words(h.removed[p.r], h.added[p.a])
          paint_words(buf, f.del + p.r - 1, w.old, "ReviewDeleteText")
          paint_words(buf, f.add + p.a - 1, w.new, "ReviewAddText")
        end
      end
    end
  end
end

-- Decorations ------------------------------------------------------------------------

local function group_text(S, g)
  if g.id == "all" then
    if S.progress then
      return "Grouping is running. This is the whole change in file order until it finishes."
    end
    return S.group_error and "Grouping failed. Press `R` to try again."
      or "Grouping has not run. Press `R` to group the change."
  end
  local text = g.description or ""
  if g.reason and g.reason ~= "" then
    text = text .. "\n\n*" .. g.effort .. ":* " .. g.reason
  end
  return text
end

--- A file's header band: path, line counts, and what happened to it.
local function file_band(S, file, st, width)
  local f = S.model.files[file]
  local what = DISPOSITION[f.disposition] or ""
  if f.old_path then
    what = "renamed from " .. f.old_path
  end
  local chunks = {
    { " " .. file, "ReviewFileHeader" },
    { ("  +%d"):format(st.added), { "ReviewFileHeader", "ReviewAddSign" } },
    { (" −%d"):format(st.removed), { "ReviewFileHeader", "ReviewDeleteSign" } },
    { "  " .. what, { "ReviewFileHeader", "ReviewMeta" } },
  }
  local used = 0
  for _, c in ipairs(chunks) do
    used = used + vim.fn.strdisplaywidth(c[1])
  end
  chunks[#chunks + 1] = { string.rep(" ", math.max(width - used, 0)), "ReviewFileHeader" }
  return chunks
end

--- Group description, file headers, and thread boxes, all as virtual lines
--- under a row. They start at the window's left edge, so prose and file
--- names are not indented by the line-number gutter. Every pane gets the
--- same number of virtual lines at a row, so split panes stay aligned.
local function decorate(S, V)
  local sides = sides_of(S)
  local below = {}
  for _, side in ipairs(sides) do
    vim.api.nvim_buf_clear_namespace(V.bufs[side], ns_deco, 0, -1)
    below[side] = {}
  end
  local function add(side, row, lines)
    below[side][row] = vim.list_extend(below[side][row] or {}, lines)
  end
  local function blank(n)
    local l = {}
    for i = 1, n do
      l[i] = { { "", "Normal" } }
    end
    return l
  end
  local _, g = group_index(S, V.group)
  local stats = group_stats(S, g)
  local top = V.out.group_rows[g.id]
  for _, side in ipairs(sides) do
    add(side, top, prose(group_text(S, g), prose_width(S, side, true), { " ", "ReviewProse" }))
  end

  -- Threads before file headers: a box under a file's last line comes
  -- before the next file's header.
  V.thread_rows = {}
  for _, p in ipairs(S.placed) do
    if p.group == V.group and p.state ~= "orphaned" then
      local row = find_row(V, p.thread.file, p.thread.side, p.line_end)
      if row then
        local own = S.layout ~= "split" and "main" or (p.thread.side == "old" and "left" or "right")
        local indent = { string.rep(" ", gutter(S, own)), "Normal" }
        local box = vim.tbl_map(function(l)
          return vim.list_extend({ indent }, l)
        end, thread_box(p, prose_width(S, own)))
        for _, side in ipairs(sides) do
          add(side, row, side == own and box or blank(#box))
        end
        V.thread_rows[row] = V.thread_rows[row] or {}
        table.insert(V.thread_rows[row], { placed = p, row = row })
      end
    end
  end

  for i, r in ipairs(V.out.rows) do
    if r.file_start then
      local st = stats.files[r.file] or { added = 0, removed = 0 }
      for _, side in ipairs(sides) do
        local width = pane_width(S, side)
        local lines = { { { "", "Normal" } } }
        -- A rule between files; the first file sits under the description.
        if i - 1 ~= top then
          lines[#lines + 1] = { { string.rep("─", width), "ReviewFileRule" } }
        end
        lines[#lines + 1] = file_band(S, r.file, st, width)
        add(side, i - 1, lines)
      end
    end
  end

  for _, side in ipairs(sides) do
    for row, lines in pairs(below[side]) do
      pcall(vim.api.nvim_buf_set_extmark, V.bufs[side], ns_deco, row - 1, 0, {
        virt_lines = lines,
        virt_lines_leftcol = true,
      })
    end
  end
end

-- Folds ---------------------------------------------------------------------------

local function apply_folds(V, win)
  vim.api.nvim_win_call(win, function()
    vim.cmd("silent! normal! zE")
    for _, f in ipairs(V.out.folds) do
      vim.cmd(("silent! %d,%dfold"):format(f[1], f[2]))
    end
  end)
end

-- Rendering --------------------------------------------------------------------------

local function render_group(S, g)
  local V = S.views[g.id] or { group = g.id, bufs = {} }
  S.views[g.id] = V
  for _, side in ipairs(sides_of(S)) do
    V.bufs[side] = V.bufs[side] or new_buf(S, g.id, side)
  end
  V.out = compose.compose(S.model, {
    layout = S.layout,
    context = S.opts.context,
    groups = { g },
    sides = function(path)
      return S.sides[path]
    end,
    anchors = S.anchors,
  })
  index_rows(V)
  for _, side in ipairs(sides_of(S)) do
    local buf = V.bufs[side]
    set_lines(buf, side == "main" and V.out.text or V.out[side])
    vim.api.nvim_buf_clear_namespace(buf, ns_hl, 0, -1)
    V.dirty = V.dirty or {}
    V.dirty[buf] = true
  end
  highlight(S, V)
  decorate(S, V)
end

--- Drop views of groups that no longer exist. Their buffers must not be on
--- screen when deleted, so call this after the current group is shown.
local function prune_views(S)
  local live = {}
  for _, g in ipairs(S.model.groups) do
    live[g.id] = true
  end
  for gid, V in pairs(S.views) do
    if not live[gid] then
      for _, b in pairs(V.bufs) do
        by_buf[b] = nil
        if vim.api.nvim_buf_is_valid(b) then
          pcall(vim.api.nvim_buf_delete, b, { force = true })
        end
      end
      S.views[gid] = nil
    end
  end
end

local function cursor_location(S)
  local win = vim.api.nvim_get_current_win()
  local V = S.views[S.current]
  if not V or not V.out then
    return nil
  end
  for _, p in ipairs(panes(S)) do
    if p.win == win then
      local row = vim.api.nvim_win_get_cursor(win)[1]
      return { loc = locate(V, row, p.side), row = row }
    end
  end
end

--- Show a group in the diff panes, optionally at a row.
function M.show(S, gid, row)
  local V = S.views[gid]
  if not V then
    return
  end
  S.current = gid
  S.showing = true
  for _, p in ipairs(panes(S)) do
    if p.win and vim.api.nvim_win_is_valid(p.win) then
      local buf = V.bufs[p.side]
      if vim.api.nvim_win_get_buf(p.win) ~= buf then
        vim.api.nvim_win_set_buf(p.win, buf)
      end
      if V.dirty and V.dirty[buf] then
        apply_folds(V, p.win)
        V.dirty[buf] = nil
      end
      if row then
        pcall(vim.api.nvim_win_set_cursor, p.win, { row, 0 })
        vim.api.nvim_win_call(p.win, function()
          vim.cmd("normal! zv")
        end)
      end
    end
  end
  S.showing = false
  if S.layout == "split" then
    pcall(vim.cmd, "syncbind")
  end
  M.winbar(S)
  M.sidebar(S)
end

--- A group buffer arrived in a window some other way: a quickfix jump, or
--- :b. Make it the current group, in the right panes.
function M.on_enter(S, buf)
  if S.showing then
    return
  end
  local owner = by_buf[buf]
  if not owner or M.states[S.tab] ~= S then
    return
  end
  local win = vim.api.nvim_get_current_win()
  local row = vim.api.nvim_win_get_cursor(win)[1]
  vim.schedule(function()
    if win == S.wins.sidebar and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_set_buf(win, S.bufs.sidebar)
    end
    M.show(S, owner.group, row)
    local target = S.wins[owner.side]
    if target and vim.api.nvim_win_is_valid(target) then
      vim.api.nvim_set_current_win(target)
    end
  end)
end

function M.render(S)
  local at = cursor_location(S)
  place_threads(S)
  for _, g in ipairs(S.model.groups) do
    render_group(S, g)
  end
  if not group_index(S, S.current or "") then
    S.current = S.model.groups[1].id
    at = nil
  end
  local row
  if at and at.loc then
    row = find_row(S.views[S.current], at.loc.file, at.loc.side, at.loc.line)
  end
  M.show(S, S.current, row or (at and at.row) or 1)
  prune_views(S)
end

--- Redraw after .code-review changed. A thread can need a context window it
--- did not have, so this recomposes.
function M.refresh_threads(S)
  if not S.model or not S.views[S.current] then
    return
  end
  M.render(S)
  if S.qf_open then
    M.quickfix(S, false)
  end
end

-- Winbar, status column and folds ---------------------------------------------------

local function bar_escape(s)
  return (s:gsub("%%", "%%%%"))
end

--- Group title, and the file the cursor is in, on every diff pane.
function M.winbar(S)
  local V = S.views[S.current]
  if not V or not V.out then
    return
  end
  local idx, g = group_index(S, S.current)
  for _, p in ipairs(panes(S)) do
    if p.win and vim.api.nvim_win_is_valid(p.win) then
      local row = vim.api.nvim_win_get_cursor(p.win)[1]
      local file
      for r = math.min(row, #V.out.rows), 1, -1 do
        local meta = V.out.rows[r]
        if meta.file then
          file = meta.file
          break
        end
      end
      local bar = ("%%#ReviewGroupTitle# %d/%d %s%%*"):format(idx, #S.model.groups, bar_escape(g.label))
      if file then
        bar = bar .. "  %#ReviewFilePath#" .. bar_escape(file) .. "%*"
      end
      vim.wo[p.win].winbar = bar
    end
  end
end

function M.statuscol()
  local win = vim.g.statusline_winid
  local owner = by_buf[vim.api.nvim_win_get_buf(win)]
  if not owner then
    return ""
  end
  local S, side = owner.state, owner.side
  local V = S.views[owner.group]
  local blank = string.rep(" ", gutter(S, side))
  if not V or not V.out or vim.v.virtnum ~= 0 then
    return blank
  end
  local w = S.numw or 4
  local lnum = vim.v.lnum
  local r = V.out.rows[lnum]
  if not r then
    return blank
  end
  local function num(n)
    return n and ("%" .. w .. "d"):format(n) or string.rep(" ", w)
  end
  -- Removed and added lines say so by their background, numbers included.
  local function hl(kind)
    return kind == "del" and "%#ReviewDelete#" or kind == "add" and "%#ReviewAdd#" or "%#ReviewLineNr#"
  end
  if side == "main" then
    if r.kind == "del" or r.kind == "add" or r.kind == "ctx" or r.kind == "foreign" then
      return hl(r.kind) .. num(r.old) .. " " .. num(r.new) .. " %*"
    end
    return blank
  end
  if r.kind ~= "pair" then
    return blank
  end
  local cell = side == "left" and r.l or r.r
  if cell.kind == "filler" then
    return blank
  end
  return hl(cell.kind) .. num(cell.line) .. " %*"
end

function M.foldtext()
  local line = vim.fn.getline(vim.v.foldstart)
  return ("▸ %s  (%d lines, za to open)"):format(line, vim.v.foldend - vim.v.foldstart)
end

local function setup_diff_win(win)
  local wo = vim.wo[win]
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = "no"
  wo.foldcolumn = "0"
  wo.wrap = false
  wo.list = false
  wo.cursorline = true
  wo.spell = false
  wo.foldmethod = "manual"
  wo.foldenable = true
  wo.foldtext = "v:lua.require'review.view'.foldtext()"
  wo.fillchars = "fold: ,eob: "
  wo.statuscolumn = "%!v:lua.require'review.view'.statuscol()"
end

-- Sidebar ------------------------------------------------------------------------------

--- A group's files as a tree, with single-child directories joined:
--- { {depth, name, path|nil}, ... } in file order.
local function file_tree(paths)
  local root = { children = {}, order = {} }
  for _, path in ipairs(paths) do
    local node = root
    local parts = vim.split(path, "/", { plain = true })
    for i, part in ipairs(parts) do
      if not node.children[part] then
        node.children[part] = { name = part, children = {}, order = {}, path = i == #parts and path or nil }
        table.insert(node.order, part)
      end
      node = node.children[part]
    end
  end
  local out = {}
  local function walk(node, depth)
    for _, key in ipairs(node.order) do
      local child = node.children[key]
      local name = child.name
      while not child.path and #child.order == 1 and not child.children[child.order[1]].path do
        child = child.children[child.order[1]]
        name = name .. "/" .. child.name
      end
      if child.path then
        out[#out + 1] = { depth = depth, name = name, path = child.path }
      else
        out[#out + 1] = { depth = depth, name = name .. "/" }
        walk(child, depth + 1)
      end
    end
  end
  walk(root, 0)
  return out
end
M._file_tree = file_tree

function M.sidebar(S)
  local buf = S.bufs.sidebar
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local lines, marks, spans, rows = {}, {}, {}, {}
  local function add(text, hl, target)
    lines[#lines + 1] = text
    if hl then
      marks[#marks + 1] = { #lines, hl }
    end
    rows[#lines] = target
  end
  --- Append `+a −r` to the last line, coloured, then any extra chunks.
  local function stat(a, r, extra)
    local n = #lines
    for _, c in ipairs({ { ("+%d"):format(a), "ReviewAddSign" }, { " " }, { ("−%d"):format(r), "ReviewDeleteSign" }, unpack(extra or {}) }) do
      local s = #lines[n]
      lines[n] = lines[n] .. c[1]
      if c[2] then
        spans[#spans + 1] = { n, s, #lines[n], c[2] }
      end
    end
  end
  add(S.title, "Title")
  add("")
  local current_row
  if S.model then
    local counts = {}
    for _, p in ipairs(S.placed or {}) do
      if p.group and p.thread.status ~= "resolved" then
        counts[p.group] = (counts[p.group] or 0) + 1
      end
    end
    for n, g in ipairs(S.model.groups) do
      local st = group_stats(S, g)
      local is_current = g.id == S.current
      local target = { group = g.id }
      add(("%s %d. %s"):format(is_current and "▾" or "▸", n, g.label), EFFORT_HL[g.effort] or "Title", target)
      if is_current then
        current_row = #lines
        marks[#marks + 1] = { #lines, "ReviewCurrent" }
      end
      if is_current then
        for _, node in ipairs(file_tree(st.order)) do
          local indent = string.rep("  ", node.depth + 2)
          if node.path then
            local fs = st.files[node.path]
            add(indent .. node.name .. "  ", nil, { group = g.id, file = node.path })
            stat(fs.added, fs.removed)
          else
            add(indent .. node.name, "ReviewDir", target)
          end
        end
      else
        add(("    %d files · %d hunks · "):format(#st.order, st.hunks), "ReviewMeta", target)
        stat(st.added, st.removed, counts[g.id] and { { (" · %d threads"):format(counts[g.id]), "ReviewActionRequired" } })
      end
    end
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns_side, 0, -1)
  for _, m in ipairs(marks) do
    pcall(vim.api.nvim_buf_set_extmark, buf, ns_side, m[1] - 1, 0, { line_hl_group = m[2] })
  end
  for _, s in ipairs(spans) do
    pcall(vim.api.nvim_buf_set_extmark, buf, ns_side, s[1] - 1, s[2], { end_col = s[3], hl_group = s[4], priority = 200 })
  end
  S.sidebar_rows = rows
  local win = S.wins.sidebar
  if current_row and win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_get_current_win() ~= win then
    pcall(vim.api.nvim_win_set_cursor, win, { current_row, 0 })
  end
end

-- Progress ------------------------------------------------------------------------------

local SPIN = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

local function progress_draw(S)
  local p = S.progress
  if not p then
    return
  end
  p.frame = p.frame + 1
  local secs = math.floor((vim.uv.now() - p.started) / 1000)
  local text = (" %s %s  %d:%02d "):format(SPIN[p.frame % #SPIN + 1], S.status, math.floor(secs / 60), secs % 60)
  local anchor = S.wins.main or S.wins.right
  if not anchor or not vim.api.nvim_win_is_valid(anchor) then
    return
  end
  if not p.buf or not vim.api.nvim_buf_is_valid(p.buf) then
    p.buf = vim.api.nvim_create_buf(false, true)
  end
  vim.api.nvim_buf_set_lines(p.buf, 0, -1, false, { text })
  local cfg = {
    relative = "win",
    win = anchor,
    anchor = "NE",
    row = 0,
    col = vim.api.nvim_win_get_width(anchor),
    width = vim.fn.strdisplaywidth(text),
    height = 1,
    style = "minimal",
    border = "rounded",
    focusable = false,
    zindex = 50,
  }
  if p.win and vim.api.nvim_win_is_valid(p.win) then
    vim.api.nvim_win_set_config(p.win, cfg)
  else
    p.win = vim.api.nvim_open_win(p.buf, false, cfg)
  end
end

local function progress_start(S)
  if S.progress then
    return
  end
  S.progress = { started = vim.uv.now(), frame = 0, timer = vim.uv.new_timer() }
  S.progress.timer:start(0, 120, vim.schedule_wrap(function()
    progress_draw(S)
  end))
end

local function progress_stop(S)
  local p = S.progress
  if not p then
    return
  end
  S.progress = nil
  p.timer:stop()
  p.timer:close()
  if p.win and vim.api.nvim_win_is_valid(p.win) then
    vim.api.nvim_win_close(p.win, true)
  end
  if p.buf and vim.api.nvim_buf_is_valid(p.buf) then
    vim.api.nvim_buf_delete(p.buf, { force = true })
  end
end

-- Navigation -----------------------------------------------------------------------------

local function diff_pane(S)
  local win = vim.api.nvim_get_current_win()
  for _, p in ipairs(panes(S)) do
    if p.win == win then
      return p
    end
  end
  return panes(S)[1]
end

local function goto_row(S, row)
  local p = diff_pane(S)
  if not p.win or not vim.api.nvim_win_is_valid(p.win) then
    return
  end
  vim.api.nvim_set_current_win(p.win)
  vim.api.nvim_win_set_cursor(p.win, { row, 0 })
  vim.cmd("normal! zv")
end

local function jump(S, rows, dir)
  table.sort(rows)
  local cur = vim.api.nvim_win_get_cursor(0)[1]
  if dir > 0 then
    for _, r in ipairs(rows) do
      if r > cur then
        goto_row(S, r)
        return true
      end
    end
  else
    for i = #rows, 1, -1 do
      if rows[i] < cur then
        goto_row(S, rows[i])
        return true
      end
    end
  end
  return false
end

function M.next_group(S, dir)
  local idx = group_index(S, S.current)
  local g = S.model.groups[idx + dir]
  if g then
    local p = diff_pane(S)
    M.show(S, g.id, 1)
    if p.win and vim.api.nvim_win_is_valid(p.win) then
      vim.api.nvim_set_current_win(p.win)
    end
  end
end

function M.next_hunk(S, dir)
  local V = S.views[S.current]
  local starts, prev = {}, nil
  for i, r in ipairs(V.out.rows) do
    if r.hunk and r.hunk ~= prev then
      starts[#starts + 1] = i
    end
    prev = r.hunk
  end
  jump(S, starts, dir)
end

--- Scroll so a file's header is at the top. The header hangs below the row
--- before the file, so that row is the top line.
local function file_to_top(S, row)
  for _, p in ipairs(panes(S)) do
    if p.win and vim.api.nvim_win_is_valid(p.win) then
      vim.api.nvim_win_call(p.win, function()
        vim.fn.winrestview({ topline = math.max(row - 1, 1), topfill = 0 })
      end)
    end
  end
end

function M.next_file(S, dir)
  if jump(S, vim.tbl_values(S.views[S.current].file_rows), dir) then
    file_to_top(S, vim.api.nvim_win_get_cursor(0)[1])
  end
end

--- Next thread in this group, then in the groups after it.
function M.next_thread(S, dir)
  if jump(S, vim.tbl_keys(S.views[S.current].thread_rows or {}), dir) then
    return
  end
  local idx = group_index(S, S.current)
  local n = #S.model.groups
  for step = 1, n - 1 do
    local g = S.model.groups[(idx - 1 + dir * step) % n + 1]
    local rows = vim.tbl_keys(S.views[g.id].thread_rows or {})
    if #rows > 0 then
      table.sort(rows)
      local p = diff_pane(S)
      M.show(S, g.id, dir > 0 and rows[1] or rows[#rows])
      if p.win and vim.api.nvim_win_is_valid(p.win) then
        vim.api.nvim_set_current_win(p.win)
      end
      return
    end
  end
end

--- Threads into the quickfix list, in reading order: placed ones point into
--- their group's buffer, orphaned and outside ones at the file itself.
function M.quickfix(S, open)
  local items = {}
  for _, g in ipairs(S.model.groups) do
    local V = S.views[g.id]
    local rows = vim.tbl_keys(V.thread_rows or {})
    table.sort(rows)
    for _, row in ipairs(rows) do
      for _, entry in ipairs(V.thread_rows[row]) do
        local t = entry.placed.thread
        local first = t.comments[1] or { author = "?", text = "" }
        local side = S.layout ~= "split" and "main" or (t.side == "old" and "left" or "right")
        items[#items + 1] = {
          bufnr = V.bufs[side],
          lnum = row,
          text = ("%s:%d [%s] %s: %s"):format(t.file, entry.placed.line_start, t.status, first.author, (first.text:gsub("\n.*", ""))),
        }
      end
    end
  end
  for _, p in ipairs(S.placed) do
    if p.state == "orphaned" or p.state == "outside" then
      local t = p.thread
      local first = t.comments[1] or { author = "?", text = "" }
      items[#items + 1] = {
        filename = S.root .. "/" .. t.file,
        lnum = p.line_start,
        text = ("[%s, %s] %s: %s"):format(t.status, p.state, first.author, (first.text:gsub("\n.*", ""))),
      }
    end
  end
  vim.fn.setqflist({}, " ", { title = "review threads", items = items })
  S.qf_open = true
  if open ~= false then
    vim.cmd("botright copen")
  end
end

-- Comments ------------------------------------------------------------------------------

--- A scratch Markdown buffer; :w hands its text to `on_save`.
local function compose_window(title, on_save)
  local origin = vim.api.nvim_get_current_win()
  vim.cmd("botright new")
  local win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_win_set_height(0, 10)
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "markdown"
  vim.api.nvim_buf_set_name(buf, ("review://comment/%d"):format(buf))
  vim.wo.winbar = bar_escape(title) .. "  (:w saves, :q cancels)"
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function()
      local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
      if text == "" then
        vim.notify("review.nvim: empty comment not saved", vim.log.levels.WARN)
        return
      end
      vim.bo[buf].modified = false
      -- After the write command returns: closing the window wipes the
      -- buffer (bufhidden=wipe). :bwipe on the current buffer would leave
      -- the window open on an empty buffer instead.
      vim.schedule(function()
        if vim.api.nvim_win_is_valid(win) then
          vim.api.nvim_win_close(win, true)
        end
        -- Focus first: the redraw that saving causes keeps the cursor of
        -- the current window.
        if vim.api.nvim_win_is_valid(origin) then
          vim.api.nvim_set_current_win(origin)
        end
        on_save(text)
      end)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    callback = function()
      vim.schedule(function()
        if vim.api.nvim_win_is_valid(origin) then
          vim.api.nvim_set_current_win(origin)
        end
      end)
    end,
  })
  vim.cmd("startinsert")
end

function M.comment(S, first_row, last_row)
  local V = S.views[S.current]
  local p = diff_pane(S)
  local a, b = locate(V, first_row, p.side), locate(V, last_row, p.side)
  if not a or not b or a.file ~= b.file or a.side ~= b.side then
    vim.notify("review.nvim: select code lines of one file and one side", vim.log.levels.WARN)
    return
  end
  local ls, le = math.min(a.line, b.line), math.max(a.line, b.line)
  local text = S.sides[a.file] and S.sides[a.file][a.side] or {}
  local ctx = vim.list_slice(text, ls, le)
  local where = ("%s:%s%s"):format(a.file, ls == le and ls or (ls .. "-" .. le), a.side == "old" and " (removed)" or "")
  compose_window("Comment on " .. where, function(body)
    local now, usec = vim.uv.gettimeofday()
    local t = threads.new({
      file = a.file,
      line_start = ls,
      line_end = le,
      side = a.side,
      author = S.opts.author,
      text = body,
      lines = ctx,
      lang = a.file:match("%.([%w_]+)$"),
      now = now,
      ms = math.floor(usec / 1000),
    })
    threads.save(S.root, t)
    M.watch(S)
    M.refresh_threads(S)
  end)
end

local function thread_at_cursor(S)
  local V = S.views[S.current]
  local row = vim.api.nvim_win_get_cursor(0)[1]
  -- The box sits under its last line; also accept the row just below it.
  local list = V.thread_rows and (V.thread_rows[row] or V.thread_rows[row - 1])
  return list and list[1].placed
end

function M.reply(S)
  local p = thread_at_cursor(S)
  if not p then
    vim.notify("review.nvim: no thread on this line", vim.log.levels.WARN)
    return
  end
  local first = p.thread.comments[1]
  compose_window(("Reply to %s: %s"):format(first.author, (first.text:gsub("\n.*", ""))), function(body)
    table.insert(p.thread.comments, { author = S.opts.author, time = threads.timestamp(), text = body })
    -- Whoever replies hands the thread back to the builder.
    threads.save(S.root, p.thread, "action-required")
    M.refresh_threads(S)
  end)
end

function M.toggle_resolved(S)
  local p = thread_at_cursor(S)
  if not p then
    vim.notify("review.nvim: no thread on this line", vim.log.levels.WARN)
    return
  end
  threads.save(S.root, p.thread, p.thread.status == "resolved" and "action-required" or "resolved")
  M.refresh_threads(S)
end

function M.open_file(S)
  local V = S.views[S.current]
  local p = diff_pane(S)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local loc = locate(V, row, p.side)
  local r = V.out.rows[row]
  local file = (loc and loc.file) or (r and r.file)
  if not file then
    return
  end
  local line = loc and loc.side == "new" and loc.line or 1
  if loc and loc.side == "old" then
    line = compose.old_to_new(S.model.hunks_of_file[file], loc.line)
  end
  vim.cmd("tabnew " .. vim.fn.fnameescape(S.root .. "/" .. file))
  pcall(vim.api.nvim_win_set_cursor, 0, { math.max(line, 1), 0 })
end

-- Watching .code-review --------------------------------------------------------------------

function M.watch(S)
  if S.watcher then
    return
  end
  local dir = threads.dir(S.root)
  if vim.fn.isdirectory(dir) == 0 then
    return
  end
  local timer = vim.uv.new_timer()
  S.watcher = vim.uv.new_fs_event()
  S.watch_timer = timer
  S.watcher:start(dir, {}, function()
    timer:stop()
    timer:start(150, 0, vim.schedule_wrap(function()
      if M.states[S.tab] == S then
        M.refresh_threads(S)
      end
    end))
  end)
end

-- Layout ---------------------------------------------------------------------------------

function M.set_layout(S, layout)
  local at = cursor_location(S)
  local anchor = S.wins.main or S.wins.right
  -- Show a placeholder first, so no window holds a buffer of the old layout.
  S.layout = layout
  if layout == "split" then
    S.wins.right, S.wins.main = anchor, nil
    vim.api.nvim_set_current_win(anchor)
    vim.cmd("leftabove vsplit")
    S.wins.left = vim.api.nvim_get_current_win()
    for _, w in ipairs({ S.wins.left, S.wins.right }) do
      setup_diff_win(w)
      vim.wo[w].scrollbind = true
      vim.wo[w].cursorbind = true
    end
  else
    if S.wins.left and vim.api.nvim_win_is_valid(S.wins.left) then
      vim.api.nvim_win_close(S.wins.left, true)
    end
    S.wins.left, S.wins.right, S.wins.main = nil, nil, anchor
    setup_diff_win(anchor)
    vim.wo[anchor].scrollbind = false
    vim.wo[anchor].cursorbind = false
  end
  vim.cmd("wincmd =")
  vim.api.nvim_win_set_width(S.wins.sidebar, S.opts.sidebar_width)
  if S.model then
    -- Buffers of the other layout are dropped; render makes this layout's.
    for _, V in pairs(S.views) do
      for side, b in pairs(V.bufs) do
        if not vim.tbl_contains(sides_of(S), side) then
          by_buf[b] = nil
          V.bufs[side] = nil
          vim.schedule(function()
            if vim.api.nvim_buf_is_valid(b) then
              pcall(vim.api.nvim_buf_delete, b, { force = true })
            end
          end)
        end
      end
    end
    M.render(S)
    if at and at.loc then
      local row = find_row(S.views[S.current], at.loc.file, at.loc.side, at.loc.line)
      if row then
        M.show(S, S.current, row)
      end
    end
  end
end

function M.toggle_layout(S)
  M.set_layout(S, S.layout == "split" and "unified" or "split")
end

-- Keys -----------------------------------------------------------------------------------

function M.keymaps(S, buf)
  local function map(mode, lhs, fn, desc)
    vim.keymap.set(mode, lhs, fn, { buffer = buf, nowait = true, silent = true, desc = "review: " .. desc })
  end
  map("n", "q", function()
    M.close(S)
  end, "close")
  map("n", "t", function()
    M.toggle_layout(S)
  end, "toggle unified/split")
  map("n", "R", function()
    M.group(S, true)
  end, "group again, skipping the cache")
  map("n", "]g", function()
    M.next_group(S, 1)
  end, "next group")
  map("n", "[g", function()
    M.next_group(S, -1)
  end, "previous group")
  map("n", "]f", function()
    M.next_file(S, 1)
  end, "next file")
  map("n", "[f", function()
    M.next_file(S, -1)
  end, "previous file")
  map("n", "]c", function()
    M.next_hunk(S, 1)
  end, "next hunk")
  map("n", "[c", function()
    M.next_hunk(S, -1)
  end, "previous hunk")
  map("n", "]r", function()
    M.next_thread(S, 1)
  end, "next thread")
  map("n", "[r", function()
    M.next_thread(S, -1)
  end, "previous thread")
  map("n", "<leader>rl", function()
    M.quickfix(S)
  end, "threads to quickfix")
  -- Keys that act on the line under the cursor exist only in diff buffers;
  -- in the sidebar a cursor row is not a code line.
  if by_buf[buf] and by_buf[buf].side ~= "sidebar" then
    map("n", "<leader>rc", function()
      local r = vim.api.nvim_win_get_cursor(0)[1]
      M.comment(S, r, r)
    end, "comment on line")
    map("x", "<leader>rc", function()
      local a, b = vim.fn.line("v"), vim.fn.line(".")
      vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
      M.comment(S, math.min(a, b), math.max(a, b))
    end, "comment on lines")
    map("n", "<leader>rr", function()
      M.reply(S)
    end, "reply to thread")
    map("n", "<leader>ro", function()
      M.toggle_resolved(S)
    end, "resolve or reopen thread")
    map("n", "gf", function()
      M.open_file(S)
    end, "open file at line")
  end
  map("n", "g?", function()
    local keys = {}
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
      if m.desc and vim.startswith(m.desc, "review: ") then
        keys[#keys + 1] = ("%-12s %s"):format(vim.fn.keytrans(m.lhs), m.desc:sub(9))
      end
    end
    table.sort(keys)
    vim.notify(table.concat(keys, "\n"), vim.log.levels.INFO)
  end, "help")
  vim.api.nvim_create_autocmd("CursorMoved", {
    buffer = buf,
    callback = function()
      if by_buf[buf] and by_buf[buf].side ~= "sidebar" then
        M.winbar(S)
      end
    end,
  })
end

--- <CR> in the sidebar: show that group, or that file in its group.
function M.select(S)
  local target = S.sidebar_rows and S.sidebar_rows[vim.api.nvim_win_get_cursor(0)[1]]
  if not target or not S.views[target.group] then
    return
  end
  local V = S.views[target.group]
  local row = target.file and V.file_rows[target.file] or 1
  M.show(S, target.group, row)
  local p = panes(S)[#panes(S)]
  if target.file and p.win and vim.api.nvim_win_is_valid(p.win) then
    vim.api.nvim_set_current_win(p.win)
    file_to_top(S, row)
  end
end

local function sidebar_keymaps(S, buf)
  M.keymaps(S, buf)
  vim.keymap.set("n", "<CR>", function()
    M.select(S)
  end, { buffer = buf, desc = "review: show group or file" })
end

-- Lifecycle ----------------------------------------------------------------------------------

function M.group(S, fresh)
  S.status = "grouping…"
  S.group_error = nil
  progress_start(S)
  M.sidebar(S)
  S.rpc:request("group", { fresh = fresh or false }, function(err)
    if err then
      progress_stop(S)
      S.status = "grouping failed"
      S.group_error = err
      M.sidebar(S)
    end
  end)
end

function M._apply_grouped(S, doc)
  if model_mod.apply_groups(S.model, doc) then
    S.status = ("%d groups"):format(#S.model.groups)
    S.current = nil
    M.render(S)
  else
    S.status = "grouping was for other hunks; press R"
    M.sidebar(S)
  end
end

local function on_event(S, name, p)
  if not S.model or p.generation ~= S.model.generation then
    return
  end
  if name == "progress" then
    if p.stage == "grouping" then
      local who = S.opts.backend .. (S.opts.model and (" · " .. S.opts.model) or "")
      S.status = p.cached and "loading the cached grouping" or ("grouping with " .. who)
    elseif p.stage == "retrying" then
      S.status = "the answer was not valid JSON; asking again"
    elseif p.stage ~= "done" then
      S.status = p.stage
    end
    M.sidebar(S)
  elseif name == "grouped" then
    progress_stop(S)
    M._apply_grouped(S, p.document)
  elseif name == "group_failed" then
    progress_stop(S)
    S.status = "grouping failed (R retries)"
    S.group_error = p.error
    if S.views.all then
      render_group(S, S.model.groups[1])
      M.show(S, S.current)
    end
    vim.notify("review.nvim: grouping failed:\n" .. p.error, vim.log.levels.ERROR)
  end
end

function M.close(S)
  M.states[S.tab] = nil
  progress_stop(S)
  if S.watcher then
    S.watcher:stop()
    S.watch_timer:stop()
  end
  if S.rpc then
    S.rpc:stop()
  end
  local bufs = { S.bufs.sidebar }
  for _, V in pairs(S.views) do
    vim.list_extend(bufs, vim.tbl_values(V.bufs))
  end
  if vim.api.nvim_tabpage_is_valid(S.tab) then
    if #vim.api.nvim_list_tabpages() == 1 then
      vim.cmd("tabnew")
    end
    pcall(vim.cmd, "tabclose " .. vim.api.nvim_tabpage_get_number(S.tab))
  end
  for _, b in ipairs(bufs) do
    by_buf[b] = nil
    if b and vim.api.nvim_buf_is_valid(b) then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
end

--- Open a review. `params` is dfrn's `open` request; `title` names it.
function M.open(params, title, opts)
  hl_defaults()
  local root = vim.trim(vim.fn.system({ "git", "rev-parse", "--show-toplevel" }))
  if vim.v.shell_error ~= 0 then
    vim.notify("review.nvim: not in a git repository", vim.log.levels.ERROR)
    return
  end
  vim.cmd("tabnew")
  local S = {
    tab = vim.api.nvim_get_current_tabpage(),
    root = root,
    opts = opts,
    layout = opts.layout,
    title = title,
    status = "opening…",
    sides = {},
    syntax = {},
    placed = {},
    views = {},
    bufs = {},
    wins = {},
  }
  M.states[S.tab] = S
  -- Sidebar on the left, diff to its right.
  S.wins.main = vim.api.nvim_get_current_win()
  local scratch = vim.api.nvim_get_current_buf()
  setup_diff_win(S.wins.main)
  vim.cmd("topleft vsplit")
  S.wins.sidebar = vim.api.nvim_get_current_win()
  S.bufs.sidebar = vim.api.nvim_create_buf(false, true)
  vim.bo[S.bufs.sidebar].modifiable = false
  vim.bo[S.bufs.sidebar].filetype = "review-sidebar"
  vim.api.nvim_win_set_buf(S.wins.sidebar, S.bufs.sidebar)
  by_buf[S.bufs.sidebar] = { state = S, side = "sidebar" }
  sidebar_keymaps(S, S.bufs.sidebar)
  local wo = vim.wo[S.wins.sidebar]
  wo.wrap = false
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = "no"
  wo.winfixwidth = true
  wo.cursorline = true
  vim.api.nvim_win_set_width(S.wins.sidebar, opts.sidebar_width)
  if opts.layout == "split" then
    M.set_layout(S, "split")
  end
  M.sidebar(S)
  vim.api.nvim_set_current_win(S.wins.main or S.wins.right)

  local cmd = { opts.dfrn, "serve", "--repo", root, "--backend", opts.backend }
  if opts.model then
    vim.list_extend(cmd, { "--model", opts.model })
  end
  S.rpc = rpc.start(cmd, root, function(name, p)
    on_event(S, name, p)
  end)
  vim.api.nvim_create_autocmd("TabClosed", {
    callback = function()
      if M.states[S.tab] == S and not vim.api.nvim_tabpage_is_valid(S.tab) then
        M.close(S)
        return true
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinResized", {
    callback = function()
      if M.states[S.tab] ~= S then
        return true
      end
      if S.model and vim.api.nvim_get_current_tabpage() == S.tab then
        for _, V in pairs(S.views) do
          decorate(S, V)
        end
      end
    end,
  })

  S.rpc:request("open", params, function(err, res)
    if err then
      S.status = "failed"
      M.sidebar(S)
      vim.notify("review.nvim: " .. err, vim.log.levels.ERROR)
      return
    end
    S.model = model_mod.new(res)
    local paths = vim.deepcopy(S.model.file_order)
    if #paths == 0 then
      S.status = "nothing to review"
      M.sidebar(S)
      return
    end
    S.rpc:request("file_sides", { paths = paths }, function(err2, sides)
      if err2 then
        vim.notify("review.nvim: " .. err2, vim.log.levels.ERROR)
        return
      end
      local maxn = 0
      for path, s in pairs(sides) do
        S.sides[path] = s.binary and { binary = true } or { old = split_text(s.old), new = split_text(s.new) }
        maxn = math.max(maxn, #(S.sides[path].old or {}), #(S.sides[path].new or {}))
      end
      S.numw = math.max(3, #tostring(maxn))
      S.status = "ungrouped"
      progress_start(S)
      M.render(S)
      if vim.api.nvim_buf_is_valid(scratch) then
        pcall(vim.api.nvim_buf_delete, scratch, { force = true })
      end
      M.watch(S)
      M.group(S, false)
    end)
  end)
  return S
end

return M
