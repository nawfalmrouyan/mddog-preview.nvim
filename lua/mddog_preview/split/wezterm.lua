local exec = require("mddog_preview.split.exec")

local M = {}

M.name = "wezterm"

local DIR_FLAGS = {
  right = "--right",
  left = "--left",
  below = "--bottom",
  above = "--top",
}

---Check whether WezTerm CLI is active and available.
---@return boolean
function M.is_available()
  local pane = vim.env.WEZTERM_PANE
  return pane ~= nil and pane ~= "" and exec.executable("wezterm")
end

---Open a WezTerm split pane running `ctx.cmd`.
---@param ctx { cmd: string[], cwd?: string, title?: string, config: MddogPreviewConfig }
---@return { backend: string, pane_id: string }?, string?
function M.open(ctx)
  local cfg = ctx.config.split
  local wez_cfg = cfg.wezterm or {}
  local args = { "wezterm", "cli", "split-pane" }

  table.insert(args, DIR_FLAGS[cfg.direction] or "--right")

  if wez_cfg.percent then
    table.insert(args, "--percent")
    table.insert(args, tostring(wez_cfg.percent))
  end

  local origin_pane = vim.env.WEZTERM_PANE
  if origin_pane and origin_pane ~= "" then
    table.insert(args, "--pane-id")
    table.insert(args, origin_pane)
  end

  if ctx.cwd and ctx.cwd ~= "" then
    table.insert(args, "--cwd")
    table.insert(args, ctx.cwd)
  end

  table.insert(args, "--")
  for _, arg in ipairs(ctx.cmd) do
    table.insert(args, arg)
  end

  local res = exec.run(args)
  if res.code ~= 0 then
    local msg = exec.trim(res.stderr)
    if msg == "" then
      msg = ("wezterm cli split-pane failed with exit code %d"):format(res.code)
    end
    return nil, msg
  end

  local pane_id = exec.trim(res.stdout)
  if pane_id == "" then
    return nil, "wezterm cli split-pane did not return a pane ID"
  end

  if not wez_cfg.focus and origin_pane and origin_pane ~= "" then
    exec.run({ "wezterm", "cli", "activate-pane", "--pane-id", origin_pane })
  end

  return { backend = M.name, pane_id = pane_id }, nil
end

---Check if the WezTerm pane still exists.
---@param handle { pane_id: string }?
---@return boolean
function M.is_alive(handle)
  if not handle or not handle.pane_id then
    return false
  end
  local res = exec.run({ "wezterm", "cli", "list", "--format", "json" })
  if res.code ~= 0 then
    return false
  end
  local ok, items = pcall(vim.json.decode, res.stdout)
  if not ok or type(items) ~= "table" then
    return false
  end
  local target = tostring(handle.pane_id)
  for _, item in ipairs(items) do
    if tostring(item.pane_id) == target then
      return true
    end
  end
  return false
end

---Close the WezTerm preview pane.
---@param handle { pane_id: string }?
---@return boolean, string?
function M.close(handle)
  if not handle or not handle.pane_id then
    return true, nil
  end
  if not M.is_alive(handle) then
    return true, nil
  end
  local res = exec.run({ "wezterm", "cli", "kill-pane", "--pane-id", handle.pane_id })
  if res.code ~= 0 then
    return false, exec.trim(res.stderr)
  end
  return true, nil
end

---Focus the WezTerm preview pane.
---@param handle { pane_id: string }?
---@return boolean, string?
function M.focus(handle)
  if not M.is_alive(handle) then
    return false, "wezterm preview pane is no longer running"
  end
  local res = exec.run({ "wezterm", "cli", "activate-pane", "--pane-id", handle.pane_id })
  if res.code ~= 0 then
    return false, exec.trim(res.stderr)
  end
  return true, nil
end

---Send keystrokes to the WezTerm preview pane without changing focus.
---@param handle { pane_id: string }?
---@param text string
---@return boolean
function M.send_text(handle, text)
  if not handle or not handle.pane_id or not text or text == "" then
    return false
  end
  exec.run_async({ "wezterm", "cli", "send-text", "--pane-id", handle.pane_id, "--no-paste", text })
  return true
end

return M
