-- operators -- Operators and math blocks.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local LIB = state.LIB

local values = require("scratch.runtime.values")
local compare_values = values.compare_values
local fast_number = values.fast_number
local is_int_value = values.is_int_value
local parse_radix = values.parse_radix
local radix_prefix = values.radix_prefix
local to_boolean = values.to_boolean
local to_number = values.to_number
local to_string = values.to_string
local trim_from = values.trim_from

local runtime_mod = require("scratch.runtime.runtime")
local random_unit = runtime_mod.random_unit

local threads = require("scratch.runtime.threads")
local require_current = threads.require_current

local type = type
local tonumber = tonumber
local floor = LIB.floor
local ceil = LIB.ceil
local abs = LIB.abs
local sqrt = LIB.sqrt
local sin = LIB.sin
local cos = LIB.cos
local tan = LIB.tan
local byte = LIB.byte
local lower = LIB.lower
local format = LIB.format
local pi = LIB.pi
local huge = LIB.huge
local fmod = math.fmod

local sin_key1, sin_val1, sin_key2, sin_val2
local cos_key1, cos_val1, cos_key2, cos_val2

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
    local _, target = require_current("random")
    local runtime = target.__runtime
    local from = to_number(a)
    local to = to_number(b)
    local low = math.min(from, to)
    local high = math.max(from, to)
    if low == high then
        return low
    end
    if is_int_value(a) and is_int_value(b) then
        return low + floor(random_unit(runtime) * ((high + 1) - low))
    end
    return random_unit(runtime) * (high - low) + low
end

function S.eq(a, b)
    if a == b then
        return true
    end
    if type(a) == "number" and type(b) == "number" then
        -- compare_values compares two NaNs as the equal text "NaN".
        return a ~= a and b ~= b
    end
    local na = fast_number(a)
    if na ~= nil then
        local nb = fast_number(b)
        if nb ~= nil then
            return na == nb
        end
    end
    return compare_values(a, b) == 0
end

function S.not_eq(a, b)
    return not S.eq(a, b)
end

function S.lt(a, b)
    if a == b then
        return false
    end
    if type(a) == "number" and type(b) == "number" then
        -- compare_values sorts NaN after every number string ("nan" > "infinity").
        return a < b or (b ~= b and a == a)
    end
    local na = fast_number(a)
    if na ~= nil then
        local nb = fast_number(b)
        if nb ~= nil then
            return na < nb
        end
    end
    return compare_values(a, b) < 0
end

function S.gt(a, b)
    if a == b then
        return false
    end
    if type(a) == "number" and type(b) == "number" then
        return a > b or (a ~= a and b == b)
    end
    local na = fast_number(a)
    if na ~= nil then
        local nb = fast_number(b)
        if nb ~= nil then
            return na > nb
        end
    end
    return compare_values(a, b) > 0
end

function S.le(a, b)
    if a == b then
        return true
    end
    if type(a) == "number" and type(b) == "number" then
        return a <= b or b ~= b
    end
    local na = fast_number(a)
    if na ~= nil then
        local nb = fast_number(b)
        if nb ~= nil then
            return na <= nb
        end
    end
    return compare_values(a, b) <= 0
end

function S.ge(a, b)
    if a == b then
        return true
    end
    if type(a) == "number" and type(b) == "number" then
        return a >= b or a ~= a
    end
    local na = fast_number(a)
    if na ~= nil then
        local nb = fast_number(b)
        if nb ~= nil then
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
    local t = type(value)
    if t == "boolean" then
        return value
    elseif t == "number" then
        return value ~= 0 and value == value
    elseif t == "string" then
        return not (value == "" or value == "0" or lower(value) == "false")
    end
    return value ~= nil
end

function S.join(a, b)
    return to_string(a) .. to_string(b)
end

function S.letter_of(index, text)
    local number
    if type(index) == "number" then
        number = index
    else
        number = S.num(index)
    end
    if type(text) ~= "string" then
        text = to_string(text)
    end
    -- For a number at least 1, floor(index) is the 1-based position Scratch
    -- reads, and string.sub already returns "" past the end; below 1 (and for
    -- NaN or huge values) Scratch returns "".
    if number >= 1 and number < 9007199254740992 then
        local position = floor(number)
        return LIB.sub(text, position, position)
    end
    return ""
end

