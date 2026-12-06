# mddog-preview.nvim

> [!WARNING]
> **AI Slop:** This plugin was generated with AI assistance. Expect rough edges and review the code before relying on it.

Live Markdown preview for Neovim in a terminal split using [qu8n/mddog](https://github.com/qu8n/mddog) (`mdd`), inspired by [selimacerbas/mdkite.nvim](https://github.com/selimacerbas/mdkite.nvim).

Instead of opening a browser window, `mddog-preview.nvim` opens a terminal split running `mdd` alongside Neovim and updates it live as you type—even before saving the buffer.

## Why a terminal split (not `:terminal`)?

`mdd` renders Markdown visually (typography, images, math, Mermaid diagrams) using the **Kitty graphics protocol**. Neovim's built-in `:terminal` buffer (`libvterm`) does not implement the Kitty graphics protocol, so `mdd` exits inside `:terminal`.

To keep Neovim and `mdd` side-by-side while editing live, `mddog-preview.nvim` manages a real terminal/multiplexer split pane and keeps focus in Neovim:

- **tmux** (`tmux >= 3.9` with `allow-passthrough on`)
- **Kitty** (`kitten @ launch` / `kitty @ launch`)
- **WezTerm** (`wezterm cli split-pane`)
- **Custom** (`split.custom` Lua callbacks)

## Features

- **Live edit without saving (`sync_mode = "shadow"`)**: Writes debounced buffer edits (`TextChanged`, `TextChangedI`, `InsertLeave`, `BufWritePost`) in-place to a temporary shadow file so `mdd`'s `inotify`/file watcher reloads cleanly without modifying your real file or cluttering `git status`.
- **Cursor-follow scroll sync (`scroll_sync = true`)**: Tracks `CursorMoved` / `CursorMovedI`, derives the plain text at the cursor line (ignoring Markdown markup), and uses `mdd`'s find prompt to jump to the matching occurrence. Unique lines are searched from the current view, so the preview does not flash back to the top on every move; duplicate text still re-anchors deterministically with `n`. `gg` always forces a re-anchor to the top, even when the cursor is already on line 1, and jumps there without mddog's top-scroll animation when the first line has unique text. Edits are flushed before searching, and the preview is re-anchored to the cursor after every reload, so the two do not drift apart. This stays accurate through wrapped paragraphs, tables, images, and code blocks—unlike forwarding relative `j` / `k` steps.
- **Relative asset path resolution**: Automatically rewrites relative image/link paths (`./img.png`, `<img src="...">`) in temp shadow files (skipping fenced code blocks and inline code) so local images still render.
- **Flicker-free `takeover` mode**: One shared preview split follows your active Markdown buffer on `BufEnter` by updating the shared shadow file in place—no pane respawn needed.
- **`multi` mode**: Optional per-buffer preview splits.
- **`save` mode**: Optional mode where `mdd` watches the real file directly and updates on `:w`.
- **Clean lifecycle**: Automatically closes preview splits and deletes temp files on `VimLeavePre` and `BufWipeout`.

## Requirements

- Neovim `>= 0.10`
- [`mdd`](https://github.com/qu8n/mddog) installed and available on `$PATH`
- One of:
  - **tmux** `>= 3.9` inside a Kitty-graphics terminal, with `set -g allow-passthrough on` in `~/.tmux.conf`
  - **Kitty** with remote control on a socket: `allow_remote_control yes` **and**
    `listen_on unix:@mykitty` in `kitty.conf`
    (the socket is required: Kitty's `/dev/tty` fallback cannot work from Neovim's background jobs)
  - **WezTerm**
  - Or a custom backend via `split.custom`

Example `~/.config/kitty/kitty.conf` entries for the Kitty backend:

```conf
allow_remote_control yes
listen_on unix:@mykitty
```

Run `:checkhealth mddog_preview` inside Neovim to verify your environment.

> [!NOTE]
> Neovim can only find a plugin's healthcheck when the plugin is on
> `runtimepath`. If you lazy-load this plugin (`cmd`, `ft`, `keys`, or an
> event), run `:Lazy load mddog-preview.nvim` (or open a Markdown file) first,
> otherwise `:checkhealth` reports `No healthcheck found for "mddog_preview"`.
> The install example below eager-loads the plugin so the healthcheck always
> works.

If Kitty fails with `Error: open /dev/tty: no such device or address`, the
`listen_on` socket is missing. Add both lines above, restart Kitty, and restart
Neovim so `$KITTY_LISTEN_ON` is set.

## Installation (`lazy.nvim`)

```lua
{
  "nawfalmrouyan/mddog-preview.nvim",
  -- Eager-load so `:checkhealth mddog_preview` can always find the health
  -- module; lazy-loaded plugins are not on 'runtimepath' until they load.
  lazy = false,
  keys = {
    { "<leader>mp", "<cmd>MddogPreview toggle<cr>", desc = "Toggle mddog preview" },
    { "<leader>mr", "<cmd>MddogPreview refresh<cr>", desc = "Refresh mddog preview" },
    { "<leader>mf", "<cmd>MddogPreview focus<cr>", desc = "Focus mddog preview split" },
  },
  opts = {},
}
```

## Commands

| Command | Action |
| :--- | :--- |
| `:MddogPreview` / `:MddogPreview start` | Open the preview split (or rebind in `takeover` mode) |
| `:MddogPreview stop` | Close the active preview split |
| `:MddogPreview toggle` | Toggle the preview split on or off |
| `:MddogPreview refresh` | Immediately flush edits to the preview |
| `:MddogPreview focus` | Move focus to the `mdd` split pane |
| `:MddogPreview status` | Show backend, sync mode, and watched path |
| `:MddogPreview stop_all` | Close all active preview splits |

## Configuration

All options below show their default values:

```lua
require("mddog_preview").setup({
  mdd_cmd = "mdd",
  mdd_args = {},
  instance_mode = "takeover", -- "takeover" | "multi"
  sync_mode = "shadow",       -- "shadow" (live unsaved edits) | "save" (real file on :w)
  shadow_dir = "temp",        -- "temp" | "buffer" | "/custom/dir"
  rewrite_relative_paths = true,

  auto_refresh = true,
  auto_refresh_events = {
    "InsertLeave",
    "TextChanged",
    "TextChangedI",
    "BufWritePost",
  },
  debounce_ms = 200,
  scroll_sync = true,         -- seek the mdd split to the cursor line's text
  scroll_sync_events = {
    "CursorMoved",
    "CursorMovedI",
  },
  cursor_debounce_ms = 50,
  reload_settle_ms = 80,      -- wait after a shadow write before re-anchoring the preview
  follow_buf = true,          -- in "takeover" mode, follow Markdown buffers on BufEnter
  filetypes = { "markdown" },
  close_on_exit = true,
  close_on_buf_delete = true,
  notify_level = vim.log.levels.INFO,

  split = {
    backend = "auto",         -- "auto" | "tmux" | "kitty" | "wezterm" | "custom"
    priority = { "tmux", "kitty", "wezterm" },
    direction = "right",      -- "right" | "left" | "below" | "above"
    tmux = {
      size = "50%",
      focus = false,
    },
    kitty = {
      location = nil,         -- defaults to vsplit/hsplit/before based on direction
      bias = nil,
      focus = false,
      cmd = nil,              -- override "kitten" or "kitty"
    },
    wezterm = {
      percent = 50,
      focus = false,
    },
    custom = nil,             -- { open = fn(ctx), close = fn(handle), is_alive = fn(handle), focus = fn(handle), send_text = fn(handle, text) }
  },
})
```
