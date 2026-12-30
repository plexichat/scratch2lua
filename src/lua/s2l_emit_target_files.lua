-- Broadcast/target scalar/asset emission, per-target module assembly, and
-- project file emission.

local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local S = require("s2l_state")
local CLASS = S.CLASS
local emit_util = S.emit_util
local SCRIPT_LINE_CAP = S.SCRIPT_LINE_CAP
local util = require("s2l_util")
local lua_number = util.lua_number
local lua_string = util.lua_string
local pad = util.pad
local unique_filename = util.unique_filename
local is_field_name = util.is_field_name
local field_key = util.field_key
local project = require("s2l_project")
local project_name = project.project_name
local emit_project_monitors = require("s2l_emit_monitor").emit_project_monitors
local emit_target = require("s2l_emit_target")
local emit_costumes = emit_target.emit_costumes
local emit_sounds = emit_target.emit_sounds
local emit_variables = emit_target.emit_variables
local emit_lists = emit_target.emit_lists
local variable_groups = emit_target.variable_groups
local list_groups = emit_target.list_groups
local emit_script = require("s2l_emit_script")
local emit_scripts = emit_script.emit_scripts
local group_scripts = emit_script.group_scripts
local module_lines = emit_script.module_lines
local pack_scripts = emit_script.pack_scripts
local pack_groups = emit_script.pack_groups
local emit_procedure_groups = emit_script.emit_procedure_groups
local emit_procedures = emit_script.emit_procedures
local helper_defs = require("s2l_helper_defs")
local infer = require("s2l_infer").infer
local range_analysis = require("s2l_ranges")

local M = {}

