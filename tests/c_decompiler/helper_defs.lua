-- Tests for src/lua/s2l_helper_defs.lua.
--
--   lua tests/c_decompiler/helper_defs.lua
--
-- Checks that the pure-Lua helper definitions compile with no external
-- references, match the runtime semantics for every helper, and that
-- decorate() inserts only the helpers a module calls after its header.

local function current_dir()
  local sep = package.config:sub(1, 1)
  if io.popen then
    local ok, handle = pcall(io.popen, sep == "\\" and "cd" or "pwd")
    if ok and handle then
      local dir = handle:read("*l")
      handle:close()
      if dir then
        dir = dir:gsub("\r$", "")
        if dir ~= "" then return dir end
      end
    end
  end
  return (os.getenv("PWD") or "."):gsub("[/\\]+$", "")
end

local ROOT = current_dir()
package.path = ROOT .. "/stdlib/?.lua;" .. ROOT .. "/?.lua;" .. ROOT .. "/src/lua/?.lua;" .. package.path

local runtime = require("scratch")
local defs = dofile(ROOT .. "/src/lua/s2l_helper_defs.lua")

local failures = 0
local checks = 0
local function check(ok, message)
  checks = checks + 1
  if not ok then
    failures = failures + 1
    io.stderr:write("FAIL: " .. message .. "\n")
  end
end

local function same_value(a, b)
  if type(a) == "number" and type(b) == "number" then
    if a ~= a and b ~= b then return true end
  end
  return a == b
end

local function show(value)
  if type(value) == "string" then return string.format("%q", value) end
  if type(value) == "number" and value ~= value then return "NaN" end
  return tostring(value)
end

-- -- module shape ------------------------------------------------------------

