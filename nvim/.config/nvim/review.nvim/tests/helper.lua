-- Minimal test runner: `nvim --headless -u NONE -l tests/<file>.lua`.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.runtimepath:prepend(root)

local H = { root = root, failures = 0, count = 0 }

function H.test(name, fn)
  H.count = H.count + 1
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    io.write("ok    ", name, "\n")
  else
    H.failures = H.failures + 1
    io.write("FAIL  ", name, "\n", err, "\n")
  end
end

function H.eq(want, got, what)
  if not vim.deep_equal(want, got) then
    error(("%s\n  want: %s\n  got:  %s"):format(what or "not equal", vim.inspect(want), vim.inspect(got)), 2)
  end
end

function H.done()
  io.write(("\n%d tests, %d failed\n"):format(H.count, H.failures))
  os.exit(H.failures == 0 and 0 or 1)
end

function H.git(dir, ...)
  local r = vim.system({ "git", ... }, {
    cwd = dir,
    env = { GIT_CONFIG_GLOBAL = "/dev/null", GIT_CONFIG_NOSYSTEM = "1" },
  }):wait()
  assert(r.code == 0, table.concat({ ... }, " ") .. ": " .. r.stderr)
  return r.stdout
end

function H.write(path, text)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end

--- A repo with one commit of `old` files and a second of `new` files.
function H.repo(old, new, algorithm)
  local dir = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(dir, "p")
  H.git(dir, "init", "-q", "-b", "main")
  H.git(dir, "config", "user.email", "t@example.com")
  H.git(dir, "config", "user.name", "t")
  if algorithm then
    H.git(dir, "config", "diff.algorithm", algorithm)
  end
  for p, t in pairs(old) do
    H.write(dir .. "/" .. p, t)
  end
  H.git(dir, "add", "-A")
  H.git(dir, "commit", "-qm", "old")
  for p, t in pairs(new) do
    if t == false then
      os.remove(dir .. "/" .. p)
    else
      H.write(dir .. "/" .. p, t)
    end
  end
  H.git(dir, "add", "-A")
  H.git(dir, "commit", "-qm", "new")
  return dir
end

H.dfrn = root .. "/dfrn/target/debug/dfrn"

return H
