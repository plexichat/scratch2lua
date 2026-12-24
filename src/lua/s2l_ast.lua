-- AST expression and statement constructors for the block compiler.

local M = {}

local function lit(value) return { k = 'lit', value = value } end
local function hex(value) return { k = 'hex', value = value } end
local function var(owner, name) return { k = 'var', owner = owner, name = name } end
local function list(owner, name) return { k = 'list', owner = owner, name = name } end
local function prop(name) return { k = 'prop', name = name } end
local function index(base, idx) return { k = 'index', base = base, index = idx } end
local function len(value) return { k = 'len', value = value } end
local function table_expr(items) return { k = 'table', items = items or {} } end
local function bin(op, left, right) return { k = 'bin', op = op, left = left, right = right } end
local function coalesce(a, b) return { k = 'coalesce', left = a, right = b } end
local function un(op, value) return { k = 'un', op = op, value = value } end
local function call(name, args) return { k = 'call', name = name, args = args or {} } end
local function method(name, args) return { k = 'method', name = name, args = args or {} } end
local function tcall(name, args) return { k = 'tcall', name = name, args = args or {} } end
local function bool(value) return { k = 'bool', value = value } end
local function param(name, ptype, ref) return { k = 'param', name = name, ptype = ptype, ref = ref } end
local function unsupported(opcode) return { k = 'unsupported', opcode = opcode } end

local function stmt_call(name, args) return { k = 'call', name = name, args = args or {} } end
local function stmt_method(name, args) return { k = 'method', name = name, args = args or {} } end
local function stmt_tcall(name, args) return { k = 'tcall', name = name, args = args or {} } end
local function stmt_setvar(owner, name, value) return { k = 'setvar', owner = owner, name = name, value = value } end
local function stmt_changevar(owner, name, value) return { k = 'changevar', owner = owner, name = name, value = value } end
local function stmt_assign(target, value) return { k = 'assign', target = target, value = value } end
local function stmt_if(cond, body, orelse) return { k = 'if', cond = cond, body = body or {}, orelse = orelse or {} } end
local function stmt_repeat(count, body) return { k = 'repeat', count = count, body = body or {} } end
local function stmt_forever(body) return { k = 'forever', body = body or {} } end
local function stmt_repeat_until(cond, body) return { k = 'repeat_until', cond = cond, body = body or {} } end
local function stmt_while(cond, body) return { k = 'while', cond = cond, body = body or {} } end
local function stmt_wait_until(cond) return { k = 'wait_until', cond = cond } end
local function stmt_foreach(owner, name, list_expr, count_expr, body)
  return { k = 'foreach', owner = owner, name = name, list_expr = list_expr,
           count_expr = count_expr, body = body or {} }
end
local function stmt_callproc(key, args) return { k = 'callproc', key = key, args = args or {} } end
local function stmt_unsupported(opcode) return { k = 'unsupported', opcode = opcode } end

local function walk_expr(expr, fn)
  if type(expr) ~= 'table' then return end
  fn(expr)
  local k = expr.k
  if k == 'bin' then
    walk_expr(expr.left, fn)
    walk_expr(expr.right, fn)
  elseif k == 'un' or k == 'len' or k == 'bool' then walk_expr(expr.value, fn)
  elseif k == 'call' or k == 'method' or k == 'tcall' then
    for _, arg in ipairs(expr.args or {}) do walk_expr(arg, fn) end
  elseif k == 'index' then
    walk_expr(expr.base, fn); walk_expr(expr.index, fn)
  elseif k == 'listr' then
    walk_expr(expr.list, fn); walk_expr(expr.idx, fn)
  elseif k == 'coalesce' then
    walk_expr(expr.left, fn); walk_expr(expr.right, fn)
  elseif k == 'table' then
    for _, item in ipairs(expr.items or {}) do walk_expr(item, fn) end
  end
end

M.lit = lit
M.hex = hex
M.var = var
M.list = list
M.prop = prop
M.index = index
M.len = len
M.table_expr = table_expr
M.bin = bin
M.coalesce = coalesce
M.un = un
M.call = call
M.method = method
M.tcall = tcall
M.bool = bool
M.param = param
M.unsupported = unsupported
M.stmt_call = stmt_call
M.stmt_method = stmt_method
M.stmt_tcall = stmt_tcall
M.stmt_setvar = stmt_setvar
M.stmt_changevar = stmt_changevar
M.stmt_assign = stmt_assign
M.stmt_if = stmt_if
M.stmt_repeat = stmt_repeat
M.stmt_forever = stmt_forever
M.stmt_repeat_until = stmt_repeat_until
M.stmt_while = stmt_while
M.stmt_wait_until = stmt_wait_until
M.stmt_foreach = stmt_foreach
M.stmt_callproc = stmt_callproc
M.stmt_unsupported = stmt_unsupported
M.walk_expr = walk_expr

return M
