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

---HTML entities mddog decodes while rendering.
local ENTITIES = {
  amp = "&",
  lt = "<",
  gt = ">",
  quot = '"',
  apos = "'",
  nbsp = " ",
  copy = "©",
  reg = "®",
  rarr = "→",
  larr = "←",
  hellip = "…",
  mdash = "—",
  ndash = "–",
}

---Decode the HTML entities mddog renders as text, leaving unknown ones intact.
---@param segment string
---@return string
local function decode_entities(segment)
  if not segment:find("&", 1, true) then
    return segment
  end
  return (segment:gsub("&([#%w]+);", function(name)
    local named = ENTITIES[name]
    if named then
      return named
    end

    local code
    if name:sub(1, 2):lower() == "#x" then
      code = tonumber(name:sub(3), 16)
    elseif name:sub(1, 1) == "#" then
      code = tonumber(name:sub(2), 10)
    end
    if code then
      local ok, char = pcall(vim.fn.nr2char, code)
      if ok and char ~= "" then
        return char
      end
    end
    return "&" .. name .. ";"
  end))
end

---Remove inline math, keeping escaped dollars and currency amounts intact.
---@param segment string
---@return string
local function strip_inline_math(segment)
  if not segment:find("$", 1, true) then
    return segment
  end
  -- Protect escaped dollars so `\$` stays a literal.
  segment = segment:gsub("\\%$", "\1")
  -- Display math written inline, then single-dollar math. A dollar with a space
  -- just inside it is currency, not math, as GitHub renders it.
  segment = segment:gsub("%$%$(.-)%$%$", function(body)
    if body:match("^%s") or body:match("%s$") then
      return "$$" .. body .. "$$"
    end
    return "\2"
  end)
  segment = segment:gsub("%$(.-)%$", function(body)
    if body == "" or body:match("^%s") or body:match("%s$") then
      return "$" .. body .. "$"
    end
    return "\2"
  end)
  segment = segment:gsub("\1", "\\$")
  return segment
end

---Return a searchable token from a math expression, or nil when it has none.
---mddog lays math out as glyphs: TeX commands, braces, superscripts, and
---subscripts do not appear in the page text, while literal letters and digits do.
---@param line string
---@return string?
function M.math_query(line)
  local source = line:gsub("%%.*$", " ")
  source = source:gsub("\\[a-zA-Z]+%*?", " ")
  source = source:gsub("[{}%^_]", " ")
  local best = nil
  for word in source:gmatch("[%w]+") do
    if #word >= 3 and (not best or #word > #best) then
      best = word
    end
  end
  return best
end

---Strip Markdown markup from one non-fenced line, keeping the text mddog renders.
---@param segment string
---@return string
local function strip_markup(segment)
  -- HTML comments are invisible.
  segment = segment:gsub("<!%-%-.-%-%->", " ")
  -- Images render as pictures, so their alt text is not on the page.
  segment = segment:gsub("!%[[^%]]*%]%([^%)]*%)", " ")
  -- Footnote definitions drop their marker before inline references are removed.
  segment = segment:gsub("^%s*[>%s]*%[%^[^%]]+%]:%s*", "")
  -- Inline footnote references render as a bracketed number, not `[^label]`.
  segment = segment:gsub("%[%^[^%]]+%]", " ")
  -- Math renders as glyphs, not as TeX source.
  segment = strip_inline_math(segment)
  -- Inline and reference links keep their label.
  segment = segment:gsub("%[([^%]]*)%]%([^%)]*%)", "%1")
  segment = segment:gsub("%[([^%]]*)%]%[[^%]]*%]", "%1")
  -- Autolinks keep the URL.
  segment = segment:gsub("<(%a[%w+.-]*:[^>]+)>", "%1")
  -- Other HTML tags are invisible.
  segment = segment:gsub("<[^>]+>", " ")
  -- Backslash escapes keep the escaped character.
  segment = segment:gsub("\\([\\`*_{}%[%]()#+%-%.!>~|%$])", "%1")
  -- Block-structure markers at the start of the line.
  segment = segment:gsub("^%s*#+%s*", "")
  segment = segment:gsub("^%s*>%s?", "")
  segment = segment:gsub("^%s*%[!%w+%]%s*", "")
  segment = segment:gsub("^%s*[%-%*%+]%s+", "")
  segment = segment:gsub("^%s*%d+[%.)]%s+", "")
  segment = segment:gsub("^%s*%[[ xX]%]%s*", "")
  -- Closed ATX headings drop their trailing hashes.
  segment = segment:gsub("%s+#+%s*$", "")
  -- Emphasis markers are not rendered.
  segment = segment:gsub("__([^_]+)__", "%1")
  segment = segment:gsub("(^|[%s%p])_([^_]+)_([%s%p]|$)", "%1%2%3")
  segment = segment:gsub("%*+", "")
  segment = segment:gsub("~~", "")
  return segment
