local config = require("mddog_preview.config")
local split = require("mddog_preview.split")
local exec = require("mddog_preview.split.exec")

local M = {}

local function check_tmux()
  if not (vim.env.TMUX and vim.env.TMUX ~= "") then
    vim.health.info("tmux: not inside a tmux session ($TMUX unset)")
    return
  end

  if not exec.executable("tmux") then
    vim.health.warn("tmux: $TMUX is set but `tmux` executable was not found on PATH")
    return
  end

  local ver = exec.run({ "tmux", "-V" })
  local ver_str = exec.trim(ver.stdout)
  local major, minor = ver_str:match("(%d+)%.(%d+)")
  if major and minor then
    local maj_n, min_n = tonumber(major), tonumber(minor)
    if maj_n < 3 or (maj_n == 3 and min_n < 9) then
      vim.health.warn(("tmux: %s detected; mddog recommends tmux >= 3.9 with image passthrough"):format(ver_str))
    else
      vim.health.ok("tmux: " .. ver_str)
    end
  else
    vim.health.info("tmux: " .. (ver_str ~= "" and ver_str or "installed"))
  end

  local pt = exec.run({ "tmux", "show", "-gv", "allow-passthrough" })
  local pt_val = exec.trim(pt.stdout)
  if pt.code == 0 and (pt_val == "on" or pt_val == "all") then
    vim.health.ok("tmux allow-passthrough = " .. pt_val)
  else
    vim.health.warn(
      "tmux `allow-passthrough` is not enabled (got: " .. (pt_val ~= "" and pt_val or "unset") .. ")",
      { "Add `set -g allow-passthrough on` to ~/.tmux.conf for Kitty graphics passthrough" }
    )
  end
end

local function check_kitty()
  if not (vim.env.KITTY_WINDOW_ID and vim.env.KITTY_WINDOW_ID ~= "") then
    vim.health.info("kitty: not inside Kitty ($KITTY_WINDOW_ID unset)")
    return
  end

  local cmd = exec.executable("kitten") and { "kitten", "@" } or (exec.executable("kitty") and { "kitty", "@" } or nil)
  if not cmd then
    vim.health.warn("kitty: $KITTY_WINDOW_ID is set but neither `kitten` nor `kitty` is on PATH")
    return
  end

  if not vim.env.KITTY_LISTEN_ON or vim.env.KITTY_LISTEN_ON == "" then
    vim.health.warn(
      "kitty: $KITTY_LISTEN_ON is empty, so remote control would fall back to /dev/tty",
      {
        "Neovim's background jobs have no controlling terminal, so `kitten @` fails with:",
        "  Error: open /dev/tty: no such device or address",
        "Set BOTH in ~/.config/kitty/kitty.conf, then restart kitty:",
        "  allow_remote_control yes",
        "  listen_on unix:@mykitty",
      }
    )
    return
  end

  table.insert(cmd, "--to")
  table.insert(cmd, vim.env.KITTY_LISTEN_ON)
  table.insert(cmd, "ls")

  local res = exec.run(cmd)
  if res.code == 0 then
    vim.health.ok("kitty: remote control reachable via " .. vim.env.KITTY_LISTEN_ON)
  else
    vim.health.warn(
      "kitty: remote control check failed: " .. exec.trim(res.stderr),
      { "Set `allow_remote_control yes` and `listen_on unix:@mykitty` in kitty.conf, then restart kitty" }
    )
  end
end

local function check_wezterm()
  if not (vim.env.WEZTERM_PANE and vim.env.WEZTERM_PANE ~= "") then
    vim.health.info("wezterm: not inside WezTerm ($WEZTERM_PANE unset)")
    return
  end

  if not exec.executable("wezterm") then
    vim.health.warn("wezterm: $WEZTERM_PANE is set but `wezterm` executable was not found on PATH")
    return
  end

  local res = exec.run({ "wezterm", "cli", "list", "--format", "json" })
  if res.code == 0 then
    vim.health.ok("wezterm: CLI reachable")
  else
    vim.health.warn("wezterm: `wezterm cli list` failed: " .. exec.trim(res.stderr))
  end
end

function M.check()
  vim.health.start("mddog-preview.nvim")

  if vim.fn.has("nvim-0.10") == 1 then
    vim.health.ok("Neovim >= 0.10")
  else
    vim.health.error("Neovim >= 0.10 is required")
  end

  local cfg = config.get()
  if exec.executable(cfg.mdd_cmd) then
    local ver = exec.run({ cfg.mdd_cmd, "--version" })
    vim.health.ok(("mdd executable found: %s (%s)"):format(cfg.mdd_cmd, exec.trim(ver.stdout)))
  else
    vim.health.error(
      ("`%s` executable not found on PATH"):format(cfg.mdd_cmd),
      { "Install qu8n/mddog (e.g. `brew install qu8n/tap/mddog` or `cargo install --path .`)" }
    )
  end

  local _, resolved_name, err = split.resolve(cfg)
  if resolved_name then
    vim.health.ok("Active split backend: " .. resolved_name)
  else
    vim.health.error(err or "No split backend available")
  end

  check_tmux()
  check_kitty()
  check_wezterm()
end

return M
