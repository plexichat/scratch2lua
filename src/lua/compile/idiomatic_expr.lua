-- Idiomatic expression forms (math, string, list operations) lowered to
-- Scratch operator blocks.

return function(deps)
local core = deps.core
local fail = core.fail
local is_node = core.is_node
local unparen = core.unparen
local null = core.null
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

local function sub_block(compiler, node, str, first, last, ctx, parent)
  if first == nil or last == nil or not same_expr(first, last) then
    fail(node, "string.sub with different start and end indices is not supported (Scratch has only the letter-of block, no substring)")
  end
  local b = compiler.builder
  local id = b:add("operator_letter_of", parent)
  b:set_inputs(id, {
    LETTER = compiler:value_input(first, ctx, id, 4),
    STRING = compiler:value_input(str, ctx, id, 10),
  })
  return { kind = "block", id = id }
end

local function try_string(compiler, call, name, ctx, parent)
  if name == "sub" then
    if #call.args ~= 3 then
      fail(call, "string.sub needs three arguments with matching start and end indices (Scratch has only the letter-of block, no substring)")
    end
    return sub_block(compiler, call, call.args[1], call.args[2], call.args[3], ctx, parent)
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

function M.try_expr(compiler, expr, ctx, parent)
  if not is_node(expr) then return nil end
  if expr.kind == "call" then
    local bare = unparen(expr)
    local fn = unparen(bare.fn)
    if is_node(fn) and fn.kind == "name" and fn.name == "tonumber" then
      if #(bare.args or {}) ~= 1 then fail(bare, "tonumber expects one argument") end
      return compiler:expr(bare.args[1], ctx, parent)
    end
    local math_name, math_call = lib_call(expr, "math")
    if math_name then return try_math(compiler, math_call, math_name, ctx, parent) end
    local string_name, string_call = lib_call(expr, "string")
    if string_name then return try_string(compiler, string_call, string_name, ctx, parent) end
    return nil
  end
  if expr.kind == "methodcall" then
    if expr.name == "sub" then
      if #expr.args ~= 2 then
        fail(expr, "string.sub needs matching start and end indices (Scratch has only the letter-of block, no substring)")
      end
      return sub_block(compiler, expr, expr.obj, expr.args[1], expr.args[2], ctx, parent)
    end
    return nil
  end
  return nil
end

return M
end
