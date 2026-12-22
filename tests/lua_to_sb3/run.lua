-- Compile every tests/lua_to_sb3/fixtures/*.lua with the C compiler and run
-- the resulting .sb3 under scratch-vm, checking the expected final state.
--
--   lua tests/lua_to_sb3/run.lua [--compile-host PATH] [--node PATH]
--
-- The expectations are the same table the old test suite used.  No Python
-- is involved: the compiler is tests/c/compile_host, the reference is
-- tests/lua_to_sb3/run_sb3.js.

local is_windows = package.config:sub(1, 1) == "\\"

local function native(path)
  if is_windows then return (path:gsub("/", "\\")) end
  return path
end

local function quote(text)
  if text:find(" ", 1, true) then return '"' .. text .. '"' end
  return text
end

local function resolve_exe(path)
  local handle = io.open(path, "rb")
  if handle then handle:close(); return path end
  handle = io.open(path .. ".exe", "rb")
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
  local dir = os.getenv("TMPDIR") or os.getenv("TEMP") or os.getenv("TMP") or "/tmp"
  return (dir:gsub("[/\\]+$", ""))
end

local counter = 0
local function temp_path(suffix)
  counter = counter + 1
  local dir = temp_dir()
  local sep = dir:find("\\", 1, true) and "\\" or "/"
  return dir .. sep .. "s2l-compile-" .. tostring(counter) .. (suffix or "")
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
  else
    io.stderr:write("run: unknown option " .. arg[index] .. "\n")
    os.exit(2)
  end
  index = index + 1
end

local root = current_dir()
local home = os.getenv("HOME") or os.getenv("USERPROFILE") or ""
local compile_host = resolve_exe(options.compile_host or (root .. "/tests/c/compile_host"))
local node = options.node or os.getenv("NODE") or "node"
local node_path = os.getenv("NODE_PATH")
if not node_path or node_path == "" then
  local candidate = home .. "/.capy/work/ref/node_modules"
  local handle = io.open(candidate .. "/scratch-vm/package.json", "rb")
  if handle then
    handle:close()
    node_path = candidate
  end
end

local names = {}
for name in pairs(CASES) do names[#names + 1] = name end
table.sort(names)

local failures = 0
for _, name in ipairs(names) do
  local case = CASES[name]
  local fixture = "tests/lua_to_sb3/fixtures/" .. name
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

print(string.format("\n%d/%d compiler fixtures passed", #names - failures, #names))
if failures > 0 then
  os.exit(1)
end