local EXPECTED_NAMES = {
  "to_number", "nan_zero", "to_string", "truthy", "join", "letter_of", "length", "contains",
  "eq", "neq", "lt", "gt", "gt_num", "le", "ge", "mod", "round",
  "sin", "cos", "tan", "asin", "acos", "atan",
  "list_index_of", "list_item", "list_set", "list_delete_all", "list_remove",
  "list_contains", "list_contents", "list_add", "list_delete", "list_insert",
}
local name_set = {}
for _, name in ipairs(EXPECTED_NAMES) do name_set[name] = true end
check(type(defs) == "table", "module returns a table")
check(type(defs.names) == "table", "names is a table")
check(#defs.names == #EXPECTED_NAMES, "names has the expected count")
for _, name in ipairs(EXPECTED_NAMES) do
  local found = false
  for _, value in ipairs(defs.names) do
    if value == name then found = true break end
  end
  check(found, "names includes " .. name)
  check(defs.defs[name] ~= nil, "defs includes " .. name)
  check(type(defs.defs[name].lines) == "table" and #defs.defs[name].lines > 0,
        "defs lines for " .. name)
end
for name, def in pairs(defs.defs) do
  if not name_set[name] then
    check(def.private == true, "extra def is a private helper: " .. name)
  end
  local source = table.concat(def.lines, "\n")
  local lower_source = string.lower(source)
  check(not lower_source:find("scratch", 1, true), name .. " has no scratch reference")
  check(not lower_source:find("runtime", 1, true), name .. " has no runtime reference")
  check(not source:find("_s2l_", 1, true), name .. " has no generated-name prefix")
end

-- -- load all helpers with no scratch/runtime global accessible -------------

local helper_lines = defs.emit_lines(EXPECTED_NAMES, "")
local helper_code = table.concat(helper_lines, "\n") .. "\nreturn {\n"
for _, name in ipairs(EXPECTED_NAMES) do
  helper_code = helper_code .. "  " .. name .. " = " .. name .. ",\n"
end
helper_code = helper_code .. "}\n"

local sandbox = {}
setmetatable(sandbox, {
  __index = function(_, key)
    if key == "scratch" or key == "runtime" then
      error("helper referenced " .. key, 2)
    end
    return _G[key]
  end,
})

local chunk, load_error = load(helper_code, "helper_defs", "t", sandbox)
check(chunk ~= nil, "all helper definitions compile: " .. tostring(load_error))
local helpers = chunk and chunk() or {}

-- -- value corpus ------------------------------------------------------------

local NIL = {}
local VALUES = {
  0, -0.0, 1, -1, 2, 0.5, -2.5, 2.5, 3.0, 0.1, 3.14159, 100000.123,
  1e15, 1e16, 1e20, 1e21, -1e21, 1e-7, 1e-6, 5e-324,
  2.2250738585072014e-308, 0.30000000000000004, 123456789012345, 2 ^ 53,
  math.huge, -math.huge, 0 / 0,
  "", " ", "  ", "\t", "\n", "0", "1", "2", "-1", "0.5", " 7 ", "  -2.5  ",
  "1e2", "1e-7", "0x10", "0x1p4", "0.0", "000", "Infinity", "+Infinity",
  "-Infinity", "infinity", "NaN", "nan", "abc", "ABC", "Hello", "hello",
  "true", "false", "FALSE", "False", "TRUE", "a", "A", "z", "Z", "10", "2",
  "007", "3.0", ".5", "+5", "1_000", "1e999", "0e999", "~", "!",
  "0b101", "0o17", "0x1p4", "+0x10", "0xFFFFFFFFFFFFFFFF",
  true, false, NIL,
}
local function unnil(value)
  if value == NIL then return nil end
  return value
end

local function check_unary(name, oracle, values)
  local fn = helpers[name]
  for _, raw_value in ipairs(values) do
    local value = unnil(raw_value)
    local expected = oracle(value)
    local got = fn(value)
    check(same_value(got, expected),
      name .. "(" .. show(value) .. ") = " .. show(got) .. ", expected " .. show(expected))
  end
end

check_unary("to_number", function(v) return runtime.num(v) end, VALUES)
check_unary("nan_zero", function(v)
  if type(v) == "number" then return v ~= v and 0 or v end
  return v
end, VALUES)

-- JavaScript Number() radix literals: 0b/0o/0x, no sign, no hex floats.
local RADIX_CASES = {
  { "0b101", 5 }, { "0B101", 5 }, { "0o17", 15 }, { "0O17", 15 },
  { "0x1f", 31 }, { "0X1F", 31 }, { " 0b101 ", 5 }, { "0b101\n", 5 },
  { "0b", 0 }, { "0b2", 0 }, { "0b101.5", 0 }, { "0o8", 0 },
  { "0x", 0 }, { "0x1p4", 0 }, { "+0x10", 0 }, { "-0x10", 0 },
  { "+0b1", 0 }, { "-0b1", 0 }, { "0xFFFFFFFFFFFFFFFF", 2 ^ 64 },
}
for _, case in ipairs(RADIX_CASES) do
  local text, want = case[1], case[2]
  check(same_value(helpers.to_number(text), want),
    "to_number(" .. show(text) .. ") = " .. show(helpers.to_number(text)) ..
      ", expected " .. show(want))
  check(same_value(runtime.num(text), want),
    "runtime.num(" .. show(text) .. ") = " .. show(runtime.num(text)) ..
      ", expected " .. show(want))
end
check_unary("to_string", function(v) return runtime.join(v, "") end, VALUES)
check_unary("truthy", function(v) return runtime.bool(v) end, VALUES)
check_unary("length", function(v) return runtime.length(v) end, VALUES)
check_unary("round", function(v) return runtime.round(v) end, VALUES)
check_unary("sin", function(v) return runtime.sin(v) end, VALUES)
check_unary("cos", function(v) return runtime.cos(v) end, VALUES)
check_unary("tan", function(v) return runtime.tan(v) end, VALUES)
check_unary("asin", function(v) return runtime.asin(v) end, VALUES)
check_unary("acos", function(v) return runtime.acos(v) end, VALUES)
check_unary("atan", function(v) return runtime.atan(v) end, VALUES)

for _, raw_a in ipairs(VALUES) do
  local a = unnil(raw_a)
  for _, raw_b in ipairs(VALUES) do
    local b = unnil(raw_b)
    local label = show(a) .. ", " .. show(b)
    check(same_value(helpers.mod(a, b), runtime.mod(a, b)), "mod(" .. label .. ")")
    check(same_value(helpers.join(a, b), runtime.join(a, b)), "join(" .. label .. ")")
    check(same_value(helpers.contains(a, b), runtime.contains(a, b)), "contains(" .. label .. ")")
    check(same_value(helpers.eq(a, b), runtime.eq(a, b)), "eq(" .. label .. ")")
    check(same_value(helpers.neq(a, b), not runtime.eq(a, b)), "neq(" .. label .. ")")
    check(same_value(helpers.lt(a, b), runtime.lt(a, b)), "lt(" .. label .. ")")
    check(same_value(helpers.gt(a, b), runtime.gt(a, b)), "gt(" .. label .. ")")
    check(same_value(helpers.le(a, b), runtime.le(a, b)), "le(" .. label .. ")")
    check(same_value(helpers.ge(a, b), runtime.ge(a, b)), "ge(" .. label .. ")")
    if type(a) == "number" then
      check(same_value(helpers.gt_num(a, b), runtime.gt(a, b)), "gt_num(" .. label .. ")")
    end
  end
end

local POSITIONS = {
  -1, 0, 1, 2, 3, 4, 1.9, 2.7, 9007199254740992, math.huge, -math.huge, 0 / 0,
  "0", "1", "2", "2.7", "1.9", "last", "all", "", "abc", true, false, NIL,
}
local TEXTS = { "", "a", "A", "z", "abc", "ABC", "Hello", "5", 5, true, false,
                NIL, 0 / 0, math.huge, "welcome message" }
for _, raw_position in ipairs(POSITIONS) do
  local position = unnil(raw_position)
  for _, raw_text in ipairs(TEXTS) do
    local text = unnil(raw_text)
    local label = show(position) .. ", " .. show(text)
    local expected = runtime.letter_of(position, text)
    local got = helpers.letter_of(position, text)
    check(same_value(got, expected), "letter_of(" .. label .. ") = " .. show(got) ..
      ", expected " .. show(expected))
  end
end

-- -- list helpers ------------------------------------------------------------

local function copy_list(list)
  local copy = {}
  for i = 1, #list do copy[i] = list[i] end
  return copy
end

local function same_list(a, b)
  if #a ~= #b then return false end
  for i = 1, #a do
    if not same_value(a[i], b[i]) then return false end
  end
  return true
end

local function list_show(list)
  local parts = {}
  for i = 1, #list do parts[i] = show(list[i]) end
  return "{" .. table.concat(parts, ", ") .. "}"
end

local LIST_BASES = {
  {}, { 1 }, { 1, 2, 3 }, { "1", "2", "3" }, { "a", "b" },
  { "a", "bc", "" }, { 0, 1, 2 }, { 1.5, "2.5", "", "abc", true, false },
  { "0", "1", "true", "false" }, { 1e-7, math.huge, 0 / 0, -1 },
  { "a", 2, true }, { "a", "B", "abc" }, { "10", "2", "abc" },
  { "NaN", "Infinity", "nan" }, { "A", "a" }, { "x", "", " ", "0", "false" },
  { "ab", "a", "bc" },
}
local ITEMS = {
  0, 1, "1", "2", 2.5, "", "a", "A", "B", "b", "BC", "Abc", "NAN", "nan",
  "infinity", "Infinity", "-Infinity", "0.0", " 2 ", true, false, NIL, 0 / 0,
  math.huge,
}
local LIST_INDEXES = {
  -1, 0, 1, 2, 3, 4, 99, 1.9, 2.7, math.huge, -math.huge, 0 / 0,
  "0", "1", "2", "2.9", "last", "all", "", "abc", true, false, NIL,
}

for _, base in ipairs(LIST_BASES) do
  local label = list_show(base)
  check(same_value(helpers.list_contents(base), runtime.list_contents(base)),
    "list_contents(" .. label .. ")")
  for _, raw_item in ipairs(ITEMS) do
    local item = unnil(raw_item)
    local expected_index = runtime.list_index_of(base, item)
    local got_index = helpers.list_index_of(base, item)
    check(same_value(got_index, expected_index),
      "list_index_of(" .. label .. ", " .. show(item) .. ")")
    local expected_has = runtime.list_contains(base, item)
    local got_has = helpers.list_contains(base, item)
    check(same_value(got_has, expected_has),
      "list_contains(" .. label .. ", " .. show(item) .. ")")
  end
  for _, raw_index in ipairs(LIST_INDEXES) do
    local index = unnil(raw_index)
    local label2 = label .. ", " .. show(index)
    check(same_value(helpers.list_item(base, index), runtime.list_item(base, index)),
      "list_item(" .. label2 .. ")")

    local runtime_list = copy_list(base)
    local helper_list = copy_list(base)
    runtime.list_set(runtime_list, index, "v")
    helpers.list_set(helper_list, index, "v")
    check(same_list(helper_list, runtime_list), "list_set(" .. label2 .. ")")

    runtime_list = copy_list(base)
    helper_list = copy_list(base)
    runtime.list_remove(runtime_list, index)
    helpers.list_remove(helper_list, index)
    check(same_list(helper_list, runtime_list), "list_remove(" .. label2 .. ")")

    runtime_list = copy_list(base)
    helper_list = copy_list(base)
    runtime.list_delete(runtime_list, index)
    helpers.list_delete(helper_list, index)
    check(same_list(helper_list, runtime_list), "list_delete(" .. label2 .. ")")

    runtime_list = copy_list(base)
    helper_list = copy_list(base)
    runtime.list_insert(runtime_list, index, "v")
    helpers.list_insert(helper_list, index, "v")
    check(same_list(helper_list, runtime_list), "list_insert(" .. label2 .. ")")

    runtime_list = copy_list(base)
    helper_list = copy_list(base)
    runtime.list_add(runtime_list, "v")
    helpers.list_add(helper_list, "v")
    check(same_list(helper_list, runtime_list), "list_add(" .. label .. ")")
  end
  local runtime_list = copy_list(base)
  local helper_list = copy_list(base)
  runtime.list_delete_all(runtime_list)
  helpers.list_delete_all(helper_list)
  check(same_list(helper_list, runtime_list), "list_delete_all(" .. label .. ")")
end

do
  local function linear_index(list, item)
    for i = 1, #list do
      if list[i] == item or runtime.eq(list[i], item) then return i end
    end
    return 0
  end
  local large = { "alpha", "beta", "gamma", "42", "true", "Infinity", "NaN", "dup", "DUP" }
  for i = 10, 40 do large[i] = "f" .. i end
  local probes = { "ALPHA", "beta", 42, "42", "true", true, "Infinity", math.huge,
    "NaN", 0 / 0, "dup", "DUP", "missing", "", false, 0 }
  local function check_large(label)
    for _, item in ipairs(probes) do
      local expected = linear_index(large, item)
      check(helpers.list_index_of(large, item) == expected,
        "large list_index_of " .. label .. " " .. show(item))
      check(runtime.list_index_of(large, item) == expected,
        "runtime large list_index_of " .. label .. " " .. show(item))
      check(helpers.list_contains(large, item) == (expected > 0),
        "large list_contains " .. label .. " " .. show(item))
    end
  end
  check_large("initial")
  helpers.list_set(large, 1, "omega")
  runtime.list_set(large, 1, "omega")
  check_large("set")
  helpers.list_add(large, "tail")
  runtime.list_add(large, "tail")
  check_large("add")
  helpers.list_remove(large, 2)
  runtime.list_remove(large, 2)
  check_large("remove")
  helpers.list_insert(large, 1, "head")
  runtime.list_insert(large, 1, "head")
  check_large("insert")
  helpers.list_delete_all(large)
  runtime.list_delete_all(large)
  check_large("clear")
end

do
  local big_a, big_b = {}, {}
  for i = 1, 200000 do
    big_a[i] = i
    big_b[i] = i
  end
  runtime.list_add(big_a, "x")
  helpers.list_add(big_b, "x")
  check(same_list(big_a, big_b), "list_add stops at 200000 items")
  runtime.list_insert(big_a, 1, "y")
  helpers.list_insert(big_b, 1, "y")
  check(same_list(big_a, big_b), "list_insert trims beyond 200000 items")
end

-- -- emit_lines and decorate ------------------------------------------------

local emitted_eq = defs.emit_lines({ eq = true }, "")
local emitted_text = table.concat(emitted_eq, "\n")
check(emitted_text:find("local function eq(", 1, true) ~= nil, "emit_lines emits eq")
check(emitted_text:find("local function compare_values(", 1, true) ~= nil,
  "emit_lines emits eq dependencies")
check(emitted_text:find("local function lt(", 1, true) == nil,
  "emit_lines omits unused helpers")
check(table.concat(defs.emit_lines({ "lt" }, ""), "\n") ==
      table.concat(defs.emit_lines({ "lt" }, ""), "\n"),
  "emit_lines is deterministic")
local indented = defs.emit_lines({ "length" }, "  ")
local indented_ok = true
for _, line in ipairs(indented) do
  if line ~= "" and line:sub(1, 2) ~= "  " then indented_ok = false end
end
check(indented_ok, "emit_lines applies indentation")
check(table.concat(defs.emit_lines({ "eq" }, "    "), "\n"):find("    local function trim_from", 1, true) ~= nil,
  "emit_lines indents dependencies")

local delete_lines = defs.emit_lines({ "list_delete" }, "")
delete_lines[#delete_lines + 1] = "return { list_delete = list_delete }"
local delete_chunk, delete_error = load(table.concat(delete_lines, "\n") .. "\n",
  "emit_delete", "t", sandbox)
check(delete_chunk ~= nil, "emit_lines emits list_delete with its dependency: " .. tostring(delete_error))
if delete_chunk then
  local delete_fn = delete_chunk()
  local list = { "a", "b" }
  delete_fn.list_delete(list, 1)
  check(#list == 1 and list[1] == "b", "emitted list_delete removes the item")
end

local project_lines = defs.project_lines()
local project_source = table.concat(project_lines, "\n")
local lower_project = string.lower(project_source)
check(#project_lines < 1000, "project helpers module stays under 1000 lines")
check(not lower_project:find("scratch", 1, true) and
      not lower_project:find("runtime", 1, true),
  "project helpers module has no scratch or runtime references")
check(not project_source:find("_s2l_", 1, true),
  "project helpers module has natural local names")
check(not project_source:find("goto", 1, true) and
      not project_source:find("//", 1, true),
  "project helpers module avoids goto and // for LuaJIT compatibility")
check(project_source:find("math.tointeger and math.tointeger", 1, true) ~= nil,
  "project helpers module guards math.tointeger for LuaJIT")
local clean_lines = true
for _, line in ipairs(project_lines) do
  if string.match(line, "%s+$") ~= nil then clean_lines = false end
end
check(clean_lines, "project helpers module has no trailing whitespace")
local project_chunk, project_error = load(project_source, "helpers", "t", setmetatable({}, { __index = _G }))
check(project_chunk ~= nil, "project helpers module compiles: " .. tostring(project_error))
local helpers_table = project_chunk and project_chunk()
for _, name in ipairs(defs.names) do
  check(helpers_table ~= nil and type(helpers_table[name]) == "function",
    "project helpers module exports " .. name)
end
local jit_math = setmetatable({}, {
  __index = function(_, key)
    if key == "tointeger" then return nil end
    return math[key]
  end,
})
local jit_env = setmetatable({ math = jit_math }, { __index = _G })
local jit_chunk, jit_error = load(project_source, "helpers_jit", "t", jit_env)
check(jit_chunk ~= nil, "project helpers module compiles without math.tointeger: " .. tostring(jit_error))
local jit_table = jit_chunk and jit_chunk()
check(jit_table ~= nil and jit_table.to_string(2 ^ 53) == "9007199254740992",
  "to_string formats large integers without math.tointeger")

local module_lines = {
  "-- Generated by scratch2lua.",
  "-- a leading comment",
  'local scratch = require("scratch")',
  "",
  "local obj = { lt = function() return false end }",
  "local function f(self)",
  "  if eq(self.vars.a, 2) and not self:contains(1) and not obj.lt(1) then",
  "    return list_contents(self.lists.x)",
  "  end",
  "  -- lt(1, 2) is only a comment",
  '  local s = "gt(1, 2)"',
  "  return neq(1, 2)",
  "end",
  "return f",
}
local before = table.concat(module_lines, "\n")
local decorated = defs.decorate(module_lines)
local after = table.concat(decorated, "\n")
check(table.concat(module_lines, "\n") == before, "decorate does not mutate its input")
check(#decorated > #module_lines, "decorate inserts helper lines")
local header_index, first_code_index
for i, line in ipairs(decorated) do
  if line:find("local scratch = require", 1, true) then header_index = i end
  if first_code_index == nil and line:find("local obj = ", 1, true) then first_code_index = i end
end
check(header_index ~= nil and first_code_index ~= nil and first_code_index > header_index,
  "decorate keeps the header before the module code")
local helper_start
for i, line in ipairs(decorated) do
  if line:find("^local helpers = require%(\"helpers\"%)", 1) then helper_start = i break end
end
check(helper_start ~= nil and helper_start > header_index and helper_start < first_code_index,
  "decorate inserts helper aliases after the header and before the first code line")
check(after:find('local helpers = require("helpers")', 1, true) ~= nil,
  "decorate requires the shared helpers module")
check(after:find("local eq = helpers.eq", 1, true) ~= nil, "decorate aliases called eq")
check(after:find("local neq = helpers.neq", 1, true) ~= nil, "decorate aliases called neq")
check(after:find("local list_contents = helpers.list_contents", 1, true) ~= nil,
  "decorate aliases called list_contents")
check(after:find("local lt = helpers.lt", 1, true) == nil, "decorate skips comment-only calls")
check(after:find("local gt = helpers.gt", 1, true) == nil, "decorate skips string-only calls")
check(after:find("local contains = helpers.contains", 1, true) == nil,
  "decorate ignores method calls")
check(after:find("local function eq(", 1, true) == nil and
      after:find("local function trim_from(", 1, true) == nil,
  "decorate keeps helper bodies out of modules")

local decorated_env = setmetatable({
  require = function(name)
    if name == "scratch" then return {} end
    assert(name == "helpers", "unexpected require: " .. tostring(name))
    return helpers_table
  end,
}, { __index = _G })
local decorated_chunk, decorated_error = load(after, "decorated_module", "t", decorated_env)
check(decorated_chunk ~= nil, "decorated module compiles: " .. tostring(decorated_error))
if decorated_chunk then
  local fn = decorated_chunk()
  local fake = setmetatable({
    vars = { a = 2 },
    lists = { x = { "a", "b" } },
  }, { __index = { contains = function() return false end } })
  check(fn(fake) == "ab", "decorated helpers execute correctly")
end

local runtime_header = {
  "-- comment",
  'local runtime = require("scratch")',
  "-- another comment",
  "return eq(1, 1)",
}
local runtime_decorated = defs.decorate(runtime_header)
local runtime_code_index
for i, line in ipairs(runtime_decorated) do
  if line == "return eq(1, 1)" then runtime_code_index = i end
end
check(runtime_code_index ~= nil and runtime_code_index > 2,
  "decorate accepts a runtime header and following comments")
check(table.concat(runtime_decorated, "\n"):find("local eq = helpers.eq", 1, true) ~= nil,
  "decorate handles runtime header modules")
local no_helpers = defs.decorate({
  "-- Generated by scratch2lua.",
  'local scratch = require("scratch")',
  "",
  "return { x = 1 }",
})
check(table.concat(no_helpers, "\n") == table.concat({
  "-- Generated by scratch2lua.",
  'local scratch = require("scratch")',
  "",
  "return { x = 1 }",
}, "\n"), "decorate leaves helper-free modules unchanged")

-- -- function-local helper aliases -------------------------------------------

local counts = defs.scan_bare_call_counts(table.concat({
  "local a = eq(1, 2)",
  "-- eq(3, 4) in a comment",
  'local s = "eq(5, 6)"',
  "local b = obj.eq(7, 8)",
  "local c = self:eq(9, 10)",
  "return eq(a, b) + eq(c, 1)",
}, "\n"), defs.helper_by_len)
check(counts.eq == 3, "scan_bare_call_counts counts bare calls only")
check(counts.gt == nil, "scan_bare_call_counts ignores unused helpers")

local helper_locals = require("s2l_helper_locals")
local body = {
  "  local x = to_number(1) + to_number(2)",
  "  return eq(x, 1) + eq(x, 2)",
}
local aliased = helper_locals.insert(body, "  ", {})
check(#aliased == #body + 2, "helper_locals aliases each repeated helper")
check(aliased[1] == "  local eq = eq" and aliased[2] == "  local to_number = to_number",
  "helper_locals sorts aliases before the body")
check(aliased[3] == body[1] and aliased[4] == body[2], "helper_locals keeps body lines")
local single = helper_locals.insert({ "  return eq(1, 2)" }, "  ", {})
check(#single == 1, "helper_locals skips single-use helpers")
local shadowed = helper_locals.insert({ "  return eq(1, 2) + eq(3, 4)" }, "  ", { eq = true })
check(#shadowed == 1, "helper_locals skips parameter-shadowed helpers")

if failures > 0 then
  io.stderr:write(string.format("%d of %d checks failed\n", failures, checks))
  os.exit(1)
end
print(string.format("helper_defs: %d checks passed", checks))
