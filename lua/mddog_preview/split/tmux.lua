local exec = require("mddog_preview.split.exec")

local M = {}

M.name = "tmux"

local DIR_FLAGS = {
  right = { "-h" },
  left = { "-h", "-b" },
  below = { "-v" },
  above = { "-v", "-b" },
}

---Check whether tmux is active and available.
---@return boolean
function M.is_available()
  local tmux_env = vim.env.TMUX
  return tmux_env ~= nil and tmux_env ~= "" and exec.executable("tmux")
end

---Open a tmux split running `ctx.cmd`.
---@param ctx { cmd: string[], cwd?: string, title?: string, config: MddogPreviewConfig }
---@return { backend: string, pane_id: string }?, string?
function M.open(ctx)
  local cfg = ctx.config.split
  local tmux_cfg = cfg.tmux or {}
  local args = { "tmux", "split-window", "-P", "-F", "#{pane_id}" }

  if not tmux_cfg.focus then
    table.insert(args, "-d")
  end

  local dir_flags = DIR_FLAGS[cfg.direction] or DIR_FLAGS.right
  for _, flag in ipairs(dir_flags) do
    table.insert(args, flag)
  end

  local origin_pane = vim.env.TMUX_PANE
  if origin_pane and origin_pane ~= "" then
    table.insert(args, "-t")
    table.insert(args, origin_pane)
  end

  if tmux_cfg.size ~= nil then
    table.insert(args, "-l")
    table.insert(args, tostring(tmux_cfg.size))
  end

  if ctx.cwd and ctx.cwd ~= "" then
    table.insert(args, "-c")
    table.insert(args, ctx.cwd)
  end

  for _, arg in ipairs(ctx.cmd) do
    table.insert(args, arg)
  end

  local res = exec.run(args)
  if res.code ~= 0 then
    local msg = exec.trim(res.stderr)
    if msg == "" then
      msg = ("tmux split-window failed with exit code %d"):format(res.code)
    end
    return nil, msg
  end

  local pane_id = exec.trim(res.stdout)
  if pane_id == "" then
    return nil, "tmux split-window did not return a pane ID"
  end

  if ctx.title and ctx.title ~= "" then
    exec.run({ "tmux", "select-pane", "-t", pane_id, "-T", ctx.title })
  end

  return { backend = M.name, pane_id = pane_id }, nil
end

---Check if the tmux pane still exists.
---@param handle { pane_id: string }?
---@return boolean
function M.is_alive(handle)
  if not handle or not handle.pane_id then
    return false
  end
  local res = exec.run({ "tmux", "list-panes", "-a", "-F", "#{pane_id}" })
  if res.code ~= 0 then
    return false
  end
  for line in res.stdout:gmatch("[^\r\n]+") do
    if line == handle.pane_id then
      return true
    end
  end
  return false
end

---Close the tmux split pane.
---@param handle { pane_id: string }?
---@return boolean, string?
function M.close(handle)
  if not handle or not handle.pane_id then
    return true, nil
  end
  if not M.is_alive(handle) then
    return true, nil
  end
  local res = exec.run({ "tmux", "kill-pane", "-t", handle.pane_id })
  if res.code ~= 0 then
    return false, exec.trim(res.stderr)
  end
  return true, nil
end

---Focus the tmux split pane.
---@param handle { pane_id: string }?
---@return boolean, string?
function M.focus(handle)
  if not M.is_alive(handle) then
    return false, "tmux preview pane is no longer running"
  end
  local res = exec.run({ "tmux", "select-pane", "-t", handle.pane_id })
  if res.code ~= 0 then
    return false, exec.trim(res.stderr)
  end
  return true, nil
end

---Send literal keystrokes to the tmux preview pane without changing focus.
---@param handle { pane_id: string }?
---@param text string
---@return boolean
function M.send_text(handle, text)
  if not handle or not handle.pane_id or not text or text == "" then
    return false
  end
  exec.run_async({ "tmux", "send-keys", "-t", handle.pane_id, "-l", text })
  return true
end

return M
