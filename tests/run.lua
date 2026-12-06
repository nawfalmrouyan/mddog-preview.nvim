local cwd = vim.fn.getcwd()
vim.opt.runtimepath:prepend(cwd)

local passed = 0
local failed = 0

local function assert_eq(actual, expected, msg)
  if not vim.deep_equal(actual, expected) then
    error(
      ("%s\n  expected: %s\n  actual:   %s"):format(msg or "assertion failed", vim.inspect(expected), vim.inspect(actual)),
      2
    )
  end
end

local function assert_true(val, msg)
  if not val then
    error(msg or "expected truthy value, got " .. tostring(val), 2)
  end
end

local function assert_false(val, msg)
  if val then
    error(msg or "expected falsy value, got " .. tostring(val), 2)
  end
end

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print(("PASS: %s"):format(name))
  else
    failed = failed + 1
    print(("FAIL: %s\n%s"):format(name, tostring(err)))
  end
end

-- Load plugin command script explicitly (simulating runtime plugin/ load)
dofile(cwd .. "/plugin/mddog_preview.lua")

local config = require("mddog_preview.config")
local exec = require("mddog_preview.split.exec")
local split = require("mddog_preview.split")
local tmux = require("mddog_preview.split.tmux")
local kitty = require("mddog_preview.split.kitty")
local wezterm = require("mddog_preview.split.wezterm")
local sync = require("mddog_preview.sync")
local mddog = require("mddog_preview")

-- Suppress vim.notify noise during tests while still exercising code paths
vim.notify = function() end

test("config.setup merges defaults and validates invalid values", function()
  local cfg = config.setup({
    debounce_ms = 120,
    split = { direction = "below", tmux = { size = "40%" } },
  })
  assert_eq(cfg.debounce_ms, 120, "debounce_ms overridden")
  assert_eq(cfg.split.direction, "below", "direction overridden")
  assert_eq(cfg.split.tmux.size, "40%", "tmux size overridden")
  assert_eq(cfg.split.tmux.focus, false, "default tmux focus preserved")

  local ok_mode = pcall(config.setup, { instance_mode = "invalid" })
  assert_false(ok_mode, "invalid instance_mode must error")

  local ok_sync = pcall(config.setup, { sync_mode = "bogus" })
  assert_false(ok_sync, "invalid sync_mode must error")

  local ok_dir = pcall(config.setup, { split = { direction = "diagonal" } })
  assert_false(ok_dir, "invalid direction must error")

  config.setup({})
end)

test("sync.rewrite_relative_paths resolves relative targets outside code", function()
  local lines = {
    "![pic](./assets/pic.png)",
    "[note](sub/other.md#heading)",
    '<img src="img/logo.svg" alt="logo">',
    "[web](https://example.com/a.png)",
    "[anchor](#section)",
    "[abs](/tmp/file.md)",
    "`![inline](not_rewritten.png)` and ![real](real.png)",
    "```markdown",
    "![fenced](./ignored.png)",
    "```",
    "~~~",
    '<img src="also_ignored.png">',
    "~~~",
  }

  local out = sync.rewrite_relative_paths(lines, "/home/user/docs")
  assert_eq(out[1], "![pic](/home/user/docs/assets/pic.png)", "markdown image")
  assert_eq(out[2], "[note](/home/user/docs/sub/other.md#heading)", "markdown link with fragment")
  assert_eq(out[3], '<img src="/home/user/docs/img/logo.svg" alt="logo">', "html img")
  assert_eq(out[4], "[web](https://example.com/a.png)", "url untouched")
  assert_eq(out[5], "[anchor](#section)", "anchor untouched")
  assert_eq(out[6], "[abs](/tmp/file.md)", "absolute path untouched")
  assert_eq(out[7], "`![inline](not_rewritten.png)` and ![real](/home/user/docs/real.png)", "inline code untouched")
  assert_eq(out[9], "![fenced](./ignored.png)", "backtick fence untouched")
  assert_eq(out[12], '<img src="also_ignored.png">', "tilde fence untouched")
end)

