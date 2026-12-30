-- C-hosted Scratch .sb3 -> canonical Lua decompiler.
-- The host supplies S2L_PROJECT (cJSON-converted project.json), S2L_ASSETS,
-- s2l_order (JSON object key order), output options and s2l.write_file.

local translator = S2L_TRANSLATOR or "src/lua/s2l.lua"
local dir = translator:match("^(.*[/\\])") or ""
package.path = dir .. "?.lua;" .. package.path

local S = require("s2l_state")
local util = require("s2l_util")
local ast = require("s2l_ast")
local project = require("s2l_project")
local emit_target = require("s2l_emit_target")
local types = require("s2l_types")
local emit_cache = require("s2l_emit_cache")
local fold = require("s2l_fold")
local emit_expr = require("s2l_emit_expr")
local infer = require("s2l_infer").infer
local classify = require("s2l_classify")
local emit_stmt = require("s2l_emit_stmt")
local emit_script = require("s2l_emit_script")
local emit_compact = require("s2l_emit_compact")
local parser_tables = require("s2l_parser_tables")
local parser = require("s2l_parser")
local target_files = require("s2l_emit_target_files")
local helper_defs = require("s2l_helper_defs")
local range_analysis = require("s2l_ranges")

local OUT = S.OUT
local PROJECT = S.PROJECT
local SCRIPT_LINE_CAP = S.SCRIPT_LINE_CAP
local data_files = emit_target.data_files
local asset_data = project.asset_data
local assign_unique_names = project.assign_unique_names
local attach_monitor_ids = project.attach_monitor_ids
local project_metadata = project.project_metadata
local project_name = project.project_name
local parse_target = project.parse_target
local new_parser = parser.new_parser
local classify_project = classify.classify_project
local emit_project = target_files.emit_project
local emit_target_files = target_files.emit_target_files
local ordered_keys = util.ordered_keys
local sanitize_identifier = util.sanitize_identifier
local unique_filename = util.unique_filename

-- -- driver -----------------------------------------------------------------

local function fail(message)
  io.stderr:write('s2l: ' .. message .. '\n')
  os.exit(1)
end

local CLASS = S.CLASS

-- Every sprite that a `create clone of` block can duplicate. A clone inherits
-- its parent's variables, so the canonical value of a sprite-local variable has
-- to be current before the clone is made: those sprites keep writing it.
local function cloneable_targets(targets)
  local cloned, dynamic = {}, false
  for _, target in ipairs(targets) do
    if target._clone_dynamic then dynamic = true end
    if target._clone_self then cloned[target.name] = true end
    if target._clone_names then
      for name in pairs(target._clone_names) do cloned[name] = true end
    end
  end
  return function(name) return dynamic or cloned[name] == true end
end

-- Which sprite-local variables can be written through their numeric shadow
-- alone. The runtime drops the raw entry for every name a target declares
-- numeric_only and answers canonical reads from the numeric shadow, so the
-- store is safe only while no write ever puts a raw entry back. That means
-- every write to the variable must take the shadow-only path: a real Lua
-- number (CLASS.number), never a NaN-producing expression, and no dynamic
-- set_var/change that could write the name behind the emitter's back. A
-- target with any dynamic variable write therefore keeps its canonical stores.
local function activate_target(target, locals_by_target, numeric_globals)
  local tname = target.name
  local emit_util = S.emit_util
  S.ACTIVE_LOCAL_LISTS = S.NUMERIC_LOCAL_LISTS[tname] or {}
  S.ACTIVE_LOCAL_NUMBER_LISTS = S.NUMBER_LOCAL_LISTS[tname] or {}
  CLASS.active_number = CLASS.number[tname] or {}
  CLASS.active_strict = CLASS.strict[tname] or {}
  CLASS.active_no_raw = {}
  emit_util.active_finite_locals = (emit_util.finite_locals or {})[tname] or {}
  emit_util.active_finite_lists = (emit_util.finite_local_lists or {})[tname] or {}
  emit_util.active_nan_free_lists = (emit_util.nan_free_local_lists or {})[tname] or {}
  emit_util.active_string_locals = (emit_util.string_locals or {})[tname] or {}
  emit_util.active_string_lists = (emit_util.string_local_lists or {})[tname] or {}
  emit_util.active_nonnum_string_locals = (emit_util.nonnum_string_locals or {})[tname] or {}
  emit_util.active_nonnum_string_lists = (emit_util.nonnum_string_local_lists or {})[tname] or {}
  emit_util.active_nonzero_locals = (emit_util.nonzero_locals or {})[tname] or {}
  emit_util.active_numeric_locals = locals_by_target[tname] or {}
  emit_util.numeric_globals = numeric_globals or {}
  range_analysis.activate(tname)