local function emit_broadcasts(broadcasts, depth)
  local p = pad(depth)
  if #broadcasts == 0 then return { p .. 'broadcasts = {},' } end
  local entries = {}
  for _, broadcast in ipairs(broadcasts) do entries[#entries + 1] = lua_string(broadcast.name) end
  local inline = p .. 'broadcasts = { ' .. table.concat(entries, ', ') .. ' },'
  if #inline <= 100 then return { inline } end
  local lines = { p .. 'broadcasts = {' }
  for _, entry in ipairs(entries) do lines[#lines + 1] = p .. '  ' .. entry .. ',' end
  lines[#lines + 1] = p .. '},'
  return lines
end

-- -- target files ------------------------------------------------------------

-- The target's scalar fields, without the surrounding braces.
-- The names whose canonical value the emitter left unwritten. The runtime reads
-- the numeric shadow for them, so its trace, its clones and `of` see the value
-- the script last stored rather than the one the project started with.
local function emit_numeric_only(no_raw, depth)
  local names = {}
  for name in pairs(no_raw or {}) do names[#names + 1] = name end
  if #names == 0 then return {} end
  table.sort(names)
  local p = pad(depth)
  local quoted = {}
  for _, name in ipairs(names) do quoted[#quoted + 1] = lua_string(name) end
  local inline = p .. 'numeric_only = { ' .. table.concat(quoted, ', ') .. ' },'
  if #inline <= 80 then return { inline } end
  local lines = { p .. 'numeric_only = {' }
  for _, text in ipairs(quoted) do lines[#lines + 1] = p .. '  ' .. text .. ',' end
  lines[#lines + 1] = p .. '},'
  return lines
end

local function emit_id_sidecar(field, ids, depth)
  if type(ids) ~= 'table' then return {} end
  local keys = {}
  for key in pairs(ids) do keys[#keys + 1] = key end
  if #keys == 0 then return {} end
  table.sort(keys)
  local p = pad(depth)
  local lines = { p .. field .. ' = {' }
  for _, key in ipairs(keys) do
    lines[#lines + 1] = p .. '  [' .. lua_string(key) .. '] = ' .. lua_string(ids[key]) .. ','
  end
  lines[#lines + 1] = p .. '},'
  return lines
end

local function emit_target_scalars(target, depth)
  local p = pad(depth)
  local lines = {}
  if target.is_stage then
    lines[#lines + 1] = p .. 'current_costume = ' .. lua_number(target.current_costume) .. ','
    lines[#lines + 1] = p .. 'volume = ' .. lua_number(target.volume) .. ','
    lines[#lines + 1] = p .. 'tempo = ' .. lua_number(target.tempo) .. ','
    if target.video_transparency ~= nil and target.video_transparency ~= 50 then
      lines[#lines + 1] = p .. 'video_transparency = ' .. lua_number(target.video_transparency) .. ','
    end
    if target.video_state ~= nil and target.video_state ~= 'off' then
      lines[#lines + 1] = p .. 'video_state = ' .. lua_string(target.video_state) .. ','
    end
    if target.text_to_speech_language ~= nil then
      lines[#lines + 1] = p .. 'text_to_speech_language = ' ..
        lua_string(target.text_to_speech_language) .. ','
    end
  else
    lines[#lines + 1] = p .. 'name = ' .. lua_string(target.name) .. ','
    lines[#lines + 1] = p .. 'x = ' .. lua_number(target.x) ..
      ', y = ' .. lua_number(target.y) .. ', direction = ' .. lua_number(target.direction) ..
      ', size = ' .. lua_number(target.size) .. ','
    lines[#lines + 1] = p .. 'visible = ' .. (target.visible and 'true' or 'false') ..
      ', draggable = ' .. (target.draggable and 'true' or 'false') .. ','
    lines[#lines + 1] = p .. 'rotation_style = ' .. lua_string(target.rotation_style) .. ','
    lines[#lines + 1] = p .. 'layer_order = ' .. lua_number(target.layer_order) .. ','
    lines[#lines + 1] = p .. 'current_costume = ' .. lua_number(target.current_costume) .. ','
    lines[#lines + 1] = p .. 'volume = ' .. lua_number(target.volume) .. ','
  end
  for _, line in ipairs(emit_id_sidecar('variable_ids', target.variable_ids, depth)) do
    lines[#lines + 1] = line
  end
  for _, line in ipairs(emit_id_sidecar('list_ids', target.list_ids, depth)) do
    lines[#lines + 1] = line
  end
  for _, line in ipairs(emit_numeric_only(CLASS.active_no_raw, depth)) do
    lines[#lines + 1] = line
  end
  return lines
end

local function comment_meta_text(text)
  local normalized = text:gsub('\r\n', '\n'):gsub('\r', '\n'):gsub('\n+$', '')
  if normalized:find('\n', 1, true) then
    normalized = normalized:gsub('^\n', '')
  end
  return normalized
end

local function emit_comment_meta(parser, depth)
  local comments = {}
  for _, comment in ipairs(parser and parser.comments or {}) do
    if comment._emitted and type(comment.text) == 'string' then
      local text = comment_meta_text(comment.text)
      if text ~= 'Generated by scratch2lua.' then
        comments[#comments + 1] = {
          text = text,
          x = comment.x or 0,
          y = comment.y or 0,
          width = comment.width or 200,
          height = comment.height or 100,
          minimized = comment.minimized and true or false,
        }
      end
    end
  end
  if #comments == 0 then return {} end
  local p = pad(depth)
  local lines = { p .. 'comment_meta = {' }
  for _, comment in ipairs(comments) do
    lines[#lines + 1] = p .. '  { text = ' .. lua_string(comment.text) ..
      ', x = ' .. lua_number(comment.x) .. ', y = ' .. lua_number(comment.y) ..
      ', width = ' .. lua_number(comment.width) .. ', height = ' .. lua_number(comment.height) ..
      ', minimized = ' .. (comment.minimized and 'true' or 'false') .. ' },'
  end
  lines[#lines + 1] = p .. '},'
  return lines
end

local function emit_target_assets(target, depth)
  local lines = {}
  for _, line in ipairs(emit_costumes(target.costumes, depth, target.asset_dir)) do
    lines[#lines + 1] = line
  end
  for _, line in ipairs(emit_sounds(target.sounds, depth, target.asset_dir)) do
    lines[#lines + 1] = line
  end
  return lines
end

local function module_name(module_path)
  return (string.gsub(module_path, '/', '.'))
end

local function field_ref(base, name)
  if is_field_name(name) then return base .. '.' .. name end
  return base .. '[' .. lua_string(name) .. ']'
end

local function module_local_name(base, index)
  return base .. '_' .. index
end

local function append(target, lines)
  for _, line in ipairs(lines) do target[#target + 1] = line end
end

local function leading_indent(line)
  local first = string.find(line, '[^ ]')
  if first then return first - 1 end
  return #line
end

local function is_word_byte(byte)
  return (byte >= 48 and byte <= 57) or (byte >= 65 and byte <= 90) or
    (byte >= 97 and byte <= 122) or byte == 95
end

local function next_quote_pos(line, from)
  local q1 = string.find(line, '"', from, true)
  local q2 = string.find(line, "'", from, true)
  if q2 and (not q1 or q2 < q1) then return q2 end
  return q1
end

local function scan_receiver_tables(line, receiver)
  local used = {}
  if not string.find(line, receiver, 1, true) then return used end
  if not (string.find(line, 'vars', 1, true) or string.find(line, 'lists', 1, true) or
      string.find(line, '.n', 1, true)) then
    return used
  end
  local i, n = 1, #line
  local rlen = #receiver
  local p_recv = string.find(line, receiver, 1, true)
  local p_quote = next_quote_pos(line, 1)
  local p_comment = string.find(line, '--', 1, true)
  while i <= n do
    if not p_recv and not p_quote and not p_comment then break end
    local stop = p_recv
    if p_quote and (not stop or p_quote < stop) then stop = p_quote end
    if p_comment and (not stop or p_comment < stop) then stop = p_comment end
    if not stop then break end
    if stop == p_comment then break end
    if stop == p_recv then
      local j = p_recv + rlen
      local prev = p_recv > 1 and string.byte(line, p_recv - 1) or 0
      if prev ~= 46 and not is_word_byte(prev) and string.byte(line, j) == 46 then
        local k = j + 1
        while k <= n and is_word_byte(string.byte(line, k)) do k = k + 1 end
        local field = string.sub(line, j + 1, k - 1)
        if field == 'vars' or field == 'n' or field == 'lists' then
          used[field] = true
          if used.vars and used.n and used.lists then return used end
        end
        i = k
      else
        i = j
      end
      p_recv = i <= n and string.find(line, receiver, i, true) or nil
      if p_quote and p_quote < i then p_quote = next_quote_pos(line, i) end
      if p_comment and p_comment < i then p_comment = string.find(line, '--', i, true) end
    else
      local quote = string.byte(line, stop) == 34 and '"' or "'"
      local j = stop + 1
      while j <= n do
        local close = string.find(line, quote, j, true)
        local esc = string.find(line, '\\', j, true)
        if esc and (not close or esc < close) then
          j = esc + 2
        elseif close then
          j = close + 1
          break
        else
          j = n + 1
        end
      end
      i = j
      if p_recv and p_recv < i then p_recv = string.find(line, receiver, i, true) end
      if p_quote and p_quote < i then p_quote = next_quote_pos(line, i) end
      if p_comment and p_comment < i then p_comment = string.find(line, '--', i, true) end
    end
  end
  return used
end

local function replace_receiver_tables(line, receiver, aliases, needles)
  if not string.find(line, receiver, 1, true) then return line end
  local maybe = false
  for i = 1, #needles do
    if string.find(line, needles[i], 1, true) then
      maybe = true
      break
    end
  end
  if not maybe then return line end
  local out = {}
  local last, i, n = 1, 1, #line
  local rlen = #receiver
  local p_recv = string.find(line, receiver, 1, true)
  local p_quote = next_quote_pos(line, 1)
  local p_comment = string.find(line, '--', 1, true)
  while i <= n do
    if not p_recv and not p_quote and not p_comment then break end
    local stop = p_recv
    if p_quote and (not stop or p_quote < stop) then stop = p_quote end
    if p_comment and (not stop or p_comment < stop) then stop = p_comment end
    if not stop then break end
    if stop == p_comment then break end
    if stop == p_recv then
      local j = p_recv + rlen
      local prev = p_recv > 1 and string.byte(line, p_recv - 1) or 0
      if prev ~= 46 and not is_word_byte(prev) and string.byte(line, j) == 46 then
        local k = j + 1
        while k <= n and is_word_byte(string.byte(line, k)) do k = k + 1 end
        local field = string.sub(line, j + 1, k - 1)
        if aliases[field] then
          if p_recv > last then out[#out + 1] = string.sub(line, last, p_recv - 1) end
          out[#out + 1] = aliases[field]
          i = k
          last = k
        else
          i = j
        end
      else
        i = j
      end
      p_recv = i <= n and string.find(line, receiver, i, true) or nil
      if p_quote and p_quote < i then p_quote = next_quote_pos(line, i) end
      if p_comment and p_comment < i then p_comment = string.find(line, '--', i, true) end
    else
      local quote = string.byte(line, stop) == 34 and '"' or "'"
      local j = stop + 1
      while j <= n do
        local close = string.find(line, quote, j, true)
        local esc = string.find(line, '\\', j, true)
        if esc and (not close or esc < close) then
          j = esc + 2
        elseif close then
          j = close + 1
          break
        else
          j = n + 1
        end
      end
      i = j
      if p_recv and p_recv < i then p_recv = string.find(line, receiver, i, true) end
      if p_quote and p_quote < i then p_quote = next_quote_pos(line, i) end
      if p_comment and p_comment < i then p_comment = string.find(line, '--', i, true) end
    end
  end
  if last > n then return table.concat(out) end
  if last == 1 and #out == 0 then return line end
  out[#out + 1] = string.sub(line, last)
  return table.concat(out)
end

local function collect_function_names(header, body)
  local names = {}
  local function add(text)
    for word in text:gmatch('[A-Za-z_][A-Za-z0-9_]*') do names[word] = true end
  end
  local params = header:match('function[^%(]*%(%s*[A-Za-z_][A-Za-z0-9_]*%s*,?(.*)%)')
  if params then add(params) end
  for _, line in ipairs(body) do
    local code = line
    if string.find(code, '--', 1, true) then
      code = code:gsub('%-%-.*$', '')
    end
    local first = string.find(code, '%S')
    if first then
      local b = string.byte(code, first)
      if b == 108 then
        local local_part = code:match('^%s*local%s+([^=]+)')
        if local_part then add(local_part) end
      elseif b == 102 then
        local loop_var = code:match('^%s*for%s+([A-Za-z_][A-Za-z0-9_]*)')
        if loop_var then names[loop_var] = true end
      end
    end
  end
  return names
end

local function choose_alias(base, names, used)
  local candidate = base
  local suffix = 0
  while names[candidate] or used[candidate] do
    suffix = suffix + 1
    candidate = '_' .. base .. (suffix > 1 and tostring(suffix) or '')
  end
  used[candidate] = true
  return candidate
end

local function alias_receiver_tables(lines)
  local out = {}
  local i = 1
  while i <= #lines do
    local line = lines[i]
    local receiver
    if string.find(line, 'function', 1, true) and
        (string.find(line, 'self', 1, true) or string.find(line, 'stage', 1, true)) and
        not line:match('^%s*%-%-') and
        line:match('function%s*%(') and
        (line:match('^%s*local function%s+[A-Za-z_][A-Za-z0-9_]*%s*%(') or
         line:match('=%s*function%s*%(') or
         line:match('^%s*function%s*%(') or
         line:match('^%s*return%s+function%s*%(')) then
      receiver = line:match('function[^%(]*%(%s*([A-Za-z_][A-Za-z0-9_]*)')
    end
    if receiver == 'self' or receiver == 'stage' then
      local header_indent = leading_indent(line)
      local body = {}
      local j = i + 1
      while j <= #lines do
        local candidate = lines[j]
        if leading_indent(candidate) <= header_indent and
            candidate:match('^%s*end[%),}%s]*$') then
          break
        end
        body[#body + 1] = candidate
        j = j + 1
      end
      local used = {}
      for _, body_line in ipairs(body) do
        local fields = scan_receiver_tables(body_line, receiver)
        for field in pairs(fields) do used[field] = true end
      end
      if next(used) then
        local names = collect_function_names(line, body)
        local aliases, alias_names, needles = {}, {}, {}
        local decl_names, decl_values = {}, {}
        for _, field in ipairs({ 'vars', 'n', 'lists' }) do
          if used[field] then
            local alias = choose_alias(field, names, alias_names)
            aliases[field] = alias
            needles[#needles + 1] = '.' .. field
            decl_names[#decl_names + 1] = alias
            decl_values[#decl_values + 1] = receiver .. '.' .. field
          end
        end
        out[#out + 1] = line
        out[#out + 1] = string.rep(' ', header_indent + 2) .. 'local ' ..
          table.concat(decl_names, ', ') .. ' = ' .. table.concat(decl_values, ', ')
        for _, body_line in ipairs(body) do
          out[#out + 1] = replace_receiver_tables(body_line, receiver, aliases, needles)
        end
        if j <= #lines then out[#out + 1] = lines[j] end
        i = j + 1
      else
        for k = i, math.min(j, #lines) do out[#out + 1] = lines[k] end
        i = j + 1
      end
    else
      out[#out + 1] = line
      i = i + 1
    end
  end
  return out
end

local MAX_DECORATION = #(helper_defs.names or {}) + 2

local function module_line_count(body_count, prelude_count)
  return 5 + body_count + (prelude_count > 0 and prelude_count + 1 or 0)
end

local function module_over_cap(body, prelude, cap)
  local n = module_line_count(#body, #prelude)
  if n + MAX_DECORATION <= cap then return false end
  if n > cap then return true end
  return n + helper_defs.decoration_lines(module_lines(body, prelude)) > cap
end

-- Pack groups by their final decorated module size, so helper aliases and
-- receiver-table locals inserted after packing cannot push a module over the
-- line cap.  Each group is aliased once; candidates concatenate aliased lines.
local function pack_measured_groups(groups, cap)
  local files, ranges, current, current_prelude, indices = {}, {}, {}, {}, {}
  local function flush()
    if #current > 0 then
      files[#files + 1] = { aliased_lines = module_lines(current, current_prelude) }
      ranges[#ranges + 1] = indices
      current, current_prelude, indices = {}, {}, {}
    end
  end
  for index, group in ipairs(groups) do
    local lines = alias_receiver_tables(group.lines or group)
    local group_prelude = group.prelude and alias_receiver_tables(group.prelude) or nil
    if #current > 0 then
      local prelude_count = #current_prelude + (group_prelude and #group_prelude or 0)
      local n = module_line_count(#current + #lines, prelude_count)
      if n + MAX_DECORATION <= cap then
        for i = 1, #lines do current[#current + 1] = lines[i] end
        if group_prelude then
          for i = 1, #group_prelude do current_prelude[#current_prelude + 1] = group_prelude[i] end
        end
      else
        local candidate = {}
        for i = 1, #current do candidate[#candidate + 1] = current[i] end
        for i = 1, #lines do candidate[#candidate + 1] = lines[i] end
        local candidate_prelude
        if group_prelude then
          candidate_prelude = {}
          for i = 1, #current_prelude do candidate_prelude[#candidate_prelude + 1] = current_prelude[i] end
          for i = 1, #group_prelude do candidate_prelude[#candidate_prelude + 1] = group_prelude[i] end
        else
          candidate_prelude = current_prelude
        end
        if module_over_cap(candidate, candidate_prelude, cap) then
          flush()
          current = lines
          current_prelude = group_prelude or {}
        else
          current = candidate
          current_prelude = candidate_prelude
        end
      end
    else
      current = lines
      current_prelude = group_prelude or {}
    end
    indices[#indices + 1] = index
  end
  flush()
  return files, ranges
end

-- Order entries for the compiler's display order while keeping the runtime
-- trace's duplicate-name overwrite identical to scratch-vm.  scratch-vm
-- snapshots variables and lists sorted by id, so the last duplicate in
-- sorted-id order wins; duplicates share a display name, so permuting them
-- within their own positions leaves the visible order unchanged.
local function sidecar_order(items)
  local ordered = {}
  for index, item in ipairs(items) do ordered[index] = item end
  local groups = {}
  for index, item in ipairs(ordered) do
    local group = groups[item.name]
    if not group then
      group = {}
      groups[item.name] = group
    end
    group[#group + 1] = index
  end
  for _, indices in pairs(groups) do
    if #indices > 1 then
      local sorted = {}
      for _, index in ipairs(indices) do sorted[#sorted + 1] = ordered[index] end
      table.sort(sorted, function(a, b) return tostring(a.id) < tostring(b.id) end)
      for position, index in ipairs(indices) do ordered[index] = sorted[position] end
    end
  end
  return ordered
end

local function emit_name_aliases(items, field, depth)
  local entries = {}
  for _, item in ipairs(items or {}) do
    if item.lua_name ~= item.name then
      entries[#entries + 1] = '[' .. lua_string(item.lua_name) .. '] = ' .. lua_string(item.name)
    end
  end
  if #entries == 0 then return {} end
  return { pad(depth) .. field .. ' = { ' .. table.concat(entries, ', ') .. ' },' }
end

local function emit_order_sidecar(items, field, depth)
  if #(items or {}) <= 1 then return {} end
  local entries = {}
  for _, item in ipairs(sidecar_order(items)) do
    entries[#entries + 1] = lua_string(item.lua_name)
  end
  return { pad(depth) .. field .. ' = { ' .. table.concat(entries, ', ') .. ' },' }
end

local function emit_target_files(target, module_path, numeric_locals, numeric_globals)
  local parser = target.parser
  local procedures_by_key = {}
  for _, procedure in ipairs(parser.procedures or {}) do procedures_by_key[procedure.key] = procedure end
  local ctx = {
    receiver = target.is_stage and 'stage' or 'self',
    stage_script = target.is_stage and true or false,
    opt = S2L_OPT or 3,
    vectorize = false,
    numeric_locals = numeric_locals or {},
    numeric_globals = numeric_globals or {},
    procedures_by_key = procedures_by_key,
    used_names = { self = true, stage = true, runtime = true,
                   scratch = true, opcode = true, blocks = true },
    escape = CLASS.escape_active,
  }
  S.ACTIVE_LOCAL_LISTS = S.NUMERIC_LOCAL_LISTS[target.name] or {}
  S.ACTIVE_LOCAL_NUMBER_LISTS = S.NUMBER_LOCAL_LISTS[target.name] or {}
  CLASS.active_number = CLASS.number[target.name] or {}
  CLASS.active_strict = CLASS.strict[target.name] or {}
  CLASS.active_no_raw = CLASS.no_raw[target.name] or {}
  emit_util.active_finite_locals = (emit_util.finite_locals or {})[target.name] or {}
  emit_util.active_finite_lists = (emit_util.finite_local_lists or {})[target.name] or {}
  emit_util.active_nan_free_lists = (emit_util.nan_free_local_lists or {})[target.name] or {}
  emit_util.active_string_locals = (emit_util.string_locals or {})[target.name] or {}
  emit_util.active_string_lists = (emit_util.string_local_lists or {})[target.name] or {}
  emit_util.active_nonnum_string_locals = (emit_util.nonnum_string_locals or {})[target.name] or {}
  emit_util.active_nonnum_string_lists = (emit_util.nonnum_string_local_lists or {})[target.name] or {}
  emit_util.active_nonzero_locals = (emit_util.nonzero_locals or {})[target.name] or {}
  emit_util.active_numeric_locals = numeric_locals or {}
  emit_util.numeric_globals = numeric_globals or {}
  range_analysis.activate(target.name)
  local searched = S.SEARCHED_LISTS
  emit_util.active_searched_lists = {
    global = (searched and searched.global) or {},
    local_lists = (searched and searched.local_lists[target.name]) or {},
  }
  local prefix = module_name(module_path)
  local files = {}
  local function add(path, lines)
    local out = alias_receiver_tables(lines)
    out = helper_defs.decorate(out)
    files[#files + 1] = { path = path, lines = out }
  end
  local function add_aliased(path, lines)
    files[#files + 1] = { path = path, lines = helper_defs.decorate(lines) }
  end

  local scalars = emit_target_scalars(target, 1)
  local assets = emit_target_assets(target, 1)
  local variables = emit_variables(target.variables, 1)
  local variable_alias_lines = {}
  for _, line in ipairs(emit_name_aliases(target.variables, 'variable_names', 1)) do
    variable_alias_lines[#variable_alias_lines + 1] = line
  end
  for _, line in ipairs(emit_order_sidecar(target.variables, 'variable_order', 1)) do
    variable_alias_lines[#variable_alias_lines + 1] = line
  end
  local lists = emit_lists(target.lists, 1)
  local list_alias_lines = {}
  for _, line in ipairs(emit_name_aliases(target.lists, 'list_names', 1)) do
    list_alias_lines[#list_alias_lines + 1] = line
  end
  for _, line in ipairs(emit_order_sidecar(target.lists, 'list_order', 1)) do
    list_alias_lines[#list_alias_lines + 1] = line
  end
  local prelude = {}
  ctx.prelude = prelude
  infer.mark_effective_warp(parser.procedures, parser.scripts)
  infer.mark_may_yield(parser.procedures)
  infer.mark_procedure_facts(parser.procedures)
  local procedure_body_cache = {}
  local procedures = emit_procedures(parser.procedures, 1, numeric_locals, numeric_globals, prelude,
    procedure_body_cache)
  local scripts = emit_util.emit_scripts(parser.scripts, 1, ctx)
  ctx.prelude = nil

  local inline = {}
  append(inline, scalars)
  append(inline, assets)
  append(inline, variables)
  append(inline, variable_alias_lines)
  append(inline, lists)
  append(inline, list_alias_lines)
  append(inline, procedures)
  append(inline, scripts)
  local workspace_lines = emit_util.comment_list_lines(parser.workspace_comments, 0)
  local comment_meta = emit_comment_meta(parser, 1)
  for _, line in ipairs(comment_meta) do inline[#inline + 1] = line end
  if 4 + #inline + #prelude + #workspace_lines + 2 <= SCRIPT_LINE_CAP then
    local lines = { '-- Generated by scratch2lua.', 'local runtime = require("scratch")' }
    for _, line in ipairs(workspace_lines) do
      lines[#lines + 1] = line
    end
    if #prelude > 0 then
      lines[#lines + 1] = ''
      append(lines, prelude)
    end
    lines[#lines + 1] = ''
    lines[#lines + 1] = 'return {'
    append(lines, inline)
    lines[#lines + 1] = '}'
    add(module_path .. '.lua', lines)
    return files
  end

  -- Procedures: one module, or several referenced explicitly by the target.
  local procedure_keys = {}
  for _, procedure in ipairs(parser.procedures or {}) do
    procedure_keys[#procedure_keys + 1] = procedure.key
  end
  local used_stems = {}
  local top_locals = {}
  local procedure_groups = emit_procedure_groups(parser.procedures, 1, numeric_locals, numeric_globals, nil,
    procedure_body_cache)
  local packed_procedures, procedure_ranges = pack_measured_groups(
    procedure_groups, SCRIPT_LINE_CAP)
  local procedure_modules = {}
  for index, packed in ipairs(packed_procedures) do
    local base = #packed_procedures == 1 and 'procedures' or ('procedures_' .. index)
    local stem = unique_filename(base, used_stems)
    add_aliased(module_path .. '/' .. stem .. '.lua', packed.aliased_lines)
    local module = { ref = prefix .. '.' .. stem, range = procedure_ranges[index] }
    if #packed_procedures > 1 then
      module.local_name = module_local_name('procedures', index)
      top_locals[#top_locals + 1] = 'local ' .. module.local_name ..
        ' = require("' .. module.ref .. '")'
    end
    procedure_modules[#procedure_modules + 1] = module
  end

  -- Scripts: one module per hat group, split further when a group is too big.
  local script_modules = {}
  local script_total = 0
  for _, group in ipairs(group_scripts(parser.scripts)) do
    local packed, names, counts = pack_scripts(group.scripts, SCRIPT_LINE_CAP - 5, ctx,
                                               module_path, prefix, used_stems, group.name)
    for _, file in ipairs(packed) do add(file.path, file.lines) end
    for index, name in ipairs(names) do
      local count = counts[index] or 1
      script_modules[#script_modules + 1] = { ref = name, count = count }
      script_total = script_total + count
    end
  end
  if #script_modules > 1 then
    for index, module in ipairs(script_modules) do
      module.local_name = module_local_name('scripts', index)
      top_locals[#top_locals + 1] = 'local ' .. module.local_name ..
        ' = require("' .. module.ref .. '")'
    end
  end

  local header = {}
  append(header, scalars)
  append(header, comment_meta)
  append(header, assets)
  append(header, variables)
  append(header, variable_alias_lines)
  append(header, lists)
  append(header, list_alias_lines)
  local refs = {}
  if #procedure_modules == 0 then
    refs[#refs + 1] = '  procedures = {},'
  elseif #procedure_modules == 1 then
    refs[#refs + 1] = '  procedures = require("' .. procedure_modules[1].ref .. '"),'
  else
    refs[#refs + 1] = '  procedures = {'
    for _, module in ipairs(procedure_modules) do
      for _, group_index in ipairs(module.range) do
        local key = procedure_keys[group_index]
        refs[#refs + 1] = '    ' .. field_key(key) .. ' = ' ..
          field_ref(module.local_name, key) .. ','
      end
    end
    refs[#refs + 1] = '  },'
  end
  if script_total == 0 then
    refs[#refs + 1] = '  scripts = {},'
  elseif #script_modules == 1 then
    refs[#refs + 1] = '  scripts = require("' .. script_modules[1].ref .. '"),'
  else
    refs[#refs + 1] = '  scripts = {'
    for _, module in ipairs(script_modules) do
      for item_index = 1, module.count do
        refs[#refs + 1] = '    ' .. module.local_name .. '[' .. item_index .. '],'
      end
    end
    refs[#refs + 1] = '  },'
  end

  -- Variables and lists only move out when the metadata alone would not fit.
  if 4 + #header + #refs + #workspace_lines + #top_locals + 2 > SCRIPT_LINE_CAP then
    local function move_keyed(field, items, groups)
      local keys = {}
      for _, item in ipairs(items) do keys[#keys + 1] = item.lua_name or item.name end
      local packed, ranges = pack_groups(groups, SCRIPT_LINE_CAP - 5)
      local modules = {}
      for index, packed_item in ipairs(packed) do
        local base = #packed == 1 and field or (field .. '_' .. index)
        local stem = unique_filename(base, used_stems)
        add(module_path .. '/' .. stem .. '.lua', module_lines(packed_item.lines, packed_item.prelude))
        local module = { ref = prefix .. '.' .. stem, range = ranges[index] }
        if #packed > 1 then
          module.local_name = module_local_name(field, index)
          top_locals[#top_locals + 1] = 'local ' .. module.local_name ..
            ' = require("' .. module.ref .. '")'
        end
        modules[#modules + 1] = module
      end
      if #modules == 0 then return { '  ' .. field .. ' = {},' } end
      if #modules == 1 then
        return { '  ' .. field .. ' = require("' .. modules[1].ref .. '"),' }
      end
      local lines = { '  ' .. field .. ' = {' }
      for _, module in ipairs(modules) do
        for _, group_index in ipairs(module.range) do
          local name = keys[group_index]
          lines[#lines + 1] = '    ' .. field_key(name) .. ' = ' ..
            field_ref(module.local_name, name) .. ','
        end
      end
      lines[#lines + 1] = '  },'
      return lines
    end
    header = {}
    append(header, scalars)
    append(header, comment_meta)
    append(header, assets)
    append(header, variable_alias_lines)
    append(header, move_keyed('variables', target.variables, variable_groups(target.variables, 1)))
    append(header, list_alias_lines)
    append(header, move_keyed('lists', target.lists, list_groups(target.lists, 1)))
  end

  local lines = { '-- Generated by scratch2lua.', 'local runtime = require("scratch")' }
  for _, line in ipairs(workspace_lines) do
    lines[#lines + 1] = line
  end
  if #top_locals > 0 then
    lines[#lines + 1] = ''
    for _, line in ipairs(top_locals) do lines[#lines + 1] = line end
  end
  lines[#lines + 1] = ''
  lines[#lines + 1] = 'return {'
  append(lines, header)
  append(lines, refs)
  lines[#lines + 1] = '}'
  add(module_path .. '.lua', lines)
  return files
end

local function emit_project(project, stage, sprites, broadcasts)
  local lines = {
    '-- Generated by scratch2lua.',
    '',
    'return {',
    '  name = ' .. lua_string(project_name()) .. ',',
    '  fps = ' .. lua_number(S2L_FPS or 30) .. ',',
  }
  local extensions = {}
  if type(project.extensions) == 'table' then
    for _, name in ipairs(project.extensions) do
      if type(name) == 'string' and name ~= '' then
        extensions[#extensions + 1] = lua_string(name)
      end
    end
  end
  if #extensions > 0 then
    local inline = '  extensions = { ' .. table.concat(extensions, ', ') .. ' },'
    if #inline <= 100 then
      lines[#lines + 1] = inline
    else
      lines[#lines + 1] = '  extensions = {'
      for _, entry in ipairs(extensions) do lines[#lines + 1] = '    ' .. entry .. ',' end
      lines[#lines + 1] = '  },'
    end
  end
  local meta = project.meta
  if type(meta) == 'table' then
    local fields = {}
    for _, field in ipairs({ 'semver', 'vm', 'agent' }) do
      if type(meta[field]) == 'string' then
        fields[#fields + 1] = '    ' .. field .. ' = ' .. lua_string(meta[field]) .. ','
      end
    end
    if #fields > 0 then
      lines[#lines + 1] = '  meta = {'
      for _, line in ipairs(fields) do lines[#lines + 1] = line end
      lines[#lines + 1] = '  },'
    end
  end
  for _, line in ipairs(emit_broadcasts(broadcasts, 1)) do lines[#lines + 1] = line end
  for _, line in ipairs(emit_project_monitors(project.monitors, stage, sprites, 1)) do
    lines[#lines + 1] = line
  end
  lines[#lines + 1] = '  stage = require("stage"),'
  if #sprites > 0 then
    lines[#lines + 1] = '  sprites = {'
    for _, sprite in ipairs(sprites) do
      -- Parenthesised: `require` returns the module and the loader path, and a
      -- call in the last position of a table constructor would expand both.
      lines[#lines + 1] = '    (require("sprites.' .. sprite.module .. '")),'
    end
    lines[#lines + 1] = '  },'
  else
    lines[#lines + 1] = '  sprites = {},'
  end
  lines[#lines + 1] = '}'
  return table.concat(lines, '\n') .. '\n'
end

M.emit_target_files = emit_target_files
M.emit_project = emit_project

return M