function S.length(text)
    if type(text) == "string" then
        return #text
    end
    return #to_string(text)
end

function S.contains(text, needle)
    if type(text) ~= "string" then
        text = to_string(text)
    end
    if type(needle) ~= "string" then
        needle = to_string(needle)
    end
    return LIB.find(LIB.lower(text), LIB.lower(needle), 1, true) ~= nil
end

function S.mod(a, b)
    local number = to_number(a)
    local modulus = to_number(b)
    if modulus == 0 then
        return 0 / 0
    end
    local result = math.fmod(number + 0.0, modulus + 0.0)
    if result / modulus < 0 then
        result = result + modulus
    end
    return result
end

function S.round(value)
    local number
    if type(value) == "number" then
        number = value
    else
        number = fast_number(value)
        if number == nil then
            number = S.num(value)
        end
    end
    if number ~= number then
        number = 0
    elseif number == huge or number == -huge then
        return number
    end
    return floor(number + 0.5)
end

-- to_number's work inlined. Emitted code calls this several times per pen
-- segment, and each Lua call it would otherwise make costs more than the
-- conversion itself. fast_number handles numbers and every string Lua parses
-- the same way as JavaScript (including the digit-leading ones that are the
-- common case here); only Infinity spellings, booleans and non-numeric text
-- need the long path.
function S.num(value)
    local t = type(value)
    if t == "number" then
        return value == value and value or 0
    elseif t == "string" then
        local number = fast_number(value)
        if number ~= nil then
            return number
        end
        local first = byte(value, 1)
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
        if radix_prefix(text) then
            local parsed = parse_radix(text)
            return parsed ~= nil and parsed or 0
        end
        local sign = byte(text, 1)
        if sign == 43 or sign == 45 then
            if byte(text, 2) == 48 then
                local third = byte(text, 3)
                if third == 98 or third == 66 or third == 111 or third == 79 or
                        third == 120 or third == 88 then
                    return 0
                end
            end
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

-- Scratch rounds sin/cos/tan to 10 decimal places via toFixed(10) and Number().
-- For values well inside the range where the scaled integer is exact in a
-- double, the rounded decimal is the nearest double to rounded / 1e10, which
-- is what parsing the formatted string produces. Values near a rounding tie
-- (where the double product could round the wrong way) and large or
-- non-finite values fall back to the exact string path.
local function to_fixed_10(value)
    if value ~= value then
        return 0 / 0
    end
    if value == huge or value == -huge then
        return value
    end
    if value >= 100000 or value <= -100000 then
        return tonumber(format("%.10f", value))
    end
    local scaled = value * 1e10
    local frac = scaled - floor(scaled)
    if frac > 0.4999 and frac < 0.5001 then
        return tonumber(format("%.10f", value))
    end
    local rounded
    if scaled >= 0 then
        rounded = floor(scaled + 0.5)
    else
        rounded = -floor(-scaled + 0.5)
    end
    return rounded / 1e10
end

function S.mathop(operator, value)
    operator = to_string(operator):lower()
    local number = to_number(value)
    if operator == "abs" then
        return abs(number)
    elseif operator == "floor" then
        return floor(number)
    elseif operator == "ceiling" then
        return ceil(number)
    elseif operator == "sqrt" then
        return sqrt(number)
    elseif operator == "sin" then
        return to_fixed_10(sin((pi * number) / 180))
    elseif operator == "cos" then
        return to_fixed_10(cos((pi * number) / 180))
    elseif operator == "tan" then
        local angle = fmod(number, 360)
        if angle == 90 or angle == -270 then
            return huge
        elseif angle == -90 or angle == 270 then
            return -huge
        end
        return to_fixed_10(tan((pi * angle) / 180))
    elseif operator == "asin" then
        return math.asin(number) * 180 / math.pi
    elseif operator == "acos" then
        return math.acos(number) * 180 / math.pi
    elseif operator == "atan" then
        return math.atan(number) * 180 / math.pi
    elseif operator == "ln" then
        return math.log(number)
    elseif operator == "log" then
        return math.log(number) / math.log(10)
    elseif operator == "e ^" then
        return math.exp(number)
    elseif operator == "10 ^" then
        return 10 ^ number
    end
    return 0
end

function S.abs(value)
    if type(value) == "number" then
        if value ~= value then
            return 0
        end
        return abs(value)
    end
    return abs(to_number(value))
