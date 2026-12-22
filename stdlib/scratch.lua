-- scratch.lua -- Scratch 3 runtime for the scratch2lua toolchain.
--
-- This module is a dependency-free Lua 5.4 implementation of the public
-- interface documented in docs/SPEC.md.  It is written in the conservative
-- subset of Lua used by the bundled C interpreter: no goto, no bitwise
-- operators, no utf8/debug/string.pack.

local CONST = {}

local S = {}

-- Library lookups are table reads through the global table and, for method
-- syntax on strings, a metatable lookup; the hot paths below call these
-- cached functions directly. One table keeps the chunk's local count down.
local LIB = {
    byte = string.byte, sub = string.sub, find = string.find,
    lower = string.lower, format = string.format, gsub = string.gsub,
    match = string.match, rep = string.rep,
    floor = math.floor, ceil = math.ceil, abs = math.abs,
    min = math.min, max = math.max, sqrt = math.sqrt,
    sin = math.sin, cos = math.cos, tan = math.tan,
    atan = math.atan, asin = math.asin, acos = math.acos,
    log = math.log, exp = math.exp, fmod = math.fmod,
    tointeger = math.tointeger, pi = math.pi,
    insert = table.insert, remove = table.remove, sort = table.sort,
    concat = table.concat, unpack = table.unpack or unpack,
    clock = os.clock, set_work_deadline = os.set_work_deadline,
    huge = math.huge,
    atan2 = math.atan2 or function(y, x) return math.atan(y, x) end,
}

local tonumber = tonumber
local type = type
local tostring = tostring
local pcall = pcall
local select = select
local rawget = rawget
local rawset = rawset
local setmetatable = setmetatable
local co_status = coroutine.status
local co_yield = coroutine.yield
local co_create = coroutine.create
local huge = math.huge

local SENTINEL = { all = {}, this = {}, thread = {}, cooperative = {} }

local ACTIVE_RT = nil
local CURRENT_THREAD = nil
local CURRENT_TARGET = nil

local TARGET_METHODS = {}
local TARGET_PROPERTIES = {}
local TARGET_SETTERS = {}
local call_procedure
local lookup_variable
local lookup_list
local to_string

local function is_target_object(value)
    return type(value) == "table" and rawget(value, "__scratch_target") == true
end

local TARGET_OBJECT_MT = {}

local function make_target_object(state)
    local object = rawget(state, "object")
    if object ~= nil then
        return object
    end
    object = {}
    rawset(object, "__scratch_target", true)
    rawset(object, "__state", state)
    -- The stable tables are fields on the object, not `__index` results, so the
    -- hottest reads in emitted code (`self.n.x`, `self.vars.x`, `self.lists.x`)
    -- never call the metamethod at all. Numeric slots give the hot methods
    -- array-part reads instead of repeated hash lookups; the named fields stay
    -- for compatibility and for code that reads them directly.
    rawset(object, "vars", state.vars)
    rawset(object, "lists", state.lists)
    rawset(object, "n", state.n)
    rawset(object, "s", state.s)
    rawset(object, "name", state.name)
    rawset(object, 1, state)
    rawset(object, 2, state.vars)
    rawset(object, 3, state.n)
    rawset(object, 4, state.pen)
    rawset(object, 5, state.is_stage)
    rawset(object, 6, state.__runtime)
    rawset(object, 7, state.vars_raw)
    rawset(state, 1, state.pen)
    rawset(state, 2, state.__runtime)
    rawset(state, 3, state.is_stage)
    rawset(state, 4, state.vars)
    rawset(state, 5, state.n)
    rawset(state, 6, state.vars_raw)
    rawset(state, 12, state.current_costume)
    rawset(state, 13, state.size)
    rawset(state, 14, state.costumes)
    if state[15] == nil then
        rawset(state, 15, state.x)
        rawset(state, 16, state.y)
    end
    state.object = object
    setmetatable(object, TARGET_OBJECT_MT)
    return object
end

local function target_state(value)
    if type(value) == "table" then
        return rawget(value, "__state")
    end
    return nil
end

CONST.PROCEDURE_WRAPPERS = {}
CONST.EMPTY_INPUTS = {}
CONST.EMPTY_KEYS = {}
CONST.PEN_COLOR_CACHE = {}
CONST.PEN_COLOR_CACHE_COUNT = 0
CONST.STAGE_WIDTH = 480
CONST.STAGE_HEIGHT = 360
CONST.MAX_CLONES = 300
CONST.LIST_ITEM_LIMIT = 200000
CONST.WARP_TIME = 500
CONST.DEFAULT_FPS = 30
CONST.WORK_TIME_FRACTION = 0.75
CONST.WORK_CHECK_INTERVAL = 64
CONST.WARP_CHECK_TICKS = 16
CONST.FENCE_WIDTH = 15
CONST.KEY_NAME_CACHE = {}

-- Runtime configuration. The host may install a global table named
-- S2L_ENGINE_CONFIG before main.lua runs, or set fields on scratch.config
-- afterwards; missing fields keep these Scratch-compatible defaults. The
-- warp watchdog only runs when the host turns TurboWarp misc limits on: a
-- warp ("run without screen refresh") procedure must run to completion
-- within one frame to match scratch-vm, even when it loops for a long time.
S.config = {
    -- Vanilla scratch-vm fences only through its renderer; headless runs
    -- (the differential oracle) never fence. The windowed host opts in by
    -- setting S2L_ENGINE_CONFIG.fencing = true.
    fencing = false,
    misc_limits = false,
    max_clones = CONST.MAX_CLONES,
    turbo = false,
    stage_width = CONST.STAGE_WIDTH,
    stage_height = CONST.STAGE_HEIGHT,
    interpolation = false,
    -- TurboWarp's sequencer caps a frame at 0.75 of the step interval
    -- (WORK_TIME = 0.75 * currentStepTime). 0 disables the cap; a positive
    -- number is the fraction of the step interval a frame may spend working.
    -- Off by default: the cap reads the wall clock, so it is machine-speed
    -- dependent and cannot be part of the deterministic trace model.
    work_time = 0,
}
local config = S.config
do
    local raw = rawget(_G, "S2L_ENGINE_CONFIG")
    if type(raw) == "table" then
        local function flag(value, default)
            if type(value) == "boolean" then return value end
            return default
        end
        local function number(value, default)
            if type(value) == "number" and value == value and value ~= huge then
                return value
            end
            return default
        end
        local function fraction(value, default)
            if type(value) == "boolean" then
                return value and CONST.WORK_TIME_FRACTION or 0
            end
            if type(value) == "number" and value == value and value ~= huge then
                if value <= 0 then return 0 end
                if value > 1 then value = value / 100 end
                return value
            end
            return default
        end
        config.fencing = flag(raw.fencing, config.fencing)
        config.misc_limits = flag(raw.misc_limits, config.misc_limits)
        config.max_clones = number(raw.max_clones, config.max_clones)
        if config.max_clones <= 0 then config.max_clones = CONST.MAX_CLONES end
        config.turbo = flag(raw.turbo, config.turbo)
        config.stage_width = number(raw.stage_width, config.stage_width)
        config.stage_height = number(raw.stage_height, config.stage_height)
        if config.stage_width <= 0 then config.stage_width = CONST.STAGE_WIDTH end
        if config.stage_height <= 0 then config.stage_height = CONST.STAGE_HEIGHT end
        config.interpolation = flag(raw.interpolation, config.interpolation)
        config.work_time = fraction(raw.work_time, config.work_time)
    end
end
local trace_support = {
    PEN_SEGMENT_LIMIT = 200000,
    CLONE_LIST_SHARE_THRESHOLD = 10000,
    CLONE_LIST_COPY_BUDGET = 100000,
    TRACE_LIST_AUTO_LIMIT = 10000,
}

CONST.EFFECT_NAMES = {
    color = true, fisheye = true, whirl = true, pixelate = true,
    mosaic = true, brightness = true, ghost = true,
}
CONST.SOUND_EFFECT_NAMES = { pitch = true, pan = true }
CONST.ROTATION_STYLES = {
    ["all around"] = true, ["left-right"] = true, ["don't rotate"] = true,
}

local function perror(path, message)
    error("scratch.project: " .. path .. ": " .. message, 0)
end

local function rerror(name, message)
    error("scratch." .. name .. ": " .. message, 3)
end

local function type_name(value)
    local t = type(value)
    if t == "table" and value ~= nil and value.__scratch_null then
        return "null"
    end
    return t
end

-- `%s` is space, \t, \n, \v, \f, \r. Testing the two bytes that decide whether
-- anything needs trimming at all is far cheaper than two anchored pattern
-- matches, and every numeric coercion of a string runs through here.
local function trim(text)
    local length = #text
    if length == 0 then
        return text
    end
    local first = LIB.byte(text, 1)
    local last = LIB.byte(text, length)
    if first ~= 32 and (first < 9 or first > 13) and last ~= 32 and (last < 9 or last > 13) then
        return text
    end
    return (LIB.gsub(text, "^%s+", ""):gsub("%s+$", ""))
end

