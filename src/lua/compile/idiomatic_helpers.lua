-- Local helper functions introduced by the decompiler, lowered to the Scratch
-- blocks they stand for.  The decompiler emits top-level `local function`
-- definitions whose bodies are pure Lua; the project loader drops the
-- definitions and tags resolved calls with the helper name, so each call is
-- matched here by name and arity and lowered directly to Scratch blocks.

return function(deps)
local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local core = deps.core
local fail = core.fail
local null = core.null
local M = {}

local function check_arity(call, name, fn, expected)
  local proto = fn and fn.proto
  local params = proto and proto.params
  local defined = type(params) == "table" and #params or (proto and proto.nparams)
  if defined ~= nil and defined ~= expected then
    fail(call, "helper '" .. name .. "' is defined with " .. tostring(defined) ..
      (defined == 1 and " parameter; expected " or " parameters; expected ") ..
      tostring(expected))
  end
  local got = call.args and #call.args or 0
  if got ~= expected then
    fail(call, "helper '" .. name .. "' expects " .. tostring(expected) ..
      (expected == 1 and " argument, got " or " arguments, got ") .. tostring(got))
  end
end

local function add(compiler, opcode, parent, fields)
  return compiler.builder:add(opcode, parent, fields and { fields = fields } or nil)
end

local function block(id)
  return { kind = "block", id = id }
end

local function no_input_block(compiler, opcode, parent, fields)
  return block(add(compiler, opcode, parent, fields))
end

local EXPR = {}
local STMT = {}

local function expr(name, arity, lower)
  EXPR[name] = { arity = arity, lower = lower }
end

local function stmt(name, arity, lower)
  STMT[name] = { arity = arity, lower = lower }
end

local function unary_value(opcode, input_name, default_type)
  return function(compiler, call, ctx, parent, args)
    local id = add(compiler, opcode, parent)
    compiler.builder:set_inputs(id, {
      [input_name] = compiler:value_input(args[1], ctx, id, default_type),
    })
    return block(id)
  end
end

local function binary_value(opcode, first_name, second_name, default_type)
  return function(compiler, call, ctx, parent, args)
    local id = add(compiler, opcode, parent)
    compiler.builder:set_inputs(id, {
      [first_name] = compiler:value_input(args[1], ctx, id, default_type),
      [second_name] = compiler:value_input(args[2], ctx, id, default_type),
    })
    return block(id)
  end
end

local function comparison_arg(compiler, arg, ctx)
  return compiler:idiomatic_case_fold_operand(arg, ctx) or arg
end

local function comparison_binary(opcode)
  return function(compiler, call, ctx, parent, args)
    local id = add(compiler, opcode, parent)
    compiler.builder:set_inputs(id, {
      OPERAND1 = compiler:value_input(comparison_arg(compiler, args[1], ctx), ctx, id, 10),
      OPERAND2 = compiler:value_input(comparison_arg(compiler, args[2], ctx), ctx, id, 10),
    })
    return block(id)
  end
end

local function negated_binary(opcode)
  return function(compiler, call, ctx, parent, args)
    local notid = add(compiler, "operator_not", parent)
    local cmpid = add(compiler, opcode, notid)
    compiler.builder:set_inputs(cmpid, {
      OPERAND1 = compiler:value_input(comparison_arg(compiler, args[1], ctx), ctx, cmpid, 10),
      OPERAND2 = compiler:value_input(comparison_arg(compiler, args[2], ctx), ctx, cmpid, 10),
    })
    compiler.builder:set_inputs(notid, { OPERAND = { 2, cmpid } })
    return block(notid)
  end
end

local function mathop(op)
  return function(compiler, call, ctx, parent, args)
    local id = add(compiler, "operator_mathop", parent, { OPERATOR = { op, null } })
    compiler.builder:set_inputs(id, {
      NUM = compiler:value_input(args[1], ctx, id, 4),
    })
    return block(id)
  end
end

local function list_value_block(opcode, input_name, default_type)
  return function(compiler, call, ctx, parent, args)
    local l = compiler:list_from(args[1], ctx, parent)
    local id = add(compiler, opcode, parent, { LIST = { l.name, l.id } })
    if input_name then
      compiler.builder:set_inputs(id, {
        [input_name] = compiler:value_input(args[2], ctx, id, default_type),
      })
    end
    return block(id)
  end
end

-- -- expressions -------------------------------------------------------------

expr("to_number", 1, function(compiler, call, ctx, parent, args)
  return compiler:expr(args[1], ctx, parent)
end)

expr("nan_zero", 1, function(compiler, call, ctx, parent, args)
  return compiler:expr(args[1], ctx, parent)
end)

expr("to_string", 1, function(compiler, call, ctx, parent, args)
  local id = add(compiler, "operator_join", parent)
  compiler.builder:set_inputs(id, {
    STRING1 = { 1, { 10, "" } },
    STRING2 = compiler:value_input(args[1], ctx, id, 10),
  })
  return block(id)
end)

expr("join", 2, binary_value("operator_join", "STRING1", "STRING2", 10))

expr("letter_of", 2, function(compiler, call, ctx, parent, args)
  local id = add(compiler, "operator_letter_of", parent)
  compiler.builder:set_inputs(id, {
    LETTER = compiler:value_input(args[1], ctx, id, 4),
    STRING = compiler:value_input(args[2], ctx, id, 10),
  })
  return block(id)
end)

expr("length", 1, function(compiler, call, ctx, parent, args)
  local l = compiler:resolve_list(args[1], ctx)
  if l then
    return no_input_block(compiler, "data_lengthoflist", parent, { LIST = { l.name, l.id } })
  end
  local id = add(compiler, "operator_length", parent)
  compiler.builder:set_inputs(id, {
    STRING = compiler:value_input(args[1], ctx, id, 10),
  })
  return block(id)
end)

