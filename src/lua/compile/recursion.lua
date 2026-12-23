-- Recursion-safe local variables for Scratch custom blocks.
--
-- Scratch custom block parameters are local to each call, but Scratch
-- variables are shared by the whole target.  The compiler lowers Lua locals to
-- hidden Scratch variables, so a recursive call would overwrite the caller's
-- locals.  For procedures that can re-enter themselves, save the active locals
-- on a hidden stack list before the call and restore them afterwards.

return function(deps)
local core = deps.core
local fail = core.fail
local is_node = core.is_node
local project_mod = deps.project
local ensure_list = project_mod.ensure_list
local ref_input = deps.builder.ref_input

local M = {}

local function scan_calls(node, proc_map, out, seen)
  if type(node) ~= "table" or seen[node] then return end
  seen[node] = true
  local kind = node.kind
  if kind == "methodcall" then
    if node.name and proc_map[node.name] then out[node.name] = true end
  elseif kind == "call" then
    local fn = node.fn
    if is_node(fn) then
      if fn.kind == "name" and proc_map[fn.name] then
        out[fn.name] = true
      elseif fn.kind == "index" and fn.key and fn.key.kind == "str" then
        local key = fn.key.value
        if proc_map[key] then out[key] = true end
        if fn.obj and fn.obj.kind == "name" and fn.obj.name == "scratch" and key == "call" then
          local arg = node.args and node.args[1]
          if is_node(arg) and arg.kind == "str" and proc_map[arg.value] then
            out[arg.value] = true
          end
        end
      elseif fn.kind == "function" and fn.origin_name and proc_map[fn.origin_name] then
        out[fn.origin_name] = true
      end
    end
  end
  for k, v in pairs(node) do
    if k ~= "parent" and type(v) == "table" then
      scan_calls(v, proc_map, out, seen)
    end
  end
end

function M.prepare(compiler, target)
  local proc_map = {}
  for _, p in ipairs(target.procedures or {}) do proc_map[p.key] = p end
  local edges = {}
  for _, p in ipairs(target.procedures or {}) do
    local out = {}
    scan_calls(p.proto and p.proto.body or {}, proc_map, out, {})
    edges[p.key] = out
  end
  for _, p in ipairs(target.procedures or {}) do
    local seen = {}
    local stack = {}
    for k in pairs(edges[p.key] or {}) do stack[#stack + 1] = k end
    while #stack > 0 do
      local k = stack[#stack]
      stack[#stack] = nil
      if not seen[k] then
        seen[k] = true
        for nxt in pairs(edges[k] or {}) do
          if not seen[nxt] then stack[#stack + 1] = nxt end
        end
      end
    end
    p._reach = seen
    p._recursive = seen[p.key] == true
  end
end

function M.call_can_reenter(caller, callee)
  if not caller or not callee then return false end
  local reach = callee._reach
  return reach ~= nil and reach[caller.key] == true
end

function M.active_locals(ctx)
  local seen = {}
  local out = {}
  for _, scope in ipairs(ctx.scopes) do
    for name, binding in pairs(scope) do
      if binding.kind == "var" and binding.id and not seen[binding.id] then
        seen[binding.id] = true
        out[#out + 1] = binding
      elseif binding.is_table or binding.kind == "map" then
        fail(ctx.current_proc or ctx.target,
          "local table '" .. tostring(name) .. "' in a recursive procedure is not supported")
      end
    end
  end
  table.sort(out, function(a, b)
    if a.name ~= b.name then return a.name < b.name end
    return tostring(a.id) < tostring(b.id)
  end)
  return out
end

local function locals_stack(compiler, proc, ctx)
  if proc._locals_stack then return proc._locals_stack end
  local stack = ensure_list(ctx.target, proc.key .. "_locals", {})
  proc._locals_stack = stack
  return stack
end

function M.emit_save(compiler, ctx, parent, locals)
  local stack = locals_stack(compiler, ctx.current_proc, ctx)
  local first, last = nil, nil
  for _, v in ipairs(locals) do
    local id = compiler.builder:add("data_addtolist", last or parent, {
      fields = { LIST = { stack.name, stack.id } },
    })
    compiler.builder:set_inputs(id, {
      ITEM = ref_input({ kind = "var", name = v.name, id = v.id }, 10, false),
    })
    if last then compiler.builder:link(last, id) else first = id end
    last = id
  end
  return first, last
end

function M.emit_restore(compiler, ctx, parent, locals)
  local stack = locals_stack(compiler, ctx.current_proc, ctx)
  local first, last = nil, nil
  for i = #locals, 1, -1 do
    local v = locals[i]
    local set_id = compiler.builder:add("data_setvariableto", last or parent, {
      fields = { VARIABLE = { v.name, v.id } },
    })
    local item_id = compiler.builder:add("data_itemoflist", set_id, {
      fields = { LIST = { stack.name, stack.id } },
    })
    local len_id = compiler.builder:add("data_lengthoflist", item_id, {
      fields = { LIST = { stack.name, stack.id } },
    })
    compiler.builder:set_inputs(item_id, { INDEX = { 3, len_id, { 4, "" } } })
    compiler.builder:set_inputs(set_id, { VALUE = { 3, item_id, { 10, "" } } })
    local del_id = compiler.builder:add("data_deleteoflist", set_id, {
      fields = { LIST = { stack.name, stack.id } },
    })
    local len2_id = compiler.builder:add("data_lengthoflist", del_id, {
      fields = { LIST = { stack.name, stack.id } },
    })
    compiler.builder:set_inputs(del_id, { INDEX = { 3, len2_id, { 4, "" } } })
    compiler.builder:link(set_id, del_id)
    if last then
      compiler.builder:link(last, set_id)
    else
      first = set_id
      compiler.builder:link(parent, set_id)
    end
    last = del_id
  end
  return first, last
end

function M.pre_emit_save(compiler, ctx, locals)
  local stack = locals_stack(compiler, ctx.current_proc, ctx)
  for _, v in ipairs(locals) do
    compiler:pre_emit(ctx, "data_addtolist", {
      fields = { LIST = { stack.name, stack.id } },
    }, function(id)
      return { ITEM = ref_input({ kind = "var", name = v.name, id = v.id }, 10, false) }
    end)
  end
end

function M.pre_emit_restore(compiler, ctx, locals)
  local stack = locals_stack(compiler, ctx.current_proc, ctx)
  for i = #locals, 1, -1 do
    local v = locals[i]
    local set_id = compiler:pre_emit(ctx, "data_setvariableto", {
      fields = { VARIABLE = { v.name, v.id } },
    })
    local item_id = compiler.builder:add("data_itemoflist", set_id, {
      fields = { LIST = { stack.name, stack.id } },
    })
    local len_id = compiler.builder:add("data_lengthoflist", item_id, {
      fields = { LIST = { stack.name, stack.id } },
    })
    compiler.builder:set_inputs(item_id, { INDEX = { 3, len_id, { 4, "" } } })
    compiler.builder:set_inputs(set_id, { VALUE = { 3, item_id, { 10, "" } } })
    compiler:pre_emit(ctx, "data_deleteoflist", {
      fields = { LIST = { stack.name, stack.id } },
    }, function(id)
      local len2_id = compiler.builder:add("data_lengthoflist", id, {
        fields = { LIST = { stack.name, stack.id } },
      })
      return { INDEX = { 3, len2_id, { 4, "" } } }
    end)
  end
end

return M
end
