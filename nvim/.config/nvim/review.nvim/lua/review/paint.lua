-- Syntax and word-diff highlights for composed rows.
local M = {}

local MAX_LINES = 20000

-- Marks bytes a query conceals, such as the `**` around bold Markdown.
local CONCEAL = 0

--- Tree-sitter captures for one side of a file, by 1-based line:
--- { [lnum] = { {scol, ecol, hl, priority}, ... } }. Empty when the file
--- type has no parser. Concealed ranges carry hl `CONCEAL`; drop them for
--- code with `M.code_syntax`.
local function captures(path, lines)
  local out = {}
  if not lines or #lines == 0 or #lines > MAX_LINES then
    return out
  end
  local ft = vim.filetype.match({ filename = path, contents = lines })
  if not ft then
    return out
  end
  local lang = vim.treesitter.language.get_lang(ft) or ft
  if not pcall(vim.treesitter.language.add, lang) then
    return out
  end
  local src = table.concat(lines, "\n")
  local ok, parser = pcall(vim.treesitter.get_string_parser, src, lang)
  if not ok or not parser then
    return out
  end
  pcall(parser.parse, parser, true)
  parser:for_each_tree(function(tree, ltree)
    local tlang = ltree:lang()
    local query = vim.treesitter.query.get(tlang, "highlights")
    if not query then
      return
    end
    for id, node, metadata in query:iter_captures(tree:root(), src, 0, -1) do
      local name = query.captures[id]
      if name ~= "spell" and name ~= "nospell" and not vim.startswith(name, "_") then
        local hl = "@" .. name .. "." .. tlang
        local prio = tonumber(metadata.priority or (metadata[id] and metadata[id].priority)) or 100
        local srow, scol, erow, ecol = node:range()
        if name == "conceal" then
          hl = CONCEAL
        end
        for r = srow, erow do
          local text = lines[r + 1]
          if text then
            local s = r == srow and scol or 0
            local e = r == erow and ecol or #text
            if e > s then
              local l = out[r + 1] or {}
              l[#l + 1] = { s, e, hl, prio }
              out[r + 1] = l
            end
          end
        end
      end
    end
  end)
  return out
end

--- Captures for code: concealed ranges are dropped, since code shows whole.
function M.syntax(path, lines)
  local out = captures(path, lines)
  for _, caps in pairs(out) do
    for i = #caps, 1, -1 do
      if caps[i][3] == CONCEAL then
        table.remove(caps, i)
      end
    end
  end
  return out
end

--- Markdown text as virt_text chunks, one list per line. Delimiters such as
--- `**` and backticks are hidden, and each run stacks the base group under
--- the captures that cover it.
function M.markdown(lines, base)
  local caps = captures("x.md", lines)
  local out = {}
  for i, text in ipairs(lines) do
    local cs = caps[i] or {}
    local cuts = { [0] = true, [#text] = true }
    for _, c in ipairs(cs) do
      cuts[c[1]], cuts[c[2]] = true, true
    end
    local pts = vim.tbl_keys(cuts)
    table.sort(pts)
    local chunks = {}
    for k = 1, #pts - 1 do
      local s, e = pts[k], pts[k + 1]
      local cover, hidden = {}, false
      for n, c in ipairs(cs) do
        if c[1] <= s and c[2] >= e then
          if c[3] == CONCEAL then
            hidden = true
          else
            cover[#cover + 1] = { c[3], c[4], n }
          end
        end
      end
      if e > s and not hidden then
        table.sort(cover, function(a, b)
          if a[2] ~= b[2] then
            return a[2] < b[2]
          end
          return a[3] < b[3]
        end)
        local hls = { base }
        for _, c in ipairs(cover) do
          hls[#hls + 1] = c[1]
        end
        chunks[#chunks + 1] = { text:sub(s + 1, e), hls }
      end
    end
    out[i] = #chunks > 0 and chunks or { { "", base } }
  end
  return out
end

--- Split a line into tokens: word runs, space runs, and single other bytes.
--- Returns { {text, scol, ecol}, ... } with 0-based, end-exclusive columns.
local function tokens(line)
  local out, i = {}, 1
  while i <= #line do
    local s, e = line:find("^[%w_]+", i)
    if not s then
      s, e = line:find("^%s+", i)
    end
    if not s then
      s, e = i, i
    end
    out[#out + 1] = { line:sub(s, e), s - 1, e }
    i = e + 1
  end
  return out
end

local function ranges(toks, start, count)
  if count == 0 then
    return nil
  end
  local first, last = toks[start], toks[start + count - 1]
  return { first[2], last[3] }
end

--- Changed byte ranges between two lines: { old = {{s,e}...}, new = {...} }.
function M.words(a, b)
  local ta, tb = tokens(a), tokens(b)
  local res = { old = {}, new = {} }
  if a == b then
    return res
  end
  local function join(ts)
    local parts = {}
    for i, t in ipairs(ts) do
      parts[i] = t[1]
    end
    return table.concat(parts, "\n") .. "\n"
  end
  local hunks = vim.text.diff(join(ta), join(tb), { result_type = "indices", algorithm = "histogram" })
  for _, h in ipairs(hunks) do
    local ra, rb = ranges(ta, h[1], h[2]), ranges(tb, h[3], h[4])
    if ra then
      res.old[#res.old + 1] = ra
    end
    if rb then
      res.new[#res.new + 1] = rb
    end
  end
  return res
end

return M