end

local function scan_unsafe_writes(target, locals_by_target, numeric_globals)
  local unsafe = {}
  local dynamic = false
  local local_numeric = locals_by_target[target.name] or {}
  local local_strict = CLASS.strict[target.name] or {}
  local local_number = CLASS.number[target.name] or {}
  local function visit(node)
    if dynamic or type(node) ~= 'table' then return end
    local k = node.k
    if k == 'setvar' or k == 'changevar' then
      if node.owner == 'local' and not unsafe[node.name] then
        local expr = node.value
        if k == 'changevar' then
          expr = ast.bin('+', ast.var(node.owner, node.name), node.value)
        end
        if CLASS.may_be_nan(expr) or not infer.expr_is_number_value(expr,
            local_numeric, numeric_globals, local_strict, CLASS.global_strict,
            local_number, CLASS.global_number) then
          unsafe[node.name] = true
        end
      end
      visit(node.value)
      return
    end
    if k == 'foreach' then
      if node.owner == 'local' then unsafe[node.name] = true end
      visit(node.list_expr)
      visit(node.count_expr)
      local body = node.body
      if body then for i = 1, #body do visit(body[i]) end end
      return
    end
    if k == 'call' or k == 'method' or k == 'tcall' then
      if node.name == 'set_var' or node.name == 'change' then dynamic = true end
      local args = node.args
      if args then for i = 1, #args do visit(args[i]) end end
      return
    end
    if k == 'if' then
      visit(node.cond)
      local body = node.body
      if body then for i = 1, #body do visit(body[i]) end end
      local orelse = node.orelse
      if orelse then for i = 1, #orelse do visit(orelse[i]) end end
      return
    end
    if k == 'repeat' then
      visit(node.count)
      local body = node.body
      if body then for i = 1, #body do visit(body[i]) end end
      return
    end
    if k == 'forever' then
      local body = node.body
      if body then for i = 1, #body do visit(body[i]) end end
      return
    end
    if k == 'repeat_until' or k == 'while' then
      visit(node.cond)
      local body = node.body
      if body then for i = 1, #body do visit(body[i]) end end
      return
    end
    if k == 'wait_until' then visit(node.cond); return end
    if k == 'assign' then visit(node.target); visit(node.value); return end
    if k == 'bin' or k == 'coalesce' then visit(node.left); visit(node.right); return end
    if k == 'un' or k == 'bool' or k == 'len' then visit(node.value); return end
    if k == 'index' then visit(node.base); visit(node.index); return end
    if k == 'listr' then visit(node.list); visit(node.idx); return end
    if k == 'table' then
      local items = node.items
      if items then for i = 1, #items do visit(items[i]) end end
      return
    end
    if k == 'callproc' then
      local args = node.args
      if args then for i = 1, #args do visit(args[i]) end end
      return
    end
    if k == 'compact' then visit(node.cond); return end
    if k == 'lit' or k == 'var' or k == 'list' or k == 'prop' or k == 'param' or
        k == 'hex' or k == 'unsupported' then
      return
    end
    if k == nil then
      if node.body ~= nil then
        visit(node.body)
        if node.args ~= nil then visit(node.args) end
      else
        for i = 1, #node do visit(node[i]) end
      end
      return
    end
    for key, value in pairs(node) do
      if key ~= 'comments' and key ~= '_range' and key ~= '_range_entry' and
          key ~= '_range_checked' and key ~= 'ref' and type(value) == 'table' then
        visit(value)
      end
    end
  end
  for _, script in ipairs(target.parser.scripts or {}) do visit(script) end
  for _, procedure in ipairs(target.parser.procedures or {}) do visit(procedure) end
  return unsafe, dynamic
end

