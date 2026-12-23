-- Script/procedure emission, hat grouping, file splitting/packing, parameter
-- emission, and stage-list hoisting.

local S = require("s2l_state")
local CLASS = S.CLASS
local emit_util = S.emit_util
local util = require("s2l_util")
local lua_string = util.lua_string
local pad = util.pad
local sanitize_identifier = util.sanitize_identifier
local unique_identifier = util.unique_identifier
local unique_filename = util.unique_filename
local helper_defs = require("s2l_helper_defs")
local HELPER_NAMES = { helpers = true, runtime = true, self = true, stage = true }
for _, name in ipairs(helper_defs.names or {}) do HELPER_NAMES[name] = true end
local emit_stmt_mod = require("s2l_emit_stmt")
local emit_stmt = emit_stmt_mod.emit_stmt
local emit_body = emit_stmt_mod.emit_body
local cse_prepare = emit_stmt_mod.cse_prepare
local emit_expr = require("s2l_emit_expr").emit_expr
require("s2l_emit_cache")
local infer = require("s2l_infer").infer

local M = {}

local hoist_stage_lists

local HAT_EVENTS = {
  when_key_pressed = { when = 'key_pressed', fields = { { key = 'key', index = 1 } } },
  when_broadcast = { when = 'broadcast', fields = { { key = 'message', index = 1 } } },
  when_this_sprite_clicked = { when = 'clicked' },
  when_stage_clicked = { when = 'stage_clicked' },
  when_backdrop_switches_to = { when = 'backdrop_switches_to', fields = { { key = 'name', index = 1 } } },
  when_greater_than = { when = 'greater_than', fields = { { key = 'what', index = 1 }, { key = 'value', index = 2 } } },
  when_cloned = { when = 'clone' },
}

local function literal_string(arg)
  if type(arg) == 'table' and arg.k == 'lit' and type(arg.value) == 'string' then
    return arg.value
  end
  return nil
end

local function script_function_name(script)
  local first = script.args and script.args[1]
  local hat = script.hat
  if hat == 'when_green_flag' then return 'when_green_flag' end
  if hat == 'when_key_pressed' then
    local key = literal_string(first)
    if key then return sanitize_identifier('when_key_' .. key, 'when_key_pressed') end
    return 'when_key_pressed'
  end
  if hat == 'when_broadcast' then
    local message = literal_string(first)
    if message then return sanitize_identifier('when_broadcast_' .. message, 'when_broadcast') end
    return 'when_broadcast'
  end
  if hat == 'when_this_sprite_clicked' then return 'when_clicked' end
  if hat == 'when_stage_clicked' then return 'when_stage_clicked' end
  if hat == 'when_backdrop_switches_to' then
    local name = literal_string(first)
    if name then return sanitize_identifier('when_backdrop_' .. name, 'when_backdrop') end
    return 'when_backdrop'
  end
  if hat == 'when_greater_than' then return 'when_greater_than' end
  if hat == 'when_cloned' then return 'when_cloned' end
  return sanitize_identifier(hat or 'script', 'script')
end

