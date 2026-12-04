local config = require("mddog_preview.config")
local split = require("mddog_preview.split")
local sync = require("mddog_preview.sync")

local M = {}

---@class MddogPreviewSession
---@field key string|integer
---@field bufnr integer
---@field target_path string
---@field is_shadow boolean
---@field cwd string
---@field backend_name string
---@field backend table
---@field handle any
---@field timer uv_timer_t?
---@field cursor_timer uv_timer_t?
---@field last_line integer?
---@field shadow_dirty boolean
---@field force_sync boolean
---@field last_flush_at number?
---@field augroup integer?

---@type table<string|integer, MddogPreviewSession>
local sessions = {}

local global_augroup = nil

-- Forward declarations: flushing the shadow file re-anchors the preview, so the
-- flush path needs to schedule a cursor sync, and the cursor path may flush first.
local schedule_cursor_sync

---@param msg string
---@param level? integer
local function notify(msg, level)
  local cfg = config.get()
  local min_level = cfg.notify_level or vim.log.levels.INFO
  local effective = level or vim.log.levels.INFO
  if effective >= min_level or effective >= vim.log.levels.WARN then
    vim.notify("[mddog-preview] " .. msg, effective)
  end
end

---@param bufnr integer
---@return boolean
local function is_followed_filetype(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  local ft = vim.bo[bufnr].filetype
  for _, allowed in ipairs(config.get().filetypes or {}) do
    if ft == allowed then
      return true
    end
  end
  return false
end

---@param bufnr integer
---@return string
local function buffer_cwd(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name ~= "" then
    return vim.fs.dirname(name)
  end
  return vim.fn.getcwd()
end

---@param bufnr integer
---@return string|integer
local function session_key_for(bufnr)
  if config.get().instance_mode == "takeover" then
    return "takeover"
  end
  return bufnr
end

---@param timer uv_timer_t?
local function close_timer(timer)
  if timer then
    pcall(function()
      timer:stop()
      if not timer:is_closing() then
        timer:close()
      end
    end)
  end
end

---@param session MddogPreviewSession
local function stop_timer(session)
  close_timer(session.timer)
  session.timer = nil
  close_timer(session.cursor_timer)
  session.cursor_timer = nil
end

---@param session MddogPreviewSession
local function clear_session_autocmds(session)
  if session.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, session.augroup)
    session.augroup = nil
  end
end

---@param session MddogPreviewSession
---@param opts? { close_split?: boolean }
local function teardown_session(session, opts)
  opts = opts or {}
  stop_timer(session)
  clear_session_autocmds(session)

  if opts.close_split ~= false and session.backend and session.handle then
    pcall(session.backend.close, session.handle)
  end

  if session.is_shadow then
    sync.cleanup_file(session.target_path)
  end

  sessions[session.key] = nil
end

---@param session MddogPreviewSession
---@return boolean
local function verify_alive(session)
  if not session.backend or not session.backend.is_alive then
    return true
  end
  if session.backend.is_alive(session.handle) then
    return true
  end
  teardown_session(session, { close_split = false })
  return false
end

---@param session MddogPreviewSession
---@param immediate? boolean
local function sync_session(session, immediate)
  if not vim.api.nvim_buf_is_valid(session.bufnr) then
    return
  end

  local cfg = config.get()
  if not session.is_shadow then
    -- In save mode, `mdd` watches the real file directly.
    return
  end

  local function flush()
    local ok, err = sync.flush_buffer(session.bufnr, session.target_path, cfg)
    if ok then
      session.shadow_dirty = false
      session.last_flush_at = vim.uv.hrtime() / 1e6
      -- mddog reloads the file in place and keeps its own reading position. The
      -- source may have moved under that anchor, so re-seek to the cursor line
      -- after the reload instead of assuming the preview still matches.
      schedule_cursor_sync(session, cfg.reload_settle_ms or 80, true)
    elseif err then
      notify("failed to sync preview: " .. err, vim.log.levels.ERROR)
    end
  end

  if immediate or cfg.debounce_ms == 0 then
    if session.timer then
      pcall(function()
        session.timer:stop()
      end)
    end
    flush()
    return
  end

  if not session.timer then
    session.timer = vim.uv.new_timer()
  end

  session.timer:stop()
  session.timer:start(
    cfg.debounce_ms,
    0,
    vim.schedule_wrap(function()
      if sessions[session.key] ~= session then
        return
      end
      flush()
    end)
  )
end

---Build a payload that seeks the preview to the text at the cursor line.
---@param session MddogPreviewSession
---@param force? boolean Re-send even when the cursor line is unchanged.
---@return string?
local function compute_scroll_payload(session, force)
  local cur_line = vim.api.nvim_win_get_cursor(0)[1]
  local line_count = vim.api.nvim_buf_line_count(session.bufnr)
  local first_sync = session.last_line == nil

  if not force and session.last_line == cur_line then
    return nil
  end
  session.last_line = cur_line

  ---Search for one rendered string. `from_top` restarts from the top so the
  ---occurrence index is deterministic; a single match does not need that reset.
  ---@param target { query: string, occurrence: integer }
  ---@param from_top boolean
  ---@return string
  local function seek(target, from_top)
    local payload = (from_top and "\x1b[H/" or "/") .. target.query .. "\r"
    if target.occurrence > 0 then
      payload = payload .. string.rep("n", target.occurrence)
    end
    -- Encode Esc as a complete kitty CSI-u sequence. A lone Esc makes mddog
    -- wait for a possible continuation, which leaves the search highlight on
    -- screen for a frame on every cursor move.
    return payload .. "\x1b[27u"
  end

  -- `gg` goes to the top. Home glides there over ~190 ms, so a scrolled preview
  -- visibly animates on every `gg`. When line 1 renders text that occurs only
  -- once, searching for it jumps straight to the first match at the top: no
  -- glide, and it also re-anchors when the cursor was already on line 1. Fall
  -- back to Home for duplicate or unsearchable first lines, and for the very
  -- first sync when mddog may not have rendered the page yet.
  if cur_line <= 1 then
    if not first_sync then
      local lines = vim.api.nvim_buf_get_lines(session.bufnr, 0, -1, false)
      local target = sync.locate_line(lines, 1)
      -- Only search when the target really sits at the top of the page. A first
      -- line that is blank, an image, or a diagram may fall back to text far
      -- below, which must not replace Home's absolute top.
      local at_top = target and (target.line == 1 or (target.line == 2 and lines[1]:match("^%-%-%-%s*$")))
      if at_top and target.total == 1 then
        return seek(target, false)
      end
    end
    -- Home is a single key, so it does not depend on mddog's two-key `gg` prefix.
    return "\x1b[H"
  end
  if line_count > 1 and cur_line >= line_count then
    return "G"
  end

  local lines = vim.api.nvim_buf_get_lines(session.bufnr, 0, -1, false)
  local target = sync.locate_line(lines, cur_line)
  if not target then
    return "\x1b[H"
  end

  -- A unique query needs no reset to the top: mddog's search picks the only
  -- match wherever the view is now. Skipping Home avoids a glide to the top on
  -- every cursor move. Duplicate text still restarts from the top so `n` lands
  -- on the right occurrence.
  return seek(target, target.total > 1)
end

---@param session MddogPreviewSession
---@param force? boolean
local function flush_cursor_sync(session, force)
  local cfg = config.get()
  if not cfg.scroll_sync then
    return
  end
  if not session.backend or type(session.backend.send_text) ~= "function" then
    return
  end
  if not vim.api.nvim_buf_is_valid(session.bufnr) then
    return
  end
  if vim.api.nvim_get_current_buf() ~= session.bufnr then
    return
  end

  -- Searching text that mddog has not loaded yet finds nothing and leaves the
  -- preview at the top. Wait for the pending shadow-file write to land instead;
  -- the flush path re-anchors the cursor once mddog has reloaded.
  if session.is_shadow and cfg.auto_refresh and session.shadow_dirty then
    sync_session(session, false)
    return
  end

  -- A cursor event can land between the flush and mddog's reload. Do not search
  -- the old page in that window; retry once the reload has had time to settle.
  local settle = cfg.reload_settle_ms or 80
  if session.last_flush_at and settle > 0 then
    local elapsed = vim.uv.hrtime() / 1e6 - session.last_flush_at
    local remaining = settle - elapsed
    if remaining > 0 then
      schedule_cursor_sync(session, math.ceil(remaining), force)
      return
    end
  end

  local payload = compute_scroll_payload(session, force)
  if payload and payload ~= "" then
    local ok, sent = pcall(session.backend.send_text, session.handle, payload)
    if not ok or sent == false then
      session.last_line = nil
    end
  end
end

---@param session MddogPreviewSession
---@param delay_ms? integer
---@param force? boolean Re-send even when the cursor line is unchanged.
function schedule_cursor_sync(session, delay_ms, force)
  local cfg = config.get()
  if not cfg.scroll_sync then
    return
  end
  if not session.backend or type(session.backend.send_text) ~= "function" then
    return
  end

  if force then
    session.force_sync = true
  end

  local wait_ms = delay_ms ~= nil and delay_ms or (cfg.cursor_debounce_ms or 50)
  if wait_ms == 0 then
    if session.cursor_timer then
      pcall(function()
        session.cursor_timer:stop()
      end)
    end
    local force_now = session.force_sync
    session.force_sync = false
    flush_cursor_sync(session, force_now)
    return
  end

  if not session.cursor_timer then
    session.cursor_timer = vim.uv.new_timer()
  end

  session.cursor_timer:stop()
  session.cursor_timer:start(
    wait_ms,
    0,
    vim.schedule_wrap(function()
      if sessions[session.key] ~= session then
        return
      end
      local force_now = session.force_sync
      session.force_sync = false
      flush_cursor_sync(session, force_now)
    end)
  )
end

local gg_hook_installed = false
local last_g_at = nil
local GG_WINDOW_MS = 1000

---Watch for `gg` so it re-anchors even when the cursor is already on line 1.
---A CursorMoved event is not enough there: Neovim fires none when the motion
---does not move the cursor, but the preview may still have drifted.
local function install_gg_hook()
  if gg_hook_installed then
    return
  end
  gg_hook_installed = true

  vim.on_key(function(key)
    if key ~= "g" then
      last_g_at = nil
      return
    end
    local mode = vim.api.nvim_get_mode().mode
    if mode:match("^[ictR]") then
      last_g_at = nil
      return
    end
    local now = vim.uv.hrtime() / 1e6
    if not last_g_at or now - last_g_at > GG_WINDOW_MS then
      last_g_at = now
      return
    end
    last_g_at = nil

    local bufnr = vim.api.nvim_get_current_buf()
    local session = sessions[session_key_for(bufnr)]
    if not session or session.bufnr ~= bufnr or not config.get().scroll_sync then
      return
    end

    -- The key callback runs before `gg` moves the cursor. Let the motion and its
    -- CursorMoved event land, then force a sync. This also covers the case where
    -- the cursor was already on line 1 and CursorMoved never fires.
    vim.defer_fn(function()
      if sessions[session.key] ~= session then
        return
      end
      schedule_cursor_sync(session, nil, true)
    end, 10)
  end)
end

---@param session MddogPreviewSession
local function attach_buffer_autocmds(session)
  clear_session_autocmds(session)

  local cfg = config.get()
  local group_name = "MddogPreviewSession_" .. tostring(session.key)
  session.augroup = vim.api.nvim_create_augroup(group_name, { clear = true })

  if cfg.auto_refresh and session.is_shadow then
    local debounced_events = {}
    local has_buf_write = false
    for _, ev in ipairs(cfg.auto_refresh_events or {}) do
      if ev == "BufWritePost" then
        has_buf_write = true
      else
        table.insert(debounced_events, ev)
      end
    end

    if #debounced_events > 0 then
      vim.api.nvim_create_autocmd(debounced_events, {
        group = session.augroup,
        buffer = session.bufnr,
        callback = function()
          session.shadow_dirty = true
          sync_session(session, false)
        end,
      })
    end

    if has_buf_write then
      vim.api.nvim_create_autocmd("BufWritePost", {
        group = session.augroup,
        buffer = session.bufnr,
        callback = function()
          session.shadow_dirty = true
          sync_session(session, true)
        end,
      })
    end
  elseif not session.is_shadow and cfg.scroll_sync then
    -- In save mode mddog reloads the real file after :w; re-anchor once it has.
    vim.api.nvim_create_autocmd("BufWritePost", {
      group = session.augroup,
      buffer = session.bufnr,
      callback = function()
        schedule_cursor_sync(session, cfg.reload_settle_ms or 80, true)
      end,
    })
  end

  if cfg.scroll_sync and session.backend and type(session.backend.send_text) == "function" then
    local scroll_events = cfg.scroll_sync_events or { "CursorMoved", "CursorMovedI" }
    if #scroll_events > 0 then
      vim.api.nvim_create_autocmd(scroll_events, {
        group = session.augroup,
        buffer = session.bufnr,
        callback = function()
          schedule_cursor_sync(session)
        end,
      })
    end
  end

  if cfg.close_on_buf_delete then
    vim.api.nvim_create_autocmd("BufWipeout", {
      group = session.augroup,
      buffer = session.bufnr,
      callback = function()
        if sessions[session.key] == session then
          teardown_session(session, { close_split = true })
        end
      end,
    })
  end
end

local function ensure_global_autocmds()
  install_gg_hook()
  if global_augroup then
    return
  end

  global_augroup = vim.api.nvim_create_augroup("MddogPreviewGlobal", { clear = true })

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = global_augroup,
    callback = function()
      if config.get().close_on_exit then
        M.stop_all()
      else
        for _, session in pairs(vim.tbl_values(sessions)) do
          stop_timer(session)
          clear_session_autocmds(session)
          if session.is_shadow then
            sync.cleanup_file(session.target_path)
          end
        end
        sessions = {}
      end
    end,
  })

  vim.api.nvim_create_autocmd("BufEnter", {
    group = global_augroup,
    callback = function(args)
      local cfg = config.get()
      if cfg.instance_mode ~= "takeover" or not cfg.follow_buf then
        return
      end
      local session = sessions.takeover
      if not session or session.bufnr == args.buf then
        return
      end
      if not is_followed_filetype(args.buf) then
        return
      end
      if not verify_alive(session) then
        return
      end
      M.start({ bufnr = args.buf, silent = true })
    end,
  })
