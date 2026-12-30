return function(deps)
local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local core = deps.core
local null = core.null
local scratch_string = core.scratch_string

local M = {}

-- ---------------------------------------------------------------------------
-- Block builder and input encoding
-- ---------------------------------------------------------------------------

local Builder = {}
Builder.__index = Builder
local EMPTY = {}
local EMPTY_OPTS = {}
local ID_PREFIX = { "b0000000", "b000000", "b00000", "b0000", "b000", "b00", "b0", "b" }
local tostring = tostring
local block_mt = { __json_block = true }

function Builder.new()
  return setmetatable({ blocks = {}, n = 0, uses_pen = false }, Builder)
end

function Builder:add(opcode, parent, opts)
  local n = self.n + 1
  self.n = n
  local s = tostring(n)
  local id
  if #s >= 8 then id = "b" .. s
  else id = ID_PREFIX[#s] .. s end
  if opcode:byte(1) == 112 and opcode:byte(2) == 101
      and opcode:byte(3) == 110 and opcode:byte(4) == 95 then
    self.uses_pen = true
  end
  opts = opts or EMPTY_OPTS
  local top = opts.topLevel == true
  local b = setmetatable({
    opcode = opcode, next = null, parent = parent or null,
    inputs = EMPTY, fields = EMPTY, shadow = opts.shadow == true,
    topLevel = top,
  }, block_mt)
  if top then b.x = opts.x or 0; b.y = opts.y or 0 end
  if opts.mutation then b.mutation = opts.mutation end
  if opts.fields then b.fields = opts.fields end
  if opts.inputs then b.inputs = opts.inputs end
  self.blocks[id] = b
  return id
end

function Builder:link(prev, nxt)
  if prev and self.blocks[prev] then self.blocks[prev].next = nxt end
end

function Builder:set_inputs(id, inputs)
  self.blocks[id].inputs = inputs or EMPTY
end

local function ref_prim(value, typ)
  return { kind = "prim", value = value, typ = typ or 4 }
end

local function ref_input(ref, default_type, boolean)
  local kind = ref.kind
  if kind == "listobj" then
    ref = { kind = "list", name = ref.name, id = ref.id }
    kind = "list"
  end
  if kind == "prim" then
    local typ = (ref.typ == 4 or ref.typ == 10) and ref.typ or default_type
    return { 1, { typ, scratch_string(ref.value) } }
  end
  if boolean then
    if kind == "block" then return { 2, ref.id } end
    if kind == "var" then return { 2, { 12, ref.name, ref.id } } end
    if kind == "list" then return { 2, { 13, ref.name, ref.id } } end
    if kind == "target" then return { 1, { 10, ref.value or "" } } end
    return { 1, { 10, "" } }
  end
  if kind == "block" then return { 3, ref.id, { default_type, "" } } end
  if kind == "var" then return { 3, { 12, ref.name, ref.id }, { default_type, "" } } end
  if kind == "list" then return { 3, { 13, ref.name, ref.id }, { default_type, "" } } end
  if kind == "target" then return { 1, { 10, ref.value or "" } } end
  return { 1, { default_type, "" } }
end

M.Builder = Builder
M.ref_prim = ref_prim
M.ref_input = ref_input
return M
end