end

---Strip Markdown from a line while leaving inline code spans untouched.
---@param line string
---@return string
local function strip_inline_markdown(line)
  local out = {}
  local i = 1
  local len = #line

  while i <= len do
    local tick_start, tick_end = line:find("`+", i)
    if not tick_start then
      table.insert(out, strip_markup(line:sub(i)))
      break
    end

    if tick_start > i then
      table.insert(out, strip_markup(line:sub(i, tick_start - 1)))
    end

    local fence = line:sub(tick_start, tick_end)
    local close_start, close_end = line:find(fence, tick_end + 1, true)
    if not close_start then
      -- Unclosed inline code: keep the rest as literal text.
      table.insert(out, line:sub(tick_end + 1))
      break
    end

    table.insert(out, line:sub(tick_end + 1, close_start - 1))
    i = close_end + 1
  end

  return table.concat(out)
end

---Return the plain text mddog will render for a source line, or nil when the line
---has no searchable text (blank lines, fences, images, rules, ...).
---@param line string
---@param in_fence? boolean Whether the line is code-block content.
---@return string?
function M.search_query(line, in_fence)
  if not in_fence then
    -- A reference link definition renders nothing. Footnote definitions, which
    -- do render, are handled below.
    if line:match("^%s*%[[^%]]+%]:%s*%S") and not line:match("^%s*%[%^") then
      return nil
    end
  end

  local text = in_fence and line:gsub("\t", " ") or decode_entities(strip_inline_markdown(line))
  -- Keep control characters out of the find prompt, but keep the math separator
  -- until the text is split into runs that do not cross the rendered glyphs.
  text = text:gsub("[%z\1\3-\31\127]", " ")

  if in_fence then
    text = text:gsub("\2", " ")
  elseif text:find("\2", 1, true) then
    -- A query cannot span math: the glyphs sit between the text before and
    -- after it. Keep the run with the longest word, which is the most likely
    -- to be distinctive.
    local best = nil
    local best_word = -1
    for segment in (text .. "\2"):gmatch("(.-)\2") do
      local trimmed = segment:gsub("^%s+", ""):gsub("%s+$", "")
      local longest = 0
      for word in trimmed:gmatch("[%w_]+") do
        if #word > longest then
          longest = #word
        end
      end
      if #trimmed > 0 and (longest > best_word or (longest == best_word and (not best or #trimmed > #best))) then
        best = trimmed
        best_word = longest
      end
    end
    text = best or ""
  end

  -- mddog's find treats runs of whitespace in a query as equivalent.
  text = text:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")

  -- A line that is only math still has searchable glyph text.
  if #text < 2 and not in_fence and line:find("$", 1, true) then
    text = M.math_query(line) or ""
  end

  if #text < 2 then
    return nil
  end

  -- Table cells are separated by tabs in mddog's searchable text, so a query
  -- containing spaces cannot cross a cell boundary. Use the first non-empty cell.
  if not in_fence and text:find("|", 1, true) then
    local cell_query = nil
    for cell in text:gmatch("[^|]+") do
      local trimmed = cell:gsub("^%s+", ""):gsub("%s+$", "")
      if #trimmed >= 2 and not trimmed:match("^[%s%-%*_=+:%.]+$") then
        cell_query = trimmed
        break
      end
    end
    text = cell_query or ""
  end

  -- Markup-only lines such as table rules and horizontal rules have no text.
  if #text < 2 or text:match("^[%s%-%*_=+|:%.]+$") then
    return nil
  end
  return text:sub(1, 200)
end

---Count non-overlapping occurrences of `needle` in `haystack`.
---@param haystack string
---@param needle string
---@param case_sensitive boolean
---@return integer
local function count_occurrences(haystack, needle, case_sensitive)
  if needle == "" then
    return 0
  end
  if not case_sensitive then
    haystack = haystack:lower()
    needle = needle:lower()
  end

  local count = 0
  local pos = 1
  while true do
    local first = haystack:find(needle, pos, true)
    if not first then
      return count
    end
    count = count + 1
    pos = first + #needle
  end
end