-- trim for a string whose first byte the caller already read: the numeric
-- conversions have it, so they can skip the second read of the leading byte.
local function trim_from(text, first)
    if first ~= 32 and (first < 9 or first > 13) then
        local last = LIB.byte(text, #text)
        if last ~= 32 and (last < 9 or last > 13) then
            return text
        end
    end
    return (LIB.gsub(text, "^%s+", ""):gsub("%s+$", ""))
end

local function is_finite_number(value)
    return type(value) == "number" and value == value and
        value ~= huge and value ~= -huge
end

local function check_finite_number(value, path)
    if not is_finite_number(value) then
        perror(path, "expected a finite number, got " .. type_name(value))
    end
    return value
end

local function check_boolean(value, path)
    if type(value) ~= "boolean" then
        perror(path, "expected a boolean, got " .. type_name(value))
    end
    return value
end

local function check_string(value, path)
    if type(value) ~= "string" then
        perror(path, "expected a string, got " .. type_name(value))
    end
    return value
end

local function check_scalar(value, path)
    local t = type(value)
    if t ~= "number" and t ~= "string" and t ~= "boolean" then
        perror(path, "expected a number, string or boolean, got " .. type_name(value))
    end
    if t == "number" and not is_finite_number(value) then
        perror(path, "expected a finite number")
    end
    return value
end

local function check_array(value, path)
    if type(value) ~= "table" then
        perror(path, "expected an array, got " .. type_name(value))
    end
    local length = #value
    local count = 0
    for key in pairs(value) do
        if type(key) ~= "number" or key ~= LIB.floor(key) or key < 1 or key > length then
            perror(path, "expected a dense array (invalid key " .. tostring(key) .. ")")
        end
        count = count + 1
    end
    if count ~= length then
        perror(path, "expected a dense array")
    end
    return length
end

local function check_fields(value, allowed, path)
    for key in pairs(value) do
        if type(key) ~= "string" or not allowed[key] then
            perror(path, "unknown field '" .. tostring(key) .. "'")
        end
    end
end

local function sorted_keys(map)
    local keys = {}
    for key in pairs(map) do
        keys[#keys + 1] = key
    end
    LIB.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    return keys
end

-- ---------------------------------------------------------------------------
-- JavaScript-compatible scalar conversions
-- ---------------------------------------------------------------------------

-- Every string reaching a numeric conversion is trimmed and handed to
-- tonumber. The first byte alone rules out the great majority of misses
-- (words, punctuation, list text) before either happens: a number can only
-- begin with a digit, a sign, a point, whitespace, or the "Infinity" that
-- js_number_raw names explicitly.
local function js_number_raw(value)
    local t = type(value)
    if t == "number" then
        return value
    elseif t == "boolean" then
        return value and 1 or 0
    elseif t == "nil" then
        return 0
    elseif t == "string" then
        local first = LIB.byte(value, 1)
        if first == nil or not ((first >= 48 and first <= 57) or first == 73 or
                first == 43 or first == 45 or first == 46 or first == 32 or
                (first >= 9 and first <= 13)) then
            return 0 / 0
        end
        -- A string that starts with a digit is never blank and never one of the
        -- Infinity spellings, and tonumber already ignores surrounding spaces,
        -- so it needs no trimming at all.
        if first >= 48 and first <= 57 then
            local number = tonumber(value)
            return number ~= nil and number or 0 / 0
        end
        local text = trim_from(value, first)
        if text == "" then
            return 0
        elseif text == "Infinity" or text == "+Infinity" then
            return huge
        elseif text == "-Infinity" then
            return -huge
        end
        local number = tonumber(text)
        if number ~= nil then
            return number
        end
        return 0 / 0
    end
    return 0 / 0
end

local function num_slow(value)
    local t = type(value)
    if t == "string" then
        local first = LIB.byte(value, 1)
        if first == nil or not ((first >= 48 and first <= 57) or first == 73 or
                first == 43 or first == 45 or first == 46 or first == 32 or
                (first >= 9 and first <= 13)) then
            return 0
        end
        local text = trim_from(value, first)
        if text == "" then
            return 0
        elseif text == "Infinity" or text == "+Infinity" then
            return huge
        elseif text == "-Infinity" then
            return -huge
        end
        local parsed = tonumber(text)
        if parsed == nil or parsed ~= parsed then
            return 0
        end
        return parsed
    elseif t == "boolean" then
        return value and 1 or 0
    end
    return 0
end

local function to_number(value)
    local t = type(value)
    if t == "number" then
        if value ~= value then
            return 0
        end
        return value
    elseif t == "string" then
        local first = LIB.byte(value, 1)
        if first == nil or not ((first >= 48 and first <= 57) or first == 73 or
                first == 43 or first == 45 or first == 46 or first == 32 or
                (first >= 9 and first <= 13)) then
            return 0
        end
        if first >= 48 and first <= 57 then
            local number = tonumber(value)
            if number ~= nil then
                if number ~= number then
                    return 0
                end
                return number
            end
            return 0
        end
        local text = trim_from(value, first)
        if text == "" then
            return 0
        elseif text == "Infinity" or text == "+Infinity" then
            return huge
        elseif text == "-Infinity" then
            return -huge
        end
        local number = tonumber(text)
        if number ~= nil then
            if number ~= number then
                return 0
            end
            return number
        end
        return 0
    elseif t == "boolean" then
        return value and 1 or 0
    end
    return 0
end

CONST.G_FORMATS = {}
for precision = 1, 17 do
    CONST.G_FORMATS[precision] = "%." .. precision .. "g"
end

local function js_number_string(value)
    if value ~= value then
        return "NaN"
    elseif value == huge then
        return "Infinity"
    elseif value == -huge then
        return "-Infinity"
    elseif value == 0 then
        return "0"
    end

    local negative = value < 0
    local magnitude = LIB.abs(value)
    local text

    if magnitude < 1e21 and magnitude == LIB.floor(magnitude) then
        -- Integers inside the int64 range print exactly through tostring, which
        -- skips the printf machinery `%.0f` would run.
        local integer = LIB.tointeger and LIB.tointeger(magnitude)
        text = integer ~= nil and tostring(integer) or LIB.format("%.0f", magnitude)
    else
        -- Shortest %g precision that round-trips. Round-trip is monotonic in
        -- precision, so a binary search finds the same shortest text as the
        -- linear scan in ~5 formats instead of up to 17.
        local low, high = 1, 17
        while low <= high do
            local mid = math.floor((low + high) / 2)
            local candidate = LIB.format(CONST.G_FORMATS[mid], magnitude)
            if tonumber(candidate) == magnitude then
                text = candidate
                high = mid - 1
            else
                low = mid + 1
            end
        end
        if text == nil then
            text = LIB.format("%.17g", magnitude)
        end
        local mantissa, exponent = text:match("^(.-)[eE]([-+]?%d+)$")
        if mantissa ~= nil then
            local exponent_number = tonumber(exponent)
            if exponent_number >= -6 and exponent_number <= 20 then
                local integer_part, fraction_part = mantissa:match("^(%d+)%.?(%d*)$")
                if integer_part == nil then
                    integer_part, fraction_part = "0", mantissa
                end
                local digits = integer_part .. fraction_part
                local point = #integer_part + exponent_number
                if point <= 0 then
                    local zeros = LIB.rep("0", -point)
                    text = "0." .. zeros .. digits
                elseif point >= #digits then
                    text = digits .. LIB.rep("0", point - #digits)
                else
                    text = digits:sub(1, point) .. "." .. digits:sub(point + 1)
                end
                text = text:gsub("(%..-)0+$", "%1")
                text = text:gsub("%.$", "")
            else
                local sign = exponent_number >= 0 and "+" or "-"
                text = mantissa .. "e" .. sign .. tostring(LIB.abs(exponent_number))
            end
        end
    end

    if negative then
        return "-" .. text
    end
    return text
end

to_string = function(value)
    local t = type(value)
    if t == "string" then
        return value
    elseif t == "number" then
        return js_number_string(value)
    elseif t == "boolean" then
        return value and "true" or "false"
    elseif t == "nil" then
        return "null"
    end
    error("scratch: cannot convert a " .. t .. " to a string", 3)
end

-- js_number_raw plus whether the value is blank, so a comparison does not have
-- to trim the same string a second time to find out.
local function js_number_blank(value)
    if type(value) == "string" then
        local first = LIB.byte(value, 1)
        if first == nil or not ((first >= 48 and first <= 57) or first == 73 or
                first == 43 or first == 45 or first == 46 or first == 32 or
                (first >= 9 and first <= 13)) then
            return 0 / 0, false
        end
        if first >= 48 and first <= 57 then
            local number = tonumber(value)
            if number ~= nil then
                return number, false
            end
            return 0 / 0, false
        end
        local text = trim_from(value, first)
        if text == "" then
            return 0, true
        elseif text == "Infinity" or text == "+Infinity" then
            return huge, false
        elseif text == "-Infinity" then
            return -huge, false
        end
        local number = tonumber(text)
        if number ~= nil then
            return number, false
        end
        return 0 / 0, false
    end
    return js_number_raw(value), value == nil
end

local function to_boolean(value)
    local t = type(value)
    if t == "boolean" then
        return value
    elseif t == "string" then
        if value == "" or value == "0" or LIB.lower(value) == "false" then
            return false
        end
        return true
    end
    if t == "number" then
        return value ~= 0 and value == value
    end
    return value ~= nil
end

local function compare_values(a, b)
    -- Scratch never produces nil, but emitted code reads list slots
    -- directly, and a missing item must compare like the empty string it
    -- would read as in scratch-vm.
    if a == nil then a = "" end
    if b == nil then b = "" end
    if a == b then
        return 0
    end
    local ta, tb = type(a), type(b)
    -- Two real numbers are the common case and need none of the coercion
    -- below; only the sign of the result is ever used.
    if ta == "number" then
        if tb == "number" then
            if a == a and b == b then
                return a < b and -1 or 1
            end
        elseif tb == "string" then
            -- A blank string is NaN in Scratch's compare, so the number's
            -- string form is compared against it. Every number string starts
            -- with a digit, '-', 'N' or 'I', all above whitespace, so the
            -- number is always greater.
            local first = LIB.byte(b, 1)
            if first == nil then
                return 1
            end
            if first == 32 or (first >= 9 and first <= 13) then
                if trim_from(b, first) == "" then
                    return 1
                end
            end
        end
    elseif ta == "string" and tb == "number" then
        local first = LIB.byte(a, 1)
        if first == nil then
            return -1
        end
        if first == 32 or (first >= 9 and first <= 13) then
            if trim_from(a, first) == "" then
                return -1
            end
        end
    end
    if ta == "string" and tb == "string" then
        local ba = LIB.byte(a)
        if ba ~= nil and ba >= 48 and ba <= 57 then
            local bb = LIB.byte(b)
            if bb ~= nil and bb >= 48 and bb <= 57 then
                local na, nb
                if #a == 1 then na = ba - 48 else na = tonumber(a) end
                if #b == 1 then nb = bb - 48 else nb = tonumber(b) end
                if na ~= nil and nb ~= nil and na == na and nb == nb then
                    if na == nb then
                        return 0
                    end
                    return na < nb and -1 or 1
                end
            end
        end
    elseif ta == "number" and tb == "string" and a == a then
        local bb = LIB.byte(b)
        if bb ~= nil and bb >= 48 and bb <= 57 then
            local nb
            if #b == 1 then nb = bb - 48 else nb = tonumber(b) end
            if nb ~= nil and nb == nb then
                if a == nb then
                    return 0
                end
                return a < nb and -1 or 1
            end
        end
    elseif ta == "string" and tb == "number" and b == b then
        local ba = LIB.byte(a)
        if ba ~= nil and ba >= 48 and ba <= 57 then
            local na
            if #a == 1 then na = ba - 48 else na = tonumber(a) end
            if na ~= nil and na == na then
                if na == b then
                    return 0
                end
                return na < b and -1 or 1
            end
        end
    end
    local n1, blank1 = js_number_blank(a)
    local n2, blank2 = js_number_blank(b)
    if n1 == 0 and blank1 then
        n1 = 0 / 0
    elseif n2 == 0 and blank2 then
        n2 = 0 / 0
    end
    if n1 ~= n1 or n2 ~= n2 then
        -- Scratch compares these case-insensitively. Lowercasing allocates,
        -- so only do it for text that actually has capitals, which is rare in
        -- the characters and names that reach here.
        local s1 = to_string(a)
        if LIB.find(s1, "%u") ~= nil then
            s1 = LIB.lower(s1)
        end
        local s2 = to_string(b)
        if LIB.find(s2, "%u") ~= nil then
            s2 = LIB.lower(s2)
        end
        if s1 < s2 then
            return -1
        elseif s1 > s2 then
            return 1
        end
        return 0
    end
    if (n1 == huge and n2 == huge) or (n1 == -huge and n2 == -huge) then
        return 0
    end
    return n1 - n2
end

local function is_int_value(value)
    local t = type(value)
    if t == "number" then
        if value ~= value then
            return true
        end
        if value == huge or value == -huge then
            return false
        end
        return value == LIB.floor(value)
    elseif t == "boolean" then
        return true
    elseif t == "string" then
        return LIB.find(value, ".", 1, true) == nil
    end
    return false
end

local function clamp(value, low, high)
    return LIB.min(LIB.max(value, low), high)
end

local function wrap_clamp(value, low, high)
    local range = (high - low) + 1
    return value - math.floor((value - low) / range) * range
end

local function round_half_up(value)
    if value ~= value or value == huge or value == -huge then
        return value
    end
    return math.floor(value + 0.5)
end

local function limit_precision(value)
    local rounded = round_half_up(value)
    local diff = value - rounded
    if diff < 0 then diff = -diff end
    if diff < 1e-9 then
        return rounded
    end
    return value
end

-- ---------------------------------------------------------------------------
-- Colors
-- ---------------------------------------------------------------------------

local function decimal_to_rgb(decimal)
    local value = decimal % 4294967296
    if value < 0 then
        value = value + 4294967296
    end
    local a = math.floor(value / 16777216) % 256
    local r = math.floor(value / 65536) % 256
    local g = math.floor(value / 256) % 256
    local b = value % 256
    return r, g, b, (a > 0) and a or 255
end

local function hex_to_rgb(text)
    local body = text:gsub("^#", "")
    local r, g, b
    if #body == 3 then
        r = tonumber(body:sub(1, 1) .. body:sub(1, 1), 16)
        g = tonumber(body:sub(2, 2) .. body:sub(2, 2), 16)
        b = tonumber(body:sub(3, 3) .. body:sub(3, 3), 16)
    elseif #body == 6 then
        r = tonumber(body:sub(1, 2), 16)
        g = tonumber(body:sub(3, 4), 16)
        b = tonumber(body:sub(5, 6), 16)
    end
    if r == nil or g == nil or b == nil then
        return 0, 0, 0
    end
    return r, g, b
end

local function cast_color(value)
    if type(value) == "string" and LIB.sub(value, 1, 1) == "#" then
        local r, g, b = hex_to_rgb(value)
        return r, g, b, 255
    end
    local number = tonumber(value)
    if number == nil then
        number = to_number(value)
    elseif number ~= number then
        number = 0
    end
    return decimal_to_rgb(number)
end

local function rgb_to_hsv(r, g, b)
    r, g, b = r / 255, g / 255, b / 255
    local x = r
    if g < x then x = g end
    if b < x then x = b end
    local v = r
    if g > v then v = g end
    if b > v then v = b end
    local h, s = 0, 0
    if x ~= v then
        local f
        local i
        if r == x then
            f = g - b
            i = 3
        elseif g == x then
            f = b - r
            i = 5
        else
            f = r - g
            i = 1
        end
        h = ((i - (f / (v - x))) * 60) % 360
        s = (v - x) / v
    end
    return h, s, v
end

local function hsv_to_rgb(h, s, v)
    h = h % 360
    if h < 0 then
        h = h + 360
    end
    if s < 0 then
        s = 0
    elseif s > 1 then
        s = 1
    end
    if v < 0 then
        v = 0
    elseif v > 1 then
        v = 1
    end
    local hf = h / 60
    local i = math.floor(hf)
    local f = hf - i
    local p = v * (1 - s)
    local r, g, b
    if i == 0 then
        r, g, b = v, v * (1 - (s * (1 - f))), p
    elseif i == 1 then
        r, g, b = v * (1 - (s * f)), v, p
    elseif i == 2 then
        r, g, b = p, v, v * (1 - (s * (1 - f)))
    elseif i == 3 then
        r, g, b = p, v * (1 - (s * f)), v
    elseif i == 4 then
        r, g, b = v * (1 - (s * (1 - f))), p, v
    else
        r, g, b = v, p, v * (1 - (s * f))
    end
    return math.floor(r * 255), math.floor(g * 255), math.floor(b * 255)
end

local function mix_rgb(r0, g0, b0, r1, g1, b1, fraction)
    if fraction <= 0 then
        return r0, g0, b0
    elseif fraction >= 1 then
        return r1, g1, b1
    end
    local inverse = 1 - fraction
    return inverse * r0 + fraction * r1,
        inverse * g0 + fraction * g1,
        inverse * b0 + fraction * b1
end

-- ---------------------------------------------------------------------------
-- Compact JSON
-- ---------------------------------------------------------------------------

CONST.JSON_ESCAPES = {
    ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f",
    ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
}

local function json_escape(text)
    return '"' .. text:gsub('[%z\1-\31\\"]', function(character)
        local escaped = CONST.JSON_ESCAPES[character]
        if escaped ~= nil then
            return escaped
        end
        return LIB.format("\\u%04x", LIB.byte(character))
    end) .. '"'
end

local function json_number(value)
    if value ~= value or value == huge or value == -huge then
        return "null"
    end
    return js_number_string(value)
end

local function json_scalar(value)
    local t = type(value)
    if value == nil then
        return "null"
    elseif t == "boolean" then
        return value and "true" or "false"
    elseif t == "number" then
        return json_number(value)
    elseif t == "string" then
        return json_escape(value)
    end
    error("scratch: cannot encode a " .. t .. " as JSON", 3)
end

local function json_map(map, order)
    local parts = {}
    local keys = order or sorted_keys(map)
    for i = 1, #keys do
        local key = keys[i]
        parts[#parts + 1] = json_escape(tostring(key)) .. ":" .. json_scalar(map[key])
    end
    return "{" .. LIB.concat(parts, ",") .. "}"
end

local function json_array(array)
    local parts = {}
    for i = 1, #array do
        parts[#parts + 1] = json_scalar(array[i])
    end
    return "[" .. LIB.concat(parts, ",") .. "]"
end

-- ---------------------------------------------------------------------------
-- Project specification validation
-- ---------------------------------------------------------------------------

CONST.PROJECT_FIELDS = {
    name = true, fps = true, broadcasts = true, stage = true, sprites = true,
}
CONST.STAGE_FIELDS = {
    name = true, costumes = true, sounds = true, variables = true, lists = true,
    scripts = true, procedures = true, volume = true, tempo = true,
    current_costume = true,
}
CONST.SPRITE_FIELDS = {
    name = true, x = true, y = true, direction = true, size = true,
    visible = true, draggable = true, rotation_style = true, layer_order = true,
    current_costume = true, volume = true, costumes = true, sounds = true,
    variables = true, lists = true, scripts = true, procedures = true,
}
CONST.COSTUME_FIELDS = {
    name = true, asset = true, resolution = true, cx = true, cy = true,
    w = true, h = true,
}
CONST.SOUND_FIELDS = {
    name = true, asset = true, samples = true, rate = true, format = true,
}
CONST.PROCEDURE_FIELDS = { proccode = true, params = true, warp = true, body = true, stops = true }
CONST.PARAM_FIELDS = { name = true, type = true, default = true }

CONST.VALID_HATS = {
    green_flag = true, key_pressed = true, this_sprite_clicked = true,
    stage_clicked = true, broadcast = true, backdrop_switches = true,
    greater_than = true, cloned = true,
}

local function normalize_costume(costume, path)
    if type(costume) ~= "table" then
        perror(path, "expected a costume table, got " .. type_name(costume))
    end
    check_fields(costume, CONST.COSTUME_FIELDS, path)
    local name = check_string(costume.name, path .. ".name")
    local asset = costume.asset
    if asset == nil then
        asset = ""
    end
    asset = check_string(asset, path .. ".asset")
    local resolution = costume.resolution
    if resolution == nil then
        resolution = 1
    end
    check_finite_number(resolution, path .. ".resolution")
    if resolution <= 0 then
        perror(path .. ".resolution", "must be greater than zero")
    end
    local cx = costume.cx
    if cx == nil then cx = 0 end
    check_finite_number(cx, path .. ".cx")
    local cy = costume.cy
    if cy == nil then cy = 0 end
    check_finite_number(cy, path .. ".cy")
    local w, h = costume.w, costume.h
    if w ~= nil then
        check_finite_number(w, path .. ".w")
        if w < 0 then perror(path .. ".w", "must not be negative") end
    end
    if h ~= nil then
        check_finite_number(h, path .. ".h")
        if h < 0 then perror(path .. ".h", "must not be negative") end
    end
    return {
        name = name, asset = asset, resolution = resolution,
        cx = cx, cy = cy, w = w, h = h,
    }
end

local function normalize_sound(sound, path)
    if type(sound) ~= "table" then
        perror(path, "expected a sound table, got " .. type_name(sound))
    end
    check_fields(sound, CONST.SOUND_FIELDS, path)
    local name = check_string(sound.name, path .. ".name")
    local asset = sound.asset
    if asset == nil then
        asset = ""
    end
    asset = check_string(asset, path .. ".asset")
    local samples = sound.samples
    if samples == nil then samples = 0 end
    check_finite_number(samples, path .. ".samples")
    if samples < 0 then perror(path .. ".samples", "must not be negative") end
    local rate = sound.rate
    if rate == nil then rate = 44100 end
    check_finite_number(rate, path .. ".rate")
    if rate <= 0 then perror(path .. ".rate", "must be greater than zero") end
    local format = sound.format
    if format ~= nil then
        format = check_string(format, path .. ".format")
    end
    return {
        name = name, asset = asset, samples = samples, rate = rate,
        format = format,
    }
end

local function normalize_costumes(list, path)
    local length = check_array(list, path)
    local result = {}
    for i = 1, length do
        result[i] = normalize_costume(list[i], path .. "[" .. i .. "]")
    end
    return result
end

local function normalize_sounds(list, path)
    local length = check_array(list, path)
    local result = {}
    for i = 1, length do
        result[i] = normalize_sound(list[i], path .. "[" .. i .. "]")
    end
    return result
end

local function normalize_variables(map, path)
    if type(map) ~= "table" then
        perror(path, "expected a table of variables, got " .. type_name(map))
    end
    local result = {}
    for key, value in pairs(map) do
        if type(key) ~= "string" then
            perror(path, "variable names must be strings (got " .. type_name(key) .. ")")
        end
        result[key] = check_scalar(value, path .. "[" .. ("'" .. key .. "'") .. "]")
    end
    return result
end

local function normalize_lists(map, path)
    if type(map) ~= "table" then
        perror(path, "expected a table of lists, got " .. type_name(map))
    end
    local result = {}
    for key, value in pairs(map) do
        if type(key) ~= "string" then
            perror(path, "list names must be strings (got " .. type_name(key) .. ")")
        end
        local item_path = path .. "[" .. ("'" .. key .. "'") .. "]"
        local length = check_array(value, item_path)
        local copy = {}
        for i = 1, length do
            copy[i] = check_scalar(value[i], item_path .. "[" .. i .. "]")
        end
        result[key] = copy
    end
    return result
end

local function count_proccode_params(proccode)
    local count = 0
    local index = 1
    while true do
        local start_position = proccode:find("%", index, true)
        if start_position == nil then
            break
        end
        local kind = proccode:sub(start_position + 1, start_position + 1)
        if kind == "n" or kind == "s" or kind == "b" then
            count = count + 1
        end
        index = start_position + 1
    end
    return count
end

local function normalize_procedure(definition, path)
    if type(definition) ~= "table" then
        perror(path, "expected a procedure table, got " .. type_name(definition))
    end
    check_fields(definition, CONST.PROCEDURE_FIELDS, path)
    local proccode = check_string(definition.proccode, path .. ".proccode")
    local params = definition.params
    if params == nil then params = {} end
    local length = check_array(params, path .. ".params")
    local normalized_params = {}
    for i = 1, length do
        local parameter = params[i]
        local parameter_path = path .. ".params[" .. i .. "]"
        if type(parameter) ~= "table" then
            perror(parameter_path, "expected a parameter table, got " .. type_name(parameter))
        end
        check_fields(parameter, CONST.PARAM_FIELDS, parameter_path)
        local name = check_string(parameter.name, parameter_path .. ".name")
        local kind = parameter.type
        if kind == nil then kind = "number" end
        if kind ~= "number" and kind ~= "boolean" and kind ~= "string" then
            perror(parameter_path .. ".type", "expected 'number', 'string' or 'boolean', got " .. tostring(kind))
        end
        local default = parameter.default
        if default == nil then default = "" end
        check_scalar(default, parameter_path .. ".default")
        normalized_params[i] = { name = name, type = kind, default = default }
    end
    local placeholders = count_proccode_params(proccode)
    if placeholders ~= length then
        perror(path .. ".proccode", "has " .. placeholders .. " parameter placeholders but " ..
            length .. " params were declared")
    end
    local warp = definition.warp
    if warp == nil then warp = false end
    check_boolean(warp, path .. ".warp")
    local body = definition.body
    if type(body) ~= "function" then
        perror(path .. ".body", "expected a function, got " .. type_name(body))
    end
    return {
        key = nil, proccode = proccode, params = normalized_params,
        warp = warp, body = body,
    }
end

local function normalize_procedures(map, path)
    if type(map) ~= "table" then
        perror(path, "expected a table of procedures, got " .. type_name(map))
    end
    local result = {}
    for key, definition in pairs(map) do
        if type(key) ~= "string" and type(key) ~= "number" then
            perror(path, "procedure keys must be strings (got " .. type_name(key) .. ")")
        end
        local procedure = normalize_procedure(definition, path .. "[" .. tostring(key) .. "]")
        procedure.key = tostring(key)
        result[tostring(key)] = procedure
    end
    return result
end

local function normalize_hat(hat, path)
    if type(hat) ~= "table" then
        perror(path, "expected a hat descriptor, got " .. type_name(hat))
    end
    local kind = hat.kind
    if type(kind) ~= "string" or not CONST.VALID_HATS[kind] then
        perror(path .. ".kind", "unknown or missing hat kind '" .. tostring(kind) .. "'")
    end
    if type(hat.fn) ~= "function" then
        perror(path .. ".fn", "expected a function, got " .. type_name(hat.fn))
    end
    local normalized = { kind = kind, fn = hat.fn }
    if kind == "key_pressed" then
        normalized.key = check_string(hat.key, path .. ".key")
    elseif kind == "broadcast" then
        normalized.message = check_string(hat.message, path .. ".message")
    elseif kind == "backdrop_switches" then
        normalized.backdrop = check_string(hat.backdrop, path .. ".backdrop")
    elseif kind == "greater_than" then
        local menu = hat.menu
        if menu ~= "timer" and menu ~= "loudness" then
            perror(path .. ".menu", "expected 'timer' or 'loudness', got " .. tostring(menu))
        end
        normalized.menu = menu
        normalized.value = check_finite_number(hat.value, path .. ".value")
    end
    return normalized
end

local function normalize_scripts(list, path)
    local length = check_array(list, path)
    local result = {}
    for i = 1, length do
        result[i] = normalize_hat(list[i], path .. "[" .. i .. "]")
    end
    return result
end

local function normalize_base_target(spec, path, is_stage, index)
    local costumes = spec.costumes
    if costumes == nil then costumes = {} end
    local sounds = spec.sounds
    if sounds == nil then sounds = {} end
    local variables = spec.variables
    if variables == nil then variables = {} end
    local lists = spec.lists
    if lists == nil then lists = {} end
    local scripts = spec.scripts
    if scripts == nil then scripts = {} end
    local procedures = spec.procedures
    if procedures == nil then procedures = {} end

    local normalized = {
        is_stage = is_stage,
        costumes = normalize_costumes(costumes, path .. ".costumes"),
        sounds = normalize_sounds(sounds, path .. ".sounds"),
        variables = normalize_variables(variables, path .. ".variables"),
        lists = normalize_lists(lists, path .. ".lists"),
        scripts = normalize_scripts(scripts, path .. ".scripts"),
        procedures = normalize_procedures(procedures, path .. ".procedures"),
        x = 0, y = 0, direction = 90, size = 100,
        visible = true, draggable = false, rotation_style = "all around",
        layer_order = 0, current_costume = 0, volume = 100, tempo = 60,
        index = index,
    }

    if spec.volume ~= nil then
        normalized.volume = check_finite_number(spec.volume, path .. ".volume")
    end
    if spec.tempo ~= nil then
        if is_stage then
            normalized.tempo = check_finite_number(spec.tempo, path .. ".tempo")
        end
    end
    if spec.current_costume ~= nil then
        local current = check_finite_number(spec.current_costume, path .. ".current_costume")
        if current ~= LIB.floor(current) or current < 0 then
            perror(path .. ".current_costume", "expected a non-negative integer")
        end
        normalized.current_costume = current
    end
    if #normalized.costumes > 0 and normalized.current_costume >= #normalized.costumes then
        normalized.current_costume = normalized.current_costume % #normalized.costumes
    end
    return normalized
end

local function normalize_stage(spec, path)
    if type(spec) ~= "table" then
        perror(path, "expected the stage table, got " .. type_name(spec))
    end
    check_fields(spec, CONST.STAGE_FIELDS, path)
    local stage = normalize_base_target(spec, path, true, 0)
    local name = spec.name
    if name == nil then name = "Stage" end
    stage.name = check_string(name, path .. ".name")
    return stage
end

local function normalize_sprite(spec, path, index)
    if type(spec) ~= "table" then
        perror(path, "expected a sprite table, got " .. type_name(spec))
    end
    check_fields(spec, CONST.SPRITE_FIELDS, path)
    local sprite = normalize_base_target(spec, path, false, index)
    sprite.name = check_string(spec.name, path .. ".name")
    if sprite.name == "" then
        perror(path .. ".name", "must not be empty")
    end

    local numeric_fields = { "x", "y", "direction", "size", "layer_order" }
    for i = 1, #numeric_fields do
        local field = numeric_fields[i]
        if spec[field] ~= nil then
            sprite[field] = check_finite_number(spec[field], path .. "." .. field)
        end
    end
    if spec.visible ~= nil then
        sprite.visible = check_boolean(spec.visible, path .. ".visible")
    end
    if spec.draggable ~= nil then
        sprite.draggable = check_boolean(spec.draggable, path .. ".draggable")
    end
    if spec.rotation_style ~= nil then
        local style = check_string(spec.rotation_style, path .. ".rotation_style")
        if not CONST.ROTATION_STYLES[style] then
            perror(path .. ".rotation_style", "expected 'all around', 'left-right' or \"don't rotate\"")
        end
        sprite.rotation_style = style
    end
    if spec.layer_order == nil then
        sprite.layer_order = index
    end
    return sprite
end

function S.project(spec)
    if type(spec) ~= "table" then
        perror("project", "expected a table, got " .. type_name(spec))
    end
    check_fields(spec, CONST.PROJECT_FIELDS, "project")

    local name = spec.name
    if name == nil then name = "Project" end
    name = check_string(name, "project.name")

    local fps = spec.fps
    if fps == nil then fps = CONST.DEFAULT_FPS end
    check_finite_number(fps, "project.fps")
    if fps ~= 30 and fps ~= 60 then
        perror("project.fps", "expected 30 or 60, got " .. tostring(fps))
    end

    local broadcasts = spec.broadcasts
    if broadcasts == nil then broadcasts = {} end
    local broadcast_length = check_array(broadcasts, "project.broadcasts")
    local broadcast_list = {}
    for i = 1, broadcast_length do
        broadcast_list[i] = check_string(broadcasts[i], "project.broadcasts[" .. i .. "]")
    end

    local stage_spec = spec.stage
    if stage_spec == nil then stage_spec = {} end
    local stage = normalize_stage(stage_spec, "project.stage")

    local sprites_spec = spec.sprites
    if sprites_spec == nil then sprites_spec = {} end
    local sprite_length = check_array(sprites_spec, "project.sprites")
    local sprites = {}
    local names = {}
    for i = 1, sprite_length do
        local sprite = normalize_sprite(sprites_spec[i], "project.sprites[" .. i .. "]", i)
        if names[sprite.name] then
            perror("project.sprites[" .. i .. "].name", "duplicate sprite name '" .. sprite.name .. "'")
        end
        names[sprite.name] = true
        sprites[i] = sprite
    end

    local project = {
        _scratch_project = true,
        name = name,
        fps = fps,
        broadcasts = broadcast_list,
        stage = stage,
        sprites = sprites,
    }
    return project
end

-- ---------------------------------------------------------------------------
-- Hat constructors
-- ---------------------------------------------------------------------------

-- Assemble a script list from modules, so a sprite whose scripts are split
-- across `sprites/<name>/<group>.lua` can still declare one `scripts` list:
-- `scripts = scratch.scripts{ "sprites.Cat.green_flag", ... }`.
function S.scripts(modules)
    local result = {}
    for _, name in ipairs(modules) do
        for _, script in ipairs(require(name)) do
            result[#result + 1] = script
        end
    end
    return result
end

-- Merge keyed tables from modules, for procedures, variables and lists that
-- were split across several files: `scratch.merge{ "sprites.Cat.procedures_1",
-- ... }`.  Later modules win on a duplicate key.
function S.merge(modules)
    local result = {}
    for _, name in ipairs(modules) do
        for key, value in pairs(require(name)) do
            result[key] = value
        end
    end
    return result
end

function S.when_green_flag(fn)
    return { kind = "green_flag", fn = fn }
end

function S.when_key_pressed(key, fn)
    return { kind = "key_pressed", key = key,
        key_lower = type(key) == "string" and LIB.lower(key) or nil, fn = fn }
end

function S.when_this_sprite_clicked(fn)
    return { kind = "this_sprite_clicked", fn = fn }
end

function S.when_stage_clicked(fn)
    return { kind = "stage_clicked", fn = fn }
end

function S.when_broadcast(message, fn)
    return { kind = "broadcast", message = message,
        message_lower = type(message) == "string" and LIB.lower(message) or nil, fn = fn }
end

function S.when_backdrop_switches_to(backdrop, fn)
    return { kind = "backdrop_switches", backdrop = backdrop,
        backdrop_lower = type(backdrop) == "string" and LIB.lower(backdrop) or nil, fn = fn }
end

function S.when_greater_than(menu, value, fn)
    return { kind = "greater_than", menu = menu, value = value, fn = fn }
end

function S.when_cloned(fn)
    return { kind = "cloned", fn = fn }
end

-- ---------------------------------------------------------------------------
-- Runtime state
-- ---------------------------------------------------------------------------

local function update_pen_rgb(pen)
    local r, g, b = hsv_to_rgb(pen[7] * 360 / 100,
        pen[8] / 100, pen[9] / 100)
    pen[2], pen[3], pen[4] = r, g, b
    pen[13] = false
end

local function ensure_pen_rgb(pen)
    if pen[13] then
        update_pen_rgb(pen)
    end
end

-- set_pen_color is called once per textured pixel. The decimal-to-HSV-to-RGB
-- round trip is deterministic, so cache the resulting pen fields by the raw
-- colour argument; the cache is bounded so arbitrary colours cannot grow it
-- without limit.
local function apply_pen_color(pen, color)
    local cache = CONST.PEN_COLOR_CACHE
    local entry = cache[color]
    if entry ~= nil then
        pen[7] = entry[1]
        pen[8] = entry[2]
        pen[9] = entry[3]
        pen[6] = entry[4]
        pen[10] = entry[5]
        pen[2] = entry[6]
        pen[3] = entry[7]
        pen[4] = entry[8]
        pen[13] = false
        return
    end
    local r, g, b, a = cast_color(color)
    local h, s, v = rgb_to_hsv(r, g, b)
    local pc = (h / 360) * 100
    local ps = s * 100
    local pv = v * 100
    local pt = 100 * (1 - (a / 255))
    local shade = pv / 2
    local rr, gg, bb = hsv_to_rgb(pc * 360 / 100, ps / 100, pv / 100)
    pen[7] = pc
    pen[8] = ps
    pen[9] = pv
    pen[6] = pt
    pen[10] = shade
    pen[2] = rr
    pen[3] = gg
    pen[4] = bb
    pen[13] = false
    local count = CONST.PEN_COLOR_CACHE_COUNT
    if count < 32768 and color ~= nil and color == color then
        cache[color] = { pc, ps, pv, pt, shade, rr, gg, bb }
        CONST.PEN_COLOR_CACHE_COUNT = count + 1
    end
end

local function new_pen_state()
    local pen = {
        [1] = false,
        [5] = 1,
        [6] = 0,
        [7] = 66.66,
        [8] = 100,
        [9] = 100,
        [10] = 50,
    }
    update_pen_rgb(pen)
    return pen
end

local function pen_color_decimal(pen)
    ensure_pen_rgb(pen)
    return pen[2] * 65536 + pen[3] * 256 + pen[4]
end

local function copy_variable_map(source)
    local values = {}
    local names = {}
    for name, value in pairs(source) do
        values[name] = value
        names[#names + 1] = name
    end
    LIB.sort(names)
    return values, names
end

local function copy_list_map(source)
    local lists = {}
    local names = {}
    for name, list in pairs(source) do
        local copy = {}
        for i = 1, #list do
            copy[i] = list[i]
        end
        lists[name] = copy
        names[#names + 1] = name
    end
    LIB.sort(names)
    return lists, names
end

CONST.NAME_TRACKING = setmetatable({}, { __mode = "k" })
CONST.NAME_TRACKING_NEWINDEX = function(tracked, key, value)
    local names = CONST.NAME_TRACKING[tracked]
    if names ~= nil then
        local found = false
        for i = 1, #names do
            if names[i] == key then
                found = true
                break
            end
        end
        if not found then
            names[#names + 1] = key
            LIB.sort(names)
        end
    end
    rawset(tracked, key, value)
end
CONST.NAME_TRACKING_MT = { __newindex = CONST.NAME_TRACKING_NEWINDEX }

local function attach_name_tracking(map, names)
    CONST.NAME_TRACKING[map] = names
    setmetatable(map, CONST.NAME_TRACKING_MT)
    return map
end

function trace_support.copy_lists_for_clone(source)
    local lists = {}
    local names = {}
    local budget = trace_support.CLONE_LIST_COPY_BUDGET
    for name, list in pairs(source) do
        local length = #list
        local copy
        if length > trace_support.CLONE_LIST_SHARE_THRESHOLD or length > budget then
            -- Very large buffers are shared between the original and the
            -- clone rather than duplicating tens of thousands of items.
            copy = list
        else
            copy = {}
            for i = 1, length do
                copy[i] = list[i]
            end
            budget = budget - length
        end
        lists[name] = copy
        names[#names + 1] = name
    end
    LIB.sort(names)
    return lists, names
end

-- §3.0.1 typed shadows: beside the canonical value each variable keeps a
-- numeric form (self.n.x) and a lowercased string form (self.s.x) so emitted
-- code can use native operators on the right representation. Shadow tables
-- are refreshed at every runtime write site and at clone creation.
local function refresh_variable_shadows(state, name)
    local n = state.n
    if n == nil then
        return
    end
    n[name] = to_number((state.vars_raw or state.vars)[name])
end

-- The lowercased string shadow is read only by comparisons and joins. It is
-- computed on demand and never cached: a cached entry would have to be
-- invalidated on every variable write, and the hot pen loops write far more
-- often than any UI script reads the string form.
CONST.SHADOW_STATE_KEY = {}
CONST.STRING_SHADOW_INDEX = function(shadow, name)
    local state = rawget(shadow, CONST.SHADOW_STATE_KEY)
    return to_string(state.vars_raw[name]):lower()
end
CONST.STRING_SHADOW_MT = { __index = CONST.STRING_SHADOW_INDEX }

local function new_string_shadow(state)
    local shadow = {}
    rawset(shadow, CONST.SHADOW_STATE_KEY, state)
    return setmetatable(shadow, CONST.STRING_SHADOW_MT)
end

-- Variables are stored in a raw table; scripts read and write them through a
-- proxy whose __newindex keeps the numeric shadow and the sorted name list in
-- sync. The raw table is also exposed as state.vars_raw / state[6] so the
-- runtime's own hot writes can skip the metamethod.
CONST.install_variable_proxy = function(state, raw, names)
    state.vars_raw = raw
    state.var_names = names
    state.vars = raw
    state.n = {}
    state.s = new_string_shadow(state)
    for name in pairs(raw) do
        refresh_variable_shadows(state, name)
    end
    state.vars = setmetatable({}, {
        __index = raw,
        __newindex = function(_, key, value)
            local store = value == nil and "" or value
            if raw[key] == nil then
                names[#names + 1] = key
                LIB.sort(names)
            end
            raw[key] = store
            local n = state.n
            if n ~= nil then
                local nv = n[key]
                if nv ~= store then
                    if type(store) == "number" then
                        nv = store
                        if nv ~= nv then
                            nv = 0
                        end
                    else
                        nv = tonumber(store)
                        if nv ~= nil then
                            if nv ~= nv then
                                nv = 0
                            end
                        else
                            nv = to_number(store)
                        end
                    end
                    n[key] = nv
                end
            end
        end,
    })
end

local function new_target_state(def, is_original, is_clone, clone_sequence)
    local target = {
        def = def,
        name = def.name,
        is_stage = def.is_stage,
        is_original = is_original,
        is_clone = is_clone,
        clone_sequence = clone_sequence or 0,
        x = def.x,
        y = def.y,
        direction = def.direction,
        size = def.size,
        visible = def.visible,
        draggable = def.draggable,
        rotation_style = def.rotation_style,
        layer_order = def.layer_order,
        current_costume = def.current_costume,
        volume = def.volume,
        tempo = def.tempo,
        costumes = def.costumes,
        sounds = def.sounds,
        scripts = def.scripts,
        procedures = def.procedures,
        effects = { color = 0, fisheye = 0, whirl = 0, pixelate = 0,
            mosaic = 0, brightness = 0, ghost = 0 },
        sound_effects = { pitch = 0, pan = 0 },
        say = "",
        say_type = "say",
        say_usage = 0,
        pen = (not is_clone) and new_pen_state() or nil,
        index = def.index,
        _appearance_version = 0,
        _pen_down = false,
    }
    if not is_clone then
        local raw_vars, var_names = copy_variable_map(def.variables)
        CONST.install_variable_proxy(target, raw_vars, var_names)
        target.lists, target.list_names = copy_list_map(def.lists)
        attach_name_tracking(target.lists, target.list_names)
    end
    return target
end

local function current_costume(target)
    return target.costumes[target.current_costume + 1]
end

local function costume_name(target)
    local costume = current_costume(target)
    if costume == nil then
        return ""
    end
    return costume.name
end

local function set_target_costume(target, index)
    index = round_half_up(index)
    if index ~= index or index == huge or index == -huge then
        index = 0
    end
    local count = #target.costumes
    if count <= 0 then
        if target.current_costume ~= 0 then
            target.current_costume = 0
            target[12] = 0
            target._appearance_version = target._appearance_version + 1
        end
        return
    end
    local next_costume = wrap_clamp(index, 0, count - 1)
    if next_costume ~= target.current_costume then
        target.current_costume = next_costume
        target[12] = next_costume
        target._appearance_version = target._appearance_version + 1
    end
end

local function target_bounds(target)
    if target.is_stage then
        return nil
    end
    local costume = current_costume(target)
    local width, height = 0, 0
    if costume ~= nil and costume.w ~= nil and costume.h ~= nil then
        width = costume.w
        height = costume.h
        if width <= 0 or height <= 0 then
            width, height = 0, 0
        end
    end
    local scale = target.size / 100
    if width <= 0 or height <= 0 then
        local half = 0.5 * scale
        return {
            left = target[15] - half,
            right = target[15] + half,
            top = target[16] + half,
            bottom = target[16] - half,
        }
    end
    local resolution = costume.resolution or 1
    local center_x = (costume.cx or (costume.w * resolution / 2)) / resolution
    local center_y = (costume.cy or (costume.h * resolution / 2)) / resolution
    return {
        left = target[15] - center_x * scale,
        right = target[15] + (width - center_x) * scale,
        top = target[16] + center_y * scale,
        bottom = target[16] - (height - center_y) * scale,
    }
end

-- target_bounds without the table: same expressions, four numbers. The fence
-- runs on every move, and building a bounds table per move was a measurable
-- share of a pen-heavy frame.
local function target_bounds_edges(target)
    if target.is_stage then
        return nil
    end
    local costume = target[14][target[12] + 1]
    local scale = target[13] / 100
    local left_off, right_off, top_off, bottom_off
    if target._bounds_costume == costume and target._bounds_scale == scale then
        left_off = target._bounds_left
        right_off = target._bounds_right
        top_off = target._bounds_top
        bottom_off = target._bounds_bottom
    else
        local width, height = 0, 0
        if costume ~= nil and costume.w ~= nil and costume.h ~= nil then
            width = costume.w
            height = costume.h
            if width <= 0 or height <= 0 then
                width, height = 0, 0
            end
        end
        if width <= 0 or height <= 0 then
            local half = 0.5 * scale
            left_off, right_off, top_off, bottom_off = half, half, half, half
        else
            local resolution = costume.resolution or 1
            local center_x = (costume.cx or (costume.w * resolution / 2)) / resolution
            local center_y = (costume.cy or (costume.h * resolution / 2)) / resolution
            left_off = center_x * scale
            right_off = (width - center_x) * scale
            top_off = center_y * scale
            bottom_off = (height - center_y) * scale
        end
        target._bounds_costume = costume
        target._bounds_scale = scale
        target._bounds_left = left_off
        target._bounds_right = right_off
        target._bounds_top = top_off
        target._bounds_bottom = bottom_off
    end
    local x, y = target[15], target[16]
    return x - left_off, x + right_off, y + top_off, y - bottom_off
end

local function bounds_overlap(a, b)
    return a.left <= b.right and a.right >= b.left and
        a.bottom <= b.top and a.top >= b.bottom
end

local function point_in_bounds(x, y, bounds)
    return x >= bounds.left and x <= bounds.right and
        y >= bounds.bottom and y <= bounds.top
end

-- scratch-render RenderWebGL.js: a sprite must keep at least this many
-- pixels onscreen around the stage edge. SCRA-7 ported the exact clamp of
-- getFencedPositionOfDrawable (including its ceil/floor rounding) into
-- src/host/tw/tw_limits.c; this is that port.

-- scratch-vm RenderedTarget.keepInFence, used by ifOnEdgeBounce: clamp the
-- sprite's bounding box fully inside the stage rectangle. Unlike the
-- renderer fence above this is unconditional and keeps the whole box on
-- stage, so an 8x8 sprite bouncing at x=275 lands at 236, not 240.
local function keep_in_fence_stage(target, new_x, new_y)
    local bounds = target_bounds(target)
    if bounds == nil then
        return new_x, new_y
    end
    local fence_left = -config.stage_width / 2
    local fence_right = config.stage_width / 2
    local fence_top = config.stage_height / 2
    local fence_bottom = -config.stage_height / 2
    local delta_x = new_x - target[15]
    local delta_y = new_y - target[16]
    local left = bounds.left + delta_x
    local right = bounds.right + delta_x
    local top = bounds.top + delta_y
    local bottom = bounds.bottom + delta_y
    local dx, dy = 0, 0
    if left < fence_left then
        dx = dx + (fence_left - left)
    end
    if right > fence_right then
        dx = dx + (fence_right - right)
    end
    if top > fence_top then
        dy = dy + (fence_top - top)
    end
    if bottom < fence_bottom then
        dy = dy + (fence_bottom - bottom)
    end
    return new_x + dx, new_y + dy
end

function trace_support.pen_add_count(runtime, hash_value)
    runtime[1] = runtime[1] + 1
    -- Both terms are below the modulus, so one conditional subtract is exactly
    -- the modulo and skips a second fmod per pen segment.
    local sum = runtime[2] + hash_value % 2147483647
    if sum >= 2147483647 then
        sum = sum - 2147483647
    end
    runtime[2] = sum
end

local function record_pen_move(runtime, target, old_x, old_y)
    if target.is_stage or not target._pen_down then
        return
    end
    if old_x == target[15] and old_y == target[16] then
        return
    end
    local pen = target[1]
    ensure_pen_rgb(pen)
    local color = pen[2] * 65536 + pen[3] * 256 + pen[4]
    trace_support.pen_add_count(runtime,
        LIB.floor(old_x * 1000) + LIB.floor(old_y * 1000) * 7 +
        LIB.floor(target[15] * 1000) * 13 + LIB.floor(target[16] * 1000) * 31 +
        color * 37 + pen[5] * 101)
    if runtime[3] and #runtime.pen_entries < trace_support.PEN_SEGMENT_LIMIT then
        runtime.pen_entries[#runtime.pen_entries + 1] = {
            op = "line",
            x1 = old_x, y1 = old_y, x2 = target[15], y2 = target[16],
            color = color, size = pen[5],
            a = (100 - pen[6]) / 100,
        }
    end
end

local function set_target_xy(target, x, y)
    if target[3] then
        return
    end
    -- Emitted code passes numbers through scratch.num, so the common case is
    -- already numeric; only coerce when it is not. NaN still becomes 0, as
    -- to_number would.
    local nx = tonumber(x)
    if nx == nil then
        x = to_number(x)
    elseif nx ~= nx then
        x = 0
    else
        x = nx
    end
    local ny = tonumber(y)
    if ny == nil then
        y = to_number(y)
    elseif ny ~= ny then
        y = 0
    else
        y = ny
    end
    if config.fencing then
        local sw, sh = config.stage_width, config.stage_height
        local fa, fb, fc, fd
        if target._fence_version == target._appearance_version
                and target._fence_sw == sw and target._fence_sh == sh then
            fa = target._fence_a
            fb = target._fence_b
            fc = target._fence_c
            fd = target._fence_d
        else
            local costume = target[14][target[12] + 1]
            local scale = target[13] / 100
            local left_off, right_off, top_off, bottom_off
            local width, height = 0, 0
            if costume ~= nil and costume.w ~= nil and costume.h ~= nil then
                width = costume.w
                height = costume.h
                if width <= 0 or height <= 0 then
                    width, height = 0, 0
                end
            end
            if width <= 0 or height <= 0 then
                local half = 0.5 * scale
                left_off, right_off, top_off, bottom_off = half, half, half, half
            else
                local resolution = costume.resolution or 1
                local center_x = (costume.cx or (costume.w * resolution / 2)) / resolution
                local center_y = (costume.cy or (costume.h * resolution / 2)) / resolution
                left_off = center_x * scale
                right_off = (width - center_x) * scale
                top_off = center_y * scale
                bottom_off = (height - center_y) * scale
            end
            local w = left_off + right_off
            local h = top_off + bottom_off
            local inset = math.floor((w < h and w or h) / 2)
            local fence = CONST.FENCE_WIDTH
            if inset < fence then
                fence = inset
            end
            local sx = sw / 2 - fence
            local sy = sh / 2 - fence
            fa = sx + right_off
            fb = sx + left_off
            fc = sy + top_off
            fd = sy + bottom_off
            target._bounds_costume = costume
            target._bounds_scale = scale
            target._bounds_left = left_off
            target._bounds_right = right_off
            target._bounds_top = top_off
            target._bounds_bottom = bottom_off
            target._fence_version = target._appearance_version
            target._fence_sw = sw
            target._fence_sh = sh
            target._fence_a = fa
            target._fence_b = fb
            target._fence_c = fc
            target._fence_d = fd
        end
        if x < -fa then
            x = LIB.ceil(-fa)
        elseif x > fb then
            x = LIB.floor(fb)
        end
        if y < -fc then
            y = LIB.ceil(-fc)
        elseif y > fd then
            y = LIB.floor(fd)
        end
    end
    if not target._pen_down then
        target.x, target.y = x, y
        target[15], target[16] = x, y
        return
    end
    local runtime = target[2]
    if runtime == nil then
        target.x, target.y = x, y
        target[15], target[16] = x, y
        return
    end
    local pen = target[1]
    local old_x, old_y = target[15], target[16]
    target.x, target.y = x, y
    target[15], target[16] = x, y
    if old_x == x and old_y == y then
        return
    end
    ensure_pen_rgb(pen)
    local color = pen[2] * 65536 + pen[3] * 256 + pen[4]
    runtime[1] = runtime[1] + 1
    local hash = math.floor(old_x * 1000) + math.floor(old_y * 1000) * 7 +
        math.floor(x * 1000) * 13 + math.floor(y * 1000) * 31 +
        color * 37 + pen[5] * 101
    local sum = runtime[2] + hash % 2147483647
    if sum >= 2147483647 then
        sum = sum - 2147483647
    end
    runtime[2] = sum
    if runtime[3] then
        local entries = runtime.pen_entries
        local count = #entries
        if count < trace_support.PEN_SEGMENT_LIMIT then
            entries[count + 1] = {
                op = "line",
                x1 = old_x, y1 = old_y, x2 = x, y2 = y,
                color = color, size = pen[5],
                a = (100 - pen[6]) / 100,
            }
        end
    end
end

local function set_target_direction(target, direction)
    if target.is_stage then
        return
    end
    if type(direction) == "number" then
        if direction ~= direction then
            direction = 0
        end
    else
        direction = to_number(direction)
    end
    if direction == LIB.huge or direction == -LIB.huge then
        return
    end
    target.direction = wrap_clamp(direction, -179, 180)
end

local function set_target_size(target, size)
    if target.is_stage then
        return
    end
    if type(size) == "number" then
        if size ~= size then
            size = 0
        end
    else
        size = to_number(size)
    end
    local costume = target[14][target[12] + 1]
    local sw, sh = config.stage_width, config.stage_height
    if size == target.size and target._size_costume == costume
            and target._size_sw == sw and target._size_sh == sh then
        return
    end
    if costume ~= nil and costume.w ~= nil and costume.h ~= nil then
        local width = costume.w
        local height = costume.h
        if width > 0 and height > 0 then
            local minimum = costume._min_scale
            if minimum == nil then
                minimum = 5 / width
                local other = 5 / height
                if other > minimum then
                    minimum = other
                end
                if minimum > 1 then
                    minimum = 1
                end
                costume._min_scale = minimum
            end
            local maximum = costume._max_scale
            if maximum == nil or costume._max_sw ~= sw or costume._max_sh ~= sh then
                maximum = (1.5 * sw) / width
                local other_max = (1.5 * sh) / height
                if other_max < maximum then
                    maximum = other_max
                end
                costume._max_scale = maximum
                costume._max_sw = sw
                costume._max_sh = sh
            end
            local scaled = size / 100
            if scaled < minimum then
                scaled = minimum
            elseif scaled > maximum then
                scaled = maximum
            end
            local new_size = scaled * 100
            if new_size ~= target.size then
                target.size = new_size
                target[13] = new_size
                target._appearance_version = target._appearance_version + 1
            end
            target._size_costume = costume
            target._size_sw = sw
            target._size_sh = sh
            return
        end
    end
    if size ~= target.size then
        target.size = size
        target[13] = size
        target._appearance_version = target._appearance_version + 1
    end
    target._size_costume = costume
    target._size_sw = sw
    target._size_sh = sh
end

local function clear_target_effects(target)
    for name in pairs(target.effects) do
        target.effects[name] = 0
    end
end

-- ---------------------------------------------------------------------------
-- Runtime construction
-- ---------------------------------------------------------------------------

local function normalize_seed(seed)
    if seed == nil then
        return 0
    end
    if type(seed) ~= "number" or seed ~= seed or seed == huge or seed == -huge then
        error("scratch.run: seed must be a finite number", 3)
    end
    local state = LIB.floor(seed) % 4294967296
    if state < 0 then
        state = state + 4294967296
    end
    return state
end

local function random_unit(runtime)
    runtime.rng_state = (1664525 * runtime.rng_state + 1013904223) % 4294967296
    return runtime.rng_state / 4294967296
end

local function timer_seconds(runtime)
    return (runtime.now - runtime.timer_base) / 1000
end

function trace_support.selection_includes(filter, name)
    if filter == nil or filter == true then
        return true
    end
    if filter == false then
        return false
    end
    if type(filter) == "string" then
        return filter == name
    end
    if type(filter) == "table" then
        if filter[name] ~= nil then
            return filter[name] ~= false
        end
        for i = 1, #filter do
            if filter[i] == name then
                return true
            end
        end
    end
    return false
end

function trace_support.normalize_pen_mode(value)
    if value == true or value == "full" then
        return "full"
    elseif value == false or value == "none" or value == "0" then
        return false
    end
    return "count"
end

function trace_support.build_trace_config(options, is_huge)
    local trace_option = options.trace
    local trace_table = type(trace_option) == "table" and trace_option or nil
    local config = {
        targets = trace_table and trace_table.targets or nil,
        variables = trace_table and trace_table.variables or nil,
    }

    if trace_table ~= nil and trace_table.lists ~= nil then
        if type(trace_table.lists) == "table" then
            config.lists = trace_table.lists
        else
            config.lists = trace_table.lists and true or false
        end
    else
        local lists = os.getenv("S2L_TRACE_LISTS")
        if lists == "0" then
            config.lists = false
        elseif lists == "1" then
            config.lists = true
        else
            config.lists = not is_huge
            config.auto_lists = true
        end
    end

    if options.trace_pen ~= nil then
        config.pen = trace_support.normalize_pen_mode(options.trace_pen)
    elseif trace_table ~= nil and trace_table.pen ~= nil then
        config.pen = trace_support.normalize_pen_mode(trace_table.pen)
    elseif options.pen_trace ~= nil then
        config.pen = trace_support.normalize_pen_mode(options.pen_trace)
    else
        local pen_mode = os.getenv("S2L_TRACE_PEN")
        if pen_mode == "0" then
            config.pen = false
        elseif pen_mode == "full" then
            config.pen = "full"
        else
            config.pen = "count"
        end
    end
    return config
end

function trace_support.runtime_has_huge_lists(runtime)
    local total = 0
    local function count_target(target)
        for _, list in pairs(target.lists) do
            total = total + #list
            if total > trace_support.TRACE_LIST_AUTO_LIMIT then
                return true
            end
        end
        return false
    end
    if count_target(runtime.stage) then
        return true
    end
    for i = 1, #runtime.originals do
        if count_target(runtime.originals[i]) then
            return true
        end
    end
    return false
end

local function parse_clock_local()
    local text = os.getenv("S2L_CLOCK_LOCAL")
    if text == nil or text == "" then
        return nil
    end
    local year, month, day, hour, minute, second = LIB.match(
        text, "^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)$")
    if year == nil then
        return nil
    end
    local epoch = os.time({
        year = tonumber(year), month = tonumber(month), day = tonumber(day),
        hour = tonumber(hour), min = tonumber(minute), sec = tonumber(second),
    })
    if epoch == nil then
        return nil
    end
    return epoch * 1000
end

local function new_runtime(project, options)
    local runtime = {
        project = project,
        options = options,
        fps = project.fps,
        step_ms = 1000 / project.fps,
        frame = 0,
        now = 0,
        timer_base = 0,
        clock_ms = parse_clock_local(),
        rng_state = normalize_seed(options.seed),
        threads = {},
        threads_dirty = false,
        targets = {},
        originals = {},
        clones = {},
        targets_version = 0,
        ordered_cache = nil,
        ordered_originals_cache = nil,
        ordered_cache_version = -1,
        has_edge_hats = false,
        has_cooperative = false,
        snapshot_buf = {},
        snapshot_count = 0,
        clone_count = 0,
        clone_sequence = 0,
        next_thread_sequence = 0,
        pen_entries = {},
        pen_count = 0,
        pen_hash = 0,
        [1] = 0,
        [2] = 0,
        [3] = false,
        pen_store = false,
        has_dead = false,
        trace_huge = false,
        trace_config = {},
        stop_pending = false,
        clock_base_days = nil,
        work_deadline = nil,
        answer = "",
        answer_ready = false,
        answer_queue_index = 1,
        answer_events = options.answers,
        answer_event_index = 1,
        ask_pending = false,
        pending_answer = nil,
        question = "",
        inputs = {},
        keys_down = CONST.EMPTY_KEYS,
        prev_keys = CONST.EMPTY_KEYS,
        mouse_x = 0,
        mouse_y = 0,
        mouse_down = false,
        prev_mouse_down = false,
        loudness = 0,
        username = "",
        prev_click = nil,
        edge_values = {},
        broadcast_names = {},
        broadcast_order = {},
    }

    local stage = new_target_state(project.stage, true, false, 0)
    stage.__runtime = runtime
    runtime.stage_obj = make_target_object(stage)
    runtime.stage = stage
    runtime.targets[1] = stage

    for i = 1, #project.sprites do
        local target = new_target_state(project.sprites[i], true, false, 0)
        target.__runtime = runtime
        make_target_object(target)
        runtime.originals[#runtime.originals + 1] = target
        runtime.targets[#runtime.targets + 1] = target
    end

    local function register_broadcast(name)
        local lowered = to_string(name):lower()
        if runtime.broadcast_names[lowered] == nil then
            runtime.broadcast_names[lowered] = to_string(name)
            runtime.broadcast_order[#runtime.broadcast_order + 1] = lowered
        end
    end
    for i = 1, #project.broadcasts do
        register_broadcast(project.broadcasts[i])
    end
    for i = 1, #project.stage.scripts do
        local hat = project.stage.scripts[i]
        if hat.kind == "broadcast" then
            register_broadcast(hat.message)
        end
    end
    local edge_hats = false
    for j = 1, #project.stage.scripts do
        if project.stage.scripts[j].kind == "greater_than" then
            edge_hats = true
        end
    end
    for i = 1, #project.sprites do
        local scripts = project.sprites[i].scripts
        for j = 1, #scripts do
            local hat = scripts[j]
            if hat.kind == "broadcast" then
                register_broadcast(hat.message)
            elseif hat.kind == "greater_than" then
                edge_hats = true
            end
        end
    end
    runtime.has_edge_hats = edge_hats

    local has_edge_hats = false
    for i = 1, #project.stage.scripts do
        if project.stage.scripts[i].kind == "greater_than" then
            has_edge_hats = true
            break
        end
    end
    if not has_edge_hats then
        for i = 1, #project.sprites do
            local scripts = project.sprites[i].scripts
            for j = 1, #scripts do
                if scripts[j].kind == "greater_than" then
                    has_edge_hats = true
                    break
                end
            end
            if has_edge_hats then
                break
            end
        end
    end
    runtime.has_edge_hats = has_edge_hats
    runtime.stage.__runtime = runtime
    runtime.trace_huge = trace_support.runtime_has_huge_lists(runtime)
    runtime.trace_config = trace_support.build_trace_config(options, runtime.trace_huge)
    runtime[3] = runtime.trace_config.pen == "full"
    return runtime
end

local function ordered_targets(runtime)
    local version = runtime.targets_version
    if runtime.ordered_cache_version == version then
        return runtime.ordered_cache
    end
    local result = { runtime.stage }
    local originals = runtime.originals_sorted
    if originals == nil then
        originals = {}
        for i = 1, #runtime.originals do
            originals[i] = runtime.originals[i]
        end
        LIB.sort(originals, function(a, b)
            if a.layer_order == b.layer_order then
                return a.index < b.index
            end
            return a.layer_order < b.layer_order
        end)
        runtime.originals_sorted = originals
    end
    local count = 1
    for i = 1, #originals do
        count = count + 1
        result[count] = originals[i]
    end
    -- runtime.clones is kept in clone_sequence order: clones are appended
    -- with increasing sequence numbers and removal preserves the order.
    local clones = runtime.clones
    for i = 1, #clones do
        count = count + 1
        result[count] = clones[i]
    end
    runtime.ordered_cache = result
    runtime.ordered_originals_cache = originals
    runtime.ordered_cache_version = version
    return result
end

local function get_sprite_target(runtime, name)
    name = to_string(name)
    for i = 1, #runtime.originals do
        if runtime.originals[i].name == name then
            return runtime.originals[i]
        end
    end
    for i = 1, #runtime.clones do
        if runtime.clones[i].name == name then
            return runtime.clones[i]
        end
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- Threads and hats
-- ---------------------------------------------------------------------------

local function make_thread(runtime, target, hat)
    runtime.next_thread_sequence = runtime.next_thread_sequence + 1
    local thread = {
        runtime = runtime,
        target = target,
        hat = hat,
        sequence = runtime.next_thread_sequence,
        dead = false,
        yield_state = 0,
        call_keys = {},
        warp_ticks = 0,
        warp_depth = 0,
        warp_start = nil,
        warp_inner = false,
        work_ticks = 0,
        finished = false,
    }
    local object = make_target_object(target)
    thread.co = co_create(function()
        hat.fn(object)
        thread.finished = true
    end)
    runtime.threads[#runtime.threads + 1] = thread
    runtime.threads_dirty = true
    return thread
end

local function find_thread(runtime, target, hat)
    for i = 1, #runtime.threads do
        local thread = runtime.threads[i]
        if not thread.dead and thread.target == target and thread.hat == hat then
            return thread
        end
    end
    return nil
end

local function kill_thread(runtime, thread)
    thread.dead = true
    runtime.has_dead = true
    if CURRENT_THREAD == thread then
        return true
    end
    return false
end

-- scratch-vm replaces a restarted thread in place so its position in the
-- execution order never moves; the sequencer's order is append order, not
-- target order, and the pen ops and broadcasts interleave accordingly.
local function restart_thread(runtime, thread, target, hat)
    local killed_current = false
    if CURRENT_THREAD == thread then
        killed_current = true
    end
    thread.runtime = runtime
    thread.target = target
    thread.hat = hat
    thread.dead = false
    thread.yield_state = 0
    thread.call_keys = {}
    thread.warp_ticks = 0
    thread.warp_depth = 0
    thread.warp_inner = false
    thread.work_ticks = 0
    thread.finished = false
    local object = make_target_object(target)
    thread.co = co_create(function()
        hat.fn(object)
        thread.finished = true
    end)
    runtime.threads_dirty = true
    return thread, killed_current
end

local function hat_matches(hat, kind, options)
    if hat.kind ~= kind then
        return false
    end
    if options.key ~= nil then
        local key = hat.key_lower
        if key == nil then
            if hat.key == nil then
                return false
            end
            key = LIB.lower(hat.key)
        end
        if key ~= options.key then
            return false
        end
    end
    if options.message ~= nil then
        local message = hat.message_lower
        if message == nil then
            if hat.message == nil then
                return false
            end
            message = LIB.lower(hat.message)
        end
        if message ~= options.message then
            return false
        end
    end
    if options.backdrop ~= nil then
        local backdrop = hat.backdrop_lower
        if backdrop == nil then
            if hat.backdrop == nil then
                return false
            end
            backdrop = LIB.lower(hat.backdrop)
        end
        if backdrop ~= options.backdrop then
            return false
        end
    end
    return true
end

local function start_hats(runtime, kind, options)
    options = options or {}
    local started = {}
    local killed_current = false
    local only = options.target
    if only ~= nil then
        -- A targeted hit only ever matches one target, so the ordered target
        -- list (and its sort) is not needed.
        if (kind ~= "cloned" or only.is_clone) and (kind ~= "stage_clicked" or only.is_stage) then
            local scripts = only.scripts
            for j = 1, #scripts do
                local hat = scripts[j]
                if hat_matches(hat, kind, options) then
                    local existing = nil
                    if not options.fresh then
                        existing = find_thread(runtime, only, hat)
                    end
                    if existing ~= nil then
                        if options.restart then
                            local restarted, killed = restart_thread(runtime, existing, only, hat)
                            if killed then
                                killed_current = true
                            end
                            started[#started + 1] = restarted
                        end
                    else
                        started[#started + 1] = make_thread(runtime, only, hat)
                    end
                end
            end
        end
        return started, killed_current
    end
    local targets = ordered_targets(runtime)
    -- scratch-vm walks its executable-target list backwards when starting
    -- hats, so the thread array ends up in reverse target order; match it or
    -- the pen ops and broadcasts interleave in a different order than the
    -- reference renderer records.
    for i = #targets, 1, -1 do
        local target = targets[i]
        if kind ~= "cloned" or target.is_clone then
            if kind ~= "stage_clicked" or target.is_stage then
                local scripts = target.scripts
                for j = 1, #scripts do
                    local hat = scripts[j]
                    if hat_matches(hat, kind, options) then
                        local existing = find_thread(runtime, target, hat)
                        if existing ~= nil then
                            if options.restart then
                                local restarted, killed = restart_thread(runtime, existing, target, hat)
                                if killed then
                                    killed_current = true
                                end
                                started[#started + 1] = restarted
                            end
                        else
                            started[#started + 1] = make_thread(runtime, target, hat)
                        end
                    end
                end
            end
        end
    end
    return started, killed_current
end

local function start_single_hat(runtime, target, hat, restart)
    local existing = find_thread(runtime, target, hat)
    if existing ~= nil then
        if not restart then
            return nil
        end
        kill_thread(runtime, existing)
    end
    return make_thread(runtime, target, hat)
end

local function clear_edge_values(runtime)
    runtime.edge_values = {}
end

-- ---------------------------------------------------------------------------
-- Procedure calls
-- ---------------------------------------------------------------------------

local function require_current(name)
    if CURRENT_THREAD == nil then
        rerror(name, "must be called from a running script")
    end
    return CURRENT_THREAD, CURRENT_TARGET
end

local function yield_frame(name)
    local thread = CURRENT_THREAD
    if thread == nil then
        rerror(name or "yield", "must be called from a running script")
    end
    co_yield()
end

local function yield_same_frame(name)
    local thread = CURRENT_THREAD
    if thread == nil then
        rerror(name or "yield", "must be called from a running script")
    end
    co_yield(SENTINEL.cooperative)
end

-- scratch-vm's isWarp: any "run without screen refresh" frame anywhere in
-- the call stack makes the whole subtree run without yielding, including
-- non-warp procedures called from inside a warp procedure. warp_depth counts
-- the warp frames on the stack, so a positive depth is the same predicate
-- without a per-call table push/pop and reverse scan.
local function thread_is_warp(thread)
    return thread.warp_depth > 0
end

local function work_budget_exceeded(thread)
    local runtime = thread.runtime
    if runtime == nil or runtime.work_deadline == nil then
        return false
    end
    return LIB.clock() * 1000 >= runtime.work_deadline
end

local function warp_work_yield(thread)
    if config.work_time <= 0 then
        return
    end
    local ticks = thread.work_ticks + 1
    if ticks >= CONST.WORK_CHECK_INTERVAL then
        thread.work_ticks = 0
        if work_budget_exceeded(thread) then
            yield_frame("work_time")
        end
    else
        thread.work_ticks = ticks
    end
end

-- A warp ("run without screen refresh") block keeps the frame until
-- CONST.WARP_TIME milliseconds of wall time have gone by, which is what
-- scratch-vm measures. Counting loop iterations instead made a fifty-line
-- parse run out of budget: Mast 3D's OBJ cache was cut after ~200 of its
-- 40,813 lines every time, so the region loader that runs next in the frame
-- found an empty mesh and the scene drew no triangles at all. The clock is
-- read once every CONST.WARP_CHECK_TICKS iterations so the check stays cheap.
local function warp_budget_spent(thread)
    if not config.misc_limits then
        return false
    end
    local ticks = thread.warp_ticks + 1
    if ticks < CONST.WARP_CHECK_TICKS then
        thread.warp_ticks = ticks
        return false
    end
    thread.warp_ticks = 0
    local now = LIB.clock()
    local started = thread.warp_start
    if started == nil then
        thread.warp_start = now
        return false
    end
    if now - started >= CONST.WARP_TIME / 1000 then
        thread.warp_start = nil
        return true
    end
    return false
end

local function loop_yield(thread)
    if thread_is_warp(thread) then
        if warp_budget_spent(thread) then
            yield_frame("loop")
            return
        end
        if config.work_time > 0 then
            warp_work_yield(thread)
        end
    else
        yield_frame("loop")
    end
end

call_procedure = function(runtime, target, key, ...)
    local definition = target.procedures[key]
    if definition == nil then
        return
    end
    local nparams = #definition.params

    local thread = CURRENT_THREAD
    local recursive = false
    if thread ~= nil then
        local call_keys = thread.call_keys
        for i = 1, #call_keys do
            if call_keys[i] == key then
                recursive = true
                break
            end
        end
    end

    local warp = definition.warp
    local previous_warp_inner = nil
    if thread ~= nil then
        thread.call_keys[#thread.call_keys + 1] = key
        previous_warp_inner = thread.warp_inner
        thread.warp_inner = warp
        if warp then
            if thread.warp_depth == 0 then
                thread.warp_ticks = 0
            end
            thread.warp_depth = thread.warp_depth + 1
        elseif recursive then
            yield_frame("call")
        end
    end

    -- scratch-vm's stopThisScript pops the stack to the enclosing
    -- procedures_call and continues in the CALLER after it; only a stop with
    -- no procedure frame left ends the thread. A custom block therefore has
    -- to swallow the sentinel and return normally, or every "stop this
    -- script" inside a procedure kills the whole thread (Mast 3D's filler
    -- raises it mid-frame and the render thread dies). SENTINEL.all and
    -- SENTINEL.thread still unwind to the thread.
    local object = target.object
    if object == nil then
        object = make_target_object(target)
    end
    local body = definition.body
    local ok, result
    if definition.stops == false then
        -- The decompiler proves this body can never raise STOP_THIS, so the
        -- protected call would only ever be unwound by a real error, which
        -- unwinds to the thread anyway. Mast 3D's rasteriser is called tens of
        -- thousands of times a frame, and paying for a pcall on each call is
        -- 8% of the frame.
        if nparams == 0 then
            body(object)
        elseif select("#", ...) >= nparams then
            body(object, ...)
        else
            local arguments = { ... }
            local values = {}
            for i = 1, nparams do
                local value = arguments[i]
                if value == nil then
                    value = definition.params[i].default
                end
                values[i] = value
            end
            body(object, LIB.unpack(values, 1, nparams))
        end
        ok = true
    elseif nparams == 0 then
        ok, result = pcall(body, object)
    elseif select("#", ...) >= nparams then
        ok, result = pcall(body, object, ...)
    else
        local arguments = { ... }
        local values = {}
        for i = 1, nparams do
            local value = arguments[i]
            if value == nil then
                value = definition.params[i].default
            end
            values[i] = value
        end
        ok, result = pcall(body, object, LIB.unpack(values, 1, nparams))
    end

    if thread ~= nil then
        thread.call_keys[#thread.call_keys] = nil
        thread.warp_inner = previous_warp_inner
        if warp then
            thread.warp_depth = thread.warp_depth - 1
            if thread.warp_depth == 0 then
                thread.warp_ticks = 0
            end
        end
    end

    if not ok then
        if result == SENTINEL.this then
            return
        end
        error(result, 0)
    end
end

-- ---------------------------------------------------------------------------
-- Stopping and clones
-- ---------------------------------------------------------------------------

local function dispose_clone(runtime, clone)
    if not clone.is_clone then
        return
    end
    for i = 1, #runtime.threads do
        local thread = runtime.threads[i]
        if not thread.dead and thread.target == clone then
            thread.dead = true
            runtime.has_dead = true
        end
    end
    for i = #runtime.clones, 1, -1 do
        if runtime.clones[i] == clone then
            LIB.remove(runtime.clones, i)
        end
    end
    for i = #runtime.targets, 1, -1 do
        if runtime.targets[i] == clone then
            LIB.remove(runtime.targets, i)
        end
    end
    runtime.targets_version = runtime.targets_version + 1
    runtime.clone_count = runtime.clone_count - 1
    if runtime.clone_count < 0 then
        runtime.clone_count = 0
    end
end

local function stop_all_runtime(runtime)
    if CURRENT_THREAD ~= nil then
        -- scratch-vm's stopAll clears runtime.threads while stepThreads keeps
        -- stepping its captured pass, so threads queued behind the caller run
        -- their last slice this frame and nothing runs afterwards. Kill the
        -- caller now, the rest at the end of the frame (step_runtime consumes
        -- stop_pending).
        CURRENT_THREAD.dead = true
        runtime.has_dead = true
        runtime.stop_pending = true
    else
        for i = 1, #runtime.threads do
            runtime.threads[i].dead = true
        end
        runtime.has_dead = true
        runtime.threads = {}
    end
    local clones = {}
    for i = 1, #runtime.clones do
        clones[#clones + 1] = runtime.clones[i]
    end
    for i = 1, #clones do
        dispose_clone(runtime, clones[i])
    end
    runtime.clones = {}
    runtime.clone_count = 0
    runtime.targets_version = runtime.targets_version + 1
    for i = 1, #runtime.targets do
        local target = runtime.targets[i]
        target.say = ""
        clear_target_effects(target)
        for name in pairs(target.sound_effects) do
            target.sound_effects[name] = 0
        end
    end
    if CURRENT_THREAD ~= nil then
        error(SENTINEL.all, 0)
    end
end

local function stop_other_runtime(runtime, current)
    local target = current.target
    for i = 1, #runtime.threads do
        local thread = runtime.threads[i]
        if not thread.dead and thread ~= current and thread.target == target then
            thread.dead = true
            runtime.has_dead = true
        end
    end
end

local function make_clone(runtime, source)
    if source == nil or source.is_stage or runtime.clone_count >= config.max_clones then
        return nil
    end
    runtime.clone_count = runtime.clone_count + 1
    runtime.clone_sequence = runtime.clone_sequence + 1
    local clone = new_target_state(source.def, false, true, runtime.clone_sequence)
    clone.__runtime = runtime
    clone.x = source.x
    clone.y = source.y
    clone[15] = source[15]
    clone[16] = source[16]
    clone.direction = source.direction
    clone.size = source.size
    clone[13] = source[13]
    clone.visible = source.visible
    clone.draggable = source.draggable
    clone.current_costume = source.current_costume
    clone[12] = source[12]
    clone.rotation_style = source.rotation_style
    local raw_vars, var_names = copy_variable_map(source.vars_raw or source.vars)
    CONST.install_variable_proxy(clone, raw_vars, var_names)
    clone.lists, clone.list_names = trace_support.copy_lists_for_clone(source.lists)
    attach_name_tracking(clone.lists, clone.list_names)
    local clone_effects = clone.effects
    local source_effects = source.effects
    clone_effects.color = source_effects.color
    clone_effects.fisheye = source_effects.fisheye
    clone_effects.whirl = source_effects.whirl
    clone_effects.pixelate = source_effects.pixelate
    clone_effects.mosaic = source_effects.mosaic
    clone_effects.brightness = source_effects.brightness
    clone_effects.ghost = source_effects.ghost
    clone._pen_down = source._pen_down
    clone.pen = {
        [1] = source.pen[1],
        [2] = source.pen[2],
        [3] = source.pen[3],
        [4] = source.pen[4],
        [5] = source.pen[5],
        [6] = source.pen[6],
        [7] = source.pen[7],
        [8] = source.pen[8],
        [9] = source.pen[9],
        [10] = source.pen[10],
        [11] = source.pen[11],
        [12] = source.pen[12],
        [13] = source.pen[13],
    }
    clone.layer_order = source.layer_order
    clone.original = source
    make_target_object(clone)
    runtime.clones[#runtime.clones + 1] = clone
    runtime.targets[#runtime.targets + 1] = clone
    runtime.targets_version = runtime.targets_version + 1
    start_hats(runtime, "cloned", { target = clone, restart = false, fresh = true })
    return clone
end

-- ---------------------------------------------------------------------------
-- Inputs and hat events
-- ---------------------------------------------------------------------------

local function normalize_key_name(key)
    local cache = CONST.KEY_NAME_CACHE
    local cached = cache[key]
    if cached ~= nil then
        return cached
    end
    local name = to_string(key):lower()
    if name == " " or name == "spacebar" then
        name = "space"
    elseif name == "arrowup" or name == "up" then
        name = "up arrow"
    elseif name == "arrowdown" or name == "down" then
        name = "down arrow"
    elseif name == "arrowleft" or name == "left" then
        name = "left arrow"
    elseif name == "arrowright" or name == "right" then
        name = "right arrow"
    end
    cache[key] = name
    return name
end

local function clamp_mouse_x(value)
    local n = to_number(value)
    if n ~= n then return 0 end
    n = LIB.floor(n + 0.5)
    local half = CONST.STAGE_WIDTH / 2
    if n < -half then return -half end
    if n > half then return half end
    return n
end

local function clamp_mouse_y(value)
    local n = to_number(value)
    if n ~= n then return 0 end
    n = LIB.floor(n + 0.5)
    local half = CONST.STAGE_HEIGHT / 2
    if n < -half then return -half end
    if n > half then return half end
    return n
end

local function mouse_inside_stage(runtime)
    return runtime.mouse_x > -CONST.STAGE_WIDTH / 2 and runtime.mouse_x < CONST.STAGE_WIDTH / 2
        and runtime.mouse_y > -CONST.STAGE_HEIGHT / 2 and runtime.mouse_y < CONST.STAGE_HEIGHT / 2
end

local function update_inputs(runtime, frame_index)
    local source = runtime.options.inputs
    if type(source) == "function" then
        source = source(frame_index)
    end
    if source == nil then
        source = CONST.EMPTY_INPUTS
    end
    runtime.inputs = source
    runtime.frame_key_events = nil
    runtime.frame_mouse_events = nil

    if source == CONST.EMPTY_INPUTS then
        runtime.prev_keys = runtime.keys_down
        if runtime.keys_down ~= CONST.EMPTY_KEYS then
            runtime.keys_down = CONST.EMPTY_KEYS
        end
        runtime.prev_mouse_down = runtime.mouse_down
    else
        if type(source.key_events) == "table" then
            runtime.frame_key_events = source.key_events
        else
            local raw_keys = source.keys
            local single_key = source.key
            if raw_keys == nil and single_key == nil then
                if runtime.keys_down ~= CONST.EMPTY_KEYS then
                    runtime.prev_keys = runtime.keys_down
                    runtime.keys_down = CONST.EMPTY_KEYS
                end
            else
                local keys = {}
                if type(raw_keys) == "table" then
                    local list = {}
                    for key, value in pairs(raw_keys) do
                        if type(key) == "number" and type(value) == "string" then
                            list[#list + 1] = value
                        elseif value then
                            list[#list + 1] = to_string(key)
                        end
                    end
                    LIB.sort(list)
                    for i = 1, #list do
                        keys[normalize_key_name(list[i])] = true
                    end
                end
                if single_key ~= nil then
                    keys[normalize_key_name(single_key)] = true
                end
                runtime.prev_keys = runtime.keys_down
                runtime.keys_down = keys
            end
        end

        if type(source.mouse_events) == "table" then
            runtime.frame_mouse_events = source.mouse_events
        else
            if source.mouse_x ~= nil then
                runtime.mouse_x = clamp_mouse_x(source.mouse_x)
            end
            if source.mouse_y ~= nil then
                runtime.mouse_y = clamp_mouse_y(source.mouse_y)
            end
            runtime.prev_mouse_down = runtime.mouse_down
            if source.mouse_down ~= nil then
                runtime.mouse_down = to_boolean(source.mouse_down)
            end
        end
        if source.loudness ~= nil then
            runtime.loudness = to_number(source.loudness)
        end
        if source.username ~= nil then
            runtime.username = to_string(source.username)
        end
    end

    local answer_events = runtime.answer_events
    if type(answer_events) == "table" then
        while runtime.answer_event_index <= #answer_events do
            local event = answer_events[runtime.answer_event_index]
            local due = tonumber(event.frame) or 0
            if due > frame_index then break end
            local force = event.force == true
            if not runtime.ask_pending and not force then break end
            runtime.answer_event_index = runtime.answer_event_index + 1
            local answer = to_string(event.answer or "")
            if runtime.ask_pending then
                runtime.ask_pending = false
                runtime.pending_answer = answer
            end
            if force then
                runtime.answer = answer
            end
        end
    end
end

local function process_key_events(runtime)
    local events = runtime.frame_key_events
    if type(events) == "table" then
        if runtime.keys_down == CONST.EMPTY_KEYS then
            runtime.keys_down = {}
        end
        for i = 1, #events do
            local event = events[i]
            local key = normalize_key_name(event.key)
            if event.down == true then
                runtime.keys_down[key] = true
                if key ~= "any" then
                    start_hats(runtime, "key_pressed", { key = key, restart = false })
                end
                start_hats(runtime, "key_pressed", { key = "any", restart = false })
            else
                runtime.keys_down[key] = nil
            end
        end
        return
    end
    local keys_down = runtime.keys_down
    if keys_down == CONST.EMPTY_KEYS then
        return
    end
    local pressed = {}
    local prev_keys = runtime.prev_keys
    for key, down in pairs(keys_down) do
        if down and not prev_keys[key] then
            pressed[#pressed + 1] = key
        end
    end
    if #pressed == 0 then
        return
    end
    LIB.sort(pressed)
    for i = 1, #pressed do
        local key = pressed[i]
        if key ~= "any" then
            start_hats(runtime, "key_pressed", { key = key, restart = false })
        end
        start_hats(runtime, "key_pressed", { key = "any", restart = false })
    end
end

CONST.PICK_ASSET_CACHE = {}
CONST.PICK_MODULES = {}

CONST.load_pick_module = function(name)
    local modules = CONST.PICK_MODULES
    local module = modules[name]
    if module == nil then
        local ok, loaded = pcall(require, name)
        if ok and type(loaded) == "table" then
            modules[name] = loaded
            return loaded
        end
        modules[name] = false
        return nil
    end
    return module or nil
end

CONST.pick_asset_path = function(asset)
    if type(asset) ~= "string" or asset == "" then
        return nil
    end
    if io == nil or io.open == nil then
        return nil
    end
    if asset:match("^%a:[/\\]") or asset:sub(1, 1) == "/" or asset:sub(1, 1) == "\\" then
        return asset
    end
    local path = (package and package.path) or ""
    for entry in path:gmatch("[^;]+") do
        local prefix = entry:match("^(.-)[/\\]stdlib[/\\]%?%.lua$")
        if prefix ~= nil then
            if prefix == "" then
                prefix = "."
            end
            local candidate = prefix .. "/assets/" .. asset
            local file = io.open(candidate, "rb")
            if file ~= nil then
                file:close()
                return candidate
            end
        end
    end
    local candidate = "assets/" .. asset
    local file = io.open(candidate, "rb")
    if file ~= nil then
        file:close()
        return candidate
    end
    return nil
end

CONST.pick_asset_data = function(asset)
    local cache = CONST.PICK_ASSET_CACHE
    local entry = cache[asset]
    if entry ~= nil then
        return entry
    end
    local path = CONST.pick_asset_path(asset)
    if path == nil then
        cache[asset] = false
        return false
    end
    local file = io.open(path, "rb")
    if file == nil then
        cache[asset] = false
        return false
    end
    local data = file:read("*a")
    file:close()
    if data == nil then
        cache[asset] = false
        return false
    end
    local lower = LIB.lower(asset)
    local result = false
    if lower:sub(-4) == ".png" then
        local png = CONST.load_pick_module("scratch.png")
        if png ~= nil and png.decode_bytes ~= nil then
            local ok, decoded = pcall(png.decode_bytes, data)
            if ok and decoded ~= nil then
                local pixels = decoded.pixels
                local alpha = {}
                for i = 1, #pixels do
                    alpha[i] = (pixels[i] % 256 > 0) and "\1" or "\0"
                end
                result = {
                    kind = "png",
                    w = decoded.w,
                    h = decoded.h,
                    alpha = LIB.concat(alpha),
                }
            end
        end
    elseif lower:sub(-4) == ".svg" then
        local svg = CONST.load_pick_module("scratch.svg_hit")
        if svg ~= nil and svg.parse ~= nil then
            local ok, parsed = pcall(svg.parse, data)
            if ok and parsed ~= nil then
                result = { kind = "svg", parsed = parsed }
            end
        end
    end
    cache[asset] = result
    return result
end

CONST.pick_alpha_at = function(target, mx, my)
    local costumes = target[14] or target.costumes
    local index = target[12] or target.current_costume or 0
    local costume = costumes and costumes[index + 1]
    if costume == nil then
        return nil
    end
    local w, h = costume.w, costume.h
    if w == nil or h == nil or w <= 0 or h <= 0 then
        return nil
    end
    local asset = costume.asset
    if asset == nil or asset == "" then
        return nil
    end
    local entry = CONST.pick_asset_data(asset)
    if entry == false then
        return nil
    end
    local cx = costume.cx
    if cx == nil then
        cx = w / 2
    end
    local cy = costume.cy
    if cy == nil then
        cy = h / 2
    end
    local size = target[13] or target.size or 100
    local direction = target.direction or 90
    local style = target.rotation_style
    local scale_x, scale_y = size, size
    local final_direction = direction
    if style == "don't rotate" then
        final_direction = 90
    elseif style == "left-right" then
        final_direction = 90
        if direction < 0 then
            scale_x = -size
        end
    end
    local rotation = (270 - final_direction) * LIB.pi / 180
    local c = LIB.cos(rotation)
    local s = LIB.sin(rotation)
    local adjusted0 = (cx - w / 2) * scale_x / 100
    local adjusted1 = -((cy - h / 2) * scale_y / 100)
    local skin0 = w * scale_x / 100
    local skin1 = h * scale_y / 100
    local m00 = skin0 * c
    local m01 = skin0 * s
    local m10 = skin1 * (-s)
    local m11 = skin1 * c
    local tx = c * adjusted0 + (-s) * adjusted1 + (target[15] or target.x or 0)
    local ty = s * adjusted0 + c * adjusted1 + (target[16] or target.y or 0)
    local det = m00 * m11 - m01 * m10
    if det == 0 then
        return nil
    end
    local inv00 = m11 / det
    local inv01 = -m01 / det
    local inv10 = -m10 / det
    local inv11 = m00 / det
    local inv12 = -(inv00 * tx + inv01 * ty)
    local inv13 = -(inv10 * tx + inv11 * ty)
    local u = 0.5 - (mx * inv00 + my * inv10 + inv12)
    local v = (mx * inv01 + my * inv11 + inv13) + 0.5
    if LIB.abs(u) < 1e-6 then
        u = 0
    end
    if LIB.abs(v) < 1e-6 then
        v = 0
    end
    if u >= 0 and u < 1 and v >= 0 and v < 1 then
        local effects = target.effects
        if effects ~= nil then
            local mosaic = effects.mosaic or 0
            if mosaic ~= 0 then
                local m = LIB.floor((LIB.abs(mosaic) + 10) / 10 + 0.5)
                if m < 1 then
                    m = 1
                elseif m > 512 then
                    m = 512
                end
                u = (m * u) % 1
                v = (m * v) % 1
            end
            local pixelate = effects.pixelate or 0
            if pixelate ~= 0 then
                local p = LIB.abs(pixelate) / 10
                if p > 0 then
                    local texel_x = w / p
                    local texel_y = h / p
                    u = (LIB.floor(u * texel_x) + 0.5) / texel_x
                    v = (LIB.floor(v * texel_y) + 0.5) / texel_y
                end
            end
            local whirl = effects.whirl or 0
            if whirl ~= 0 then
                local angle = -whirl * LIB.pi / 180
                local ox = u - 0.5
                local oy = v - 0.5
                local magnitude = LIB.sqrt(ox * ox + oy * oy)
                local factor = 1 - magnitude / 0.5
                if factor < 0 then
                    factor = 0
                end
                local actual = angle * factor * factor
                local sw = LIB.sin(actual)
                local cw = LIB.cos(actual)
                u = cw * ox + sw * oy + 0.5
                v = -sw * ox + cw * oy + 0.5
            end
            local fisheye = effects.fisheye or 0
            if fisheye ~= 0 then
                local power = (fisheye + 100) / 100
                if power < 0 then
                    power = 0
                end
                local vx = (u - 0.5) / 0.5
                local vy = (v - 0.5) / 0.5
                local length = LIB.sqrt(vx * vx + vy * vy)
                if length > 0 then
                    local capped = length < 1 and length or 1
                    local r = capped ^ power * (length > 1 and length or 1)
                    u = 0.5 + r * (vx / length) * 0.5
                    v = 0.5 + r * (vy / length) * 0.5
                end
            end
        end
    end
    if u < -1e-9 or u > 1 + 1e-9 or v < -1e-9 or v > 1 + 1e-9 then
        return false
    end
    if entry.kind == "png" then
        local px = LIB.floor(u * (entry.w - 1))
        local py = LIB.floor(v * (entry.h - 1))
        if px < 0 or px >= entry.w or py < 0 or py >= entry.h then
            return false
        end
        return entry.alpha:byte(py * entry.w + px + 1) == 1
    elseif entry.kind == "svg" then
        local svg = CONST.load_pick_module("scratch.svg_hit")
        if svg == nil or svg.contains == nil then
            return nil
        end
        if u < 0 then u = 0 elseif u > 1 then u = 1 end
        if v < 0 then v = 0 elseif v > 1 then v = 1 end
        return svg.contains(entry.parsed, u, v)
    end
    return nil
end

local function click_target(runtime)
    local targets = ordered_targets(runtime)
    local mx, my = runtime.mouse_x, runtime.mouse_y
    for i = #targets, 1, -1 do
        local target = targets[i]
        if not target.is_stage and target.visible then
            local effects = target.effects
            local ghost = effects and effects.ghost or 0
            if ghost < 100 then
                local alpha = CONST.pick_alpha_at(target, mx, my)
                if alpha == true then
                    return target
                elseif alpha == nil then
                    local bounds = target_bounds(target)
                    if bounds ~= nil and point_in_bounds(mx, my, bounds) then
                        return target
                    end
                end
            end
        end
    end
    return nil
end

local function start_click_hats(runtime, target, is_down)
    if target ~= nil then
        if target.draggable then
            if not is_down then
                start_hats(runtime, "this_sprite_clicked", { target = target, restart = true })
            end
        elseif is_down then
            start_hats(runtime, "this_sprite_clicked", { target = target, restart = true })
        end
    elseif is_down then
        start_hats(runtime, "stage_clicked", { restart = true })
    end
end

local function process_mouse_events(runtime)
    local events = runtime.frame_mouse_events
    if type(events) == "table" then
        for i = 1, #events do
            local event = events[i]
            if event.x ~= nil then
                runtime.mouse_x = clamp_mouse_x(event.x)
            end
            if event.y ~= nil then
                runtime.mouse_y = clamp_mouse_y(event.y)
            end
            if event.down ~= nil then
                local new_down = to_boolean(event.down)
                local old_down = runtime.mouse_down
                runtime.mouse_down = new_down
                if new_down ~= old_down and not event.was_dragged and not event.wasDragged
                    and mouse_inside_stage(runtime) then
                    start_click_hats(runtime, click_target(runtime), new_down)
                end
            end
        end
        runtime.prev_mouse_down = runtime.mouse_down
        runtime.prev_click = runtime.inputs.click
        return
    end
    local click = runtime.inputs.click
    if click == nil and runtime.prev_click == nil and
            runtime.mouse_down == runtime.prev_mouse_down then
        return
    end
    local clicked = false
    local target = nil
    if click then
        if click ~= runtime.prev_click then
            clicked = true
            if click == true then
                target = click_target(runtime)
            elseif to_string(click):lower() == "stage" then
                target = nil
            else
                target = get_sprite_target(runtime, to_string(click))
            end
        end
    elseif runtime.mouse_down and not runtime.prev_mouse_down then
        if mouse_inside_stage(runtime) then
            clicked = true
            target = click_target(runtime)
        end
    elseif runtime.prev_mouse_down and not runtime.mouse_down then
        if mouse_inside_stage(runtime) then
            local up_target = click_target(runtime)
            if up_target ~= nil and up_target.draggable then
                start_hats(runtime, "this_sprite_clicked", { target = up_target, restart = true })
            end
        end
    end
    runtime.prev_click = click
    if not clicked then
        return
    end
    if target ~= nil then
        if target.draggable then
            return
        end
        start_hats(runtime, "this_sprite_clicked", { target = target, restart = true })
    else
        start_hats(runtime, "stage_clicked", { restart = true })
    end
end

local function process_edge_hats(runtime)
    if not runtime.has_edge_hats then
        return
    end
    local targets = ordered_targets(runtime)
    for i = 1, #targets do
        local target = targets[i]
        local values = runtime.edge_values[target]
        if values == nil then
            values = {}
            runtime.edge_values[target] = values
        end
        local scripts = target.scripts
        for j = 1, #scripts do
            local hat = scripts[j]
            if hat.kind == "greater_than" then
                local current_value
                if hat.menu == "timer" then
                    current_value = timer_seconds(runtime)
                else
                    current_value = runtime.loudness
                end
                local predicate = current_value > hat.value
                local old = values[hat]
                values[hat] = predicate
                if predicate and not old then
                    start_single_hat(runtime, target, hat, false)
                end
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- Scheduler, trace and public entry points
-- ---------------------------------------------------------------------------

local function has_threads(runtime)
    for i = 1, #runtime.threads do
        if not runtime.threads[i].dead then
            return true
        end
    end
    return false
end

local function step_runtime(runtime)
    local step_index = runtime.frame
    runtime.frame = step_index + 1
    -- Match the reference harness's virtual clock expression exactly
    -- (frame * 1000 / fps): multiplying by a pre-rounded step_ms lands a
    -- hair above the boundary at frames like 10 or 16 and fires waits and
    -- timer hats one frame early.
    runtime.now = step_index * 1000 / runtime.fps
    update_inputs(runtime, step_index)
    process_key_events(runtime)
    process_mouse_events(runtime)
    if runtime.has_edge_hats then
        local script_now = runtime.now
        if step_index > 0 then
            runtime.now = (step_index - 1) * 1000 / runtime.fps
        end
        process_edge_hats(runtime)
        runtime.now = script_now
    end
    local stage_obj = runtime.stage_obj
    if S.stage ~= stage_obj then
        S.stage = stage_obj
    end

    local gen = (runtime.run_gen or 0) + 1
    runtime.run_gen = gen
    local executed = 0
    local budget_ms = nil
    if config.work_time > 0 then
        budget_ms = config.work_time * runtime.step_ms
        runtime.work_deadline = LIB.clock() * 1000 + budget_ms
        if LIB.set_work_deadline ~= nil then
            LIB.set_work_deadline(runtime.work_deadline)
        end
    else
        if runtime.work_deadline ~= nil and LIB.set_work_deadline ~= nil then
            LIB.set_work_deadline(0)
        end
        runtime.work_deadline = nil
    end
    -- The thread list stays in append order like scratch-vm's sequencer:
    -- new threads push onto the end, restarts replace in place, and the
    -- end-of-frame compaction preserves relative order. Sorting by target
    -- rank reordered execution against the reference renderer.
    local threads = runtime.threads
    local resume = coroutine.resume
    local scanned = 0
    local full_scan = true
    while true do
        -- Like TurboWarp's outer stepThreads loop, the work-time budget is
        -- checked between passes: one heavy thread yields itself (the warp
        -- loop and S.yield checks) and the rest of the pass still runs, so a
        -- loading thread cannot starve the other scripts every frame.
        if budget_ms ~= nil and LIB.clock() * 1000 >= runtime.work_deadline then
            break
        end
        threads = runtime.threads
        local total = #threads
        local first
        if full_scan then
            first = 1
            full_scan = false
        else
            first = scanned + 1
            if first > total then
                break
            end
        end
        local have_coop = false
        for i = first, total do
            local thread = threads[i]
            if not thread.dead and thread.run_gen ~= gen then
                thread.run_gen = gen
                executed = executed + 1
                CURRENT_THREAD = thread
                CURRENT_TARGET = thread.target
                -- A warp block gets a fresh CONST.WARP_TIME slice on each
                -- turn, so the wall clock is re-armed rather than carried
                -- over from the previous frame.
                thread.warp_start = nil
                local ok, result = resume(thread.co)
                if not ok then
                    if result == SENTINEL.all or result == SENTINEL.this or result == SENTINEL.thread then
                        thread.dead = true
                        runtime.has_dead = true
                    else
                        CURRENT_THREAD = nil
                        CURRENT_TARGET = nil
                        error("scratch: runtime error in " .. thread.target.name .. ": " ..
                            tostring(result), 0)
                    end
                elseif thread.finished then
                    thread.dead = true
                    runtime.has_dead = true
                elseif result == SENTINEL.cooperative then
                    thread.yield_state = 2
                    have_coop = true
                else
                    thread.yield_state = 1
                end
                if executed >= 10000 then
                    break
                end
            end
        end
        scanned = total
        if executed >= 10000 then
            break
        end
        -- A stop_all mid-pass ends the frame after this pass: scratch-vm's
        -- outer stepThreads loop finds runtime.threads empty and exits, so
        -- cooperative re-runs never happen in the stop frame.
        if runtime.stop_pending then
            break
        end
        if have_coop then
            for j = 1, #runtime.threads do
                local thread = runtime.threads[j]
                if thread.yield_state == 2 and not thread.dead then
                    thread.yield_state = 0
                    thread.run_gen = 0
                end
            end
            full_scan = true
        elseif #runtime.threads == total then
            break
        end
    end
    runtime.work_deadline = nil
    if budget_ms ~= nil and LIB.set_work_deadline ~= nil then
        LIB.set_work_deadline(0)
    end

    -- Threads queued behind a stop_all ran their last slice above; now the
    -- frame is over and nothing may survive into the next one.
    local threads = runtime.threads
    local total = #threads
    if runtime.stop_pending then
        runtime.stop_pending = false
        for i = 1, #threads do
            threads[i].dead = true
        end
        runtime.has_dead = true
    end

    if runtime.has_dead then
        runtime.has_dead = false
        threads = runtime.threads
        local n = #threads
        local keep = 0
        for i = 1, n do
            local thread = threads[i]
            if not thread.dead then
                keep = keep + 1
                threads[keep] = thread
            end
        end
        for i = keep + 1, n do
            threads[i] = nil
        end
    end
    CURRENT_THREAD = nil
    CURRENT_TARGET = nil
end

local function start_project(runtime)
    runtime.answer = ""
    runtime.answer_ready = false
    runtime.question = ""
    runtime.answer_queue_index = 1
    runtime.answer_event_index = 1
    runtime.ask_pending = false
    runtime.pending_answer = nil
    runtime.timer_base = 0
    runtime.now = 0
    runtime.frame = 0
    clear_edge_values(runtime)
    local targets = ordered_targets(runtime)
    for i = 1, #targets do
        targets[i].say = ""
        clear_target_effects(targets[i])
        for name in pairs(targets[i].sound_effects) do
            targets[i].sound_effects[name] = 0
        end
    end
    start_hats(runtime, "green_flag", { restart = true })
end

local function initialize_runtime(project, options)
    if type(project) ~= "table" or not project._scratch_project then
        error("scratch.run: project must be created by scratch.project", 3)
    end
    options = options or {}
    local runtime = new_runtime(project, options)
    project._rt = runtime
    ACTIVE_RT = runtime
    S.stage = runtime.stage.object
    start_project(runtime)
    return runtime
end

local function ensure_runtime(project)
    if type(project) ~= "table" or not project._scratch_project then
        error("scratch.step: project must be created by scratch.project", 3)
    end
    if project._rt == nil then
        return initialize_runtime(project, {})
    end
    ACTIVE_RT = project._rt
    S.stage = project._rt.stage.object
    return project._rt
end

local function effect_snapshot(target)
    local effects = {}
    for _, name in ipairs({ "brightness", "color", "fisheye", "ghost",
        "mosaic", "pixelate", "whirl" }) do
        local value = target.effects[name]
        if value ~= nil and value ~= 0 then
            effects[name] = value
        end
    end
    return effects
end

local function target_snapshot(target, config)
    local variables = {}
    if config.variables ~= false then
        for i = 1, #target.var_names do
            local name = target.var_names[i]
            if trace_support.selection_includes(config.variables, name) then
                variables[name] = target.vars[name]
            end
        end
    end
    local lists = {}
    local include_lists = config.lists ~= false
    if include_lists and config.auto_lists then
        for i = 1, #target.list_names do
            if #target.lists[target.list_names[i]] >
                    trace_support.TRACE_LIST_AUTO_LIMIT then
                include_lists = false
                break
            end
        end
    end
    if include_lists then
        for i = 1, #target.list_names do
            local name = target.list_names[i]
            if trace_support.selection_includes(config.lists, name) then
                local source = target.lists[name]
                local copy = {}
                for j = 1, #source do
                    copy[j] = source[j]
                end
                lists[name] = copy
            end
        end
    end
    return {
        name = target.name,
        clone = target.is_clone,
        x = target[15],
        y = target[16],
        direction = target.direction,
        size = target.size,
        visible = target.visible,
        costume = target.current_costume + 1,
        volume = target.volume,
        effects = effect_snapshot(target),
        variables = variables,
        lists = lists,
        say = (target.say ~= "" and target.say or nil),
        pen_down = target[1][1],
    }
end

local function snapshot_runtime(runtime)
    local config = runtime.trace_config or {}
    local targets = ordered_targets(runtime)
    local target_snapshots = {}
    for i = 1, #targets do
        local target = targets[i]
        if trace_support.selection_includes(config.targets, target.name) then
            target_snapshots[#target_snapshots + 1] = target_snapshot(target, config)
        end
    end
    local mouse = {
        x = runtime.mouse_x,
        y = runtime.mouse_y,
        down = runtime.mouse_down,
    }
    local pen = nil
    if config.pen == "full" then
        -- The entries are built fresh for this frame and dropped once the
        -- snapshot is taken, so they are handed over as they are and the stamp
        -- reference is resolved in place. Copying each one cost a table
        -- allocation and a pairs() walk per pen segment per frame.
        pen = runtime.pen_entries
        for i = 1, #pen do
            local entry = pen[i]
            if entry.op == "stamp" then
                local target_ref = entry.target_ref
                entry.target_ref = nil
                -- The reference indexes a stamp by its target's position in the
                -- ordered target list (stage, originals, clones), zero-based.
                local index = -1
                for idx = 1, #targets do
                    if targets[idx] == target_ref then
                        index = idx - 1
                        break
                    end
                end
                entry.target = index
            end
        end
    end
    local frame = runtime.frame
    if frame > 0 then
        frame = frame - 1
    end
    local snapshot = {
        frame = frame,
        targets = target_snapshots,
        timer = (runtime.now - runtime.timer_base) / 1000,
        answer = runtime.answer,
        mouse = mouse,
        clones = runtime.clone_count,
    }
    if config.pen ~= false then
        snapshot.pen_count = runtime[1]
        snapshot.pen_hash = runtime[2]
    end
    if pen ~= nil then
        snapshot.pen = pen
    end
    return snapshot
end

local function encode_target(target)
    local parts = {}
    parts[#parts + 1] = '{"name":' .. json_escape(target.name)
    parts[#parts + 1] = ',"clone":' .. (target.clone and "true" or "false")
    parts[#parts + 1] = ',"x":' .. json_number(target.x)
    parts[#parts + 1] = ',"y":' .. json_number(target.y)
    parts[#parts + 1] = ',"direction":' .. json_number(target.direction)
    parts[#parts + 1] = ',"size":' .. json_number(target.size)
    parts[#parts + 1] = ',"visible":' .. (target.visible and "true" or "false")
    parts[#parts + 1] = ',"costume":' .. json_number(target.costume)
    parts[#parts + 1] = ',"volume":' .. json_number(target.volume)
    parts[#parts + 1] = ',"effects":' .. json_map(target.effects)
    if target.variables ~= nil then
        parts[#parts + 1] = ',"variables":' .. json_map(target.variables)
    end
    if target.lists ~= nil then
        local list_parts = {}
        local list_names = sorted_keys(target.lists)
        for i = 1, #list_names do
            local name = list_names[i]
            list_parts[#list_parts + 1] = json_escape(name) .. ":" ..
                json_array(target.lists[name])
        end
        parts[#parts + 1] = ',"lists":{' .. LIB.concat(list_parts, ",") .. "}"
    end
    if target.say == nil then
        parts[#parts + 1] = ',"say":null'
    else
        parts[#parts + 1] = ',"say":' .. json_escape(target.say)
    end
    parts[#parts + 1] = ',"pen_down":' .. (target.pen_down and "true" or "false")
    parts[#parts + 1] = "}"
    return LIB.concat(parts)
end

local function encode_trace(snapshot)
    local targets = {}
    for i = 1, #snapshot.targets do
        targets[i] = encode_target(snapshot.targets[i])
    end
    local pen_parts = {}
    if snapshot.pen ~= nil then
        for i = 1, #snapshot.pen do
            local entry = snapshot.pen[i]
            local fields = {}
            local names = sorted_keys(entry)
            for j = 1, #names do
                local name = names[j]
                fields[#fields + 1] = json_escape(name) .. ":" .. json_scalar(entry[name])
            end
            pen_parts[i] = "{" .. LIB.concat(fields, ",") .. "}"
        end
    end
    local encoded = '{"frame":' .. tostring(snapshot.frame) ..
        ',"targets":[' .. LIB.concat(targets, ",") .. "]" ..
        ',"timer":' .. json_number(snapshot.timer) ..
        ',"answer":' .. json_escape(snapshot.answer) ..
        ',"mouse":' .. json_map(snapshot.mouse, { "x", "y", "down" }) ..
        ',"clones":' .. tostring(snapshot.clones)
    if snapshot.pen_count ~= nil then
        encoded = encoded .. ',"pen_count":' .. tostring(snapshot.pen_count) ..
            ',"pen_hash":' .. tostring(snapshot.pen_hash)
    end
    if snapshot.pen ~= nil then
        encoded = encoded .. ',"pen":[' .. LIB.concat(pen_parts, ",") .. "]"
    end
    return encoded .. "}"
end

local function sleep_for(seconds)
    local finish = os.clock() + seconds
    while os.clock() < finish do
        -- Busy wait: stock Lua has no portable sub-second sleep.
    end
end

local function emit_frame(runtime)
    local options = runtime.options
    local needs_snapshot = options.trace == true or
        type(options.trace) == "function" or
        type(options.trace) == "table" or options.render ~= nil
    if not needs_snapshot then
        return
    end
    local snapshot = snapshot_runtime(runtime)
    if options.trace == true or type(options.trace) == "table" then
        io.write(encode_trace(snapshot), "\n")
    elseif type(options.trace) == "function" then
        options.trace(snapshot)
    end
    if options.render ~= nil then
        options.render(snapshot.targets[1])
    end
    -- The pen array holds this frame's ops only, like the reference capture:
    -- a snapshot copies the entries, so the list can be dropped once the
    -- frame is emitted. pen_count and pen_hash stay cumulative.
    runtime.pen_entries = {}
end

function S.step(project)
    local runtime = ensure_runtime(project)
    step_runtime(runtime)
    return snapshot_runtime(runtime)
end

function S.run(project, options)
    if type(project) ~= "table" or not project._scratch_project then
        error("scratch.run: project must be created by scratch.project", 3)
    end
    if options == nil then
        options = {}
    end
    if options.frames ~= nil then
        local frames = options.frames
        if type(frames) ~= "number" or frames ~= LIB.floor(frames) or frames < 0 then
            error("scratch.run: frames must be a non-negative integer", 3)
        end
    end
    local runtime = initialize_runtime(project, options)
    if options.warmup ~= nil then
        local warmup = options.warmup
        if type(warmup) ~= "number" or warmup ~= LIB.floor(warmup) or warmup < 0 then
            error("scratch.run: warmup must be a non-negative integer", 3)
        end
        for _ = 1, warmup do
            step_runtime(runtime)
            emit_frame(runtime)
        end
        if type(options.on_warmup) == "function" then
            options.on_warmup()
        end
    end
    if options.frames ~= nil then
        for _ = 1, options.frames do
            step_runtime(runtime)
            emit_frame(runtime)
            if options.realtime and not config.turbo then
                sleep_for(runtime.step_ms / 1000)
            end
        end
    else
        while has_threads(runtime) do
            step_runtime(runtime)
            emit_frame(runtime)
            if options.realtime and not config.turbo then
                sleep_for(runtime.step_ms / 1000)
            end
        end
    end
    return project
end

function S.trace(project)
    local runtime = ensure_runtime(project)
    return snapshot_runtime(runtime)
end

function S.stop()
    if ACTIVE_RT ~= nil then
        stop_all_runtime(ACTIVE_RT)
    end
end

-- ---------------------------------------------------------------------------
-- Waiting and bubbles
-- ---------------------------------------------------------------------------

local function wait_seconds(seconds, name)
    local target = CURRENT_TARGET
    if target == nil then
        require_current(name)
    end
    local runtime = target.__runtime
    local duration
    if type(seconds) == "number" then
        if seconds ~= seconds then seconds = 0 end
        duration = seconds * 1000
    else
        duration = to_number(seconds) * 1000
    end
    if duration < 0 then
        duration = 0
    end
    local wake = runtime.now + duration
    yield_frame(name)
    while runtime.now < wake do
        yield_frame(name)
    end
end

local function format_bubble_text(text)
    if type(text) == "number" and LIB.abs(text) >= 0.01 and text % 1 ~= 0 then
        text = LIB.format("%.2f", text)
    else
        text = to_string(text)
    end
    if #text > 330 then
        text = text:sub(1, 330)
    end
    return text
end

local function set_bubble(target, text, kind)
    target.say_type = kind
    target.say_usage = target.say_usage + 1
    target.say = format_bubble_text(text)
    return target.say_usage
end

local function clear_bubble_if_usage(target, usage)
    if target.say_usage == usage then
        target.say = ""
    end
end

local function thread_is_alive(thread)
    return not thread.dead and co_status(thread.co) ~= "dead"
end

local function wait_for_threads(threads, name, first_frame)
    if #threads == 0 then
        return
    end
    local frame_yield = first_frame == true
    while true do
        local waiting = false
        local all_frame_waiting = true
        for i = 1, #threads do
            local thread = threads[i]
            if thread_is_alive(thread) then
                waiting = true
                if thread.yield_state ~= 1 then
                    all_frame_waiting = false
                end
            end
        end
        if not waiting then
            return
        end
        if frame_yield or all_frame_waiting then
            frame_yield = false
            yield_frame(name)
        elseif config.work_time > 0 and CURRENT_THREAD ~= nil and
                CURRENT_THREAD.runtime ~= nil and
                CURRENT_THREAD.runtime.work_deadline ~= nil and
                LIB.clock() * 1000 >= CURRENT_THREAD.runtime.work_deadline then
            yield_frame(name)
        else
            yield_same_frame(name)
        end
    end
end

-- ---------------------------------------------------------------------------
-- Motion
-- ---------------------------------------------------------------------------

function S.move(steps)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("move")
    end
    if target.is_stage then
        return
    end
    if type(steps) == "number" then
        if steps ~= steps then steps = 0 end
    else
        steps = to_number(steps)
    end
    local direction = target.direction
    local cos_dir, sin_dir
    if target._move_dir == direction then
        cos_dir = target._move_cos
        sin_dir = target._move_sin
    else
        local radians = (90 - direction) * LIB.pi / 180
        cos_dir = LIB.cos(radians)
        sin_dir = LIB.sin(radians)
        target._move_dir = direction
        target._move_cos = cos_dir
        target._move_sin = sin_dir
    end
    set_target_xy(target, target[15] + steps * cos_dir, target[16] + steps * sin_dir)
end

function S.turn_right(degrees)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("turn_right")
    end
    if type(degrees) == "number" then
        if degrees ~= degrees then degrees = 0 end
    else
        degrees = to_number(degrees)
    end
    set_target_direction(target, target.direction + degrees)
end

function S.turn_left(degrees)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("turn_left")
    end
    if type(degrees) == "number" then
        if degrees ~= degrees then degrees = 0 end
    else
        degrees = to_number(degrees)
    end
    set_target_direction(target, target.direction - degrees)
end

local function lookup_goto_position(runtime, target_name)
    if target_name == "_mouse_" then
        return runtime.mouse_x, runtime.mouse_y
    elseif target_name == "_random_" then
        return round_half_up(config.stage_width * (random_unit(runtime) - 0.5)),
            round_half_up(config.stage_height * (random_unit(runtime) - 0.5))
    end
    local other = get_sprite_target(runtime, target_name)
    if other == nil then
        return nil
    end
    return other.x, other.y
end

function S.goto_(target_name)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("goto_")
    end
    if target.is_stage then
        return
    end
    local x, y = lookup_goto_position(target.__runtime, target_name)
    if x ~= nil then
        set_target_xy(target, x, y)
    end
end

function S.goto_xy(x, y)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("goto_xy")
    end
    if target.is_stage then
        return
    end
    set_target_xy(target, x, y)
end

local function glide_to_position(target, seconds, end_x, end_y)
    if target.is_stage then
        return
    end
    local runtime = target.__runtime
    seconds = to_number(seconds)
    if seconds <= 0 then
        set_target_xy(target, end_x, end_y)
        return
    end
    local start_x, start_y = target[15], target[16]
    local duration = seconds * 1000
    local start_time = runtime.now
    yield_frame("glide")
    while true do
        local fraction = (runtime.now - start_time) / duration
        if fraction < 1 then
            set_target_xy(target,
                start_x + (end_x - start_x) * fraction,
                start_y + (end_y - start_y) * fraction)
            yield_frame("glide")
        else
            set_target_xy(target, end_x, end_y)
            return
        end
    end
end

function S.glide_to(seconds, target_name)
    local _, target = require_current("glide_to")
    local x, y = lookup_goto_position(target.__runtime, target_name)
    if x ~= nil then
        glide_to_position(target, seconds, x, y)
    end
end

function S.glide_to_xy(seconds, x, y)
    local _, target = require_current("glide_to_xy")
    glide_to_position(target, seconds, to_number(x), to_number(y))
end

function S.point_in_direction(direction)
    local _, target = require_current("point_in_direction")
    set_target_direction(target, direction)
end

function S.point_towards(target_name)
    local _, target = require_current("point_towards")
    if target.is_stage then
        return
    end
    local runtime = target.__runtime
    if target_name == "_random_" then
        set_target_direction(target, round_half_up(random_unit(runtime) * 360) - 180)
        return
    end
    local target_x, target_y
    if target_name == "_mouse_" then
        target_x, target_y = runtime.mouse_x, runtime.mouse_y
    else
        local other = get_sprite_target(runtime, target_name)
        if other == nil then
            return
        end
        target_x, target_y = other.x, other.y
    end
    local dx = target_x - target[15]
    local dy = target_y - target[16]
    set_target_direction(target, 90 - LIB.atan2(dy, dx) * 180 / LIB.pi)
end

function S.change_x(dx)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("change_x")
    end
    if type(dx) == "number" then
        if dx ~= dx then dx = 0 end
    else
        dx = to_number(dx)
    end
    set_target_xy(target, target[15] + dx, target[16])
end

function S.set_x(x)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("set_x")
    end
    set_target_xy(target, x, target[16])
end

function S.change_y(dy)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("change_y")
    end
    if type(dy) == "number" then
        if dy ~= dy then dy = 0 end
    else
        dy = to_number(dy)
    end
    set_target_xy(target, target[15], target[16] + dy)
end

function S.set_y(y)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("set_y")
    end
    set_target_xy(target, target[15], y)
end

function S.bounce_on_edge()
    local _, target = require_current("bounce_on_edge")
    if target.is_stage then
        return
    end
    local bounds = target_bounds(target)
    if bounds == nil then
        return
    end
    local distance_left = LIB.max(0, (config.stage_width / 2) + bounds.left)
    local distance_top = LIB.max(0, (config.stage_height / 2) - bounds.top)
    local distance_right = LIB.max(0, (config.stage_width / 2) - bounds.right)
    local distance_bottom = LIB.max(0, (config.stage_height / 2) + bounds.bottom)
    local nearest = nil
    local minimum = huge
    if distance_left < minimum then
        minimum = distance_left
        nearest = "left"
    end
    if distance_top < minimum then
        minimum = distance_top
        nearest = "top"
    end
    if distance_right < minimum then
        minimum = distance_right
        nearest = "right"
    end
    if distance_bottom < minimum then
        minimum = distance_bottom
        nearest = "bottom"
    end
    if minimum > 0 then
        return
    end
    local radians = (90 - target.direction) * LIB.pi / 180
    local dx = LIB.cos(radians)
    local dy = -LIB.sin(radians)
    if nearest == "left" then
        dx = LIB.max(0.2, LIB.abs(dx))
    elseif nearest == "top" then
        dy = LIB.max(0.2, LIB.abs(dy))
    elseif nearest == "right" then
        dx = 0 - LIB.max(0.2, LIB.abs(dx))
    elseif nearest == "bottom" then
        dy = 0 - LIB.max(0.2, LIB.abs(dy))
    end
    set_target_direction(target, LIB.atan2(dy, dx) * 180 / LIB.pi + 90)
    local fenced_x, fenced_y = keep_in_fence_stage(target, target[15], target[16])
    set_target_xy(target, fenced_x, fenced_y)
end

function S.set_rotation_style(style)
    local _, target = require_current("set_rotation_style")
    style = to_string(style)
    if CONST.ROTATION_STYLES[style] then
        target.rotation_style = style
    end
end

function S.x()
    local _, target = require_current("x")
    return limit_precision(target[15])
end

function S.y()
    local _, target = require_current("y")
    return limit_precision(target[16])
end

function S.direction()
    local _, target = require_current("direction")
    return target.direction
end

-- ---------------------------------------------------------------------------
-- Looks
-- ---------------------------------------------------------------------------

function S.say(message)
    local _, target = require_current("say")
    set_bubble(target, message, "say")
end

function S.say_for(message, seconds)
    local _, target = require_current("say_for")
    local usage = set_bubble(target, message, "say")
    wait_seconds(seconds, "say_for")
    clear_bubble_if_usage(target, usage)
end

function S.think(message)
    local _, target = require_current("think")
    set_bubble(target, message, "think")
end

function S.think_for(message, seconds)
    local _, target = require_current("think_for")
    local usage = set_bubble(target, message, "think")
    wait_seconds(seconds, "think_for")
    clear_bubble_if_usage(target, usage)
end

function S.show()
    local _, target = require_current("show")
    if not target.is_stage then
        target.visible = true
    end
end

function S.hide()
    local _, target = require_current("hide")
    if not target.is_stage then
        target.visible = false
    end
end

local function costume_index_by_name(target, name)
    local index = target.costume_index
    if index == nil then
        index = {}
        local costumes = target.costumes
        for i = 1, #costumes do
            local costume_name = costumes[i].name
            if index[costume_name] == nil then
                index[costume_name] = i
            end
        end
        target.costume_index = index
    end
    return index[name]
end

local function looks_set_costume(target, requested)
    local requested_type = type(requested)
    if requested_type == "number" then
        local count = #target.costumes
        if count <= 0 then
            if target.current_costume ~= 0 then
                target.current_costume = 0
                target[12] = 0
                target._appearance_version = target._appearance_version + 1
            end
            return
        end
        local index = requested - 1
        if index ~= index or index == LIB.huge or index == -LIB.huge then
            index = 0
        else
            index = LIB.floor(index + 0.5)
        end
        local next_costume = index - LIB.floor(index / count) * count
        if next_costume ~= target.current_costume then
            target.current_costume = next_costume
            target[12] = next_costume
            target._appearance_version = target._appearance_version + 1
        end
        return
    end
    local name = requested_type == "string" and requested or to_string(requested)
    local index = target.costume_index
    if index == nil then
        index = {}
        local costumes = target.costumes
        for i = 1, #costumes do
            local costume_name = costumes[i].name
            if index[costume_name] == nil then
                index[costume_name] = i
            end
        end
        target.costume_index = index
    end
    local found = index[name]
    if found ~= nil then
        local next_costume = found - 1
        if next_costume ~= target.current_costume then
            target.current_costume = next_costume
            target[12] = next_costume
            target._appearance_version = target._appearance_version + 1
        end
        return
    end
    if name == "next costume" then
        set_target_costume(target, target.current_costume + 1)
    elseif name == "previous costume" then
        set_target_costume(target, target.current_costume - 1)
    else
        local trimmed = trim(name)
        if trimmed ~= "" then
            local number = tonumber(trimmed)
            if number ~= nil and number == number then
                set_target_costume(target, number - 1)
            end
        end
    end
end

function S.switch_costume_to(costume)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("switch_costume_to")
    end
    looks_set_costume(target, costume)
end

function S.next_costume()
    local _, target = require_current("next_costume")
    set_target_costume(target, target.current_costume + 1)
end

local function set_backdrop(runtime, requested)
    local stage = runtime.stage
    local count = #stage.costumes
    if type(requested) == "number" then
        set_target_costume(stage, requested - 1)
    else
        local name = to_string(requested)
        local index = costume_index_by_name(stage, name)
        if index ~= nil then
            set_target_costume(stage, index - 1)
        elseif name == "next backdrop" then
            set_target_costume(stage, stage.current_costume + 1)
        elseif name == "previous backdrop" then
            set_target_costume(stage, stage.current_costume - 1)
        elseif name == "random backdrop" then
            if count > 1 then
                local lower = 0
                local upper = count - 1
                local excluded = stage.current_costume
                local possible = upper - lower
                local selected = lower + LIB.floor(random_unit(runtime) * possible)
                if selected >= excluded then
                    selected = selected + 1
                end
                set_target_costume(stage, selected)
            end
        else
            local trimmed = trim(name)
            if trimmed ~= "" then
                local number = tonumber(trimmed)
                if number ~= nil and number == number then
                    set_target_costume(stage, number - 1)
                end
            end
        end
    end
    return costume_name(stage)
end

local function start_backdrop_hats(runtime, backdrop_name)
    local _, killed_current = start_hats(runtime, "backdrop_switches", {
        backdrop = backdrop_name:lower(),
        restart = true,
    })
    return killed_current
end

function S.switch_backdrop_to(backdrop)
    local _, target = require_current("switch_backdrop_to")
    local runtime = target.__runtime
    local name = set_backdrop(runtime, backdrop)
    if start_backdrop_hats(runtime, name) then
        error(SENTINEL.thread, 0)
    end
end

function S.switch_backdrop_to_and_wait(backdrop)
    local _, target = require_current("switch_backdrop_to_and_wait")
    local runtime = target.__runtime
    local name = set_backdrop(runtime, backdrop)
    local started, killed_current = start_hats(runtime, "backdrop_switches", {
        backdrop = name:lower(), restart = true,
    })
    if killed_current then
        error(SENTINEL.thread, 0)
    end
    wait_for_threads(started, "switch_backdrop_to_and_wait", true)
end

function S.next_backdrop()
    local _, target = require_current("next_backdrop")
    local runtime = target.__runtime
    local stage = runtime.stage
    set_target_costume(stage, stage.current_costume + 1)
    if start_backdrop_hats(runtime, costume_name(stage)) then
        error(SENTINEL.thread, 0)
    end
end

function S.change_size(change)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("change_size")
    end
    if type(change) == "number" then
        if change ~= change then change = 0 end
    else
        change = to_number(change)
    end
    set_target_size(target, target[13] + change)
end

function S.set_size(size)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("set_size")
    end
    set_target_size(target, size)
end

local function clamp_effect(effect, value)
    if effect == "ghost" then
        return clamp(value, 0, 100)
    elseif effect == "brightness" then
        return clamp(value, -100, 100)
    end
    return value
end

function S.change_effect(effect, change)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("change_effect")
    end
    if effect ~= "brightness" and effect ~= "ghost" then
        effect = to_string(effect):lower()
        if not CONST.EFFECT_NAMES[effect] then
            return
        end
    end
    local delta
    if type(change) == "number" then
        if change ~= change then change = 0 end
        delta = change
    else
        delta = to_number(change)
    end
    local value = target.effects[effect] + delta
    if effect == "ghost" then
        if value < 0 then value = 0 elseif value > 100 then value = 100 end
    elseif effect == "brightness" then
        if value < -100 then value = -100 elseif value > 100 then value = 100 end
    end
    target.effects[effect] = value
end

function S.set_effect(effect, value)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("set_effect")
    end
    if effect ~= "brightness" and effect ~= "ghost" then
        effect = to_string(effect):lower()
        if not CONST.EFFECT_NAMES[effect] then
            return
        end
    end
    local number
    if type(value) == "number" then
        if value ~= value then value = 0 end
        number = value
    else
        number = to_number(value)
    end
    if effect == "brightness" then
        if number < -100 then
            number = -100
        elseif number > 100 then
            number = 100
        end
    elseif effect == "ghost" then
        if number < 0 then
            number = 0
        elseif number > 100 then
            number = 100
        end
    end
    target.effects[effect] = number
end

function S.clear_graphic_effects()
    local _, target = require_current("clear_graphic_effects")
    clear_target_effects(target)
end

local function ordered_originals(runtime)
    if runtime.ordered_cache_version ~= runtime.targets_version then
        ordered_targets(runtime)
    end
    return runtime.ordered_originals_cache
end

function S.go_to_front_back(front_back)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("go_to_front_back")
    end
    if target.is_stage or target.is_clone then
        return
    end
    local runtime = target.__runtime
    local originals = runtime.originals
    local count = #originals
    if front_back == "front" then
        local highest = originals[1].layer_order
        for i = 2, count do
            local order = originals[i].layer_order
            if order > highest then
                highest = order
            end
        end
        target.layer_order = highest + 1
    else
        local lowest = originals[1].layer_order
        for i = 2, count do
            local order = originals[i].layer_order
            if order < lowest then
                lowest = order
            end
        end
        target.layer_order = lowest - 1
    end
    runtime.originals_sorted = nil
    runtime.targets_version = runtime.targets_version + 1
end

function S.go_forward_backward(direction, layers)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("go_forward_backward")
    end
    if target.is_stage or target.is_clone then
        return
    end
    local runtime = target.__runtime
    local ordered = ordered_originals(runtime)
    local originals = {}
    for i = 1, #ordered do
        originals[i] = ordered[i]
    end
    local index = nil
    for i = 1, #originals do
        if originals[i] == target then
            index = i
            break
        end
    end
    if index == nil then
        return
    end
    local delta
    if layers == nil then
        delta = LIB.floor(to_number(direction))
    else
        delta = LIB.floor(to_number(layers))
        if direction ~= "forward" then
            delta = -delta
        end
    end
    LIB.remove(originals, index)
    local new_index = index + delta
    if new_index < 1 then
        new_index = 1
    elseif new_index > #originals + 1 then
        new_index = #originals + 1
    end
    LIB.insert(originals, new_index, target)
    for i = 1, #originals do
        originals[i].layer_order = i
    end
    runtime.originals_sorted = nil
    runtime.targets_version = runtime.targets_version + 1
end

function S.costume_number()
    local _, target = require_current("costume_number")
    return target.current_costume + 1
end

function S.costume_name()
    local _, target = require_current("costume_name")
    return costume_name(target)
end

function S.backdrop_number()
    local _, target = require_current("backdrop_number")
    return target.__runtime.stage.current_costume + 1
end

function S.backdrop_name()
    local _, target = require_current("backdrop_name")
    return costume_name(target.__runtime.stage)
end

function S.size()
    local _, target = require_current("size")
    return round_half_up(target.size)
end

-- ---------------------------------------------------------------------------
-- Sound
-- ---------------------------------------------------------------------------

local function sound_index(target, requested)
    local count = #target.sounds
    if count == 0 then
        return nil
    end
    local name = to_string(requested)
    for i = 1, count do
        if target.sounds[i].name == name then
            return i
        end
    end
    local leading = name:match("^%s*([-+]?%d+)")
    if leading ~= nil then
        local number = tonumber(leading)
        if number ~= nil then
            return wrap_clamp(number - 1, 0, count - 1) + 1
        end
    end
    return nil
end

local function play_audio(target, index, loops)
    if index == nil then
        return
    end
    local sound = target.sounds[index]
    if sound == nil or sound.asset == nil or sound.asset == "" then
        return
    end
    if type(S.audio_backend) == "function" then
        S.audio_backend(sound.asset, loops)
    end
end

function S.play_sound(name)
    local _, target = require_current("play_sound")
    play_audio(target, sound_index(target, name), true)
end

function S.play_sound_until_done(name)
    local _, target = require_current("play_sound_until_done")
    local index = sound_index(target, name)
    if index == nil then
        return
    end
    local sound = target.sounds[index]
    local duration = 0
    if sound.samples ~= nil and sound.rate ~= nil and sound.rate > 0 then
        duration = sound.samples / sound.rate
    end
    play_audio(target, index, false)
    wait_seconds(duration, "play_sound_until_done")
end

function S.stop_all_sounds()
    require_current("stop_all_sounds")
end

function S.set_volume(volume)
    local _, target = require_current("set_volume")
    target.volume = clamp(to_number(volume), 0, 100)
end

function S.change_volume(change)
    local _, target = require_current("change_volume")
    target.volume = clamp(target.volume + to_number(change), 0, 100)
end

function S.volume()
    local _, target = require_current("volume")
    return target.volume
end

function S.set_sound_effect(effect, value)
    local _, target = require_current("set_sound_effect")
    effect = to_string(effect):lower()
    if not CONST.SOUND_EFFECT_NAMES[effect] then
        return
    end
    local limits = effect == "pitch" and { -360, 360 } or { -100, 100 }
    target.sound_effects[effect] = clamp(to_number(value), limits[1], limits[2])
end

function S.change_sound_effect(effect, value)
    local _, target = require_current("change_sound_effect")
    effect = to_string(effect):lower()
    if not CONST.SOUND_EFFECT_NAMES[effect] then
        return
    end
    local limits = effect == "pitch" and { -360, 360 } or { -100, 100 }
    target.sound_effects[effect] = clamp(target.sound_effects[effect] +
        to_number(value), limits[1], limits[2])
end

function S.clear_sound_effects()
    local _, target = require_current("clear_sound_effects")
    for name in pairs(target.sound_effects) do
        target.sound_effects[name] = 0
    end
end

-- ---------------------------------------------------------------------------
-- Pen
-- ---------------------------------------------------------------------------

local function require_sprite(name)
    local thread, target = require_current(name)
    if target.is_stage then
        return thread, nil
    end
    return thread, target
end

function S.pen_clear()
    local _, target = require_current("pen_clear")
    local runtime = target.__runtime
    if runtime[3] then
        runtime.pen_entries[#runtime.pen_entries + 1] = { op = "clear" }
    end
    runtime[1] = 0
    runtime[2] = 0
end

function S.stamp()
    local _, target = require_sprite("stamp")
    if target == nil then
        return
    end
    local runtime = target[2]
    trace_support.pen_add_count(runtime,
        LIB.floor(target[15] * 1000) + LIB.floor(target[16] * 1000) * 7 +
        LIB.floor(target.direction * 1000) * 13 +
        LIB.floor(target[13] * 1000) * 31 +
        (target[12] + 1) * 37 + 999999)
    if runtime[3] and #runtime.pen_entries < trace_support.PEN_SEGMENT_LIMIT then
        runtime.pen_entries[#runtime.pen_entries + 1] = {
            op = "stamp",
            x = target[15],
            y = target[16],
            direction = target.direction,
            size = target[13],
            costume = target[12] + 1,
            a = (100 - target[1][6]) / 100,
            target_ref = target,
        }
    end
end

function S.pen_down()
    local target = CURRENT_TARGET
    if target == nil then
        require_sprite("pen_down")
    end
    if target.is_stage then
        return
    end
    local pen = target[1]
    pen[1] = true
    pen[11] = target[15]
    pen[12] = target[16]
    target._pen_down = true
end

function S.pen_up()
    local target = CURRENT_TARGET
    if target == nil then
        require_sprite("pen_up")
    end
    if target.is_stage then
        return
    end
    local pen = target[1]
    if pen[1] then
        local runtime = target[2]
        -- pen_down -> pen_up without moving draws a dot (a zero-length
        -- line, what PenSkin.drawPoint becomes); record it here, since
        -- record_pen_move only sees actual moves.
        if runtime ~= nil and runtime[3] and
                target[15] == pen[11] and target[16] == pen[12] and
                #runtime.pen_entries < trace_support.PEN_SEGMENT_LIMIT then
            ensure_pen_rgb(pen)
            local color = pen[2] * 65536 + pen[3] * 256 + pen[4]
            trace_support.pen_add_count(runtime,
                LIB.floor(target[15] * 1000) + LIB.floor(target[16] * 1000) * 7 +
                color * 37 + pen[5] * 101 + 777777)
            runtime.pen_entries[#runtime.pen_entries + 1] = {
                op = "dot",
                x = target[15], y = target[16],
                color = color, size = pen[5],
                a = (100 - pen[6]) / 100,
            }
        end
    end
    pen[1] = false
    target._pen_down = false
end

function S.set_pen_color(color)
    local _, target = require_sprite("set_pen_color")
    if target == nil then
        return
    end
    apply_pen_color(target[1], color)
end

local function set_or_change_color_param(param, value, change)
    local _, target = require_sprite("set_pen_color_param")
    if target == nil then
        return
    end
    if param ~= "color" and param ~= "saturation" and
            param ~= "brightness" and param ~= "transparency" then
        param = to_string(param):lower()
    end
    local pen = target[1]
    if param == "color" then
        pen[7] = wrap_clamp(value + (change and pen[7] or 0), 0, 100)
        pen[13] = true
    elseif param == "saturation" then
        pen[8] = clamp(value + (change and pen[8] or 0), 0, 100)
        pen[13] = true
    elseif param == "brightness" then
        pen[9] = clamp(value + (change and pen[9] or 0), 0, 100)
        pen[13] = true
    elseif param == "transparency" then
        pen[6] = clamp(value + (change and pen[6] or 0), 0, 100)
    else
        return
    end
end

function S.change_pen_color_param(param, value)
    set_or_change_color_param(param, to_number(value), true)
end

function S.set_pen_color_param(param, value)
    set_or_change_color_param(param, to_number(value), false)
end

function S.change_pen_size(change)
    local _, target = require_sprite("change_pen_size")
    if target == nil then
        return
    end
    local pen = target[1]
    pen[5] = clamp(pen[5] + to_number(change), 1, 1200)
end

function S.set_pen_size(size)
    local _, target = require_sprite("set_pen_size")
    if target == nil then
        return
    end
    target[1][5] = clamp(to_number(size), 1, 1200)
end

local function legacy_update_pen_color(pen)
    local r, g, b = hsv_to_rgb(pen[7] * 360 / 100, 1, 1)
    local shade = pen[10]
    if shade > 100 then
        shade = 200 - shade
    end
    if shade < 50 then
        r, g, b = mix_rgb(0, 0, 0, r, g, b, (10 + shade) / 60)
    else
        r, g, b = mix_rgb(r, g, b, 255, 255, 255, (shade - 50) / 60)
    end
    local h, s, v = rgb_to_hsv(r, g, b)
    pen[7] = (h / 360) * 100
    pen[8] = s * 100
    pen[9] = v * 100
    update_pen_rgb(pen)
end

function S.set_pen_shade(shade)
    local _, target = require_sprite("set_pen_shade")
    if target == nil then
        return
    end
    local value = to_number(shade) % 200
    if value < 0 then
        value = value + 200
    end
    local pen = target[1]
    pen[10] = value
    legacy_update_pen_color(pen)
end

function S.change_pen_shade(change)
    local _, target = require_sprite("change_pen_shade")
    if target == nil then
        return
    end
    local pen = target[1]
    local value = (pen[10] + to_number(change)) % 200
    if value < 0 then
        value = value + 200
    end
    pen[10] = value
    legacy_update_pen_color(pen)
end

function S.set_pen_hue(hue)
    local _, target = require_sprite("set_pen_hue")
    if target == nil then
        return
    end
    local pen = target[1]
    pen[7] = wrap_clamp(to_number(hue) / 2, 0, 100)
    pen[6] = 0
    legacy_update_pen_color(pen)
end

function S.change_pen_hue(change)
    local _, target = require_sprite("change_pen_hue")
    if target == nil then
        return
    end
    local pen = target[1]
    pen[7] = wrap_clamp(pen[7] + to_number(change) / 2, 0, 100)
    legacy_update_pen_color(pen)
end

-- ---------------------------------------------------------------------------
-- Control
-- ---------------------------------------------------------------------------

function S.yield()
    local thread = CURRENT_THREAD
    if thread == nil then
        require_current("yield")
    end
    -- In warp ("run without screen refresh") scratch-vm's sequencer keeps
    -- stepping the thread: a yield only hands the frame back once the warp
    -- budget is spent. The decompiler injects this call into loop bodies, so
    -- letting every one of them break the frame made a warp loop advance a
    -- single iteration per frame - Mast 3D's OBJ parser ran at 0.04 lines a
    -- frame instead of TurboWarp's 19 and its scene never finished loading.
    if thread.warp_depth > 0 then
        -- Only a yield in the warp procedure's own body spends the warp
        -- budget. A non-warp procedure called from inside warp (Mast 3D's
        -- per-character OBJ splitter) yields once per character; charging
        -- those to the budget throttled the loader to a few hundred
        -- characters a frame and the scene never finished loading.
        if thread.warp_inner and warp_budget_spent(thread) then
            yield_frame("yield")
            return
        end
        if config.work_time > 0 then
            warp_work_yield(thread)
        end
        return
    end
    co_yield()
end

function S.wait(seconds)
    wait_seconds(seconds, "wait")
end

local function call_body(object, fn, ...)
    if type(fn) == "function" then
        return fn(object, ...)
    end
    rerror("block", "expected a callback function, got " .. type_name(fn))
end

function S.repeat_(times, callback)
    local _, target = require_current("repeat_")
    local count = round_half_up(to_number(times))
    local thread = CURRENT_THREAD
    local index = 0
    while index < count do
        index = index + 1
        call_body(make_target_object(target), callback)
        loop_yield(thread)
    end
end

function S.forever(callback)
    local _, target = require_current("forever")
    local thread = CURRENT_THREAD
    while true do
        call_body(make_target_object(target), callback)
        loop_yield(thread)
    end
end

local function condition_value(condition, object)
    if type(condition) == "function" then
        condition = condition(object)
    end
    return to_boolean(condition)
end

function S.repeat_until(condition, callback)
    local _, target = require_current("repeat_until")
    local thread = CURRENT_THREAD
    local object = make_target_object(target)
    while not condition_value(condition, object) do
        call_body(object, callback)
        loop_yield(thread)
    end
end

function S.wait_until(condition)
    local _, target = require_current("wait_until")
    local object = make_target_object(target)
    while not condition_value(condition, object) do
        yield_frame("wait_until")
    end
end

function S.while_(condition, callback)
    local _, target = require_current("while_")
    local thread = CURRENT_THREAD
    local object = make_target_object(target)
    while condition_value(condition, object) do
        call_body(object, callback)
        loop_yield(thread)
    end
end

function S.for_each(variable_name, list_name, callback)
    local _, target = require_current("for_each")
    local thread = CURRENT_THREAD
    local object = make_target_object(target)
    local list = lookup_list(target, list_name)
    local variable_map, variable_key, variable_owner = lookup_variable(target, variable_name)
    local index = 0
    while index < #list do
        index = index + 1
        variable_map[variable_key] = list[index]
        refresh_variable_shadows(variable_owner, variable_key)
        call_body(object, callback)
        loop_yield(thread)
    end
end

function S.if_(condition, callback)
    local _, target = require_current("if_")
    if condition_value(condition, make_target_object(target)) then
        call_body(make_target_object(target), callback)
    end
end

function S.if_else(condition, callback, alternate)
    local _, target = require_current("if_else")
    local object = make_target_object(target)
    if condition_value(condition, object) then
        call_body(object, callback)
    elseif alternate ~= nil then
        call_body(object, alternate)
    end
end

function S.stop_all()
    local _, target = require_current("stop_all")
    stop_all_runtime(target.__runtime)
    error(SENTINEL.all, 0)
end

function S.stop_this_script()
    require_current("stop_this_script")
    error(SENTINEL.this, 0)
end

function S.stop_other_scripts()
    local thread, target = require_current("stop_other_scripts")
    stop_other_runtime(target.__runtime, thread)
end

function S.create_clone_of(clone_option)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("create_clone_of")
    end
    local runtime = target.__runtime
    local source
    if clone_option == "_myself_" then
        source = target
    else
        source = get_sprite_target(runtime, clone_option)
    end
    if source == nil then
        return
    end
    make_clone(runtime, source)
end

function S.create_clone(clone_option)
    return S.create_clone_of(clone_option)
end

function S.delete_this_clone()
    local target = CURRENT_TARGET
    if target == nil then
        require_current("delete_this_clone")
    end
    if not target.is_clone then
        return
    end
    dispose_clone(target.__runtime, target)
    error(SENTINEL.thread, 0)
end

function S.delete_clone()
    return S.delete_this_clone()
end

-- ---------------------------------------------------------------------------
-- Events
-- ---------------------------------------------------------------------------

function S.broadcast(message)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("broadcast")
    end
    local runtime = target.__runtime
    local name = message
    if type(name) ~= "string" then
        name = to_string(name)
    end
    if runtime.broadcast_names[name] == nil then
        name = name:lower()
        if runtime.broadcast_names[name] == nil then
            return
        end
    end
    local _, killed_current = start_hats(runtime, "broadcast", {
        message = name,
        restart = true,
    })
    if killed_current then
        error(SENTINEL.thread, 0)
    end
end

function S.broadcast_and_wait(message)
    local _, target = require_current("broadcast_and_wait")
    local runtime = target.__runtime
    local name = to_string(message):lower()
    if runtime.broadcast_names[name] == nil then
        return
    end
    local started, killed_current = start_hats(runtime, "broadcast", {
        message = name,
        restart = true,
    })
    if killed_current then
        error(SENTINEL.thread, 0)
    end
    wait_for_threads(started, "broadcast_and_wait", true)
end

-- ---------------------------------------------------------------------------
-- Sensing
-- ---------------------------------------------------------------------------

function S.touching(requested)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("touching")
    end
    if target.is_stage or not target.visible then
        return false
    end
    local runtime = target.__runtime
    if requested == "_mouse_" then
        local left, right, top, bottom = target_bounds_edges(target)
        if left == nil then
            return false
        end
        local x, y = runtime.mouse_x, runtime.mouse_y
        return x >= left and x <= right and y >= bottom and y <= top
    elseif requested == "_edge_" then
        local bounds = target_bounds(target)
        if bounds == nil then
            return false
        end
        return bounds.left < -config.stage_width / 2 or
            bounds.right > config.stage_width / 2 or
            bounds.top > config.stage_height / 2 or
            bounds.bottom < -config.stage_height / 2
    end
    local name = to_string(requested)
    local bounds = target_bounds(target)
    if bounds == nil then
        return false
    end
    local candidates = ordered_targets(runtime)
    for i = 1, #candidates do
        local other = candidates[i]
        if other.name == name and other.visible then
            local other_bounds = target_bounds(other)
            if other_bounds ~= nil then
                if bounds_overlap(bounds, other_bounds) then
                    return true
                end
            end
        end
    end
    return false
end

function S.touching_color(color)
    require_current("touching_color")
    return false
end

function S.color_touching_color(color, other_color)
    require_current("color_touching_color")
    return false
end

function S.distance_to(requested)
    local _, target = require_current("distance_to")
    if target.is_stage then
        return 10000
    end
    local runtime = target.__runtime
    local target_x, target_y
    if requested == "_mouse_" then
        target_x, target_y = runtime.mouse_x, runtime.mouse_y
    else
        local other = get_sprite_target(runtime, requested)
        if other == nil then
            return 10000
        end
        target_x, target_y = other.x, other.y
    end
    local dx = target[15] - target_x
    local dy = target[16] - target_y
    return LIB.sqrt(dx * dx + dy * dy)
end

local function try_host_answer(runtime, question)
    if runtime.pending_answer ~= nil then
        local value = runtime.pending_answer
        runtime.pending_answer = nil
        return value
    end
    local options = runtime.options
    if type(options.answer) == "function" then
        local value = options.answer(question)
        if value ~= nil then
            return to_string(value)
        end
    end
    local source = runtime.inputs and runtime.inputs.answer
    if type(source) == "function" then
        local value = source(question)
        if value ~= nil then
            return to_string(value)
        end
    elseif type(source) == "table" then
        local value = source[runtime.answer_queue_index]
        if value ~= nil then
            runtime.answer_queue_index = runtime.answer_queue_index + 1
            return to_string(value)
        end
    elseif source ~= nil then
        return to_string(source)
    end
    return nil
end

function S.ask_and_wait(question)
    local _, target = require_current("ask_and_wait")
    local runtime = target.__runtime
    question = to_string(question)
    runtime.question = question
    local usage = nil
    if target.visible and not target.is_stage then
        usage = set_bubble(target, question, "say")
    end
    runtime.answer_ready = false
    runtime.ask_pending = true
    yield_frame("ask_and_wait")
    while not runtime.answer_ready do
        local value = try_host_answer(runtime, question)
        if value ~= nil then
            runtime.answer = value
            runtime.answer_ready = true
            runtime.ask_pending = false
        else
            runtime.ask_pending = true
            yield_frame("ask_and_wait")
        end
    end
    runtime.ask_pending = false
    runtime.answer_ready = false
    runtime.question = ""
    if usage ~= nil then
        clear_bubble_if_usage(target, usage)
    end
end

function S.answer()
    local _, target = require_current("answer")
    return target.__runtime.answer
end

function S.key_pressed(key)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("key_pressed")
    end
    local runtime = target.__runtime
    local name = normalize_key_name(key)
    if name == "any" then
        for _, down in pairs(runtime.keys_down) do
            if down then
                return true
            end
        end
        return false
    end
    return runtime.keys_down[name] == true
end

function S.mouse_down()
    local target = CURRENT_TARGET
    if target == nil then
        require_current("mouse_down")
    end
    return target.__runtime.mouse_down
end

function S.mouse_x()
    local _, target = require_current("mouse_x")
    return target.__runtime.mouse_x
end

function S.mouse_y()
    local _, target = require_current("mouse_y")
    return target.__runtime.mouse_y
end

function S.set_drag_mode(mode)
    local _, target = require_current("set_drag_mode")
    if target.is_stage then
        return
    end
    target.draggable = (mode == "draggable")
end

function S.loudness()
    local _, target = require_current("loudness")
    return target.__runtime.loudness
end

function S.timer()
    local target = CURRENT_TARGET
    if target == nil then
        require_current("timer")
    end
    local runtime = target.__runtime
    return (runtime.now - runtime.timer_base) / 1000
end

function S.reset_timer()
    local _, target = require_current("reset_timer")
    target.__runtime.timer_base = target.__runtime.now
end

function S.of(property, object)
    local _, target = require_current("of")
    local runtime = target.__runtime
    local attribute_target
    if object == "_stage_" then
        attribute_target = runtime.stage
    else
        attribute_target = get_sprite_target(runtime, object)
    end
    if attribute_target == nil then
        return 0
    end
    if attribute_target.is_stage then
        if property == "background #" or property == "backdrop #" then
            return attribute_target.current_costume + 1
        elseif property == "backdrop name" then
            return costume_name(attribute_target)
        elseif property == "volume" then
            return attribute_target.volume
        end
    else
        if property == "x position" then
            return attribute_target[15]
        elseif property == "y position" then
            return attribute_target[16]
        elseif property == "direction" then
            return attribute_target.direction
        elseif property == "costume #" then
            return attribute_target.current_costume + 1
        elseif property == "costume name" then
            return costume_name(attribute_target)
        elseif property == "size" then
            return attribute_target.size
        elseif property == "volume" then
            return attribute_target.volume
        end
    end
    local value = attribute_target.vars[property]
    if value ~= nil then
        return value
    end
    return 0
end

function S.current(unit)
    unit = to_string(unit):lower()
    local runtime = ACTIVE_RT
    local date
    if runtime ~= nil and runtime.clock_ms ~= nil then
        date = os.date("*t", LIB.floor((runtime.clock_ms + runtime.now) / 1000))
    else
        date = os.date("*t")
    end
    if unit == "year" then
        return date.year
    elseif unit == "month" then
        return date.month
    elseif unit == "date" then
        return date.day
    elseif unit == "dayofweek" or unit == "day" then
        return date.wday
    elseif unit == "hour" then
        return date.hour
    elseif unit == "minute" then
        return date.min
    elseif unit == "second" then
        return date.sec
    end
    return 0
end

-- scratch-vm reads Date.now(), so this clock has millisecond resolution;
-- os.time() only counts whole seconds. At 30 fps a whole-second clock gives
-- dt = 0 on 29 frames out of 30 and then a one-second jump, which stalls any
-- project that runs its simulation from dt (Mast 3D drives its camera from it
-- and divides 1/dt for its FPS readout). Advance the runtime's millisecond
-- clock instead, seeded once from the wall clock so the absolute date is
-- right; a run therefore gets a steady dt of one frame.
function S.days_since_2000()
    local runtime = ACTIVE_RT
    if runtime == nil then
        local clock_ms = parse_clock_local()
        if clock_ms ~= nil then
            return (clock_ms - 946684800000) / 86400000
        end
        return (os.time() - 946684800) / 86400
    end
    if runtime.clock_ms ~= nil then
        return (runtime.clock_ms + runtime.now - 946684800000) / 86400000
    end
    if runtime.clock_base_days == nil then
        runtime.clock_base_days = (os.time() - 946684800) / 86400
    end
    return runtime.clock_base_days + runtime.now / 86400000
end

function S.username()
    local target = CURRENT_TARGET
    if target == nil then
        require_current("username")
    end
    return target.__runtime.username
end

-- ---------------------------------------------------------------------------
-- Operators
-- ---------------------------------------------------------------------------

function S.add(a, b)
    return to_number(a) + to_number(b)
end

function S.sub(a, b)
    return to_number(a) - to_number(b)
end

function S.mul(a, b)
    return to_number(a) * to_number(b)
end

function S.div(a, b)
    return to_number(a) / to_number(b)
end

function S.random(a, b)
    local target = CURRENT_TARGET
    if target == nil then
        require_current("random")
    end
    local runtime = target.__runtime
    local from, to
    if type(a) == "number" then
        from = a
        if from ~= from then from = 0 end
    else
        from = to_number(a)
    end
    if type(b) == "number" then
        to = b
        if to ~= to then to = 0 end
    else
        to = to_number(b)
    end
    local low = LIB.min(from, to)
    local high = LIB.max(from, to)
    if low == high then
        return low
    end
    local int_args
    if type(a) == "number" and type(b) == "number" then
        local a_int = a ~= a or (a ~= huge and a ~= -huge and a == LIB.floor(a))
        local b_int = b ~= b or (b ~= huge and b ~= -huge and b == LIB.floor(b))
        int_args = a_int and b_int
    else
        int_args = is_int_value(a) and is_int_value(b)
    end
    if int_args then
        return low + LIB.floor(random_unit(runtime) * ((high + 1) - low))
    end
    return random_unit(runtime) * (high - low) + low
end

function S.eq(a, b)
    -- Identical values are equal without any coercion, and two finite numbers
    -- compare numerically. NaN keeps the coercion path: Scratch finds it equal
    -- to itself because both sides stringify to "NaN".
    if a == b then
        return true
    end
    local ta, tb = type(a), type(b)
    if ta == "number" then
        if a == a then
            if tb == "number" then
                return false
            elseif tb == "string" then
                if #b == 1 then
                    local bb = LIB.byte(b)
                    if bb >= 48 and bb <= 57 then
                        return a == bb - 48
                    end
                end
                local nb = tonumber(b)
                if nb ~= nil and nb == nb then
                    return a == nb
                end
            end
        end
    elseif ta == "string" then
        if tb == "number" then
            if b == b then
                if #a == 1 then
                    local ba = LIB.byte(a)
                    if ba >= 48 and ba <= 57 then
                        return ba - 48 == b
                    end
                end
                local na = tonumber(a)
                if na ~= nil and na == na then
                    return na == b
                end
            end
        elseif tb == "string" then
            -- Two single characters are never equal numerically unless they
            -- are the same character, so the comparison is just ASCII case
            -- folding. This is the character-by-character splitter's inner
            -- test.
            if #a == 1 and #b == 1 then
                local ba, bb = LIB.byte(a), LIB.byte(b)
                if ba == bb then
                    return true
                end
                if ba >= 65 and ba <= 90 then ba = ba + 32 end
                if bb >= 65 and bb <= 90 then bb = bb + 32 end
                return ba == bb
            end
            local na = tonumber(a)
            if na ~= nil and na == na then
                local nb = tonumber(b)
                if nb ~= nil and nb == nb then
                    return na == nb
                end
            end
        end
    end
    return compare_values(a, b) == 0
end

function S.lt(a, b)
    local na = tonumber(a)
    if na ~= nil and na == na then
        local nb = tonumber(b)
        if nb ~= nil and nb == nb then
            return na < nb
        end
    end
    return compare_values(a, b) < 0
end

function S.gt(a, b)
    local na = tonumber(a)
    if na ~= nil and na == na then
        local nb = tonumber(b)
        if nb ~= nil and nb == nb then
            return na > nb
        end
    end
    return compare_values(a, b) > 0
end

function S.le(a, b)
    local na = tonumber(a)
    if na ~= nil and na == na then
        local nb = tonumber(b)
        if nb ~= nil and nb == nb then
            return na <= nb
        end
    end
    return compare_values(a, b) <= 0
end

function S.ge(a, b)
    local na = tonumber(a)
    if na ~= nil and na == na then
        local nb = tonumber(b)
        if nb ~= nil and nb == nb then
            return na >= nb
        end
    end
    return compare_values(a, b) >= 0
end

function S.and_(a, b)
    return to_boolean(a) and to_boolean(b)
end

function S.or_(a, b)
    return to_boolean(a) or to_boolean(b)
end

function S.not_(a)
    return not to_boolean(a)
end

function S.bool(value)
    return to_boolean(value)
end

function S.join(a, b)
    local ta, tb = type(a), type(b)
    if ta == "string" then
        if tb == "string" then
            return a .. b
        elseif tb == "number" then
            return a .. js_number_string(b)
        end
    elseif ta == "number" then
        if tb == "string" then
            return js_number_string(a) .. b
        elseif tb == "number" then
            return js_number_string(a) .. js_number_string(b)
        end
    end
    return to_string(a) .. to_string(b)
end

function S.letter_of(index, text)
    local position
    if type(index) == "number" then
        if index ~= index then
            return ""
        end
        position = index - 1
    else
        position = S.num(index) - 1
    end
    if type(text) ~= "string" then
        text = to_string(text)
    end
    if position < 0 or position >= #text then
        return ""
    end
    position = math.floor(position)
    return LIB.sub(text, position + 1, position + 1)
end

function S.length(text)
    if type(text) == "string" then
        return #text
    end
    return #to_string(text)
end

function S.contains(text, needle)
    return LIB.find(LIB.lower(to_string(text)), LIB.lower(to_string(needle)), 1, true) ~= nil
end

function S.mod(a, b)
    local number = to_number(a)
    local modulus = to_number(b)
    if modulus == 0 then
        return 0 / 0
    end
    local result = LIB.fmod(number + 0.0, modulus + 0.0)
    if result / modulus < 0 then
        result = result + modulus
    end
    return result
end

function S.round(value)
    local number
    if type(value) == "number" then
        number = value
        if number ~= number then number = 0 end
    else
        number = tonumber(value)
        if number == nil then
            number = S.num(value)
        elseif number ~= number then
            number = 0
        end
    end
    if number == huge or number == -huge then
        return number
    end
    return math.floor(number + 0.5)
end

-- to_number's work inlined. Emitted code calls this several times per pen
-- segment, and each Lua call it would otherwise make costs more than the
-- conversion itself. tonumber already handles numbers and every string Lua
-- parses (including the digit-leading ones that are the common case here);
-- only Infinity spellings, booleans and non-numeric text need the long path.
function S.num(value)
    local number = tonumber(value)
    if number == nil then
        return num_slow(value)
    end
    if number ~= number then
        return 0
    end
    return number
end

-- Scratch rounds sin/cos/tan to 10 decimal places via toFixed(10) and Number().
-- For values well inside the range where the scaled integer is exact in a
-- double, the rounded decimal is the nearest double to rounded / 1e10, which
-- is what parsing the formatted string produces. Values near a rounding tie
-- (where the double product could round the wrong way) and large or
-- non-finite values fall back to the exact string path.
local function to_fixed_10(value)
    if value ~= value or value >= 100000 or value <= -100000 then
        return tonumber(LIB.format("%.10f", value))
    end
    local scaled = value * 1e10
    local frac = scaled - math.floor(scaled)
    if frac > 0.4999 and frac < 0.5001 then
        return tonumber(LIB.format("%.10f", value))
    end
    local rounded
    if scaled >= 0 then
        rounded = math.floor(scaled + 0.5)
    else
        rounded = -math.floor(-scaled + 0.5)
    end
    return rounded / 1e10
end

function S.mathop(operator, value)
    operator = to_string(operator):lower()
    local number = to_number(value)
    if operator == "abs" then
        return LIB.abs(number)
    elseif operator == "floor" then
        return LIB.floor(number)
    elseif operator == "ceiling" then
        return LIB.ceil(number)
    elseif operator == "sqrt" then
        return LIB.sqrt(number)
    elseif operator == "sin" then
        return to_fixed_10(LIB.sin((LIB.pi * number) / 180))
    elseif operator == "cos" then
        return to_fixed_10(LIB.cos((LIB.pi * number) / 180))
    elseif operator == "tan" then
        local angle = LIB.fmod(number, 360)
        if angle == 90 or angle == -270 then
            return huge
        elseif angle == -90 or angle == 270 then
            return -huge
        end
        return to_fixed_10(LIB.tan((LIB.pi * angle) / 180))
    elseif operator == "asin" then
        return LIB.asin(number) * 180 / LIB.pi
    elseif operator == "acos" then
        return LIB.acos(number) * 180 / LIB.pi
    elseif operator == "atan" then
        return LIB.atan(number) * 180 / LIB.pi
    elseif operator == "ln" then
        return LIB.log(number)
    elseif operator == "log" then
        return LIB.log(number) / LIB.log(10)
    elseif operator == "e ^" then
        return LIB.exp(number)
    elseif operator == "10 ^" then
        return 10 ^ number
    end
    return 0
end

function S.abs(value)
    return LIB.abs(to_number(value))
end

function S.floor(value)
    return LIB.floor(to_number(value))
end

function S.ceil(value)
    return LIB.ceil(to_number(value))
end

function S.sqrt(value)
    return LIB.sqrt(to_number(value))
end

function S.sin(value)
    local number
    if type(value) == "number" then
        number = value
        if number ~= number then number = 0 end
    else
        number = tonumber(value)
        if number == nil then
            number = to_number(value)
        elseif number ~= number then
            number = 0
        end
    end
    local result = LIB.sin((LIB.pi * number) / 180)
    if result ~= result or result == LIB.huge or result == -LIB.huge or
            result >= 100000 or result <= -100000 then
        return tonumber(LIB.format("%.10f", result))
    end
    local scaled = result * 1e10
    local frac = scaled - math.floor(scaled)
    if frac > 0.4999 and frac < 0.5001 then
        return tonumber(LIB.format("%.10f", result))
    end
    local rounded
    if scaled >= 0 then
        rounded = math.floor(scaled + 0.5)
    else
        rounded = -math.floor(-scaled + 0.5)
    end
    return rounded / 1e10
end

function S.cos(value)
    local number
    if type(value) == "number" then
        number = value
        if number ~= number then number = 0 end
    else
        number = tonumber(value)
        if number == nil then
            number = to_number(value)
        elseif number ~= number then
            number = 0
        end
    end
    return to_fixed_10(LIB.cos((LIB.pi * number) / 180))
end

function S.tan(value)
    local number
    if type(value) == "number" then
        number = value
        if number ~= number then number = 0 end
    else
        number = tonumber(value)
        if number == nil then
            number = to_number(value)
        elseif number ~= number then
            number = 0
        end
    end
    local angle = LIB.fmod(number, 360)
    if angle == 90 or angle == -270 then
        return huge
    elseif angle == -90 or angle == 270 then
        return -huge
    end
    return to_fixed_10(LIB.tan((LIB.pi * angle) / 180))
end

function S.asin(value)
    return LIB.asin(to_number(value)) * 180 / LIB.pi
end

function S.acos(value)
    return LIB.acos(to_number(value)) * 180 / LIB.pi
end

function S.atan(value)
    return LIB.atan(to_number(value)) * 180 / LIB.pi
end

function S.ln(value)
    return LIB.log(to_number(value))
end

function S.log(value)
    return LIB.log(to_number(value)) / LIB.log(10)
end

function S.exp(value)
    return LIB.exp(to_number(value))
end

function S.pow10(value)
    return 10 ^ to_number(value)
end

function S.sprite(name)
    return name
end

function S.debug(...)
    return nil
end

function S.noop(opcode, ...)
    return nil
end

function S.unsupported(opcode, ...)
    return nil
end

function S.unknown_procedure(proccode, ...)
    return 0
end

-- ---------------------------------------------------------------------------
-- Data
-- ---------------------------------------------------------------------------

CONST.LIST_INVALID = {}
CONST.LIST_ALL = {}

local function normalize_scope(scope, name)
    if scope == nil then
        return nil
    end
    if scope ~= "global" then
        rerror(name, "scope must be \"global\" or omitted")
    end
    return "global"
end

lookup_variable = function(target, name, scope)
    if type(name) ~= "string" then
        rerror("variable", "variable name must be a string, got " .. type_name(name))
    end
    if scope ~= nil and scope ~= "global" then
        normalize_scope(scope, "variable")
    end
    local runtime = target.__runtime
    if scope == "global" or target.is_stage then
        local value = runtime.stage.vars[name]
        if value ~= nil then
            return runtime.stage.vars, name, runtime.stage
        end
        runtime.stage.vars[name] = 0
        return runtime.stage.vars, name, runtime.stage
    end
    local value = target.vars[name]
    if value ~= nil then
        return target.vars, name, target
    end
    local global = runtime.stage.vars[name]
    if global ~= nil then
        return runtime.stage.vars, name, runtime.stage
    end
    target.vars[name] = 0
    return target.vars, name, target
end

lookup_list = function(target, name, scope)
    if type(name) ~= "string" then
        rerror("list", "list name must be a string, got " .. type_name(name))
    end
    if scope ~= nil and scope ~= "global" then
        normalize_scope(scope, "list")
    end
    local runtime = target.__runtime
    if scope == "global" or target.is_stage then
        local value = runtime.stage.lists[name]
        if value ~= nil then
            return value
        end
        runtime.stage.lists[name] = {}
        LIB.insert(runtime.stage.list_names, name)
        LIB.sort(runtime.stage.list_names)
        return runtime.stage.lists[name]
    end
    local value = target.lists[name]
    if value ~= nil then
        return value
    end
    local global = runtime.stage.lists[name]
    if global ~= nil then
        return global
    end
    target.lists[name] = {}
    LIB.insert(target.list_names, name)
    LIB.sort(target.list_names)
    return target.lists[name]
end

local function resolve_list_value(first, scope, block_name)
    if type(first) == "table" then
        return first
    end
    local _, target = require_current(block_name)
    return lookup_list(target, first, scope)
end

function S.get(name, scope)
    local _, target = require_current("get")
    local map, key = lookup_variable(target, name, scope)
    return map[key]
end

function S.set(name, value, scope)
    local _, target = require_current("set")
    local map, key, owner = lookup_variable(target, name, scope)
    map[key] = value == nil and "" or value
    refresh_variable_shadows(owner, key)
end

function S.change(name, value, scope)
    local _, target = require_current("change")
    local map, key, owner = lookup_variable(target, name, scope)
    map[key] = to_number(map[key]) + to_number(value)
    refresh_variable_shadows(owner, key)
end

function S.set_var(name, value, scope)
    -- Hot path: the receiver is already CURRENT_TARGET and an existing
    -- variable resolves to the receiver's own table (stage variables are the
    -- stage's own table), so both the helper call and the lookup are skipped.
    -- Anything else — a new name, a global — takes the general path, which
    -- raises the same errors at the same level.
    local target = CURRENT_TARGET
    if target == nil then
        require_current("set_var")
    end
    local store = value == nil and "" or value
    local vars = target[6]
    if scope == nil and vars[name] ~= nil then
        vars[name] = store
        local n = target[5]
        local nv = tonumber(store)
        if nv == nil then
            nv = to_number(store)
        elseif nv ~= nv then
            nv = 0
        end
        n[name] = nv
        return
    end
    local map, key, owner = lookup_variable(target, name, scope)
    map[key] = store
    local n = owner.n
    local nv = tonumber(store)
    if nv == nil then
        nv = to_number(store)
    elseif nv ~= nv then
        nv = 0
    end
    n[key] = nv
end

function S.get_var(name, scope)
    local _, target = require_current("get_var")
    local map, key = lookup_variable(target, name, scope)
    return map[key]
end

function S.show_variable(name, scope)
    local _, target = require_current("show_variable")
    lookup_variable(target, name, scope)
end

function S.hide_variable(name, scope)
    local _, target = require_current("hide_variable")
    lookup_variable(target, name, scope)
end

local function to_list_index(index, length, accept_all)
    if type(index) == "number" then
        if index ~= index then
            return CONST.LIST_INVALID
        end
        local position = LIB.floor(index)
        if position < 1 or position > length then
            return CONST.LIST_INVALID
        end
        return position
    end
    if index == "all" then
        if accept_all then
            return CONST.LIST_ALL
        end
        return CONST.LIST_INVALID
    elseif index == "last" then
        if length > 0 then
            return length
        end
        return CONST.LIST_INVALID
    elseif index == "random" or index == "any" then
        if length > 0 then
            local runtime = ACTIVE_RT
            return 1 + LIB.floor(random_unit(runtime) * length)
        end
        return CONST.LIST_INVALID
    end
    local number = tonumber(index)
    if number == nil then
        number = to_number(index)
    elseif number ~= number then
        number = 0
    end
    index = LIB.floor(number)
    if index < 1 or index > length then
        return CONST.LIST_INVALID
    end
    return index
end

function S.list_item(list, index, scope)
    if scope == nil and type(list) == "table" and type(index) == "number" then
        if index ~= index then
            return ""
        end
        local position = math.floor(index)
        if position >= 1 and position <= #list then
            return list[position]
        end
        return ""
    end
    list = resolve_list_value(list, scope, "list_item")
    local position = to_list_index(index, #list, false)
    if position == CONST.LIST_INVALID then
        return ""
    end
    return list[position]
end

function S.list_set(list, index, value, scope)
    if scope == nil and type(list) == "table" and type(index) == "number" then
        if index == index then
            local position = math.floor(index)
            if position >= 1 and position <= #list then
                list[position] = value
            end
        end
        return
    end
    list = resolve_list_value(list, scope, "list_set")
    local position = to_list_index(index, #list, false)
    if position == CONST.LIST_INVALID then
        return
    end
    list[position] = value
end

local function list_remove_index(list, index)
    local position = to_list_index(index, #list, true)
    if position == CONST.LIST_INVALID then
        return
    elseif position == CONST.LIST_ALL then
        for i = #list, 1, -1 do
            list[i] = nil
        end
        return
    end
    LIB.remove(list, position)
end

function S.list_add(list, item, scope)
    list = resolve_list_value(list, scope, "list_add")
    if #list < CONST.LIST_ITEM_LIMIT then
        list[#list + 1] = item
    end
end

function S.list_delete(list, index, scope)
    list = resolve_list_value(list, scope, "list_delete")
    list_remove_index(list, index)
end

function S.list_remove(list, index, scope)
    list = resolve_list_value(list, scope, "list_remove")
    list_remove_index(list, index)
end

function S.list_delete_all(list, scope)
    local kind = type(list)
    if kind == "table" then
        for i = #list, 1, -1 do
            list[i] = nil
        end
        return
    end
    list = resolve_list_value(list, scope, "list_delete_all")
    for i = #list, 1, -1 do
        list[i] = nil
    end
end

function S.list_insert(list, index, item, scope)
    list = resolve_list_value(list, scope, "list_insert")
    local position = to_list_index(index, #list + 1, false)
    if position == CONST.LIST_INVALID then
        return
    end
    if position > CONST.LIST_ITEM_LIMIT then
        return
    end
    LIB.insert(list, position, item)
    if #list > CONST.LIST_ITEM_LIMIT then
        list[#list] = nil
    end
end

function S.list_replace(list, index, item, scope)
    list = resolve_list_value(list, scope, "list_replace")
    local position = to_list_index(index, #list, false)
    if position == CONST.LIST_INVALID then
        return
    end
    list[position] = item
end

function S.list_index_of(list, item, scope)
    if type(list) ~= "table" then
        list = resolve_list_value(list, scope, "list_index_of")
    end
    local length = #list
    for i = 1, length do
        local value = list[i]
        if value == item or compare_values(value, item) == 0 then
            return i
        end
    end
    return 0
end

function S.list_length(list, scope)
    if type(list) ~= "table" then
        list = resolve_list_value(list, scope, "list_length")
    end
    return #list
end

function S.list_contains(list, item, scope)
    if type(list) ~= "table" then
        list = resolve_list_value(list, scope, "list_contains")
    end
    local length = #list
    for i = 1, length do
        if list[i] == item then
            return true
        end
    end
    for i = 1, length do
        if compare_values(list[i], item) == 0 then
            return true
        end
    end
    return false
end

function S.list_contents(list, scope)
    list = resolve_list_value(list, scope, "list_contents")
    local all_letters = true
    for i = 1, #list do
        local item = list[i]
        if type(item) ~= "string" or #item ~= 1 then
            all_letters = false
            break
        end
    end
    local separator = all_letters and "" or " "
    local parts = {}
    for i = 1, #list do
        parts[i] = to_string(list[i])
    end
    return LIB.concat(parts, separator)
end

-- ---------------------------------------------------------------------------
-- Custom procedure compatibility entry point
-- ---------------------------------------------------------------------------

function S.call(key, ...)
    local _, target = require_current("call")
    call_procedure(target.__runtime, target, to_string(key), ...)
end

function S.proc(key, ...)
    local _, target = require_current("proc")
    call_procedure(target.__runtime, target, to_string(key), ...)
end

function S.self()
    local _, target = require_current("self")
    return make_target_object(target)
end

-- ---------------------------------------------------------------------------
-- Target object model
-- ---------------------------------------------------------------------------

TARGET_PROPERTIES.x = function(target)
    return limit_precision(target[15])
end
TARGET_PROPERTIES.y = function(target)
    return limit_precision(target[16])
end
TARGET_PROPERTIES.direction = function(target)
    return target.direction
end
TARGET_PROPERTIES.size = function(target)
    return round_half_up(target.size)
end
TARGET_PROPERTIES.visible = function(target)
    return target.visible
end
TARGET_PROPERTIES.costume_number = function(target)
    return target.current_costume + 1
end
TARGET_PROPERTIES.costume_name = function(target)
    return costume_name(target)
end
TARGET_PROPERTIES.backdrop_number = function(target)
    return target.__runtime.stage.current_costume + 1
end
TARGET_PROPERTIES.backdrop_name = function(target)
    return costume_name(target.__runtime.stage)
end
TARGET_PROPERTIES.volume = function(target)
    return target.volume
end

TARGET_SETTERS.x = function(target, value)
    set_target_xy(target, value, target[16])
end
TARGET_SETTERS.y = function(target, value)
    set_target_xy(target, target[15], value)
end
TARGET_SETTERS.direction = function(target, value)
    set_target_direction(target, value)
end
TARGET_SETTERS.size = function(target, value)
    set_target_size(target, value)
end
TARGET_SETTERS.visible = function(target, value)
    if not target.is_stage then
        local visible
        if value == true then
            visible = true
        elseif value == false or value == nil then
            visible = false
        elseif type(value) == "number" then
            visible = value ~= 0 and value == value
        elseif type(value) == "string" then
            visible = #value > 0
        else
            visible = true
        end
        if target.visible ~= visible then
            target.visible = visible
        end
    end
end
TARGET_SETTERS.volume = function(target, value)
    target.volume = clamp(to_number(value), 0, 100)
end

-- Computed properties are the only keys that reach target_object_index on
-- every read (everything stable is cached as a raw field on the object), so
-- the hot ones are dispatched inline without a table lookup and closure call.
local function target_object_index(object, key)
    local state = object[1]
    if key == "x" then
        local value = state[15]
        local rounded = math.floor(value + 0.5)
        local diff = value - rounded
        if diff < 0 then diff = -diff end
        if diff < 1e-9 then
            return rounded
        end
        return value
    elseif key == "size" then
        local value = state[13]
        if value ~= value or value == huge or value == -huge then
            return value
        end
        return math.floor(value + 0.5)
    elseif key == "y" then
        local value = state[16]
        local rounded = math.floor(value + 0.5)
        local diff = value - rounded
        if diff < 0 then diff = -diff end
        if diff < 1e-9 then
            return rounded
        end
        return value
    elseif key == "visible" then
        return state.visible
    elseif key == "direction" then
        return state.direction
    elseif key == "volume" then
        return state.volume
    end
    local property = TARGET_PROPERTIES[key]
    if property ~= nil then
        return property(state)
    end
    local value
    if key == "vars" then
        value = state[4]
    elseif key == "lists" then
        value = state.lists
    elseif key == "n" then
        value = state[5]
    elseif key == "s" then
        value = state.s
    elseif key == "name" then
        value = state.name
    end
    if value == nil then
        if key == "proc" then
            value = function(object, procedure_key, ...)
                return call_procedure(state[2], state, to_string(procedure_key), ...)
            end
        else
            local procedure = state.procedures[key]
            if procedure ~= nil then
                local wrapper = CONST.PROCEDURE_WRAPPERS[key]
                if wrapper == nil then
                    wrapper = function(receiver, ...)
                        return call_procedure(receiver[6], receiver[1], key, ...)
                    end
                    CONST.PROCEDURE_WRAPPERS[key] = wrapper
                end
                value = wrapper
            else
                value = TARGET_METHODS[key]
            end
        end
    end
    if value ~= nil then
        rawset(object, key, value)
    end
    return value
end

local function target_object_newindex(object, key, value)
    local state = object[1]
    if key == "y" then
        set_target_xy(state, state[15], value)
        return
    elseif key == "size" then
        set_target_size(state, value)
        return
    elseif key == "visible" then
        if not object[5] then
            local visible
            if value == true then
                visible = true
            elseif value == false or value == nil then
                visible = false
            elseif type(value) == "number" then
                visible = value ~= 0 and value == value
            elseif type(value) == "string" then
                visible = #value > 0
            else
                visible = true
            end
            if state.visible ~= visible then
                state.visible = visible
            end
        end
        return
    elseif key == "x" then
        set_target_xy(state, value, state[16])
        return
    elseif key == "direction" then
        set_target_direction(state, value)
        return
    end
    local setter = TARGET_SETTERS[key]
    if setter ~= nil then
        setter(state, value)
        return
    end
    rawset(object, key, value)
end

TARGET_OBJECT_MT.__index = target_object_index
TARGET_OBJECT_MT.__newindex = target_object_newindex

CONST.TARGET_IMPLEMENTATION_NAMES = {
    "move", "turn_right", "turn_left", "goto_", "goto_xy", "glide_to",
    "glide_to_xy", "point_in_direction", "point_towards", "change_x",
    "set_x", "change_y", "set_y", "bounce_on_edge", "set_rotation_style",
    "say", "say_for", "think", "think_for", "show", "hide",
    "switch_costume_to", "next_costume", "switch_backdrop_to",
    "switch_backdrop_to_and_wait", "next_backdrop", "change_size", "set_size",
    "change_effect", "set_effect", "clear_graphic_effects",
    "go_to_front_back", "go_forward_backward", "costume_number",
    "costume_name", "backdrop_number", "backdrop_name", "size",
    "play_sound", "play_sound_until_done", "stop_all_sounds", "set_volume",
    "change_volume", "volume", "set_sound_effect", "change_sound_effect",
    "clear_sound_effects",
    "touching", "touching_color", "color_touching_color", "distance_to",
    "ask_and_wait", "set_drag_mode", "of", "create_clone_of",
    "create_clone", "delete_this_clone", "delete_clone", "pen_clear",
    "stamp", "pen_down", "pen_up", "set_pen_color",
    "change_pen_color_param", "set_pen_color_param", "change_pen_size",
    "set_pen_size", "set_pen_shade", "change_pen_shade", "set_pen_hue",
    "change_pen_hue", "set_var", "get_var", "proc",
}

CONST.IMPLEMENTATIONS = {}
for i = 1, #CONST.TARGET_IMPLEMENTATION_NAMES do
    local name = CONST.TARGET_IMPLEMENTATION_NAMES[i]
    CONST.IMPLEMENTATIONS[name] = S[name]
end

local function pack_values(...)
    return { n = select("#", ...), ... }
end

local function call_with_target(object, fn, ...)
    local state = target_state(object)
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if CURRENT_THREAD == nil then
        error("scratch: target methods require a running script", 3)
    end
    local previous = CURRENT_TARGET
    CURRENT_TARGET = state
    -- Target methods return at most four values (pen and colour queries), so
    -- fixed locals keep the per-call table off the hot path. The tiered return
    -- preserves the arity of everything except a method that returns nothing,
    -- which comes back as a single nil.
    local ok, a, b, c, d = pcall(fn, ...)
    CURRENT_TARGET = previous
    if not ok then
        error(a, 0)
    end
    if d ~= nil then
        return a, b, c, d
    end
    if c ~= nil then
        return a, b, c
    end
    if b ~= nil then
        return a, b
    end
    return a
end

-- Target methods run with CURRENT.target pointing at the receiver so the
-- `scratch.*` implementations can find it. The receiver's state is restored
-- after the call. No protected call: the thread's own resume turns an error
-- into thread death, and the pcall here only caught and re-raised it, which
-- cost ~7% of a method-heavy frame.
local function make_method(implementation)
    return function(object, ...)
        -- `object` is the receiver of a `self:method()` call, so it is a table;
        -- the type test target_state makes is not needed here. The numeric
        -- slot is a raw field on every target object, so the plain index is a
        -- raw read.
        local state = object[1]
        if state == nil then
            rerror("method", "first argument must be a target object")
        end
        if CURRENT_THREAD == nil then
            error("scratch: target methods require a running script", 2)
        end
        local previous = CURRENT_TARGET
        CURRENT_TARGET = state
        -- Target methods return at most four values (pen and colour queries), so
        -- fixed locals keep the per-call table off the hot path. The tiered
        -- return preserves the arity of everything except a method that returns
        -- nothing, which comes back as a single nil.
        local a, b, c, d = implementation(...)
        CURRENT_TARGET = previous
        if d ~= nil then
            return a, b, c, d
        end
        if c ~= nil then
            return a, b, c
        end
        if b ~= nil then
            return a, b
        end
        return a
    end
end

-- Methods that never return a value skip the tiered return checks above.
CONST.VOID_METHODS = {
    move = true, turn_right = true, turn_left = true,
    goto_ = true, goto_xy = true, glide_to = true, glide_to_xy = true,
    point_in_direction = true, change_x = true, set_x = true, change_y = true,
    set_y = true, bounce_on_edge = true, set_rotation_style = true,
    say = true, say_for = true, think = true, think_for = true,
    show = true, hide = true, switch_costume_to = true, next_costume = true,
    switch_backdrop_to = true, switch_backdrop_to_and_wait = true,
    next_backdrop = true, change_size = true, set_size = true,
    change_effect = true, set_effect = true, clear_graphic_effects = true,
    go_to_front_back = true, go_forward_backward = true,
    play_sound = true, play_sound_until_done = true, stop_all_sounds = true,
    set_volume = true, change_volume = true, set_sound_effect = true,
    change_sound_effect = true, clear_sound_effects = true,
    ask_and_wait = true, set_drag_mode = true, create_clone_of = true,
    create_clone = true, delete_this_clone = true, delete_clone = true,
    pen_clear = true, stamp = true, pen_down = true, pen_up = true,
    set_pen_color = true, change_pen_color_param = true,
    set_pen_color_param = true, change_pen_size = true, set_pen_size = true,
    set_pen_shade = true, change_pen_shade = true, set_pen_hue = true,
    change_pen_hue = true, set_var = true, proc = true,
}

local function make_void_method(implementation)
    return function(object, ...)
        local state = object.__state
        if state == nil then
            rerror("method", "first argument must be a target object")
        end
        if CURRENT_THREAD == nil then
            error("scratch: target methods require a running script", 2)
        end
        local previous = CURRENT_TARGET
        CURRENT_TARGET = state
        implementation(...)
        CURRENT_TARGET = previous
    end
end

CONST.TARGET_METHOD_ALIASES = {
    ["goto"] = "goto_",
    goto_ = "goto_",
    switch_costume = "switch_costume_to",
    switch_costume_to = "switch_costume_to",
    switch_backdrop = "switch_backdrop_to",
    switch_backdrop_and_wait = "switch_backdrop_to_and_wait",
    delete_clone = "delete_this_clone",
    set_x = "set_x",
    set_y = "set_y",
    set_size = "set_size",
    point_in_direction = "point_in_direction",
}

for method_name, implementation_name in pairs(CONST.TARGET_METHOD_ALIASES) do
    local impl = CONST.IMPLEMENTATIONS[implementation_name]
    TARGET_METHODS[method_name] = CONST.VOID_METHODS[implementation_name] and make_void_method(impl)
        or make_method(impl)
end

for i = 1, #CONST.TARGET_IMPLEMENTATION_NAMES do
    local name = CONST.TARGET_IMPLEMENTATION_NAMES[i]
    if TARGET_METHODS[name] == nil then
        local impl = CONST.IMPLEMENTATIONS[name]
        TARGET_METHODS[name] = CONST.VOID_METHODS[name] and make_void_method(impl) or make_method(impl)
    end
end

-- The hottest pen and motion methods skip the generic wrapper: the receiver's
-- state is already the target, so the implementation runs directly on it
-- instead of going through CURRENT.target and a second Lua call.
TARGET_METHODS.goto_xy = function(object, x, y)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if CURRENT_THREAD == nil then
        error("scratch: target methods require a running script", 2)
    end
    if object[5] then
        return
    end
    set_target_xy(state, x, y)
end

TARGET_METHODS.move = function(object, steps)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if CURRENT_THREAD == nil then
        error("scratch: target methods require a running script", 2)
    end
    if object[5] then
        return
    end
    if type(steps) == "number" then
        if steps ~= steps then steps = 0 end
    else
        steps = to_number(steps)
    end
    local direction = state.direction
    local cos_dir, sin_dir
    if state._move_dir == direction then
        cos_dir = state._move_cos
        sin_dir = state._move_sin
    else
        local radians = (90 - direction) * LIB.pi / 180
        cos_dir = LIB.cos(radians)
        sin_dir = LIB.sin(radians)
        state._move_dir = direction
        state._move_cos = cos_dir
        state._move_sin = sin_dir
    end
    set_target_xy(state, state[15] + steps * cos_dir, state[16] + steps * sin_dir)
end

TARGET_METHODS.change_x = function(object, dx)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if CURRENT_THREAD == nil then
        error("scratch: target methods require a running script", 2)
    end
    if object[5] then
        return
    end
    local step = dx
    if type(step) ~= "number" then
        step = tonumber(dx)
        if step == nil then
            step = to_number(dx)
        elseif step ~= step then
            step = 0
        end
    elseif step ~= step then
        step = 0
    end
    set_target_xy(state, state[15] + step, state[16])
end

TARGET_METHODS.change_y = function(object, dy)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if CURRENT_THREAD == nil then
        error("scratch: target methods require a running script", 2)
    end
    if object[5] then
        return
    end
    local step = dy
    if type(step) ~= "number" then
        step = tonumber(dy)
        if step == nil then
            step = to_number(dy)
        elseif step ~= step then
            step = 0
        end
    elseif step ~= step then
        step = 0
    end
    set_target_xy(state, state[15], state[16] + step)
end

TARGET_METHODS.pen_down = function(object)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if CURRENT_THREAD == nil then
        error("scratch: target methods require a running script", 2)
    end
    if object[5] then
        return
    end
    local pen = object[4]
    pen[1] = true
    pen[11] = state[15]
    pen[12] = state[16]
    state._pen_down = true
end

TARGET_METHODS.pen_up = function(object)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if CURRENT_THREAD == nil then
        error("scratch: target methods require a running script", 2)
    end
    if object[5] then
        return
    end
    local pen = object[4]
    if pen[1] then
        local runtime = object[6]
        if runtime ~= nil and runtime[3] and
                state[15] == pen[11] and state[16] == pen[12] and
                #runtime.pen_entries < trace_support.PEN_SEGMENT_LIMIT then
            ensure_pen_rgb(pen)
            local color = pen[2] * 65536 + pen[3] * 256 + pen[4]
            trace_support.pen_add_count(runtime,
                math.floor(state[15] * 1000) + math.floor(state[16] * 1000) * 7 +
                color * 37 + pen[5] * 101 + 777777)
            runtime.pen_entries[#runtime.pen_entries + 1] = {
                op = "dot",
                x = state[15], y = state[16],
                color = color, size = pen[5],
                a = (100 - pen[6]) / 100,
            }
        end
    end
    pen[1] = false
    state._pen_down = false
end

TARGET_METHODS.set_pen_color = function(object, color)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if CURRENT_THREAD == nil then
        error("scratch: target methods require a running script", 2)
    end
    if object[5] then
        return
    end
    apply_pen_color(object[4], color)
end

TARGET_METHODS.set_pen_size = function(object, size)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if CURRENT_THREAD == nil then
        error("scratch: target methods require a running script", 2)
    end
    if object[5] then
        return
    end
    local value = tonumber(size)
    if value == nil then
        value = to_number(size)
    elseif value ~= value then
        value = 0
    end
    if value < 1 then
        value = 1
    elseif value > 1200 then
        value = 1200
    end
    object[4][5] = value
end

TARGET_METHODS.switch_costume_to = function(object, costume)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if CURRENT_THREAD == nil then
        error("scratch: target methods require a running script", 2)
    end
    looks_set_costume(state, costume)
end

TARGET_METHODS.switch_costume = TARGET_METHODS.switch_costume_to

-- set_var is the hottest method on pen-heavy projects; inlining the wrapper
-- and the existing-variable fast path removes a Lua call and the tiered
-- return checks from every variable write.
TARGET_METHODS.set_var = function(object, name, value, scope)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if CURRENT_THREAD == nil then
        error("scratch: target methods require a running script", 2)
    end
    local store = value == nil and "" or value
    local vars = object[7]
    if scope == nil and vars[name] ~= nil then
        vars[name] = store
        local n = object[3]
        local nv
        if type(store) == "number" then
            nv = store
            if nv ~= nv then nv = 0 end
        else
            nv = tonumber(store)
            if nv ~= nil then
                if nv ~= nv then nv = 0 end
            else
                nv = to_number(store)
            end
        end
        n[name] = nv
        return
    end
    local previous = CURRENT_TARGET
    CURRENT_TARGET = state
    local map, key, owner = lookup_variable(state, name, scope)
    map[key] = store
    local n = owner.n
    if n ~= nil then
        local stored = map[key]
        local nv
        if type(stored) == "number" then
            nv = stored
            if nv ~= nv then nv = 0 end
        else
            nv = tonumber(stored)
            if nv ~= nil then
                if nv ~= nv then nv = 0 end
            else
                nv = to_number(stored)
            end
        end
        n[key] = nv
    end
    CURRENT_TARGET = previous
end

TARGET_METHODS.set_effect = function(object, effect, value)
    local state = object.__state
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if CURRENT_THREAD == nil then
        error("scratch: target methods require a running script", 2)
    end
    if effect ~= "brightness" and effect ~= "ghost" then
        effect = to_string(effect):lower()
        if not CONST.EFFECT_NAMES[effect] then
            return
        end
    end
    local number
    if type(value) == "number" then
        if value ~= value then value = 0 end
        number = value
    else
        number = to_number(value)
    end
    if effect == "brightness" then
        if number < -100 then
            number = -100
        elseif number > 100 then
            number = 100
        end
    elseif effect == "ghost" then
        if number < 0 then
            number = 0
        elseif number > 100 then
            number = 100
        end
    end
    state.effects[effect] = number
end

TARGET_METHODS.change_size = function(object, change)
    local state = object.__state
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if CURRENT_THREAD == nil then
        error("scratch: target methods require a running script", 2)
    end
    if state.is_stage then
        return
    end
    if type(change) == "number" then
        if change ~= change then change = 0 end
    else
        change = to_number(change)
    end
    set_target_size(state, state.size + change)
end

TARGET_METHODS.create_clone = function(object, clone_option)
    local state = object.__state
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if CURRENT_THREAD == nil then
        error("scratch: target methods require a running script", 2)
    end
    local source
    if clone_option == "_myself_" then
        source = state
    else
        source = get_sprite_target(state.__runtime, clone_option)
    end
    if source ~= nil then
        make_clone(state.__runtime, source)
    end
end
TARGET_METHODS.create_clone_of = TARGET_METHODS.create_clone

TARGET_METHODS.delete_this_clone = function(object)
    local state = object.__state
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if CURRENT_THREAD == nil then
        error("scratch: target methods require a running script", 2)
    end
    if not state.is_clone then
        return
    end
    dispose_clone(state.__runtime, state)
    error(SENTINEL.thread, 0)
end
TARGET_METHODS.delete_clone = TARGET_METHODS.delete_this_clone

for i = 1, #CONST.TARGET_IMPLEMENTATION_NAMES do
    local name = CONST.TARGET_IMPLEMENTATION_NAMES[i]
    local implementation = CONST.IMPLEMENTATIONS[name]
    S[name] = function(first, ...)
        if is_target_object(first) then
            return call_with_target(first, implementation, ...)
        end
        return implementation(first, ...)
    end
end

for method_name, implementation_name in pairs(CONST.TARGET_METHOD_ALIASES) do
    if S[method_name] == nil then
        local implementation = CONST.IMPLEMENTATIONS[implementation_name]
        S[method_name] = function(first, ...)
            if is_target_object(first) then
                return call_with_target(first, implementation, ...)
            end
            return implementation(first, ...)
        end
    end
end

-- ---------------------------------------------------------------------------
-- Object-oriented helper
-- ---------------------------------------------------------------------------

local function make_class(name, methods, base)
    local class = { __name = name, __base = base }
    if base ~= nil then
        setmetatable(class, { __index = base })
    end
    if methods ~= nil then
        for key, value in pairs(methods) do
            class[key] = value
        end
    end
    class.__index = class
    class.new = function(...)
        local object = setmetatable({ __class = class }, class)
        local init = object.init
        if init ~= nil then
            init(object, ...)
        end
        return object
    end
    class.extend = function(_, child_name, child_methods)
        return make_class(child_name, child_methods, class)
    end
    return class
end

S.oo = {}

function S.oo.class(name, methods)
    if type(name) ~= "string" then
        error("scratch.oo.class: class name must be a string", 2)
    end
    return make_class(name, methods, nil)
end

function S.oo.instanceof(object, class)
    if type(object) ~= "table" then
        return false
    end
    local current = rawget(object, "__class")
    while current ~= nil do
        if current == class then
            return true
        end
        current = rawget(current, "__base")
    end
    return false
end

-- ---------------------------------------------------------------------------
-- Vector / matrix helper
-- ---------------------------------------------------------------------------

local vec = {}

local Vec2, Vec3
Vec2 = make_class("Vec2", {
    init = function(self, x, y)
        self.x = x or 0
        self.y = y or 0
    end,
    add = function(self, other)
        return Vec2.new(self.x + other.x, self.y + other.y)
    end,
    sub = function(self, other)
        return Vec2.new(self.x - other.x, self.y - other.y)
    end,
    scale = function(self, factor)
        return Vec2.new(self.x * factor, self.y * factor)
    end,
    dot = function(self, other)
        return self.x * other.x + self.y * other.y
    end,
    length = function(self)
        return LIB.sqrt(self.x * self.x + self.y * self.y)
    end,
    normalize = function(self)
        local length = LIB.sqrt(self.x * self.x + self.y * self.y)
        if length == 0 then
            return Vec2.new(0, 0)
        end
        return Vec2.new(self.x / length, self.y / length)
    end,
    clone = function(self)
        return Vec2.new(self.x, self.y)
    end,
    __add = function(a, b)
        return Vec2.new(a.x + b.x, a.y + b.y)
    end,
    __sub = function(a, b)
        return Vec2.new(a.x - b.x, a.y - b.y)
    end,
    __mul = function(a, b)
        if type(b) == "number" then
            return Vec2.new(a.x * b, a.y * b)
        end
        return a.x * b.x + a.y * b.y
    end,
    __eq = function(a, b)
        return a.x == b.x and a.y == b.y
    end,
    __tostring = function(self)
        return "(" .. js_number_string(self.x) .. ", " .. js_number_string(self.y) .. ")"
    end,
})

Vec3 = make_class("Vec3", {
    init = function(self, x, y, z)
        self.x = x or 0
        self.y = y or 0
        self.z = z or 0
    end,
    add = function(self, other)
        return Vec3.new(self.x + other.x, self.y + other.y, self.z + other.z)
    end,
    sub = function(self, other)
        return Vec3.new(self.x - other.x, self.y - other.y, self.z - other.z)
    end,
    scale = function(self, factor)
        return Vec3.new(self.x * factor, self.y * factor, self.z * factor)
    end,
    dot = function(self, other)
        return self.x * other.x + self.y * other.y + self.z * other.z
    end,
    cross = function(self, other)
        return Vec3.new(
            self.y * other.z - self.z * other.y,
            self.z * other.x - self.x * other.z,
            self.x * other.y - self.y * other.x)
    end,
    length = function(self)
        return LIB.sqrt(self.x * self.x + self.y * self.y + self.z * self.z)
    end,
    normalize = function(self)
        local length = LIB.sqrt(self.x * self.x + self.y * self.y + self.z * self.z)
        if length == 0 then
            return Vec3.new(0, 0, 0)
        end
        return Vec3.new(self.x / length, self.y / length, self.z / length)
    end,
    clone = function(self)
        return Vec3.new(self.x, self.y, self.z)
    end,
    __add = function(a, b)
        return Vec3.new(a.x + b.x, a.y + b.y, a.z + b.z)
    end,
    __sub = function(a, b)
        return Vec3.new(a.x - b.x, a.y - b.y, a.z - b.z)
    end,
    __mul = function(a, b)
        if type(b) == "number" then
            return Vec3.new(a.x * b, a.y * b, a.z * b)
        end
        return a.x * b.x + a.y * b.y + a.z * b.z
    end,
    __eq = function(a, b)
        return a.x == b.x and a.y == b.y and a.z == b.z
    end,
    __tostring = function(self)
        return "(" .. js_number_string(self.x) .. ", " ..
            js_number_string(self.y) .. ", " .. js_number_string(self.z) .. ")"
    end,
})

local Mat4 = {}
Mat4.__index = Mat4

local function mat4_from(values)
    local matrix = setmetatable({}, Mat4)
    matrix.m = {}
    for i = 1, 16 do
        matrix.m[i] = values[i] or 0
    end
    return matrix
end

function Mat4.identity()
    return mat4_from({ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 })
end

function Mat4.new(a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p)
    if type(a) == "table" then
        return mat4_from(a)
    end
    return mat4_from({ a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p })
end

function Mat4.multiply(a, b)
    local result = {}
    for row = 0, 3 do
        for column = 0, 3 do
            local sum = 0
            for index = 0, 3 do
                sum = sum + a.m[row * 4 + index + 1] * b.m[index * 4 + column + 1]
            end
            result[row * 4 + column + 1] = sum
        end
    end
    return mat4_from(result)
end

function Mat4.transform_point(matrix, point)
    local x = point.x or point[1] or 0
    local y = point.y or point[2] or 0
    local z = point.z or point[3] or 0
    local values = matrix.m
    local w = values[4] * x + values[8] * y + values[12] * z + values[16]
    if w == 0 then w = 1 end
    return Vec3.new(
        (values[1] * x + values[5] * y + values[9] * z + values[13]) / w,
        (values[2] * x + values[6] * y + values[10] * z + values[14]) / w,
        (values[3] * x + values[7] * y + values[11] * z + values[15]) / w)
end

function Mat4.translate(x, y, z)
    return mat4_from({ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0,
        x or 0, y or 0, z or 0, 1 })
end

function Mat4.scale(x, y, z)
    return mat4_from({ x or 1, 0, 0, 0, 0, y or x or 1, 0, 0,
        0, 0, z or x or 1, 0, 0, 0, 0, 1 })
end

vec.Vec2 = Vec2
vec.Vec3 = Vec3
vec.Mat4 = Mat4
vec.vec2 = function(x, y) return Vec2.new(x, y) end
vec.vec3 = function(x, y, z) return Vec3.new(x, y, z) end
vec.mat4 = function(...) return Mat4.new(...) end
S.vec = vec

-- ---------------------------------------------------------------------------
-- Pen drawing helpers
-- ---------------------------------------------------------------------------

local pen_helpers = {}

local function drawing_target(name, first)
    if is_target_object(first) then
        local state = target_state(first)
        local next_index = 2
        return state, next_index
    end
    local _, target = require_current(name)
    return target, 1
end

local function append_drawn_segment(target, x1, y1, x2, y2)
    local runtime = target[2]
    local pen = target[1]
    ensure_pen_rgb(pen)
    local color = pen[2] * 65536 + pen[3] * 256 + pen[4]
    trace_support.pen_add_count(runtime,
        LIB.floor(x1 * 1000) + LIB.floor(y1 * 1000) * 7 +
        LIB.floor(x2 * 1000) * 13 + LIB.floor(y2 * 1000) * 31 +
        color * 37 + pen[5] * 101)
    if runtime[3] and #runtime.pen_entries < trace_support.PEN_SEGMENT_LIMIT then
        runtime.pen_entries[#runtime.pen_entries + 1] = {
            op = "line",
            x1 = x1, y1 = y1, x2 = x2, y2 = y2,
            color = color, size = pen[5],
            a = (100 - pen[6]) / 100,
        }
    end
end

function pen_helpers.line(...)
    local arguments = pack_values(...)
    local target, first = drawing_target("pen.line", arguments[1])
    local x1 = to_number(arguments[first])
    local y1 = to_number(arguments[first + 1])
    local x2 = to_number(arguments[first + 2])
    local y2 = to_number(arguments[first + 3])
    append_drawn_segment(target, x1, y1, x2, y2)
end

function pen_helpers.triangle(...)
    local arguments = pack_values(...)
    local target, first = drawing_target("pen.triangle", arguments[1])
    local x1, y1 = to_number(arguments[first]), to_number(arguments[first + 1])
    local x2, y2 = to_number(arguments[first + 2]), to_number(arguments[first + 3])
    local x3, y3 = to_number(arguments[first + 4]), to_number(arguments[first + 5])
    append_drawn_segment(target, x1, y1, x2, y2)
    append_drawn_segment(target, x2, y2, x3, y3)
    append_drawn_segment(target, x3, y3, x1, y1)
end

local function pen_circle_points(cx, cy, radius, segments)
    local points = {}
    segments = LIB.max(3, LIB.floor(segments or 24))
    for i = 0, segments do
        local angle = (i / segments) * LIB.pi * 2
        points[#points + 1] = cx + LIB.cos(angle) * radius
        points[#points + 1] = cy + LIB.sin(angle) * radius
    end
    return points, segments
end

function pen_helpers.circle(...)
    local arguments = pack_values(...)
    local target, first = drawing_target("pen.circle", arguments[1])
    local cx = to_number(arguments[first])
    local cy = to_number(arguments[first + 1])
    local radius = to_number(arguments[first + 2])
    local segments = arguments[first + 3]
    local points, count = pen_circle_points(cx, cy, radius, segments)
    for i = 0, count - 1 do
        append_drawn_segment(target, points[i * 2 + 1], points[i * 2 + 2],
            points[i * 2 + 3], points[i * 2 + 4])
    end
end

function pen_helpers.polygon(...)
    local arguments = pack_values(...)
    local target, first = drawing_target("pen.polygon", arguments[1])
    local cx = to_number(arguments[first])
    local cy = to_number(arguments[first + 1])
    local radius = to_number(arguments[first + 2])
    local sides = LIB.max(3, LIB.floor(to_number(arguments[first + 3] or 3)))
    local rotation = to_number(arguments[first + 4] or -90) * LIB.pi / 180
    local points = {}
    for i = 0, sides do
        local angle = rotation + (i / sides) * LIB.pi * 2
        points[#points + 1] = cx + LIB.cos(angle) * radius
        points[#points + 1] = cy + LIB.sin(angle) * radius
    end
    for i = 0, sides - 1 do
        append_drawn_segment(target, points[i * 2 + 1], points[i * 2 + 2],
            points[i * 2 + 3], points[i * 2 + 4])
    end
end

function pen_helpers.text(...)
    local arguments = pack_values(...)
    local target, first = drawing_target("pen.text", arguments[1])
    local text = to_string(arguments[first])
    local x = arguments[first + 1]
    local y = arguments[first + 2]
    local size = arguments[first + 3]
    local runtime = target[2]
    local text_x = x ~= nil and to_number(x) or target[15]
    local text_y = y ~= nil and to_number(y) or target[16]
    local text_size = size ~= nil and to_number(size) or target[13]
    trace_support.pen_add_count(runtime,
        LIB.floor(text_x * 1000) + LIB.floor(text_y * 1000) * 7 +
        LIB.floor(text_size * 1000) * 13 + #text * 17 + 888888)
    if runtime[3] and #runtime.pen_entries < trace_support.PEN_SEGMENT_LIMIT then
        runtime.pen_entries[#runtime.pen_entries + 1] = {
            op = "text",
            text = text,
            x = text_x,
            y = text_y,
            size = text_size,
            a = (100 - target[1][6]) / 100,
        }
    end
end

S.pen = pen_helpers

-- ---------------------------------------------------------------------------
-- Asset probing
-- ---------------------------------------------------------------------------

local assets = {}
local bin = {}

function bin.read(path)
    local file = io.open(path, "rb")
    if file == nil then
        return nil
    end
    local contents = file:read("*a")
    file:close()
    return contents
end

function assets.exists(path)
    local file = io.open(path, "rb")
    if file == nil then
        return false
    end
    file:close()
    return true
end

function assets.read(path)
    return bin.read(path)
end

function bin.u16le(data, position)
    local a, b = data:byte(position, position + 1)
    if a == nil or b == nil then return nil end
    return a + b * 256
end

function bin.u32le(data, position)
    local a, b, c, d = data:byte(position, position + 3)
    if a == nil then return nil end
    return a + b * 256 + c * 65536 + d * 16777216
end

function bin.u32be(data, position)
    local a, b, c, d = data:byte(position, position + 3)
    if a == nil then return nil end
    return a * 16777216 + b * 65536 + c * 256 + d
end

function assets.png_size(path)
    local data = bin.read(path)
    if data == nil or #data < 24 then
        return nil
    end
    if data:sub(1, 8) ~= "\137PNG\r\n\26\n" then
        return nil
    end
    return bin.u32be(data, 17), bin.u32be(data, 21)
end

function assets.svg_size(path)
    local data = bin.read(path)
    if data == nil then
        return nil
    end
    local width = data:match('width%s*=%s*"([%d%.]+)')
    local height = data:match('height%s*=%s*"([%d%.]+)')
    if width ~= nil and height ~= nil then
        return tonumber(width), tonumber(height)
    end
    local view_box = data:match('viewBox%s*=%s*"([^"]+)"')
    if view_box ~= nil then
        local _, _, w, h = view_box:match("([%-%d%.]+)%s+([%-%d%.]+)%s+([%-%d%.]+)%s+([%-%d%.]+)")
        return tonumber(w), tonumber(h)
    end
    return nil
end

function assets.wav_info(path)
    local data = bin.read(path)
    if data == nil or #data < 12 then
        return nil
    end
    if data:sub(1, 4) ~= "RIFF" or data:sub(9, 12) ~= "WAVE" then
        return nil
    end
    local position = 13
    local channels, rate, bits, sample_count = 1, 44100, 16, 0
    while position + 7 <= #data do
        local chunk = data:sub(position, position + 3)
        local size = bin.u32le(data, position + 4)
        if chunk == "fmt " then
            channels = bin.u16le(data, position + 10) or channels
            rate = bin.u32le(data, position + 12) or rate
            bits = bin.u16le(data, position + 22) or bits
        elseif chunk == "data" then
            if channels * bits > 0 then
                sample_count = size / (channels * bits / 8)
            end
        end
        position = position + 8 + size + (size % 2)
    end
    return {
        channels = channels,
        rate = rate,
        bits = bits,
        samples = sample_count,
        duration = rate > 0 and sample_count / rate or 0,
    }
end

function assets.probe(path)
    local lowered = to_string(path):lower()
    if lowered:sub(-4) == ".png" then
        local width, height = assets.png_size(path)
        if width == nil then return nil end
        return { kind = "png", width = width, height = height }
    elseif lowered:sub(-4) == ".svg" then
        local width, height = assets.svg_size(path)
        if width == nil then return nil end
        return { kind = "svg", width = width, height = height }
    elseif lowered:sub(-4) == ".wav" then
        local info = assets.wav_info(path)
        if info == nil then return nil end
        info.kind = "wav"
        return info
    end
    return nil
end

function assets.sample(path, x, y)
    return nil, "unsupported"
end

S.assets = assets

-- ---------------------------------------------------------------------------
-- Module table
-- ---------------------------------------------------------------------------

S.STAGE_WIDTH = CONST.STAGE_WIDTH
S.STAGE_HEIGHT = CONST.STAGE_HEIGHT
S.MAX_CLONES = CONST.MAX_CLONES

setmetatable(S, {
    __index = function(_, key)
        if key == "stage" or key == "audio_backend" then
            return nil
        end
        error("scratch: unknown function or field '" .. tostring(key) .. "'", 2)
    end,
})

return S




