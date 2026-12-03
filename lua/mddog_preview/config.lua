local M = {}

---@class MddogPreviewTmuxOpts
---@field size string|number Pane size passed to `tmux split-window -l` (e.g. "50%" or 80)
---@field focus boolean Whether to focus the new split pane on open

---@class MddogPreviewKittyOpts
---@field location? string Override `kitten @ launch --location` (e.g. "vsplit", "hsplit", "after", "before")
---@field bias? number Optional `--bias` passed to `kitten @ launch`
---@field focus boolean Whether to focus the new split window on open
---@field cmd? string Override remote-control binary ("kitten" or "kitty")

---@class MddogPreviewWeztermOpts
---@field percent number Percentage of the split pane (1..99)
---@field focus boolean Whether to focus the new split pane on open

---@class MddogPreviewCustomBackend
---@field open fun(ctx: table): any, string?
---@field close fun(handle: any): boolean, string?
---@field is_alive fun(handle: any): boolean
---@field focus? fun(handle: any): boolean, string?
---@field send_text? fun(handle: any, text: string): boolean?, string?

---@class MddogPreviewSplitOpts
---@field backend "auto"|"tmux"|"kitty"|"wezterm"|"custom"
---@field priority string[] Auto-detection order when backend == "auto"
---@field direction "right"|"left"|"below"|"above"
---@field tmux MddogPreviewTmuxOpts
---@field kitty MddogPreviewKittyOpts
---@field wezterm MddogPreviewWeztermOpts
---@field custom? MddogPreviewCustomBackend

---@class MddogPreviewConfig
---@field mdd_cmd string Path or executable name for mddog (`mdd`)
---@field mdd_args string[] Extra CLI arguments passed to `mdd` before the file path
---@field instance_mode "takeover"|"multi"
---@field sync_mode "shadow"|"save"
---@field shadow_dir "temp"|"buffer"|string Where shadow files are written in "shadow" mode
---@field rewrite_relative_paths boolean Rewrite relative asset/link paths in temp shadow files
---@field auto_refresh boolean Automatically update preview on buffer edits
---@field auto_refresh_events string[] Autocmd events that trigger preview refresh
---@field debounce_ms number Debounce delay in milliseconds for buffer edit events
---@field scroll_sync boolean Follow Neovim cursor movement in the mddog split
---@field scroll_sync_events string[] Autocmd events that trigger cursor scroll sync
---@field cursor_debounce_ms number Debounce delay in milliseconds for cursor scroll sync
---@field scroll_scale number Multiplier for mdd scroll steps per Neovim line moved
---@field max_scroll_steps integer Maximum j/k steps sent per scroll sync batch
---@field follow_buf boolean In "takeover" mode, follow the active markdown buffer on BufEnter
---@field filetypes string[] Buffer filetypes followed automatically and matched for preview
---@field close_on_exit boolean Close preview splits and temp files on VimLeavePre
---@field close_on_buf_delete boolean Close preview when its bound buffer is wiped
---@field split MddogPreviewSplitOpts
---@field notify_level integer vim.log.levels value for informational notifications

---@type MddogPreviewConfig
M.defaults = {
  mdd_cmd = "mdd",
  mdd_args = {},
  instance_mode = "takeover",
  sync_mode = "shadow",
  shadow_dir = "temp",
  rewrite_relative_paths = true,
  auto_refresh = true,
  auto_refresh_events = {
    "InsertLeave",
    "TextChanged",
    "TextChangedI",
    "BufWritePost",
  },
  debounce_ms = 200,
  scroll_sync = true,
  scroll_sync_events = {
    "CursorMoved",
    "CursorMovedI",
  },
  cursor_debounce_ms = 50,
  scroll_scale = 1.0,
  max_scroll_steps = 80,
  follow_buf = true,
  filetypes = { "markdown" },
  close_on_exit = true,
  close_on_buf_delete = true,
  notify_level = vim.log.levels.INFO,
  split = {
    backend = "auto",
    priority = { "tmux", "kitty", "wezterm" },
    direction = "right",
    tmux = {
      size = "50%",
      focus = false,
    },
    kitty = {
      location = nil,
      bias = nil,
      focus = false,
      cmd = nil,
    },
    wezterm = {
      percent = 50,
      focus = false,
    },
    custom = nil,
  },
}

---@type MddogPreviewConfig
M.options = vim.deepcopy(M.defaults)

---Merge user options into defaults and validate critical fields.
---@param opts? table
---@return MddogPreviewConfig
function M.setup(opts)
  local merged = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})

  if merged.instance_mode ~= "takeover" and merged.instance_mode ~= "multi" then
    error(("mddog-preview: invalid instance_mode %q (expected 'takeover' or 'multi')"):format(tostring(merged.instance_mode)))
  end

  if merged.sync_mode ~= "shadow" and merged.sync_mode ~= "save" then
    error(("mddog-preview: invalid sync_mode %q (expected 'shadow' or 'save')"):format(tostring(merged.sync_mode)))
  end

  local valid_dirs = { right = true, left = true, below = true, above = true }
  if not valid_dirs[merged.split.direction] then
    error(("mddog-preview: invalid split.direction %q"):format(tostring(merged.split.direction)))
  end

  if type(merged.debounce_ms) ~= "number" or merged.debounce_ms < 0 then
    error("mddog-preview: debounce_ms must be a non-negative number")
  end

  if type(merged.cursor_debounce_ms) ~= "number" or merged.cursor_debounce_ms < 0 then
    error("mddog-preview: cursor_debounce_ms must be a non-negative number")
  end

  if type(merged.scroll_scale) ~= "number" or merged.scroll_scale <= 0 then
    error("mddog-preview: scroll_scale must be a positive number")
  end

  if type(merged.max_scroll_steps) ~= "number" or merged.max_scroll_steps < 1 then
    error("mddog-preview: max_scroll_steps must be >= 1")
  end

  M.options = merged
  return M.options
end

---Return the active configuration table.
---@return MddogPreviewConfig
function M.get()
  return M.options
end

return M
