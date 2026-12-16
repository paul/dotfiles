local H = dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/helper.lua")
vim.cmd("runtime plugin/review.lua")

-- No dfr and no agent on PATH: grouping fails at once instead of calling a
-- model, and the review stays ungrouped.
vim.env.PATH = "/usr/bin:/bin"
vim.env.GIT_CONFIG_GLOBAL = "/dev/null"
vim.env.GIT_CONFIG_NOSYSTEM = "1"
vim.o.columns, vim.o.lines = 200, 60

local OLD = table.concat({
  "class User",
  "  def name",
  "    first",
  "  end",
  "",
  "  def age",
  "    years",
  "  end",
  "end",
  "",
}, "\n")
local NEW = table.concat({
  "class User",
  "  def name",
  "    [first, last].join(' ')",
  "  end",
  "",
  "  def age",
  "    years",
  "  end",
  "end",
  "",
}, "\n")

local repo = H.repo({ ["app/user.rb"] = OLD, ["old.txt"] = "gone\n" }, { ["app/user.rb"] = NEW, ["old.txt"] = false }, "histogram")
-- An agent's thread on the changed line, in review-comment.ts format.
H.write(
  repo .. "/.code-review/action-required_2026-12-11-090000-001.md",
  table.concat({
    "---",
    "file: app/user.rb",
    "line_start: 3",
    "line_end: 3",
    "time: 2026-12-11 09:00:00",
    "author: Review Agent",
    "thread_id: 2026-12-11-090000-001_thread",
    "---",
    "",
    "## Context",
    "",
    "```rb",
    "    [first, last].join(' ')",
    "```",
    "",
    "## Comments",
    "",
    "### Review Agent - 2026-12-11 09:00:00",
    "",
    "**Minor**: `last` can be nil, which leaves a trailing space in the name. This sentence is long enough to wrap at a narrow width.",
  }, "\n")
)
vim.cmd("cd " .. repo)
require("review").setup({ dfrn = H.dfrn, author = "tester" })

local view = require("review.view")
local S = require("review").open({ "HEAD~1..HEAD" })
local function settle(pred, what)
  assert(vim.wait(10000, pred, 20), "timed out waiting for " .. what)
end

local function V()
  return S.views[S.current]
end
local function main()
  return V().bufs.main
end
local function lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end
local function virt_texts(buf, row)
  local out = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, { row - 1, 0 }, { row - 1, -1 }, { details = true })) do
    for _, l in ipairs(m[4].virt_lines or {}) do
      out[#out + 1] = table.concat(vim.tbl_map(function(c)
        return c[1]
      end, l))
    end
  end
  return out
end

settle(function()
  return S.views.all ~= nil
end, "the first render")

H.test("a new review has focus in the diff, and the sidebar has no comment keys", function()
  H.eq(S.wins.main, vim.api.nvim_get_current_win())
  local function has(buf, lhs)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
      if m.lhs == lhs then
        return true
      end
    end
    return false
  end
  local rc = vim.keycode("<leader>rc")
  H.eq({ true, false }, { has(main(), rc), has(S.bufs.sidebar, rc) })
  H.eq({ false, false }, { has(main(), "cc"), has(main(), "gq") }, "built-in keys left alone")
end)

H.test("a progress float shows while grouping runs", function()
  -- Grouping fails at once here, so the float may already be gone; the
  -- status line still names the stage.
  local float
  vim.wait(2000, function()
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(S.tab)) do
      if vim.api.nvim_win_get_config(w).relative ~= "" then
        float = w
      end
    end
    return float ~= nil or S.status:find("failed") ~= nil
  end, 10)
  H.eq(true, float ~= nil or S.status:find("failed") ~= nil, "float or failure: " .. S.status)
  if float then
    local text = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(float), 0, 1, false)[1]
    H.eq(true, text:find("grouping") ~= nil and text:find("%d:%d%d") ~= nil, text)
  end
end)

settle(function()
  return S.status:find("failed") ~= nil
end, "grouping to fail without an agent")

