local H = dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/helper.lua")
local threads = require("review.threads")
local compose = require("review.compose")
local model = require("review.model")

-- Exactly what review-comment.ts writes for a thread with one reply.
local THREAD = table.concat({
  "---",
  "file: app/models/user.rb",
  "line_start: 3",
  "line_end: 4",
  "time: 2026-10-22 15:52:43",
  "author: Review Agent",
  "thread_id: 2026-10-22-155243-579_thread",
  "---",
  "",
  "## Context",
  "",
  "```rb",
  "  def name",
  "    first",
  "```",
  "",
  "## Comments",
  "",
  "### Review Agent - 2026-10-22 15:52:43",
  "",
  "**Major**: Use the full name.",
  "",
  "Second paragraph.",
  "",
  "---",
  "",
  "### rando - 2026-10-22 16:00:01",
  "",
  "Done.",
}, "\n")

H.test("a thread parses into meta, context and comments", function()
  local t = threads.parse("waiting-review_2026-10-22-155243-579.md", THREAD)
  H.eq("waiting-review", t.status)
  H.eq("2026-10-22-155243-579", t.id)
  H.eq("app/models/user.rb", t.file)
  H.eq({ 3, 4, "new" }, { t.line_start, t.line_end, t.side })
  H.eq({ "  def name", "    first" }, t.context)
  H.eq(2, #t.comments)
  H.eq("**Major**: Use the full name.\n\nSecond paragraph.", t.comments[1].text)
  H.eq({ "rando", "Done." }, { t.comments[2].author, t.comments[2].text })
end)

H.test("a thread written back is byte-identical to review-comment.ts output", function()
  H.eq(THREAD, threads.serialize(threads.parse("x_1.md", THREAD)))
end)

H.test("unknown frontmatter keys survive a reply", function()
  local text = THREAD:gsub("thread_id: ", "side: old\nseverity: major\nthread_id: ", 1)
  local t = threads.parse("a.md", text)
  H.eq("old", t.side)
  table.insert(t.comments, { author = "me", time = "2026-10-22 17:00:00", text = "ok" })
  local again = threads.parse("a.md", threads.serialize(t))
  H.eq("major", again.meta.severity)
  H.eq("old", again.side)
  H.eq(3, #again.comments)
end)

H.test("a file without a status prefix reads as action-required", function()
  H.eq("action-required", threads.parse("2026-10-22-155243-579.md", THREAD).status)
end)

H.test("re-anchor: attached, moved, orphaned", function()
  local t = threads.parse("a.md", THREAD)
  local same = { "class User", "", "  def name", "    first", "  end" }
  H.eq({ state = "attached", line_start = 3, line_end = 4 }, threads.anchor(t, same))
  local shifted = { "# c", "# c", "class User", "", "  def name", "    first", "  end" }
  H.eq({ state = "moved", line_start = 5, line_end = 6 }, threads.anchor(t, shifted))
  local gone = { "class User", "  def full_name", "  end" }
  H.eq("orphaned", threads.anchor(t, gone).state)
end)

H.test("re-anchor picks the match nearest the old line", function()
  local t = threads.new({ file = "f", line_start = 10, line_end = 10, author = "a", text = "x", lines = { "end" } })
  local text = {}
  for i = 1, 20 do
    text[i] = "x"
  end
  text[2], text[13] = "end", "end"
  H.eq(13, threads.anchor(t, text).line_start)
end)

H.test("a new old-side thread records side and keeps the standard key order", function()
  local t = threads.new({
    file = "a.rb",
    line_start = 2,
    line_end = 2,
    side = "old",
    author = "rando",
    text = "why?",
    lines = { "gone" },
    lang = "rb",
    now = os.time({ year = 2026, month = 12, day = 11, hour = 9, min = 5, sec = 7 }),
    ms = 42,
  })
  H.eq("action-required_2026-12-11-090507-042.md", t.name)
  local text = threads.serialize(t)
  H.eq(true, text:find("thread_id: 2026%-12%-11%-090507%-042_thread\nside: old\n") ~= nil, "side after thread_id")
  H.eq("old", threads.parse(t.name, text).side)
end)

-- compose ---------------------------------------------------------------

local function hunk(id, os_, oc, ns, nc, removed, added)
  return {
    id = id,
    file = "f",
    old_start = os_,
    old_count = oc,
    new_start = ns,
    new_count = nc,
    removed = removed or {},
    added = added or {},
  }
end

H.test("new_to_old and old_to_new follow every hunk in the file", function()
  -- old: a b c d e   new: a X c e   (b->X, d deleted)
  local hs = { hunk("h0", 2, 1, 2, 1), hunk("h1", 4, 1, 3, 0) }
  H.eq({ 1, nil, 3, 5 }, {
    compose.new_to_old(hs, 1),
    compose.new_to_old(hs, 2),
    compose.new_to_old(hs, 3),
    compose.new_to_old(hs, 4),
  })
  H.eq(4, compose.old_to_new(hs, 5))
  H.eq(4, compose.old_to_new(hs, 4), "a removed line maps to its hunk's position")
end)

H.test("pairs lines up changed lines and leaves insertions unpaired", function()
  local rows = compose.pairs({ "local x = 1", "print(x)" }, { "local x = 2", "-- note", "print(x, y)" })
  H.eq({ { r = 1, a = 1 }, { a = 2 }, { r = 2, a = 3 } }, rows)
end)

local function fake_model(files, hunks, groups)
  local m = {
    files = {},
    file_order = {},
    hunks = {},
    hunks_of_file = {},
    groups = groups,
  }
  for i, f in ipairs(files) do
    m.files[f] = { path = f, index = i }
    m.hunks_of_file[f] = {}
  end
  for _, h in ipairs(hunks) do
    m.hunks[h.id] = h
    table.insert(m.hunks_of_file[h.file], h)
  end
  return m
end

local OLD = { "a", "b", "c", "d", "e", "f", "g", "h", "i", "j" }
local NEW = { "a", "B", "c", "d", "e", "f", "g", "h", "i", "J", "k" }
local function sides()
  return { old = OLD, new = NEW }
end

H.test("unified: context, hunks and a gap between distant hunks", function()
  local hs = { hunk("h0", 2, 1, 2, 1, { "b" }, { "B" }), hunk("h1", 10, 1, 10, 2, { "j" }, { "J", "k" }) }
  local m = fake_model({ "f" }, hs, { { id = "g", label = "G", hunks = { "h0", "h1" }, folded = {} } })
  local out = compose.compose(m, { layout = "unified", context = 1, sides = sides })
  H.eq({ "", "a", "b", "B", "c", "⋯ 5 lines", "i", "j", "J", "k" }, out.text)
  H.eq({ true, nil }, { out.rows[2].file_start, out.rows[3].file_start })
  local kinds = vim.tbl_map(function(r)
    return r.kind
  end, out.rows)
  H.eq({ "group", "ctx", "del", "add", "ctx", "gap", "ctx", "del", "add", "add" }, kinds)
  H.eq({ 3, 3 }, { out.rows[5].old, out.rows[5].new })
end)

H.test("a context line another group added is foreign, with no old line", function()
  local hs = { hunk("h0", 2, 1, 2, 1, { "b" }, { "B" }), hunk("h1", 3, 0, 4, 1, {}, { "new" }) }
  local new = { "a", "B", "c", "new", "d" }
  local m = fake_model({ "f" }, hs, {
    { id = "g1", label = "1", hunks = { "h0" }, folded = {} },
    { id = "g2", label = "2", hunks = { "h1" }, folded = {} },
  })
  local out = compose.compose(m, {
    layout = "unified",
    context = 2,
    sides = function()
      return { old = { "a", "b", "c", "d" }, new = new }
    end,
  })
  -- Group 1 shows h0 with two context lines after it: c, then "new" from g2.
  H.eq({ "", "a", "b", "B", "c", "new" }, vim.list_slice(out.text, 1, 6))
  H.eq({ "foreign", nil }, { out.rows[6].kind, out.rows[6].old })
end)

H.test("split: removed and added lines share rows, with filler", function()
  local hs = { hunk("h0", 2, 1, 2, 2, { "value = 1" }, { "value = 2", "other()" }) }
  local m = fake_model({ "f" }, hs, { { id = "g", label = "G", hunks = { "h0" }, folded = {} } })
  local out = compose.compose(m, {
    layout = "split",
    context = 1,
    sides = function()
      return { old = { "i", "value = 1" }, new = { "i", "value = 2", "other()" } }
    end,
  })
  H.eq({ "", "i", "value = 1", "" }, out.left)
  H.eq({ "", "i", "value = 2", "other()" }, out.right)
  H.eq({ "ctx", 1 }, { out.rows[2].l.kind, out.rows[2].l.line })
  H.eq({ "filler", "add", 3 }, { out.rows[4].l.kind, out.rows[4].r.kind, out.rows[4].r.line })
end)

H.test("a deleted file shows its removed lines", function()
  local hs = { { id = "h0", file = "f", old_start = 1, old_count = 2, new_start = 0, new_count = 0, removed = { "x", "y" }, added = {} } }
  local m = fake_model({ "f" }, hs, { { id = "g", label = "G", hunks = { "h0" }, folded = {} } })
  local out = compose.compose(m, {
    layout = "unified",
    sides = function()
      return { old = { "x", "y" } }
    end,
  })
  H.eq({ "", "x", "y" }, out.text)
end)

H.test("folded hunks sit under a `more` row with a fold over them", function()
  local hs = { hunk("h0", 2, 1, 2, 1, { "b" }, { "B" }), hunk("h1", 10, 1, 10, 2, { "j" }, { "J", "k" }) }
  local m = fake_model({ "f" }, hs, { { id = "g", label = "G", effort = "skim", hunks = { "h0" }, folded = { "h1" } } })
  local out = compose.compose(m, { layout = "unified", context = 0, sides = sides })
  H.eq({ "", "b", "B", "1 more hunks of shapes shown above", "j", "J", "k" }, out.text)
  H.eq({ { 4, 7 } }, out.folds)
  H.eq(true, out.rows[5].file_start, "a folded file block marks its first row too")
end)

H.test("a thread anchor away from every hunk adds its own context window", function()
  local hs = { hunk("h0", 2, 1, 2, 1, { "b" }, { "B" }) }
  local m = fake_model({ "f" }, hs, { { id = "g", label = "G", hunks = { "h0" }, folded = {} } })
  local out = compose.compose(m, {
    layout = "unified",
    context = 0,
    sides = sides,
    anchors = { g = { f = { { side = "new", line = 7 } } } },
  })
  H.eq({ "", "b", "B", "⋯ 4 lines", "g" }, out.text)
end)

-- model -------------------------------------------------------------------

H.test("grouping orders groups by rank and folds skim remainders", function()
  local open = {
    generation = 1,
    document = {
      files = { { path = "a" }, { path = "b" } },
      hunks = {
        { id = "h0", file = "a", old_start = 1, old_count = 1, new_start = 1, new_count = 1, digest = "d0" },
        { id = "h1", file = "b", old_start = 1, old_count = 1, new_start = 1, new_count = 1, digest = "d1" },
        { id = "h2", file = "b", old_start = 5, old_count = 1, new_start = 5, new_count = 1, digest = "d2" },
      },
    },
    content = {},
  }
  local m = model.new(open)
  H.eq({ "h0", "h1", "h2" }, m.groups[1].hunks)
  local grouped = vim.deepcopy(open.document)
  grouped.classes = {
    { id = "C0", hunk_ids = { "h1", "h2" }, exemplar = "h2" },
    { id = "C1", hunk_ids = { "h0" }, exemplar = "h0" },
  }
  grouped.groups = {
    { id = "g1", label = "later", effort = "focus", rank = 1, class_ids = { "C1" } },
    { id = "g0", label = "first", effort = "skim", rank = 0, class_ids = { "C0" } },
  }
  H.eq(true, model.apply_groups(m, grouped))
  H.eq({ "first", "later" }, { m.groups[1].label, m.groups[2].label })
  H.eq({ { "h2" }, { "h1" } }, { m.groups[1].hunks, m.groups[1].folded })
  grouped.hunks[1].digest = "changed"
  H.eq(false, model.apply_groups(m, grouped), "a grouping of other hunks is refused")
end)

H.done()
