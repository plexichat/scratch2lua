-- operators -- Operators and math blocks.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local LIB = state.LIB
local RT = state.RT

local values = require("scratch.runtime.values")
local compare_values = values.compare_values
local is_int_value = values.is_int_value
local js_number_string = values.js_number_string
local num_slow = values.num_slow
local to_boolean = values.to_boolean
local to_number = values.to_number
local to_string = values.to_string

local runtime_mod = require("scratch.runtime.runtime")
local random_unit = runtime_mod.random_unit

local threads = require("scratch.runtime.threads")
local require_current = threads.require_current

local type = type
local tonumber = tonumber
local huge = math.huge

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
    local target = RT.target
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

return {
    add = S.add,
    sub = S.sub,
    mul = S.mul,
    div = S.div,
    random = S.random,
    eq = S.eq,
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
