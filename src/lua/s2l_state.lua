-- Shared host configuration, layout limits, and classification state for the
-- Scratch .sb3 -> canonical Lua decompiler modules.

local M = {}

M.OUT = S2L_OUT_DIR
M.PROJECT = S2L_PROJECT
M.ASSETS = S2L_ASSETS or {}
M.ORDER = s2l_order or {}

M.KEYWORDS = {
  ["and"] = true, ["break"] = true, ["do"] = true, ["else"] = true,
  ["elseif"] = true, ["end"] = true, ["false"] = true, ["for"] = true,
  ["function"] = true, ["goto"] = true, ["if"] = true, ["in"] = true,
  ["local"] = true, ["nil"] = true, ["not"] = true, ["or"] = true,
  ["repeat"] = true, ["return"] = true, ["then"] = true, ["true"] = true,
  ["until"] = true, ["while"] = true,
}

-- Layout limits.  SCRIPT_LINE_CAP is the most lines any generated script file
-- may have; DATA_LIST_ITEMS and DATA_STRING_BYTES are the sizes at which a
-- literal stops being readable in place and becomes a data file instead.
M.SCRIPT_LINE_CAP = 1000
M.DATA_LIST_ITEMS = 64
M.DATA_STRING_BYTES = 1024
M.DATA_LITERAL_LINES = 200

-- Variables whose every write is an actual Lua number, by target name. A write
-- to one of them can go straight into the value and numeric-shadow tables:
-- there is no coercion to perform, so the runtime call buys nothing. One table
-- holds them all so the chunk stays inside Lua's 200-local limit.
--
-- no_raw holds the subset of those whose canonical value is never read either:
-- nothing stringifies or compares them as text anywhere in the project, so the
-- numeric shadow is the only value anything observes and the store into the
-- canonical table is dead weight. escape collects, per target, every variable
-- a raw or string read touched during a discovery pass over the same emitter.
M.CLASS = { number = {}, strict = {}, global_number = {}, global_strict = {},
            active_number = {}, active_strict = {},
            no_raw = {}, active_no_raw = {}, escape = {}, escape_active = nil,
            foreach_writes = {} }

M.emit_util = {}

-- Filled before the first module is emitted: a list is numeric when its items
-- and every write to it are numbers (or non-empty numeric strings), and a
-- number-list when every item is an actual Lua number.
M.NUMERIC_GLOBAL_LISTS = {}
M.NUMERIC_LOCAL_LISTS = {}
M.NUMBER_GLOBAL_LISTS = {}
M.NUMBER_LOCAL_LISTS = {}

-- The list tables of the target whose files are being emitted.
M.ACTIVE_LOCAL_LISTS = {}
M.ACTIVE_LOCAL_NUMBER_LISTS = {}

function M.list_is_numeric(owner, name)
  if owner == 'global' then return M.NUMERIC_GLOBAL_LISTS[name] == true end
  return M.ACTIVE_LOCAL_LISTS[name] == true
end

function M.list_is_number(owner, name)
  if owner == 'global' then return M.NUMBER_GLOBAL_LISTS[name] == true end
  return M.ACTIVE_LOCAL_NUMBER_LISTS[name] == true
end

return M