test("sync.write_in_place preserves file inode for inotify watches", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local path = dir .. "/watch.md"

  local ok1, err1 = sync.write_in_place(path, "# First\n")
  assert_true(ok1, err1)
  local stat1 = vim.uv.fs_stat(path)
  assert_true(stat1 ~= nil, "stat1 exists")

  local ok2, err2 = sync.write_in_place(path, "# Second\nMore text\n")
  assert_true(ok2, err2)
  local stat2 = vim.uv.fs_stat(path)
  assert_true(stat2 ~= nil, "stat2 exists")
  assert_eq(stat2.ino, stat1.ino, "inode must remain identical")

  local content = table.concat(vim.fn.readfile(path), "\n")
  assert_eq(content, "# Second\nMore text", "content updated cleanly")

  vim.fn.delete(dir, "rf")
end)

test("split backend priority prefers tmux over kitty when both env vars exist", function()
  local orig_exec = exec.executable
  local orig_tmux, orig_tmux_pane = vim.env.TMUX, vim.env.TMUX_PANE
  local orig_kitty, orig_zellij = vim.env.KITTY_WINDOW_ID, vim.env.ZELLIJ

  exec.executable = function(bin)
    return bin == "tmux" or bin == "kitten"
  end
  vim.env.TMUX = "/tmp/tmux-1000/default,123,0"
  vim.env.KITTY_WINDOW_ID = "1"
  vim.env.ZELLIJ = nil

  local cfg = config.setup({})
  local _, name, err = split.resolve(cfg)
  assert_eq(err, nil)
  assert_eq(name, "tmux", "tmux must beat kitty when inside tmux")

  vim.env.TMUX = nil
  local _, name2 = split.resolve(cfg)
  assert_eq(name2, "kitty", "falls back to kitty when TMUX is unset")

  vim.env.KITTY_WINDOW_ID = nil
  vim.env.ZELLIJ = "1"
  local _, name3, err3 = split.resolve(cfg)
  assert_eq(name3, nil)
  assert_true(err3 and err3:match("zellij") ~= nil, "explains zellij limitation")

  exec.executable = orig_exec
  vim.env.TMUX = orig_tmux
  vim.env.TMUX_PANE = orig_tmux_pane
  vim.env.KITTY_WINDOW_ID = orig_kitty
  vim.env.ZELLIJ = orig_zellij
end)

