local M = {}

local BUILTINS = {
  tmux = function()
    return require("mddog_preview.split.tmux")
  end,
  kitty = function()
    return require("mddog_preview.split.kitty")
  end,
  wezterm = function()
    return require("mddog_preview.split.wezterm")
  end,
}

---Resolve the active split backend according to `config.split`.
---@param config MddogPreviewConfig
---@return table?, string?, string?
function M.resolve(config)
  local split_cfg = config.split or {}
  local choice = split_cfg.backend or "auto"

  if choice == "custom" then
    local custom = split_cfg.custom
    if type(custom) ~= "table" or type(custom.open) ~= "function" or type(custom.close) ~= "function" then
      return nil, nil, "split.backend is 'custom', but split.custom.{open,close} functions are missing"
    end
    return custom, "custom", nil
  end

  if choice ~= "auto" then
    local loader = BUILTINS[choice]
    if not loader then
      return nil, nil, ("unknown split backend %q"):format(tostring(choice))
    end
    local mod = loader()
    if not mod.is_available() then
      return nil, nil, ("split backend %q is not active/available in the current terminal environment"):format(choice)
    end
    return mod, choice, nil
  end

  if vim.env.ZELLIJ and vim.env.ZELLIJ ~= "" and not (vim.env.TMUX and vim.env.TMUX ~= "") then
    return nil, nil, "mddog does not support zellij yet (scroll-crop issue); run Neovim inside tmux (>= 3.9), Kitty, or WezTerm"
  end

  local priority = split_cfg.priority or { "tmux", "kitty", "wezterm" }
  for _, name in ipairs(priority) do
    local loader = BUILTINS[name]
    if loader then
      local mod = loader()
      if mod.is_available() then
        return mod, name, nil
      end
    end
  end

  return nil, nil, "no supported terminal split backend detected (run inside tmux, Kitty with remote control, or WezTerm, or configure split.custom)"
end

---List availability of all built-in backends (used by health checks).
---@return table<string, boolean>
function M.probe_all()
  local status = {}
  for name, loader in pairs(BUILTINS) do
    status[name] = loader().is_available()
  end
  return status
end

return M
