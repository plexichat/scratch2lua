-- Whole-project classification pass and list/class/finiteness state
-- publication.

local S = require("s2l_state")
local CLASS = S.CLASS
local emit_util = S.emit_util
local list_is_number = S.list_is_number
local list_is_numeric = S.list_is_numeric
local util = require("s2l_util")
local js_number = util.js_number
local trim = emit_util.trim
local infer_mod = require("s2l_infer")
local infer = infer_mod.infer
local collect_writes = infer_mod.collect_writes
local expr_is_numeric_value = infer.expr_is_numeric_value
local expr_is_number_value = infer.expr_is_number_value
local arg_can_be_number = infer.arg_can_be_number
local arg_is_number_value = infer.arg_is_number_value
local mark_param_uses = infer.mark_param_uses
local collect_calls = infer.collect_calls
local count_param_coercions = infer.count_param_coercions
local ranges = require("s2l_ranges")
local list_scan = s2l and s2l.list_scan
require("s2l_emit_expr")
local non_numeric_string_literal = emit_util.non_numeric_string_literal
local expr_is_finite = emit_util.expr_is_finite
local expr_is_cast_safe = emit_util.expr_is_cast_safe
local expr_is_string = emit_util.expr_is_string
local expr_is_non_numeric_string = emit_util.expr_is_non_numeric_string
local expr_is_nonzero = emit_util.expr_is_nonzero
local expr_is_nan_free = emit_util.expr_is_nan_free
local list_is_finite = emit_util.list_is_finite
local list_is_string = emit_util.list_is_string
local list_is_non_numeric_string = emit_util.list_is_non_numeric_string

local M = {}