end

function S.floor(value)
    if type(value) == "number" then
        if value ~= value then
            return 0
        end
        return floor(value)
    end
    return floor(to_number(value))
end

function S.ceil(value)
    if type(value) == "number" then
        if value ~= value then
            return 0
        end
        return ceil(value)
    end
    return ceil(to_number(value))
end

function S.sqrt(value)
    if type(value) == "number" then
        if value ~= value then
            return 0
        end
        return sqrt(value)
    end
    return sqrt(to_number(value))
end

function S.sin(value)
    local number
    if type(value) == "number" then
        number = value
    else
        number = fast_number(value)
        if number == nil then
            number = to_number(value)
        end
    end
    if number ~= number then
        number = 0
    end
    if number == sin_key1 then
        return sin_val1
    elseif number == sin_key2 then
        return sin_val2
    end
    local result = sin((pi * number) / 180)
    if result ~= result then
        result = 0 / 0
    elseif result == huge or result == -huge or
            result >= 100000 or result <= -100000 then
        result = tonumber(format("%.10f", result))
    else
        local scaled = result * 1e10
        local frac = scaled - floor(scaled)
        if frac > 0.4999 and frac < 0.5001 then
            result = tonumber(format("%.10f", result))
        else
            local rounded
            if scaled >= 0 then
                rounded = floor(scaled + 0.5)
            else
                rounded = -floor(-scaled + 0.5)
            end
            result = rounded / 1e10
        end
    end
    if result ~= nil then
        sin_key2, sin_val2 = sin_key1, sin_val1
        sin_key1, sin_val1 = number, result
    end
    return result
end

function S.cos(value)
    local number
    if type(value) == "number" then
        number = value
    else
        number = fast_number(value)
        if number == nil then
            number = to_number(value)
        end
    end
    if number ~= number then
        number = 0
    end
    if number == cos_key1 then
        return cos_val1
    elseif number == cos_key2 then
        return cos_val2
    end
    local result = to_fixed_10(cos((pi * number) / 180))
    if result ~= nil then
        cos_key2, cos_val2 = cos_key1, cos_val1
        cos_key1, cos_val1 = number, result
    end
    return result
end

function S.tan(value)
    local number
    if type(value) == "number" then
        number = value
    else
        number = fast_number(value)
        if number == nil then
            number = to_number(value)
        end
    end
    if number ~= number then
        number = 0
    end
    local angle = fmod(number, 360)
    if angle == 90 or angle == -270 then
        return huge
    elseif angle == -90 or angle == 270 then
        return -huge
    end
    return to_fixed_10(tan((pi * angle) / 180))
end

function S.asin(value)
    return math.asin(to_number(value)) * 180 / math.pi
end

function S.acos(value)
    return math.acos(to_number(value)) * 180 / math.pi
end

function S.atan(value)
    return math.atan(to_number(value)) * 180 / math.pi
end

function S.ln(value)
    return math.log(to_number(value))
end

function S.log(value)
    return math.log(to_number(value)) / math.log(10)
end

function S.exp(value)
    return math.exp(to_number(value))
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

return {
    add = S.add,
    sub = S.sub,
    mul = S.mul,
    div = S.div,
    random = S.random,
    eq = S.eq,
    not_eq = S.not_eq,
    lt = S.lt,
    gt = S.gt,
    le = S.le,
    ge = S.ge,
    and_ = S.and_,
    or_ = S.or_,
    not_ = S.not_,
    bool = S.bool,
    join = S.join,
    letter_of = S.letter_of,
    length = S.length,
    contains = S.contains,
    mod = S.mod,
    round = S.round,
    num = S.num,
    to_fixed_10 = to_fixed_10,
    mathop = S.mathop,
    abs = S.abs,
    floor = S.floor,
    ceil = S.ceil,
    sqrt = S.sqrt,
    sin = S.sin,
    cos = S.cos,
    tan = S.tan,
    asin = S.asin,
    acos = S.acos,
    atan = S.atan,
    ln = S.ln,
    log = S.log,
    exp = S.exp,
    pow10 = S.pow10,
    sprite = S.sprite,
    debug = S.debug,
    noop = S.noop,
    unsupported = S.unsupported,
    unknown_procedure = S.unknown_procedure,
}
