-- Syntax and word-diff highlights for composed rows.
local M = {}

local MAX_LINES = 20000

--- Tree-sitter captures for one side of a file, by 1-based line:
--- { [lnum] = { {scol, ecol, hl, priority}, ... } }. Empty when the file
--- type has no parser.
function M.syntax(path, lines)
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