-- One fixpoint over variables, lists and procedure parameters.  A variable
-- is numeric when every value it can hold is numeric-coercible (its numeric
-- shadow is then always a number), strict-numeric when it can never hold the
-- empty string, and number-valued when it always holds an actual Lua number.
-- A list is numeric when every item is a non-empty number or numeric string,
-- and a number-list when every item is an actual Lua number.  A parameter is
-- numeric when every call site passes an actual Lua number.
local function classify_project(stage, sprites)
  local targets = { stage }
  for _, sprite in ipairs(sprites) do targets[#targets + 1] = sprite end

  local local_var_writes, global_var_writes = {}, {}
  local local_list_writes, global_list_writes = {}, {}
  local var_init_numeric, var_init_strict, var_init_number = {}, {}, {}
  local var_init_finite, var_init_nonzero, var_init_string = {}, {}, {}
  local var_init_nonnum_string = {}
  local list_init_numeric, list_init_number = {}, {}
  local list_init_finite, list_init_string, list_init_nonnum_string = {}, {}, {}
  local declared_locals, declared_globals = {}, {}
  local known_locals, known_globals = {}, {}
  local calls_by_proc = {}
  local string_numeric_cache, string_finite_cache = {}, {}
  local string_cache_count = 0

  local function merge_state(previous, state, positive, negative)
    if previous == nil then return state end
    if previous == negative or state == negative then return negative end
    if previous == positive or state == positive then return positive end
    return 'empty'
  end

  for _, target in ipairs(targets) do
    local tname = target.name
    local parser = target.parser
    local_var_writes[tname] = {}
    local_list_writes[tname] = {}
    declared_locals[tname] = {}
    known_locals[tname] = {}

    for _, procedure in ipairs(parser.procedures or {}) do
      calls_by_proc[tname .. '\1' .. procedure.key] = {}
      for _, param in ipairs(procedure.params) do
        param.numeric = (param.type ~= 'boolean')
        param.number_value = (param.type ~= 'boolean')
        param.nan_free = (param.type ~= 'boolean')
        param.finite = true
        param.nonzero = true
        param.string_value = (param.type ~= 'boolean')
        param.nonnum_string = (param.type ~= 'boolean')
        param.raw_used = false
        param.compared = false
        param.numeric_uses = 0
      end
      mark_param_uses(procedure)
    end

    for _, variable in ipairs(target.variables or {}) do
      local name = variable.lua_name or variable.name
      local key = (target.is_stage and 'global' or tname) .. '\1' .. name
      local numeric, strict, finite, nonzero, string_value =
        infer.init_value_flags(variable.value)
      local number = type(variable.value) == 'number'
      local nonnum_string = string_value and
        non_numeric_string_literal(variable.value)
      if var_init_numeric[key] == nil then
        var_init_numeric[key] = numeric
        var_init_strict[key] = strict
        var_init_number[key] = number
        var_init_finite[key] = finite
        var_init_nonzero[key] = nonzero
        var_init_string[key] = string_value
        var_init_nonnum_string[key] = nonnum_string
      else
        var_init_numeric[key] = var_init_numeric[key] and numeric
        var_init_strict[key] = var_init_strict[key] and strict
        var_init_number[key] = var_init_number[key] and number
        var_init_finite[key] = var_init_finite[key] and finite
        var_init_nonzero[key] = var_init_nonzero[key] and nonzero
        var_init_string[key] = var_init_string[key] and string_value
        var_init_nonnum_string[key] = var_init_nonnum_string[key] and nonnum_string
      end
      if target.is_stage then
        declared_globals[name] = true
        known_globals[name] = true
      else
        declared_locals[tname][name] = true
        known_locals[tname][name] = true
      end
    end

    for _, entry in ipairs(target.lists or {}) do
      local name = entry.lua_name or entry.name
      local key = (target.is_stage and 'global' or tname) .. '\1' .. name
      local items = entry.items or {}
      local numeric_state, number_state, finite_state
      local string_state, nonnum_string_state
      if #items == 0 then
        numeric_state, number_state, finite_state = 'empty', 'empty', 'empty'
        string_state = 'empty'
        nonnum_string_state = 'empty'
      else
        numeric_state, number_state, finite_state = nil, nil, nil
        if list_scan then
          numeric_state, number_state, finite_state = list_scan(items)
        end
        if numeric_state then
          string_state, nonnum_string_state = 'nonstring', 'nonstring'
        else
          string_state, nonnum_string_state = 'string', 'string'
          numeric_state, number_state, finite_state = 'numeric', 'number', 'finite'
          local inf, ninf = math.huge, -math.huge
          local seen_string
          local n = #items
          for i = 1, n do
            local item = items[i]
            local kind = type(item)
            if kind == 'number' then
              if string_state ~= 'nonstring' then
                string_state, nonnum_string_state = 'nonstring', 'nonstring'
              end
              if item ~= item or item == inf or item == ninf then
                finite_state = 'nonfinite'
              end
            elseif kind == 'string' then
              if seen_string == nil then seen_string = {} end
              if not seen_string[item] then
                seen_string[item] = true
                number_state = 'nonnumber'
                if nonnum_string_state ~= 'nonstring' and item ~= '' then
                  local first = string.byte(item, 1)
                  if (first >= 48 and first <= 57) or first == 73 or first == 43 or
                      first == 45 or first == 46 or first == 32 or
                      (first >= 9 and first <= 13) then
                    nonnum_string_state = 'nonstring'
                  end
                end
                if numeric_state ~= 'nonnumeric' or finite_state ~= 'nonfinite' then
                  local numeric_ok = string_numeric_cache[item]
                  local finite_ok
                  if numeric_ok ~= nil then
                    finite_ok = string_finite_cache[item]
                  else
                    local stripped = trim(item)
                    local number = js_number(item)
                    numeric_ok = stripped ~= '' and number ~= nil
                    if number ~= nil then
                      finite_ok = number == number and number ~= inf and number ~= ninf
                    else
                      finite_ok = stripped ~= 'Infinity' and stripped ~= '+Infinity' and
                        stripped ~= '-Infinity'
                    end
                    if string_cache_count < 4096 then
                      string_numeric_cache[item] = numeric_ok
                      string_finite_cache[item] = finite_ok
                      string_cache_count = string_cache_count + 1
                    end
                  end
                  if numeric_state ~= 'nonnumeric' and not numeric_ok then
                    numeric_state = 'nonnumeric'
                  end
                  if finite_state ~= 'nonfinite' and not finite_ok then
                    finite_state = 'nonfinite'
                  end
                end
              end
            else
              string_state, nonnum_string_state = 'nonstring', 'nonstring'
              numeric_state = 'nonnumeric'
              number_state = 'nonnumber'
              finite_state = 'nonfinite'
            end
            if numeric_state == 'nonnumeric' and number_state == 'nonnumber' and
                finite_state == 'nonfinite' and string_state == 'nonstring' and
                nonnum_string_state == 'nonstring' then
              break
            end
          end
        end
      end
      list_init_numeric[key] = merge_state(list_init_numeric[key], numeric_state,
                                           'numeric', 'nonnumeric')
      list_init_number[key] = merge_state(list_init_number[key], number_state,
                                          'number', 'nonnumber')
      list_init_finite[key] = merge_state(list_init_finite[key], finite_state,
                                          'finite', 'nonfinite')
      list_init_string[key] = merge_state(list_init_string[key], string_state,
                                          'string', 'nonstring')
      list_init_nonnum_string[key] = merge_state(list_init_nonnum_string[key],
                                                 nonnum_string_state, 'string', 'nonstring')
    end

    local found = {}
    for _, script in ipairs(parser.scripts or {}) do
      for _, statement in ipairs(script.body or {}) do collect_writes(statement, found, false) end
    end
    for _, procedure in ipairs(parser.procedures or {}) do
      for _, statement in ipairs(procedure.body or {}) do collect_writes(statement, found, false) end
    end
    for _, write in ipairs(found) do
      if write.list_name then
        local entry = { target = tname, expr = write.value }
        if write.list_owner == 'global' then
          local list = global_list_writes[write.list_name] or {}
          list[#list + 1] = entry
          global_list_writes[write.list_name] = list
        else
          local bucket = local_list_writes[tname]
          local list = bucket[write.list_name] or {}
          list[#list + 1] = entry
          bucket[write.list_name] = list
        end
      else
        local entry = { target = tname, expr = write.value, foreach = write.foreach,
                        list_expr = write.list_expr, count = write.count,
                        is_change = write.is_change }
        if write.owner == 'global' then
          known_globals[write.name] = true
          local list = global_var_writes[write.name] or {}
          list[#list + 1] = entry
          global_var_writes[write.name] = list
        else
          known_locals[tname][write.name] = true
          local bucket = local_var_writes[tname]
          local list = bucket[write.name] or {}
          list[#list + 1] = entry
          bucket[write.name] = list
        end
      end
    end

    local calls = {}
    for _, script in ipairs(parser.scripts or {}) do
      for _, statement in ipairs(script.body or {}) do collect_calls(statement, calls) end
    end
    for _, procedure in ipairs(parser.procedures or {}) do
      for _, statement in ipairs(procedure.body or {}) do collect_calls(statement, calls) end
    end
    for _, call in ipairs(calls) do
      local list = calls_by_proc[tname .. '\1' .. call.key]
      if list then list[#list + 1] = { args = call.args or {} } end
    end
    for _, procedure in ipairs(parser.procedures or {}) do
      local proc_calls = calls_by_proc[tname .. '\1' .. procedure.key] or {}
      procedure.call_count = #proc_calls
      for index, param in ipairs(procedure.params) do
        param.call_count = procedure.call_count
        param.single_nonletter = #proc_calls > 0
        if param.single_nonletter then
          for _, call in ipairs(proc_calls) do
            local arg = call.args[index]
            if not (type(arg) == 'table' and arg.k == 'lit' and
                type(arg.value) == 'string' and #arg.value == 1) then
              param.single_nonletter = false
              break
            end
            local byte = string.byte(arg.value)
            if (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122) then
              param.single_nonletter = false
              break
            end
          end
        end
      end
    end
  end

  local numeric_globals, strict_globals, number_globals = {}, {}, {}
  local numeric_locals, strict_locals, number_locals = {}, {}, {}
  local numeric_global_lists, number_global_lists = {}, {}
  local numeric_local_lists, number_local_lists = {}, {}
  for _, target in ipairs(targets) do
    local tname = target.name
    numeric_locals[tname] = {}
    strict_locals[tname] = {}
    number_locals[tname] = {}
    numeric_local_lists[tname] = {}
    number_local_lists[tname] = {}
  end

  for key, ok in pairs(var_init_numeric) do
    local owner, name = key:match('^(.-)\1(.*)$')
    if ok then
      if owner == 'global' then numeric_globals[name] = true
      else numeric_locals[owner][name] = true end
    end
  end
  for key, ok in pairs(var_init_strict) do
    local owner, name = key:match('^(.-)\1(.*)$')
    if ok then
      if owner == 'global' then strict_globals[name] = true
      else strict_locals[owner][name] = true end
    end
  end
  for key, ok in pairs(var_init_number) do
    local owner, name = key:match('^(.-)\1(.*)$')
    if ok then
      if owner == 'global' then number_globals[name] = true
      else number_locals[owner][name] = true end
    end
  end
  for name in pairs(global_var_writes) do
    if var_init_numeric['global\1' .. name] == nil then numeric_globals[name] = true end
  end
  for tname, bucket in pairs(local_var_writes) do
    for name in pairs(bucket) do
      if var_init_numeric[tname .. '\1' .. name] == nil then numeric_locals[tname][name] = true end
    end
  end
  for key, state in pairs(list_init_numeric) do
    local owner, name = key:match('^(.-)\1(.*)$')
    if state == 'numeric' then
      if owner == 'global' then numeric_global_lists[name] = true
      else numeric_local_lists[owner][name] = true end
    end
  end
  for key, state in pairs(list_init_number) do
    local owner, name = key:match('^(.-)\1(.*)$')
    if state == 'number' then
      if owner == 'global' then number_global_lists[name] = true
      else number_local_lists[owner][name] = true end
    end
  end
  for name in pairs(global_list_writes) do
    local state = list_init_numeric['global\1' .. name]
    if state == nil or state == 'empty' then numeric_global_lists[name] = true end
    local nstate = list_init_number['global\1' .. name]
    if nstate == nil or nstate == 'empty' then number_global_lists[name] = true end
  end
  for tname, bucket in pairs(local_list_writes) do
    for name in pairs(bucket) do
      local state = list_init_numeric[tname .. '\1' .. name]
      if state == nil or state == 'empty' then numeric_local_lists[tname][name] = true end
      local nstate = list_init_number[tname .. '\1' .. name]
      if nstate == nil or nstate == 'empty' then number_local_lists[tname][name] = true end
    end
  end

  S.NUMERIC_GLOBAL_LISTS = numeric_global_lists
  S.NUMERIC_LOCAL_LISTS = numeric_local_lists
  S.NUMBER_GLOBAL_LISTS = number_global_lists
  S.NUMBER_LOCAL_LISTS = number_local_lists

  local finite_globals, nonzero_globals = {}, {}
  local finite_locals, nonzero_locals = {}, {}
  local finite_global_lists, finite_local_lists = {}, {}
  for _, target in ipairs(targets) do
    local tname = target.name
    finite_locals[tname] = {}
    nonzero_locals[tname] = {}
    finite_local_lists[tname] = {}
  end
  for key, ok in pairs(var_init_finite) do
    local owner, name = key:match('^(.-)\1(.*)$')
    if ok then
      if owner == 'global' then finite_globals[name] = true
      else finite_locals[owner][name] = true end
    end
  end
  for key, ok in pairs(var_init_nonzero) do
    local owner, name = key:match('^(.-)\1(.*)$')
    if ok then
      if owner == 'global' then nonzero_globals[name] = true
      else nonzero_locals[owner][name] = true end
    end
  end
  for name in pairs(global_var_writes) do
    if var_init_finite['global\1' .. name] == nil then finite_globals[name] = true end
  end
  for tname, bucket in pairs(local_var_writes) do
    for name in pairs(bucket) do
      if var_init_finite[tname .. '\1' .. name] == nil then finite_locals[tname][name] = true end
    end
  end
  for key, state in pairs(list_init_finite) do
    local owner, name = key:match('^(.-)\1(.*)$')
    if state == 'finite' or state == 'empty' then
      if owner == 'global' then finite_global_lists[name] = true
      else finite_local_lists[owner][name] = true end
    end
  end
  for name in pairs(global_list_writes) do
    local state = list_init_finite['global\1' .. name]
    if state == nil or state == 'empty' then finite_global_lists[name] = true end
  end
  for tname, bucket in pairs(local_list_writes) do
    for name in pairs(bucket) do
      local state = list_init_finite[tname .. '\1' .. name]
      if state == nil or state == 'empty' then finite_local_lists[tname][name] = true end
    end
  end
  local init_finite_local_lists = {}
  for _, target in ipairs(targets) do init_finite_local_lists[target.name] = {} end
  for tname, bucket in pairs(local_list_writes) do
    for name in pairs(bucket) do
      local state = list_init_finite[tname .. '\1' .. name]
      if state == nil or state == 'finite' or state == 'empty' then
        init_finite_local_lists[tname][name] = true
      end
    end
  end
  emit_util.init_finite_local_lists = init_finite_local_lists
  emit_util.finite_globals = finite_globals
  emit_util.finite_locals = finite_locals
  emit_util.finite_global_lists = finite_global_lists
  emit_util.finite_local_lists = finite_local_lists
  emit_util.nonzero_globals = nonzero_globals
  emit_util.nonzero_locals = nonzero_locals

  local string_globals, string_locals = {}, {}
  local string_global_lists, string_local_lists = {}, {}
  for _, target in ipairs(targets) do
    string_locals[target.name] = {}
    string_local_lists[target.name] = {}
  end
  for key, ok in pairs(var_init_string) do
    if ok then
      local owner, name = key:match('^(.-)\1(.*)$')
      if owner == 'global' then string_globals[name] = true
      else string_locals[owner][name] = true end
    end
  end
  for key, state in pairs(list_init_string) do
    if state == 'string' or state == 'empty' then
      local owner, name = key:match('^(.-)\1(.*)$')
      if owner == 'global' then string_global_lists[name] = true
      else string_local_lists[owner][name] = true end
    end
  end
  for name in pairs(global_list_writes) do
    local state = list_init_string['global\1' .. name]
    if state == nil or state == 'empty' then string_global_lists[name] = true end
  end
  for tname, bucket in pairs(local_list_writes) do
    for name in pairs(bucket) do
      local state = list_init_string[tname .. '\1' .. name]
      if state == nil or state == 'empty' then string_local_lists[tname][name] = true end
    end
  end
  emit_util.string_globals = string_globals
  emit_util.string_locals = string_locals
  emit_util.string_global_lists = string_global_lists
  emit_util.string_local_lists = string_local_lists

  local nonnum_string_globals, nonnum_string_locals = {}, {}
  local nonnum_string_global_lists, nonnum_string_local_lists = {}, {}
  for _, target in ipairs(targets) do
    nonnum_string_locals[target.name] = {}
    nonnum_string_local_lists[target.name] = {}
  end
  for key, ok in pairs(var_init_nonnum_string) do
    if ok then
      local owner, name = key:match('^(.-)\1(.*)$')
      if owner == 'global' then nonnum_string_globals[name] = true
      else nonnum_string_locals[owner][name] = true end
    end
  end
  for key, state in pairs(list_init_nonnum_string) do
    if state == 'string' or state == 'empty' then
      local owner, name = key:match('^(.-)\1(.*)$')
      if owner == 'global' then nonnum_string_global_lists[name] = true
      else nonnum_string_local_lists[owner][name] = true end
    end
  end
  for name in pairs(global_list_writes) do
    local state = list_init_nonnum_string['global\1' .. name]
    if state == nil or state == 'empty' then nonnum_string_global_lists[name] = true end
  end
  for tname, bucket in pairs(local_list_writes) do
    for name in pairs(bucket) do
      local state = list_init_nonnum_string[tname .. '\1' .. name]
      if state == nil or state == 'empty' then nonnum_string_local_lists[tname][name] = true end
    end
  end
  emit_util.nonnum_string_globals = nonnum_string_globals
  emit_util.nonnum_string_locals = nonnum_string_locals
  emit_util.nonnum_string_global_lists = nonnum_string_global_lists
  emit_util.nonnum_string_local_lists = nonnum_string_local_lists

  local active_target = nil
  local function activate_target(target_name)
    if active_target == target_name then return end
    active_target = target_name
    S.ACTIVE_LOCAL_LISTS = numeric_local_lists[target_name] or {}
    S.ACTIVE_LOCAL_NUMBER_LISTS = number_local_lists[target_name] or {}
    emit_util.active_finite_lists = finite_local_lists[target_name] or {}
    emit_util.active_numeric_locals = numeric_locals[target_name] or {}
    emit_util.numeric_globals = numeric_globals
    emit_util.active_string_lists = string_local_lists[target_name] or {}
    emit_util.active_string_locals = string_locals[target_name] or {}
    emit_util.active_nonnum_string_lists = nonnum_string_local_lists[target_name] or {}
    emit_util.active_nonnum_string_locals = nonnum_string_locals[target_name] or {}
  end

  local function entry_is_numeric(entry, target_name, strict)
    if active_target ~= target_name then activate_target(target_name) end
    if entry.is_change then return true end
    if entry.foreach then
      if entry.count then return true end
      if entry.list_expr then
        return list_is_numeric(entry.list_expr.owner, entry.list_expr.name)
      end
      return false
    end
    return expr_is_numeric_value(entry.expr, numeric_locals[target_name] or {}, numeric_globals,
                                 strict_locals[target_name] or {}, strict_globals, strict)
  end

  local function entry_is_number(entry, target_name)
    if active_target ~= target_name then activate_target(target_name) end
    if entry.is_change then return true end
    if entry.foreach then
      if entry.count then return true end
      if entry.list_expr then
        return list_is_number(entry.list_expr.owner, entry.list_expr.name)
      end
      return false
    end
    return expr_is_number_value(entry.expr, numeric_locals[target_name] or {}, numeric_globals,
                                strict_locals[target_name] or {}, strict_globals,
                                number_locals[target_name] or {}, number_globals)
  end

  local function entry_is_finite(entry, target_name, for_list)
    if active_target ~= target_name then activate_target(target_name) end
    if entry.foreach then
      if entry.count then return true end
      if entry.list_expr then
        return list_is_finite(entry.list_expr.owner, entry.list_expr.name)
      end
      return false
    end
    if for_list then
      return expr_is_cast_safe(entry.expr, finite_locals[target_name] or {}, finite_globals,
        nonzero_locals[target_name] or {}, nonzero_globals)
    end
    return expr_is_finite(entry.expr, finite_locals[target_name] or {}, finite_globals,
      nonzero_locals[target_name] or {}, nonzero_globals)
  end

  local function entry_is_string(entry, target_name)
    if active_target ~= target_name then activate_target(target_name) end
    if entry.is_change then return false end
    if entry.foreach then
      if entry.count then return false end
      if entry.list_expr then
        return list_is_string(entry.list_expr.owner, entry.list_expr.name)
      end
      return false
    end
    return expr_is_string(entry.expr, nil)
  end

  local function entry_is_non_numeric_string(entry, target_name)
    if active_target ~= target_name then activate_target(target_name) end
    if entry.is_change then return false end
    if entry.foreach then
      if entry.count then return false end
      if entry.list_expr then
        return list_is_non_numeric_string(entry.list_expr.owner, entry.list_expr.name)
      end
      return false
    end
    return expr_is_non_numeric_string(entry.expr, nil)
  end

  local function entry_is_nonzero(entry, target_name)
    if entry.is_change then return false end
    if entry.foreach then
      if entry.count then return true end
      return false
    end
    return expr_is_nonzero(entry.expr, nonzero_locals[target_name] or {}, nonzero_globals)
  end

  local changed = true
  while changed do
    changed = false
    for _, target in ipairs(targets) do
      local tname = target.name
      for name, entries in pairs(local_var_writes[tname]) do
        if numeric_locals[tname][name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_numeric(entry, tname, false) then ok = false break end
          end
          if not ok then numeric_locals[tname][name] = nil; changed = true end
        end
        if strict_locals[tname][name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_numeric(entry, tname, true) then ok = false break end
          end
          if not ok then strict_locals[tname][name] = nil; changed = true end
        end
        if number_locals[tname][name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_number(entry, tname) then ok = false break end
          end
          if not ok then number_locals[tname][name] = nil; changed = true end
        end
        if finite_locals[tname][name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_finite(entry, tname) then ok = false break end
          end
          if not ok then finite_locals[tname][name] = nil; changed = true end
        end
        if string_locals[tname][name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_string(entry, tname) then ok = false break end
          end
          if not ok then string_locals[tname][name] = nil; changed = true end
        end
        if nonnum_string_locals[tname][name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_non_numeric_string(entry, tname) then ok = false break end
          end
          if not ok then nonnum_string_locals[tname][name] = nil; changed = true end
        end
        if nonzero_locals[tname][name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_nonzero(entry, tname) then ok = false break end
          end
          if not ok then nonzero_locals[tname][name] = nil; changed = true end
        end
      end
    end
    for name, entries in pairs(global_var_writes) do
      if numeric_globals[name] then
        local ok = true
        for _, entry in ipairs(entries) do
          if not entry_is_numeric(entry, entry.target, false) then ok = false break end
        end
        if not ok then numeric_globals[name] = nil; changed = true end
      end
      if strict_globals[name] then
        local ok = true
        for _, entry in ipairs(entries) do
          if not entry_is_numeric(entry, entry.target, true) then ok = false break end
        end
        if not ok then strict_globals[name] = nil; changed = true end
      end
      if number_globals[name] then
        local ok = true
        for _, entry in ipairs(entries) do
          if not entry_is_number(entry, entry.target) then ok = false break end
        end
        if not ok then number_globals[name] = nil; changed = true end
      end
      if finite_globals[name] then
        local ok = true
        for _, entry in ipairs(entries) do
          if not entry_is_finite(entry, entry.target) then ok = false break end
        end
        if not ok then finite_globals[name] = nil; changed = true end
      end
      if string_globals[name] then
        local ok = true
        for _, entry in ipairs(entries) do
          if not entry_is_string(entry, entry.target) then ok = false break end
        end
        if not ok then string_globals[name] = nil; changed = true end
      end
      if nonnum_string_globals[name] then
        local ok = true
        for _, entry in ipairs(entries) do
          if not entry_is_non_numeric_string(entry, entry.target) then ok = false break end
        end
        if not ok then nonnum_string_globals[name] = nil; changed = true end
      end
      if nonzero_globals[name] then
        local ok = true
        for _, entry in ipairs(entries) do
          if not entry_is_nonzero(entry, entry.target) then ok = false break end
        end
        if not ok then nonzero_globals[name] = nil; changed = true end
      end
    end
    for _, target in ipairs(targets) do
      local tname = target.name
      for name, entries in pairs(local_list_writes[tname]) do
        if numeric_local_lists[tname][name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_numeric(entry, tname, true) then ok = false break end
          end
          if not ok then numeric_local_lists[tname][name] = nil; changed = true end
        end
        if number_local_lists[tname][name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_number(entry, tname) then ok = false break end
          end
          if not ok then number_local_lists[tname][name] = nil; changed = true end
        end
        if number_local_lists[tname][name] and not numeric_local_lists[tname][name] then
          number_local_lists[tname][name] = nil; changed = true
        end
        if finite_local_lists[tname][name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_finite(entry, tname, true) then ok = false break end
          end
          if not ok then finite_local_lists[tname][name] = nil; changed = true end
        end
        if string_local_lists[tname][name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_string(entry, tname) then ok = false break end
          end
          if not ok then string_local_lists[tname][name] = nil; changed = true end
        end
        if nonnum_string_local_lists[tname][name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_non_numeric_string(entry, tname) then ok = false break end
          end
          if not ok then nonnum_string_local_lists[tname][name] = nil; changed = true end
        end
      end
    end
    for name, entries in pairs(global_list_writes) do
      if numeric_global_lists[name] then
        local ok = true
        for _, entry in ipairs(entries) do
          if not entry_is_numeric(entry, entry.target, true) then ok = false break end
        end
        if not ok then numeric_global_lists[name] = nil; changed = true end
      end
      if number_global_lists[name] then
        local ok = true
        for _, entry in ipairs(entries) do
          if not entry_is_number(entry, entry.target) then ok = false break end
        end
        if not ok then number_global_lists[name] = nil; changed = true end
      end
      if number_global_lists[name] and not numeric_global_lists[name] then
        number_global_lists[name] = nil; changed = true
      end
      if finite_global_lists[name] then
        local ok = true
        for _, entry in ipairs(entries) do
          if not entry_is_finite(entry, entry.target, true) then ok = false break end
        end
        if not ok then finite_global_lists[name] = nil; changed = true end
      end
      if string_global_lists[name] then
        local ok = true
        for _, entry in ipairs(entries) do
          if not entry_is_string(entry, entry.target) then ok = false break end
        end
        if not ok then string_global_lists[name] = nil; changed = true end
      end
      if nonnum_string_global_lists[name] then
        local ok = true
        for _, entry in ipairs(entries) do
          if not entry_is_non_numeric_string(entry, entry.target) then ok = false break end
        end
        if not ok then nonnum_string_global_lists[name] = nil; changed = true end
      end
    end
    for _, target in ipairs(targets) do
      local tname = target.name
      activate_target(tname)
      for _, procedure in ipairs(target.parser.procedures or {}) do
        local call_list = calls_by_proc[tname .. '\1' .. procedure.key] or {}
        for index, param in ipairs(procedure.params) do
          if param.numeric then
            local ok = true
            for _, call in ipairs(call_list) do
              local arg = call.args[index]
              if not arg or not arg_can_be_number(arg, param,
                  numeric_locals[tname], numeric_globals,
                  strict_locals[tname], strict_globals,
                  number_locals[tname], number_globals,
                  known_locals[tname], known_globals) then
                ok = false
                break
              end
            end
            if not ok then param.numeric = false; changed = true end
          end
          if not param.numeric and param.nan_free then
            param.nan_free = false
            changed = true
          end
          if param.nan_free then
            local ok = true
            for _, call in ipairs(call_list) do
              local arg = call.args[index]
              if not arg or not expr_is_nan_free(arg,
                  finite_locals[tname] or {}, finite_globals,
                  nonzero_locals[tname] or {}, nonzero_globals) then
                ok = false
                break
              end
            end
            if not ok then param.nan_free = false; changed = true end
          end
          if param.number_value then
            if not param.numeric then
              param.number_value = false; changed = true
            else
              local ok = true
              for _, call in ipairs(call_list) do
                local arg = call.args[index]
                if not arg or not arg_is_number_value(arg, param,
                    numeric_locals[tname], numeric_globals,
                    strict_locals[tname], strict_globals,
                    number_locals[tname], number_globals) then
                  ok = false
                  break
                end
              end
              if not ok then param.number_value = false; changed = true end
            end
          end
          if param.finite then
            local ok = true
            for _, call in ipairs(call_list) do
              local arg = call.args[index]
              if not arg or not expr_is_finite(arg,
                  finite_locals[tname] or {}, finite_globals,
                  nonzero_locals[tname] or {}, nonzero_globals) then
                ok = false
                break
              end
            end
            if not ok then param.finite = false; changed = true end
          end
          if param.string_value then
            if param.numeric then
              param.string_value = false; changed = true
            else
              local ok = true
              for _, call in ipairs(call_list) do
                local arg = call.args[index]
                if not arg or not expr_is_string(arg, nil) then
                  ok = false
                  break
                end
              end
              if not ok then param.string_value = false; changed = true end
            end
          end
          if param.nonnum_string then
            if param.numeric or not param.string_value then
              param.nonnum_string = false; changed = true
            else
              local ok = true
              for _, call in ipairs(call_list) do
                local arg = call.args[index]
                if not arg or not expr_is_non_numeric_string(arg, nil) then
                  ok = false
                  break
                end
              end
              if not ok then param.nonnum_string = false; changed = true end
            end
          end
          if param.nonzero then
            local ok = true
            for _, call in ipairs(call_list) do
              local arg = call.args[index]
              if not arg or not expr_is_nonzero(arg,
                  nonzero_locals[tname] or {}, nonzero_globals) then
                ok = false
                break
              end
            end
            if not ok then param.nonzero = false; changed = true end
          end
        end
      end
    end
  end

  local nan_free_global_lists, nan_free_local_lists = emit_util.compute_nan_free_lists({
    targets = targets, local_list_writes = local_list_writes,
    global_list_writes = global_list_writes,
    numeric_local_lists = numeric_local_lists, numeric_global_lists = numeric_global_lists,
    finite_locals = finite_locals, finite_globals = finite_globals,
    nonzero_locals = nonzero_locals, nonzero_globals = nonzero_globals,
    list_init_finite = list_init_finite,
  })
  emit_util.nan_free_global_lists = nan_free_global_lists
  emit_util.nan_free_local_lists = nan_free_local_lists

  -- The index-range pass needs the settled numeric/list classification (it
  -- bounds indexes by list lengths).  It can also prove list items finite from
  -- the write sites the project-wide pass left open, so its finite set joins
  -- the published one.
  active_target = nil
  for _, target in ipairs(targets) do
    local finite = ranges.analyze(target)
    local bucket = finite_local_lists[target.name]
    if bucket and finite then
      for name in pairs(finite) do bucket[name] = true end
    end
  end

  for _, target in ipairs(targets) do
    local procs_by_key = {}
    for _, procedure in ipairs(target.parser.procedures or {}) do
      procs_by_key[procedure.key] = procedure
    end
    for _, procedure in ipairs(target.parser.procedures or {}) do
      count_param_coercions(procedure, procs_by_key)
      local used = {}
      for _, param in ipairs(procedure.params) do used[param.lua_name] = true end
      local counter = 0
      for _, param in ipairs(procedure.params) do
        if (not param.numeric or not param.nan_free) and (param.coerce_uses or 0) >= 2 then
          if not param.raw_used and not param.compared then
            param.hoist_name = param.lua_name
            param.hoist_overwrite = true
          else
            local base = param.lua_name .. '_num'
            local name = base
            local suffix = 2
            while used[name] do
              name = base .. '_' .. suffix
              suffix = suffix + 1
            end
            used[name] = true
            param.hoist_name = name
            param.hoist_overwrite = false
          end
        end
      end
    end
  end

  S.ACTIVE_LOCAL_LISTS = {}
  S.ACTIVE_LOCAL_NUMBER_LISTS = {}
  CLASS.number = number_locals
  CLASS.strict = strict_locals
  CLASS.global_number = number_globals
  CLASS.global_strict = strict_globals
  -- A `for each` block stores its loop variable through the canonical table,
  -- so those variables are never numeric-shadow-only whatever else they do.
  CLASS.foreach_writes = {}
  for tname, bucket in pairs(local_var_writes) do
    local names = {}
    for name, entries in pairs(bucket) do
      for _, entry in ipairs(entries) do
        if entry.foreach then names[name] = true break end
      end
    end
    CLASS.foreach_writes[tname] = names
  end
  emit_util.active_finite_lists = {}
  return numeric_locals, numeric_globals
end

M.classify_project = classify_project

return M
