-- Variable/list text, warp-variable cache plan, and cache flush/reload/
-- declaration/boundary helpers.

local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local S = require("s2l_state")
local CLASS = S.CLASS
local emit_util = S.emit_util
local util = require("s2l_util")
local helper_defs = require("s2l_helper_defs")
local ast = require("s2l_ast")
local bin = ast.bin
local var = ast.var
local field_access = util.field_access
local pad = util.pad
local sanitize_identifier = util.sanitize_identifier
local unique_identifier = util.unique_identifier

local M = {}

local var_key_buckets = {}
local function var_key(owner, name)
  local bucket = var_key_buckets[owner]
  if bucket == nil then
    bucket = {}
    var_key_buckets[owner] = bucket
  end
  local key = bucket[name]
  if key == nil then
    key = owner .. '\0' .. name
    bucket[name] = key
  end
  return key
end

local list_key_buckets = {}
local function list_key(owner, name)
  local bucket = list_key_buckets[owner]
  if bucket == nil then
    bucket = {}
    list_key_buckets[owner] = bucket
  end
  local key = bucket[name]
  if key == nil then
    key = owner .. '\1' .. name
    bucket[name] = key
  end
  return key
end

local cache_key_buckets = {}
local function cache_key(owner, name)
  local bucket = cache_key_buckets[owner]
  if bucket == nil then
    bucket = {}
    cache_key_buckets[owner] = bucket
  end
  local key = bucket[name]
  if key == nil then
    key = owner .. '\1' .. name
    bucket[name] = key
  end
  return key
end

emit_util.promoted_var = function(ctx, owner, name)
  return ctx.promoted and ctx.promoted[var_key(owner, name)]
end

emit_util.cached_var = function(ctx, owner, name)
  if ctx.induction then
    local entry = ctx.induction[var_key(owner, name)]
    if entry then return entry end
  end
  if owner == 'local' and ctx.cached_vars then return ctx.cached_vars[name] end
  if owner == 'global' and ctx.cached_globals then return ctx.cached_globals[name] end
  return nil
end

local function var_text(ctx, owner, name)
  if owner == 'luavar' then return name end
  local key = var_key(owner, name)
  local induction = ctx.induction and ctx.induction[key]
  if induction then
    induction.used_raw = true
    return induction.raw_local
  end
  local promoted = ctx.promoted and ctx.promoted[key]
  if promoted then
    promoted.used_raw = true
    return promoted.raw_local
  end
  local entry
  if owner == 'local' and ctx.cached_vars then entry = ctx.cached_vars[name]
  elseif owner == 'global' and ctx.cached_globals then entry = ctx.cached_globals[name] end
  if entry then
    entry.used_raw = true
    return entry.raw_local
  end
  if owner == 'global' then return field_access('stage.vars_raw', name) end
  if CLASS.active_no_raw[name] then return field_access(ctx.receiver .. '.n', name) end
  return field_access(ctx.receiver .. '.vars_raw', name)
end

local function list_text(ctx, owner, name)
  if ctx.cached_lists then
    local entry = ctx.cached_lists[list_key(owner, name)]
    if entry then return entry.local_name end
  end
  local base
  if owner == 'local' then
    base = ctx.receiver
  else
    base = 'stage'
  end
  return field_access(base .. '.lists', name)
end

local function var_base(ctx, owner)
  if owner == 'local' then return ctx.receiver end
  return 'stage'
end

local function vars_read_base(ctx, entry)
  if entry.owner == 'global' then return 'stage.vars_raw' end
  return ctx.receiver .. '.vars_raw'
end

