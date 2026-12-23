-- Variable/list text, warp-variable cache plan, and cache flush/reload/
-- declaration/boundary helpers.

local S = require("s2l_state")
local CLASS = S.CLASS
local emit_util = S.emit_util
local util = require("s2l_util")
local field_access = util.field_access
local pad = util.pad
local sanitize_identifier = util.sanitize_identifier
local unique_identifier = util.unique_identifier

local M = {}

emit_util.cached_var = function(ctx, owner, name)
  if ctx.cached_vars then return ctx.cached_vars[owner .. '\1' .. name] end
  return nil
end

emit_util.cached_list = function(ctx, owner, name)
  if ctx.cached_lists then return ctx.cached_lists[owner .. '\1' .. name] end
  return nil
end

emit_util.cached_list_length = function(ctx, node)
  if type(node) ~= 'table' or node.k ~= 'list' then return nil end
  local entry = emit_util.cached_list(ctx, node.owner, node.name)
  if entry and entry.length_local then return entry.length_local end
  return nil
end

local function var_text(ctx, owner, name)
  if ctx.escape and owner == 'local' then ctx.escape[name] = true end
  local entry = emit_util.cached_var(ctx, owner, name)
  if entry and not entry.numeric_only then
    entry.used_raw = true
    return entry.raw_local
  end
  local base
  if owner == 'local' then
    base = ctx.receiver
  else
    base = ctx.stage_script and 'stage' or 'scratch.stage'
  end
  return field_access(base .. '.vars', name)
end

local function list_text(ctx, owner, name)
  local entry = emit_util.cached_list(ctx, owner, name)
  if entry then return entry.local_name end
  local base
  if owner == 'local' then
    base = ctx.receiver
  else
    base = ctx.stage_script and 'stage' or 'scratch.stage'
  end
  return field_access(base .. '.lists', name)
end

local function var_base(ctx, owner)
  if owner == 'local' then return ctx.receiver end
  return ctx.stage_script and 'stage' or 'scratch.stage'
end

local function var_num_text(ctx, owner, name)
  local entry = emit_util.cached_var(ctx, owner, name)
  if entry then
    entry.used_num = true
    return entry.num_local
  end
  return field_access(var_base(ctx, owner) .. '.n', name)
end

local function var_str_text(ctx, owner, name)
  if ctx.escape and owner == 'local' then ctx.escape[name] = true end
  local entry = emit_util.cached_var(ctx, owner, name)
  if entry and entry.written then
    ctx.cache_invalid = true
  end
  return field_access(var_base(ctx, owner) .. '.s', name)
end

