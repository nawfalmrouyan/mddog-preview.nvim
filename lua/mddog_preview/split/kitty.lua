local exec = require("mddog_preview.split.exec")

local LISTEN_ON_HINT = "kitty remote control needs a socket: set `allow_remote_control yes` and "
  .. "`listen_on unix:@mykitty` in kitty.conf, then restart kitty. "
  .. "`allow_remote_control yes` alone falls back to /dev/tty, which Neovim's background jobs cannot open."

local M = {}

M.name = "kitty"

local DIR_LOCATIONS = {
  right = "vsplit",
  left = "before",
  below = "hsplit",
  above = "hsplit",
}

---Build the base Kitty remote-control command prefix.
---@param config? MddogPreviewConfig
---@return string[]?
function M.base_cmd(config)
  local kitty_cfg = config and config.split and config.split.kitty or {}
  local args

  if kitty_cfg.cmd and kitty_cfg.cmd ~= "" then
    if exec.executable(kitty_cfg.cmd) then
      args = { kitty_cfg.cmd, "@" }
    end
  elseif exec.executable("kitten") then
    args = { "kitten", "@" }
  elseif exec.executable("kitty") then
    args = { "kitty", "@" }
  end

  if not args then
    return nil
  end

  local listen_on = vim.env.KITTY_LISTEN_ON
  if listen_on and listen_on ~= "" then
    table.insert(args, "--to")
    table.insert(args, listen_on)
  end

  return args
end

---Check whether Kitty remote control is usable in this session.
---@return boolean
function M.is_available()
  local win_id = vim.env.KITTY_WINDOW_ID
  if not win_id or win_id == "" then
    return false
  end
  return exec.executable("kitten") or exec.executable("kitty")
end

---Open a Kitty split window running `ctx.cmd`.
---@param ctx { cmd: string[], cwd?: string, title?: string, config: MddogPreviewConfig }
---@return { backend: string, window_id: string, base: string[] }?, string?
function M.open(ctx)
  local base = M.base_cmd(ctx.config)
  if not base then
    return nil, "neither `kitten` nor `kitty` executable was found on PATH"
  end

  -- `kitten @` can talk to kitty over the socket in $KITTY_LISTEN_ON or over
  -- /dev/tty. Neovim spawns jobs without a controlling terminal, so the tty
  -- fallback always fails with "open /dev/tty: no such device or address".
  if not vim.env.KITTY_LISTEN_ON or vim.env.KITTY_LISTEN_ON == "" then
    return nil, LISTEN_ON_HINT
  end

  local cfg = ctx.config.split
  local kitty_cfg = cfg.kitty or {}
  local location = kitty_cfg.location or DIR_LOCATIONS[cfg.direction] or "vsplit"

  local args = vim.deepcopy(base)
  table.insert(args, "launch")
  table.insert(args, "--type=window")
  table.insert(args, "--location=" .. location)

  if not kitty_cfg.focus then
    table.insert(args, "--keep-focus")
  end

  local origin_win = vim.env.KITTY_WINDOW_ID
  if origin_win and origin_win ~= "" then
    table.insert(args, "--match=window_id:" .. origin_win)
  end

  if kitty_cfg.bias ~= nil then
    table.insert(args, "--bias=" .. tostring(kitty_cfg.bias))
  end

  if ctx.cwd and ctx.cwd ~= "" then
    table.insert(args, "--cwd=" .. ctx.cwd)
  end

  if ctx.title and ctx.title ~= "" then
    table.insert(args, "--title=" .. ctx.title)
  end

  for _, arg in ipairs(ctx.cmd) do
    table.insert(args, arg)
  end

  local res = exec.run(args)
  if res.code ~= 0 then
    local msg = exec.trim(res.stderr)
    if msg == "" then
      msg = ("kitty remote-control launch failed with exit code %d (check allow_remote_control in kitty.conf)"):format(
        res.code
      )
    end
    return nil, msg
  end

  local window_id = exec.trim(res.stdout)
  if window_id == "" then
    return nil, "kitty @ launch did not return a window ID"
  end

  return { backend = M.name, window_id = window_id, base = base }, nil
end

---Check if the Kitty preview window still exists.
---@param handle { window_id: string, base?: string[] }?
---@return boolean
function M.is_alive(handle)
  if not handle or not handle.window_id then
    return false
  end
  local base = handle.base or M.base_cmd()
  if not base then
    return false
  end

  local args = vim.deepcopy(base)
  table.insert(args, "ls")
  table.insert(args, "--match=id:" .. handle.window_id)

  local res = exec.run(args)
  if res.code ~= 0 then
    return false
  end

  local trimmed = exec.trim(res.stdout)
  return trimmed ~= "" and trimmed ~= "[]"
end

---Close the Kitty preview window.
---@param handle { window_id: string, base?: string[] }?
---@return boolean, string?
function M.close(handle)
  if not handle or not handle.window_id then
    return true, nil
  end
  if not M.is_alive(handle) then
    return true, nil
  end
  local base = handle.base or M.base_cmd()
  if not base then
    return false, "kitty executable not found"
  end

  local args = vim.deepcopy(base)
  table.insert(args, "close-window")
  table.insert(args, "--match=id:" .. handle.window_id)

  local res = exec.run(args)
  if res.code ~= 0 then
    return false, exec.trim(res.stderr)
  end
  return true, nil
end

---Focus the Kitty preview window.
---@param handle { window_id: string, base?: string[] }?
---@return boolean, string?
function M.focus(handle)
  if not M.is_alive(handle) then
    return false, "kitty preview window is no longer running"
  end
  local base = handle.base or M.base_cmd()
  if not base then
    return false, "kitty executable not found"
  end

  local args = vim.deepcopy(base)
  table.insert(args, "focus-window")
  table.insert(args, "--match=id:" .. handle.window_id)

  local res = exec.run(args)
  if res.code ~= 0 then
    return false, exec.trim(res.stderr)
  end
  return true, nil
end

---Send keystrokes to the Kitty preview window without changing focus.
---@param handle { window_id: string, base?: string[] }?
---@param text string
---@return boolean
function M.send_text(handle, text)
  if not handle or not handle.window_id or not text or text == "" then
    return false
  end
  local base = handle.base or M.base_cmd()
  if not base then
    return false
  end

  local args = vim.deepcopy(base)
  table.insert(args, "send-text")
  table.insert(args, "--match=id:" .. handle.window_id)
  table.insert(args, text)

  exec.run_async(args)
  return true
end

return M
