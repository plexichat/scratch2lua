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
local helper_locals = require("s2l_helper_locals")
local hoist_scan = require("s2l_hoist_scan")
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

local stop_flags_cache = setmetatable({}, { __mode = 'k' })

local function procedure_stop_flags(procedures)
  local flags = stop_flags_cache[procedures]
  if flags == nil then
    flags = infer.stop_flags(procedures)
    stop_flags_cache[procedures] = flags
  end
  return flags
end

local hoist_stage_lists
local hoist_stage_lists_base
local cap_hoist = require("s2l_emit_cap")
local hat = require("s2l_emit_hat")
local script_function_name = hat.script_function_name
local hat_event_prefix = hat.hat_event_prefix
local group_scripts = hat.group_scripts

-- One script as an event entry: a green-flag function directly in the table,
-- or `{ when = ..., run = function(self) ... end }`, emitted at `depth`.
local function emit_script(script, depth, ctx)
  local p = pad(depth)
  ctx.used_names = ctx.used_names or {}
  ctx.used_names.i = true
  ctx.builder_names = {}
  ctx.cse, ctx.cse_names, ctx.cse_count = nil, nil, nil
  ctx.promoted, ctx.promoted_entries = nil, nil
  ctx.root_body = script.body
  ctx.range = script._range_entry
  local event_prefix = script.hat ~= 'when_green_flag' and hat_event_prefix(script, ctx) or nil
  if ctx.prelude then
    local base = script_function_name(script)
    ctx.prelude.names = ctx.prelude.names or {}
    for name in pairs(HELPER_NAMES) do ctx.prelude.names[name] = true end
    local name = unique_identifier(base, ctx.prelude.names)
    if #ctx.prelude > 0 then ctx.prelude[#ctx.prelude + 1] = '' end
    ctx.prelude[#ctx.prelude + 1] = 'local function ' .. name .. '(' .. ctx.receiver .. ')'
    local body = hoist_stage_lists(emit_body(script.body, 1, ctx), nil, ctx.receiver)
    body = helper_locals.insert(body, pad(1), { [ctx.receiver] = true })
    for _, line in ipairs(body) do ctx.prelude[#ctx.prelude + 1] = line end
    ctx.prelude[#ctx.prelude + 1] = 'end'
    local lines = script.comments and emit_util.node_comment_lines(script, depth) or {}
    if script.hat == 'when_green_flag' then
      lines[#lines + 1] = p .. name .. ','
    else
      lines[#lines + 1] = p .. (event_prefix or '{ run = ') .. name .. (event_prefix and ' },' or ' },')
    end
    return lines
  end
  local lines = script.comments and emit_util.node_comment_lines(script, depth) or {}
  local body = hoist_stage_lists(emit_body(script.body, depth + 1, ctx), nil, ctx.receiver)
  body = helper_locals.insert(body, pad(depth + 1), { [ctx.receiver] = true })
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

-- Body statements as one line group each, so a script can be cut between
-- statements without splitting a loop or an if.
local function emit_body_groups(body, depth, ctx)
  local groups = {}
  for index, statement in ipairs(body or {}) do
    local saved_prev = ctx.prev_stmt
    ctx.prev_stmt = index > 1 and body[index - 1] or nil
    local group = statement.comments and emit_util.node_comment_lines(statement, depth) or {}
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
  ctx.promoted, ctx.promoted_entries = nil, nil
  ctx.root_body = script.body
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
    body = helper_locals.insert(body, pad(1), { [receiver] = true })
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

local function emit_procedure_groups(procedures, depth, numeric_locals, numeric_globals, prelude, body_cache)
  local p = pad(depth)
  local procedures_by_key = {}
  for _, procedure in ipairs(procedures) do procedures_by_key[procedure.key] = procedure end
  local stop_flags = procedure_stop_flags(procedures)
  local used_names = { self = true, stage = true, runtime = true, i = true,
                       scratch = true, opcode = true, blocks = true }
  for name in pairs(HELPER_NAMES) do used_names[name] = true end
  for _, procedure in ipairs(procedures) do
    for _, item in ipairs(procedure.params) do
      used_names[item.lua_name] = true
      if item.hoist_name then used_names[item.hoist_name] = true end
    end
  end
  local ctx = { receiver = 'self', stage_script = false, opt = S2L_OPT or 3, vectorize = false,
                in_warp = false, in_procedure = true,
                numeric_locals = numeric_locals, numeric_globals = numeric_globals,
                procedures_by_key = procedures_by_key, used_names = used_names,
                escape = CLASS.escape_active }
  local groups = {}
  for proc_index, procedure in ipairs(procedures) do
    local lines = {}
    if not prelude and procedure.comments then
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
    local cached = body_cache and not prelude and body_cache[proc_index]
    local body_lines
    local helper_lines = nil
    local snapshot = nil
    if cached and cached.body_depth and body_depth >= cached.body_depth then
      local shift = (body_depth - cached.body_depth) * 2
      if shift > 0 then
        local indent = string.rep(' ', shift)
        local shifted = {}
        for index, line in ipairs(cached.body_lines) do
          shifted[index] = line ~= '' and (indent .. line) or line
        end
        body_lines = shifted
      else
        body_lines = cached.body_lines
      end
      helper_lines = cached.helper_lines
      for _, name in ipairs(cached.used) do used_names[name] = true end
      if cached.name_counter ~= nil then ctx.name_counter = cached.name_counter end
      ctx.cached_vars, ctx.cached_globals, ctx.cached_lists = nil, nil, nil
      ctx.cache_order = nil
      ctx.cache_invalid, ctx.warp_yield_used = false, false
      ctx.promoted, ctx.promoted_entries = nil, nil
      ctx.root_body = procedure.body
    else
      if body_cache and prelude then
        snapshot = {}
        for name in pairs(used_names) do snapshot[name] = true end
      end
      ctx.builder_names = {}
      ctx.param_names = {}
      for _, item in ipairs(procedure.params) do ctx.param_names[item.lua_name] = true end
      ctx.builders, ctx.builders_list = nil, nil
      ctx.prev_stmt = nil
      ctx.cse, ctx.cse_names, ctx.cse_count = nil, nil, nil
      ctx.promoted, ctx.promoted_entries = nil, nil
      ctx.root_body = procedure.body
      ctx.range = procedure._range_entry
      local warp_body = procedure.warp or procedure.effective_warp
      local cache_plan, cache_order, cache_globals, cache_lists =
        emit_util.build_cache_plan(procedure, ctx)
      if cache_plan then
        for _, entry in ipairs(cache_order) do
          if entry.kind == 'list' then
            ctx.used_names[entry.local_name] = true
          else
            ctx.used_names[entry.raw_local] = true
            ctx.used_names[entry.num_local] = true
          end
        end
        ctx.cached_vars = cache_plan
        ctx.cached_globals = cache_globals
        ctx.cached_lists = cache_lists
        ctx.cache_order = cache_order
        ctx.cache_invalid = false
        ctx.warp_yield_used = false
        body_lines = emit_body(procedure.body, body_depth, ctx, warp_body)
        if ctx.cache_invalid then
          ctx.cached_vars = nil
          ctx.cached_globals = nil
          ctx.cached_lists = nil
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
          local ending = emit_util.cache_flush_lines(ctx, body_depth, true)
          local combined = {}
          for _, line in ipairs(declarations) do combined[#combined + 1] = line end
          for _, line in ipairs(body_lines) do combined[#combined + 1] = line end
          for _, line in ipairs(ending) do combined[#combined + 1] = line end
          body_lines = combined
        end
        ctx.cached_vars = nil
        ctx.cached_globals = nil
        ctx.cached_lists = nil
        ctx.cache_order = nil
        ctx.cache_invalid = false
        ctx.warp_yield_used = false
      else
        body_lines = emit_body(procedure.body, body_depth, ctx, warp_body)
      end
    end
    if not cached then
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
      if #body_lines == 0 then
        body_lines = { pad(body_depth) .. '-- empty' }
      end
      local reserved = { self = true, stage = true, scratch = true,
                         opcode = true, blocks = true }
      for name in pairs(HELPER_NAMES) do reserved[name] = true end
      for _, param in ipairs(procedure.params) do
        reserved[param.lua_name] = true
        if param.hoist_name then reserved[param.hoist_name] = true end
      end
      body_lines = hoist_stage_lists(body_lines, reserved, 'self')
      local param_set = {}
      for _, param in ipairs(procedure.params) do param_set[param.lua_name] = true end
      body_lines = helper_locals.insert(body_lines, pad(body_depth), param_set)
      if snapshot then
        local used = {}
        for name in pairs(used_names) do
          if not snapshot[name] then used[#used + 1] = name end
        end
        body_cache[proc_index] = {
          body_lines = body_lines,
          helper_lines = helper_lines,
          body_depth = body_depth,
          used = used,
          name_counter = ctx.name_counter,
        }
      end
    end
    if prelude then
      prelude.names = prelude.names or {}
      for name in pairs(HELPER_NAMES) do prelude.names[name] = true end
      local name = unique_identifier(procedure.key, prelude.names)
      if #prelude > 0 then prelude[#prelude + 1] = '' end
      if helper_lines then
        for _, line in ipairs(helper_lines) do prelude[#prelude + 1] = line end
      end
      if procedure.comments then
        for _, line in ipairs(emit_util.node_comment_lines(procedure, 0)) do prelude[#prelude + 1] = line end
      end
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

local function emit_procedures(procedures, depth, numeric_locals, numeric_globals, prelude, body_cache)
  local p = pad(depth)
  if #procedures == 0 then return { p .. 'procedures = {},' } end
  local lines = { p .. 'procedures = {' }
  for _, group in ipairs(emit_procedure_groups(procedures, depth + 1, numeric_locals, numeric_globals, prelude, body_cache)) do
    for _, line in ipairs(group.lines) do lines[#lines + 1] = line end
  end
  lines[#lines + 1] = p .. '},'
  return lines
end

local function scan_taken_identifiers(line, from, limit, taken)
  local segment = (from == 1 and limit == #line) and line or string.sub(line, from, limit)
  for pos, name in segment:gmatch('()([A-Za-z_][A-Za-z0-9_]*)') do
    if pos == 1 then
      taken[name] = true
    else
      local prev = string.byte(segment, pos - 1)
      if prev ~= 46 and prev ~= 58 then taken[name] = true end
    end
  end
end

local function collect_taken_names(lines, masked_lines, taken)
  for index = 1, #lines do
    local line = masked_lines[index]
    local n = #line
    if string.find(line, '.lists["', 1, true) then
      local spans = {}
      local fallback = false
      local pos = 1
      while true do
        local s = string.find(line, '.lists["', pos, true)
        if not s then break end
        local e = string.find(line, '"]', s + 8, true)
        if not e then break end
        local after = e + 2
        if after <= n then
          local c = string.byte(line, after)
          if (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or
              (c >= 97 and c <= 122) or c == 95 then
            fallback = true
            break
          end
        end
        spans[#spans + 1] = { s, e + 1 }
        pos = e + 2
      end
      if fallback then
        local idents = line:gsub('%.lists%["[^"]*"%]', '')
        idents:gsub('([%.:]?)([A-Za-z_][A-Za-z0-9_]*)', function(prefix, name)
          if prefix == '' then taken[name] = true end
        end)
      else
        local p = 1
        for _, span in ipairs(spans) do
          scan_taken_identifiers(line, p, span[1] - 1, taken)
          p = span[2] + 1
        end
        scan_taken_identifiers(line, p, n, taken)
      end
    else
      scan_taken_identifiers(line, 1, n, taken)
    end
  end
end

-- Emit one target as `<module_path>.lua`, plus modules under `<module_path>/`
-- when a single file would exceed the cap.  Returns { { path, lines }, ... }.
-- Stage lists live in one table for the whole project, so a module can hold the
-- lookup once instead of hashing the list name at every use.
hoist_stage_lists_base = function(lines, reserved, receiver)
  receiver = receiver or 'self'
  local uses_stage = false
  local indent = (lines[1] or ''):match('^(%s*)') or ''
  -- Mask string literals and comments that are not list-name literals, so
  -- identifier rewrites cannot touch them. Returns the masked line and a table
  -- to restore the originals.
  local CH1, CH2 = string.char(1), string.char(2)
  local function mask_strings(line)
    if not string.find(line, '"', 1, true) and not string.find(line, "'", 1, true) and
        not string.find(line, '--', 1, true) then
      return line, nil
    end
    local n = #line
    local out, saved
    local has_lists = string.find(line, 'lists', 1, true) ~= nil
    local i = 1
    local last = 1
    local p_scratch, p_self, p_stage, p_quote, p_comment
    local no_scratch, no_self, no_stage, no_quote, no_comment = false, false, false, false, false
    while i <= n do
      if has_lists then
        if not no_scratch and (not p_scratch or p_scratch < i) then
          p_scratch = string.find(line, 'scratch.stage.lists', i, true)
          if not p_scratch then no_scratch = true end
        end
        if not no_self and (not p_self or p_self < i) then
          p_self = string.find(line, 'self.lists', i, true)
          if not p_self then no_self = true end
        end
        if not no_stage and (not p_stage or p_stage < i) then
          p_stage = string.find(line, 'stage.lists', i, true)
          while p_stage and p_stage > 1 do
            local prev = string.byte(line, p_stage - 1)
            if (prev >= 48 and prev <= 57) or (prev >= 65 and prev <= 90) or
                (prev >= 97 and prev <= 122) or prev == 95 then
              p_stage = string.find(line, 'stage.lists', p_stage + 1, true)
            else
              break
            end
          end
          if not p_stage then no_stage = true end
        end
      end
      if not no_quote and (not p_quote or p_quote < i) then
        local q1 = string.find(line, '"', i, true)
        local q2 = string.find(line, "'", i, true)
        if q2 and (not q1 or q2 < q1) then q1 = q2 end
        p_quote = q1
        if not p_quote then no_quote = true end
      end
      if not no_comment and (not p_comment or p_comment < i) then
        p_comment = string.find(line, '--', i, true)
        if not p_comment then no_comment = true end
      end
      local p = p_scratch
      if p_self and (not p or p_self < p) then p = p_self end
      if p_stage and (not p or p_stage < p) then p = p_stage end
      if p_quote and (not p or p_quote < p) then p = p_quote end
      if p_comment and (not p or p_comment < p) then p = p_comment end
      if not p then break end
      if p == p_scratch or p == p_self or p == p_stage then
        local prefix = p == p_scratch and 'scratch.stage.lists'
          or (p == p_self and 'self.lists' or 'stage.lists')
        local j = p + #prefix
        if string.byte(line, j) == 91 and string.byte(line, j + 1) == 34 then
          local k = j + 2
          while k <= n do
            local q = string.find(line, '"', k, true)
            local e = string.find(line, '\\', k, true)
            if e and (not q or e < q) then
              k = e + 2
            elseif q then
              k = q
              break
            else
              k = n + 1
            end
          end
          if k <= n and string.byte(line, k + 1) == 93 then
            out = out or {}
            if p > last then out[#out + 1] = string.sub(line, last, p - 1) end
            out[#out + 1] = string.sub(line, p, k + 1)
            last = k + 2
            i = k + 2
          else
            i = p + 1
          end
        else
          i = p + 1
        end
      elseif p == p_quote then
        local quote = string.byte(line, p) == 34 and '"' or "'"
        local j = p + 1
        while j <= n do
          local q = string.find(line, quote, j, true)
          local e = string.find(line, '\\', j, true)
          if e and (not q or e < q) then
            j = e + 2
          elseif q then
            j = q + 1
            break
          else
            j = n + 1
          end
        end
        out = out or {}
        if p > last then out[#out + 1] = string.sub(line, last, p - 1) end
        saved = saved or {}
        saved[#saved + 1] = string.sub(line, p, j - 1)
        out[#out + 1] = CH1 .. #saved .. CH2
        last = j
        i = j
      else
        out = out or {}
        if p > last then out[#out + 1] = string.sub(line, last, p - 1) end
        saved = saved or {}
        saved[#saved + 1] = string.sub(line, p)
        out[#out + 1] = CH1 .. #saved .. CH2
        last = n + 1
        break
      end
    end
    if not out then return line, nil end
    if last <= n then out[#out + 1] = string.sub(line, last) end
    return table.concat(out), saved
  end
  local function unmask_strings(line, saved)
    if not saved or #saved == 0 then return line end
    local n = #line
    local out = {}
    local i, last = 1, 1
    while i <= n do
      local p = string.find(line, CH1, i, true)
      if not p then break end
      local q = string.find(line, CH2, p + 1, true)
      if not q then break end
      local idx = 0
      local ok = q > p + 1
      if ok then
        for k = p + 1, q - 1 do
          local b = string.byte(line, k)
          if b < 48 or b > 57 then ok = false; break end
          idx = idx * 10 + (b - 48)
        end
      end
      if ok then
        local replacement = saved[idx]
        if replacement ~= nil then
          if p > last then out[#out + 1] = string.sub(line, last, p - 1) end
          out[#out + 1] = replacement
          last = q + 1
        end
        i = q + 1
      else
        i = p + 1
      end
    end
    if last == 1 and #out == 0 then return line end
    if last <= n then out[#out + 1] = string.sub(line, last) end
    return table.concat(out)
  end
  local counts = {}
  local assigned = {}
  local masked_lines, saved_lines = {}, {}
  for index = 1, #lines do
    local line = lines[index]
    if string.find(line, 'self', 1, true) or string.find(line, 'stage', 1, true) then
      local masked, saved = mask_strings(line)
      masked_lines[index] = masked
      saved_lines[index] = saved
      uses_stage = hoist_scan.scan_code(masked, counts, assigned, uses_stage)
    else
      masked_lines[index] = line
    end
  end
  local order = {}
  for key, count in pairs(counts) do
    local assignable = key == 'self_n' or key == 'self_s' or
      key == 'own_n' or key == 'own_s' or key == 'stage_n' or key == 'stage_s' or
      (key == 'self_vars' and not assigned['self_vars_raw']) or
      (key == 'own_vars' and not assigned['own_vars_raw']) or
      (key == 'stage_vars' and not assigned['stage_vars_raw'])
    if assignable or not assigned[key] then
      local threshold = 2
      if count >= threshold then order[#order + 1] = { key = key, count = count } end
    end
  end
  if #order == 0 then
    if receiver == 'self' and uses_stage then
      local with_alias = { indent .. 'local stage = self.stage' }
      for _, line in ipairs(lines) do with_alias[#with_alias + 1] = line end
      return with_alias
    end
    return lines
  end
  local taken = {}
  if reserved then
    for name in pairs(reserved) do taken[name] = true end
  end
  collect_taken_names(lines, masked_lines, taken)
  local function fresh(base)
    if not taken[base] then taken[base] = true; return base end
    local suffix = 2
    while taken[base .. '_' .. suffix] do suffix = suffix + 1 end
    local name = base .. '_' .. suffix
    taken[name] = true
    return name
  end
  local function table_alias(key)
    return key == 'own_lists' or key == 'stage_lists'
  end
  table.sort(order, function(a, b)
    local ap, bp = table_alias(a.key) and 0 or 1, table_alias(b.key) and 0 or 1
    if ap ~= bp then return ap < bp end
    if a.count ~= b.count then return a.count > b.count end
    return a.key < b.key
  end)
  local ids = {}
  local declarations = {}
  for _, entry in ipairs(order) do
    if #declarations >= 120 then break end
    local key = entry.key
    local id, expr
    if key:match('^self_list:') then
      local name = key:sub(11)
      id = fresh(sanitize_identifier(name, 'list'))
      expr = 'self.lists["' .. name .. '"]'
    elseif key:match('^stage_list:') then
      local name = key:sub(12)
      id = fresh(sanitize_identifier(name, 'list'))
      local base = ids['stage_lists'] or 'scratch.stage.lists'
      expr = base .. '["' .. name .. '"]'
    elseif key:match('^own_list:') then
      local name = key:sub(10)
      id = fresh(sanitize_identifier(name, 'list'))
      local base = ids['own_lists'] or 'stage.lists'
      expr = base .. '["' .. name .. '"]'
    elseif key == 'own_lists' then id, expr = fresh('stage_lists'), 'stage.lists'
    elseif key == 'stage_lists' then id, expr = fresh('scratch_lists'), 'scratch.stage.lists'
    elseif key == 'self_vars' then
      id = fresh('_vars')
      expr = assigned['self_vars'] and 'self.vars' or 'self.vars_raw'
    elseif key == 'self_n' then id, expr = fresh('_n'), 'self.n'
    elseif key == 'self_s' then id, expr = fresh('_s'), 'self.s'
    elseif key == 'stage_vars' then
      id = fresh('_stage_vars')
      expr = assigned['stage_vars'] and 'scratch.stage.vars' or 'scratch.stage.vars_raw'
    elseif key == 'stage_n' then id, expr = fresh('_stage_n'), 'scratch.stage.n'
    elseif key == 'stage_s' then id, expr = fresh('_stage_s'), 'scratch.stage.s'
    elseif key == 'stage' then id, expr = fresh('_stage'), 'scratch.stage'
    elseif key == 'own_vars' then
      id = fresh('_svars')
      expr = assigned['own_vars'] and 'stage.vars' or 'stage.vars_raw'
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
  local has_self_list, has_stage_list, has_own_list = false, false, false
  for key in pairs(ids) do
    if key:sub(1, 10) == 'self_list:' then has_self_list = true
    elseif key:sub(1, 11) == 'stage_list:' then has_stage_list = true
    elseif key:sub(1, 9) == 'own_list:' then has_own_list = true end
  end
  local has_own_lists, has_stage_lists =
    ids['own_lists'] ~= nil, ids['stage_lists'] ~= nil
  local has_self_vars, has_self_n, has_self_s = ids['self_vars'] ~= nil, ids['self_n'] ~= nil, ids['self_s'] ~= nil
  local has_stage_vars, has_stage_n, has_stage_s = ids['stage_vars'] ~= nil, ids['stage_n'] ~= nil, ids['stage_s'] ~= nil
  local has_stage = ids['stage'] ~= nil
  local has_own_vars, has_own_n, has_own_s = ids['own_vars'] ~= nil, ids['own_n'] ~= nil, ids['own_s'] ~= nil
  local has_scratch_any = has_stage_list or has_stage_lists or has_stage_vars or has_stage_n or has_stage_s or has_stage
  local has_self_any = has_self_list or has_self_vars or has_self_n or has_self_s
  local has_own_any = has_own_list or has_own_lists or has_own_vars or has_own_n or has_own_s
  local function rewrite(text)
    if has_scratch_any and string.find(text, 'scratch.stage', 1, true) then
      if has_stage_list and string.find(text, 'scratch.stage.lists', 1, true) then
        text = text:gsub('scratch%.stage%.lists%["(.-)"%]', function(name)
          return ids['stage_list:' .. name] or ('scratch.stage.lists["' .. name .. '"]')
        end)
        text = text:gsub('scratch%.stage%.lists%.([A-Za-z_][A-Za-z0-9_]*)', function(name)
          return ids['stage_list:' .. name] or ('scratch.stage.lists.' .. name)
        end)
      end
      if has_stage_lists and string.find(text, 'scratch.stage.lists', 1, true) then
        text = text:gsub('scratch%.stage%.lists', ids['stage_lists'])
      end
      if has_stage_vars then
        if not assigned['stage_vars'] and string.find(text, 'scratch.stage.vars_raw', 1, true) then
          text = text:gsub('scratch%.stage%.vars_raw', ids['stage_vars'])
        end
        if string.find(text, 'scratch.stage.vars', 1, true) then
          text = text:gsub('scratch%.stage%.vars([%[%.])', ids['stage_vars'] .. '%1')
        end
      end
      if has_stage_n and string.find(text, 'scratch.stage.n', 1, true) then
        text = text:gsub('scratch%.stage%.n([%[%.])', ids['stage_n'] .. '%1')
      end
      if has_stage_s and string.find(text, 'scratch.stage.s', 1, true) then
        text = text:gsub('scratch%.stage%.s([%[%.])', ids['stage_s'] .. '%1')
      end
      if has_stage then
        text = text:gsub('scratch%.stage([^%w_%.%[])', ids['stage'] .. '%1')
        text = text:gsub('scratch%.stage$', ids['stage'])
      end
    end
    if has_self_any and string.find(text, 'self.', 1, true) then
      if has_self_list and string.find(text, 'self.lists', 1, true) then
        text = text:gsub('self%.lists%["(.-)"%]', function(name)
          return ids['self_list:' .. name] or ('self.lists["' .. name .. '"]')
        end)
        text = text:gsub('self%.lists%.([A-Za-z_][A-Za-z0-9_]*)', function(name)
          return ids['self_list:' .. name] or ('self.lists.' .. name)
        end)
      end
      if has_self_vars then
        if string.find(text, 'self.vars_raw', 1, true) then
          text = text:gsub('self%.vars_raw', ids['self_vars'])
        end
        if string.find(text, 'self.vars', 1, true) then
          text = text:gsub('self%.vars([%[%.])', ids['self_vars'] .. '%1')
        end
      end
      if has_self_n and string.find(text, 'self.n', 1, true) then
        text = text:gsub('self%.n([%[%.])', ids['self_n'] .. '%1')
      end
      if has_self_s and string.find(text, 'self.s', 1, true) then
        text = text:gsub('self%.s([%[%.])', ids['self_s'] .. '%1')
      end
    end
    if has_own_any and (string.find(text, '[^%w_%.]stage%.') or string.find(text, '^stage%.')) then
      if has_own_list and string.find(text, 'stage.lists', 1, true) then
        text = text:gsub('([^%w_%.])stage%.lists%["(.-)"%]', function(prefix, name)
          return prefix .. (ids['own_list:' .. name] or ('stage.lists["' .. name .. '"]'))
        end)
        text = text:gsub('^stage%.lists%["(.-)"%]', function(name)
          return ids['own_list:' .. name] or ('stage.lists["' .. name .. '"]')
        end)
        text = text:gsub('([^%w_%.])stage%.lists%.([A-Za-z_][A-Za-z0-9_]*)', function(prefix, name)
          return prefix .. (ids['own_list:' .. name] or ('stage.lists.' .. name))
        end)
        text = text:gsub('^stage%.lists%.([A-Za-z_][A-Za-z0-9_]*)', function(name)
          return ids['own_list:' .. name] or ('stage.lists.' .. name)
        end)
      end
      if has_own_lists and string.find(text, 'stage.lists', 1, true) then
        text = text:gsub('([^%w_%.])stage%.lists', '%1' .. ids['own_lists'])
        text = text:gsub('^stage%.lists', ids['own_lists'])
      end
      if has_own_vars then
        if string.find(text, 'stage.vars_raw', 1, true) then
          text = text:gsub('([^%w_%.])stage%.vars_raw', '%1' .. ids['own_vars'])
          text = text:gsub('^stage%.vars_raw', ids['own_vars'])
        end
        if string.find(text, 'stage.vars', 1, true) then
          text = text:gsub('([^%w_%.])stage%.vars([%[%.])', '%1' .. ids['own_vars'] .. '%2')
          text = text:gsub('^stage%.vars([%[%.])', ids['own_vars'] .. '%1')
        end
      end
      if has_own_n and string.find(text, 'stage.n', 1, true) then
        text = text:gsub('([^%w_%.])stage%.n([%[%.])', '%1' .. ids['own_n'] .. '%2')
        text = text:gsub('^stage%.n([%[%.])', ids['own_n'] .. '%1')
      end
      if has_own_s and string.find(text, 'stage.s', 1, true) then
        text = text:gsub('([^%w_%.])stage%.s([%[%.])', '%1' .. ids['own_s'] .. '%2')
        text = text:gsub('^stage%.s([%[%.])', ids['own_s'] .. '%1')
      end
    end
    return text
  end
  local out = {}
  if receiver == 'self' and uses_stage then
    out[#out + 1] = indent .. 'local stage = self.stage'
  end
  for _, declaration in ipairs(declarations) do out[#out + 1] = declaration end
  for index = 1, #lines do
    local line = lines[index]
    local masked = masked_lines[index]
    local saved = saved_lines[index]
    local rewritten = masked
    if string.find(masked, 'self.', 1, true) or string.find(masked, 'stage.', 1, true) then
      rewritten = rewrite(masked)
    end
    if rewritten == masked and not saved then
      out[#out + 1] = line
    else
      out[#out + 1] = unmask_strings(rewritten, saved)
    end
  end
  return out
end

hoist_stage_lists = function(lines, reserved, receiver)
  return cap_hoist.hoist(hoist_stage_lists_base(lines, reserved, receiver))
end

M.emit_scripts = emit_util.emit_scripts
M.group_scripts = group_scripts
M.module_lines = module_lines
M.pack_scripts = pack_scripts
M.pack_groups = pack_groups
M.emit_procedure_groups = emit_procedure_groups
M.emit_procedures = emit_procedures

return M
