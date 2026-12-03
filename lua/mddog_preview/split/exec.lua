local M = {}

---@class MddogExecResult
---@field code integer
---@field stdout string
---@field stderr string

---Run an external command synchronously via `vim.system`.
---Isolated in this module so tests can stub command execution cleanly.
---@param cmd string[]
---@param opts? { cwd?: string, env?: table<string, string>, timeout?: integer }
---@return MddogExecResult
function M.run(cmd, opts)
  opts = opts or {}
  local sys_opts = {
    text = true,
    cwd = opts.cwd,
    env = opts.env,
    timeout = opts.timeout or 5000,
  }
  local ok, obj = pcall(function()
    return vim.system(cmd, sys_opts):wait()
  end)
  if not ok then
    return {
      code = -1,
      stdout = "",
      stderr = tostring(obj),
    }
  end
  return {
    code = obj.code or -1,
    stdout = obj.stdout or "",
    stderr = obj.stderr or "",
  }
end

local async_queue = {}
local async_running = false

local function start_next_async()
  if async_running then
    return
  end
  local item = table.remove(async_queue, 1)
  if not item then
    return
  end
  async_running = true

  local finished = false
  local function finish(out)
    if finished then
      return
    end
    finished = true
    async_running = false
    if item.on_exit then
      pcall(item.on_exit, out)
    end
    -- Keep keystroke payloads in order: a later sync must never overtake the
    -- command before it, or mddog sees half of one payload and half of another.
    if #async_queue > 0 then
      vim.schedule(start_next_async)
    end
  end

  local ok = pcall(vim.system, item.cmd, {
    text = true,
    cwd = item.opts.cwd,
    env = item.opts.env,
  }, finish)
  if not ok then
    finish({ code = -1, stdout = "", stderr = "failed to start command" })
  end
end

---Run an external command asynchronously via `vim.system` without blocking Neovim's UI loop.
---Commands are serialized so terminal keystrokes arrive in the order they were queued.
---@param cmd string[]
---@param opts? { cwd?: string, env?: table<string, string> }
---@param on_exit? fun(out: vim.SystemCompleted)
function M.run_async(cmd, opts, on_exit)
  table.insert(async_queue, { cmd = cmd, opts = opts or {}, on_exit = on_exit })
  start_next_async()
end

---Check whether an executable is available on PATH.
---@param bin string
---@return boolean
function M.executable(bin)
  return vim.fn.executable(bin) == 1
end

---Trim leading and trailing whitespace from a string.
---@param s string
---@return string
function M.trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

return M
