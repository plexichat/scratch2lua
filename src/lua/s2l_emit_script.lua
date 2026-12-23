-- Script/procedure emission, hat grouping, file splitting/packing, parameter
-- emission, and stage-list hoisting.

local S = require("s2l_state")
local emit_util = S.emit_util
local util = require("s2l_util")
local lua_string = util.lua_string
local pad = util.pad
local sanitize_identifier = util.sanitize_identifier
local unique_filename = util.unique_filename
local unique_identifier = util.unique_identifier
local emit_stmt_mod = require("s2l_emit_stmt")
local emit_stmt = emit_stmt_mod.emit_stmt
local emit_body = emit_stmt_mod.emit_body
local cse_prepare = emit_stmt_mod.cse_prepare
local emit_expr = require("s2l_emit_expr").emit_expr
require("s2l_emit_cache")
local infer = require("s2l_infer").infer

local M = {}

local hoist_stage_lists

-- One script as a self-contained expression, `scratch.hat(args, function(self)
-- ... end)`, emitted at `depth`.  A module file holds these at depth 1.
local function emit_script(script, depth, ctx)
  local p = pad(depth)
  ctx.builder_names = {}
  ctx.cse, ctx.cse_names, ctx.cse_count = nil, nil, nil
  local args = {}
  for _, arg in ipairs(script.args) do args[#args + 1] = emit_expr(arg, ctx) end
  local prefix = ''
  for _, arg in ipairs(args) do prefix = prefix .. arg .. ', ' end
  if ctx.prelude then
    ctx.prelude_count = (ctx.prelude_count or 0) + 1
    local name = '_script' .. ctx.prelude_count
    if #ctx.prelude > 0 then ctx.prelude[#ctx.prelude + 1] = '' end
    ctx.prelude[#ctx.prelude + 1] = 'local function ' .. name .. '(' .. ctx.receiver .. ')'
    for _, line in ipairs(hoist_stage_lists(emit_body(script.body, 1, ctx))) do ctx.prelude[#ctx.prelude + 1] = line end
    ctx.prelude[#ctx.prelude + 1] = 'end'
    local lines = emit_util.node_comment_lines(script, depth)
    lines[#lines + 1] = p .. 'scratch.' .. script.hat .. '(' .. prefix .. name .. '),'
    return lines
  end
  local lines = emit_util.node_comment_lines(script, depth)
  lines[#lines + 1] = p .. 'scratch.' .. script.hat .. '(' .. prefix ..
    'function(' .. ctx.receiver .. ')'
  for _, line in ipairs(hoist_stage_lists(emit_body(script.body, depth + 1, ctx))) do lines[#lines + 1] = line end
  lines[#lines + 1] = p .. 'end),'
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
    local lines = { '-- Generated by scratch2lua.', 'local scratch = require("scratch")', '', 'return function(' .. receiver .. ')' }
    for _, line in ipairs(part) do lines[#lines + 1] = line end
    lines[#lines + 1] = 'end'
    files[#files + 1] = { path = module_path .. '/' .. stem .. '.lua', lines = lines }
    part_names[#part_names + 1] = prefix .. '.' .. stem
  end

  local stem = unique_filename(group_name, used_stems)
  local lines = { '-- Generated by scratch2lua.', 'local scratch = require("scratch")' }
  for index, name in ipairs(part_names) do
    lines[#lines + 1] = 'local part_' .. index .. ' = require("' .. name .. '")'
  end
  lines[#lines + 1] = ''
  local args = {}
  for _, arg in ipairs(script.args) do args[#args + 1] = emit_expr(arg, ctx) end
  local arg_prefix = ''
  for _, arg in ipairs(args) do arg_prefix = arg_prefix .. arg .. ', ' end
  lines[#lines + 1] = 'return {'
  for _, line in ipairs(emit_util.node_comment_lines(script, 1)) do lines[#lines + 1] = line end
  lines[#lines + 1] = '  scratch.' .. script.hat .. '(' .. arg_prefix .. 'function(' .. receiver .. ')'
  for index = 1, #part_names do
    lines[#lines + 1] = '    part_' .. index .. '(' .. receiver .. ')'
  end
  lines[#lines + 1] = '  end),'
  lines[#lines + 1] = '}'
  files[#files + 1] = { path = module_path .. '/' .. stem .. '.lua', lines = lines }
  names[#names + 1] = prefix .. '.' .. stem
  return files, names
end

local MODULE_HEADER = { '-- Generated by scratch2lua.', 'local scratch = require("scratch")', '', 'return {' }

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
  local files, names, current, count = {}, {}, {}, 0
  local function flush()
    if #current > 0 then
      local stem = unique_filename(group_name, used_stems)
      files[#files + 1] = { path = module_path .. '/' .. stem .. '.lua', lines = module_lines(current) }
      names[#names + 1] = prefix .. '.' .. stem
      current, count = {}, 0
    end
  end
  for _, script in ipairs(scripts) do
    local lines = emit_script(script, 1, ctx)
    if #lines > cap then
      flush()
      local part_files, part_names =
        split_script_files(script, cap, ctx, module_path, prefix, used_stems, group_name)
      for _, file in ipairs(part_files) do files[#files + 1] = file end
      for _, name in ipairs(part_names) do names[#names + 1] = name end
    elseif count > 0 and count + #lines > cap then
      flush()
      current = lines
      count = #lines
    else
      for _, line in ipairs(lines) do current[#current + 1] = line end
      count = count + #lines
    end
  end
  flush()
  return files, names
end

-- Pack line groups (one procedure, one script) into files of at most `cap`
-- lines, never cutting a group.  A group that is itself over the cap gets a
-- file of its own.
local function pack_groups(groups, cap)
  local files, current, count, prelude = {}, {}, 0, {}
  local function flush()
    if #current > 0 then
      files[#files + 1] = { lines = current, prelude = prelude }
      current, count, prelude = {}, 0, {}
    end
  end
  for _, group in ipairs(groups) do
    local lines = group.lines or group
    local group_prelude = group.prelude
    local extra = group_prelude and #group_prelude or 0
    if count > 0 and count + #lines + extra > cap then
      flush()
    end
    if group_prelude then
      for _, line in ipairs(group_prelude) do prelude[#prelude + 1] = line end
    end
    for _, line in ipairs(lines) do current[#current + 1] = line end
    count = count + #lines + extra
  end
  flush()
  return files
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
  local used_names = { self = true, scratch = true }
  for _, procedure in ipairs(procedures) do
    for _, item in ipairs(procedure.params) do used_names[item.lua_name] = true end
  end
  local ctx = { receiver = 'self', stage_script = false, opt = S2L_OPT or 3, vectorize = false,
                in_warp = false, in_procedure = true,
                numeric_locals = numeric_locals, numeric_globals = numeric_globals,
                procedures_by_key = procedures_by_key, used_names = used_names }
  local groups = {}
  local count = 0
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
                body_lines[index] = line:gsub('%-%-%[%[s2l_warp_yield%]%]', 'scratch.yield()')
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
          hoist_lines[#hoist_lines + 1] = pad(body_depth) .. param.lua_name ..
            ' = scratch.num(' .. param.lua_name .. ')'
        else
          hoist_lines[#hoist_lines + 1] = pad(body_depth) .. 'local ' .. param.hoist_name ..
            ' = scratch.num(' .. param.lua_name .. ')'
        end
      end
    end
    if #hoist_lines > 0 then
      local combined = {}
      for _, line in ipairs(hoist_lines) do combined[#combined + 1] = line end
      for _, line in ipairs(body_lines) do combined[#combined + 1] = line end
      body_lines = combined
    end
    body_lines = hoist_stage_lists(body_lines)
    if prelude then
      count = count + 1
      local name = '_proc' .. count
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
hoist_stage_lists = function(lines)
  local names, order = {}, {}
  local indent = (lines[1] or ''):match('^(%s*)') or ''
  local function hoist(name)
    local id = names[name]
    if not id then
      id = '_stage_list' .. (#order + 1)
      names[name] = id
      order[#order + 1] = indent .. 'local ' .. id .. ' = scratch.stage.lists["' .. name .. '"]'
    end
    return id
  end
  for index, line in ipairs(lines) do
    line = line:gsub('scratch%.stage%.lists%["(.-)"%]', hoist)
    line = line:gsub('scratch%.stage%.lists%.([A-Za-z_][A-Za-z0-9_]*)', hoist)
    lines[index] = line
  end
  if #order == 0 then return lines end
  local out = {}
  for _, declaration in ipairs(order) do out[#out + 1] = declaration end
  for _, line in ipairs(lines) do out[#out + 1] = line end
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