local function hat_event_prefix(script, ctx)
  local spec = HAT_EVENTS[script.hat]
  if not spec then return nil end
  local parts = { '{ when = "' .. spec.when .. '"' }
  for _, field in ipairs(spec.fields or {}) do
    local arg = script.args and script.args[field.index]
    if arg == nil then arg = { k = 'lit', value = '' } end
    parts[#parts + 1] = field.key .. ' = ' .. emit_expr(arg, ctx)
  end
  parts[#parts + 1] = 'run = '
  return table.concat(parts, ', ')
end

-- One script as an event entry: a green-flag function directly in the table,
-- or `{ when = ..., run = function(self) ... end }`, emitted at `depth`.
local function emit_script(script, depth, ctx)
  local p = pad(depth)
  ctx.builder_names = {}
  ctx.cse, ctx.cse_names, ctx.cse_count = nil, nil, nil
  local event_prefix = script.hat ~= 'when_green_flag' and hat_event_prefix(script, ctx) or nil
  if ctx.prelude then
    local base = script_function_name(script)
    ctx.prelude.names = ctx.prelude.names or {}
    for name in pairs(HELPER_NAMES) do ctx.prelude.names[name] = true end
    local name = unique_identifier(base, ctx.prelude.names)
    if #ctx.prelude > 0 then ctx.prelude[#ctx.prelude + 1] = '' end
    ctx.prelude[#ctx.prelude + 1] = 'local function ' .. name .. '(' .. ctx.receiver .. ')'
    local body = hoist_stage_lists(emit_body(script.body, 1, ctx), nil, ctx.receiver)
    for _, line in ipairs(body) do ctx.prelude[#ctx.prelude + 1] = line end
    ctx.prelude[#ctx.prelude + 1] = 'end'
    local lines = emit_util.node_comment_lines(script, depth)
    if script.hat == 'when_green_flag' then
      lines[#lines + 1] = p .. name .. ','
    else
      lines[#lines + 1] = p .. (event_prefix or '{ run = ') .. name .. (event_prefix and ' },' or ' },')
    end
    return lines
  end
  local lines = emit_util.node_comment_lines(script, depth)
  local body = hoist_stage_lists(emit_body(script.body, depth + 1, ctx), nil, ctx.receiver)
  if script.hat == 'when_green_flag' then
    lines[#lines + 1] = p .. 'function(' .. ctx.receiver .. ')'
    for _, line in ipairs(body) do lines[#lines + 1] = line end
    lines[#lines + 1] = p .. 'end,'
  else
    lines[#lines + 1] = p .. (event_prefix or '{ run = ') .. 'function(' .. ctx.receiver .. ')'
    for _, line in ipairs(body) do lines[#lines + 1] = line end
    lines[#lines + 1] = p .. (event_prefix and 'end },' or 'end },')
  end
  return lines
end

function emit_util.emit_scripts(scripts, depth, ctx)
  local p = pad(depth)
  if #scripts == 0 then return { p .. 'scripts = {},' } end
  local lines = { p .. 'scripts = {' }
  for _, script in ipairs(scripts) do
    for _, line in ipairs(emit_script(script, depth + 1, ctx)) do lines[#lines + 1] = line end
  end
  lines[#lines + 1] = p .. '},'
  return lines
end

-- -- script splitting --------------------------------------------------------

-- Group key for a hat.  Broadcasts get a module each, because a broadcast is
-- the unit a reader looks for; every other hat groups by kind, so a sprite with
-- twenty `when key pressed` scripts gets one `keys.lua` rather than twenty
-- five-line files.
local HAT_GROUP = {
  when_green_flag = 'green_flag',
  when_key_pressed = 'keys',
  when_this_sprite_clicked = 'clicked',
  when_stage_clicked = 'stage_clicked',
  when_backdrop_switches_to = 'backdrop',
  when_greater_than = 'greater_than',
  when_cloned = 'cloned',
}

local function group_name(script)
  if script.hat == 'when_broadcast' then
    local name = script.args[1]
    local text = name and name.k == 'lit' and type(name.value) == 'string' and name.value or ''
    return sanitize_identifier('broadcast_' .. text, 'broadcast')
  end
  return HAT_GROUP[script.hat] or sanitize_identifier(script.hat, 'script')
end

-- Scripts grouped by hat, in first-appearance order so the file set and the
-- order inside each file depend only on the project.
local function group_scripts(scripts)
  local groups, order = {}, {}
  for _, script in ipairs(scripts) do
    local name = group_name(script)
    local group = groups[name]
    if not group then
      group = { name = name, scripts = {} }
      groups[name] = group
      order[#order + 1] = group
    end
    group.scripts[#group.scripts + 1] = script
  end
  return order
end

-- Body statements as one line group each, so a script can be cut between
-- statements without splitting a loop or an if.
local function emit_body_groups(body, depth, ctx)
  local groups = {}
  for index, statement in ipairs(body or {}) do
    local saved_prev = ctx.prev_stmt
    ctx.prev_stmt = index > 1 and body[index - 1] or nil
    local group = emit_util.node_comment_lines(statement, depth)
    local cse_lines, saved_cse = cse_prepare(statement, depth, ctx)
    for _, line in ipairs(cse_lines) do group[#group + 1] = line end
    for _, line in ipairs(emit_stmt(statement, depth, ctx)) do group[#group + 1] = line end
    ctx.cse = saved_cse
    groups[#groups + 1] = group
    ctx.prev_stmt = saved_prev
    if ctx.opt >= 2 and statement.k == 'call' and
        (statement.name == 'stop_this_script' or statement.name == 'stop_all') then
      break
    end
  end
  return groups
end

-- A script too long for one file on its own: the hat goes in one file and its
-- body is cut at statement boundaries into part modules, each returning a
-- function.  A plain Lua call neither yields nor starts a new Scratch thread,
-- so the thread, the yield points and the statement order are preserved, and
-- every file stays under the cap.
local function split_script_files(script, cap, ctx, module_path, prefix, used_stems, group_name)
  local receiver = ctx.receiver
  local budget = cap - 12
  local parts, current, count = {}, {}, 0
  for _, lines in ipairs(emit_body_groups(script.body, 1, ctx)) do
    if count > 0 and count + #lines > budget then
      parts[#parts + 1] = current
      current, count = {}, 0
    end
    for _, line in ipairs(lines) do current[#current + 1] = line end
    count = count + #lines
  end
  if #current > 0 then parts[#parts + 1] = current end

  local files, names, part_names = {}, {}, {}
  for index, part in ipairs(parts) do
    local stem = unique_filename(group_name .. '_part_' .. index, used_stems)
    local lines = { '-- Generated by scratch2lua.', 'local runtime = require("scratch")', '', 'return function(' .. receiver .. ')' }
    local body = hoist_stage_lists(part, nil, receiver)
    for _, line in ipairs(body) do lines[#lines + 1] = line end
    lines[#lines + 1] = 'end'
    files[#files + 1] = { path = module_path .. '/' .. stem .. '.lua', lines = lines }
    part_names[#part_names + 1] = prefix .. '.' .. stem
  end

  ctx.builder_names = {}
  ctx.cse, ctx.cse_names, ctx.cse_count = nil, nil, nil
  local event_prefix = script.hat ~= 'when_green_flag' and hat_event_prefix(script, ctx) or nil
  local stem = unique_filename(group_name, used_stems)
  local lines = { '-- Generated by scratch2lua.', 'local runtime = require("scratch")' }
  for index, name in ipairs(part_names) do
    lines[#lines + 1] = 'local part_' .. index .. ' = require("' .. name .. '")'
  end
  lines[#lines + 1] = ''
  lines[#lines + 1] = 'return {'
  for _, line in ipairs(emit_util.node_comment_lines(script, 1)) do lines[#lines + 1] = line end
  if script.hat == 'when_green_flag' then
    lines[#lines + 1] = '  function(' .. receiver .. ')'
  else
    lines[#lines + 1] = '  ' .. (event_prefix or '{ run = ') .. 'function(' .. receiver .. ')'
  end
  for index = 1, #part_names do
    lines[#lines + 1] = '    part_' .. index .. '(' .. receiver .. ')'
  end
  if script.hat == 'when_green_flag' then
    lines[#lines + 1] = '  end,'
  else
    lines[#lines + 1] = '  end },'
  end
  lines[#lines + 1] = '}'
  files[#files + 1] = { path = module_path .. '/' .. stem .. '.lua', lines = lines }
  names[#names + 1] = prefix .. '.' .. stem
  return files, names, { 1 }
end

local MODULE_HEADER = { '-- Generated by scratch2lua.', 'local runtime = require("scratch")', '', 'return {' }

local function module_lines(body, prelude)
  local lines = {}
  lines[#lines + 1] = MODULE_HEADER[1]
  lines[#lines + 1] = MODULE_HEADER[2]
  lines[#lines + 1] = ''
  if prelude and #prelude > 0 then
    for _, line in ipairs(prelude) do lines[#lines + 1] = line end
    lines[#lines + 1] = ''
  end
  lines[#lines + 1] = 'return {'
  for _, line in ipairs(body) do lines[#lines + 1] = line end
  lines[#lines + 1] = '}'
  return lines
end

-- Pack one group's scripts into complete module files of at most `cap` lines.
-- A script is never cut across files unless it is itself over the cap.
local function pack_scripts(scripts, cap, ctx, module_path, prefix, used_stems, group_name)
  local files, names, counts, current, count, script_count = {}, {}, {}, {}, 0, 0
  local function flush()
    if #current > 0 then
      local stem = unique_filename(group_name, used_stems)
      files[#files + 1] = { path = module_path .. '/' .. stem .. '.lua', lines = module_lines(current) }
      names[#names + 1] = prefix .. '.' .. stem
      counts[#counts + 1] = script_count
      current, count, script_count = {}, 0, 0
    end
  end
  for _, script in ipairs(scripts) do
    local lines = emit_script(script, 1, ctx)
    if #lines > cap then
      flush()
      local part_files, part_names, part_counts =
        split_script_files(script, cap, ctx, module_path, prefix, used_stems, group_name)
      for _, file in ipairs(part_files) do files[#files + 1] = file end
      for index, name in ipairs(part_names) do
        names[#names + 1] = name
        counts[#counts + 1] = part_counts[index] or 1
      end
    elseif count > 0 and count + #lines > cap then
      flush()
      current = lines
      count = #lines
      script_count = 1
    else
      for _, line in ipairs(lines) do current[#current + 1] = line end
      count = count + #lines
      script_count = script_count + 1
    end
  end
  flush()
  return files, names, counts
end

-- Pack line groups (one procedure, one script) into files of at most `cap`
-- lines, never cutting a group.  A group that is itself over the cap gets a
-- file of its own.
local function pack_groups(groups, cap)
  local files, ranges, current, count, indices, prelude = {}, {}, {}, 0, {}, {}
  local function flush()
    if #current > 0 then
      files[#files + 1] = { lines = current, prelude = prelude }
      ranges[#ranges + 1] = indices
      current, count, indices, prelude = {}, 0, {}, {}
    end
  end
  for index, group in ipairs(groups) do
    local lines = group.lines or group
    local group_prelude = group.prelude
    local extra = group_prelude and #group_prelude or 0
    if count > 0 and count + #lines + extra > cap then flush() end
    if group_prelude then
      for _, line in ipairs(group_prelude) do prelude[#prelude + 1] = line end
    end
    for _, line in ipairs(lines) do current[#current + 1] = line end
    count = count + #lines + extra
    indices[#indices + 1] = index
  end
  flush()
  return files, ranges
end

local function emit_params(params, depth)
  local p = pad(depth)
  if #params == 0 then return { p .. 'params = {},' } end
  local entries = {}
  for _, item in ipairs(params) do
    entries[#entries + 1] = '{ name = ' .. lua_string(item.name) .. ', type = ' ..
      lua_string(item.type) .. ', default = ' .. lua_string(item.default) .. ' }'
  end
  local inline = p .. 'params = { ' .. table.concat(entries, ', ') .. ' },'
  if #inline <= 100 then return { inline } end
  local lines = { p .. 'params = {' }
  for _, entry in ipairs(entries) do lines[#lines + 1] = p .. '  ' .. entry .. ',' end
  lines[#lines + 1] = p .. '},'
  return lines
end

local function emit_procedure_groups(procedures, depth, numeric_locals, numeric_globals, prelude)
  local p = pad(depth)
  local procedures_by_key = {}
  for _, procedure in ipairs(procedures) do procedures_by_key[procedure.key] = procedure end
  local stop_flags = infer.stop_flags(procedures)
  local used_names = { self = true, stage = true, runtime = true }
  for name in pairs(HELPER_NAMES) do used_names[name] = true end
  for _, procedure in ipairs(procedures) do
    for _, item in ipairs(procedure.params) do used_names[item.lua_name] = true end
  end
  local ctx = { receiver = 'self', stage_script = false, opt = S2L_OPT or 3, vectorize = false,
                in_warp = false, in_procedure = true,
                numeric_locals = numeric_locals, numeric_globals = numeric_globals,
                procedures_by_key = procedures_by_key, used_names = used_names,
                escape = CLASS.escape_active }
  local groups = {}
  for _, procedure in ipairs(procedures) do
    local lines = {}
    if not prelude then
      for _, line in ipairs(emit_util.node_comment_lines(procedure, depth)) do lines[#lines + 1] = line end
    end
    lines[#lines + 1] = p .. procedure.key .. ' = {'
    lines[#lines + 1] = p .. '  proccode = ' .. lua_string(procedure.proccode) .. ','
    for _, line in ipairs(emit_params(procedure.params, depth + 1)) do lines[#lines + 1] = line end
    lines[#lines + 1] = p .. '  warp = ' .. (procedure.warp and 'true' or 'false') .. ','
    if not stop_flags[procedure.key] then
      lines[#lines + 1] = p .. '  stops = false,'
    end
    local signature = { 'self' }
    for _, item in ipairs(procedure.params) do signature[#signature + 1] = item.lua_name end
    local body_depth = prelude and 1 or depth + 2
    ctx.builder_names = {}
    ctx.param_names = {}
    for _, item in ipairs(procedure.params) do ctx.param_names[item.lua_name] = true end
    ctx.builders, ctx.builders_list = nil, nil
    ctx.prev_stmt = nil
    ctx.cse, ctx.cse_names, ctx.cse_count = nil, nil, nil
    local warp_body = procedure.warp or procedure.effective_warp
    local cache_plan, cache_order = emit_util.build_cache_plan(procedure, ctx)
    local body_lines
    local helper_lines = nil
    if cache_plan then
      ctx.cached_vars = cache_plan
      ctx.cache_order = cache_order
      ctx.cache_invalid = false
      ctx.warp_yield_used = false
      body_lines = emit_body(procedure.body, body_depth, ctx, warp_body)
      if ctx.cache_invalid then
        ctx.cached_vars = nil
        ctx.cache_order = nil
        ctx.cache_invalid = false
        ctx.warp_yield_used = false
        body_lines = emit_body(procedure.body, body_depth, ctx, warp_body)
      else
        if ctx.warp_yield_used then
          local helper_name = unique_identifier('_warp_yield', used_names)
          local args, returns
          helper_lines, args, returns = emit_util.build_warp_yield_helper(ctx, helper_name, 0)
          if #returns == 0 then
            helper_lines = nil
            for index, line in ipairs(body_lines) do
              if line:find('--[[s2l_warp_yield]]', 1, true) then
                body_lines[index] = line:gsub('%-%-%[%[s2l_warp_yield%]%]', ctx.receiver .. ':yield()')
              end
            end
          else
            local call_text = table.concat(returns, ', ') .. ' = ' .. helper_name ..
              '(' .. table.concat(args, ', ') .. ')'
            for index, line in ipairs(body_lines) do
              if line:find('--[[s2l_warp_yield]]', 1, true) then
                local indent = line:match('^(%s*)')
                body_lines[index] = indent .. call_text
              end
            end
          end
        end
        local declarations = emit_util.cache_declaration_lines(ctx, body_depth)
        local ending = emit_util.cache_flush_lines(ctx, body_depth)
        local combined = {}
        for _, line in ipairs(declarations) do combined[#combined + 1] = line end
        for _, line in ipairs(body_lines) do combined[#combined + 1] = line end
        for _, line in ipairs(ending) do combined[#combined + 1] = line end
        body_lines = combined
      end
      ctx.cached_vars = nil
      ctx.cache_order = nil
      ctx.cache_invalid = false
      ctx.warp_yield_used = false
    else
      body_lines = emit_body(procedure.body, body_depth, ctx, warp_body)
    end
    local hoist_lines = {}
    for _, param in ipairs(procedure.params) do
      if param.hoist_name then
        if param.hoist_overwrite then
          -- A custom block parameter is a writable local in Scratch, so the
          -- numeric form lives in a local shadow rather than being assigned
          -- back to the argument.
          hoist_lines[#hoist_lines + 1] = pad(body_depth) .. 'local ' .. param.lua_name ..
            ' = to_number(' .. param.lua_name .. ')'
        else
          hoist_lines[#hoist_lines + 1] = pad(body_depth) .. 'local ' .. param.hoist_name ..
            ' = to_number(' .. param.lua_name .. ')'
        end
      end
    end
    if #hoist_lines > 0 then
      local combined = {}
      for _, line in ipairs(hoist_lines) do combined[#combined + 1] = line end
      for _, line in ipairs(body_lines) do combined[#combined + 1] = line end
      body_lines = combined
    end
    local reserved = { self = true, stage = true }
    for name in pairs(HELPER_NAMES) do reserved[name] = true end
    for _, param in ipairs(procedure.params) do
      reserved[param.lua_name] = true
      if param.hoist_name then reserved[param.hoist_name] = true end
    end
    body_lines = hoist_stage_lists(body_lines, reserved, 'self')
    if prelude then
      prelude.names = prelude.names or {}
      for name in pairs(HELPER_NAMES) do prelude.names[name] = true end
      local name = unique_identifier(procedure.key, prelude.names)
      if #prelude > 0 then prelude[#prelude + 1] = '' end
      if helper_lines then
        for _, line in ipairs(helper_lines) do prelude[#prelude + 1] = line end
      end
      for _, line in ipairs(emit_util.node_comment_lines(procedure, 0)) do prelude[#prelude + 1] = line end
      prelude[#prelude + 1] = 'local function ' .. name .. '(' .. table.concat(signature, ', ') .. ')'
      for _, line in ipairs(body_lines) do prelude[#prelude + 1] = line end
      prelude[#prelude + 1] = 'end'
      lines[#lines + 1] = p .. '  body = ' .. name .. ','
    else
      lines[#lines + 1] = p .. '  body = function(' .. table.concat(signature, ', ') .. ')'
      for _, line in ipairs(body_lines) do lines[#lines + 1] = line end
      lines[#lines + 1] = p .. '  end,'
    end
    lines[#lines + 1] = p .. '},'
    groups[#groups + 1] = { lines = lines, prelude = (not prelude) and helper_lines or nil }
  end
  return groups
end

local function emit_procedures(procedures, depth, numeric_locals, numeric_globals, prelude)
  local p = pad(depth)
  if #procedures == 0 then return { p .. 'procedures = {},' } end
  local lines = { p .. 'procedures = {' }
  for _, group in ipairs(emit_procedure_groups(procedures, depth + 1, numeric_locals, numeric_globals, prelude)) do
    for _, line in ipairs(group.lines) do lines[#lines + 1] = line end
  end
  lines[#lines + 1] = p .. '},'
  return lines
end

-- Emit one target as `<module_path>.lua`, plus modules under `<module_path>/`
-- when a single file would exceed the cap.  Returns { { path, lines }, ... }.
-- Stage lists live in one table for the whole project, so a module can hold the
-- lookup once instead of hashing the list name at every use.
hoist_stage_lists = function(lines, reserved, receiver)
  receiver = receiver or 'self'
  local uses_stage = false
  local indent = (lines[1] or ''):match('^(%s*)') or ''
  -- Mask string literals and comments that are not list-name literals, so
  -- identifier rewrites cannot touch them. Returns the masked line and a table
  -- to restore the originals.
  local function mask_strings(line)
    local saved = {}
    local out = {}
    local i, n = 1, #line
    local function mask(text)
      saved[#saved + 1] = text
      return string.char(1) .. #saved .. string.char(2)
    end
    while i <= n do
      local list_prefix = nil
      if line:sub(i, i + 18) == 'scratch.stage.lists' then
        list_prefix = 'scratch.stage.lists'
      elseif line:sub(i, i + 9) == 'self.lists' then
        list_prefix = 'self.lists'
      elseif line:sub(i, i + 10) == 'stage.lists' and
          not line:sub(i - 1, i - 1):match('[%w_]') then
        list_prefix = 'stage.lists'
      end
      if list_prefix ~= nil then
        local j = i + #list_prefix
        if line:sub(j, j) == '[' and line:sub(j + 1, j + 1) == '"' then
          local k = j + 2
          while k <= n do
            local c = line:sub(k, k)
            if c == '\\' then
              k = k + 2
            elseif c == '"' then
              break
            else
              k = k + 1
            end
          end
          if k <= n and line:sub(k + 1, k + 1) == ']' then
            out[#out + 1] = line:sub(i, k + 1)
            i = k + 2
          else
            out[#out + 1] = line:sub(i, i)
            i = i + 1
          end
        else
          out[#out + 1] = line:sub(i, i)
          i = i + 1
        end
      elseif line:sub(i, i) == '"' or line:sub(i, i) == "'" then
        local quote = line:sub(i, i)
        local j = i + 1
        while j <= n do
          local c = line:sub(j, j)
          if c == '\\' then
            j = j + 2
          elseif c == quote then
            j = j + 1
            break
          else
            j = j + 1
          end
        end
        out[#out + 1] = mask(line:sub(i, j - 1))
        i = j
      elseif line:sub(i, i + 1) == '--' then
        out[#out + 1] = mask(line:sub(i))
        break
      else
        out[#out + 1] = line:sub(i, i)
        i = i + 1
      end
    end
    return table.concat(out), saved
  end
  local function unmask_strings(line, saved)
    if #saved == 0 then return line end
    return (line:gsub(string.char(1) .. '(%d+)' .. string.char(2), function(index)
      return saved[tonumber(index)]
    end))
  end
  local counts = {}
  local assigned = {}
  local function bump(key)
    counts[key] = (counts[key] or 0) + 1
  end
  local function scan_code(text)
    for name in text:gmatch('self%.lists%["(.-)"%]') do bump('self_list:' .. name) end
    for name in text:gmatch('self%.lists%.([A-Za-z_][A-Za-z0-9_]*)') do bump('self_list:' .. name) end
    for name in text:gmatch('scratch%.stage%.lists%["(.-)"%]') do bump('stage_list:' .. name) end
    for name in text:gmatch('scratch%.stage%.lists%.([A-Za-z_][A-Za-z0-9_]*)') do bump('stage_list:' .. name) end
    for name in text:gmatch('([^%w_%.])stage%.lists%["(.-)"%]') do bump('own_list:' .. name) end
    for name in text:gmatch('^stage%.lists%["(.-)"%]') do bump('own_list:' .. name) end
    for name in text:gmatch('([^%w_%.])stage%.lists%.([A-Za-z_][A-Za-z0-9_]*)') do bump('own_list:' .. name) end
    for name in text:gmatch('^stage%.lists%.([A-Za-z_][A-Za-z0-9_]*)') do bump('own_list:' .. name) end
    for name in text:gmatch('self%.lists%["(.-)"%]%s*=[^=]') do assigned['self_list:' .. name] = true end
    for name in text:gmatch('self%.lists%.([A-Za-z_][A-Za-z0-9_]*)%s*=[^=]') do assigned['self_list:' .. name] = true end
    for name in text:gmatch('scratch%.stage%.lists%["(.-)"%]%s*=[^=]') do assigned['stage_list:' .. name] = true end
    -- A table written through its proxy keeps the numeric shadow in step; a
    -- hoisted raw local would bypass that, so any table that is assigned in
    -- this scope stays unhoisted.
    if text:match('scratch%.stage%.vars%[.-%]%s*=[^=]') or
        text:match('scratch%.stage%.vars%.[A-Za-z_][A-Za-z0-9_]*%s*=[^=]') then
      assigned['stage_vars'] = true
    end
    if text:match('scratch%.stage%.n%[.-%]%s*=[^=]') or
        text:match('scratch%.stage%.n%.[A-Za-z_][A-Za-z0-9_]*%s*=[^=]') or
        text:find('scratch%.stage%.n%s*=', 1) then
      assigned['stage_n'] = true
    end
    if text:match('scratch%.stage%.s%[.-%]%s*=[^=]') or
        text:match('scratch%.stage%.s%.[A-Za-z_][A-Za-z0-9_]*%s*=[^=]') then
      assigned['stage_s'] = true
    end
    if text:match('self%.n%[.-%]%s*=[^=]') or
        text:match('self%.n%.[A-Za-z_][A-Za-z0-9_]*%s*=[^=]') then
      assigned['self_n'] = true
    end
    if text:match('self%.vars_raw%[.-%]%s*=[^=]') or
        text:match('self%.vars%[.-%]%s*=[^=]') then
      assigned['self_vars'] = true
    end
    for name in text:gmatch('([^%w_%.])stage%.lists%["(.-)"%]%s*=[^=]') do assigned['own_list:' .. name] = true end
    for _ in text:gmatch('self%.vars_raw') do bump('self_vars') end
    for _ in text:gmatch('self%.n[%[%.]') do bump('self_n') end
    for _ in text:gmatch('self%.s[%[%.]') do bump('self_s') end
    for _ in text:gmatch('scratch%.stage%.vars_raw') do bump('stage_vars') end
    for _ in text:gmatch('scratch%.stage%.vars[%[%.]') do bump('stage_vars') end
    for _ in text:gmatch('scratch%.stage%.n[%[%.]') do bump('stage_n') end
    for _ in text:gmatch('scratch%.stage%.s[%[%.]') do bump('stage_s') end
    for _ in text:gmatch('scratch%.stage[^%w_%.%[]') do bump('stage') end
    for _ in text:gmatch('([^%w_%.])stage%.vars_raw') do bump('own_vars') end
    for _ in text:gmatch('^stage%.vars_raw') do bump('own_vars') end
    for _ in text:gmatch('([^%w_%.])stage%.vars[%[%.]') do bump('own_vars') end
    for _ in text:gmatch('^stage%.vars[%[%.]') do bump('own_vars') end
    for _ in text:gmatch('([^%w_%.])stage%.n[%[%.]') do bump('own_n') end
    for _ in text:gmatch('^stage%.n[%[%.]') do bump('own_n') end
    for _ in text:gmatch('([^%w_%.])stage%.s[%[%.]') do bump('own_s') end
    for _ in text:gmatch('^stage%.s[%[%.]') do bump('own_s') end
    if text:match('([^%w_%.%:])stage[^%w_]') or text:match('^stage[^%w_]') or text:match('stage$') then
      uses_stage = true
    end
  end
  local taken = {}
  if reserved then
    for name in pairs(reserved) do taken[name] = true end
  end
  for _, line in ipairs(lines) do
    local masked = mask_strings(line)
    for name in masked:gmatch('[A-Za-z_][A-Za-z0-9_]*') do taken[name] = true end
    scan_code(masked)
  end
  local function fresh(base)
    if not taken[base] then taken[base] = true; return base end
    local suffix = 2
    while taken[base .. '_' .. suffix] do suffix = suffix + 1 end
    local name = base .. '_' .. suffix
    taken[name] = true
    return name
  end
  local order = {}
  for key, count in pairs(counts) do
    if not assigned[key] and not key:match('^own_') and not key:match('^stage_') then
      local threshold = 2
      if count >= threshold then order[#order + 1] = { key = key, count = count } end
    end
  end
  table.sort(order, function(a, b)
    if a.count ~= b.count then return a.count > b.count end
    return a.key < b.key
  end)
  local ids = {}
  local declarations = {}
  local list_index, stage_list_index, own_list_index = 0, 0, 0
  for _, entry in ipairs(order) do
    if #declarations >= 120 then break end
    local key = entry.key
    local id, expr
    if key:match('^self_list:') then
      local name = key:sub(11)
      list_index = list_index + 1
      id = fresh('_list' .. list_index)
      expr = 'self.lists["' .. name .. '"]'
    elseif key:match('^stage_list:') then
      local name = key:sub(12)
      stage_list_index = stage_list_index + 1
      id = fresh('_stage_list' .. stage_list_index)
      expr = 'scratch.stage.lists["' .. name .. '"]'
    elseif key:match('^own_list:') then
      local name = key:sub(10)
      own_list_index = own_list_index + 1
      id = fresh('_slist' .. own_list_index)
      expr = 'stage.lists["' .. name .. '"]'
    elseif key == 'self_vars' then id, expr = fresh('_vars'), 'self.vars_raw'
    elseif key == 'self_n' then id, expr = fresh('_n'), 'self.n'
    elseif key == 'self_s' then id, expr = fresh('_s'), 'self.s'
    elseif key == 'stage_vars' then id, expr = fresh('_stage_vars'), 'scratch.stage.vars_raw'
    elseif key == 'stage_n' then id, expr = fresh('_stage_n'), 'scratch.stage.n'
    elseif key == 'stage_s' then id, expr = fresh('_stage_s'), 'scratch.stage.s'
    elseif key == 'stage' then id, expr = fresh('_stage'), 'scratch.stage'
    elseif key == 'own_vars' then id, expr = fresh('_svars'), 'stage.vars_raw'
    elseif key == 'own_n' then id, expr = fresh('_sn'), 'stage.n'
    elseif key == 'own_s' then id, expr = fresh('_ss'), 'stage.s'
    end
    if id ~= nil then
      ids[key] = id
      declarations[#declarations + 1] = indent .. 'local ' .. id .. ' = ' .. expr
    end
  end
  if #declarations == 0 then
    if receiver == 'self' and uses_stage then
      local with_alias = { indent .. 'local stage = self.stage' }
      for _, line in ipairs(lines) do with_alias[#with_alias + 1] = line end
      return with_alias
    end
    return lines
  end
  local function rewrite(text)
    text = text:gsub('scratch%.stage%.lists%["(.-)"%]', function(name)
      local id = ids['stage_list:' .. name]
      if id then return id end
      return 'scratch.stage.lists["' .. name .. '"]'
    end)
    text = text:gsub('scratch%.stage%.lists%.([A-Za-z_][A-Za-z0-9_]*)', function(name)
      local id = ids['stage_list:' .. name]
      if id then return id end
      return 'scratch.stage.lists.' .. name
    end)
    text = text:gsub('scratch%.stage%.vars_raw', function()
      return ids['stage_vars'] or 'scratch.stage.vars_raw'
    end)
    text = text:gsub('scratch%.stage%.vars([%[%.])', function(nextc)
      local id = ids['stage_vars']
      if id then return id .. nextc end
      return 'scratch.stage.vars' .. nextc
    end)
    text = text:gsub('scratch%.stage%.n([%[%.])', function(nextc)
      local id = ids['stage_n']
      if id then return id .. nextc end
      return 'scratch.stage.n' .. nextc
    end)
    text = text:gsub('scratch%.stage%.s([%[%.])', function(nextc)
      local id = ids['stage_s']
      if id then return id .. nextc end
      return 'scratch.stage.s' .. nextc
    end)
    text = text:gsub('scratch%.stage([^%w_%.%[])', function(nextc)
      local id = ids['stage']
      if id then return id .. nextc end
      return 'scratch.stage' .. nextc
    end)
    text = text:gsub('scratch%.stage$', function()
      return ids['stage'] or 'scratch.stage'
    end)
    text = text:gsub('self%.lists%["(.-)"%]', function(name)
      local id = ids['self_list:' .. name]
      if id then return id end
      return 'self.lists["' .. name .. '"]'
    end)
    text = text:gsub('self%.lists%.([A-Za-z_][A-Za-z0-9_]*)', function(name)
      local id = ids['self_list:' .. name]
      if id then return id end
      return 'self.lists.' .. name
    end)
    text = text:gsub('self%.vars_raw', function()
      return ids['self_vars'] or 'self.vars_raw'
    end)
    text = text:gsub('self%.n([%[%.])', function(nextc)
      local id = ids['self_n']
      if id then return id .. nextc end
      return 'self.n' .. nextc
    end)
    text = text:gsub('self%.s([%[%.])', function(nextc)
      local id = ids['self_s']
      if id then return id .. nextc end
      return 'self.s' .. nextc
    end)
    text = text:gsub('([^%w_%.])stage%.lists%["(.-)"%]', function(prefix, name)
      local id = ids['own_list:' .. name]
      if id then return prefix .. id end
      return prefix .. 'stage.lists["' .. name .. '"]'
    end)
    text = text:gsub('^stage%.lists%["(.-)"%]', function(name)
      local id = ids['own_list:' .. name]
      if id then return id end
      return 'stage.lists["' .. name .. '"]'
    end)
    text = text:gsub('([^%w_%.])stage%.lists%.([A-Za-z_][A-Za-z0-9_]*)', function(prefix, name)
      local id = ids['own_list:' .. name]
      if id then return prefix .. id end
      return prefix .. 'stage.lists.' .. name
    end)
    text = text:gsub('^stage%.lists%.([A-Za-z_][A-Za-z0-9_]*)', function(name)
      local id = ids['own_list:' .. name]
      if id then return id end
      return 'stage.lists.' .. name
    end)
    text = text:gsub('([^%w_%.])stage%.vars_raw', function(prefix)
      local id = ids['own_vars']
      if id then return prefix .. id end
      return prefix .. 'stage.vars_raw'
    end)
    text = text:gsub('^stage%.vars_raw', function()
      return ids['own_vars'] or 'stage.vars_raw'
    end)
    text = text:gsub('([^%w_%.])stage%.vars([%[%.])', function(prefix, nextc)
      local id = ids['own_vars']
      if id then return prefix .. id .. nextc end
      return prefix .. 'stage.vars' .. nextc
    end)
    text = text:gsub('^stage%.vars([%[%.])', function(nextc)
      local id = ids['own_vars']
      if id then return id .. nextc end
      return 'stage.vars' .. nextc
    end)
    text = text:gsub('([^%w_%.])stage%.n([%[%.])', function(prefix, nextc)
      local id = ids['own_n']
      if id then return prefix .. id .. nextc end
      return prefix .. 'stage.n' .. nextc
    end)
    text = text:gsub('^stage%.n([%[%.])', function(nextc)
      local id = ids['own_n']
      if id then return id .. nextc end
      return 'stage.n' .. nextc
    end)
    text = text:gsub('([^%w_%.])stage%.s([%[%.])', function(prefix, nextc)
      local id = ids['own_s']
      if id then return prefix .. id .. nextc end
      return prefix .. 'stage.s' .. nextc
    end)
    text = text:gsub('^stage%.s([%[%.])', function(nextc)
      local id = ids['own_s']
      if id then return id .. nextc end
      return 'stage.s' .. nextc
    end)
    return text
  end
  local out = {}
  if receiver == 'self' and uses_stage then
    out[#out + 1] = indent .. 'local stage = self.stage'
  end
  for _, declaration in ipairs(declarations) do out[#out + 1] = declaration end
  for _, line in ipairs(lines) do
    local masked, saved = mask_strings(line)
    out[#out + 1] = unmask_strings(rewrite(masked), saved)
  end
  return out
end

M.emit_scripts = emit_util.emit_scripts
M.group_scripts = group_scripts
M.module_lines = module_lines
M.pack_scripts = pack_scripts
M.pack_groups = pack_groups
M.emit_procedure_groups = emit_procedure_groups
M.emit_procedures = emit_procedures

return M
