-- Scanner module for tests/idiomatic_lua.lua.
--
-- Keeps the source scanner and project scanner in their own file so the CLI
-- driver and self-test cases stay under the 1000-line source limit.

local is_windows = package.config:sub(1, 1) == "\\"

local function native(path)
  if is_windows then return (path:gsub("/", "\\")) end
  return path
end

local function path_join(a, b)
  if a == "" then return b end
  local last = a:sub(-1)
  if last == "/" or last == "\\" then return a .. b end
  return a .. "/" .. b
end

local function read_file(path)
  local handle = io.open(path, "rb")
  if not handle then return nil end
  local data = handle:read("*a") or ""
  handle:close()
  return data
end

-- -- scanner ----------------------------------------------------------------

-- Returns level and content start if text[pos..] opens a long bracket [=*[.
local function long_bracket_level(text, pos)
  if text:sub(pos, pos) ~= "[" then return nil end
  local j = pos + 1
  while text:sub(j, j) == "=" do j = j + 1 end
  if text:sub(j, j) == "[" then
    return j - pos - 1, j + 1
  end
  return nil
end

local function skip_short_string(text, pos, quote_char, length)
  while pos <= length do
    local ch = text:sub(pos, pos)
    if ch == "\\" then
      pos = pos + 2
    elseif ch == quote_char then
      return pos + 1
    else
      pos = pos + 1
    end
  end
  return length + 1
end

local function previous_non_space_pos(text, pos)
  local i = pos - 1
  while i >= 1 do
    local ch = text:sub(i, i)
    if not ch:match("%s") then return i, ch end
    i = i - 1
  end
  return 0, ""
end

local function is_member_prefix(text, pos)
  local i, ch = previous_non_space_pos(text, pos)
  if ch == "." then return text:sub(i - 1, i - 1) ~= "." end
  if ch == ":" then return true end
  return false
end

-- True when code at pos is require("scratch") / require 'scratch'.
local function require_scratch_at(text, pos)
  if pos > 1 and text:sub(pos - 1, pos - 1):match("[%w_]") then return false end
  if is_member_prefix(text, pos) then return false end
  if text:sub(pos, pos + 6) ~= "require" then return false end
  if text:sub(pos + 7, pos + 7):match("[%w_]") then return false end
  local j = pos + 7
  while text:sub(j, j):match("%s") do j = j + 1 end
  local parenthesized = false
  if text:sub(j, j) == "(" then
    parenthesized = true
    j = j + 1
    while text:sub(j, j):match("%s") do j = j + 1 end
  end
  local q = text:sub(j, j)
  if q ~= '"' and q ~= "'" then return false end
  local k = j + 1
  local chars = {}
  while true do
    local ch = text:sub(k, k)
    if ch == "" or ch == "\n" or ch == "\\" then return false end
    if ch == q then break end
    chars[#chars + 1] = ch
    k = k + 1
  end
  if table.concat(chars) ~= "scratch" then return false end
  if parenthesized then
    local m = k + 1
    while text:sub(m, m):match("%s") do m = m + 1 end
    local closing = text:sub(m, m)
    if closing ~= ")" and closing ~= "," then return false end
  end
  return true
end

local HEADER_PATTERN =
  "^%s*local%s+([A-Za-z_][A-Za-z0-9_]*)%s*=%s*require%s*%(%s*[\"']scratch[\"']%s*%)%s*$"

local function escape_pattern(text)
  return (text:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0"))
end

local function next_non_space(text, pos)
  local length = #text
  local i = pos
  while i <= length and text:sub(i, i):match("%s") do i = i + 1 end
  return i, text:sub(i, i)
end

-- Replaces comments and string literals with spaces while preserving newlines,
-- so line-oriented header checks can tell code from comments and long strings.
local function mask_non_code(text)
  local out = {}
  local length = #text
  local i = 1
  local chunk_start = 1
  local function flush(upto)
    if upto >= chunk_start then
      out[#out + 1] = text:sub(chunk_start, upto)
    end
  end
  local function mask_range(from, to)
    if to >= from then
      out[#out + 1] = (text:sub(from, to):gsub("[^\n]", " "))
    end
  end
  while i <= length do
    local p = text:find("[-'\"%[r]", i)
    if not p then break end
    local c = text:sub(p, p)
    if c == "-" and text:sub(p + 1, p + 1) == "-" then
      flush(p - 1)
      local level, content_start = long_bracket_level(text, p + 2)
      local stop
      if level then
        local close = "]" .. string.rep("=", level) .. "]"
        local found = text:find(close, content_start, true)
        stop = found and (found + #close - 1) or length
      else
        local nl = text:find("\n", p + 2, true)
        stop = nl and (nl - 1) or length
      end
      mask_range(p, stop)
      i = stop + 1
      chunk_start = i
    elseif c == '"' or c == "'" then
      flush(p - 1)
      local stop = skip_short_string(text, p + 1, c, length) - 1
      mask_range(p, stop)
      i = stop + 1
      chunk_start = i
    elseif c == "[" then
      local level, content_start = long_bracket_level(text, p)
      if level then
        flush(p - 1)
        local close = "]" .. string.rep("=", level) .. "]"
        local found = text:find(close, content_start, true)
        local stop = found and (found + #close - 1) or length
        mask_range(p, stop)
        i = stop + 1
        chunk_start = i
      else
        i = p + 1
      end
    else
      i = p + 1
    end
  end
  flush(length)
  return table.concat(out)
end

local function is_blank_or_comment_line(masked_line)
  return masked_line:match("^%s*$") ~= nil
end

-- Removes at most one leading allowed header line and, for main.lua only, at
-- most one top-level run bootstrap alias. Header-looking lines inside long
-- comments or strings are ignored; headers after real code are left in place
-- so they are reported as violations.
local function strip_allowed_header(text, is_main)
  local mask = mask_non_code(text)
  local lines = {}
  local start = 1
  local length = #text
  while true do
    local nl = text:find("\n", start, true)
    local stop = nl and (nl - 1) or length
    lines[#lines + 1] = {
      start = start,
      stop = stop,
      text = text:sub(start, stop),
      masked = mask:sub(start, stop),
    }
    if not nl then break end
    start = nl + 1
  end
  local header_index = nil
  local header_local = nil
  local first_code = nil
  for index, line in ipairs(lines) do
    if not is_blank_or_comment_line(line.masked) then
      local preamble = false
      if is_main then
        if line.text:match("^%s*local%s+base%s*=") or
            line.text:match("^%s*package%.path%s*=") then
          preamble = true
        end
      end
      if not preamble then
        first_code = index
        break
      end
    end
  end
  if first_code then
    local line = lines[first_code]
    local name = line.text:match(HEADER_PATTERN)
    if name then
      header_index = first_code
      header_local = name
    end
  end
  local alias_index = nil
  if is_main and header_index and header_local then
    local escaped = escape_pattern(header_local)
    local alias_pattern = "^%s*local%s+run%s*=%s*" .. escaped .. "%s*%.%s*run%s*$"
    for index = header_index + 1, #lines do
      local line = lines[index]
      if not is_blank_or_comment_line(line.masked) and line.text:match(alias_pattern) then
        alias_index = index
        break
      end
    end
  end
  local out = {}
  for index, line in ipairs(lines) do
    if index == header_index or index == alias_index then
      out[#out + 1] = ""
    else
      out[#out + 1] = line.text
    end
  end
  return table.concat(out, "\n"), header_local
end

-- Strips Lua comments and string literals, replacing strings with "S" so
-- bracket accesses like scratch["x"] keep their shape. Returns code and the
-- number of require("scratch") calls found in real code.
local function lex_code(text)
  local out = {}
  local require_count = 0
  local length = #text
  local i = 1
  local chunk_start = 1
  while i <= length do
    local p = text:find("[-'\"%[r]", i)
    if not p then break end
    local c = text:sub(p, p)
    if c == "-" and text:sub(p + 1, p + 1) == "-" then
      out[#out + 1] = text:sub(chunk_start, p - 1)
      local level, content_start = long_bracket_level(text, p + 2)
      if level then
        local close = "]" .. string.rep("=", level) .. "]"
        local found = text:find(close, content_start, true)
        i = found and (found + #close) or (length + 1)
      else
        local nl = text:find("\n", p + 2, true)
        i = nl or (length + 1)
      end
      out[#out + 1] = " "
      chunk_start = i
    elseif c == '"' or c == "'" then
      out[#out + 1] = text:sub(chunk_start, p - 1)
      i = skip_short_string(text, p + 1, c, length)
      out[#out + 1] = '"S"'
      chunk_start = i
    elseif c == "[" then
      local level, content_start = long_bracket_level(text, p)
      if level then
        out[#out + 1] = text:sub(chunk_start, p - 1)
        local close = "]" .. string.rep("=", level) .. "]"
        local found = text:find(close, content_start, true)
        i = found and (found + #close) or (length + 1)
        out[#out + 1] = '"S"'
        chunk_start = i
      else
        i = p + 1
      end
    elseif c == "r" then
      if text:sub(p, p + 6) == "require" then
        if require_scratch_at(text, p) then require_count = require_count + 1 end
        i = p + 7
      else
        i = p + 1
      end
    else
      i = p + 1
    end
  end
  if chunk_start <= length then
    out[#out + 1] = text:sub(chunk_start)
  end
  return table.concat(out), require_count
end

local function strip_member_access(code, token, add)
  local tlen = #token
  local out = {}
  local last = 1
  local pos = 1
  while true do
    local s = code:find(token, pos, true)
    if not s then break end
    local before = s > 1 and code:sub(s - 1, s - 1) or ""
    local after = code:sub(s + tlen, s + tlen)
    if not before:match("[%w_]") and not after:match("[%w_]")
      and not is_member_prefix(code, s) then
      local j = s + tlen
      while code:sub(j, j):match("%s") do j = j + 1 end
      local ch = code:sub(j, j)
      if ch == "." then
        local k = j + 1
        while code:sub(k, k):match("%s") do k = k + 1 end
        local name = code:match("^([A-Za-z_][A-Za-z0-9_]*)", k)
        if name then
          add(name)
          out[#out + 1] = code:sub(last, s - 1)
          last = k + #name
          pos = last
        else
          pos = s + tlen
        end
      elseif ch == "[" then
        add("[expr]")
        out[#out + 1] = code:sub(last, s - 1)
        last = j + 1
        pos = last
      else
        pos = s + tlen
      end
    else
      pos = s + tlen
    end
  end
  out[#out + 1] = code:sub(last)
  return table.concat(out)
end

-- Flags dispatch-VM shapes left in emitted code: vm.run, exec{op=, opcode,
-- blocks[ and dispatch*(...) calls.
local function scan_dispatch(code, add)
  local pos = 1
  local length = #code
  while pos <= length do
    local s, e = code:find("[A-Za-z_][A-Za-z0-9_]*", pos)
    if not s then break end
    local before = s > 1 and code:sub(s - 1, s - 1) or ""
    if before:match("[%w_]") then
      pos = s + 1
    else
      local word = code:sub(s, e)
      local member = is_member_prefix(code, s)
      local tail = code:sub(e + 1)
      local _, next_ch = next_non_space(code, e + 1)
      if not member then
        if word == "vm" then
          local _, m_end = tail:find("^%s*%.%s*run")
          if m_end and not tail:sub(m_end + 1, m_end + 1):match("[%w_]") then
            add("dispatch:vm.run")
            pos = e + m_end + 1
          else
            pos = e + 1
          end
        elseif word == "exec" then
          local _, m_end = tail:find("^%s*{%s*op%s*=")
          if m_end then
            add("dispatch:exec")
            pos = e + m_end + 1
          else
            pos = e + 1
          end
        elseif word == "opcode" then
          add("dispatch:opcode")
          pos = e + 1
        elseif word == "blocks" then
          if next_ch == "[" then add("dispatch:blocks") end
          pos = e + 1
        elseif word:sub(1, 8) == "dispatch" then
          if next_ch == "(" then add("dispatch:dispatch") end
          pos = e + 1
        else
          pos = e + 1
        end
      else
        pos = e + 1
      end
    end
  end
end

-- Flags raw indirect scratch access: package.loaded["scratch"], _G["scratch"]
-- and _G.scratch. Comments and strings are masked so only code starts match.
local function scan_indirect(text, add)
  local mask = mask_non_code(text)
  local function is_code(pos)
    local ch = mask:sub(pos, pos)
    return ch ~= "" and ch:match("%S") ~= nil
  end
  local function match_bracket_scratch(tail)
    return tail:match("^%s*%[%s*[\"']scratch[\"']%s*%]") ~= nil
  end
  local function match_dot_scratch(tail)
    local _, e = tail:find("^%s*%.%s*scratch")
    if not e then return false end
    return not tail:sub(e + 1, e + 1):match("[%w_]")
  end
  local pos = 1
  while true do
    local s, e = text:find("package", pos, true)
    if not s then break end
    local before = s > 1 and text:sub(s - 1, s - 1) or ""
    local after = text:sub(e + 1, e + 1)
    if not before:match("[%w_]") and not after:match("[%w_]") and is_code(s) then
      if not is_member_prefix(text, s) then
        local tail = text:sub(e + 1)
        local _, loaded_end = tail:find("^%s*%.%s*loaded")
        if loaded_end then
          local rest = tail:sub(loaded_end + 1)
          if match_bracket_scratch(rest) or match_dot_scratch(rest) then
            add("indirect:scratch")
          end
        end
      end
    end
    pos = e + 1
  end
  pos = 1
  while true do
    local s, e = text:find("_G", pos, true)
    if not s then break end
    local before = s > 1 and text:sub(s - 1, s - 1) or ""
    local after = text:sub(e + 1, e + 1)
    if not before:match("[%w_]") and not after:match("[%w_]") and is_code(s) then
      if not is_member_prefix(text, s) then
        local tail = text:sub(e + 1)
        if match_bracket_scratch(tail) or match_dot_scratch(tail) then
          add("indirect:scratch")
        end
      end
    end
    pos = e + 1
  end
end

-- Returns counts by scratch name and the total for one Lua source text.
local function scan_source(text, is_main)
  text = tostring(text):gsub("\r\n", "\n"):gsub("\r", "\n")
  local remaining, header_local = strip_allowed_header(text, is_main == true)
  local code, require_count = lex_code(remaining)
  local counts = {}
  local function add(name, amount)
    counts[name] = (counts[name] or 0) + (amount or 1)
  end
  if require_count > 0 then add('require("scratch")', require_count) end

  local tokens = { "scratch", "runtime" }
  if header_local and header_local ~= "scratch" and header_local ~= "runtime" then
    tokens[#tokens + 1] = header_local
  end
  local residual = code
  for _, token in ipairs(tokens) do
    residual = strip_member_access(residual, token, add)
  end
  for _, token in ipairs(tokens) do
    local tlen = #token
    local rpos = 1
    while true do
      local s = residual:find(token, rpos, true)
      if not s then break end
      local before = s > 1 and residual:sub(s - 1, s - 1) or ""
      local after = residual:sub(s + tlen, s + tlen)
      if not before:match("[%w_]") and not after:match("[%w_]")
        and not is_member_prefix(residual, s) then
        add(token)
      end
      rpos = s + tlen
    end
  end
  scan_dispatch(code, add)
  scan_indirect(remaining, add)

  local total = 0
  for _, count in pairs(counts) do total = total + count end
  return counts, total
end

local function display_name(name)
  if name == 'require("scratch")' then return 'require("scratch")' end
  if name == "[expr]" then return "scratch[expr]" end
  if name == "scratch" or name == "runtime" then return name end
  if name == "indirect:scratch" then return name end
  if name:sub(1, 9) == "dispatch:" then return name end
  return "scratch." .. name
end

-- -- project scanning -------------------------------------------------------

local function list_lua_files(dir)
  if not io.popen then return nil, "io.popen unavailable" end
  local clean_dir = dir:gsub("[/\\]+$", "")
  if clean_dir == "" then clean_dir = dir end
  local command
  if is_windows then
    command = 'dir /b /s /a-d "' .. native(clean_dir) .. '\\*.lua" 2>nul'
  else
    command = 'find "' .. clean_dir .. '" -type f -name "*.lua" 2>/dev/null'
  end
  local handle = io.popen(command, "r")
  if not handle then return nil, "cannot list output directory " .. dir end
  local raw = {}
  while true do
    local line = handle:read("*l")
    if not line then break end
    line = line:gsub("\r$", "")
    if line ~= "" then raw[#raw + 1] = line end
  end
  handle:close()
  local clean_norm = clean_dir:gsub("\\", "/"):gsub("/+$", "")
  local prefix = clean_norm:lower() .. "/"
  local marker = "/" .. clean_norm:lower() .. "/"
  local files = {}
  local seen = {}
  for _, line in ipairs(raw) do
    local norm = line:gsub("\\", "/")
    local lower = norm:lower()
    local rel
    if lower:sub(1, #prefix) == prefix then
      rel = norm:sub(#prefix + 1)
    else
      local at = lower:find(marker, 1, true)
      if at then
        rel = norm:sub(at + #marker)
      else
        rel = norm
      end
    end
    if rel ~= "" and not seen[rel] then
      seen[rel] = true
      files[#files + 1] = rel
    end
  end
  table.sort(files)
  return files
end

local function scan_project(out_dir)
  local files, err = list_lua_files(out_dir)
  if not files then return nil, err end
  if #files == 0 then return nil, "no .lua files in " .. out_dir end
  local present = {}
  for _, rel in ipairs(files) do present[rel] = true end
  if not present["project.lua"] then return nil, "missing project.lua" end
  if not present["main.lua"] then return nil, "missing main.lua" end
  local files_map = {}
  local names = {}
  local refs = 0
  local files_with_refs = 0
  for _, rel in ipairs(files) do
    local text = read_file(native(path_join(out_dir, rel)))
    if not text then return nil, "cannot read " .. rel end
    local counts, file_total = scan_source(text, rel == "main.lua")
    if file_total > 0 then
      files_map[rel] = counts
      files_with_refs = files_with_refs + 1
      refs = refs + file_total
      for name, count in pairs(counts) do
        names[name] = (names[name] or 0) + count
      end
    end
  end
  return {
    files_scanned = #files,
    files_with_refs = files_with_refs,
    files = files_map,
    names = names,
    refs = refs,
  }
end

return {
  scan_source = scan_source,
  scan_project = scan_project,
  display_name = display_name,
  list_lua_files = list_lua_files,
  read_file = read_file,
}