H.test("after a failure the float is gone and the group says how to retry", function()
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(S.tab)) do
    H.eq("", vim.api.nvim_win_get_config(w).relative, "no float left")
  end
  local text = table.concat(virt_texts(main(), 1), "\n")
  H.eq(true, text:find("^ Grouping failed") ~= nil, "description starts at the left edge: " .. text)
  H.eq(true, text:find("focus", 1, true) == nil, "no effort tag line: " .. text)
  H.eq(true, text:find("`R`", 1, true) == nil, "markdown backticks are hidden: " .. text)
end)

H.test("the group buffer shows both files with context, in file order", function()
  H.eq({
    "",
    "class User",
    "  def name",
    "    first",
    "    [first, last].join(' ')",
    "  end",
    "",
    "  def age",
    "gone",
  }, lines(main()))
end)

H.test("a file header is a rule and a band at the left edge, between files", function()
  local text = virt_texts(main(), 8)
  H.eq("", text[1])
  H.eq(true, #text[2] > 0 and text[2]:gsub("─", "") == "", "rule: " .. text[2])
  H.eq(true, text[3]:find("^ old.txt  %+0 −1  deleted") ~= nil, text[3])
  local first = virt_texts(main(), 1)
  H.eq(true, first[#first]:find("^ app/user.rb  %+1 −1  modified") ~= nil, "first file under the description: " .. first[#first])
end)

H.test("the winbar names the group and the file under the cursor", function()
  vim.api.nvim_set_current_win(S.wins.main)
  vim.api.nvim_win_set_cursor(S.wins.main, { 9, 0 })
  view.winbar(S)
  local bar = vim.wo[S.wins.main].winbar
  H.eq(true, bar:find("All changes", 1, true) ~= nil and bar:find("old.txt", 1, true) ~= nil, bar)
end)

H.test("the sidebar shows the current group's file tree with coloured stats", function()
  local side = lines(S.bufs.sidebar)
  local text = table.concat(side, "\n")
  H.eq(true, text:find("▾ 1. All changes", 1, true) ~= nil, text)
  H.eq(true, text:find("app/\n      user.rb  +1 −1", 1, true) ~= nil, text)
  H.eq(true, text:find("old.txt  +0 −1", 1, true) ~= nil, text)
  for _, gone in ipairs({ "Grouping", "focus", "hunks", "diff:", "threads:" }) do
    H.eq(true, text:find(gone, 1, true) == nil, "no " .. gone .. " in:\n" .. text)
  end
  local row
  for i, l in ipairs(side) do
    if l:find("user.rb", 1, true) then
      row = i
    end
  end
  local hls = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(S.bufs.sidebar, -1, { row - 1, 0 }, { row - 1, -1 }, { details = true })) do
    if m[4].hl_group then
      hls[#hls + 1] = side[row]:sub(m[3] + 1, m[4].end_col) .. "=" .. m[4].hl_group
    end
  end
  table.sort(hls)
  H.eq({ "+1=ReviewAddSign", "−1=ReviewDeleteSign" }, hls)
end)

H.test("the status column numbers both sides, with no +/- column", function()
  vim.api.nvim_set_current_win(S.wins.main)
  vim.g.statusline_winid = S.wins.main
  local col = function(lnum)
    vim.v.lnum = lnum
    return view.statuscol()
  end
  H.eq("%#ReviewDelete#  3     %*", col(4))
  H.eq("%#ReviewAdd#      3 %*", col(5))
  H.eq("%#ReviewLineNr#  1   1 %*", col(2))
end)

H.test("the thread is drawn in full under its line, wrapped, as markdown", function()
  local box = virt_texts(main(), 5)
  H.eq(true, box[1]:find("^%s+╭ Review Agent") ~= nil, "indented to the code: " .. box[1])
  H.eq(true, box[2]:find("│ Minor: last can be nil", 1, true) ~= nil, "delimiters hidden: " .. box[2])
  H.eq(true, #box >= 3, "body wrapped onto more than one line")
  H.eq("╰", vim.trim(box[#box]))
end)

H.test("syntax and word-diff highlights land on code rows", function()
  local marks = vim.api.nvim_buf_get_extmarks(main(), -1, { 4, 0 }, { 4, -1 }, { details = true })
  local groups = {}
  for _, m in ipairs(marks) do
    if m[4].hl_group then
      groups[m[4].hl_group] = true
    end
  end
  H.eq(true, groups.ReviewAddText == true, vim.inspect(vim.tbl_keys(groups)))
end)

H.test("threads go to quickfix pointing into the group buffer", function()
  vim.api.nvim_set_current_win(S.wins.main)
  view.quickfix(S, false)
  local qf = vim.fn.getqflist()
  H.eq(1, #qf)
  H.eq({ main(), 5 }, { qf[1].bufnr, qf[1].lnum })
end)

H.test("a comment on a removed line writes side: old with its context", function()
  vim.api.nvim_set_current_win(S.wins.main)
  vim.api.nvim_win_set_cursor(S.wins.main, { 4, 0 })
  view.comment(S, 4, 4)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "Why drop first alone?" })
  vim.cmd("stopinsert")
  local wins = #vim.api.nvim_tabpage_list_wins(S.tab)
  vim.cmd("write")
  settle(function()
    return #vim.api.nvim_tabpage_list_wins(S.tab) == wins - 1
  end, "the comment window to close")
  H.eq(S.wins.main, vim.api.nvim_get_current_win(), "focus is back on the diff")
  H.eq(4, vim.api.nvim_win_get_cursor(S.wins.main)[1], "the cursor stays on the commented line")
  local files = vim.fn.glob(repo .. "/.code-review/*.md", false, true)
  H.eq(2, #files)
  local mine
  for _, f in ipairs(files) do
    local text = table.concat(vim.fn.readfile(f), "\n")
    if text:find("tester") then
      mine = text
    end
  end
  assert(mine, "new thread file")
  H.eq(true, mine:find("side: old\n") ~= nil, mine)
  H.eq(true, mine:find("```rb\n    first\n```") ~= nil, mine)
  H.eq(2, vim.tbl_count(V().thread_rows))
end)

H.test("reply appends to the thread and resolve renames it", function()
  vim.api.nvim_set_current_win(S.wins.main)
  vim.api.nvim_win_set_cursor(S.wins.main, { 5, 0 })
  view.reply(S)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "Fixed with compact." })
  vim.cmd("stopinsert")
  vim.cmd("write")
  settle(function()
    return vim.api.nvim_get_current_win() == S.wins.main
  end, "focus back on the diff")
  vim.api.nvim_win_set_cursor(S.wins.main, { 5, 0 })
  view.toggle_resolved(S)
  local path = repo .. "/.code-review/resolved_2026-12-11-090000-001.md"
  H.eq(1, vim.fn.filereadable(path))
  local text = table.concat(vim.fn.readfile(path), "\n")
  H.eq(true, text:find("### tester %- .-\n\nFixed with compact%.") ~= nil, text)
end)

H.test("split layout aligns both panes row for row", function()
  vim.api.nvim_set_current_win(S.wins.main)
  view.toggle_layout(S)
  local l, r = lines(V().bufs.left), lines(V().bufs.right)
  H.eq(#l, #r)
  H.eq("    first", l[4])
  H.eq("    [first, last].join(' ')", r[4])
  H.eq({ true, true }, { vim.wo[S.wins.left].scrollbind, vim.wo[S.wins.right].scrollbind })
  H.eq({ V().bufs.left, V().bufs.right }, { vim.api.nvim_win_get_buf(S.wins.left), vim.api.nvim_win_get_buf(S.wins.right) })
  -- The removed file has filler on the new side.
  H.eq({ "gone", "" }, { l[#l], r[#r] })
end)

H.test("toggling back restores one unified pane", function()
  view.toggle_layout(S)
  H.eq(nil, S.wins.left)
  H.eq(main(), vim.api.nvim_win_get_buf(S.wins.main))
  H.eq(9, #lines(main()))
end)

H.test("a thread written by an agent appears without a reload", function()
  H.write(
    repo .. "/.code-review/action-required_2026-12-11-100000-002.md",
    table.concat({
      "---",
      "file: app/user.rb",
      "line_start: 7",
      "line_end: 7",
      "time: 2026-12-11 10:00:00",
      "author: Agent",
      "thread_id: 2026-12-11-100000-002_thread",
      "---",
      "",
      "## Comments",
      "",
      "### Agent - 2026-12-11 10:00:00",
      "",
      "Check age.",
    }, "\n")
  )
  settle(function()
    return #S.placed == 3
  end, "the watcher to pick up the new thread")
  H.eq(true, V().thread_rows[9] ~= nil, vim.inspect(vim.tbl_keys(V().thread_rows)))
end)

H.test("a grouping shows one group at a time, and ]g moves to the next", function()
  local hunks = {}
  for id, h in pairs(S.model.hunks) do
    hunks[h.file] = { id = id, digest = h.digest }
  end
  local doc = {
    hunks = {},
    classes = {
      { id = "C0", hunk_ids = { hunks["app/user.rb"].id }, exemplar = hunks["app/user.rb"].id },
      { id = "C1", hunk_ids = { hunks["old.txt"].id }, exemplar = hunks["old.txt"].id },
    },
    groups = {
      { id = "g0", label = "Join first and last", description = "Uses `compact`.", effort = "focus", rank = 0, class_ids = { "C0" } },
      { id = "g1", label = "Drop old.txt", description = "Unused.", effort = "skim", role = "mechanical", rank = 1, class_ids = { "C1" } },
    },
  }
  for id, h in pairs(S.model.hunks) do
    doc.hunks[#doc.hunks + 1] = { id = id, digest = h.digest }
  end
  require("review.view")._apply_grouped(S, doc)
  H.eq("g0", S.current)
  H.eq({ "", "class User" }, vim.list_slice(lines(main()), 1, 2))
  H.eq(true, not vim.tbl_contains(lines(main()), "gone"), "only this group's files")
  H.eq(nil, S.views.all, "the ungrouped view is gone")
  vim.api.nvim_set_current_win(S.wins.main)
  view.next_group(S, 1)
  H.eq("g1", S.current)
  H.eq(S.views.g1.bufs.main, vim.api.nvim_win_get_buf(S.wins.main))
  H.eq({ "", "gone" }, lines(main()))
  local side = table.concat(lines(S.bufs.sidebar), "\n")
  H.eq(true, side:find("▸ 1. Join first and last\n    1 files · 1 hunks · +1 −1", 1, true) ~= nil, side)
end)

H.test("]r moves across groups to the next thread", function()
  view.show(S, "g1", 1)
  vim.api.nvim_set_current_win(S.wins.main)
  view.next_thread(S, 1)
  H.eq("g0", S.current)
  H.eq(true, V().thread_rows[vim.api.nvim_win_get_cursor(S.wins.main)[1]] ~= nil)
end)

H.test("a quickfix entry in another group switches to that group", function()
  view.show(S, "g1", 1)
  vim.api.nvim_set_current_win(S.wins.main)
  view.quickfix(S, false)
  vim.cmd("cfirst")
  settle(function()
    return S.current == "g0"
  end, "the group to switch")
  H.eq(S.views.g0.bufs.main, vim.api.nvim_win_get_buf(S.wins.main))
end)

H.test("<CR> on a file in the sidebar jumps to its header", function()
  view.show(S, "g0", 1)
  vim.api.nvim_set_current_win(S.wins.sidebar)
  local side = lines(S.bufs.sidebar)
  for i, l in ipairs(side) do
    if l:find("user.rb", 1, true) then
      vim.api.nvim_win_set_cursor(S.wins.sidebar, { i, 0 })
    end
  end
  view.select(S)
  H.eq(S.wins.main, vim.api.nvim_get_current_win())
  H.eq(2, vim.api.nvim_win_get_cursor(S.wins.main)[1])
end)

view.close(S)
H.done()
