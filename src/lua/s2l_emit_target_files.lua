-- Broadcast/target scalar/asset emission, per-target module assembly, and
-- project file emission.

local S = require("s2l_state")
local CLASS = S.CLASS
local emit_util = S.emit_util
local SCRIPT_LINE_CAP = S.SCRIPT_LINE_CAP
local util = require("s2l_util")
local lua_number = util.lua_number
local lua_string = util.lua_string
local pad = util.pad
local unique_filename = util.unique_filename
local project = require("s2l_project")
local project_name = project.project_name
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
local infer = require("s2l_infer").infer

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

local function emit_target_scalars(target, depth)
  local p = pad(depth)
  local lines = {}
  if target.is_stage then
    lines[#lines + 1] = p .. 'current_costume = ' .. lua_number(target.current_costume) .. ','
    lines[#lines + 1] = p .. 'volume = ' .. lua_number(target.volume) .. ','
    lines[#lines + 1] = p .. 'tempo = ' .. lua_number(target.tempo) .. ','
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
  for _, line in ipairs(emit_numeric_only(CLASS.active_no_raw, depth)) do
    lines[#lines + 1] = line
  end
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

-- `field = require("a")` for one module, `field = scratch.<helper>{...}` for
-- several, `field = {}` for none.
local function require_field(field, helper, names, depth)
  local p = pad(depth)
  if #names == 0 then return { p .. field .. ' = {},' } end
  if #names == 1 then return { p .. field .. ' = require("' .. names[1] .. '"),' } end
  local lines = { p .. field .. ' = scratch.' .. helper .. '{' }
  for _, name in ipairs(names) do lines[#lines + 1] = p .. '  "' .. name .. '",' end
  lines[#lines + 1] = p .. '},'
  return lines
end

local function append(target, lines)
  for _, line in ipairs(lines) do target[#target + 1] = line end
end

local function leading_indent(line)
  return #(line:match('^ *') or '')
end

local function scan_receiver_tables(line, receiver)
  local used = {}
  local i, n = 1, #line
  local quote = nil
  while i <= n do
    local c = line:sub(i, i)
    if quote then
      if c == '\\' then i = i + 2
      elseif c == quote then quote = nil; i = i + 1
      else i = i + 1 end
    elseif c == '-' and line:sub(i + 1, i + 1) == '-' then
      break
    elseif c == '"' or c == "'" then
      quote = c; i = i + 1
    elseif c:match('[A-Za-z_]') then
      local j = i + 1
      while j <= n and line:sub(j, j):match('[A-Za-z0-9_]') do j = j + 1 end
      local word = line:sub(i, j - 1)
      local prev = i > 1 and line:sub(i - 1, i - 1) or ''
      if word == receiver and prev ~= '.' and not prev:match('[A-Za-z0-9_]') then
        local field = line:sub(j):match('^%.([A-Za-z_][A-Za-z0-9_]*)')
        if field == 'vars' or field == 'n' or field == 'lists' then
          used[field] = true
        end
      end
      i = j
    else
      i = i + 1
    end
  end
  return used
end

local function replace_receiver_tables(line, receiver, aliases)
  local out = {}
  local i, n = 1, #line
  local quote = nil
  while i <= n do
    local c = line:sub(i, i)
    if quote then
      out[#out + 1] = c
      if c == '\\' then
        out[#out + 1] = line:sub(i + 1, i + 1)
        i = i + 2
      elseif c == quote then
        quote = nil; i = i + 1
      else
        i = i + 1
      end
    elseif c == '-' and line:sub(i + 1, i + 1) == '-' then
      out[#out + 1] = line:sub(i)
      break
    elseif c == '"' or c == "'" then
      quote = c; out[#out + 1] = c; i = i + 1
    elseif c:match('[A-Za-z_]') then
      local j = i + 1
      while j <= n and line:sub(j, j):match('[A-Za-z0-9_]') do j = j + 1 end
      local word = line:sub(i, j - 1)
      local prev = i > 1 and line:sub(i - 1, i - 1) or ''
      if word == receiver and prev ~= '.' and not prev:match('[A-Za-z0-9_]') then
        local rest = line:sub(j)
        local field, after = rest:match('^%.([A-Za-z_][A-Za-z0-9_]*)()')
        if field and aliases[field] then
          out[#out + 1] = aliases[field]
          i = j + after - 1
        else
          out[#out + 1] = word
          i = j
        end
      else
        out[#out + 1] = word
        i = j
      end
    else
      out[#out + 1] = c
      i = i + 1
    end
  end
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
    local code = line:gsub('%-%-.*$', '')
    local local_part = code:match('^%s*local%s+([^=]+)')
    if local_part then add(local_part) end
    local loop_var = code:match('^%s*for%s+([A-Za-z_][A-Za-z0-9_]*)')
    if loop_var then names[loop_var] = true end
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
    if not line:match('^%s*%-%-') and
        (line:match('^%s*local function%s+[A-Za-z_][A-Za-z0-9_]*%s*%(') or
         line:match('^%s*body%s*=%s*function%s*%(') or
         line:match('^%s*scratch%.[A-Za-z_][A-Za-z0-9_]*%s*%(')) then
      receiver = line:match('function[^%(]*%(%s*([A-Za-z_][A-Za-z0-9_]*)')
    end
    if receiver == 'self' or receiver == 'stage' then
      local header_indent = leading_indent(line)
      local body = {}
      local j = i + 1
      while j <= #lines do
        local candidate = lines[j]
        if leading_indent(candidate) <= header_indent and
            candidate:match('^%s*end[%),]*%s*$') then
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
        local aliases, alias_names = {}, {}
        local decl_names, decl_values = {}, {}
        for _, field in ipairs({ 'vars', 'n', 'lists' }) do
          if used[field] then
            local alias = choose_alias(field, names, alias_names)
            aliases[field] = alias
            decl_names[#decl_names + 1] = alias
            decl_values[#decl_values + 1] = receiver .. '.' .. field
          end
        end
        out[#out + 1] = line
        out[#out + 1] = string.rep(' ', header_indent + 2) .. 'local ' ..
          table.concat(decl_names, ', ') .. ' = ' .. table.concat(decl_values, ', ')
        for _, body_line in ipairs(body) do
          out[#out + 1] = replace_receiver_tables(body_line, receiver, aliases)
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

local function emit_target_files(target, module_path, numeric_locals, numeric_globals)
  local parser = target.parser
  local direct_reassigned, procedure_callees = {}, {}
  for _, procedure in ipairs(parser.procedures or {}) do
    local reassigned, callees = {}, {}
    local function scan(node)
      if type(node) ~= 'table' then return end
      local k = node.k
      if (k == 'call' or k == 'tcall') and node.name == 'list_delete_all' then
        local list_node = (node.args or {})[1]
        if type(list_node) == 'table' and list_node.k == 'list' and list_node.owner == 'local' then
          reassigned['local\1' .. list_node.name] = true
        end
      end
      if k == 'callproc' and type(node.key) == 'string' then callees[node.key] = true end
      if k == 'method' and type(node.name) == 'string' then callees[node.name] = true end
      for key, value in pairs(node) do
        if key ~= 'k' and type(value) == 'table' then scan(value) end
      end
    end
    for _, statement in ipairs(procedure.body or {}) do scan(statement) end
    direct_reassigned[procedure.key] = reassigned
    procedure_callees[procedure.key] = callees
  end
  local reachable_reassigned = {}
  for key in pairs(direct_reassigned) do
    local result, seen, queue = {}, { [key] = true }, { key }
    local index = 1
    while index <= #queue do
      local current = queue[index]
      index = index + 1
      for name in pairs(direct_reassigned[current] or {}) do result[name] = true end
      for callee in pairs(procedure_callees[current] or {}) do
        if not seen[callee] then
          seen[callee] = true
          queue[#queue + 1] = callee
        end
      end
    end
    reachable_reassigned[key] = result
  end
  emit_util.active_reassigned_lists_by_proc = reachable_reassigned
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
    used_names = emit_util.reserve_header_names({ self = true, stage = true, scratch = true }),
    escape = CLASS.escape_active,
  }
  S.ACTIVE_LOCAL_LISTS = S.NUMERIC_LOCAL_LISTS[target.name] or {}
  S.ACTIVE_LOCAL_NUMBER_LISTS = S.NUMBER_LOCAL_LISTS[target.name] or {}
  CLASS.active_number = CLASS.number[target.name] or {}
  CLASS.active_strict = CLASS.strict[target.name] or {}
  CLASS.active_no_raw = CLASS.no_raw[target.name] or {}
  emit_util.active_finite_locals = (emit_util.finite_locals or {})[target.name] or {}
  emit_util.active_finite_lists = (emit_util.finite_local_lists or {})[target.name] or {}
  emit_util.active_nonzero_locals = (emit_util.nonzero_locals or {})[target.name] or {}
  emit_util.active_numeric_locals = numeric_locals or {}
  emit_util.numeric_globals = numeric_globals or {}
  local prefix = module_name(module_path)
  local files = {}
  local function add(path, lines)
    files[#files + 1] = { path = path, lines = alias_receiver_tables(lines) }
  end

  local scalars = emit_target_scalars(target, 1)
  local assets = emit_target_assets(target, 1)
  local variables = emit_variables(target.variables, 1)
  local variable_alias_lines = {}
  local has_renamed_variables = false
  for _, variable in ipairs(target.variables or {}) do
    if variable.lua_name ~= variable.name then
      has_renamed_variables = true
      break
    end
  end
  if has_renamed_variables then
    local alias_entries = {}
    for _, variable in ipairs(target.variables) do
      if variable.lua_name ~= variable.name then
        alias_entries[#alias_entries + 1] = '[' .. lua_string(variable.lua_name) .. '] = ' ..
          lua_string(variable.name)
      end
    end
    variable_alias_lines[#variable_alias_lines + 1] = pad(1) .. 'variable_names = { ' ..
      table.concat(alias_entries, ', ') .. ' },'
    local ordered = {}
    for _, variable in ipairs(target.variables) do ordered[#ordered + 1] = variable end
    table.sort(ordered, function(a, b) return tostring(a.id) < tostring(b.id) end)
    local order_entries = {}
    for _, variable in ipairs(ordered) do
      order_entries[#order_entries + 1] = lua_string(variable.lua_name)
    end
    variable_alias_lines[#variable_alias_lines + 1] = pad(1) .. 'variable_order = { ' ..
      table.concat(order_entries, ', ') .. ' },'
  end
  local lists = emit_lists(target.lists, 1)
  local prelude = {}
  ctx.prelude = prelude
  infer.mark_effective_warp(parser.procedures, parser.scripts)
  local procedures = emit_procedures(parser.procedures, 1, numeric_locals, numeric_globals, prelude)
  local scripts = emit_util.emit_scripts(parser.scripts, 1, ctx)
  ctx.prelude = nil

  local inline = {}
  append(inline, scalars)
  append(inline, assets)
  append(inline, variables)
  append(inline, variable_alias_lines)
  append(inline, lists)
  append(inline, procedures)
  append(inline, scripts)
  local workspace_lines = emit_util.comment_list_lines(parser.workspace_comments, 0)
  if 4 + #inline + #prelude + #workspace_lines + 2 <= SCRIPT_LINE_CAP then
    local lines = emit_util.header_lines()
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

  -- Procedures: one module, or several merged by the runtime when one is not
  -- enough.
  local procedure_names = {}
  local used_stems = {}
  local packed_procedures = pack_groups(emit_procedure_groups(parser.procedures, 1,
                                        numeric_locals, numeric_globals),
                                        SCRIPT_LINE_CAP - 5)
  for index, packed in ipairs(packed_procedures) do
    local base = #packed_procedures == 1 and 'procedures' or ('procedures_' .. index)
    local stem = unique_filename(base, used_stems)
    add(module_path .. '/' .. stem .. '.lua', module_lines(packed.lines, packed.prelude))
    procedure_names[#procedure_names + 1] = prefix .. '.' .. stem
  end

  -- Scripts: one module per hat group, split further when a group is too big.
  local script_names = {}
  for _, group in ipairs(group_scripts(parser.scripts)) do
    local packed, names = pack_scripts(group.scripts, SCRIPT_LINE_CAP - 5, ctx,
                                       module_path, prefix, used_stems, group.name)
    for _, file in ipairs(packed) do add(file.path, file.lines) end
    for _, name in ipairs(names) do script_names[#script_names + 1] = name end
  end

  local header = {}
  append(header, scalars)
  append(header, assets)
  append(header, variables)
  append(header, variable_alias_lines)
  append(header, lists)
  local refs = {}
  append(refs, require_field('procedures', 'merge', procedure_names, 1))
  append(refs, require_field('scripts', 'scripts', script_names, 1))

  -- Variables and lists only move out when the metadata alone would not fit.
  -- They are keyed tables, so several modules merge through `scratch.merge`.
  if 4 + #header + #refs + #workspace_lines + 1 > SCRIPT_LINE_CAP then
    local variable_names = {}
    local packed_variables = pack_groups(variable_groups(target.variables, 1),
                                         SCRIPT_LINE_CAP - 5)
    for index, packed in ipairs(packed_variables) do
      local base = #packed_variables == 1 and 'variables' or ('variables_' .. index)
      local stem = unique_filename(base, used_stems)
      add(module_path .. '/' .. stem .. '.lua', module_lines(packed.lines, packed.prelude))
      variable_names[#variable_names + 1] = prefix .. '.' .. stem
    end
    local list_names = {}
    local packed_lists = pack_groups(list_groups(target.lists, 1), SCRIPT_LINE_CAP - 5)
    for index, packed in ipairs(packed_lists) do
      local base = #packed_lists == 1 and 'lists' or ('lists_' .. index)
      local stem = unique_filename(base, used_stems)
      add(module_path .. '/' .. stem .. '.lua', module_lines(packed.lines, packed.prelude))
      list_names[#list_names + 1] = prefix .. '.' .. stem
    end
    header = {}
    append(header, scalars)
    append(header, assets)
    append(header, variable_alias_lines)
    append(header, require_field('variables', 'merge', variable_names, 1))
    append(header, require_field('lists', 'merge', list_names, 1))
  end

  local lines = emit_util.header_lines()
  for _, line in ipairs(workspace_lines) do
    lines[#lines + 1] = line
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
    'local scratch = require("scratch")',
    '',
    'return scratch.project{',
    '  name = ' .. lua_string(project_name()) .. ',',
    '  fps = ' .. lua_number(S2L_FPS or 30) .. ',',
  }
  for _, line in ipairs(emit_broadcasts(broadcasts, 1)) do lines[#lines + 1] = line end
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

-- Every sprite that a `create clone of` block can duplicate. A clone inherits
-- its parent's variables, so the canonical value of a sprite-local variable has
-- to be current before the clone is made: those sprites keep writing it.
CLASS.cloneable_targets = function(targets)
  local cloned, dynamic = {}, false
  local function visit(node, holder)
    if type(node) ~= 'table' then return end
    if node.k == 'method' and node.name == 'create_clone' then
      local option = (node.args or {})[1]
      local text = type(option) == 'table' and option.k == 'lit' and option.value
      if type(text) ~= 'string' then
        dynamic = true
      elseif text == '_myself_' then
        cloned[holder.name] = true
      else
        cloned[text] = true
      end
    end
    for key, value in pairs(node) do
      if key ~= 'comments' and type(value) == 'table' then visit(value, holder) end
    end
  end
  for _, target in ipairs(targets) do
    visit(target.parser.scripts, target)
    visit(target.parser.procedures, target)
  end
  return function(name) return dynamic or cloned[name] == true end
end

-- Which sprite-local variables can be written through their numeric shadow
-- alone. Two conditions, both conservative: the variable is one whose every
-- write is a real Lua number (CLASS.number), and no read of it anywhere in the
-- target reaches the canonical value. The second is answered by the emitter
-- itself -- a discovery pass over the same output records every raw and string
-- read -- so a read path added later keeps the canonical store without this
-- analysis having to know about it.
CLASS.discover_numeric_only = function(targets, locals_by_target, numeric_globals)
  local is_cloned = CLASS.cloneable_targets(targets)
  for _, target in ipairs(targets) do
    local escape = {}
    CLASS.escape[target.name] = escape
    CLASS.escape_active = escape
    CLASS.active_no_raw = {}
    emit_target_files(target, 'sprites/' .. target.module,
                      locals_by_target[target.name] or {}, numeric_globals)
    local numbers = CLASS.number[target.name] or {}
    local foreach = CLASS.foreach_writes[target.name] or {}
    local keep = {}
    if not target.is_stage and not is_cloned(target.name) then
      for name in pairs(numbers) do
        if not escape[name] and not foreach[name] then keep[name] = true end
      end
    end
    CLASS.no_raw[target.name] = keep
  end
  CLASS.escape_active = nil
end

M.emit_target_files = emit_target_files
M.emit_project = emit_project
M.discover_numeric_only = CLASS.discover_numeric_only

return M