local function var_num_text(ctx, owner, name)
  if owner == 'luavar' then return 'to_number(' .. name .. ')' end
  local key = var_key(owner, name)
  local induction = ctx.induction and ctx.induction[key]
  if induction then
    induction.used_num = true
    return induction.num_local
  end
  local promoted = ctx.promoted and ctx.promoted[key]
  if promoted then
    promoted.used_num = true
    if promoted.shared then return promoted.raw_local end
    if promoted.need_num then return promoted.num_local end
    return 'to_number(' .. promoted.raw_local .. ')'
  end
  local entry
  if owner == 'local' and ctx.cached_vars then entry = ctx.cached_vars[name]
  elseif owner == 'global' and ctx.cached_globals then entry = ctx.cached_globals[name] end
  if entry then
    entry.used_num = true
    return entry.num_local
  end
  return field_access(var_base(ctx, owner) .. '.n', name)
end

local function var_str_text(ctx, owner, name)
  if owner == 'luavar' then
    if ctx.luavar_strings and ctx.luavar_strings[name] then
      return 'string.lower(' .. name .. ')'
    end
    return 'string.lower(tostring(' .. name .. '))'
  end
  local key = var_key(owner, name)
  local promoted = ctx.promoted and ctx.promoted[key]
  if promoted then
    promoted.used_str = true
    if promoted.written then
      if emit_util.var_is_string(owner, name) then
        return 'string.lower(' .. promoted.raw_local .. ')'
      end
      return 'string.lower(to_string(' .. promoted.raw_local .. '))'
    end
    return field_access(var_base(ctx, owner) .. '.s', name)
  end
  local entry = ctx.induction and ctx.induction[key]
  if not entry then
    if owner == 'local' and ctx.cached_vars then entry = ctx.cached_vars[name]
    elseif owner == 'global' and ctx.cached_globals then entry = ctx.cached_globals[name] end
  end
  if entry and entry.written then
    ctx.cache_invalid = true
  end
  return field_access(var_base(ctx, owner) .. '.s', name)
end

