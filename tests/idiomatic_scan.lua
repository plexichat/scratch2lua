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

local function escape_pattern(text)
  return (text:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0"))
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
    local p = text:find("[-'\"%[]", i)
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

local HEADER_PATTERN =
  "^%s*local%s+([A-Za-z_][A-Za-z0-9_]*)%s*=%s*require%s*%(%s*[\"']scratch[\"']%s*%)%s*$"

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
    local alias_pattern = "^local%s+run%s*=%s*" .. escaped .. "%s*%.%s*run%s*$"
    for index = header_index + 1, #lines do
      local line = lines[index]
      if not is_blank_or_comment_line(line.masked) then
        if line.masked:match(alias_pattern) then
          alias_index = index
          break
        end
        if not line.masked:match("^local%s+[A-Za-z_][A-Za-z0-9_]*%s*=") then
          break
        end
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

local function utf8_encode(codepoint)
  if codepoint < 0x80 then
    return string.char(codepoint)
  elseif codepoint < 0x800 then
    return string.char(0xC0 + math.floor(codepoint / 0x40),
      0x80 + codepoint % 0x40)
  elseif codepoint < 0x10000 then
    return string.char(0xE0 + math.floor(codepoint / 0x1000),
      0x80 + math.floor(codepoint / 0x40) % 0x40, 0x80 + codepoint % 0x40)
  elseif codepoint < 0x200000 then
    return string.char(0xF0 + math.floor(codepoint / 0x40000),
      0x80 + math.floor(codepoint / 0x1000) % 0x40,
      0x80 + math.floor(codepoint / 0x40) % 0x40, 0x80 + codepoint % 0x40)
  elseif codepoint < 0x4000000 then
    return string.char(0xF8 + math.floor(codepoint / 0x1000000),
      0x80 + math.floor(codepoint / 0x40000) % 0x40,
      0x80 + math.floor(codepoint / 0x1000) % 0x40,
      0x80 + math.floor(codepoint / 0x40) % 0x40, 0x80 + codepoint % 0x40)
  else
    return string.char(0xFC + math.floor(codepoint / 0x40000000),
      0x80 + math.floor(codepoint / 0x1000000) % 0x40,
      0x80 + math.floor(codepoint / 0x40000) % 0x40,
      0x80 + math.floor(codepoint / 0x1000) % 0x40,
      0x80 + math.floor(codepoint / 0x40) % 0x40, 0x80 + codepoint % 0x40)
  end
end

local function decode_short_string(text, start_pos, quote_char, length)
  local chars = {}
  local i = start_pos
  while i <= length do
    local ch = text:sub(i, i)
    if ch == "\\" then
      local nxt = text:sub(i + 1, i + 1)
      if nxt == "n" then
        chars[#chars + 1] = "\n"
        i = i + 2
      elseif nxt == "t" then
        chars[#chars + 1] = "\t"
        i = i + 2
      elseif nxt == "r" then
        chars[#chars + 1] = "\r"
        i = i + 2
      elseif nxt == "a" then
        chars[#chars + 1] = "\a"
        i = i + 2
      elseif nxt == "b" then
        chars[#chars + 1] = "\b"
        i = i + 2
      elseif nxt == "f" then
        chars[#chars + 1] = "\f"
        i = i + 2
      elseif nxt == "v" then
        chars[#chars + 1] = "\v"
        i = i + 2
      elseif nxt == "\\" or nxt == '"' or nxt == "'" then
        chars[#chars + 1] = nxt
        i = i + 2
      elseif nxt == "\n" then
        i = i + 2
      elseif nxt == "z" then
        i = i + 2
        while i <= length and text:sub(i, i):match("%s") do i = i + 1 end
      elseif nxt == "u" then
        if text:sub(i + 2, i + 2) == "{" then
          local close = text:find("}", i + 3, true)
          if close then
            local hex = text:sub(i + 3, close - 1)
            local code = hex ~= "" and tonumber(hex, 16) or nil
            if code and code <= 0x7FFFFFFF then
              chars[#chars + 1] = utf8_encode(code)
            end
            i = close + 1
          else
            i = i + 2
          end
        else
          i = i + 2
        end
      elseif nxt:match("%d") then
        local digits = text:sub(i + 1, i + 3):match("^%d%d?%d?") or ""
        local code = tonumber(digits)
        if code and code <= 255 then chars[#chars + 1] = string.char(code) end
        i = i + 1 + #digits
      elseif nxt == "x" then
        local hex = text:sub(i + 2, i + 3):match("^%x%x")
        if hex then
          chars[#chars + 1] = string.char(tonumber(hex, 16))
          i = i + 4
        else
          chars[#chars + 1] = nxt
          i = i + 2
        end
      else
        chars[#chars + 1] = nxt
        i = i + 2
      end
    elseif ch == quote_char then
      return table.concat(chars), i + 1
    elseif ch == "" then
      return table.concat(chars), length + 1
    else
      chars[#chars + 1] = ch
      i = i + 1
    end
  end
  return table.concat(chars), length + 1
end

local function tokenize(text)
  local tokens = {}
  local length = #text
  local i = 1
  while i <= length do
    local ch = text:sub(i, i)
    if ch:match("%s") then
      i = i + 1
    elseif ch == "-" and text:sub(i + 1, i + 1) == "-" then
      local level, content_start = long_bracket_level(text, i + 2)
      if level then
        local close = "]" .. string.rep("=", level) .. "]"
        local found = text:find(close, content_start, true)
        i = found and (found + #close) or (length + 1)
      else
        local nl = text:find("\n", i + 2, true)
        i = nl or (length + 1)
      end
    elseif ch == '"' or ch == "'" then
      local value, next_pos = decode_short_string(text, i + 1, ch, length)
      tokens[#tokens + 1] = { kind = "string", value = value }
      i = next_pos
    elseif ch == "[" then
      local level, content_start = long_bracket_level(text, i)
      if level then
        local close = "]" .. string.rep("=", level) .. "]"
        local found = text:find(close, content_start, true)
        local stop = found and (found + #close - 1) or length
        local value = found and text:sub(content_start, found - 1) or text:sub(content_start)
        tokens[#tokens + 1] = { kind = "string", value = value }
        i = stop + 1
      else
        tokens[#tokens + 1] = { kind = "symbol", value = "[" }
        i = i + 1
      end
    elseif ch:match("[A-Za-z_]") then
      local _, e = text:find("[A-Za-z_][A-Za-z0-9_]*", i)
      tokens[#tokens + 1] = { kind = "name", value = text:sub(i, e) }
      i = e + 1
    elseif ch:match("%d") then
      local _, e = text:find("[0-9][0-9A-Za-z_%.]*", i)
      tokens[#tokens + 1] = { kind = "number", value = text:sub(i, e) }
      i = e + 1
    else
      local three = text:sub(i, i + 2)
      local two = text:sub(i, i + 1)
      if three == "..." then
        tokens[#tokens + 1] = { kind = "symbol", value = three }
        i = i + 3
      elseif two == ".." or two == "==" or two == "~=" or two == "<=" or
          two == ">=" or two == "::" or two == "//" or two == "<<" or two == ">>" then
        tokens[#tokens + 1] = { kind = "symbol", value = two }
        i = i + 2
      else
        tokens[#tokens + 1] = { kind = "symbol", value = ch }
        i = i + 1
      end
    end
  end
  return tokens
end

local function token_is(tok, kind, value)
  return tok ~= nil and tok.kind == kind and (value == nil or tok.value == value)
end

local function token_is_name(tok, value)
  return token_is(tok, "name", value)
end

local function token_is_symbol(tok, value)
  return token_is(tok, "symbol", value)
end

local function token_is_string(tok, value)
  return token_is(tok, "string", value)
end

local function is_member_token(tokens, index)
  local prev = tokens[index - 1]
  if not prev then return false end
  if prev.kind == "symbol" and (prev.value == "." or prev.value == ":") then
    if prev.value == ":" then
      local before = tokens[index - 2]
      if before and before.kind == "symbol" and before.value == ":" then
        return false
      end
    end
    return true
  end
  return false
end

-- Table constructor keys are only names at the top level of a table field
-- followed by `=`.  Track every delimiter and block frame so commas inside a
-- function body or parenthesized expression in a table constructor do not
-- turn later multi-local/multi-assignment names into keys.
local function mark_table_keys(tokens)
  local is_key = {}
  local stack = {}
  local function top() return stack[#stack] end
  local function mark_field_consumed()
    local frame = top()
    if frame and frame.kind == "table" then frame.expect_field = false end
  end
  local function in_table_field()
    local frame = top()
    return frame ~= nil and frame.kind == "table" and frame.expect_field == true
  end
  for i, tok in ipairs(tokens) do
    if tok.kind == "symbol" then
      local value = tok.value
      if value == "{" then
        mark_field_consumed()
        stack[#stack + 1] = { kind = "table", expect_field = true }
      elseif value == "}" then
        if #stack > 0 and top().kind == "table" then stack[#stack] = nil end
        mark_field_consumed()
      elseif value == "(" then
        mark_field_consumed()
        stack[#stack + 1] = { kind = "paren" }
      elseif value == ")" then
        if #stack > 0 and top().kind == "paren" then stack[#stack] = nil end
        mark_field_consumed()
      elseif value == "[" then
        mark_field_consumed()
        stack[#stack + 1] = { kind = "bracket" }
      elseif value == "]" then
        if #stack > 0 and top().kind == "bracket" then stack[#stack] = nil end
        mark_field_consumed()
      elseif value == "," or value == ";" then
        local frame = top()
        if frame and frame.kind == "table" then frame.expect_field = true end
      end
    elseif tok.kind == "name" then
      local word = tok.value
      if word == "function" or word == "if" or word == "do" or word == "repeat" then
        mark_field_consumed()
        stack[#stack + 1] = { kind = "block" }
      elseif word == "end" or word == "until" then
        if #stack > 0 and top().kind == "block" then stack[#stack] = nil end
        mark_field_consumed()
      else
        if in_table_field() and token_is_symbol(tokens[i + 1], "=") then
          is_key[i] = true
        end
        mark_field_consumed()
      end
    elseif tok.kind == "string" or tok.kind == "number" then
      mark_field_consumed()
    end
  end
  return is_key
end

local function mark_ignored_names(tokens)
  local ignored = mark_table_keys(tokens)
  for i, tok in ipairs(tokens) do
    if token_is_name(tok, "function") then
      local nxt = tokens[i + 1]
      if nxt and nxt.kind == "name" then ignored[i + 1] = true end
    elseif token_is_symbol(tok, "::") and tokens[i + 1] and tokens[i + 1].kind == "name" and
        token_is_symbol(tokens[i + 2], "::") then
      ignored[i + 1] = true
    elseif token_is_name(tok, "goto") and tokens[i + 1] and tokens[i + 1].kind == "name" then
      ignored[i + 1] = true
    end
  end
  return ignored
end

local parse_string_expr
local function parse_string_term(tokens, index, depth)
  if depth > 100 then return nil end
  local tok = tokens[index]
  if token_is(tok, "string") then return tok.value, index + 1 end
  if token_is_symbol(tok, "(") then
    local value, next_i = parse_string_expr(tokens, index + 1, depth + 1)
    if value == nil or not token_is_symbol(tokens[next_i], ")") then return nil end
    return value, next_i + 1
  end
  return nil
end

parse_string_expr = function(tokens, index, depth)
  local value, next_i = parse_string_term(tokens, index, depth or 0)
  if value == nil then return nil end
  local parts = { value }
  local i = next_i
  while token_is_symbol(tokens[i], "..") do
    local right, after = parse_string_term(tokens, i + 1, depth or 0)
    if right == nil then return nil end
    parts[#parts + 1] = right
    i = after
  end
  return table.concat(parts), i
end

local function parse_require_string(tokens, index)
  local tok = tokens[index]
  if token_is_symbol(tok, "(") then
    local value, next_i = parse_string_expr(tokens, index + 1, 0)
    if value == nil then return nil end
    local closing = tokens[next_i]
    if not (token_is_symbol(closing, ")") or token_is_symbol(closing, ",")) then
      return nil
    end
    return value, next_i
  end
  if token_is(tok, "string") then return tok.value, index + 1 end
  return nil
end

local function require_scratch_at(tokens, index)
  if not token_is_name(tokens[index], "require") then return false end
  if is_member_token(tokens, index) then return false end
  local value = parse_require_string(tokens, index + 1)
  return value == "scratch"
end

local function scan_tracked_tokens(tokens, tracked, ignored, add)
  for i, tok in ipairs(tokens) do
    if tok.kind == "name" and tracked[tok.value] and not ignored[i] then
      if not is_member_token(tokens, i) then
        local next_tok = tokens[i + 1]
        if token_is_symbol(next_tok, ".") or token_is_symbol(next_tok, ":") then
          local member = tokens[i + 2]
          if member and member.kind == "name" then
            add(member.value)
          elseif token_is_symbol(member, "[") then
            add(tok.value .. "[expr]")
          end
        elseif token_is_symbol(next_tok, "[") then
          add(tok.value .. "[expr]")
        else
          add(tok.value)
        end
      end
    end
  end
end

local function match_bracket_string(tokens, index, target)
  if not token_is_symbol(tokens[index], "[") then return nil end
  local value, next_i = parse_string_expr(tokens, index + 1, 0)
  if value == target and token_is_symbol(tokens[next_i], "]") then
    return next_i + 1
  end
  return nil
end

local function scan_dispatch_tokens(tokens, ignored, add)
  for i, tok in ipairs(tokens) do
    if tok.kind == "name" and not ignored[i] and not is_member_token(tokens, i) then
      local word = tok.value
      local next_tok = tokens[i + 1]
      if word == "vm" then
        if token_is_symbol(next_tok, ".") or token_is_symbol(next_tok, ":") then
          if token_is_name(tokens[i + 2], "run") then add("dispatch:vm.run") end
        elseif match_bracket_string(tokens, i + 1, "run") then
          add("dispatch:vm.run")
        end
      elseif word == "exec" then
        local j = i + 1
        if token_is_symbol(tokens[j], "(") then j = j + 1 end
        if token_is_symbol(tokens[j], "{") then
          local k = j + 1
          if token_is_name(tokens[k], "op") and token_is_symbol(tokens[k + 1], "=") then
            add("dispatch:exec")
          else
            local after = match_bracket_string(tokens, k, "op")
            if after and token_is_symbol(tokens[after], "=") then add("dispatch:exec") end
          end
        end
      elseif word == "opcode" then
        add("dispatch:opcode")
      elseif word == "blocks" then
        if token_is_symbol(next_tok, "[") then add("dispatch:blocks") end
      elseif word == "dispatch" then
        if token_is_symbol(next_tok, "(") or
            (next_tok and next_tok.kind == "string") or
            token_is_symbol(next_tok, "{") then
          add("dispatch:dispatch")
        end
      end
    end
  end
end

local function match_member_string(tokens, index, target)
  local tok = tokens[index]
  if token_is_symbol(tok, ".") then
    if token_is_name(tokens[index + 1], target) then return index + 2 end
  elseif token_is_symbol(tok, "[") then
    local value, next_i = parse_string_expr(tokens, index + 1, 0)
    if value == target and token_is_symbol(tokens[next_i], "]") then
      return next_i + 1
    end
  end
  return nil
end

local function scan_indirect_tokens(tokens, ignored, add)
  for i, tok in ipairs(tokens) do
    if tok.kind == "name" and not ignored[i] and not is_member_token(tokens, i) then
      local word = tok.value
      if word == "package" then
        local after_loaded = match_member_string(tokens, i + 1, "loaded")
        if after_loaded and match_member_string(tokens, after_loaded, "scratch") then
          add("indirect:scratch")
        end
      elseif word == "_G" or word == "_ENV" then
        if match_member_string(tokens, i + 1, "scratch") then
          add("indirect:scratch")
        else
          local after_require = match_member_string(tokens, i + 1, "require")
          if after_require and parse_require_string(tokens, after_require) == "scratch" then
            add("indirect:scratch")
          end
        end
      elseif word == "rawget" then
        if token_is_symbol(tokens[i + 1], "(") and
            (token_is_name(tokens[i + 2], "_G") or token_is_name(tokens[i + 2], "_ENV")) and
            token_is_symbol(tokens[i + 3], ",") then
          if parse_string_expr(tokens, i + 4, 0) == "scratch" then
            add("indirect:scratch")
          end
        end
      end
    end
  end
end

-- Returns counts by scratch name and the total for one Lua source text.
local function scan_source(text, is_main)
  text = tostring(text):gsub("\r\n", "\n"):gsub("\r", "\n")
  local remaining, header_local = strip_allowed_header(text, is_main == true)
  local tokens = tokenize(remaining)
  local ignored = mark_ignored_names(tokens)
  local counts = {}
  local function add(name, amount)
    counts[name] = (counts[name] or 0) + (amount or 1)
  end
  local require_count = 0
  for i, tok in ipairs(tokens) do
    if token_is_name(tok, "require") and require_scratch_at(tokens, i) then
      require_count = require_count + 1
    end
  end
  if require_count > 0 then add('require("scratch")', require_count) end

  local tracked = { scratch = true, runtime = true }
  if header_local and header_local ~= "scratch" and header_local ~= "runtime" then
    tracked[header_local] = true
  end
  scan_tracked_tokens(tokens, tracked, ignored, add)
  scan_dispatch_tokens(tokens, ignored, add)
  scan_indirect_tokens(tokens, ignored, add)

  local total = 0
  for _, count in pairs(counts) do total = total + count end
  return counts, total
end

local function display_name(name)
  if name == 'require("scratch")' then return 'require("scratch")' end
  if name == "[expr]" then return "scratch[expr]" end
  if name:sub(-6) == "[expr]" then return name end
  if name == "scratch" or name == "runtime" then return name end
  if name == "indirect:scratch" then return name end
  if name:sub(1, 9) == "dispatch:" then return name end
  return "scratch." .. name
end

-- -- project scanning -------------------------------------------------------

local function current_dir()
  if io.popen then
    local ok, handle = pcall(io.popen, is_windows and "cd" or "pwd")
    if ok and handle then
      local dir = handle:read("*l")
      handle:close()
      if dir then
        dir = dir:gsub("\r$", "")
        if dir ~= "" then return dir end
      end
    end
  end
  return (os.getenv("PWD") or "."):gsub("[/\\]+$", "")
end

local function absolute_dir(dir)
  local path = tostring(dir or "."):gsub("\\", "/")
  local drive = path:match("^(%a:)/")
  local root = path:sub(1, 1) == "/"
  if drive then
    path = path:sub(4)
  elseif root then
    path = path:sub(2)
  else
    local cwd = current_dir():gsub("\\", "/")
    local cwd_drive = cwd:match("^(%a:)/")
    if cwd_drive then
      drive = cwd_drive
      cwd = cwd:sub(4)
    elseif cwd:sub(1, 1) == "/" then
      root = true
      cwd = cwd:sub(2)
    end
    if path == "" or path == "." then
      path = cwd
    else
      if path:sub(1, 2) == "./" then path = path:sub(3) end
      path = cwd .. "/" .. path
    end
  end
  local parts = {}
  for part in path:gmatch("[^/]+") do
    if part == "." then
    elseif part == ".." then
      if #parts > 0 and parts[#parts] ~= ".." then
        parts[#parts] = nil
      else
        parts[#parts + 1] = ".."
      end
    else
      parts[#parts + 1] = part
    end
  end
  local body = table.concat(parts, "/")
  if drive then return drive .. "/" .. body end
  if root then return "/" .. body end
  return body ~= "" and body or "."
end

local function list_lua_files(dir)
  if not io.popen then return nil, "io.popen unavailable" end
  local clean_dir = absolute_dir(dir)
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
  if clean_norm == "" then clean_norm = "/" end
  local prefix = clean_norm == "/" and "/" or (clean_norm:lower() .. "/")
  local marker = clean_norm == "/" and "/" or ("/" .. clean_norm:lower() .. "/")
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
    local text = read_file(native(path_join(absolute_dir(out_dir), rel)))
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
