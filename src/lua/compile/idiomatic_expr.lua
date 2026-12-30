-- Idiomatic expression forms (math, string, list operations) lowered to
-- Scratch operator blocks.

return function(deps)
local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local core = deps.core
local fail = core.fail
local is_node = core.is_node
local unparen = core.unparen
local null = core.null
local scratch_string = core.scratch_string
local const = deps.project.const
local ensure_hidden_var = deps.project.ensure_hidden_var
local ensure_broadcast = deps.project.ensure_broadcast
local canonical_broadcast = deps.project.canonical_broadcast
local builder_mod = deps.builder
local ref_input = builder_mod.ref_input
local M = {}

local DEG_PER_RAD = "57.29577951308232"
local RAD_PER_DEG = "0.017453292519943295"

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

local function lib_call(expr, lib)
  local call = unparen(expr)
  if not (is_node(call) and call.kind == "call") then return nil, nil end
  local fn = unparen(call.fn)
  if not (is_node(fn) and fn.kind == "index") then return nil, nil end
  local obj = unparen(fn.obj)
  if not (is_node(obj) and obj.kind == "name" and obj.name == lib) then return nil, nil end
  local key = unparen(fn.key)
  if not (is_node(key) and key.kind == "str") then return nil, nil end
  return key.value, call
end

