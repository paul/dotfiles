local M = {}

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")

M.config = {
  -- Path to the dfrn binary. Default: the release build in this plugin's
  -- checkout, then `dfrn` on PATH.
  dfrn = nil,
  -- Grouping agent: "claude-code" or "opencode".
  backend = "claude-code",
  -- `provider/model` for the opencode backend.
  model = nil,
  -- "unified" or "split".
  layout = "unified",
  -- Unchanged lines shown around each hunk.
  context = 3,
  sidebar_width = 44,
  -- Group descriptions and comment threads wrap at this width, or at the
  -- pane's width when that is narrower (each pane in split layout).
  prose_width = 100,
  -- Author name on comments you write.
  author = vim.env.USER or "me",
}

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})
end

local function dfrn_path()
  if M.config.dfrn then
    return M.config.dfrn
  end
  for _, p in ipairs({ root .. "/dfrn/target/release/dfrn", root .. "/dfrn/target/debug/dfrn" }) do
    if vim.fn.executable(p) == 1 then
      return p
    end
  end
  return "dfrn"
end

--- The branch reviews compare against when no range is given.
local function default_base()
  local r = vim.system({ "git", "rev-parse", "--abbrev-ref", "origin/HEAD" }):wait()
  if r.code == 0 then
    return vim.trim(r.stdout)
  end
  for _, b in ipairs({ "main", "master" }) do
    if vim.system({ "git", "rev-parse", "--verify", "--quiet", b }):wait().code == 0 then
      return b
    end
  end
  return "HEAD"
end

--- `:Review` with no arguments reviews the branch and uncommitted work
--- against its merge-base with the default branch. With arguments, they are
--- a range as `dfr` takes it: `a..b`, `a...b`, or two revs.
function M.open(args)
  local opts = vim.deepcopy(M.config)
  opts.dfrn = dfrn_path()
  if vim.fn.executable(opts.dfrn) ~= 1 then
    vim.notify(
      "review.nvim: dfrn not found. Build it: cargo build --release --manifest-path " .. root .. "/dfrn/Cargo.toml",
      vim.log.levels.ERROR
    )
    return
  end
  local params, title
  if args and #args > 0 then
    params, title = { range = args }, table.concat(args, " ")
  else
    local base = default_base()
    params, title = { worktree_base = base, merge_base = true }, base .. "... + working tree"
  end
  return require("review.view").open(params, "review " .. title, opts)
end

return M