emit_util.cache_flush_lines = function(ctx, depth, skip_loop_flush)
  local lines = {}
  if not ctx.cached_vars or not ctx.cache_order then return lines end
  local p = pad(depth)
  for _, entry in ipairs(ctx.cache_order) do
    if entry.kind ~= 'list' and entry.written and
        not (skip_loop_flush and entry.loop_flush) then
      local base = var_base(ctx, entry.owner)
      lines[#lines + 1] = p .. field_access(base .. '.n', entry.name) .. ' = ' .. entry.num_local
      if not entry.numeric_only then
        lines[#lines + 1] = p .. field_access(base .. '.vars_raw', entry.name) .. ' = ' .. entry.raw_local
      end
    end
  end
  return lines
end

emit_util.cache_spill_lines = function(ctx, depth, keys)
  local lines = {}
  if not ctx.cached_vars or not ctx.cache_order or not keys then return lines end
  local wanted = {}
  for _, key in ipairs(keys) do wanted[key] = true end
  local p = pad(depth)
  for _, entry in ipairs(ctx.cache_order) do
    if entry.kind ~= 'list' and entry.written and entry.loop_flush and
        wanted[entry.owner .. '\1' .. entry.name] then
      local base = var_base(ctx, entry.owner)
      lines[#lines + 1] = p .. field_access(base .. '.n', entry.name) .. ' = ' .. entry.num_local
      if not entry.numeric_only then
        lines[#lines + 1] = p .. field_access(base .. '.vars_raw', entry.name) .. ' = ' .. entry.raw_local
      end
    end
  end
  return lines
end

emit_util.cache_reload_lines = function(ctx, depth)
  local lines = {}
  if not ctx.cached_vars or not ctx.cache_order then return lines end
  local p = pad(depth)
  for _, entry in ipairs(ctx.cache_order) do
    if entry.kind ~= 'list' then
      local base = var_base(ctx, entry.owner)
      local read_base = entry.numeric_only and (base .. '.n') or vars_read_base(ctx, entry)
      lines[#lines + 1] = p .. entry.raw_local .. ' = ' ..
        field_access(read_base, entry.name)
      if entry.num_local ~= entry.raw_local then
        lines[#lines + 1] = p .. entry.num_local .. ' = ' .. field_access(base .. '.n', entry.name)
      end
    end
  end
  return lines
end

emit_util.cache_declaration_lines = function(ctx, depth)
  local lines = {}
  if not ctx.cached_vars or not ctx.cache_order then return lines end
  local p = pad(depth)
  for _, entry in ipairs(ctx.cache_order) do
    local base = var_base(ctx, entry.owner)
    if entry.kind == 'list' then
      lines[#lines + 1] = p .. 'local ' .. entry.local_name .. ' = ' ..
        field_access(base .. '.lists', entry.name)
    else
      local read_base = entry.numeric_only and (base .. '.n') or vars_read_base(ctx, entry)
      lines[#lines + 1] = p .. 'local ' .. entry.raw_local .. ' = ' ..
        field_access(read_base, entry.name)
      if entry.num_local ~= entry.raw_local then
        lines[#lines + 1] = p .. 'local ' .. entry.num_local .. ' = ' ..
          field_access(base .. '.n', entry.name)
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

local expr_read_cache = setmetatable({}, { __mode = 'k' })
local exprs_read_cache = setmetatable({}, { __mode = 'k' })

local function count_reads(node, vars, lists)
  if type(node) ~= 'table' then return end
  local k = node.k
  if k == 'var' then
    local owner = node.owner
    if owner == 'local' or owner == 'global' then
      local key = cache_key(owner, node.name)
      vars[key] = (vars[key] or 0) + 1
    end
    return
  elseif k == 'list' then
    local owner = node.owner
    if owner == 'local' or owner == 'global' then
      local key = cache_key(owner, node.name)
      lists[key] = (lists[key] or 0) + 1
    end
    return
  elseif k == 'bin' or k == 'coalesce' then
    count_reads(node.left, vars, lists)
    count_reads(node.right, vars, lists)
    return
  elseif k == 'un' or k == 'len' or k == 'bool' then
    count_reads(node.value, vars, lists)
    return
  elseif k == 'call' or k == 'method' or k == 'tcall' then
    local args = node.args
    if args then
      for i = 1, #args do count_reads(args[i], vars, lists) end
    end
    return
  elseif k == 'index' then
    count_reads(node.base, vars, lists)
    count_reads(node.index, vars, lists)
    return
  elseif k == 'listr' then
    count_reads(node.list, vars, lists)
    count_reads(node.idx, vars, lists)
    return
  elseif k == 'table' then
    local items = node.items
    if items then
      for i = 1, #items do count_reads(items[i], vars, lists) end
    end
    return
  elseif k == 'lit' or k == 'hex' or k == 'prop' or k == 'param' or k == 'unsupported' then
    return
  end
  for field, value in pairs(node) do
    if type(value) == 'table' and field ~= 'comments' and field ~= '_range' and
        field ~= '_range_entry' and field ~= '_range_checked' and field ~= 'ref' then
      count_reads(value, vars, lists)
    end
  end
end

local function expr_read_counts(expr)
  local cached = expr_read_cache[expr]
  if cached then return cached end
  local vars, lists = {}, {}
  count_reads(expr, vars, lists)
  cached = { vars = vars, lists = lists }
  expr_read_cache[expr] = cached
  return cached
end

local function exprs_read_counts(exprs)
  local cached = exprs_read_cache[exprs]
  if cached then return cached end
  local vars, lists = {}, {}
  for _, expr in pairs(exprs) do
    local counts = expr_read_counts(expr)
    for key, value in pairs(counts.vars) do
      vars[key] = (vars[key] or 0) + value
    end
    for key, value in pairs(counts.lists) do
      lists[key] = (lists[key] or 0) + value
    end
  end
  cached = { vars = vars, lists = lists }
  exprs_read_cache[exprs] = cached
  return cached
end

emit_util.build_cache_plan = function(procedure, ctx)
  if not (procedure.warp or procedure.effective_warp) then return nil end
  local reads, writes, loop_reads, loop_writes, foreach_writes = {}, {}, {}, {}, {}
  local nan_writes = {}
  local deep_reads, deep_writes = {}, {}
  local first_op = {}
  local list_counts, list_loop_counts, list_deep_counts = {}, {}, {}
  local has_deep_loop = false
  local has_wait_until = false
  local loop_reloading_calls = false
  local last_stmt = procedure.body and procedure.body[#procedure.body]
  local outside_writes = {}
  local outside_call = false
  local function add_range_reads(state, loop_depth)
    if type(state) ~= 'table' then return end
    local exprs = state.exprs
    if type(exprs) ~= 'table' then return end
    local counts = exprs_read_counts(exprs)
    for key, value in pairs(counts.vars) do
      reads[key] = (reads[key] or 0) + value
      if loop_depth > 0 then
        loop_reads[key] = (loop_reads[key] or 0) + value
      end
    end
    for key, value in pairs(counts.lists) do
      list_counts[key] = (list_counts[key] or 0) + value
      if loop_depth > 0 then
        list_loop_counts[key] = (list_loop_counts[key] or 0) + value
      end
    end
  end
  local function scan(node, loop_depth, is_stmt, outside)
    if type(node) ~= 'table' then return end
    local k = node.k
    if k == 'compact' then return end
    if outside then
      if (k == 'setvar' or k == 'changevar') and
          (node.owner == 'local' or node.owner == 'global') then
        outside_writes[cache_key(node.owner, node.name)] = true
      elseif k == 'callproc' or k == 'tcall' or k == 'method' then
        outside_call = true
      end
    end
    if k == 'wait_until' then has_wait_until = true end
    if k == 'var' and (node.owner == 'local' or node.owner == 'global') then
      local key = cache_key(node.owner, node.name)
      reads[key] = (reads[key] or 0) + 1
      if loop_depth > 0 then
        loop_reads[key] = (loop_reads[key] or 0) + 1
        if first_op[key] == nil then first_op[key] = 'read' end
      end
      if loop_depth > 1 then deep_reads[key] = (deep_reads[key] or 0) + 1 end
    elseif (k == 'setvar' or k == 'changevar') and
        (node.owner == 'local' or node.owner == 'global') then
      local key = cache_key(node.owner, node.name)
      writes[key] = (writes[key] or 0) + 1
      if loop_depth > 0 then
        loop_writes[key] = (loop_writes[key] or 0) + 1
        if first_op[key] == nil then first_op[key] = 'write' end
      end
      if loop_depth > 1 then deep_writes[key] = (deep_writes[key] or 0) + 1 end
      if CLASS.may_be_nan(node.value) or
          (k == 'changevar' and CLASS.may_be_nan(bin('+', var(node.owner, node.name), node.value))) then
        nan_writes[key] = true
      end
    elseif k == 'foreach' and (node.owner == 'local' or node.owner == 'global') then
      foreach_writes[cache_key(node.owner, node.name)] = true
    elseif k == 'list' and (node.owner == 'local' or node.owner == 'global') then
      local key = cache_key(node.owner, node.name)
      list_counts[key] = (list_counts[key] or 0) + 1
      if loop_depth > 0 then
        list_loop_counts[key] = (list_loop_counts[key] or 0) + 1
      end
      if loop_depth > 1 then list_deep_counts[key] = (list_deep_counts[key] or 0) + 1 end
    elseif is_stmt and loop_depth > 0 then
      if k == 'call' then
        local mode = emit_util.cache_call_mode(node.name)
        if mode == 'flush_reload' or mode == 'flush' then loop_reloading_calls = true end
      elseif k == 'method' then
        if emit_util.cache_method_mode(node.name) == 'flush_reload' then
          loop_reloading_calls = true
        end
      elseif k == 'callproc' then
        loop_reloading_calls = true
      end
    end
    if k == 'while' or k == 'repeat_until' then
      if loop_depth >= 1 then has_deep_loop = true end
      local header_outside = outside or (node == last_stmt)
      scan(node.cond, loop_depth + 1, false, header_outside)
      for _, stmt in ipairs(node.body or {}) do
        scan(stmt, loop_depth + 1, true, outside)
      end
      return
    elseif k == 'repeat' or k == 'forever' then
      if loop_depth >= 1 then has_deep_loop = true end
      local header_outside = outside or (node == last_stmt)
      if k == 'repeat' then scan(node.count, loop_depth, false, header_outside) end
      for _, stmt in ipairs(node.body or {}) do
        scan(stmt, loop_depth + 1, true, outside)
      end
      return
    elseif k == 'foreach' then
      if loop_depth >= 1 then has_deep_loop = true end
      local header_outside = outside or (node == last_stmt)
      scan(node.list_expr, loop_depth, false, header_outside)
      scan(node.count_expr, loop_depth, false, header_outside)
      for _, stmt in ipairs(node.body or {}) do
        scan(stmt, loop_depth + 1, true, outside)
      end
      return
    elseif k == 'if' then
      scan(node.cond, loop_depth, false, outside)
      for _, stmt in ipairs(node.body or {}) do
        scan(stmt, loop_depth, true, outside)
      end
      for _, stmt in ipairs(node.orelse or {}) do
        scan(stmt, loop_depth, true, outside)
      end
      return
    end
    if node._range ~= nil then add_range_reads(node._range, loop_depth) end
    if node._range_checked ~= nil then add_range_reads(node._range_checked, loop_depth) end
    if node._range_entry ~= nil then add_range_reads(node._range_entry, loop_depth) end
    if k == 'bin' or k == 'coalesce' then
      scan(node.left, loop_depth, false, outside)
      scan(node.right, loop_depth, false, outside)
    elseif k == 'un' or k == 'bool' or k == 'len' then
      scan(node.value, loop_depth, false, outside)
    elseif k == 'index' then
      scan(node.base, loop_depth, false, outside)
      scan(node.index, loop_depth, false, outside)
    elseif k == 'listr' then
      scan(node.list, loop_depth, false, outside)
      scan(node.idx, loop_depth, false, outside)
    elseif k == 'table' then
      local items = node.items
      if items then
        for i = 1, #items do scan(items[i], loop_depth, false, outside) end
      end
    elseif k == 'call' or k == 'method' or k == 'tcall' or k == 'callproc' then
      local args = node.args
      if args then
        for i = 1, #args do scan(args[i], loop_depth, false, outside) end
      end
    elseif k == 'assign' then
      scan(node.target, loop_depth, false, outside)
      scan(node.value, loop_depth, false, outside)
    elseif k == 'setvar' or k == 'changevar' then
      scan(node.value, loop_depth, false, outside)
    elseif k == 'wait_until' then
      scan(node.cond, loop_depth, false, outside)
    elseif k ~= 'lit' and k ~= 'hex' and k ~= 'var' and k ~= 'list' and
        k ~= 'prop' and k ~= 'param' and k ~= 'unsupported' then
      for key, value in pairs(node) do
        if type(value) == 'table' and key ~= 'comments' and key ~= '_range' and
            key ~= '_range_entry' and key ~= '_range_checked' and key ~= 'ref' then
          scan(value, loop_depth, false, outside)
        end
      end
    end
  end
  for _, stmt in ipairs(procedure.body or {}) do
    scan(stmt, 0, true, stmt ~= last_stmt)
  end
  local function node_uses_key(node, key)
    if type(node) ~= 'table' then return false end
    local k = node.k
    if k == 'compact' then return false end
    if (k == 'var' or k == 'setvar' or k == 'changevar') and
        (node.owner == 'local' or node.owner == 'global') and
        cache_key(node.owner, node.name) == key then
      return true
    end
    for field, value in pairs(node) do
      if field ~= 'comments' and field ~= '_range' and field ~= '_range_checked' and
          field ~= '_range_entry' and field ~= '_spill_keys' and
          field ~= '_spill_before_keys' and type(value) == 'table' then
        if node_uses_key(value, key) then return true end
      end
    end
    return false
  end
  if has_wait_until then return nil end
  local candidates = {}
  local names = {}
  for key in pairs(reads) do names[key] = true end
  for key in pairs(writes) do names[key] = true end
  for key in pairs(names) do
    if not foreach_writes[key] then
      local owner, name = key:match('^(.-)\1(.*)$')
      local written = writes[key] ~= nil
      if owner == 'global' then
        if not written then
          local score = (reads[key] or 0)
          if not loop_reloading_calls then
            score = score + (loop_reads[key] or 0) * 4
          end
          if score >= 4 then
            candidates[#candidates + 1] = {
              kind = 'var', owner = owner, name = name,
              written = false, score = score,
            }
          end
        end
      else
        local score = (reads[key] or 0) + (writes[key] or 0) * 2
        if not loop_reloading_calls then
          score = score + (loop_reads[key] or 0) * 4 + (loop_writes[key] or 0) * 2
        end
        if score >= 4 and (not written or CLASS.active_number[name]) then
          candidates[#candidates + 1] = {
            kind = 'var', owner = owner, name = name,
            written = written, score = score,
            may_be_nan = nan_writes[key] == true,
          }
        end
      end
    end
  end
  for key, count in pairs(list_counts) do
    local loop_count = list_loop_counts[key] or 0
    if loop_count > 0 or count >= 2 then
      local owner, name = key:match('^(.-)\1(.*)$')
      candidates[#candidates + 1] = {
        kind = 'list', owner = owner, name = name,
        score = count + loop_count * 4,
      }
    end
  end
  local candidate_count = #candidates
  if has_deep_loop and candidate_count > 20 then
    local filtered = {}
    for _, candidate in ipairs(candidates) do
      local key = cache_key(candidate.owner, candidate.name)
      local deep = candidate.kind == 'list' and (list_deep_counts[key] or 0) > 0
        or (deep_reads[key] or 0) + (deep_writes[key] or 0) > 0
        or first_op[key] == 'write'
      if deep then filtered[#filtered + 1] = candidate end
    end
    candidates = filtered
  end
  if has_deep_loop and candidate_count > 20 and last_stmt and not outside_call and
      (last_stmt.k == 'while' or last_stmt.k == 'repeat' or last_stmt.k == 'forever' or
       last_stmt.k == 'repeat_until' or last_stmt.k == 'foreach') then
    local loop_body = last_stmt.body or {}
    for _, candidate in ipairs(candidates) do
      local key = cache_key(candidate.owner, candidate.name)
      if candidate.kind == 'var' and candidate.written and
          first_op[key] == 'write' and not outside_writes[key] then
        local spill_stmt = nil
        for index = #loop_body, 1, -1 do
          if node_uses_key(loop_body[index], key) then
            spill_stmt = loop_body[index]
            break
          end
        end
        if spill_stmt then
          candidate.loop_flush = true
          local before = false
          if spill_stmt.k == 'while' or spill_stmt.k == 'repeat' or
              spill_stmt.k == 'forever' or spill_stmt.k == 'repeat_until' or
              spill_stmt.k == 'foreach' then
            local used_in_body = false
            for _, stmt in ipairs(spill_stmt.body or {}) do
              if node_uses_key(stmt, key) then used_in_body = true; break end
            end
            before = not used_in_body
          end
          local field = before and '_spill_before_keys' or '_spill_keys'
          spill_stmt[field] = spill_stmt[field] or {}
          spill_stmt[field][#spill_stmt[field] + 1] = key
        end
      end
    end
  end
  table.sort(candidates, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    if a.kind ~= b.kind then return a.kind < b.kind end
    if a.owner ~= b.owner then return a.owner < b.owner end
    return a.name < b.name
  end)
  local plan, global_plan, list_plan, order = {}, {}, {}, {}
  local used = { self = true, scratch = true, stage = true, i = true }
  for _, item in ipairs(procedure.params or {}) do used[item.lua_name] = true end
  for _, name in ipairs(helper_defs.names or {}) do used[name] = true end
  for _, candidate in ipairs(candidates) do
    if #order >= 32 then break end
    if candidate.kind == 'list' then
      local base = sanitize_identifier(candidate.name, 'list')
      local local_name = unique_identifier(base, used)
      local entry = {
        kind = 'list', owner = candidate.owner, name = candidate.name,
        local_name = local_name,
      }
      list_plan[cache_key(candidate.owner, candidate.name)] = entry
      order[#order + 1] = entry
    else
      local base = sanitize_identifier(candidate.name, 'var')
      local raw_local = unique_identifier(base, used)
      local numeric_only = candidate.written and candidate.owner == 'local' and
        CLASS.active_no_raw[candidate.name] == true and not candidate.may_be_nan
      local finite = candidate.owner == 'local' and CLASS.active_number[candidate.name] and
        (emit_util.active_finite_locals or {})[candidate.name] == true
      local num_local = numeric_only and raw_local or
        (finite and raw_local or unique_identifier(base .. '_num', used))
      local entry = {
        kind = 'var', owner = candidate.owner, name = candidate.name,
        written = candidate.written, raw_local = raw_local, num_local = num_local,
        numeric_only = numeric_only, may_be_nan = candidate.may_be_nan == true,
        loop_flush = candidate.loop_flush,
        used_raw = false, used_num = false,
      }
      if candidate.owner == 'local' then
        plan[candidate.name] = entry
      else
        global_plan[candidate.name] = entry
      end
      order[#order + 1] = entry
    end
  end
  if #order == 0 then return nil end
  return plan, order, global_plan, list_plan
end

emit_util.build_warp_yield_helper = function(ctx, name, depth)
  local args = { ctx.receiver }
  local returns = {}
  local flush = {}
  local reload = {}
  for _, entry in ipairs(ctx.cache_order) do
    if entry.kind ~= 'list' then
      local base = entry.owner == 'global' and (ctx.receiver .. '.stage') or ctx.receiver
      local vars_base = base .. '.vars_raw'
      local reload_base = entry.numeric_only and (base .. '.n') or vars_base
      local shared = entry.num_local == entry.raw_local
      local need_raw = entry.written or entry.used_raw or (shared and entry.used_num)
      local need_num = not shared and (entry.written or entry.used_num)
      if need_raw then
        args[#args + 1] = entry.raw_local
        returns[#returns + 1] = entry.raw_local
        reload[#reload + 1] = field_access(reload_base, entry.name)
      end
      if need_num then
        args[#args + 1] = entry.num_local
        returns[#returns + 1] = entry.num_local
        reload[#reload + 1] = field_access(base .. '.n', entry.name)
      end
      if entry.written then
        flush[#flush + 1] = pad(depth + 1) .. field_access(base .. '.n', entry.name) ..
          ' = ' .. entry.num_local
        if not entry.numeric_only then
          flush[#flush + 1] = pad(depth + 1) .. field_access(base .. '.vars_raw', entry.name) ..
            ' = ' .. entry.raw_local
        end
      end
    end
  end
  local lines = {}
  lines[#lines + 1] = pad(depth) .. 'local function ' .. name .. '(' ..
    table.concat(args, ', ') .. ')'
  for _, line in ipairs(flush) do lines[#lines + 1] = line end
  lines[#lines + 1] = pad(depth + 1) .. ctx.receiver .. ':yield()'
  if #reload > 0 then
    lines[#lines + 1] = pad(depth + 1) .. 'return ' .. table.concat(reload, ', ')
  end
  lines[#lines + 1] = pad(depth) .. 'end'
  return lines, args, returns
end

M.var_text = var_text
M.list_text = list_text
M.list_key = list_key
M.var_num_text = var_num_text
M.var_str_text = var_str_text
M.var_owner_text = var_owner_text
M.var_key = var_key

return M