end

---@param bufnr integer
---@param target_path string
---@return string[]
local function build_mdd_cmd(bufnr, target_path)
  local cfg = config.get()
  local cmd = { cfg.mdd_cmd }
  for _, arg in ipairs(cfg.mdd_args or {}) do
    table.insert(cmd, arg)
  end
  table.insert(cmd, target_path)
  local _ = bufnr
  return cmd
end

---Start (or rebind in takeover mode) the mddog preview split for a buffer.
---@param opts? { bufnr?: integer, silent?: boolean }
---@return boolean
function M.start(opts)
  opts = opts or {}
  ensure_global_autocmds()

  local cfg = config.get()
  local bufnr = opts.bufnr or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) then
    notify("invalid buffer", vim.log.levels.ERROR)
    return false
  end

  if vim.fn.executable(cfg.mdd_cmd) ~= 1 then
    notify(("executable %q not found on PATH (install qu8n/mddog first)"):format(cfg.mdd_cmd), vim.log.levels.ERROR)
    return false
  end

  local is_shadow = cfg.sync_mode == "shadow"
  local buf_name = vim.api.nvim_buf_get_name(bufnr)
  if not is_shadow and buf_name == "" then
    notify("save-mode requires a named file on disk (save the buffer or use sync_mode = 'shadow')", vim.log.levels.WARN)
    return false
  end

  local key = session_key_for(bufnr)
  local existing = sessions[key]
  if existing and verify_alive(existing) then
    -- In takeover + shadow mode, reuse the open mddog split without respawning!
    if cfg.instance_mode == "takeover" and existing.is_shadow and is_shadow then
      local switched = existing.bufnr ~= bufnr
      existing.bufnr = bufnr
      existing.cwd = buffer_cwd(bufnr)
      if switched then
        existing.last_line = nil
      end
      existing.shadow_dirty = true
      attach_buffer_autocmds(existing)
      -- Flushing the new buffer also schedules a forced re-anchor after mddog
      -- has reloaded, which replaces the old file with the new one at the top.
      sync_session(existing, true)
      if not opts.silent then
        notify("updated preview for " .. (buf_name ~= "" and vim.fs.basename(buf_name) or "[No Name]"))
      end
      return true
    end

    -- Same buffer already open in multi or save mode: just refresh.
    if existing.bufnr == bufnr then
      sync_session(existing, true)
      return true
    end

    -- Takeover in save mode switching to another file: respawn split on new file.
    teardown_session(existing, { close_split = true })
  end

  local target_path = is_shadow and sync.shadow_path(bufnr, cfg, key) or buf_name
  if is_shadow then
    local ok_write, write_err = sync.flush_buffer(bufnr, target_path, cfg)
    if not ok_write then
      notify("failed to write shadow file: " .. tostring(write_err), vim.log.levels.ERROR)
      return false
    end
  end

  local backend, backend_name, backend_err = split.resolve(cfg)
  if not backend then
    if is_shadow then
      sync.cleanup_file(target_path)
    end
    notify(backend_err or "no split backend available", vim.log.levels.ERROR)
    return false
  end

  local label = buf_name ~= "" and vim.fs.basename(buf_name) or "[No Name]"
  local handle, open_err = backend.open({
    cmd = build_mdd_cmd(bufnr, target_path),
    cwd = buffer_cwd(bufnr),
    title = "mddog: " .. label,
    config = cfg,
  })

  if not handle then
    if is_shadow then
      sync.cleanup_file(target_path)
    end
    notify(open_err or ("failed to open %s split"):format(backend_name), vim.log.levels.ERROR)
    return false
  end

  ---@type MddogPreviewSession
  local session = {
    key = key,
    bufnr = bufnr,
    target_path = target_path,
    is_shadow = is_shadow,
    cwd = buffer_cwd(bufnr),
    backend_name = backend_name,
    backend = backend,
    handle = handle,
    last_line = nil,
    shadow_dirty = false,
    force_sync = false,
    last_flush_at = nil,
  }
  sessions[key] = session
  attach_buffer_autocmds(session)

  if cfg.scroll_sync and vim.api.nvim_get_current_buf() == bufnr and vim.api.nvim_win_get_cursor(0)[1] > 1 then
    schedule_cursor_sync(session, 200, true)
  end

  if not opts.silent then
    notify(("preview started in %s split (%s)"):format(backend_name, cfg.sync_mode))
  end
  return true
