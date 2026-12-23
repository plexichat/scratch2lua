-- Compile every tests/lua_to_sb3/fixtures/*.lua with the C compiler and run
-- the resulting .sb3 under scratch-vm, checking the expected final state.
--
--   lua tests/lua_to_sb3/run.lua [--compile-host PATH] [--node PATH]
--
-- The expectations are the same table the old test suite used.  No Python
-- is involved: the compiler is tests/c/compile_host, the reference is
-- tests/lua_to_sb3/run_sb3.js.

local is_windows = package.config:sub(1, 1) == "\\"

local function msys_to_windows(path)
  local drive, rest = path:match("^/([%a])/(.*)$")
  if drive then return drive:upper() .. ":/" .. rest end
  drive, rest = path:match("^/cygdrive/([%a])/(.*)$")
  if drive then return drive:upper() .. ":/" .. rest end
  return path
end

local function native(path)
  if is_windows then
    path = msys_to_windows(path)
    return (path:gsub("/", "\\"))
  end
  return path
end

local function home_dir()
  if is_windows then
    local profile = os.getenv("USERPROFILE")
    if profile and profile ~= "" then return profile end
  end
  return os.getenv("HOME") or os.getenv("USERPROFILE") or ""
end

local function quote(text)
  if text:find(" ", 1, true) then return '"' .. text .. '"' end
  return text
end

local function resolve_exe(path)
  local handle = io.open(native(path), "rb")
  if handle then handle:close(); return path end
  handle = io.open(native(path .. ".exe"), "rb")
  if handle then handle:close(); return path .. ".exe" end
  return path
end

-- Some Lua builds register io.popen as a stub that raises instead of omitting
-- it, so the call is pcall'd and the shell's PWD is the fallback.
local function current_dir()
  if io.popen then
    local ok, handle = pcall(io.popen, is_windows and "cd" or "pwd")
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

local function temp_dir()
  local dir = nil
  if is_windows then
    for _, candidate in ipairs({ os.getenv("TEMP"), os.getenv("TMP"), os.getenv("TMPDIR") }) do
      if candidate and candidate ~= "" and (candidate:find(":", 1, true) or candidate:find("\\", 1, true)) then
        dir = candidate
        break
      end
    end
  end
  if not dir then
    dir = os.getenv("TMPDIR") or os.getenv("TEMP") or os.getenv("TMP") or "/tmp"
  end
  if is_windows then dir = msys_to_windows(dir) end
  return (dir:gsub("[/\\]+$", ""))
end

local counter = 0
local process_token = (tostring({}):match("(%x+)$") or "0") .. "-" .. tostring(os.time()) .. "-" .. tostring(math.random(0, 0x7fffffff))
local function temp_path(suffix)
  counter = counter + 1
  local dir = temp_dir()
  local sep = dir:find("\\", 1, true) and "\\" or "/"
  return dir .. sep .. "s2l-compile-" .. process_token .. "-" .. tostring(counter) .. (suffix or "")
end

local function read_file(path)
  local handle = io.open(path, "rb")
  if not handle then return nil end
  local data = handle:read("*a") or ""
  handle:close()
  return (data:gsub("\r\n", "\n"))
end

local function env_prefix(env)
  local parts = {}
  if is_windows then
    for key, value in pairs(env) do
      parts[#parts + 1] = 'set "' .. key .. '=' .. value .. '"'
    end
    if #parts == 0 then return "" end
    return table.concat(parts, " && ") .. " && "
  end
  for key, value in pairs(env) do
    parts[#parts + 1] = key .. '="' .. value .. '"'
  end
  if #parts == 0 then return "" end
  return table.concat(parts, " ") .. " "
end

local function run(exe, args, extra_env, cwd)
  local out_path = temp_path(".out")
  local err_path = temp_path(".err")
  local command = env_prefix(extra_env or {}) .. quote(native(exe)) .. " " .. args ..
    " > " .. quote(out_path) .. " 2> " .. quote(err_path)
  if cwd then
    if is_windows then
      command = 'cd /d "' .. native(cwd) .. '" && ' .. command
    else
      command = 'cd "' .. cwd .. '" && ' .. command
    end
  end
  local ok, _, code = os.execute(command)
  local stdout = read_file(out_path) or ""
  local stderr = read_file(err_path) or ""
  os.remove(out_path)
  os.remove(err_path)
  if ok == true then code = 0
  elseif type(code) ~= "number" then code = 1 end
  return code, stdout, stderr
end

-- -- minimal JSON decoder ----------------------------------------------------

local array_mt = { __array = true }
local function is_array(value)
  local mt = getmetatable(value)
  return mt ~= nil and mt.__array == true
end
local function A(value)
  return setmetatable(value or {}, array_mt)
end

local function json_decode(text)
  local pos = 1
  local function skip()
    while text:sub(pos, pos):match("%s") do pos = pos + 1 end
  end
  local parse_value
  local function parse_string()
    pos = pos + 1
    local out = {}
    while true do
      local c = text:sub(pos, pos)
      if c == '"' then pos = pos + 1; break
      elseif c == "\\" then
        local esc = text:sub(pos + 1, pos + 1)
        local map = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/",
                      b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
        if esc == "u" then
          out[#out + 1] = utf8.char(tonumber(text:sub(pos + 2, pos + 5), 16))
          pos = pos + 6
        else
          out[#out + 1] = map[esc] or esc
          pos = pos + 2
        end
      else
        out[#out + 1] = c
        pos = pos + 1
      end
    end
    return table.concat(out)
  end
  local function parse_number()
    local start = pos
    while text:sub(pos, pos):match("[-+0-9.eE]") do pos = pos + 1 end
    return tonumber(text:sub(start, pos - 1))
  end
  parse_value = function()
    skip()
    local c = text:sub(pos, pos)
    if c == "{" then
      pos = pos + 1
      local obj = {}
      skip()
      if text:sub(pos, pos) == "}" then pos = pos + 1; return obj end
      while true do
        skip()
        local key = parse_string()
        skip()
        assert(text:sub(pos, pos) == ":", "expected ':'")
        pos = pos + 1
        obj[key] = parse_value()
        skip()
        local sep = text:sub(pos, pos)
        pos = pos + 1
        if sep == "}" then break end
        assert(sep == ",", "expected ',' or '}'")
      end
      return obj
    elseif c == "[" then
      pos = pos + 1
      local arr = A()
      skip()
      if text:sub(pos, pos) == "]" then pos = pos + 1; return arr end
      while true do
        arr[#arr + 1] = parse_value()
        skip()
        local sep = text:sub(pos, pos)
        pos = pos + 1
        if sep == "]" then break end
        assert(sep == ",", "expected ',' or ']'")
      end
      return arr
    elseif c == '"' then
      return parse_string()
    elseif text:sub(pos, pos + 3) == "true" then
      pos = pos + 4; return true
    elseif text:sub(pos, pos + 4) == "false" then
      pos = pos + 5; return false
    elseif text:sub(pos, pos + 3) == "null" then
      pos = pos + 4; return nil
    end
    return parse_number()
  end
  return parse_value()
end

-- -- expectations ------------------------------------------------------------

local CASES = {
  ["green_flag_set.lua"] = {
    frames = 20,
    expect = { targets = {
      Stage = { variables = { global_counter = 3 } },
      Sprite1 = { variables = { local_score = 5 } },
    } },
  },
  ["motion.lua"] = {
    frames = 5,
    expect = { targets = {
      Mover = { x = 20, y = 15, direction = 45, size = 100 },
    } },
  },
  ["early_return.lua"] = {
    frames = 10,
    expect = { targets = {
      Returner = { variables = { before = 1, after = 0 } },
    } },
  },
  ["if_else.lua"] = {
    frames = 5,
    expect = { targets = {
      Decider = { variables = { branch = "zero", kind = "A!" } },
    } },
  },
  ["loops.lua"] = {
    frames = 20,
    expect = {
      targets = { Looper = { variables = { count = 20, ticks = 3, finished = 1 } } },
      min_vars = { Looper = { spin = 1 } },
    },
  },
  ["custom_block.lua"] = {
    frames = 25,
    expect = { targets = {
      Caller = { y = 5, variables = { fact = 120, picked = 1, jumped = 1 } },
    } },
  },
  ["list_ops.lua"] = {
    frames = 10,
    expect = { targets = {
      Lister = {
        variables = { total = 6, first = 5, last = 10, combined = 33 },
        lists = { items = A({ "99", "10" }) },
      },
    } },
  },
  ["broadcast_wait.lua"] = {
    frames = 20,
    expect = { targets = {
      Stage = { variables = { hits = 3 } },
      Sender = { variables = { done = 1 } },
    } },
  },
  ["pen.lua"] = {
    frames = 5,
    expect = { targets = { Artist = { x = 10, variables = { done = 1 } } } },
  },
  ["clones.lua"] = {
    frames = 20,
    expect = {
      targets = { Stage = { variables = { clones = 2 } } },
      clone_count = 2,
    },
  },
  ["native_list_helpers.lua"] = {
    frames = 10,
    expect = { targets = {
      Stage = { lists = { Data = A({ "1", "0", "9" }), Cleared = A() } },
      Checker = {
        variables = {
          found = 1, length = 3, first = "1", combined = "102", at = 2,
          ["my.id"] = 1, vol = 100,
        },
        lists = { local_items = A() },
      },
    } },
  },
  ["stage_globals.lua"] = {
    frames = 10,
    expect = { targets = {
      Stage = { variables = { score = 7 } },
      Shadow = { variables = { score = 3, global_seen = 9 } },
    } },
  },
  ["native_operators.lua"] = {
    frames = 20,
    expect = { targets = {
      Calculator = { variables = {
        a = 14, b = 20, c = 3, d = 3.5, neg = -5, text = "ab", logic = 1,
        sum = 10, w = 3, r = 3, last = 6, le = true, ne = true, chars = 3,
        floor = 3,
      } },
    } },
  },
  ["empty_script.lua"] = {
    frames = 5,
    expect = { targets = { Idle = { variables = { ready = 1 } } } },
  },
  ["sanitized_param.lua"] = {
    frames = 5,
    expect = { targets = { Sanitize = { variables = { out = 42 } } } },
  },
  ["duplicate_proc.lua"] = {
    frames = 5,
    expect = { targets = {
      Duplicator = { variables = { first = 11, second = 22 } },
    } },
  },
  ["unicode_names.lua"] = {
    frames = 5,
    expect = { targets = {
      Stage = { variables = { ["global score"] = 7 } },
      ["猫 Cat"] = {
        variables = { ["my score"] = 42 },
        lists = { ["my list"] = A({ "a", "z" }) },
      },
    } },
  },
  ["variable_alias.lua"] = {
    frames = 5,
    expect = {
      targets = {
        Stage = { variables = { ["Global score!"] = 7 } },
        Aliaser = { variables = { ["My score: player's total!"] = 42 } },
      },
      variable_keys = {
        Stage = A({ "Global score!" }),
        Aliaser = A({ "My score: player's total!" }),
      },
    },
  },
  ["variable_duplicate_names.lua"] = {
    frames = 5,
    expect = {
      targets = {
        Duplicator = { variables = { x = 22, combined = 1122 } },
      },
      variable_keys = { Duplicator = A({ "x", "combined" }) },
    },
  },
  ["goto_keyword.lua"] = {
    frames = 5,
    expect = { targets = { Pointer = { x = 30, y = 40 } } },
  },
  ["legacy_helpers.lua"] = {
    frames = 20,
    expect = {
      targets = { Legacy = {
        variables = { count = 7, item = 6, legacy = 4 },
        lists = { items = A({ "9", "2", "3" }) },
      } },
      min_vars = { Legacy = { spin = 1 } },
    },
  },
  ["ipairs_loop.lua"] = {
    frames = 20,
    expect = { targets = {
      Iterator = { variables = { sum = 15, count = 3, last = 3, local_sum = 10 } },
    } },
  },
  ["break_loops.lua"] = {
    frames = 20,
    expect = { targets = {
      Breaker = { variables = {
        for_sum = 10, last_i = 5, while_count = 2, last_n = 3,
        repeat_count = 1, last_r = 2, after = 1,
      } },
    } },
  },
  ["local_uninit.lua"] = {
    frames = 5,
    expect = { targets = {
      Uninit = { variables = { value = 8, text = "ok", flag = 1 } },
    } },
  },
  ["local_shadowing.lua"] = {
    frames = 5,
    expect = { targets = {
      Shadower = { variables = { sum = 3, outer = 1, inner = 2 } },
    } },
  },
  ["nested_table.lua"] = {
    frames = 5,
    expect = { targets = {
      Nester = { variables = { px = 10, py = 20, total = 36 } },
    } },
  },
  ["math_random.lua"] = {
    frames = 5,
    expect = { targets = {
      Roller = { variables = { a = 2, b = 3, c = 15 } },
    } },
  },
  ["scratch_not.lua"] = {
    frames = 5,
    expect = { targets = {
      Negator = { variables = { a = 1, b = 2, c = 1, flag = 1 } },
    } },
  },
  ["scratch_unsupported.lua"] = {
    frames = 5,
    expect = { targets = {
      Skipper = { variables = { before = 1, after = 1 } },
    } },
  },
  ["nested_void_function.lua"] = {
    frames = 5,
    expect = { targets = {
      Caller = {
        variables = { total = 10, calls = 3 },
        lists = { log = A({ "2", "3", "5" }) },
      },
    } },
  },
  ["doc_hello.lua"] = {
    frames = 5,
    expect = { targets = {
      Cat = { variables = { greeted = 1 } },
    } },
  },
  ["doc_moving.lua"] = {
    frames = 10,
    expect = { targets = {
      Mover = { x = -50, variables = { steps = 5 } },
    } },
  },
  ["doc_variable.lua"] = {
    frames = 10,
    expect = { targets = {
      Stage = { variables = { score = 3 } },
      Counter = { variables = { best = 3 } },
    } },
  },
  ["doc_list.lua"] = {
    frames = 10,
    expect = { targets = {
      Collector = {
        variables = { total = 20, count = 3 },
        lists = { items = A({ "4", "7", "9" }) },
      },
    } },
  },
  ["doc_custom_block.lua"] = {
    frames = 10,
    expect = { targets = {
      Jumper = { y = 25, variables = { jumps = 2 } },
    } },
  },
  ["doc_clone.lua"] = {
    frames = 20,
    expect = {
      targets = { Stage = { variables = { clones = 2 } } },
      clone_count = 2,
    },
  },
  ["doc_broadcast.lua"] = {
    frames = 10,
    expect = { targets = {
      Stage = { variables = { pings = 1 } },
    } },
  },
  ["list_alias.lua"] = {
    frames = 10,
    expect = { targets = {
      Stage = { lists = { Shared = A({ "b", "c" }) } },
      Aliaser = {
        variables = { count = 2, joined = "bc", local_count = 3, first = 1 },
        lists = { local_items = A({ "1", "2", "3" }) },
      },
    } },
  },
  ["for_each_items.lua"] = {
    frames = 10,
    expect = { targets = {
      Iterator = {
        variables = { sum = 12, seen = 3, last = 6, extra = 4 },
        lists = { items = A({ "2", "4", "6", "8" }) },
      },
    } },
  },
  ["param_assign.lua"] = {
    frames = 10,
    expect = { targets = {
      Mutator = { variables = { total = 15, flag = 1 } },
    } },
  },
  ["idiomatic_math_strings.lua"] = {
    frames = 5,
    expect = { targets = {
      Trig = {
        variables = {
          sin_rad30 = 0.5, cos_rad60 = 0.5, tan_rad45 = 1, sin_rad90 = 1,
          asin1 = 90, acos0 = 90, atan1 = 45, sin_pi2 = 1, deg_rad180 = 180,
          len_literal = 5, char_two = "e", len_string = 5,
        },
      },
    } },
  },
  ["idiomatic_helpers.lua"] = {
    frames = 5,
    expect = { targets = {
      Helper = {
        variables = {
          num = 13, str = "42", joined = "ab", letter = "e", len = 5, has = true,
          cmp = 1, truthy_ok = 1, falsy_ok = 1, sin30 = 0.5, cos60 = 0.5,
          asin1 = 90, rand = 2, rnd = 3, item = 9, llen = 3, lhas = true,
          idx = 2, contents = "9 3 8",
        },
        lists = { items = A({ 9, 3, 8 }), other = A() },
      },
    } },
  },
  ["idiomatic_structure.lua"] = {
    frames = 5,
    expect = { targets = {
      Stage = {
        variables = { score = 6, stage_self = 1, go = 0 },
        lists = { log = A({ "start", "go" }) },
      },
      Actor = {
        variables = { loops = 3, rand = 3, timer_ok = 1, key = 1, answer_ok = 1, x_seen = 3 },
        lists = { items = A({ 2, 4, 6 }) },
      },
    } },
  },
  ["idiomatic_shared.lua"] = {
    path = "idiomatic_shared/project.lua",
    frames = 5,
    expect = { targets = {
      Shared = {
        variables = { a = 8, b = "xy", c = 1, d = 2, e = 0.5, f = "direct", g = 3, h = 1 },
        lists = { items = A({ 1, 2, 3 }) },
      },
    } },
  },
  ["warp_yield_multi.lua"] = {
    frames = 5,
    expect = { targets = {
      Warp = { variables = { i = 1, ["vert a"] = "a", ["tri v1 index"] = "b", out = 1 } },
    } },
  },
  ["idiomatic_warp_guard.lua"] = {
    frames = 10,
    expect = { targets = {
      Stage = { variables = { score = 3, stage_else = 1 } },
      Warped = { variables = {
        warp_count = 5, cached = 4, legacy_count = 2, mode = 1,
        elseif_taken = 1, else_taken = 0, if_taken = 1,
        else_after_guard = 0, guard_else = 1,
      } },
    } },
  },
  ["idiomatic_split.lua"] = {
    path = "idiomatic_split/project.lua",
    frames = 10,
    expect = { targets = {
      Stage = {
        variables = { score = 22, ready = 1 },
        lists = { log = A({ "go" }) },
      },
      Runner = {
        x = 6,
        variables = { local_count = 2, answer = 3 },
        lists = { items = A({ 1, 2, 3 }) },
      },
    } },
  },
  ["idiomatic_case_fold.lua"] = {
    frames = 5,
    expect = { targets = {
      Comparer = {
        variables = {
          eq = 1, ne = 1, both = 1, le = 1, ge = 1, literal = 1, lt = 1,
          hoist_eq = 1, hoist_ne = 1, hoist_chain = 1,
          helper_eq = 1, helper_lt = 1, helper_ne = 1,
        },
      },
    } },
  },
  ["idiomatic_string_builder.lua"] = {
    frames = 5,
    expect = { targets = {
      Stage = { variables = { built = "S1234" } },
      Builder = {
        variables = {
          out = "34Z", tail = "T10203040", generic = "ab", list_joined = "xyz",
          num_copy = 7, num_sum = 5, num_good = 12,
        },
        lists = { words = A({ "x", "y", "z" }), nums = A({ "7", "bad" }) },
      },
    } },
  },
  ["idiomatic_native_lists.lua"] = {
    frames = 5,
    expect = { targets = {
      Lists = {
        variables = {
          idx = 9, item = "b", out_of_range = "", removed = 3,
          len = 0, joined = "ab", trig = 0.5,
        },
        lists = { items = A({ "a", "c", "d" }), cleared = A() },
      },
    } },
  },
  ["idiomatic_roadmap_forms.lua"] = {
    frames = 20,
    expect = { targets = {
      Roadmap = {
        variables = { num = 25, flag = 1, else_hit = 0 },
        lists = {
          out = A({ "a2a5a8a4a7a10", "b2b5b8b4b7b10", "cap", "cap2" }),
          items = A({ "keep", "keep2", "keep3" }),
        },
      },
    } },
  },
  ["list_metadata.lua"] = {
    frames = 5,
    expect = {
      targets = {
        Lister = {
          lists = { items = A({ "a", "b", "x" }), log = A({ 5 }) },
        },
      },
      list_keys = { Lister = A({ "items", "log" }) },
    },
  },
  ["procedure_return.lua"] = {
    frames = 5,
    expect = { targets = {
      Returner = { variables = { out = 55, flag = 1, nested = 0 } },
    } },
  },
  ["idiomatic_splitter.lua"] = {
    frames = 5,
    expect = { targets = {
      Splitter = {
        variables = { edge1 = "", edge2 = "ef", edge3 = "bcde", edge4 = "", edge5 = 2 },
        lists = { out = A({ "a", "b", "", "c" }) },
      },
    } },
  },
  ["hash_index.lua"] = {
    frames = 5,
    expect = { targets = {
      Hash = { variables = { out = 9, flag = 1, sparse = 10 } },
    } },
  },
  ["procedure_metadata.lua"] = {
    frames = 5,
    expect = { targets = {
      ProcMeta = { variables = { out = 30 } },
    } },
  },
  ["truncation_loop.lua"] = {
    frames = 5,
    expect = { targets = {
      Trunc = {
        variables = { count = 2 },
        lists = { items = A({ "x", "y" }), copy = A({ "x", "y" }) },
      },
    } },
  },
  ["idiomatic_coercions.lua"] = {
    frames = 5,
    expect = { targets = {
      Coerce = { variables = { out = "42:13:7:5:3:7:16" } },
    } },
  },
  ["comments.lua"] = {
    frames = 5,
    expect = {
      targets = { Commenter = { variables = { x = 1 } } },
      comment_texts = {
        Stage = { "Top-level workspace comment." },
        Commenter = { "Before the assignment.", "Before the call." },
      },
    },
  },
}

local NEGATIVE_CASES = {
  { file = "error_pairs.lua", pattern = "pairs" },
  { file = "error_print.lua", pattern = "print" },
  { file = "error_break_outside.lua", pattern = "break" },
  { file = "error_table_depth3.lua", pattern = "depth" },
  { file = "error_string_sub_range.lua", pattern = "string.sub" },
  { file = "error_string_lower_value.lua", pattern = "string.lower" },
  { file = "error_helper_arity.lua", pattern = "helper 'join'" },
  { file = "error_truthy_value.lua", pattern = "truthy" },
  { file = "error_helper_statement.lua", pattern = "cannot be called as a statement" },
  { file = "error_var_names_table.lua", pattern = "variable_names must be a table" },
  { file = "error_var_names_key.lua", pattern = "keys must be strings" },
  { file = "error_var_names_value.lua", pattern = "must be a string" },
  { file = "error_var_names_unknown.lua", pattern = "unknown variable" },
  { file = "error_var_order_table.lua", pattern = "variable_order must be a list" },
  { file = "error_var_order_entry.lua", pattern = "must be a string" },
  { file = "error_var_order_unknown.lua", pattern = "unknown variable" },
  { file = "error_var_order_duplicate.lua", pattern = "more than once" },
  { file = "error_list_nil_assign.lua", pattern = "assigning nil to a list item" },
  { file = "error_casefold_value.lua", pattern = "case-folded local" },
  { file = "error_list_names_unknown.lua", pattern = "list_names names unknown list" },
  { file = "error_list_order_duplicate.lua", pattern = "list_order lists list" },
  { file = "error_return_multi.lua", pattern = "multiple return values" },
  { file = "error_return_script.lua", pattern = "returning a value is only supported inside a procedure" },
  { file = "error_return_loop_cond.lua", pattern = "cannot be called in an expression here" },
  { file = "error_string_find_pattern.lua", pattern = "string.find only supports plain substring search" },
  { file = "error_procedure_names_unknown.lua", pattern = "procedure_names names unknown procedure" },
  { file = "error_procedure_order_duplicate.lua", pattern = "procedure_order lists procedure" },
  { file = "error_map_mixed.lua", pattern = "unknown table field" },
}

local function loose_equal(actual, expected)
  if type(expected) == "boolean" then
    if type(actual) == "boolean" then return actual == expected end
    local text = tostring(actual):lower():gsub("^%s+", ""):gsub("%s+$", "")
    return text == (expected and "true" or "false")
  end
  if type(expected) == "number" then
    local number = tonumber(actual)
    if number == nil then return false end
    return math.abs(number - expected) < 1e-9
  end
  return tostring(actual) == tostring(expected)
end

local function assert_subset(expected, actual, where)
  if type(expected) == "table" and not is_array(expected) then
    if type(actual) ~= "table" or is_array(actual) then
      error(where .. ": expected object")
    end
    for key, value in pairs(expected) do
      if actual[key] == nil then
        error(where .. ": missing key " .. tostring(key))
      end
      assert_subset(value, actual[key], where .. "." .. tostring(key))
    end
    return
  end
  if is_array(expected) then
    if not is_array(actual) then error(where .. ": expected array") end
    if #expected ~= #actual then
      error(where .. ": length " .. #actual .. " != " .. #expected)
    end
    for index = 1, #expected do
      assert_subset(expected[index], actual[index], where .. "[" .. (index - 1) .. "]")
    end
    return
  end
  if not loose_equal(actual, expected) then
    error(where .. ": " .. tostring(actual) .. " != " .. tostring(expected))
  end
end

local function find_target(state, name)
  for _, target in ipairs(state.targets or {}) do
    if target.name == name and target.isClone ~= true then return target end
  end
  return nil
end

-- -- main -------------------------------------------------------------------

local options = {}
local index = 1
while index <= #arg do
  if arg[index] == "--compile-host" then
    index = index + 1
    options.compile_host = arg[index]
  elseif arg[index] == "--node" then
    index = index + 1
    options.node = arg[index]
  elseif arg[index] == "--only" then
    index = index + 1
    options.only = arg[index]
  else
    io.stderr:write("run: unknown option " .. arg[index] .. "\n")
    os.exit(2)
  end
  index = index + 1
end

local root = current_dir()
local home = home_dir()
local compile_host = resolve_exe(options.compile_host or (root .. "/tests/c/compile_host"))
local node = options.node or os.getenv("NODE") or "node"
local node_path = os.getenv("NODE_PATH")
if not node_path or node_path == "" then
  local candidate = home .. "/.capy/work/ref/node_modules"
  local handle = io.open(native(candidate .. "/scratch-vm/package.json"), "rb")
  if handle then
    handle:close()
    node_path = native(candidate)
  end
elseif is_windows then
  node_path = native(node_path)
end

local names = {}
for name in pairs(CASES) do names[#names + 1] = name end
table.sort(names)

local failures = 0
if options.only then
  local filtered = {}
  for _, name in ipairs(names) do
    if name == options.only then filtered[#filtered + 1] = name end
  end
  names = filtered
end

for _, name in ipairs(names) do
  local case = CASES[name]
  local fixture = "tests/lua_to_sb3/fixtures/" .. (case.path or name)
  local sb3 = temp_path("-" .. name .. ".sb3")
  local ok = true
  local message = ""

  local code, _, stderr = run(compile_host,
    quote(native(fixture)) .. " -o " .. quote(native(sb3)))
  if code ~= 0 then
    ok = false
    message = "compile failed: " .. stderr
  else
    local run_code, stdout, run_err = run(node,
      quote(native(root .. "/tests/lua_to_sb3/run_sb3.js")) .. " " ..
      quote(native(sb3)) .. " --frames " .. case.frames .. " --seed 1",
      node_path and { NODE_PATH = node_path } or nil)
    if run_code ~= 0 then
      ok = false
      message = "scratch-vm failed: " .. run_err
    else
      local last = nil
      for line in stdout:gmatch("[^\n]+") do
        if line:match("%S") then last = line end
      end
      if not last then
        ok = false
        message = "scratch-vm produced no JSON"
      else
        local decoded, state = pcall(json_decode, last)
        if not decoded then
          ok = false
          message = "invalid state JSON: " .. tostring(state)
        else
          local check_ok, check_err = pcall(function()
            for target_name, expected in pairs(case.expect.targets or {}) do
              local target = find_target(state, target_name)
              if not target then
                error("target " .. target_name .. " not found")
              end
              assert_subset(expected, target, name .. ":" .. target_name)
            end
            for target_name, minimums in pairs(case.expect.min_vars or {}) do
              local target = find_target(state, target_name)
              if not target then
                error("target " .. target_name .. " not found")
              end
              for key, minimum in pairs(minimums) do
                local value = tonumber(target.variables and target.variables[key])
                if value == nil or value < minimum then
                  error(string.format("%s:%s.%s = %s < %s",
                    name, target_name, key, tostring(value), tostring(minimum)))
                end
              end
            end
            for target_name, expected_keys in pairs(case.expect.variable_keys or {}) do
              local target = find_target(state, target_name)
              if not target then
                error("target " .. target_name .. " not found")
              end
              local actual = {}
              for key in pairs(target.variables or {}) do actual[key] = true end
              for _, key in ipairs(expected_keys) do
                if not actual[key] then
                  error(string.format("%s:%s: missing variable '%s'",
                    name, target_name, key))
                end
                actual[key] = nil
              end
              for key in pairs(actual) do
                error(string.format("%s:%s: unexpected variable '%s'",
                  name, target_name, key))
              end
            end
            for target_name, expected_keys in pairs(case.expect.list_keys or {}) do
              local target = find_target(state, target_name)
              if not target then
                error("target " .. target_name .. " not found")
              end
              local actual = {}
              for key in pairs(target.lists or {}) do actual[key] = true end
              for _, key in ipairs(expected_keys) do
                if not actual[key] then
                  error(string.format("%s:%s: missing list '%s'",
                    name, target_name, key))
                end
                actual[key] = nil
              end
              for key in pairs(actual) do
                error(string.format("%s:%s: unexpected list '%s'",
                  name, target_name, key))
              end
            end
            for target_name, expected_texts in pairs(case.expect.comment_texts or {}) do
              local target = find_target(state, target_name)
              if not target then
                error("target " .. target_name .. " not found")
              end
              local actual = {}
              for _, comment in ipairs(target.comments or {}) do
                actual[#actual + 1] = comment.text
              end
              table.sort(actual)
              local want = {}
              for i, text in ipairs(expected_texts) do want[i] = text end
              table.sort(want)
              if #actual ~= #want then
                error(string.format("%s:%s: comment count %d != %d",
                  name, target_name, #actual, #want))
              end
              for i = 1, #want do
                if actual[i] ~= want[i] then
                  error(string.format("%s:%s: comment '%s' != '%s'",
                    name, target_name, actual[i], want[i]))
                end
              end
            end
            if case.expect.clone_count ~= nil and
                (state.cloneCount or 0) ~= case.expect.clone_count then
              error(string.format("%s: cloneCount %s != %s", name,
                tostring(state.cloneCount), tostring(case.expect.clone_count)))
            end
          end)
          if not check_ok then
            ok = false
            message = tostring(check_err)
          end
        end
      end
    end
  end

  os.remove(sb3)
  if ok then
    print("ok   " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name)
    if message ~= "" then print("  " .. message:gsub("\n", "\n  ")) end
  end
end

local negative_failures = 0
for _, case in ipairs(NEGATIVE_CASES) do
  local fixture = "tests/lua_to_sb3/fixtures/" .. case.file
  local sb3 = temp_path("-" .. case.file .. ".sb3")
  local code, _, stderr = run(compile_host,
    quote(native(fixture)) .. " -o " .. quote(native(sb3)))
  os.remove(sb3)
  local ok = code ~= 0
  local message = ""
  if not ok then
    message = "compiled successfully; expected an error"
  else
    local escaped = case.file:gsub("([^%w])", "%%%1")
    if not stderr:find(escaped .. ":%d+:") then
      ok = false
      message = "error does not name " .. case.file .. ":line: " .. stderr
    elseif not stderr:find(case.pattern, 1, true) then
      ok = false
      message = "error does not mention '" .. case.pattern .. "': " .. stderr
    end
  end
  if ok then
    print("ok   " .. case.file .. " (rejected)")
  else
    negative_failures = negative_failures + 1
    print("FAIL " .. case.file)
    if message ~= "" then print("  " .. message:gsub("\n", "\n  ")) end
  end
end

local doc_failures, doc_total = 0, 0
do
  local guide = read_file("docs/LUA_TO_SB3.md")
  if not guide then
    doc_failures = 1
    print("FAIL docs/LUA_TO_SB3.md: cannot read")
  else
    local position = 1
    while true do
      local marker_start, marker_end, name = guide:find("<!%-%- fixture: ([%w_%.]+) %-%->", position)
      if not marker_start then break end
      doc_total = doc_total + 1
      local fence_start, fence_end, code = guide:find("```lua\r?\n(.-)\r?\n```", marker_end + 1)
      if not fence_start then
        doc_failures = doc_failures + 1
        print("FAIL doc " .. name .. ": no lua code block after marker")
        position = marker_end + 1
      else
        local fixture = read_file("tests/lua_to_sb3/fixtures/" .. name)
        if not fixture then
          doc_failures = doc_failures + 1
          print("FAIL doc " .. name .. ": fixture file missing")
        elseif fixture ~= code .. "\n" then
          doc_failures = doc_failures + 1
          print("FAIL doc " .. name .. ": guide code block differs from fixture")
        else
          print("ok   doc " .. name)
        end
        position = fence_end + 1
      end
    end
  end
end

print(string.format("\n%d/%d compiler fixtures passed", #names - failures, #names))
print(string.format("%d/%d negative fixtures rejected", #NEGATIVE_CASES - negative_failures, #NEGATIVE_CASES))
print(string.format("%d/%d doc examples match fixtures", doc_total - doc_failures, doc_total))
if failures > 0 or negative_failures > 0 or doc_failures > 0 then
  os.exit(1)
end
