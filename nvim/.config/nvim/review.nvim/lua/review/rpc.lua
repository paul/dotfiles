-- Client for `dfrn serve`: JSON lines on stdio.
local M = {}
M.__index = M

---@param cmd string[]
---@param on_event fun(name: string, params: table)
function M.start(cmd, cwd, on_event)
  local self = setmetatable({ next_id = 0, pending = {}, buf = "", on_event = on_event }, M)
  self.proc = vim.system(cmd, {
    cwd = cwd,
    stdin = true,
    stdout = function(_, data)
      if data then
        self:_feed(data)
      end
    end,
    stderr = function(_, data)
      if data and data ~= "" then
        self.stderr = (self.stderr or "") .. data
      end
    end,
  }, function(out)
    vim.schedule(function()
      local err = ("dfrn exited (%s): %s"):format(out.code, vim.trim(self.stderr or ""))
      for _, cb in pairs(self.pending) do
        cb(err)
      end
      self.pending = {}
      self.dead = err
    end)
  end)
  return self
end

function M:_feed(data)
  self.buf = self.buf .. data
  while true do
    local nl = self.buf:find("\n", 1, true)
    if not nl then
      return
    end
    local line = self.buf:sub(1, nl - 1)
    self.buf = self.buf:sub(nl + 1)
    local ok, msg = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
    vim.schedule(function()
      if not ok then
        vim.notify("review.nvim: bad line from dfrn: " .. line, vim.log.levels.ERROR)
      elseif msg.event then
        self.on_event(msg.event, msg.params or {})
      else
        local cb = self.pending[msg.id]
        self.pending[msg.id] = nil
        if cb then
          cb(msg.error, msg.result)
        end
      end
    end)
  end
end

---@param cb fun(err: string|nil, result: any)
function M:request(method, params, cb)
  if self.dead then
    return cb(self.dead)
  end
  self.next_id = self.next_id + 1
  self.pending[self.next_id] = cb
  -- An empty Lua table encodes as [], and the server wants an object.
  local p = params and next(params) and params or vim.empty_dict()
  self.proc:write(vim.json.encode({ id = self.next_id, method = method, params = p }) .. "\n")
end

--- Blocking form, for tests and short calls.
function M:call(method, params, timeout)
  local done, err, res = false, nil, nil
  self:request(method, params, function(e, r)
    done, err, res = true, e, r
  end)
  vim.wait(timeout or 30000, function()
    return done
  end, 10)
  if not done then
    error("dfrn: " .. method .. " timed out")
  end
  if err then
    error("dfrn: " .. err)
  end
  return res
end

function M:stop()
  if self.proc and not self.dead then
    self.dead = "stopped"
    pcall(function()
      self.proc:write(nil)
    end)
    self.proc:kill(15)
  end
end

return M