---Find the rendered text for `lnum` and its occurrence index on the page.
---Blank or markup-only lines fall back to the nearest previous searchable line,
---then the nearest following one.
---@param lines string[]
---@param lnum integer 1-based source line number
---@return { line: integer, query: string, occurrence: integer, total: integer }?
function M.locate_line(lines, lnum)
  if #lines == 0 then
    return nil
  end
  lnum = math.max(1, math.min(lnum, #lines))

  -- YAML front matter renders as a table of key/value rows. Match each line to
  -- the row it belongs to instead of searching for its literal `key: value` text.
  local front_matter_end = nil
  local front_matter_has_key = false
  if lines[1] and lines[1]:match("^%-%-%-%s*$") then
    for i = 2, #lines do
      if lines[i]:match("^%-%-%-%s*$") or lines[i]:match("^%.%.%.%s*$") then
        front_matter_end = i
        break
      end
      if lines[i]:match("^[^%s#%-][^:]-:") then
        front_matter_has_key = true
      end
    end
    if not front_matter_has_key then
      front_matter_end = nil
    end
  end

  ---The value cell mddog's front-matter table shows for one YAML line.
  ---@param line string
  ---@return string?
  local function front_matter_query(line)
    local key, value = line:match("^([^:%s%-][^:]-):%s*(.*)$")
    if not key then
      return nil
    end
    value = value:gsub("^%s+", ""):gsub("%s+$", "")
    value = value:gsub('^"(.*)"$', "%1"):gsub("^'(.*)'$", "%1")
    if #value >= 2 then
      return value:sub(1, 200)
    end
    key = key:gsub("^%s+", ""):gsub("%s+$", "")
    if #key >= 2 then
      return key
    end
    return nil
  end

  local queries = {}
  local prefer_next = {}
  local fence_char = nil
  local fence_len = 0
  local fence_lang = ""
  local math_fence = false

  for i, line in ipairs(lines) do
    local trimmed = line:match("^%s?%s?%s?(.*)$") or line
    local marker = trimmed:match("^(`+)") or trimmed:match("^(~+)")
    local query = nil

    if front_matter_end and i < front_matter_end then
      if i > 1 then
        -- Lines mddog's reader skips (indented values, list items, comments)
        -- still belong to the table row above them.
        query = front_matter_query(line) or queries[i - 1]
      end
    elseif front_matter_end and i == front_matter_end then
      query = nil
    elseif math_fence then
      if trimmed:match("^%$%$%s*$") then
        math_fence = false
      else
        query = M.math_query(line)
      end
    elseif fence_char ~= nil then
      local closes = marker
        and marker:sub(1, 1) == fence_char
        and #marker >= fence_len
        and trimmed:sub(#marker + 1):match("^%s*$")
      if closes then
        fence_char = nil
        fence_len = 0
        fence_lang = ""
      elseif fence_lang == "mermaid" then
        -- Mermaid renders as a picture, so its source is not searchable.
        query = nil
      elseif fence_lang == "math" then
        query = M.math_query(line)
      else
        query = M.search_query(line, true)
      end
    elseif trimmed:match("^%$%$%s*$") then
      math_fence = true
      prefer_next[i] = true
    elseif marker and #marker >= 3 then
      local ch = marker:sub(1, 1)
      local rest = trimmed:sub(#marker + 1)
      -- Backtick info strings cannot contain backticks per CommonMark.
      if ch ~= "`" or not rest:find("`", 1, true) then
        fence_char = ch
        fence_len = #marker
        fence_lang = (rest:match("^%s*([^%s{]*)") or ""):lower()
        -- A diagram fence has no searchable content, so anchor it to the block
        -- above rather than jumping past it to the next one.
        prefer_next[i] = fence_lang ~= "mermaid"
      else
        query = M.search_query(line, false)
      end
    else
      query = M.search_query(line, false)
    end

    queries[i] = query
  end

  local target = nil
  if queries[lnum] then
    target = lnum
  elseif prefer_next[lnum] then
    -- An opening fence or `$$` is best anchored to its first content line.
    for i = lnum + 1, #lines do
      if queries[i] then
        target = i
        break
      end
    end
  end
  if not target then
    for i = lnum - 1, 1, -1 do
      if queries[i] then
        target = i
        break
      end
    end
  end
  if not target then
    for i = lnum + 1, #lines do
      if queries[i] then
        target = i
        break
      end
    end
  end
  if not target then
    return nil
  end

  local query = queries[target]
  local case_sensitive = query:find("%u") ~= nil
  local occurrence = 0
  local total = 0
  for i = 1, #lines do
    local text = queries[i]
    if text then
      local count = count_occurrences(text, query, case_sensitive)
      total = total + count
      if i < target then
        occurrence = occurrence + count
      end
    end
  end

  return { line = target, query = query, occurrence = occurrence, total = total }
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