local function discover_numeric_only(targets, locals_by_target, numeric_globals)
  local is_cloned = cloneable_targets(targets)
  for _, target in ipairs(targets) do
    local escape = {}
    CLASS.escape[target.name] = escape
    local numbers = CLASS.number[target.name] or {}
    local foreach = CLASS.foreach_writes[target.name] or {}
    local keep = {}
    local unsafe, dynamic
    if not target.is_stage and not is_cloned(target.name) then
      activate_target(target, locals_by_target, numeric_globals)
      unsafe, dynamic = scan_unsafe_writes(target, locals_by_target, numeric_globals)
      if not dynamic then
        for name in pairs(numbers) do
          if not escape[name] and not foreach[name] and not unsafe[name] then
            keep[name] = true
          end
        end
      end
    end
    CLASS.no_raw[target.name] = keep
  end
  CLASS.escape_active = nil
end

local function main()
  pcall(s2l.gc_stop)
  if type(PROJECT) ~= 'table' then fail('no project data') end
  local targets = PROJECT.targets
  if type(targets) ~= 'table' or #targets == 0 then fail('project.json has no targets') end
  local stage_raw
  for _, target in ipairs(targets) do
    if target.isStage then stage_raw = target break end
  end
  if not stage_raw then fail('project.json has no stage target') end

  local broadcasts = {}
  local broadcast_by_key = {}
  local function register_broadcast(name, ident)
    if type(name) ~= 'string' or name == '' then return end
    local key = string.lower(name)
    local existing = broadcast_by_key[key]
    if existing == nil then
      existing = { name = name, id = type(ident) == 'string' and ident or '' }
      broadcast_by_key[key] = existing
      broadcasts[#broadcasts + 1] = existing
    elseif type(ident) == 'string' and ident ~= '' and existing.id == '' then
      existing.id = ident
    end
  end
  for _, ident in ipairs(ordered_keys(stage_raw.broadcasts or {})) do
    register_broadcast((stage_raw.broadcasts or {})[ident], ident)
  end

  local stage = parse_target(stage_raw, true, 0)
  stage.raw = stage_raw
  stage.blocks = stage_raw.blocks or {}
  stage.vars_by_name, stage.vars_by_id = {}, {}
  for _, variable in ipairs(stage.variables) do
    variable.owner = 'global'
    stage.vars_by_name[variable.name] = stage.vars_by_name[variable.name] or variable
    stage.vars_by_id[variable.id] = variable
  end
  assign_unique_names(stage.variables)
  assign_unique_names(stage.lists)
  stage.lists_by_name, stage.lists_by_id = {}, {}
  for _, item in ipairs(stage.lists) do
    item.owner = 'global'
    stage.lists_by_name[item.name] = stage.lists_by_name[item.name] or item
    stage.lists_by_id[item.id] = item
  end
  local sprites = {}
  for index, raw in ipairs(targets) do
    if not raw.isStage then
      local sprite = parse_target(raw, false, index)
      sprite.raw = raw
      sprite.blocks = raw.blocks or {}
      sprite.vars_by_name, sprite.vars_by_id = {}, {}
      for _, variable in ipairs(sprite.variables) do
        variable.owner = 'local'
        sprite.vars_by_name[variable.name] = sprite.vars_by_name[variable.name] or variable
        sprite.vars_by_id[variable.id] = variable
      end
      assign_unique_names(sprite.variables)
      assign_unique_names(sprite.lists)
      sprite.lists_by_name, sprite.lists_by_id = {}, {}
      for _, item in ipairs(sprite.lists) do
        item.owner = 'local'
        sprite.lists_by_name[item.name] = sprite.lists_by_name[item.name] or item
        sprite.lists_by_id[item.id] = item
      end
      sprites[#sprites + 1] = sprite
    end
  end

  attach_monitor_ids(PROJECT, stage, sprites)

  stage.parser = new_parser(stage_raw, stage, stage, register_broadcast)
  stage.parser:parse()
  for _, sprite in ipairs(sprites) do
    sprite.parser = new_parser(sprite.raw, sprite, stage, register_broadcast)
    sprite.parser:parse()
  end

  local searched_global = {}
  local searched_local = {}
  local collect_searched
  local function collect_list(list, target_name)
    if type(list) ~= 'table' then return end
    for i = 1, #list do collect_searched(list[i], target_name) end
  end
  collect_searched = function(node, target_name)
    if type(node) ~= 'table' then return end
    local k = node.k
    if k == nil then
      if node.body ~= nil then
        collect_list(node.body, target_name)
        if node.args ~= nil then collect_list(node.args, target_name) end
      else
        for i = 1, #node do collect_searched(node[i], target_name) end
      end
      return
    end
    if k == 'call' and (node.name == 'list_index_of' or node.name == 'list_contains') then
      local list = node.args and node.args[1]
      if type(list) == 'table' and list.k == 'list' then
        if list.owner == 'global' then
          searched_global[list.name] = true
        else
          local bucket = searched_local[target_name]
          if bucket == nil then
            bucket = {}
            searched_local[target_name] = bucket
          end
          bucket[list.name] = true
        end
      end
    end
    if k == 'if' then
      collect_searched(node.cond, target_name)
      collect_list(node.body, target_name)
      collect_list(node.orelse, target_name)
    elseif k == 'repeat' then
      collect_searched(node.count, target_name)
      collect_list(node.body, target_name)
    elseif k == 'repeat_until' or k == 'while' then
      collect_searched(node.cond, target_name)
      collect_list(node.body, target_name)
    elseif k == 'forever' then
      collect_list(node.body, target_name)
    elseif k == 'foreach' then
      collect_searched(node.list_expr, target_name)
      collect_searched(node.count_expr, target_name)
      collect_list(node.body, target_name)
    elseif k == 'wait_until' then
      collect_searched(node.cond, target_name)
    elseif k == 'setvar' or k == 'changevar' or k == 'un' or k == 'bool' or k == 'len' then
      collect_searched(node.value, target_name)
    elseif k == 'assign' then
      collect_searched(node.target, target_name)
      collect_searched(node.value, target_name)
    elseif k == 'bin' or k == 'coalesce' then
      collect_searched(node.left, target_name)
      collect_searched(node.right, target_name)
    elseif k == 'index' then
      collect_searched(node.base, target_name)
      collect_searched(node.index, target_name)
    elseif k == 'listr' then
      collect_searched(node.list, target_name)
      collect_searched(node.idx, target_name)
    elseif k == 'table' then
      collect_list(node.items, target_name)
    elseif k == 'call' or k == 'tcall' or k == 'method' or k == 'callproc' then
      collect_list(node.args, target_name)
    end
  end
  collect_list(stage.parser.scripts, stage.name)
  collect_list(stage.parser.procedures, stage.name)
  for _, sprite in ipairs(sprites) do
    collect_list(sprite.parser.scripts, sprite.name)
    collect_list(sprite.parser.procedures, sprite.name)
  end
  S.SEARCHED_LISTS = { global = searched_global, local_lists = searched_local }

  -- One module per target.  The file name is a sanitised, unique identifier so
  -- it is safe on every filesystem and usable as a `require` path; the real
  -- Scratch name stays in the target's `name` field.
  local used_modules = {}
  stage.module = 'stage'
  stage.asset_dir = 'stage'
  for _, sprite in ipairs(sprites) do
    sprite.module = unique_filename(sanitize_identifier(sprite.name, 'sprite'), used_modules)
    sprite.asset_dir = sprite.module
  end

  s2l.mkdir(OUT)
  s2l.mkdir(OUT .. '/assets')
  s2l.mkdir(OUT .. '/sprites')
  s2l.mkdir(OUT .. '/data')

  local uses_helpers = false
  local function write_module(files)
    for _, file in ipairs(files) do
      local text = table.concat(file.lines, '\n') .. '\n'
      if not uses_helpers and text:find('require("helpers")', 1, true) then
        uses_helpers = true
      end
      s2l.write_file(OUT .. '/' .. file.path, text)
    end
  end

  s2l.write_file(OUT .. '/project.lua', emit_project(PROJECT, stage, sprites, broadcasts))
  local locals_by_target, numeric_globals = classify_project(stage, sprites)
  local all_targets = { stage }
  for _, sprite in ipairs(sprites) do all_targets[#all_targets + 1] = sprite end
  discover_numeric_only(all_targets, locals_by_target, numeric_globals)
  emit_compact.rewrite_project(stage, sprites)
  helper_defs.used_names = {}
  write_module(emit_target_files(stage, 'stage', {}, numeric_globals))
  for _, sprite in ipairs(sprites) do
    write_module(emit_target_files(sprite, 'sprites/' .. sprite.module,
      locals_by_target[sprite.name] or {}, numeric_globals))
  end
  for _, data in ipairs(data_files) do
    s2l.write_file(OUT .. '/data/' .. data.name .. '.lua', data.text .. '\n')
  end
  if uses_helpers and helper_defs.project_lines then
    local helper_lines = helper_defs.project_lines(helper_defs.used_names)
    if helper_lines and #helper_lines > 0 then
      s2l.write_file(OUT .. '/helpers.lua', table.concat(helper_lines, '\n') .. '\n')
    end
  end

  s2l.write_file(OUT .. '/main.lua', [[local base = (arg and arg[0] or "main.lua"):match("^(.*[/\\])") or ""
package.path = base .. "stdlib/?.lua;" .. base .. "?.lua;" .. package.path
local runtime = require("scratch")
local project = require("project")
local run = runtime.run

local frames = tonumber(os.getenv("S2L_FRAMES") or "")
local seed = tonumber(os.getenv("S2L_SEED") or "")
local trace = os.getenv("S2L_TRACE") == "1"

local ok, input_table = pcall(dofile, base .. "inputs.lua")
local opts = { frames = frames, seed = seed, trace = trace }
if ok and type(input_table) == "table" then
  opts.inputs = function(frame) return input_table[frame] or {} end
end
run(project, opts)
]])

  local name = project_name()
  local source = S2L_SOURCE_FILE or (S2L_SOURCE_STEM .. '.sb3')
  local description, credits, author = project_metadata()
  local version = S2L_VERSION or 'unknown'
  local intro = description and (description .. '\n\n') or ''
  local credit_text = ''
  if credits or author then
    local parts = { '## Credits' }
    if author then parts[#parts + 1] = 'By ' .. author .. '.' end
    if credits then parts[#parts + 1] = credits end
    credit_text = '\n' .. table.concat(parts, '\n\n') .. '\n'
  end
  local readme = string.format([[
# %s

%sGenerated from `%s` by scratch2lua %s (`s2l decompile`).

Run the project:

    lua main.lua

`main.lua` locates `project.lua` and the runtime relative to its own path, so it
works from any working directory. Place the scratch2lua runtime at
`stdlib/scratch.lua` next to `main.lua`; the decompiler does not copy it.

Every loop iteration yields once so headless frame timing matches Scratch.
`--vectorize` may elide those yields in provably pure computation loops; that
changes timing and is off by default.

Environment variables:

- `S2L_FRAMES` — run exactly this many frames, then exit.
- `S2L_TRACE=1` — print one JSON trace line per frame.
- `S2L_SEED` — seed for the deterministic PRNG.

Optional `inputs.lua`, when present next to `main.lua`, supplies per-frame
harness inputs to `run` (frame number → `{ keys, mouse_x, mouse_y,
mouse_down, click }`).

Files:

- `project.lua` — assembles the project from the stage and sprite modules.
- `stage.lua` — the stage target.
- `sprites/<name>.lua` — one file per sprite.
- `sprites/<name>/` — script modules, when a sprite has more than %d lines.
- `data/` — list and string literals too large to read inside a script.
- `helpers.lua` — shared pure-Lua expression helpers, when a script uses them.
- `main.lua` — entry point.
- `assets/<target>/` — costume and sound assets, original bytes.
%s]], name, intro, source, version, SCRIPT_LINE_CAP, credit_text)
  s2l.write_file(OUT .. '/README.md', readme)

  local written = {}
  local function write_asset(dir, md5ext)
    if not md5ext or md5ext == '' then return end
    local key = dir .. '/' .. md5ext
    if written[key] then return end
    written[key] = true
    local data = asset_data(md5ext)
    if data == nil then return end
    local filename = string.match(md5ext, '([^/\\]+)$') or md5ext
    s2l.write_file(OUT .. '/assets/' .. dir .. '/' .. filename, data)
  end
  for _, costume in ipairs(stage.costumes) do write_asset(stage.asset_dir, costume.md5ext) end
  for _, sound in ipairs(stage.sounds) do write_asset(stage.asset_dir, sound.md5ext) end
  for _, sprite in ipairs(sprites) do
    for _, costume in ipairs(sprite.costumes) do write_asset(sprite.asset_dir, costume.md5ext) end
    for _, sound in ipairs(sprite.sounds) do write_asset(sprite.asset_dir, sound.md5ext) end
  end
end

main()