emit_util.cache_flush_lines = function(ctx, depth)
  local lines = {}
  if not ctx.cached_vars or not ctx.cache_order then return lines end
  local p = pad(depth)
  for _, entry in ipairs(ctx.cache_order) do
    if entry.written then
      lines[#lines + 1] = p .. field_access(entry.base .. '.n', entry.name) .. ' = ' .. entry.num_local
      if not entry.numeric_only then
        lines[#lines + 1] = p .. field_access(entry.base .. '.vars', entry.name) .. ' = ' .. entry.raw_local
      end
    end
  end
  return lines
end

emit_util.cache_reload_lines = function(ctx, depth)
  local lines = {}
  if ctx.cached_vars and ctx.cache_order then
    local p = pad(depth)
    for _, entry in ipairs(ctx.cache_order) do
      if not entry.numeric_only then
        lines[#lines + 1] = p .. entry.raw_local .. ' = ' .. field_access(entry.base .. '.vars', entry.name)
      end
      if entry.num_local ~= entry.raw_local then
        lines[#lines + 1] = p .. entry.num_local .. ' = ' .. field_access(entry.base .. '.n', entry.name)
      end
    end
  end
  if ctx.cached_lists and ctx.list_order then
    local p = pad(depth)
    for _, entry in ipairs(ctx.list_order) do
      if entry.length_local then
        lines[#lines + 1] = p .. entry.length_local .. ' = #' .. entry.local_name
      end
    end
  end
  return lines
end

emit_util.cache_declaration_lines = function(ctx, depth)
  local lines = {}
  local p = pad(depth)
  if ctx.cached_vars and ctx.cache_order then
    for _, entry in ipairs(ctx.cache_order) do
      if not entry.numeric_only then
        lines[#lines + 1] = p .. 'local ' .. entry.raw_local .. ' = ' .. field_access(entry.base .. '.vars', entry.name)
      end
      if entry.num_local ~= entry.raw_local then
        lines[#lines + 1] = p .. 'local ' .. entry.num_local .. ' = ' .. field_access(entry.base .. '.n', entry.name)
      end
    end
  end
  if ctx.cached_lists and ctx.list_order then
    for _, entry in ipairs(ctx.list_order) do
      lines[#lines + 1] = p .. 'local ' .. entry.local_name .. ' = ' .. field_access(entry.base .. '.lists', entry.name)
      if entry.length_local then
        lines[#lines + 1] = p .. 'local ' .. entry.length_local .. ' = #' .. entry.local_name
      end
    end
  end
  return lines
end

emit_util.cache_boundary_lines = function(ctx, depth, lines, mode)
  if not ctx.cached_vars or mode == 'none' then return lines end
  local before = emit_util.cache_flush_lines(ctx, depth)
  local after = mode == 'flush_reload' and emit_util.cache_reload_lines(ctx, depth) or {}
  if #before == 0 and #after == 0 then return lines end
  local out = {}
  for _, line in ipairs(before) do out[#out + 1] = line end
  for _, line in ipairs(lines) do out[#out + 1] = line end
  for _, line in ipairs(after) do out[#out + 1] = line end
  return out
end

emit_util.CACHE_SAFE_METHODS = {
  move = true, turn_right = true, turn_left = true, goto_xy = true, ['goto'] = true,
  point_towards = true, set_x = true, set_y = true, change_x = true, change_y = true,
  bounce_on_edge = true, set_rotation_style = true, say = true, think = true,
  next_costume = true, switch_costume = true, switch_backdrop = true, next_backdrop = true,
  change_size = true, set_size = true, change_effect = true, set_effect = true,
  clear_graphic_effects = true, go_to_front_back = true, play_sound = true,
  stop_all_sounds = true, set_volume = true, change_volume = true,
  set_sound_effect = true, clear_sound_effects = true, pen_clear = true, stamp = true,
  pen_down = true, pen_up = true, set_pen_color = true, change_pen_color_param = true,
  set_pen_color_param = true, change_pen_size = true, set_pen_size = true,
  set_pen_shade = true, change_pen_shade = true, set_pen_hue = true, change_pen_hue = true,
  set_drag_mode = true, show = true, hide = true, touching = true, touching_color = true,
  color_touching_color = true, distance_to = true,
}

emit_util.cache_call_mode = function(name)
  if name == 'stop_this_script' or name == 'stop_all' or name == 'delete_clone' then
    return 'flush_exit'
  end
  if name == 'stop_other_scripts' then return 'flush' end
  if name == 'broadcast' or name == 'broadcast_and_wait' or name == 'wait' then
    return 'flush_reload'
  end
  if name == 'reset_timer' or name == 'list_delete_all' or name == 'list_set' then
    return 'none'
  end
  return 'flush_reload'
end

emit_util.cache_method_mode = function(name)
  if name == 'delete_clone' then return 'flush_exit' end
  if emit_util.CACHE_SAFE_METHODS[name] then return 'none' end
  return 'flush_reload'
end

local function var_owner_text(ctx, owner)
  return var_base(ctx, owner)
end

emit_util.build_cache_plan = function(procedure, ctx)
  if not (procedure.warp or procedure.effective_warp) then return nil end
  local reads, writes, foreach_writes = {}, {}, {}
  local list_reads, list_reassigned = {}, {}
  local has_wait_until = false
  local list_length_changes = false
  local LOOP_KINDS = { ['repeat'] = true, forever = true, repeat_until = true,
                       ['while'] = true, foreach = true }
  local function scan(node, loop_depth)
    if type(node) ~= 'table' then return end
    local k = node.k
    local weight = loop_depth > 0 and 4 or 1
    if k == 'wait_until' then has_wait_until = true end
    if k == 'var' and (node.owner == 'local' or node.owner == 'global') then
      local key = node.owner .. '\1' .. node.name
      reads[key] = (reads[key] or 0) + weight
    elseif (k == 'setvar' or k == 'changevar') and (node.owner == 'local' or node.owner == 'global') then
      local key = node.owner .. '\1' .. node.name
      writes[key] = (writes[key] or 0) + weight
    elseif k == 'foreach' and (node.owner == 'local' or node.owner == 'global') then
      foreach_writes[node.owner .. '\1' .. node.name] = true
    elseif k == 'list' and (node.owner == 'local' or node.owner == 'global') then
      local key = node.owner .. '\1' .. node.name
      list_reads[key] = (list_reads[key] or 0) + weight
    elseif k == 'call' or k == 'tcall' then
      local name = node.name
      if name == 'list_add' or name == 'list_delete' or name == 'list_remove' or
          name == 'list_insert' or name == 'list_delete_all' then
        list_length_changes = true
      end
      if name == 'list_delete_all' then
        local list_node = (node.args or {})[1]
        if type(list_node) == 'table' and list_node.k == 'list' and list_node.owner == 'local' then
          list_reassigned[list_node.owner .. '\1' .. list_node.name] = true
        end
      end
    end
    local child_depth = LOOP_KINDS[k] and loop_depth + 1 or loop_depth
    for key, value in pairs(node) do
      if key ~= 'comments' and type(value) == 'table' then scan(value, child_depth) end
    end
  end
  scan(procedure.body or {}, 0)
  if has_wait_until then return nil end
  local names = {}
  for key in pairs(reads) do names[key] = true end
  for key in pairs(writes) do names[key] = true end
  local candidates = {}
  for key in pairs(names) do
    if not foreach_writes[key] then
      local owner, name = key:match('^(.-)\1(.*)$')
      local written = writes[key] ~= nil
      local numeric_ok = owner == 'local' and CLASS.active_number[name]
          or owner == 'global' and CLASS.global_number[name]
      local score = (reads[key] or 0) + (writes[key] or 0) * 2
      if score >= 4 and (not written or numeric_ok) then
        candidates[#candidates + 1] = {
          key = key,
          owner = owner,
          name = name,
          written = written,
          score = score,
        }
      end
    end
  end
  table.sort(candidates, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    return a.key < b.key
  end)
  local plan, order = {}, {}
  local used = { self = true, scratch = true }
  for _, item in ipairs(procedure.params or {}) do used[item.lua_name] = true end
  for _, candidate in ipairs(candidates) do
    if #order >= 32 then break end
    local base = sanitize_identifier(candidate.name, 'var')
    local raw_local = unique_identifier('_v_' .. base, used)
    local finite = candidate.owner == 'local' and CLASS.active_number[candidate.name] and
        (emit_util.active_finite_locals or {})[candidate.name] == true
      or candidate.owner == 'global' and CLASS.global_number[candidate.name] and
        (emit_util.finite_globals or {})[candidate.name] == true
    local num_local = finite and raw_local or unique_identifier('_n_' .. base, used)
    local entry = {
      key = candidate.key,
      owner = candidate.owner,
      name = candidate.name,
      base = var_base(ctx, candidate.owner),
      written = candidate.written,
      numeric_only = false,
      raw_local = raw_local,
      num_local = num_local,
      used_raw = false,
      used_num = false,
    }
    plan[candidate.key] = entry
    order[#order + 1] = entry
  end
  local list_plan, list_order = {}, {}
  local list_candidates = {}
  local target_reassigned = (emit_util.active_reassigned_lists_by_proc or {})[procedure.key] or {}
  for key, count in pairs(list_reads) do
    if not list_reassigned[key] and not target_reassigned[key] then
      list_candidates[#list_candidates + 1] = { key = key, count = count }
    end
  end
  table.sort(list_candidates, function(a, b)
    if a.count ~= b.count then return a.count > b.count end
    return a.key < b.key
  end)
  for _, candidate in ipairs(list_candidates) do
    if #list_order >= 16 then break end
    local owner, name = candidate.key:match('^(.-)\1(.*)$')
    local base = sanitize_identifier(name, 'list')
    local length_local = nil
    if not list_length_changes then
      length_local = unique_identifier('_len_' .. base, used)
    end
    local entry = {
      key = candidate.key,
      owner = owner,
      name = name,
      base = var_base(ctx, owner),
      local_name = unique_identifier('_l_' .. base, used),
      length_local = length_local,
    }
    list_plan[candidate.key] = entry
    list_order[#list_order + 1] = entry
  end
  if #order == 0 and #list_order == 0 then return nil end
  return plan, order, list_plan, list_order
end

emit_util.build_warp_yield_helper = function(ctx, name, depth)
  local args = { ctx.receiver }
  local returns = {}
  local flush = {}
  local reload = {}
  for _, entry in ipairs(ctx.cache_order) do
    local shared = entry.num_local == entry.raw_local
    local need_raw = entry.written or entry.used_raw or (shared and entry.used_num)
    local need_num = not shared and (entry.written or entry.used_num)
    if need_raw then
      args[#args + 1] = entry.raw_local
      returns[#returns + 1] = entry.raw_local
      reload[#reload + 1] = field_access(ctx.receiver .. '.vars', entry.name)
    end
    if need_num then
      args[#args + 1] = entry.num_local
      returns[#returns + 1] = entry.num_local
      reload[#reload + 1] = field_access(ctx.receiver .. '.n', entry.name)
    end
    if entry.written then
      flush[#flush + 1] = pad(depth + 1) .. field_access(ctx.receiver .. '.n', entry.name) ..
        ' = ' .. entry.num_local
      flush[#flush + 1] = pad(depth + 1) .. field_access(ctx.receiver .. '.vars', entry.name) ..
        ' = ' .. entry.raw_local
    end
  end
  local lines = {}
  lines[#lines + 1] = pad(depth) .. 'local function ' .. name .. '(' ..
    table.concat(args, ', ') .. ')'
  for _, line in ipairs(flush) do lines[#lines + 1] = line end
  lines[#lines + 1] = pad(depth + 1) .. 'scratch.yield()'
  if #reload > 0 then
    lines[#lines + 1] = pad(depth + 1) .. 'return ' .. table.concat(reload, ', ')
  end
  lines[#lines + 1] = pad(depth) .. 'end'
  return lines, args, returns
end

M.var_text = var_text
M.list_text = list_text
M.var_num_text = var_num_text
M.var_str_text = var_str_text
M.var_owner_text = var_owner_text

return M
