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
    "**Minor**: last can be nil, which leaves a trailing space in the name. This sentence is long enough to wrap at a narrow width.",
  }, "\n")
)
vim.cmd("cd " .. repo)
require("review").setup({ dfrn = H.dfrn, author = "tester" })

local view = require("review.view")
local S = require("review").open({ "HEAD~1..HEAD" })
local function settle(pred, what)
  assert(vim.wait(10000, pred, 20), "timed out waiting for " .. what)
end
settle(function()
  return S.out ~= nil and S.status ~= "opening…"
end, "the first render")
settle(function()
  return S.status:find("failed") ~= nil
end, "grouping to fail without an agent")

local function lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

H.test("unified buffer shows both files with context, in file order", function()
  H.eq({
    "All changes",
    "app/user.rb",
    "class User",
    "  def name",
    "    first",
    "    [first, last].join(' ')",
    "  end",
    "",
    "  def age",
    "old.txt",
    "gone",
  }, lines(S.bufs.main))
end)

H.test("the status column numbers both sides and marks the thread", function()
  vim.api.nvim_set_current_win(S.wins.main)
  vim.g.statusline_winid = S.wins.main
  local col = function(lnum)
    vim.v.lnum = lnum
    return view.statuscol()
  end
  H.eq(true, col(5):find("  3 ", 1, true) ~= nil and col(5):find(" - ", 1, true) ~= nil, "removed line: " .. col(5))
  H.eq(true, col(6):find("●") ~= nil, "thread marker: " .. col(6))
end)

H.test("the thread is drawn in full under its line, wrapped", function()
  local marks = vim.api.nvim_buf_get_extmarks(S.bufs.main, -1, { 5, 0 }, { 5, -1 }, { details = true })
  local box
  for _, m in ipairs(marks) do
    if m[4].virt_lines then
      box = m[4].virt_lines
    end
  end
  assert(box, "no virt_lines on row 6")
  local texts = vim.tbl_map(function(l)
    return table.concat(vim.tbl_map(function(c)
      return c[1]
    end, l))
  end, box)
  H.eq(true, texts[1]:find("Review Agent") ~= nil, texts[1])
  H.eq(true, #texts >= 3, "body wrapped onto more than one line")
  H.eq("╰", texts[#texts])
end)

H.test("syntax and word-diff highlights land on code rows", function()
  local marks = vim.api.nvim_buf_get_extmarks(S.bufs.main, -1, { 5, 0 }, { 5, -1 }, { details = true })
  local groups = {}
  for _, m in ipairs(marks) do
    if m[4].hl_group then
      groups[m[4].hl_group] = true
    end
  end
  H.eq(true, groups.ReviewAddText == true, vim.inspect(vim.tbl_keys(groups)))
end)

H.test("threads go to quickfix pointing into the review buffer", function()
  vim.api.nvim_set_current_win(S.wins.main)
  view.quickfix(S, false)
  local qf = vim.fn.getqflist()
  H.eq(1, #qf)
  H.eq({ S.bufs.main, 6 }, { qf[1].bufnr, qf[1].lnum })
end)

H.test("a comment on a removed line writes side: old with its context", function()
  vim.api.nvim_set_current_win(S.wins.main)
  view.comment(S, 5, 5)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "Why drop first alone?" })
  vim.cmd("stopinsert")
  vim.cmd("write")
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
  H.eq(2, vim.tbl_count(S.thread_rows))
end)

H.test("reply appends to the thread and resolve renames it", function()
  vim.api.nvim_set_current_win(S.wins.main)
  vim.api.nvim_win_set_cursor(S.wins.main, { 6, 0 })
  view.reply(S)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "Fixed with compact." })
  vim.cmd("stopinsert")
  vim.cmd("write")
  vim.api.nvim_win_set_cursor(S.wins.main, { 6, 0 })
  view.toggle_resolved(S)
  local path = repo .. "/.code-review/resolved_2026-12-11-090000-001.md"
  H.eq(1, vim.fn.filereadable(path))
  local text = table.concat(vim.fn.readfile(path), "\n")
  H.eq(true, text:find("### tester %- .-\n\nFixed with compact%.") ~= nil, text)
end)

H.test("split layout aligns both panes row for row", function()
  vim.api.nvim_set_current_win(S.wins.main)
  view.toggle_layout(S)
  local l, r = lines(S.bufs.left), lines(S.bufs.right)
  H.eq(#l, #r)
  H.eq("    first", l[5])
  H.eq("    [first, last].join(' ')", r[5])
  H.eq({ true, true }, { vim.wo[S.wins.left].scrollbind, vim.wo[S.wins.right].scrollbind })
  -- The removed file has filler on the new side.
  H.eq({ "gone", "" }, { l[#l], r[#r] })
end)

H.test("toggling back restores one unified pane", function()
  view.toggle_layout(S)
  H.eq(nil, S.wins.left)
  H.eq(11, #lines(S.bufs.main))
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
  H.eq(true, S.thread_rows[10] ~= nil, vim.inspect(vim.tbl_keys(S.thread_rows)))
end)

view.close(S)
H.done()
