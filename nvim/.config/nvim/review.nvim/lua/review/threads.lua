-- `.code-review/` threads: one Markdown file per thread, the format
-- code-review.nvim and the review_comment / review_reply tools write.
--
-- review.nvim adds one optional frontmatter key, `side: old`, for a thread
-- on a removed line. It keeps every key it reads when it rewrites a file.
local M = {}

M.STATUSES = { "action-required", "waiting-review", "resolved" }

local function status_of(name)
  for _, s in ipairs(M.STATUSES) do
    if vim.startswith(name, s .. "_") then
      return s, name:sub(#s + 2)
    end
  end
  return nil, name
end

--- Parse one thread file. `name` is the file name, which carries the status.
function M.parse(name, text)
  local status, rest = status_of(name)
  local t = {
    name = name,
    id = rest:gsub("%.md$", ""),
    status = status or "action-required",
    meta = {},
    meta_order = {},
    context = nil,
    context_lang = nil,
    comments = {},
  }
  local lines = vim.split(text, "\n", { plain = true })
  local i = 1
  if lines[1] == "---" then
    i = 2
    while lines[i] and lines[i] ~= "---" do
      local k, v = lines[i]:match("^([%w_]+):%s*(.-)%s*$")
      if k then
        t.meta[k] = v
        t.meta_order[#t.meta_order + 1] = k
      end
      i = i + 1
    end
    i = i + 1
  end
  local section
  local comment
  local in_fence = false
  while i <= #lines do
    local l = lines[i]
    if not in_fence and l:match("^## Context%s*$") then
      section = "context"
    elseif not in_fence and l:match("^## Comments%s*$") then
      section = "comments"
    elseif section == "context" then
      local fence_lang = l:match("^```(.*)$")
      if fence_lang and not in_fence then
        in_fence = true
        t.context = {}
        t.context_lang = fence_lang ~= "" and fence_lang or nil
      elseif l:match("^```%s*$") and in_fence then
        in_fence = false
      elseif in_fence then
        table.insert(t.context, l)
      end
    elseif section == "comments" then
      local author, time = l:match("^### (.-) %- (%d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d)%s*$")
      if author then
        comment = { author = author, time = time, body = {} }
        table.insert(t.comments, comment)
      elseif comment then
        table.insert(comment.body, l)
      end
    end
    i = i + 1
  end
  for _, c in ipairs(t.comments) do
    -- Replies are separated by a `---` line between blank lines.
    while #c.body > 0 and vim.trim(c.body[#c.body]) == "" do
      table.remove(c.body)
    end
    if c.body[#c.body] == "---" then
      table.remove(c.body)
    end
    while #c.body > 0 and vim.trim(c.body[#c.body]) == "" do
      table.remove(c.body)
    end
    while #c.body > 0 and vim.trim(c.body[1]) == "" do
      table.remove(c.body, 1)
    end
    c.text = table.concat(c.body, "\n")
    c.body = nil
  end
  t.file = t.meta.file
  t.side = t.meta.side == "old" and "old" or "new"
  t.line_start = tonumber(t.meta.line_start)
  t.line_end = tonumber(t.meta.line_end) or t.line_start
  return t
end

--- Serialize a thread, keeping every frontmatter key in its original order.
function M.serialize(t)
  local out = { "---" }
  local seen = {}
  for _, k in ipairs(t.meta_order) do
    out[#out + 1] = ("%s: %s"):format(k, t.meta[k])
    seen[k] = true
  end
  for k, v in pairs(t.meta) do
    if not seen[k] then
      out[#out + 1] = ("%s: %s"):format(k, v)
    end
  end
  out[#out + 1] = "---"
  out[#out + 1] = ""
  if t.context then
    out[#out + 1] = "## Context"
    out[#out + 1] = ""
    out[#out + 1] = "```" .. (t.context_lang or "")
    vim.list_extend(out, t.context)
    out[#out + 1] = "```"
    out[#out + 1] = ""
  end
  out[#out + 1] = "## Comments"
  for n, c in ipairs(t.comments) do
    if n > 1 then
      vim.list_extend(out, { "", "---" })
    end
    vim.list_extend(out, { "", ("### %s - %s"):format(c.author, c.time), "", c.text })
  end
  return table.concat(out, "\n")
end

function M.timestamp(now)
  return os.date("%Y-%m-%d %H:%M:%S", now)
end

function M.new_id(now, ms)
  return os.date("%Y-%m-%d-%H%M%S", now) .. ("-%03d"):format(ms or 0)
end

--- A new thread. `lines` is the anchored text, kept as the Context block.
function M.new(o)
  local now = o.now or os.time()
  local id = M.new_id(now, o.ms)
  local meta_order = { "file", "line_start", "line_end", "time", "author", "thread_id" }
  local meta = {
    file = o.file,
    line_start = tostring(o.line_start),
    line_end = tostring(o.line_end),
    time = M.timestamp(now),
    author = o.author,
    thread_id = id .. "_thread",
  }
  if o.side == "old" then
    meta.side = "old"
    meta_order[#meta_order + 1] = "side"
  end
  return {
    name = ("action-required_%s.md"):format(id),
    id = id,
    status = "action-required",
    meta = meta,
    meta_order = meta_order,
    context = o.lines,
    context_lang = o.lang,
    comments = { { author = o.author, time = meta.time, text = o.text } },
    file = o.file,
    side = o.side or "new",
    line_start = o.line_start,
    line_end = o.line_end,
  }
end

--- Where a thread sits now, against the side's current text.
---
--- 1. Its Context text is still at line_start: attached.
--- 2. The text is elsewhere in the file: attached at the nearest match, moved.
--- 3. Neither: orphaned. A thread with no Context trusts its line numbers.
---
--- Returns { state = "attached"|"moved"|"orphaned", line_start, line_end }.
function M.anchor(t, text)
  local n = t.line_end - t.line_start
  if not t.context or #t.context == 0 then
    return { state = "attached", line_start = t.line_start, line_end = t.line_end }
  end
  if not text then
    return { state = "orphaned", line_start = t.line_start, line_end = t.line_end }
  end
  local ctx = t.context
  local function matches(at)
    for k = 1, #ctx do
      if text[at + k - 1] ~= ctx[k] then
        return false
      end
    end
    return true
  end
  if matches(t.line_start) then
    return { state = "attached", line_start = t.line_start, line_end = t.line_end }
  end
  local best
  for at = 1, #text - #ctx + 1 do
    if matches(at) and (not best or math.abs(at - t.line_start) < math.abs(best - t.line_start)) then
      best = at
    end
  end
  if best then
    return { state = "moved", line_start = best, line_end = best + n }
  end
  return { state = "orphaned", line_start = t.line_start, line_end = t.line_end }
end

-- IO ------------------------------------------------------------------------

function M.dir(root)
  return root .. "/.code-review"
end

function M.load(root)
  local dir = M.dir(root)
  local out = {}
  for name, kind in vim.fs.dir(dir) do
    if kind == "file" and name:match("%.md$") then
      local f = io.open(dir .. "/" .. name, "r")
      if f then
        local ok, t = pcall(M.parse, name, f:read("*a"))
        f:close()
        if ok and t.file and t.line_start then
          out[#out + 1] = t
        end
      end
    end
  end
  table.sort(out, function(a, b)
    return a.id < b.id
  end)
  return out
end

--- Write a thread under its status, and remove the file it was in before.
function M.save(root, t, status)
  local dir = M.dir(root)
  vim.fn.mkdir(dir, "p")
  local old = t.name
  t.status = status or t.status
  t.name = ("%s_%s.md"):format(t.status, t.id)
  local f = assert(io.open(dir .. "/" .. t.name, "w"))
  f:write(M.serialize(t))
  f:close()
  if old and old ~= t.name then
    os.remove(dir .. "/" .. old)
  end
end

return M
