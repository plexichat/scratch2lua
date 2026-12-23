-- Scanner module for tests/idiomatic_lua.lua.
--
-- Keeps the source scanner, project scanner and embedded self-tests in their
-- own file so the CLI driver stays under the 1000-line source limit.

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

-- True when code at pos is require("scratch") / require 'scratch'.
local function require_scratch_at(text, pos)
  if pos > 1 and text:sub(pos - 1, pos - 1):match("[%w_]") then return false end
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
    if text:sub(m, m) ~= ")" then return false end
  end
  return true
end

local HEADER_PATTERN =
  "^%s*local%s+([A-Za-z_][A-Za-z0-9_]*)%s*=%s*require%s*%(%s*[\"']scratch[\"']%s*%)%s*$"

local function escape_pattern(text)
  return (text:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0"))
end

local function previous_non_space(text, pos)
  local i = pos - 1
  while i >= 1 do
    local ch = text:sub(i, i)
    if not ch:match("%s") then return ch end
    i = i - 1
  end
  return ""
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
    local prev = previous_non_space(code, s)
    local after = code:sub(s + tlen, s + tlen)
    if not before:match("[%w_]") and not after:match("[%w_]")
      and prev ~= "." and prev ~= ":" then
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
      local prev = previous_non_space(code, s)
      local member = prev == "." or prev == ":"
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
      local prev = previous_non_space(text, s)
      if prev ~= "." and prev ~= ":" then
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
      local prev = previous_non_space(text, s)
      if prev ~= "." and prev ~= ":" then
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
      local prev = previous_non_space(residual, s)
      local after = residual:sub(s + tlen, s + tlen)
      if not before:match("[%w_]") and not after:match("[%w_]")
        and prev ~= "." and prev ~= ":" then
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

-- -- self-test --------------------------------------------------------------

local SELF_TESTS = {
  { label = "header-only file is clean",
    source = 'local scratch = require("scratch")\n', expected = {} },
  { label = "CRLF, whitespace, single quotes and blank lines around header",
    source = "\r\n  local scratch = require('scratch')  \r\n\r\nlocal x = 1 + 2\r\n", expected = {} },
  { label = "member accesses counted by first identifier",
    source = table.concat({
      'local scratch = require("scratch")', 'local a = scratch.num(1)',
      'local b = scratch.eq(a, a)', 'local c = scratch.join("a", "b")',
      'local d = scratch.stage', 'local e = scratch.yield()',
      'local f = scratch.list_add({}, 1)', 'local g = scratch.list_add({}, 2)',
      'local h = scratch.list_delete({}, 1)',
    }, "\n"),
    expected = { num = 1, eq = 1, join = 1, stage = 1, yield = 1,
      list_add = 2, list_delete = 1 } },
  { label = "scratch.stage.vars counts under stage only",
    source = 'local scratch = require("scratch")\nlocal score = scratch.stage.vars["score"]\n',
    expected = { stage = 1 } },
  { label = "bracket access and bare scratch flagged",
    source = 'local scratch = require("scratch")\nlocal a = scratch["x"]\nlocal b = scratch [1]\nprint(scratch)\nlocal c = scratch\n',
    expected = { ["[expr]"] = 2, scratch = 2 } },
  { label = "aliased require is a require violation",
    source = 'local scratch = require("scratch")\nlocal sc = require("scratch")\n',
    expected = { ['require("scratch")'] = 1 } },
  { label = "require('scratch').run counts under require",
    source = 'local x = require("scratch").run\n',
    expected = { ['require("scratch")'] = 1 } },
  { label = "duplicate header flagged",
    source = 'local scratch = require("scratch")\nlocal scratch = require("scratch")\n',
    expected = { ['require("scratch")'] = 1, scratch = 1 } },
  { label = "comments and string literals ignored",
    source = table.concat({
      'local scratch = require("scratch")',
      '-- scratch.num(1) require("scratch")',
      '--[[', '  scratch.eq(1, 2)', '  scratch.stage',
      '  require("scratch")', ']]',
      '--[==[ scratch.yield() require("scratch") ]==]',
      'local s = "scratch.num(1)"', "local t = 'scratch.stage.vars'",
      'local u = [[scratch.join("a", "b")]]', 'local v = [=[ scratch["x"] ]=]',
      'local w = "require(\\"scratch\\")"',
    }, "\n"), expected = {} },
  { label = "header with trailing comment is not an allowed header",
    source = 'local scratch = require("scratch") -- header\n',
    expected = { ['require("scratch")'] = 1, scratch = 1 } },
  { label = "similar identifiers are not scratch",
    source = 'local my_scratch = {}\nlocal a = my_scratch.num(1)\nlocal b = scratchy.stage\nlocal c = obj.scratch\n',
    expected = {} },
  { label = "comment between tokens still exposes access",
    source = 'local scratch = require("scratch")\nlocal a = scratch --[[member]] .num(1)\n',
    expected = { num = 1 } },
  { label = "runtime header is allowed and pure Lua helpers pass",
    source = 'local runtime = require("scratch")\nlocal function to_number(v) return v + 0 end\nlocal function lt(a, b) return to_number(a) < to_number(b) end\n',
    expected = {} },
  { label = "runtime member accesses count like scratch names",
    source = 'local runtime = require("scratch")\nlocal a = runtime.num(1)\nlocal b = runtime.stage.vars.x\nlocal c = runtime["x"]\nprint(runtime)\n',
    expected = { num = 1, stage = 1, ["[expr]"] = 1, runtime = 1 } },
  { label = "literal scratch use fails even with runtime header",
    source = 'local runtime = require("scratch")\nlocal a = scratch.num(1)\n',
    expected = { num = 1 } },
  { label = "main.lua bootstrap alias is allowed",
    main = true,
    source = 'local runtime = require("scratch")\nlocal run = runtime.run\nrun(project, opts)\n',
    expected = {} },
  { label = "bootstrap alias outside main.lua is flagged",
    source = 'local runtime = require("scratch")\nlocal run = runtime.run\nrun(project, opts)\n',
    expected = { run = 1 } },
  { label = "direct runtime.run in main.lua is flagged",
    main = true,
    source = 'local runtime = require("scratch")\nruntime.run(project, opts)\n',
    expected = { run = 1 } },
  { label = "main.lua preamble before header is allowed",
    main = true,
    source = table.concat({
      'local base = (arg and arg[0] or "main.lua"):match("^(.*[/\\\\])") or ""',
      'package.path = base .. "stdlib/?.lua;" .. base .. "?.lua;" .. package.path',
      'local runtime = require("scratch")',
      'local project = require("project")',
      'local run = runtime.run',
      'run(project, opts)',
    }, "\n"), expected = {} },
  { label = "shared helpers module aliases pass",
    source = table.concat({
      'local helpers = require("helpers")',
      'local to_number = helpers.to_number',
      'local join = helpers.join',
      'local function f(a, b) return join(to_number(a), to_number(b)) end',
    }, "\n"), expected = {} },
  { label = "split module requires and plain tables pass",
    source = table.concat({
      'local procedures_1 = require("sprites.X.procedures_1")',
      'local stage = require("stage")',
      'return { name = "X", stage = stage, sprites = { (require("sprites.X")) }, procedures = procedures_1 }',
    }, "\n"), expected = {} },
  { label = "strided loops pass",
    source = table.concat({
      'local function load_strided(self)',
      '  local f = self.lists.f',
      '  local first = 1',
      '  local last = #f',
      '  if last <= #f then',
      '    local count = math.floor((last - first) / 10 + 0.5)',
      '    for k = 0, count - 1 do',
      '      local i = first + k * 10',
      '      local a, b, c = f[i + 1], f[i + 4], f[i + 7]',
      '      self.lists.out[#self.lists.out + 1] = a .. b .. c .. f[i + 3] .. f[i + 6] .. f[i + 9]',
      '    end',
      '  end',
      'end',
      'for i = 1, #items, 2 do items[i] = items[i] + 1 end',
    }, "\n"), expected = {} },
  { label = "splitter string.find plain and string.sub loop pass",
    source = table.concat({
      'local function split(self, line, delimiter)',
      '  local out = self.lists.out',
      '  local start = 1',
      '  while true do',
      '    local p = string.find(line, delimiter, start, true)',
      '    if not p then',
      '      break',
      '    end',
      '    out[#out + 1] = string.sub(line, start, p - 1)',
      '    start = p + #delimiter',
      '  end',
      '  out[#out + 1] = string.sub(line, start)',
      'end',
    }, "\n"), expected = {} },
  { label = "compaction loops pass",
    source = table.concat({
      'local items = self.lists.items',
      'local write = 1',
      'for read = 1, #items do',
      '  local item = items[read] or ""',
      '  if item ~= "drop" then',
      '    items[write] = item',
      '    write = write + 1',
      '  end',
      'end',
      'for i = #items, write, -1 do items[i] = nil end',
      'for i = #items, write, -1 do table.remove(items) end',
      'for i = #list, 1, -1 do list[i] = nil end',
      'while #list > limit do table.remove(list) end',
    }, "\n"), expected = {} },
  { label = "warp context guards and _warp_yield helper pass",
    source = table.concat({
      'local function _warp_yield(self, _v_cached, _n_cached)',
      '  self.n.cached = _n_cached',
      '  self.vars.cached = _v_cached',
      '  self:yield()',
      '  return self.vars.cached, self.n.cached',
      'end',
      'local function warp_inc(self)',
      '  for _ = 1, 5 do',
      '    local _v = self.n.warp_count + 1',
      '    self.n.warp_count = _v',
      '    self.vars.warp_count = _v',
      '    if self:warp_tick() then',
      '      self:yield()',
      '    end',
      '  end',
      'end',
      'local function on_stage_flag(stage)',
      '  for _ = 1, 3 do',
      '    stage.vars.score = stage.vars.score + 1',
      '    if stage:warp_tick() then',
      '      stage:yield()',
      '    end',
      '  end',
      'end',
      'return { procedures = { warp_inc = { proccode = "warp inc", params = {}, warp = true, body = warp_inc } } }',
    }, "\n"), expected = {} },
  { label = "renamed metadata and bracket keys pass",
    source = table.concat({
      'return {',
      '  name = "renamed",',
      '  sprites = {',
      '    {',
      '      name = "S",',
      '      variables = { x = 0, y = 0, mode = 0 },',
      '      lists = { items = {}, log = {} },',
      '      variable_names = { ["x$2"] = "x", ["y$2"] = "y", ["mode$2"] = "mode" },',
      '      variable_order = { "x$2", "y$2", "mode$2" },',
      '      list_names = { ["items$2"] = "items", ["items$1"] = "items" },',
      '      list_order = { "items$2", "items$1", "log" },',
      '      procedure_names = { get_vert_renamed = "get vert %s" },',
      '      procedure_order = { "get_vert_renamed", "double_meta" },',
      '      procedure_meta = {',
      '        double_meta = { proccode = "double %s", warp = true },',
      '        get_vert_renamed = { proccode = "get vert %s", warp = true },',
      '      },',
      '      procedures = {',
      '        get_vert_renamed = { proccode = "get vert %s", params = {}, warp = true, body = function(self, i) return i end },',
      '        double_meta = { proccode = "double %s", params = {}, warp = true, body = function(self, i) return i * 2 end },',
      '      },',
      '    },',
      '  },',
      '}',
    }, "\n"), expected = {} },
  { label = "member tokens after dot or colon pass",
    source = table.concat({
      'local runtime = require("scratch")',
      'local a = obj.runtime.foo',
      'local b = self.lists.runtime[1]',
      'local c = obj.scratch.foo',
      'local d = self.lists.scratch[1]',
      'local e = obj:runtime()',
    }, "\n"), expected = {} },
  { label = "header-like line inside long comment is ignored",
    source = table.concat({
      '--[=[',
      'local sc = require("scratch")',
      ']=]',
      'local a = sc.num(1)',
    }, "\n"), expected = {} },
  { label = "header-like line inside long string is ignored",
    source = table.concat({
      'local s = [[',
      'local sc = require("scratch")',
      ']]',
      'local a = sc.num(1)',
    }, "\n"), expected = {} },
  { label = "header-like line in long comment does not hide scratch use",
    source = table.concat({
      '--[=[',
      'local scratch = require("scratch")',
      ']=]',
      'local a = scratch.num(1)',
    }, "\n"), expected = { num = 1 } },
  { label = "header after code is flagged",
    source = 'local x = 1\nlocal scratch = require("scratch")\n',
    expected = { ['require("scratch")'] = 1, scratch = 1 } },
  { label = "duplicate main alias is flagged",
    main = true,
    source = 'local runtime = require("scratch")\nlocal run = runtime.run\nlocal run = runtime.run\n',
    expected = { run = 1 } },
  { label = "scratch.warp_tick is flagged",
    source = 'local scratch = require("scratch")\nscratch.warp_tick()\n',
    expected = { warp_tick = 1 } },
  { label = "runtime.warp_tick and runtime.num are flagged",
    source = 'local runtime = require("scratch")\nruntime.warp_tick()\nlocal a = runtime.num(1)\n',
    expected = { warp_tick = 1, num = 1 } },
  { label = "runtime is tracked even with a scratch header",
    source = 'local scratch = require("scratch")\nruntime.warp_tick()\nlocal a = runtime.num(1)\n',
    expected = { warp_tick = 1, num = 1 } },
  { label = "scratch.stage is flagged",
    source = 'local scratch = require("scratch")\nlocal a = scratch.stage\n',
    expected = { stage = 1 } },
  { label = "dispatch opcode and blocks are flagged",
    source = table.concat({
      'local opcode = 1',
      'local blocks = {}',
      'local x = blocks[opcode]',
    }, "\n"),
    expected = { ["dispatch:opcode"] = 2, ["dispatch:blocks"] = 1 } },
  { label = "dispatch vm.run, exec and dispatch call are flagged",
    source = table.concat({
      'vm.run(program)',
      'exec{op = "add"}',
      'dispatch(1)',
    }, "\n"),
    expected = { ["dispatch:vm.run"] = 1, ["dispatch:exec"] = 1, ["dispatch:dispatch"] = 1 } },
  { label = "indirect scratch access is flagged",
    source = table.concat({
      'local a = package.loaded["scratch"]',
      'local b = _G["scratch"]',
      'local c = _G.scratch',
    }, "\n"),
    expected = { ["indirect:scratch"] = 3 } },
}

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

local function scan_corpus_dir(dir)
  local files = list_lua_files(dir)
  if not files or #files == 0 then return nil end
  local refs = 0
  local files_with_refs = 0
  local bad = {}
  for _, rel in ipairs(files) do
    local text = read_file(native(path_join(dir, rel)))
    if not text then
      bad[#bad + 1] = rel .. ": cannot read"
    else
      local base = rel:match("([^/\\]+)$") or rel
      local counts, total = scan_source(text, base == "main.lua")
      if total > 0 then
        refs = refs + total
        files_with_refs = files_with_refs + 1
        local parts = {}
        for name, count in pairs(counts) do
          parts[#parts + 1] = display_name(name) .. "=" .. tostring(count)
        end
        table.sort(parts)
        bad[#bad + 1] = rel .. ": " .. table.concat(parts, ", ")
      end
    end
  end
  return { files = #files, refs = refs, files_with_refs = files_with_refs, bad = bad }
end

local function run_self_test()
  local problems = {}
  for _, case in ipairs(SELF_TESTS) do
    local ok, counts, total = pcall(scan_source, case.source, case.main == true)
    if not ok then
      problems[#problems + 1] = case.label .. ": scanner error: " .. tostring(counts)
    else
      local expected_total = 0
      for _, count in pairs(case.expected) do expected_total = expected_total + count end
      local mismatch = nil
      if total ~= expected_total then
        mismatch = string.format("total expected %d got %d", expected_total, total)
      else
        local expected_names = {}
        for name, count in pairs(case.expected) do
          expected_names[name] = true
          if counts[name] ~= count then
            mismatch = string.format("%s expected %d got %s", name, count,
              tostring(counts[name] or 0))
            break
          end
        end
        if not mismatch then
          for name, count in pairs(counts) do
            if not expected_names[name] then
              mismatch = string.format("unexpected %s=%d", tostring(name), count)
              break
            end
          end
        end
      end
      if mismatch then
        local actual = {}
        for name, count in pairs(counts) do
          actual[#actual + 1] = tostring(name) .. "=" .. tostring(count)
        end
        table.sort(actual)
        problems[#problems + 1] = string.format("%s: %s (got [%s])",
          case.label, mismatch, table.concat(actual, ", "))
      end
    end
  end
  for _, dir in ipairs({ "tests/c_decompiler/golden", "tests/idiomatic_forms" }) do
    local result = scan_corpus_dir(dir)
    if result then
      print(string.format("idiomatic self-test: %s: %d files, %d references",
        dir, result.files, result.refs))
      for _, line in ipairs(result.bad) do
        problems[#problems + 1] = "corpus " .. dir .. " " .. line
      end
    end
  end
  if #problems == 0 then
    print("idiomatic self-test ok")
    return true
  end
  for _, problem in ipairs(problems) do
    print("FAIL " .. problem)
  end
  print(string.format("idiomatic self-test FAILED (%d problems)", #problems))
  return false
end

return {
  scan_source = scan_source,
  scan_project = scan_project,
  display_name = display_name,
  list_lua_files = list_lua_files,
  run_self_test = run_self_test,
  SELF_TESTS = SELF_TESTS,
}