test("tmux, kitty, and wezterm backends build expected commands", function()
  local orig_run = exec.run
  local orig_run_async = exec.run_async
  local orig_exec = exec.executable
  local orig_env = {
    TMUX = vim.env.TMUX,
    TMUX_PANE = vim.env.TMUX_PANE,
    KITTY_WINDOW_ID = vim.env.KITTY_WINDOW_ID,
    KITTY_LISTEN_ON = vim.env.KITTY_LISTEN_ON,
    WEZTERM_PANE = vim.env.WEZTERM_PANE,
  }

  local recorded = {}
  local recorded_async = {}
  exec.executable = function()
    return true
  end
  exec.run_async = function(cmd)
    table.insert(recorded_async, cmd)
  end

  -- tmux
  vim.env.TMUX = "/tmp/tmux,1,0"
  vim.env.TMUX_PANE = "%3"
  exec.run = function(cmd)
    table.insert(recorded, cmd)
    if cmd[2] == "split-window" then
      return { code = 0, stdout = "%9\n", stderr = "" }
    elseif cmd[2] == "list-panes" then
      return { code = 0, stdout = "%3\n%9\n", stderr = "" }
    end
    return { code = 0, stdout = "", stderr = "" }
  end

  local cfg = config.setup({ split = { direction = "right", tmux = { size = "45%", focus = false } } })
  local h_tmux, err_t = tmux.open({ cmd = { "mdd", "/tmp/a.md" }, cwd = "/tmp", title = "mddog: a.md", config = cfg })
  assert_eq(err_t, nil)
  assert_eq(h_tmux.pane_id, "%9")
  assert_eq(recorded[1], {
    "tmux", "split-window", "-P", "-F", "#{pane_id}", "-d", "-h", "-t", "%3", "-l", "45%", "-c", "/tmp", "mdd", "/tmp/a.md",
  })
  assert_true(tmux.is_alive(h_tmux))
  assert_true(tmux.focus(h_tmux))
  assert_true(tmux.send_text(h_tmux, "jjj"))
  assert_eq(recorded_async[#recorded_async], { "tmux", "send-keys", "-t", "%9", "-l", "jjj" })
  assert_true(tmux.close(h_tmux))

  -- kitty
  recorded = {}
  recorded_async = {}
  vim.env.KITTY_WINDOW_ID = "7"
  vim.env.KITTY_LISTEN_ON = nil

  -- Without a socket, `kitten @` would try /dev/tty, which Neovim jobs cannot
  -- open. Fail early with an actionable message instead of spawning it.
  local h_nosock, err_nosock = kitty.open({
    cmd = { "mdd", "/tmp/a.md" },
    cwd = "/tmp",
    title = "mddog: a.md",
    config = cfg,
  })
  assert_eq(h_nosock, nil, "kitty.open fails without a listen_on socket")
  assert_true(err_nosock and err_nosock:match("listen_on") ~= nil, "error explains listen_on requirement")
  assert_eq(#recorded, 0, "does not invoke kitten when the socket is missing")

  vim.env.KITTY_LISTEN_ON = "unix:/tmp/kitty.sock"
  exec.run = function(cmd)
    table.insert(recorded, cmd)
    if vim.tbl_contains(cmd, "launch") then
      return { code = 0, stdout = "42\n", stderr = "" }
    elseif vim.tbl_contains(cmd, "ls") then
      return { code = 0, stdout = '[{"id": 42}]', stderr = "" }
    end
    return { code = 0, stdout = "", stderr = "" }
  end

  local h_kitty, err_k = kitty.open({ cmd = { "mdd", "/tmp/a.md" }, cwd = "/tmp", title = "mddog: a.md", config = cfg })
  assert_eq(err_k, nil)
  assert_eq(h_kitty.window_id, "42")
  assert_eq(recorded[1], {
    "kitten", "@", "--to", "unix:/tmp/kitty.sock", "launch", "--type=window", "--location=vsplit",
    "--keep-focus", "--match=window_id:7", "--cwd=/tmp", "--title=mddog: a.md", "mdd", "/tmp/a.md",
  })
  assert_true(kitty.is_alive(h_kitty))
  assert_true(kitty.focus(h_kitty))
  assert_true(kitty.send_text(h_kitty, "kk"))
  assert_eq(recorded_async[#recorded_async], {
    "kitten", "@", "--to", "unix:/tmp/kitty.sock", "send-text", "--match=id:42", "kk",
  })
  assert_true(kitty.close(h_kitty))

  -- wezterm
  recorded = {}
  recorded_async = {}
  vim.env.WEZTERM_PANE = "1"
  exec.run = function(cmd)
    table.insert(recorded, cmd)
    if cmd[3] == "split-pane" then
      return { code = 0, stdout = "88\n", stderr = "" }
    elseif cmd[3] == "list" then
      return { code = 0, stdout = '[{"pane_id": 1}, {"pane_id": 88}]', stderr = "" }
    end
    return { code = 0, stdout = "", stderr = "" }
  end

  local h_wez, err_w = wezterm.open({ cmd = { "mdd", "/tmp/a.md" }, cwd = "/tmp", config = cfg })
  assert_eq(err_w, nil)
  assert_eq(h_wez.pane_id, "88")
  assert_eq(recorded[1], {
    "wezterm", "cli", "split-pane", "--right", "--percent", "50", "--pane-id", "1", "--cwd", "/tmp", "--", "mdd", "/tmp/a.md",
  })
  assert_eq(recorded[2], { "wezterm", "cli", "activate-pane", "--pane-id", "1" }, "restores origin pane focus")
  assert_true(wezterm.is_alive(h_wez))
  assert_true(wezterm.send_text(h_wez, "G"))
  assert_eq(recorded_async[#recorded_async], {
    "wezterm", "cli", "send-text", "--pane-id", "88", "--no-paste", "G",
  })
  assert_true(wezterm.close(h_wez))

  exec.run = orig_run
  exec.run_async = orig_run_async
  exec.executable = orig_exec
  for k, v in pairs(orig_env) do
    vim.env[k] = v
  end
end)

test("live edit, takeover rebind, dead-pane recovery, and multi cleanup", function()
  local opens = 0
  local closes = 0
  local alive = true
  local last_handle = nil

  local custom_backend = {
    open = function(ctx)
      opens = opens + 1
      alive = true
      last_handle = { id = opens, cmd = ctx.cmd }
      return last_handle
    end,
    close = function()
      closes = closes + 1
      alive = false
      return true
    end,
    is_alive = function()
      return alive
    end,
    focus = function()
      return true
    end,
  }

  local orig_exec = vim.fn.executable
  -- Allow mdd executable check to pass regardless of PATH in CI
  mddog.setup({
    mdd_cmd = "sh", -- always present on POSIX systems
    instance_mode = "takeover",
    sync_mode = "shadow",
    debounce_ms = 30,
    split = { backend = "custom", custom = custom_backend },
  })

  local buf1 = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf1, cwd .. "/note1.md")
  vim.bo[buf1].filetype = "markdown"
  vim.api.nvim_buf_set_lines(buf1, 0, -1, false, { "# Title 1", "![img](./pic.png)" })
  vim.api.nvim_set_current_buf(buf1)

  vim.cmd("MddogPreview start")
  assert_eq(opens, 1, "opened one split")
  local st = mddog.status({ silent = true })
  assert_true(st ~= nil, "session active")
  local shadow_path = st.target_path
  local text1 = table.concat(vim.fn.readfile(shadow_path), "\n")
  assert_eq(text1, "# Title 1\n![img](" .. cwd .. "/pic.png)")

  -- Live edit without saving triggers debounced flush
  vim.api.nvim_buf_set_lines(buf1, 0, -1, false, { "# Edited Live", "Body" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf1 })
  vim.wait(150, function()
    local lines = vim.fn.readfile(shadow_path)
    return lines[1] == "# Edited Live"
  end, 10)
  assert_eq(vim.fn.readfile(shadow_path)[1], "# Edited Live", "shadow file live-updated")

  -- Switch to second markdown buffer in takeover mode -> reuses same split!
  local buf2 = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf2, cwd .. "/note2.md")
  vim.bo[buf2].filetype = "markdown"
  vim.api.nvim_buf_set_lines(buf2, 0, -1, false, { "# Note 2" })
  vim.api.nvim_set_current_buf(buf2)
  assert_eq(opens, 1, "takeover reused existing split on BufEnter")
  assert_eq(vim.fn.readfile(shadow_path)[1], "# Note 2", "shadow file switched to note2")

  -- Simulate user closing split manually (`q` in mdd), then toggle should reopen cleanly
  alive = false
  vim.cmd("MddogPreview toggle")
  assert_eq(opens, 2, "toggle reopened after manual pane close")

  vim.cmd("MddogPreview stop")
  assert_eq(closes, 1, "stop closed the split")
  assert_eq(vim.fn.filereadable(shadow_path), 0, "shadow file cleaned up")

  -- Multi mode test
  mddog.setup({
    mdd_cmd = "sh",
    instance_mode = "multi",
    sync_mode = "shadow",
    debounce_ms = 20,
    split = { backend = "custom", custom = custom_backend },
  })
  vim.api.nvim_set_current_buf(buf1)
  assert_true(mddog.start({ bufnr = buf1 }))
  vim.api.nvim_set_current_buf(buf2)
  assert_true(mddog.start({ bufnr = buf2 }))
  assert_eq(opens, 4, "multi mode opened distinct splits")
  mddog.stop_all()
  assert_eq(closes, 3, "stop_all closed both multi splits")

  vim.api.nvim_buf_delete(buf1, { force = true })
  vim.api.nvim_buf_delete(buf2, { force = true })
  local _ = orig_exec
end)

test("scroll_sync seeks the cursor line's text with find and occurrences", function()
  local sent = {}
  local custom_backend = {
    open = function()
      return { id = 1 }
    end,
    close = function()
      return true
    end,
    is_alive = function()
      return true
    end,
    send_text = function(_, text)
      table.insert(sent, text)
      return true
    end,
  }

  mddog.setup({
    mdd_cmd = "sh",
    instance_mode = "takeover",
    sync_mode = "shadow",
    scroll_sync = true,
    cursor_debounce_ms = 0,
    split = { backend = "custom", custom = custom_backend },
  })

  local lines = {}
  for i = 1, 20 do
    lines[i] = "line " .. i
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, cwd .. "/scroll_test.md")
  vim.bo[buf].filetype = "markdown"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { 1, 0 })

  assert_true(mddog.start({ bufnr = buf }))

  -- Move to another line -> find its unique text without resetting the view,
  -- then clear the highlight. CSI-u Esc is a complete key, so mddog does not
  -- pause to see whether a sequence follows it.
  vim.api.nvim_win_set_cursor(0, { 4, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
  assert_eq(sent[#sent], "/line 4\r\27[27u", "moving to line 4 searches without Home")

  -- Horizontal move on same line -> sends nothing
  local count_before = #sent
  vim.api.nvim_win_set_cursor(0, { 4, 3 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
  assert_eq(#sent, count_before, "horizontal move does not scroll")

  -- Move up -> searches the new line instead of sending k
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
  assert_eq(sent[#sent], "/line 3\r\27[27u", "moving up searches for line 3")

  -- Large jump down -> exact search, no step clamping
  vim.api.nvim_win_set_cursor(0, { 15, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
  assert_eq(sent[#sent], "/line 15\r\27[27u", "large jump searches for line 15")

  -- Jump to last line -> G
  vim.api.nvim_win_set_cursor(0, { 20, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
  assert_eq(sent[#sent], "G", "last line sends G")

  -- Jump to line 1 with duplicate text -> Home (a unique first line would be
  -- searched instead, avoiding the glide)
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
  assert_eq(sent[#sent], "\27[H", "duplicate line 1 sends Home")

  mddog.stop(buf)

  -- Repeated text advances to the right occurrence with n
  sent = {}
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "same text", "a", "same text", "b", "same text", "end" })
  assert_true(mddog.start({ bufnr = buf }))
  vim.api.nvim_win_set_cursor(0, { 5, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
  assert_eq(sent[#sent], "\27[H/same text\rnn\27[27u", "third occurrence restarts at the top and sends two n")

  vim.api.nvim_buf_delete(buf, { force = true })
end)

test("scroll_sync treats gg as a forced re-anchor even without CursorMoved", function()
  local sent = {}
  local custom_backend = {
    open = function()
      return { id = 1 }
    end,
    close = function()
      return true
    end,
    is_alive = function()
      return true
    end,
    send_text = function(_, text)
      table.insert(sent, text)
      return true
    end,
  }

  mddog.setup({
    mdd_cmd = "sh",
    instance_mode = "takeover",
    sync_mode = "shadow",
    scroll_sync = true,
    cursor_debounce_ms = 0,
    split = { backend = "custom", custom = custom_backend },
  })

  local lines = {}
  for i = 1, 20 do
    lines[i] = "line " .. i
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, cwd .. "/gg_sync_test.md")
  vim.bo[buf].filetype = "markdown"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { 5, 0 })
  assert_true(mddog.start({ bufnr = buf }))
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
  assert_eq(sent[#sent], "/line 5\r\27[27u", "initial move searches line 5")

  -- The cursor is already on line 1, so `gg` does not move it and Neovim fires
  -- no CursorMoved event. The key hook must still force Home.
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  sent = {}
  vim.api.nvim_feedkeys("gg", "x", false)
  assert_true(vim.wait(300, function()
    return #sent > 0
  end, 5), "gg triggers a forced sync")
  assert_eq(sent[#sent], "\27[H", "gg re-anchors to the top")

  mddog.stop(buf)
  vim.api.nvim_buf_delete(buf, { force = true })
end)

test("scroll_sync seeks a unique first line instead of gliding Home on gg", function()
  local sent = {}
  local custom_backend = {
    open = function()
      return { id = 1 }
    end,
    close = function()
      return true
    end,
    is_alive = function()
      return true
    end,
    send_text = function(_, text)
      table.insert(sent, text)
      return true
    end,
  }

  mddog.setup({
    mdd_cmd = "sh",
    instance_mode = "takeover",
    sync_mode = "shadow",
    scroll_sync = true,
    cursor_debounce_ms = 0,
    split = { backend = "custom", custom = custom_backend },
  })

  local lines = { "Welcome to the unique top", "alpha body", "beta body", "gamma body" }
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, cwd .. "/gg_unique_test.md")
  vim.bo[buf].filetype = "markdown"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  assert_true(mddog.start({ bufnr = buf }))
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
  assert_eq(sent[#sent], "/beta body\r\27[27u", "initial move searches line 3")

  -- `gg` forces a re-anchor without a CursorMoved event. A unique first line is
  -- searched directly so mddog jumps instead of gliding to the top.
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  sent = {}
  vim.api.nvim_feedkeys("gg", "x", false)
  assert_true(vim.wait(300, function()
    return #sent > 0
  end, 5), "gg triggers a forced sync")
  assert_eq(sent[#sent], "/Welcome to the unique top\r\27[27u", "gg jumps straight to the unique top line")

  mddog.stop(buf)
  vim.api.nvim_buf_delete(buf, { force = true })
end)

test("scroll_sync flushes stale edits and re-anchors after the reload", function()
  local sent = {}
  local custom_backend = {
    open = function()
      return { id = 1 }
    end,
    close = function()
      return true
    end,
    is_alive = function()
      return true
    end,
    send_text = function(_, text)
      table.insert(sent, text)
      return true
    end,
  }

  mddog.setup({
    mdd_cmd = "sh",
    instance_mode = "takeover",
    sync_mode = "shadow",
    scroll_sync = true,
    cursor_debounce_ms = 0,
    debounce_ms = 10,
    reload_settle_ms = 20,
    split = { backend = "custom", custom = custom_backend },
  })

  local lines = { "line 1", "line 2", "line 3", "line 4", "line 5", "line 6", "line 7", "line 8" }
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, cwd .. "/flush_sync_test.md")
  vim.bo[buf].filetype = "markdown"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { 4, 0 })

  assert_true(mddog.start({ bufnr = buf }))
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
  assert_eq(sent[#sent], "/line 4\r\27[27u", "initial move searches line 4")
  sent = {}

  -- Edit the cursor line, then move the cursor before the debounced flush lands.
  -- The stale search must not run; the flush must re-anchor afterwards.
  vim.api.nvim_buf_set_lines(buf, 3, 4, false, { "changed line four" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
  assert_eq(#sent, 0, "cursor sync waits for the pending shadow flush")

  assert_true(vim.wait(200, function()
    return #sent > 0
  end, 5), "post-flush cursor sync runs")
  assert_eq(sent[#sent], "/changed line four\r\27[27u", "re-anchors to the edited line after reload")

  mddog.stop(buf)
  vim.api.nvim_buf_delete(buf, { force = true })
end)

test("sync.locate_line derives rendered text and handles fences, images, and markup", function()
  local lines = {
    "## Hello **world**",
    "",
    "```lua",
    "local x = 1 -- *stars*",
    "```",
    "![img](./pic.png)",
    "1. [link](url) and `code_span`",
    "| Name | Value |",
    "|---|---|",
    "| alpha | beta |",
  }

  local first = sync.locate_line(lines, 1)
  assert_eq(first.query, "Hello world", "heading markers and emphasis are stripped")
  assert_eq(first.line, 1)
  assert_eq(first.occurrence, 0)
  assert_eq(first.total, 1, "unique text reports one occurrence")

  local duplicate = { "same text", "", "same text" }
  assert_eq(sync.locate_line(duplicate, 3).total, 2, "duplicate text counts every occurrence")

  local blank = sync.locate_line(lines, 2)
  assert_eq(blank.line, 1, "blank line falls back to the previous searchable line")

  local code = sync.locate_line(lines, 4)
  assert_eq(code.query, "local x = 1 -- *stars*", "code-block content keeps Markdown punctuation")

  local image = sync.locate_line(lines, 6)
  assert_eq(image.line, 4, "image-only line falls back past the closing fence")

  local inline = sync.locate_line(lines, 7)
  assert_eq(inline.query, "link and code_span", "list, link, and inline code render as text")

  local header = sync.locate_line(lines, 8)
  assert_eq(header.query, "Name", "table rows query one cell instead of crossing tabs")

  local row = sync.locate_line(lines, 10)
  assert_eq(row.query, "alpha", "table body rows query the first non-empty cell")

  assert_eq(sync.search_query("|---|---|"), nil, "table rules have no searchable text")
  assert_eq(sync.search_query("```"), nil, "fence markers have no searchable text")
  assert_eq(sync.search_query("   "), nil, "blank lines have no searchable text")
  assert_eq(
    sync.search_query("Tom &amp; Jerry &mdash; &#65;&#x42;"),
    "Tom & Jerry — AB",
    "named and numeric HTML entities match the rendered text"
  )
  assert_eq(
    sync.search_query("a &amp; b", true),
    "a &amp; b",
    "code blocks keep entities literal"
  )

  -- Front matter renders as a table of values, not as `key: value` lines.
  local front_matter = {
    "---",
    "title: fmoryooqs",
    'author: "Jane Doe"',
    "draft:",
    "---",
    "",
    "# Body",
  }
  assert_eq(sync.locate_line(front_matter, 2).query, "fmoryooqs", "front matter queries its value")
  assert_eq(sync.locate_line(front_matter, 3).query, "Jane Doe", "quoted front matter value")
  assert_eq(sync.locate_line(front_matter, 4).query, "draft", "empty front matter value falls back to key")
  assert_eq(sync.locate_line(front_matter, 5).line, 4, "closing front matter anchors to the table")

  -- Footnote references render as bracketed numbers; definitions render at the end.
  assert_eq(
    sync.search_query("Footnote ref fnbddbqih[^1]"),
    "Footnote ref fnbddbqih",
    "inline footnote marker is not searched literally"
  )
  assert_eq(sync.search_query("[^1]: footnote text"), "footnote text", "footnote definition keeps its text")
  assert_eq(sync.search_query("[ref]: https://example.com"), nil, "reference definitions render nothing")

  -- Inline math renders as glyphs, so a query must not cross it.
  assert_eq(
    sync.search_query("Math inline $x^2 + y^2$ m1jqfxceh"),
    "m1jqfxceh",
    "inline math picks the text run with the longest word"
  )
  assert_eq(sync.search_query("$x^2 + y^2$"), nil, "math with no long literal token has no query")
  assert_eq(sync.search_query("Price $5 and $10 today"), "Price $5 and $10 today", "currency is not math")
  assert_eq(sync.math_query("\\frac{a}{b} m2pruttci"), "m2pruttci", "display math uses its literal token")
  assert_eq(sync.math_query("x^2 + y^2"), nil, "short math glyphs are not a useful query")

  -- Display math and Mermaid fences anchor to nearby searchable content.
  local blocks = {
    "$$",
    "\\frac{a}{b} m2pruttci",
    "$$",
    "",
    "```mermaid",
    "graph TD",
    "  A --> B",
    "```",
    "",
    "Tail",
  }
  assert_eq(sync.locate_line(blocks, 1).line, 2, "opening $$ anchors to the math below")
  assert_eq(sync.locate_line(blocks, 2).query, "m2pruttci", "display math queries its literal token")
  assert_eq(sync.locate_line(blocks, 3).line, 2, "closing $$ anchors to the math above")
  assert_eq(sync.locate_line(blocks, 5).line, 2, "Mermaid opening anchors above the diagram")
  assert_eq(sync.locate_line(blocks, 6).line, 2, "Mermaid content anchors above the diagram")
  assert_eq(sync.locate_line(blocks, 10).query, "Tail", "text after a diagram is still searchable")
end)


test("save mode watches real file and BufWipeout cleans up session", function()
  local opened_cmd = nil
  local closed = 0
  local alive = true

  local custom_backend = {
    open = function(ctx)
      opened_cmd = ctx.cmd
      alive = true
      return { id = 1 }
    end,
    close = function()
      closed = closed + 1
      alive = false
      return true
    end,
    is_alive = function()
      return alive
    end,
  }

  mddog.setup({
    mdd_cmd = "sh",
    instance_mode = "takeover",
    sync_mode = "save",
    split = { backend = "custom", custom = custom_backend },
  })

  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local real_file = dir .. "/real.md"
  vim.fn.writefile({ "# Real File" }, real_file)

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, real_file)
  vim.bo[buf].filetype = "markdown"
  vim.api.nvim_set_current_buf(buf)

  assert_true(mddog.start({ bufnr = buf }))
  assert_eq(opened_cmd, { "sh", real_file }, "save mode passes real file path to mdd")

  vim.cmd("bwipeout! " .. buf)
  assert_eq(closed, 1, "BufWipeout closes preview split")
  assert_eq(mddog.status({ silent = true, bufnr = buf }), nil, "session removed after wipeout")

  vim.fn.delete(dir, "rf")
end)

test("exec.run_async serializes terminal commands", function()
  local orig_system = vim.system
  local started = {}
  local finished = {}

  vim.system = function(cmd, _, on_exit)
    table.insert(started, cmd[1])
    vim.defer_fn(function()
      table.insert(finished, cmd[1])
      on_exit({ code = 0, stdout = "", stderr = "" })
    end, cmd[1] == "slow" and 25 or 1)
    return { pid = 1 }
  end

  local ok, err = pcall(function()
    exec.run_async({ "slow" })
    exec.run_async({ "fast" })
    assert_eq(started, { "slow" }, "only the first command starts immediately")
    assert_true(vim.wait(200, function()
      return #finished == 2
    end, 5), "both commands finish")
    assert_eq(started, { "slow", "fast" }, "commands start in queue order")
    assert_eq(finished, { "slow", "fast" }, "commands finish in queue order")
  end)

  vim.system = orig_system
  if not ok then
    error(err)
  end
end)

test("user command completion and healthcheck run cleanly", function()
  local completions = vim.fn.getcompletion("MddogPreview ", "cmdline")
  assert_true(vim.tbl_contains(completions, "toggle"), "toggle completion present")
  assert_true(vim.tbl_contains(completions, "refresh"), "refresh completion present")

  local health = require("mddog_preview.health")
  -- Stub vim.health recorders to verify health.check() executes without error
  local msgs = {}
  vim.health = {
    start = function(s) table.insert(msgs, "start:" .. s) end,
    ok = function(s) table.insert(msgs, "ok:" .. s) end,
    info = function(s) table.insert(msgs, "info:" .. s) end,
    warn = function(s) table.insert(msgs, "warn:" .. s) end,
    error = function(s) table.insert(msgs, "err:" .. s) end,
  }
  health.check()
  assert_true(#msgs >= 3, "healthcheck emitted diagnostics")
end)

print(("\nSummary: %d passed, %d failed"):format(passed, failed))
if failed > 0 then
  os.exit(1)
end
