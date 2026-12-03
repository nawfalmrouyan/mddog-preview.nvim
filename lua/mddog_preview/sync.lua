local M = {}

---Return the per-process temporary directory for shadow preview files.
---@return string
function M.temp_root()
  local base = vim.uv.os_tmpdir() or "/tmp"
  return base .. "/mddog-preview-" .. tostring(vim.fn.getpid())
end

---Resolve the target path on disk for a shadow preview file.
---@param bufnr integer
---@param config MddogPreviewConfig
---@param session_key string|integer
---@return string
function M.shadow_path(bufnr, config, session_key)
  local loc = config.shadow_dir or "temp"
  local buf_name = vim.api.nvim_buf_get_name(bufnr)

  if loc == "buffer" and buf_name ~= "" then
    local dir = vim.fs.dirname(buf_name)
    local base = vim.fs.basename(buf_name)
    return dir .. "/.mddog-preview-" .. base
  end

  local dir = loc == "temp" and M.temp_root() or loc
  if loc == "buffer" then
    dir = M.temp_root()
  end

  vim.fn.mkdir(dir, "p")
  if config.instance_mode == "takeover" then
    return dir .. "/takeover.md"
  end
  return dir .. "/buf-" .. tostring(session_key) .. ".md"
end

---@param target string
---@return boolean
local function is_relative_path(target)
  if target == "" then
    return false
  end
  if target:match("^#") or target:match("^/") or target:match("^~") or target:match("^//") then
    return false
  end
  if target:match("^[%a][%w%+%-%.]*:") then
    return false
  end
  return true
end

---@param target string
---@param base_dir string
---@return string
local function resolve_target(target, base_dir)
  local unwrapped = target:match("^<(.*)>$")
  local raw = unwrapped or target

  if not is_relative_path(raw) then
    return target
  end

  local path_part, suffix = raw:match("^([^?#]+)([?#].*)$")
  if not path_part then
    path_part = raw
    suffix = ""
  end

  local abs = vim.fs.normalize(base_dir .. "/" .. path_part) .. suffix
  if unwrapped then
    return "<" .. abs .. ">"
  end
  return abs
end

---Rewrite relative Markdown link/image targets and HTML img src attributes in a single non-code segment.
---@param segment string
---@param base_dir string
---@return string
local function rewrite_segment(segment, base_dir)
  -- Markdown links/images: ](target) or ](target "title")
  segment = segment:gsub("(]%()([^)%s]+)(%s*[^)]*%))", function(prefix, target, tail)
    return prefix .. resolve_target(target, base_dir) .. tail
  end)

  -- HTML <img ... src="..."> or src='...'
  segment = segment:gsub('(<img%s[^>]-src=["\'])([^"\']+)(["\'])', function(prefix, src, quote)
    return prefix .. resolve_target(src, base_dir) .. quote
  end)

  return segment
end

---Rewrite non-code parts of a line, preserving inline backtick spans untouched.
---@param line string
---@param base_dir string
---@return string
local function rewrite_line_outside_inline_code(line, base_dir)
  local out = {}
  local i = 1
  local len = #line

  while i <= len do
    local tick_start, tick_end = line:find("`+", i)
    if not tick_start then
      table.insert(out, rewrite_segment(line:sub(i), base_dir))
      break
    end

    if tick_start > i then
      table.insert(out, rewrite_segment(line:sub(i, tick_start - 1), base_dir))
    end

    local fence = line:sub(tick_start, tick_end)
    local close_start, close_end = line:find(fence, tick_end + 1, true)
    if not close_start then
      table.insert(out, line:sub(tick_start))
      break
    end

    table.insert(out, line:sub(tick_start, close_end))
    i = close_end + 1
  end

  return table.concat(out)
end

---Rewrite relative asset/link paths in Markdown lines relative to `base_dir`,
---skipping fenced code blocks and inline code spans.
---@param lines string[]
---@param base_dir string
---@return string[]
function M.rewrite_relative_paths(lines, base_dir)
  if not base_dir or base_dir == "" then
    return lines
  end

  local result = {}
  local fence_char = nil
  local fence_len = 0

  for _, line in ipairs(lines) do
    local trimmed = line:match("^%s?%s?%s?(.*)$") or line
    local marker = trimmed:match("^(`+)") or trimmed:match("^(~+)")

    if fence_char == nil then
      if marker and #marker >= 3 then
        local ch = marker:sub(1, 1)
        local rest = trimmed:sub(#marker + 1)
        -- Backtick info strings cannot contain backticks per CommonMark
        if ch ~= "`" or not rest:find("`", 1, true) then
          fence_char = ch
          fence_len = #marker
          table.insert(result, line)
        else
          table.insert(result, rewrite_line_outside_inline_code(line, base_dir))
        end
      else
        table.insert(result, rewrite_line_outside_inline_code(line, base_dir))
      end
    else
      table.insert(result, line)
      if marker and marker:sub(1, 1) == fence_char and #marker >= fence_len then
        local rest = trimmed:sub(#marker + 1)
        if rest:match("^%s*$") then
          fence_char = nil
          fence_len = 0
        end
      end
    end
  end

  return result
end

---Write `content` in-place to `path` (preserving inode so inotify file watches stay intact).
---@param path string
---@param content string
---@return boolean, string?
function M.write_in_place(path, content)
  local dir = vim.fs.dirname(path)
  if dir and dir ~= "" then
    vim.fn.mkdir(dir, "p")
  end

  -- 384 == 0o600
  local fd, open_err = vim.uv.fs_open(path, "w", 384)
  if not fd then
    return false, open_err or ("failed to open " .. path)
  end

  local ok_write, write_err = vim.uv.fs_write(fd, content, 0)
  vim.uv.fs_close(fd)

  if not ok_write then
    return false, write_err or ("failed to write " .. path)
  end
  return true, nil
end

---Render buffer lines to the shadow file on disk.
---@param bufnr integer
---@param target_path string
---@param config MddogPreviewConfig
---@return boolean, string?
function M.flush_buffer(bufnr, target_path, config)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return false, "buffer is no longer valid"
  end

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local buf_name = vim.api.nvim_buf_get_name(bufnr)
  if config.rewrite_relative_paths and buf_name ~= "" and config.shadow_dir ~= "buffer" then
    lines = M.rewrite_relative_paths(lines, vim.fs.dirname(buf_name))
  end

  local content = table.concat(lines, "\n") .. "\n"
  return M.write_in_place(target_path, content)
end

---Remove a file if it exists, and prune the per-process temp dir if empty.
---@param path string?
function M.cleanup_file(path)
  if not path or path == "" then
    return
  end
  pcall(vim.uv.fs_unlink, path)
  local root = M.temp_root()
  pcall(vim.uv.fs_rmdir, root)
end

return M