end

---Stop the preview session for the current (or specified) buffer.
---@param bufnr? integer
---@return boolean
function M.stop(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local key = session_key_for(bufnr)
  local session = sessions[key]
  if not session then
    notify("no active preview session")
    return false
  end
  teardown_session(session, { close_split = true })
  notify("preview stopped")
  return true
end

---Stop all active preview sessions.
function M.stop_all()
  for _, session in pairs(vim.tbl_values(sessions)) do
    teardown_session(session, { close_split = true })
  end
end

---Toggle preview for the current (or specified) buffer.
---@param bufnr? integer
---@return boolean
function M.toggle(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local key = session_key_for(bufnr)
  local session = sessions[key]
  if session and verify_alive(session) then
    if config.get().instance_mode == "takeover" and session.bufnr ~= bufnr then
      return M.start({ bufnr = bufnr })
    end
    return M.stop(bufnr)
  end
  return M.start({ bufnr = bufnr })
end

---Force an immediate sync/refresh of the active preview.
---@param bufnr? integer
---@return boolean
function M.refresh(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local key = session_key_for(bufnr)
  local session = sessions[key]
  if not session or not verify_alive(session) then
    notify("no active preview session to refresh", vim.log.levels.WARN)
    return false
  end
  if session.is_shadow then
    sync_session(session, true)
  elseif vim.api.nvim_buf_is_valid(session.bufnr) and vim.bo[session.bufnr].modified then
    vim.api.nvim_buf_call(session.bufnr, function()
      vim.cmd("silent update")
    end)
  end
  notify("preview refreshed")
  return true
end

---Move terminal focus to the active preview split pane.
---@param bufnr? integer
---@return boolean
function M.focus(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local key = session_key_for(bufnr)
  local session = sessions[key]
  if not session or not verify_alive(session) then
    notify("no active preview session", vim.log.levels.WARN)
    return false
  end
  if type(session.backend.focus) ~= "function" then
    notify(("backend %s does not support focus"):format(session.backend_name), vim.log.levels.WARN)
    return false
  end
  local ok, err = session.backend.focus(session.handle)
  if not ok then
    notify(err or "failed to focus preview split", vim.log.levels.ERROR)
    return false
  end
  return true
end

---Return active session info (and optionally print a status notification).
---@param opts? { silent?: boolean, bufnr?: integer }
---@return table?
function M.status(opts)
  opts = opts or {}
  local bufnr = opts.bufnr or vim.api.nvim_get_current_buf()
  local key = session_key_for(bufnr)
  local session = sessions[key]
  if not session or not verify_alive(session) then
    if not opts.silent then
      notify("inactive")
    end
    return nil
  end
  local info = {
    key = session.key,
    bufnr = session.bufnr,
    backend = session.backend_name,
    sync_mode = session.is_shadow and "shadow" or "save",
    target_path = session.target_path,
  }
  if not opts.silent then
    notify(("active (%s, %s) -> %s"):format(info.backend, info.sync_mode, info.target_path))
  end
  return info
end

---Configure `mddog-preview.nvim`.
---@param opts? table
---@return MddogPreviewConfig
function M.setup(opts)
  local cfg = config.setup(opts)
  ensure_global_autocmds()
  return cfg
end

---Internal helper for tests to inspect current session map.
---@return table<string|integer, MddogPreviewSession>
function M._sessions()
  return sessions
end

return M