local function same_expr(a, b)
  a, b = unparen(a), unparen(b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  if a.kind ~= b.kind then return false end
  for k, v in pairs(a) do
    if k ~= "line" then
      local w = b[k]
      if type(v) == "table" then
        if type(w) ~= "table" or not same_expr(v, w) then return false end
      elseif v ~= w then
        return false
      end
    end
  end
  for k in pairs(b) do
    if k ~= "line" and a[k] == nil then return false end
  end
  return true
end

local function add_scale(compiler, expr, constant, ctx, parent)
  local b = compiler.builder
  local id = b:add("operator_multiply", parent)
  b:set_inputs(id, {
    NUM1 = compiler:value_input(expr, ctx, id, 4),
    NUM2 = { 1, { 4, constant } },
  })
  return id
end

local function add_mathop(compiler, expr, ctx, parent, op)
  local b = compiler.builder
  local id = b:add("operator_mathop", parent)
  b.blocks[id].fields = { OPERATOR = { op, null } }
  b:set_inputs(id, { NUM = compiler:value_input(expr, ctx, id, 4) })
  return id
end

-- ---------------------------------------------------------------------------
-- Math forms
-- ---------------------------------------------------------------------------

local function try_math(compiler, call, name, ctx, parent)
  if name == "sin" or name == "cos" or name == "tan" then
    if #call.args ~= 1 then fail(call, "math." .. name .. " expects one argument") end
    local arg = call.args[1]
    local rad_name, rad_call = lib_call(arg, "math")
    if rad_name == "rad" then
      if #rad_call.args ~= 1 then fail(rad_call, "math.rad expects one argument") end
      local id = add_mathop(compiler, rad_call.args[1], ctx, parent, name)
      return { kind = "block", id = id }
    end
    local b = compiler.builder
    local id = b:add("operator_mathop", parent)
    b.blocks[id].fields = { OPERATOR = { name, null } }
    local mul = add_scale(compiler, arg, DEG_PER_RAD, ctx, id)
    b:set_inputs(id, { NUM = { 3, mul, { 4, "" } } })
    return { kind = "block", id = id }
  end
  if name == "asin" or name == "acos" or name == "atan" then
    if #call.args == 2 and name == "atan" then
      fail(call, "two-argument math.atan is not supported (Scratch has only one-argument atan)")
    end
    if #call.args ~= 1 then fail(call, "math." .. name .. " expects one argument") end
    local b = compiler.builder
    local mul = b:add("operator_multiply", parent)
    local inner = add_mathop(compiler, call.args[1], ctx, mul, name)
    b:set_inputs(mul, {
      NUM1 = { 3, inner, { 4, "" } },
      NUM2 = { 1, { 4, RAD_PER_DEG } },
    })
    return { kind = "block", id = mul }
  end
  if name == "deg" then
    if #call.args ~= 1 then fail(call, "math.deg expects one argument") end
    local inner_name, inner_call = lib_call(call.args[1], "math")
    if inner_name == "asin" or inner_name == "acos" or inner_name == "atan" then
      if #inner_call.args == 2 and inner_name == "atan" then
        fail(inner_call, "two-argument math.atan is not supported (Scratch has only one-argument atan)")
      end
      if #inner_call.args ~= 1 then fail(inner_call, "math." .. inner_name .. " expects one argument") end
      local id = add_mathop(compiler, inner_call.args[1], ctx, parent, inner_name)
      return { kind = "block", id = id }
    end
    local id = add_scale(compiler, call.args[1], DEG_PER_RAD, ctx, parent)
    return { kind = "block", id = id }
  end
  if name == "rad" then
    if #call.args ~= 1 then fail(call, "math.rad expects one argument") end
    local id = add_scale(compiler, call.args[1], RAD_PER_DEG, ctx, parent)
    return { kind = "block", id = id }
  end
  return nil
end

-- ---------------------------------------------------------------------------
-- String forms
-- ---------------------------------------------------------------------------

local function var_ref(v)
  return { kind = "var", name = v.name, id = v.id }
end

local function add_block(compiler, parent, opcode, inputs)
  local id = compiler.builder:add(opcode, parent)
  if inputs then compiler.builder:set_inputs(id, inputs) end
  return id
end

local function chain_add(compiler, ch, opcode, opts, inputs)
  local id = compiler.builder:add(opcode, ch.last or ch.parent, opts)
  if inputs then compiler.builder:set_inputs(id, inputs) end
  if ch.last then compiler.builder:link(ch.last, id) else ch.first = id end
  ch.last = id
  return id
end

local function const_number(expr, env)
  local ok, value = pcall(const, expr, env)
  if ok and type(value) == "number" then return value end
  return nil
end

local function normalize_index(compiler, ctx, var, len_var, node)
  local ifid = chain_add(compiler, ctx.pre, "control_if", nil, nil)
  local cmp = add_block(compiler, ifid, "operator_lt", {
    OPERAND1 = ref_input(var_ref(var), 4, false),
    OPERAND2 = { 1, { 4, "0" } },
  })
  local body = { parent = ifid, first = nil, last = nil }
  local add1 = add_block(compiler, ifid, "operator_add", {
    NUM1 = ref_input(var_ref(len_var), 4, false),
    NUM2 = ref_input(var_ref(var), 4, false),
  })
  local add2 = add_block(compiler, ifid, "operator_add", {
    NUM1 = { 3, add1, { 4, "" } },
    NUM2 = { 1, { 4, "1" } },
  })
  local set = chain_add(compiler, body, "data_setvariableto", {
    fields = { VARIABLE = { var.name, var.id } },
  }, nil)
  compiler.builder:set_inputs(set, { VALUE = { 3, add2, { 4, "" } } })
  compiler.builder:set_inputs(ifid, { CONDITION = { 2, cmp }, SUBSTACK = { 2, body.first } })
end

local function clamp_min_one(compiler, ctx, var)
  local ifid = chain_add(compiler, ctx.pre, "control_if", nil, nil)
  local cmp = add_block(compiler, ifid, "operator_lt", {
    OPERAND1 = ref_input(var_ref(var), 4, false),
    OPERAND2 = { 1, { 4, "1" } },
  })
  local set = add_block(compiler, ifid, "data_setvariableto", {
    fields = { VARIABLE = { var.name, var.id } },
  })
  compiler.builder:set_inputs(set, { VALUE = { 1, { 4, "1" } } })
  compiler.builder:set_inputs(ifid, { CONDITION = { 2, cmp }, SUBSTACK = { 2, set } })
end

local function make_substring(compiler, ctx, str, first, last, node)
  if not ctx.pre then fail(node, "string.sub cannot be used in this expression context") end
  local svar = ensure_hidden_var(ctx.target, "sub_s", "")
  local startvar = ensure_hidden_var(ctx.target, "sub_start", "")
  local stopvar = ensure_hidden_var(ctx.target, "sub_stop", "")
  local slen = ensure_hidden_var(ctx.target, "sub_len", "")
  local resvar = ensure_hidden_var(ctx.target, "sub_out", "")
  local ivar = ensure_hidden_var(ctx.target, "sub_i", "")
  compiler:pre_set_var(ctx, svar, str, 10)
  compiler:pre_set_build(ctx, slen, function(id)
    local len = compiler.builder:add("operator_length", id)
    compiler.builder:set_inputs(len, { STRING = ref_input(var_ref(svar), 10, false) })
    return { kind = "block", id = len }
  end, 4)
  compiler:pre_set_var(ctx, startvar, first, 4)
  local first_const = const_number(first, compiler.env)
  if not (first_const and first_const >= 1) then normalize_index(compiler, ctx, startvar, slen, node) end
  if last then
    compiler:pre_set_var(ctx, stopvar, last, 4)
    local last_const = const_number(last, compiler.env)
    if not (last_const and last_const >= 1) then normalize_index(compiler, ctx, stopvar, slen, node) end
  else
    compiler:pre_set_ref(ctx, stopvar, var_ref(slen), 4)
  end
  compiler:pre_set_ref(ctx, resvar, { kind = "prim", value = "", typ = 10 }, 10)
  compiler:pre_set_ref(ctx, ivar, var_ref(startvar), 4)
  local rid = chain_add(compiler, ctx.pre, "control_repeat", nil, nil)
  local sub = compiler.builder:add("operator_subtract", rid)
  compiler.builder:set_inputs(sub, {
    NUM1 = ref_input(var_ref(stopvar), 4, false),
    NUM2 = ref_input(var_ref(startvar), 4, false),
  })
  local plus = compiler.builder:add("operator_add", rid)
  compiler.builder:set_inputs(plus, {
    NUM1 = { 3, sub, { 4, "" } },
    NUM2 = { 1, { 4, "1" } },
  })
  local body = { parent = rid, first = nil, last = nil }
  local letter = add_block(compiler, rid, "operator_letter_of", {
    LETTER = ref_input(var_ref(ivar), 4, false),
    STRING = ref_input(var_ref(svar), 10, false),
  })
  local join = add_block(compiler, rid, "operator_join", {
    STRING1 = ref_input(var_ref(resvar), 10, false),
    STRING2 = { 3, letter, { 10, "" } },
  })
  local set = chain_add(compiler, body, "data_setvariableto", {
    fields = { VARIABLE = { resvar.name, resvar.id } },
  }, nil)
  compiler.builder:set_inputs(set, { VALUE = { 3, join, { 10, "" } } })
  local inc = chain_add(compiler, body, "data_changevariableby", {
    fields = { VARIABLE = { ivar.name, ivar.id } },
  }, nil)
  compiler.builder:set_inputs(inc, { VALUE = { 1, { 4, "1" } } })
  compiler.builder:set_inputs(rid, { TIMES = { 3, plus, { 4, "" } }, SUBSTACK = { 2, body.first } })
  return var_ref(resvar)
end

local function make_find(compiler, ctx, str, pattern, init, plain, node)
  if not ctx.pre then fail(node, "string.find cannot be used in this expression context") end
  local plain_ok = false
  if plain then
    local ok, value = pcall(const, plain, compiler.env)
    if ok and value == true then plain_ok = true end
  else
    local ok, value = pcall(const, pattern, compiler.env)
    if ok and type(value) == "string" and not value:find("[%^%$%(%)%%%.%[%]%*%+%-%?]") then plain_ok = true end
  end
  if not plain_ok then
    fail(node, "string.find only supports plain substring search (pass true as the fourth argument)")
  end
  local svar = ensure_hidden_var(ctx.target, "find_s", "")
  local patvar = ensure_hidden_var(ctx.target, "find_pat", "")
  local initvar = ensure_hidden_var(ctx.target, "find_init", "")
  local slenvar = ensure_hidden_var(ctx.target, "find_slen", "")
  local plenvar = ensure_hidden_var(ctx.target, "find_plen", "")
  local posvar = ensure_hidden_var(ctx.target, "find_pos", "")
  local foundvar = ensure_hidden_var(ctx.target, "find_out", "")
  local candvar = ensure_hidden_var(ctx.target, "find_cand", "")
  local kvar = ensure_hidden_var(ctx.target, "find_k", "")
  compiler:pre_set_var(ctx, svar, str, 10)
  compiler:pre_set_var(ctx, patvar, pattern, 10)
  if init then
    compiler:pre_set_var(ctx, initvar, init, 4)
  else
    compiler:pre_set_ref(ctx, initvar, { kind = "prim", value = 1, typ = 4 }, 4)
  end
  compiler:pre_set_build(ctx, slenvar, function(id)
    local len = compiler.builder:add("operator_length", id)
    compiler.builder:set_inputs(len, { STRING = ref_input(var_ref(svar), 10, false) })
    return { kind = "block", id = len }
  end, 4)
  compiler:pre_set_build(ctx, plenvar, function(id)
    local len = compiler.builder:add("operator_length", id)
    compiler.builder:set_inputs(len, { STRING = ref_input(var_ref(patvar), 10, false) })
    return { kind = "block", id = len }
  end, 4)
  local init_const = init and const_number(init, compiler.env) or nil
  if not (init_const and init_const >= 1) then normalize_index(compiler, ctx, initvar, slenvar, node) end
  clamp_min_one(compiler, ctx, initvar)
  compiler:pre_set_ref(ctx, posvar, var_ref(initvar), 4)
  compiler:pre_set_ref(ctx, foundvar, { kind = "prim", value = "", typ = 10 }, 10)
  local wid = chain_add(compiler, ctx.pre, "control_while", nil, nil)
  local diff = add_block(compiler, wid, "operator_subtract", {
    NUM1 = ref_input(var_ref(slenvar), 4, false),
    NUM2 = ref_input(var_ref(plenvar), 4, false),
  })
  local limit = add_block(compiler, wid, "operator_add", {
    NUM1 = { 3, diff, { 4, "" } },
    NUM2 = { 1, { 4, "1" } },
  })
  local gt = add_block(compiler, wid, "operator_gt", {
    OPERAND1 = ref_input(var_ref(posvar), 4, false),
    OPERAND2 = { 3, limit, { 4, "" } },
  })
  local le = add_block(compiler, wid, "operator_not", { OPERAND = { 2, gt } })
  local notfound = add_block(compiler, wid, "operator_equals", {
    OPERAND1 = ref_input(var_ref(foundvar), 10, false),
    OPERAND2 = { 1, { 10, "" } },
  })
  local cond = add_block(compiler, wid, "operator_and", {
    OPERAND1 = { 2, le },
    OPERAND2 = { 2, notfound },
  })
  local body = { parent = wid, first = nil, last = nil }
  local setcand = chain_add(compiler, body, "data_setvariableto", {
    fields = { VARIABLE = { candvar.name, candvar.id } },
  }, nil)
  compiler.builder:set_inputs(setcand, { VALUE = { 1, { 10, "" } } })
  local setk = chain_add(compiler, body, "data_setvariableto", {
    fields = { VARIABLE = { kvar.name, kvar.id } },
  }, nil)
  compiler.builder:set_inputs(setk, { VALUE = { 1, { 4, "0" } } })
  local inner = chain_add(compiler, body, "control_repeat", nil, nil)
  local ibody = { parent = inner, first = nil, last = nil }
  local idx = add_block(compiler, inner, "operator_add", {
    NUM1 = ref_input(var_ref(posvar), 4, false),
    NUM2 = ref_input(var_ref(kvar), 4, false),
  })
  local letter = add_block(compiler, inner, "operator_letter_of", {
    LETTER = { 3, idx, { 4, "" } },
    STRING = ref_input(var_ref(svar), 10, false),
  })
  local join = add_block(compiler, inner, "operator_join", {
    STRING1 = ref_input(var_ref(candvar), 10, false),
    STRING2 = { 3, letter, { 10, "" } },
  })
  local setcand2 = chain_add(compiler, ibody, "data_setvariableto", {
    fields = { VARIABLE = { candvar.name, candvar.id } },
  }, nil)
  compiler.builder:set_inputs(setcand2, { VALUE = { 3, join, { 10, "" } } })
  local inck = chain_add(compiler, ibody, "data_changevariableby", {
    fields = { VARIABLE = { kvar.name, kvar.id } },
  }, nil)
  compiler.builder:set_inputs(inck, { VALUE = { 1, { 4, "1" } } })
  compiler.builder:set_inputs(inner, {
    TIMES = ref_input(var_ref(plenvar), 4, false),
    SUBSTACK = { 2, ibody.first },
  })
  local ifid = chain_add(compiler, body, "control_if", nil, nil)
  local eq = add_block(compiler, ifid, "operator_equals", {
    OPERAND1 = ref_input(var_ref(candvar), 10, false),
    OPERAND2 = ref_input(var_ref(patvar), 10, false),
  })
  local ifbody = { parent = ifid, first = nil, last = nil }
  local setfound = chain_add(compiler, ifbody, "data_setvariableto", {
    fields = { VARIABLE = { foundvar.name, foundvar.id } },
  }, nil)
  compiler.builder:set_inputs(setfound, { VALUE = ref_input(var_ref(posvar), 10, false) })
  compiler.builder:set_inputs(ifid, { CONDITION = { 2, eq }, SUBSTACK = { 2, ifbody.first } })
  local incpos = chain_add(compiler, body, "data_changevariableby", {
    fields = { VARIABLE = { posvar.name, posvar.id } },
  }, nil)
  compiler.builder:set_inputs(incpos, { VALUE = { 1, { 4, "1" } } })
  compiler.builder:set_inputs(wid, { CONDITION = { 2, cond }, SUBSTACK = { 2, body.first } })
  return var_ref(foundvar)
end

local function sub_block(compiler, node, str, first, last, ctx, parent)
  if first == nil or last == nil or not same_expr(first, last) then
    fail(node, "string.sub with different start and end indices is not supported (Scratch has only the letter-of block, no substring)")
  end
  local b = compiler.builder
  local first_const = const_number(first, compiler.env)
  if first_const and first_const >= 1 then
    local id = b:add("operator_letter_of", parent)
    b:set_inputs(id, {
      LETTER = compiler:value_input(first, ctx, id, 4),
      STRING = compiler:value_input(str, ctx, id, 10),
    })
    return { kind = "block", id = id }
  end
  if not ctx.pre then fail(node, "string.sub cannot be used in this expression context") end
  local svar = ensure_hidden_var(ctx.target, "sub_s", "")
  local startvar = ensure_hidden_var(ctx.target, "sub_start", "")
  local slen = ensure_hidden_var(ctx.target, "sub_len", "")
  compiler:pre_set_var(ctx, svar, str, 10)
  compiler:pre_set_build(ctx, slen, function(id)
    local len = compiler.builder:add("operator_length", id)
    compiler.builder:set_inputs(len, { STRING = ref_input(var_ref(svar), 10, false) })
    return { kind = "block", id = len }
  end, 4)
  compiler:pre_set_var(ctx, startvar, first, 4)
  normalize_index(compiler, ctx, startvar, slen, node)
  local id = b:add("operator_letter_of", parent)
  b:set_inputs(id, {
    LETTER = ref_input(var_ref(startvar), 4, false),
    STRING = ref_input(var_ref(svar), 10, false),
  })
  return { kind = "block", id = id }
end

local function try_string(compiler, call, name, ctx, parent)
  if name == "sub" then
    local args = call.args or {}
    if #args == 3 and same_expr(args[2], args[3]) then
      return sub_block(compiler, call, args[1], args[2], args[3], ctx, parent)
    end
    if #args ~= 2 and #args ~= 3 then
      fail(call, "string.sub expects two or three arguments")
    end
    return make_substring(compiler, ctx, args[1], args[2], args[3], call)
  end
  if name == "find" then
    local args = call.args or {}
    if #args < 2 or #args > 4 then fail(call, "string.find expects two to four arguments") end
    return make_find(compiler, ctx, args[1], args[2], args[3], args[4], call)
  end
  if name == "len" then
    if #call.args ~= 1 then fail(call, "string.len expects one argument") end
    local b = compiler.builder
    local id = b:add("operator_length", parent)
    b:set_inputs(id, { STRING = compiler:value_input(call.args[1], ctx, id, 10) })
    return { kind = "block", id = id }
  end
  if name == "lower" then
    fail(call, "string.lower is only supported as a comparison operand (Scratch has no lowercase block)")
  end
  return nil
end

-- The decompiler emits case-folded native comparisons such as
-- `string.lower(tostring(x)) == "yes"` to mirror Scratch's case-insensitive
-- comparison.  Strip only that wrapper so the comparison compiles back to the
-- original operator block with the underlying operands.
local function strip_case_fold(expr)
  local current = expr
  local changed = false
  while true do
    local node = unparen(current)
    local name, call = lib_call(node, "string")
    if name ~= "lower" or not call or #call.args ~= 1 then break end
    current = call.args[1]
    changed = true
    local inner = unparen(current)
    if is_node(inner) and inner.kind == "call" then
      local fn = unparen(inner.fn)
      if is_node(fn) and fn.kind == "name" and fn.name == "tostring"
          and #(inner.args or {}) == 1 then
        current = inner.args[1]
      end
    end
  end
  if changed then return current end
  return nil
end

M.strip_case_fold = strip_case_fold
M.same_expr = same_expr

function M.broadcast_block(compiler, call, ctx, parent)
  local b = compiler.builder
  local opcode = call.name == "broadcast" and "event_broadcast" or "event_broadcastandwait"
  local ok, bname = pcall(const, call.args[1], compiler.env)
  local id = b:add(opcode, parent)
  local text = nil
  if ok then
    if type(bname) == "string" then text = bname
    elseif type(bname) == "number" then text = scratch_string(bname)
    elseif type(bname) == "boolean" then text = bname and "true" or "false"
    elseif bname == nil then text = "null" end
  end
  if text ~= nil then
    local bid = ensure_broadcast(text)
    local mid = b:add("event_broadcast_menu", id, {
      shadow = true, fields = { BROADCAST_OPTION = { canonical_broadcast(text), bid } },
    })
    b:set_inputs(id, { BROADCAST_INPUT = { 1, mid } })
  else
    b:set_inputs(id, { BROADCAST_INPUT = compiler:value_input(call.args[1], ctx, id, 10) })
  end
  return { kind = "block", id = id }
end

function M.try_nan_guard(compiler, expr, ctx, parent)
  if compiler.bool_context then return nil end
  local raw_a = unparen(expr.a)
  local raw_b = unparen(expr.b)
  if not (is_node(raw_a) and raw_a.kind == "binop" and raw_a.op == "and") then return nil end
  local cond = unparen(raw_a.a)
  local zero = unparen(raw_a.b)
  if not (is_node(zero) and (zero.kind == "int" or zero.kind == "num") and zero.value == 0) then
    return nil
  end
  if not (is_node(cond) and cond.kind == "binop" and cond.op == "~=") then return nil end
  local x = unparen(cond.a)
  if same_expr(x, cond.b) and same_expr(x, raw_b) then
    return compiler:expr(raw_b, ctx, parent)
  end
  return nil
end

function M.try_expr(compiler, expr, ctx, parent)
  if not is_node(expr) then return nil end
  if expr.kind == "call" then
    local bare = unparen(expr)
    local fn = unparen(bare.fn)
    if is_node(fn) then
      if fn.kind == "name" then
        if fn.name == "tonumber" or fn.name == "to_number" then
          local args = bare.args or {}
          if #args == 2 then
            local ok, base = pcall(const, args[2], compiler.env)
            if not ok or base ~= 10 then fail(bare, "tonumber only supports base 10") end
          elseif #args ~= 1 then
            fail(bare, "tonumber expects one argument")
          end
          return compiler:expr(args[1], ctx, parent)
        end
        if fn.name == "tostring" or fn.name == "to_string" then
          local args = bare.args or {}
          if #args ~= 1 then fail(bare, fn.name .. " expects one argument") end
          local id = compiler.builder:add("operator_join", parent)
          compiler.builder:set_inputs(id, {
            STRING1 = { 1, { 10, "" } },
            STRING2 = compiler:value_input(args[1], ctx, id, 10),
          })
          return { kind = "block", id = id }
        end
      elseif fn.kind == "index" then
        local obj = unparen(fn.obj)
        if is_node(obj) and obj.kind == "name" then
          if obj.name == "math" then
            local math_name, math_call = lib_call(expr, "math")
            if math_name then return try_math(compiler, math_call, math_name, ctx, parent) end
          elseif obj.name == "string" then
            local string_name, string_call = lib_call(expr, "string")
            if string_name then return try_string(compiler, string_call, string_name, ctx, parent) end
          end
        end
      end
    end
    return nil
  end
  if expr.kind == "methodcall" then
    if expr.name == "sub" then
      local args = expr.args or {}
      if #args == 2 and same_expr(args[1], args[2]) then
        return sub_block(compiler, expr, expr.obj, args[1], args[2], ctx, parent)
      end
      if #args ~= 1 and #args ~= 2 then fail(expr, "string.sub expects one or two arguments") end
      return make_substring(compiler, ctx, expr.obj, args[1], args[2], expr)
    end
    if expr.name == "find" then
      local args = expr.args or {}
      if #args < 1 or #args > 3 then fail(expr, "string.find expects one to three arguments") end
      return make_find(compiler, ctx, expr.obj, args[1], args[2], args[3], expr)
    end
    return nil
  end
  return nil
end

return M
end
