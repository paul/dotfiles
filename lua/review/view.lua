-- The review tab: a sidebar of groups and one composed diff buffer (two in
-- split layout) holding every group in reading order.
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
---@type table<integer, {state: table, side: string}> buffer -> state
local by_buf = {}

local function hl_defaults()
  local links = {
    ReviewGroupLine = "TabLineSel",
    ReviewFileLine = "Folded",
    ReviewGap = "Comment",
    ReviewDescription = "Comment",
    ReviewAdd = "DiffAdd",
    ReviewDelete = "DiffDelete",
    ReviewAddText = "DiffText",
    ReviewDeleteText = "DiffText",
    ReviewFiller = "NonText",
    ReviewForeign = "Comment",
    ReviewLineNr = "LineNr",
    ReviewThreadBorder = "FloatBorder",
    ReviewThreadAuthor = "Title",
    ReviewThreadBody = "Normal",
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
end

local STATUS_HL = {
  ["action-required"] = "ReviewActionRequired",
  ["waiting-review"] = "ReviewWaitingReview",
  resolved = "ReviewResolved",
}
local EFFORT_HL = { focus = "ReviewFocus", skim = "ReviewSkim", noise = "ReviewNoise" }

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

-- Rows -----------------------------------------------------------------------

--- The code location a row shows in a given buffer side.
--- Returns { file, side = "old"|"new", line } or nil.
local function locate(S, row, bufside)
  local r = S.out.rows[row]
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

local function index_rows(S)
  local idx = {}
  local function add(file, side, line, row)
    if not line then
      return
    end
    local k = file .. "\0" .. side .. "\0" .. line
    idx[k] = idx[k] or {}
    table.insert(idx[k], row)
  end
  for i, r in ipairs(S.out.rows) do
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
  S.row_index = idx
end

local function find_row(S, file, side, line, group)
  local rows = S.row_index[file .. "\0" .. side .. "\0" .. line]
  if not rows then
    return nil
  end
  for _, r in ipairs(rows) do
    if S.out.rows[r].group == group then
      return r
    end
  end
  return rows[1]
end

-- Threads --------------------------------------------------------------------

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
    for _, id in ipairs(g.hunks) do
      group_of[id] = g.id
    end
    for _, id in ipairs(g.folded) do
      group_of[id] = g.id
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
  local hl = STATUS_HL[t.status] or "ReviewThreadBody"
  local state = p.state == "moved" and " · moved" or ""
  local lines = {}
  for n, c in ipairs(t.comments) do
    local head = n == 1 and "╭ " or "├ "
    local tag = n == 1 and { { "  " .. t.status .. state, hl } } or {}
    lines[#lines + 1] = vim.list_extend(
      { { head, "ReviewThreadBorder" }, { c.author, "ReviewThreadAuthor" }, { "  " .. c.time, "ReviewDescription" } },
      tag
    )
    for _, l in ipairs(wrap(c.text, width - 4)) do
      lines[#lines + 1] = { { "│ ", "ReviewThreadBorder" }, { l, "ReviewThreadBody" } }
    end
  end
  lines[#lines + 1] = { { "╰", "ReviewThreadBorder" } }
  return lines
end

-- Rendering --------------------------------------------------------------------

local function diff_buffers(S)
  if S.layout == "split" then
    return { { buf = S.bufs.left, side = "left", win = S.wins.left }, { buf = S.bufs.right, side = "right", win = S.wins.right } }
  end
  return { { buf = S.bufs.main, side = "main", win = S.wins.main } }
end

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
  group = "ReviewGroupLine",
  file = "ReviewFileLine",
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

local function highlight(S)
  for _, d in ipairs(diff_buffers(S)) do
    vim.api.nvim_buf_clear_namespace(d.buf, ns_hl, 0, -1)
  end
  local rows = S.out.rows
  if S.layout == "split" then
    for i, r in ipairs(rows) do
      if r.kind == "pair" then
        for _, d in ipairs(diff_buffers(S)) do
          local cell = d.side == "left" and r.l or r.r
          if cell.kind == "filler" then
            mark(d.buf, i, 0, { virt_text = { { string.rep("╱", 300), "ReviewFiller" } }, virt_text_pos = "overlay" })
          else
            local lh = cell.kind == "del" and "ReviewDelete" or cell.kind == "add" and "ReviewAdd" or nil
            if lh then
              mark(d.buf, i, 0, { line_hl_group = lh, priority = 10 })
            end
            paint_syntax(S, d.buf, i, locate(S, i, d.side))
          end
        end
        if r.l.kind == "del" and r.r.kind == "add" then
          local w = paint.words(S.out.left[i], S.out.right[i])
          paint_words(S.bufs.left, i, w.old, "ReviewDeleteText")
          paint_words(S.bufs.right, i, w.new, "ReviewAddText")
        end
      elseif LINE_HL[r.kind] then
        mark(S.bufs.left, i, 0, { line_hl_group = LINE_HL[r.kind], priority = 10 })
        mark(S.bufs.right, i, 0, { line_hl_group = LINE_HL[r.kind], priority = 10 })
      end
    end
    return
  end
  local buf = S.bufs.main
  local first = {} -- hunk id -> { del = row of first removed line, add = ... }
  for i, r in ipairs(rows) do
    if LINE_HL[r.kind] then
      mark(buf, i, 0, { line_hl_group = LINE_HL[r.kind], priority = 10 })
    end
    local loc = locate(S, i, "main")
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

--- Where prose wraps in a diff pane: the pane's text width, capped so a
--- wide terminal does not stretch a paragraph across it.
--- Cells the status column takes: "old new sign " in unified, "line sign "
--- in each split pane. getwininfo's textoff lags a fresh window, so compute.
local function gutter(S, side)
  local w = S.numw or 4
  return side == "main" and w * 2 + 4 or w + 3
end

local function prose_width(S, d)
  if not d.win or not vim.api.nvim_win_is_valid(d.win) then
    return S.opts.prose_width
  end
  local avail = vim.api.nvim_win_get_width(d.win) - gutter(S, d.side) - 1
  return math.min(avail, S.opts.prose_width)
end

--- Group descriptions and thread boxes, wrapped to the window width.
function M.decorate(S)
  local bufs = diff_buffers(S)
  for _, d in ipairs(bufs) do
    vim.api.nvim_buf_clear_namespace(d.buf, ns_deco, 0, -1)
  end
  local function put(d, row, lines, above)
    pcall(vim.api.nvim_buf_set_extmark, d.buf, ns_deco, row - 1, 0, { virt_lines = lines, virt_lines_above = above })
  end
  -- Every buffer gets the same number of virtual lines at a row, so split
  -- panes stay aligned.
  local function blank(n)
    local l = {}
    for i = 1, n do
      l[i] = { { "", "Normal" } }
    end
    return l
  end
  for n, g in ipairs(S.model.groups) do
    local row = S.out.group_rows[g.id]
    local text = g.description or ""
    if g.reason and g.reason ~= "" then
      text = text .. "\n" .. g.effort .. ": " .. g.reason
    end
    local tags = { ("%d/%d"):format(n, #S.model.groups), g.effort }
    if g.role then
      tags[#tags + 1] = g.role
    end
    for _, d in ipairs(bufs) do
      local lines = {}
      for _, l in ipairs(wrap(text, prose_width(S, d) - 2)) do
        lines[#lines + 1] = { { "  " .. l, "ReviewDescription" } }
      end
      put(d, row, lines)
      pcall(vim.api.nvim_buf_set_extmark, d.buf, ns_deco, row - 1, 0, {
        virt_text = { { "  " .. table.concat(tags, " · "), EFFORT_HL[g.effort] or "ReviewDescription" } },
      })
    end
  end
  S.thread_rows = {}
  for _, p in ipairs(S.placed) do
    p.row = nil
    if p.group and p.state ~= "orphaned" then
      p.row = find_row(S, p.thread.file, p.thread.side, p.line_end, p.group)
    end
    if p.row then
      local own = S.layout ~= "split" and bufs[1] or (p.thread.side == "old" and bufs[1] or bufs[2])
      local box = thread_box(p, prose_width(S, own))
      for _, d in ipairs(bufs) do
        put(d, p.row, d == own and box or blank(#box))
      end
      S.thread_rows[p.row] = S.thread_rows[p.row] or {}
      table.insert(S.thread_rows[p.row], p)
    end
  end
end

local function set_lines(buf, lines)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
end

local function apply_folds(S)
  for _, d in ipairs(diff_buffers(S)) do
    if d.win and vim.api.nvim_win_is_valid(d.win) then
      vim.api.nvim_win_call(d.win, function()
        vim.cmd("silent! normal! zE")
        for _, f in ipairs(S.out.folds) do
          vim.cmd(("silent! %d,%dfold"):format(f[1], f[2]))
        end
      end)
    end
  end
end

local function cursor_location(S)
  local win = vim.api.nvim_get_current_win()
  for _, d in ipairs(diff_buffers(S)) do
    if d.win == win and S.out then
      local row = vim.api.nvim_win_get_cursor(win)[1]
      local loc = locate(S, row, d.side)
      local r = S.out.rows[row]
      return { loc = loc, group = r and r.group, side = d.side }
    end
  end
end

local function restore_cursor(S, at)
  if not at then
    return
  end
  local row
  if at.loc then
    row = find_row(S, at.loc.file, at.loc.side, at.loc.line, at.group)
  end
  row = row or (at.group and S.out.group_rows[at.group])
  if not row then
    return
  end
  for _, d in ipairs(diff_buffers(S)) do
    if d.win and vim.api.nvim_win_is_valid(d.win) then
      pcall(vim.api.nvim_win_set_cursor, d.win, { row, 0 })
    end
  end
end

function M.render(S)
  local at = cursor_location(S)
  place_threads(S)
  S.out = compose.compose(S.model, {
    layout = S.layout,
    context = S.opts.context,
    sides = function(path)
      return S.sides[path]
    end,
    anchors = S.anchors,
  })
  index_rows(S)
  if S.layout == "split" then
    set_lines(S.bufs.left, S.out.left)
    set_lines(S.bufs.right, S.out.right)
  else
    set_lines(S.bufs.main, S.out.text)
  end
  highlight(S)
  M.decorate(S)
  apply_folds(S)
  restore_cursor(S, at)
  M.sidebar(S)
end

--- Redraw threads only: an agent or another editor changed .code-review.
function M.refresh_threads(S)
  if not S.out then
    return
  end
  -- A thread can need a context window it did not have, so recompose.
  M.render(S)
  if S.qf_open then
    M.quickfix(S, false)
  end
end

-- Status column and folds --------------------------------------------------------

function M.statuscol()
  local win = vim.g.statusline_winid
  local entry = by_buf[vim.api.nvim_win_get_buf(win)]
  if not entry or not entry.state.out then
    return ""
  end
  local S, side = entry.state, entry.side
  local w = S.numw or 4
  local blank = string.rep(" ", gutter(S, side))
  if vim.v.virtnum ~= 0 then
    return blank
  end
  local lnum = vim.v.lnum
  local r = S.out.rows[lnum]
  if not r then
    return blank
  end
  local thread = S.thread_rows and S.thread_rows[lnum] and "%#ReviewActionRequired#●%*" or nil
  local function num(n)
    return n and ("%" .. w .. "d"):format(n) or string.rep(" ", w)
  end
  if side == "main" then
    local sign = ({ del = "-", add = "+", foreign = "~" })[r.kind] or " "
    if r.kind == "del" or r.kind == "add" or r.kind == "ctx" or r.kind == "foreign" then
      local hl = r.kind == "del" and "%#ReviewDelete#" or r.kind == "add" and "%#ReviewAdd#" or "%#ReviewLineNr#"
      return hl .. num(r.old) .. " " .. num(r.new) .. "%* " .. (thread or sign) .. " "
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
  local sign = ({ del = "-", add = "+", foreign = "~" })[cell.kind] or " "
  local own = thread and ((side == "left") == (S.thread_rows[lnum][1].thread.side == "old"))
  return "%#ReviewLineNr#" .. num(cell.line) .. "%* " .. (own and thread or sign) .. " "
end

function M.foldtext()
  local entry = by_buf[vim.api.nvim_get_current_buf()]
  local line = vim.fn.getline(vim.v.foldstart)
  local n = vim.v.foldend - vim.v.foldstart
  if entry then
    return ("▸ %s  (%d lines, za to open)"):format(line, n)
  end
  return line
end

local function setup_diff_win(win, buf)
  vim.api.nvim_win_set_buf(win, buf)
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

-- Sidebar ------------------------------------------------------------------------

function M.sidebar(S)
  local buf = S.bufs.sidebar
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local lines, marks, rows = {}, {}, {}
  local function add(text, hl)
    lines[#lines + 1] = text
    if hl then
      marks[#marks + 1] = { #lines, hl }
    end
  end
  add(S.title, "Title")
  local alg = S.model and S.model.diff_algorithm or "myers"
  add(("diff: %s · %s"):format(alg, S.status or ""), "ReviewDescription")
  local open, outside, orphaned = 0, 0, 0
  for _, p in ipairs(S.placed or {}) do
    if p.thread.status ~= "resolved" then
      open = open + 1
      if p.state == "orphaned" then
        orphaned = orphaned + 1
      elseif p.state == "outside" then
        outside = outside + 1
      end
    end
  end
  add(("threads: %d open%s%s"):format(
    open,
    orphaned > 0 and (", %d orphaned"):format(orphaned) or "",
    outside > 0 and (", %d outside the diff"):format(outside) or ""
  ), open > 0 and "ReviewActionRequired" or "ReviewDescription")
  add("")
  if S.model then
    local counts = {}
    for _, p in ipairs(S.placed or {}) do
      if p.group and p.thread.status ~= "resolved" then
        counts[p.group] = (counts[p.group] or 0) + 1
      end
    end
    for n, g in ipairs(S.model.groups) do
      local files = {}
      for _, id in ipairs(g.hunks) do
        files[S.model.hunks[id].file] = true
      end
      for _, id in ipairs(g.folded) do
        files[S.model.hunks[id].file] = true
      end
      rows[#lines + 1] = g.id
      add(("%d. %s"):format(n, g.label), EFFORT_HL[g.effort] or "Title")
      rows[#lines + 1] = g.id
      local tags = { g.effort }
      if g.role then
        tags[#tags + 1] = g.role
      end
      tags[#tags + 1] = ("%d files · %d hunks"):format(vim.tbl_count(files), #g.hunks + #g.folded)
      if counts[g.id] then
        tags[#tags + 1] = ("%d threads"):format(counts[g.id])
      end
      add("   " .. table.concat(tags, " · "), "ReviewDescription")
      if g.description and g.description ~= "" then
        rows[#lines + 1] = g.id
        add("   " .. g.description)
      end
      add("")
    end
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns_side, 0, -1)
  for _, m in ipairs(marks) do
    pcall(vim.api.nvim_buf_set_extmark, buf, ns_side, m[1] - 1, 0, { line_hl_group = m[2] })
  end
  S.sidebar_rows = rows
end

-- Navigation ----------------------------------------------------------------------

local function current_diff(S)
  local win = vim.api.nvim_get_current_win()
  for _, d in ipairs(diff_buffers(S)) do
    if d.win == win then
      return d
    end
  end
  return diff_buffers(S)[1]
end

local function goto_row(S, row)
  local d = current_diff(S)
  if not d.win or not vim.api.nvim_win_is_valid(d.win) then
    return
  end
  vim.api.nvim_set_current_win(d.win)
  vim.api.nvim_win_set_cursor(d.win, { row, 0 })
  vim.cmd("normal! zv")
end

local function jump(S, rows, dir)
  table.sort(rows)
  local cur = vim.api.nvim_win_get_cursor(0)[1]
  if dir > 0 then
    for _, r in ipairs(rows) do
      if r > cur then
        return goto_row(S, r)
      end
    end
  else
    for i = #rows, 1, -1 do
      if rows[i] < cur then
        return goto_row(S, rows[i])
      end
    end
  end
end

function M.next_group(S, dir)
  jump(S, vim.tbl_values(S.out.group_rows), dir)
  vim.cmd("normal! zt")
end

function M.next_hunk(S, dir)
  local starts, prev = {}, nil
  for i, r in ipairs(S.out.rows) do
    if r.hunk and r.hunk ~= prev then
      starts[#starts + 1] = i
    end
    prev = r.hunk
  end
  jump(S, starts, dir)
end

function M.next_thread(S, dir)
  jump(S, vim.tbl_keys(S.thread_rows or {}), dir)
end

--- Threads into the quickfix list: placed ones point into the review buffer,
--- orphaned and outside ones at the file itself.
function M.quickfix(S, open)
  local items = {}
  local placed = vim.deepcopy(S.placed, true)
  table.sort(placed, function(a, b)
    return (a.row or math.huge) < (b.row or math.huge)
  end)
  for _, p in ipairs(placed) do
    local t = p.thread
    local first = t.comments[1] or { author = "?", text = "" }
    local text = ("[%s%s] %s: %s"):format(
      t.status,
      (p.state == "orphaned" or p.state == "outside") and (", " .. p.state) or "",
      first.author,
      (first.text:gsub("\n.*", ""))
    )
    if p.row then
      local d = S.layout == "split" and (t.side == "old" and S.bufs.left or S.bufs.right) or S.bufs.main
      items[#items + 1] = { bufnr = d, lnum = p.row, text = t.file .. ":" .. p.line_start .. " " .. text }
    else
      items[#items + 1] = { filename = S.root .. "/" .. t.file, lnum = p.line_start, text = text }
    end
  end
  vim.fn.setqflist({}, " ", { title = "review threads", items = items })
  S.qf_open = true
  if open ~= false then
    vim.cmd("botright copen")
  end
end

-- Comments ------------------------------------------------------------------------

--- A scratch Markdown buffer; :w hands its text to `on_save`.
local function compose_window(title, on_save)
  local origin = vim.api.nvim_get_current_win()
  vim.cmd("botright new")
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_win_set_height(0, 10)
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "markdown"
  vim.api.nvim_buf_set_name(buf, ("review://comment/%d"):format(buf))
  vim.wo.winbar = title .. "  (:w saves, :q cancels)"
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function()
      local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
      if text == "" then
        vim.notify("review.nvim: empty comment not saved", vim.log.levels.WARN)
        return
      end
      vim.bo[buf].modified = false
      on_save(text)
      vim.cmd("bwipe! " .. buf)
      if vim.api.nvim_win_is_valid(origin) then
        vim.api.nvim_set_current_win(origin)
      end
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
  local d = current_diff(S)
  local a, b = locate(S, first_row, d.side), locate(S, last_row, d.side)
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
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local list = S.thread_rows and S.thread_rows[row]
  if not list then
    -- The box sits under its last line; also accept the row just below it.
    list = S.thread_rows and S.thread_rows[row - 1]
  end
  return list and list[1]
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
  local d = current_diff(S)
  local loc = locate(S, vim.api.nvim_win_get_cursor(0)[1], d.side)
  local r = S.out.rows[vim.api.nvim_win_get_cursor(0)[1]]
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

-- Watching .code-review ------------------------------------------------------------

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

-- Layout -------------------------------------------------------------------------

local function new_buf(S, side, name)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].modifiable = false
  pcall(vim.api.nvim_buf_set_name, buf, ("review://%d/%s"):format(S.tab, name))
  by_buf[buf] = { state = S, side = side }
  M.keymaps(S, buf)
  return buf
end

function M.set_layout(S, layout)
  local at = S.out and cursor_location(S)
  S.layout = layout
  local anchor = S.wins.main or S.wins.right
  if layout == "split" then
    S.bufs.left = S.bufs.left or new_buf(S, "left", "old")
    S.bufs.right = S.bufs.right or new_buf(S, "right", "new")
    S.wins.right = anchor
    S.wins.main = nil
    vim.api.nvim_set_current_win(anchor)
    vim.cmd("leftabove vsplit")
    S.wins.left = vim.api.nvim_get_current_win()
    setup_diff_win(S.wins.left, S.bufs.left)
    setup_diff_win(S.wins.right, S.bufs.right)
    for _, w in ipairs({ S.wins.left, S.wins.right }) do
      vim.wo[w].scrollbind = true
      vim.wo[w].cursorbind = true
    end
  else
    S.bufs.main = S.bufs.main or new_buf(S, "main", "diff")
    if S.wins.left and vim.api.nvim_win_is_valid(S.wins.left) then
      vim.api.nvim_win_close(S.wins.left, true)
    end
    S.wins.left = nil
    S.wins.main = anchor
    S.wins.right = nil
    setup_diff_win(anchor, S.bufs.main)
    vim.wo[anchor].scrollbind = false
    vim.wo[anchor].cursorbind = false
  end
  vim.api.nvim_win_set_width(S.wins.sidebar, S.opts.sidebar_width)
  vim.cmd("wincmd =")
  vim.api.nvim_win_set_width(S.wins.sidebar, S.opts.sidebar_width)
  if S.model then
    S.out = S.out or { rows = {} }
    local keep = at
    M.render(S)
    restore_cursor(S, keep)
    vim.cmd("syncbind")
  end
end

function M.toggle_layout(S)
  M.set_layout(S, S.layout == "split" and "unified" or "split")
end

-- Keys ---------------------------------------------------------------------------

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
  map("n", "gq", function()
    M.quickfix(S)
  end, "threads to quickfix")
  map("n", "cc", function()
    local r = vim.api.nvim_win_get_cursor(0)[1]
    M.comment(S, r, r)
  end, "comment on line")
  map("x", "cc", function()
    local a, b = vim.fn.line("v"), vim.fn.line(".")
    vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
    M.comment(S, math.min(a, b), math.max(a, b))
  end, "comment on lines")
  map("n", "cr", function()
    M.reply(S)
  end, "reply to thread")
  map("n", "cx", function()
    M.toggle_resolved(S)
  end, "resolve or reopen thread")
  map("n", "gf", function()
    M.open_file(S)
  end, "open file at line")
  map("n", "g?", function()
    local keys = {}
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
      if m.desc and vim.startswith(m.desc, "review: ") then
        keys[#keys + 1] = ("%-4s %s"):format(m.lhs, m.desc:sub(9))
      end
    end
    table.sort(keys)
    vim.notify(table.concat(keys, "\n"), vim.log.levels.INFO)
  end, "help")
end

local function sidebar_keymaps(S, buf)
  M.keymaps(S, buf)
  vim.keymap.set("n", "<CR>", function()
    local gid = S.sidebar_rows and S.sidebar_rows[vim.api.nvim_win_get_cursor(0)[1]]
    if gid and S.out then
      local win = S.wins.main or S.wins.right
      vim.api.nvim_set_current_win(win)
      goto_row(S, S.out.group_rows[gid])
      vim.cmd("normal! zt")
    end
  end, { buffer = buf, desc = "review: open group" })
end

-- Lifecycle ------------------------------------------------------------------------

function M.group(S, fresh)
  S.status = "grouping…"
  M.sidebar(S)
  S.rpc:request("group", { fresh = fresh or false }, function(err)
    if err then
      S.status = "grouping failed: " .. err
      M.sidebar(S)
    end
  end)
end

local function on_event(S, name, p)
  if not S.model or p.generation ~= S.model.generation then
    return
  end
  if name == "progress" then
    if p.stage == "grouping" then
      S.status = p.cached and "grouping (cached)…" or ("grouping with %s…"):format(S.opts.backend)
    elseif p.stage ~= "done" then
      S.status = p.stage .. "…"
    end
    M.sidebar(S)
  elseif name == "grouped" then
    if model_mod.apply_groups(S.model, p.document) then
      S.status = ("%d groups"):format(#S.model.groups)
      M.render(S)
    else
      S.status = "grouping was for other hunks; press R"
      M.sidebar(S)
    end
  elseif name == "group_failed" then
    S.status = "grouping failed (R retries)"
    M.sidebar(S)
    vim.notify("review.nvim: grouping failed:\n" .. p.error, vim.log.levels.ERROR)
  end
end

function M.close(S)
  M.states[S.tab] = nil
  if S.watcher then
    S.watcher:stop()
    S.watch_timer:stop()
  end
  if S.rpc then
    S.rpc:stop()
  end
  for _, b in pairs(S.bufs) do
    by_buf[b] = nil
    if vim.api.nvim_buf_is_valid(b) then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  if vim.api.nvim_tabpage_is_valid(S.tab) then
    if #vim.api.nvim_list_tabpages() == 1 then
      vim.cmd("tabnew")
    end
    pcall(vim.cmd, "tabclose " .. vim.api.nvim_tabpage_get_number(S.tab))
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
    bufs = {},
    wins = {},
  }
  M.states[S.tab] = S
  -- Sidebar on the left, diff to its right.
  S.wins.main = vim.api.nvim_get_current_win()
  local scratch = vim.api.nvim_get_current_buf()
  vim.cmd("topleft vsplit")
  S.wins.sidebar = vim.api.nvim_get_current_win()
  S.bufs.sidebar = vim.api.nvim_create_buf(false, true)
  vim.bo[S.bufs.sidebar].modifiable = false
  vim.bo[S.bufs.sidebar].filetype = "review-sidebar"
  vim.api.nvim_win_set_buf(S.wins.sidebar, S.bufs.sidebar)
  by_buf[S.bufs.sidebar] = { state = S, side = "sidebar" }
  sidebar_keymaps(S, S.bufs.sidebar)
  local wo = vim.wo[S.wins.sidebar]
  wo.wrap = true
  wo.linebreak = true
  wo.breakindent = true
  wo.breakindentopt = "shift:3"
  -- "NONE" empties the window-local value, so a global showbreak stays out.
  wo.showbreak = "NONE"
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = "no"
  wo.winfixwidth = true
  wo.cursorline = true
  M.set_layout(S, opts.layout)
  if vim.api.nvim_buf_is_valid(scratch) and scratch ~= S.bufs.main then
    pcall(vim.api.nvim_buf_delete, scratch, { force = true })
  end
  M.sidebar(S)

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
      if S.out and vim.api.nvim_get_current_tabpage() == S.tab then
        M.decorate(S)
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
      M.render(S)
      M.watch(S)
      M.group(S, false)
    end)
  end)
  return S
end

return M