expr("contains", 2, binary_value("operator_contains", "STRING1", "STRING2", 10))

expr("lt", 2, comparison_binary("operator_lt"))
expr("gt", 2, comparison_binary("operator_gt"))
expr("gt_num", 2, comparison_binary("operator_gt"))
expr("eq", 2, comparison_binary("operator_equals"))
expr("le", 2, negated_binary("operator_gt"))
expr("ge", 2, negated_binary("operator_lt"))
expr("neq", 2, negated_binary("operator_equals"))

expr("sin", 1, mathop("sin"))
expr("cos", 1, mathop("cos"))
expr("tan", 1, mathop("tan"))
expr("asin", 1, mathop("asin"))
expr("acos", 1, mathop("acos"))
expr("atan", 1, mathop("atan"))

expr("list_index_of", 2, list_value_block("data_itemnumoflist", "ITEM", 10))
expr("list_item", 2, list_value_block("data_itemoflist", "INDEX", 4))
expr("list_contains", 2, list_value_block("data_listcontainsitem", "ITEM", 10))
expr("list_contents", 1, list_value_block("data_listcontents"))
expr("list_length", 1, list_value_block("data_lengthoflist"))

expr("random", 2, binary_value("operator_random", "FROM", "TO", 4))
expr("round", 1, unary_value("operator_round", "NUM", 4))
expr("mod", 2, binary_value("operator_mod", "NUM1", "NUM2", 4))

expr("truthy", 1, function(compiler, call, ctx, parent, args)
  fail(call, "helper 'truthy' is only valid in a boolean condition; Scratch has no boolean value block")
end)

-- -- statements --------------------------------------------------------------

stmt("list_set", 3, function(compiler, call, ctx, parent, args)
  local l = compiler:list_from(args[1], ctx, parent)
  local id = add(compiler, "data_replaceitemoflist", parent, { LIST = { l.name, l.id } })
  compiler.builder:set_inputs(id, {
    INDEX = compiler:value_input(args[2], ctx, id, 4),
    ITEM = compiler:value_input(args[3], ctx, id, 10),
  })
  return { first = id, last = id }
end)

stmt("list_replace", 3, STMT.list_set.lower)

stmt("list_remove", 2, function(compiler, call, ctx, parent, args)
  local l = compiler:list_from(args[1], ctx, parent)
  local id = add(compiler, "data_deleteoflist", parent, { LIST = { l.name, l.id } })
  compiler.builder:set_inputs(id, {
    INDEX = compiler:value_input(args[2], ctx, id, 4),
  })
  return { first = id, last = id }
end)

stmt("list_delete", 2, STMT.list_remove.lower)

stmt("list_delete_all", 1, function(compiler, call, ctx, parent, args)
  local l = compiler:list_from(args[1], ctx, parent)
  local id = add(compiler, "data_deletealloflist", parent, { LIST = { l.name, l.id } })
  return { first = id, last = id }
end)

stmt("list_add", 2, function(compiler, call, ctx, parent, args)
  local l = compiler:list_from(args[1], ctx, parent)
  local id = add(compiler, "data_addtolist", parent, { LIST = { l.name, l.id } })
  compiler.builder:set_inputs(id, {
    ITEM = compiler:value_input(args[2], ctx, id, 10),
  })
  return { first = id, last = id }
end)

stmt("list_insert", 3, function(compiler, call, ctx, parent, args)
  local l = compiler:list_from(args[1], ctx, parent)
  local id = add(compiler, "data_insertatlist", parent, { LIST = { l.name, l.id } })
  compiler.builder:set_inputs(id, {
    INDEX = compiler:value_input(args[2], ctx, id, 4),
    ITEM = compiler:value_input(args[3], ctx, id, 10),
  })
  return { first = id, last = id }
end)

local function show_hide(name)
  return function(compiler, call, ctx, parent, args)
    local id = compiler:show_hide_stmt(name, args, ctx, parent, false)
    return { first = id, last = id }
  end
end

stmt("show_variable", 1, show_hide("show_variable"))
stmt("hide_variable", 1, show_hide("hide_variable"))
stmt("show_list", 1, show_hide("show_list"))
stmt("hide_list", 1, show_hide("hide_list"))

-- -- dispatch ----------------------------------------------------------------

M.HELPERS = {}
for name, spec in pairs(EXPR) do
  M.HELPERS[name] = { kind = "expr", arity = spec.arity }
end
for name, spec in pairs(STMT) do
  M.HELPERS[name] = { kind = "stmt", arity = spec.arity }
end

function M.is_helper_name(name)
  return M.HELPERS[name] ~= nil
end

function M.try_expr(compiler, name, call, fn, ctx, parent)
  local spec = EXPR[name]
  if spec then
    check_arity(call, name, fn, spec.arity)
    return spec.lower(compiler, call, ctx, parent, call.args or {})
  end
  if STMT[name] then
    fail(call, "helper '" .. name .. "' is a statement and does not return a value")
  end
  return nil
end

function M.try_stmt(compiler, name, call, fn, ctx, parent)
  local spec = STMT[name]
  if spec then
    check_arity(call, name, fn, spec.arity)
    return spec.lower(compiler, call, ctx, parent, call.args or {})
  end
  if EXPR[name] then
    fail(call, "helper '" .. name .. "' returns a value and cannot be called as a statement")
  end
  return nil
end

function M.bool_input(compiler, name, call, fn, ctx, owner)
  if name ~= "truthy" then return nil end
  check_arity(call, name, fn, EXPR.truthy.arity)
  return compiler:bool_input(call.args[1], ctx, owner)
end

return M
end
