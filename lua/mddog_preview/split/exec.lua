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

---Run an external command asynchronously via `vim.system` without blocking Neovim's UI loop.
---@param cmd string[]
---@param opts? { cwd?: string, env?: table<string, string> }
---@param on_exit? fun(out: vim.SystemCompleted)
function M.run_async(cmd, opts, on_exit)
  opts = opts or {}
  pcall(vim.system, cmd, {
    text = true,
    cwd = opts.cwd,
    env = opts.env,
  }, on_exit)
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
