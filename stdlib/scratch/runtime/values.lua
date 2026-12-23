-- values -- Value coercion, comparison, colors and compact JSON encoding.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local CONST = state.CONST
local LIB = state.LIB

local type = type
local tonumber = tonumber
local floor = math.floor
local huge = math.huge
local abs = math.abs
local tointeger = math.tointeger
local format = string.format
local rep = string.rep
local match = string.match
local gsub = string.gsub

local to_string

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

local function sorted_keys(map)
    local keys = {}
    for key in pairs(map) do
        keys[#keys + 1] = key
    end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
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
local function numeric_start(text)
    local first = LIB.byte(text, 1)
    if first == nil then
        return false
    end
    return (first >= 48 and first <= 57) or first == 73 or first == 43 or
        first == 45 or first == 46 or first == 32 or (first >= 9 and first <= 13)
end

-- JavaScript's Number() accepts 0b/0o/0x literals with no sign and no
-- whitespace inside the digits; Lua's tonumber only knows 0x and accepts a
-- sign and hex floats, so radix literals are parsed here.
local function radix_prefix(text)
    if LIB.byte(text, 1) ~= 48 then
        return false
    end
    local second = LIB.byte(text, 2)
    return second == 98 or second == 66 or second == 111 or second == 79 or
        second == 120 or second == 88
end

local function parse_radix(text)
    local second = LIB.byte(text, 2)
    local base = 16
    if second == 98 or second == 66 then
        base = 2
    elseif second == 111 or second == 79 then
        base = 8
    end
    local digits = LIB.sub(text, 3)
    local last = LIB.byte(digits, #digits)
    if last ~= nil and (last == 32 or (last >= 9 and last <= 13)) then
        digits = gsub(digits, "%s+$", "")
    end
    if digits == "" then
        return nil
    end
    local value = 0.0
    for i = 1, #digits do
        local byte = LIB.byte(digits, i)
        local digit
        if byte >= 48 and byte <= 57 then
            digit = byte - 48
        elseif byte >= 97 and byte <= 102 then
            digit = byte - 87
        elseif byte >= 65 and byte <= 70 then
            digit = byte - 55
        else
            return nil
        end
        if digit >= base then
            return nil
        end
        value = value * base + digit
    end
    return value
end

-- JS Number() for the numeric fast paths: returns nil when the value is not a
-- number (or is NaN), so callers fall back to the long path.
local function fast_number(value)
    local t = type(value)
    if t == "number" then
        return value == value and value or nil
    elseif t == "string" then
        local first = LIB.byte(value, 1)
        if first == nil then
            return nil
        end
        if first == 32 or (first >= 9 and first <= 13) then
            local text = trim_from(value, first)
            if text == "" then
                return nil
            elseif text == "Infinity" or text == "+Infinity" then
                return huge
            elseif text == "-Infinity" then
                return -huge
            end
            return fast_number(text)
        end
        if first == 48 then
            if radix_prefix(value) then
                return parse_radix(value)
            end
        elseif first == 43 or first == 45 then
            if LIB.byte(value, 2) == 48 then
                local third = LIB.byte(value, 3)
                if third == 98 or third == 66 or third == 111 or third == 79 or
                        third == 120 or third == 88 then
                    return nil
                end
            end
        end
        local number = tonumber(value)
        if number ~= nil and number == number then
            return number
        end
    end
    return nil
end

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
            if radix_prefix(value) then
                local number = parse_radix(value)
                return number ~= nil and number or 0 / 0
            end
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
        if radix_prefix(text) then
            local number = parse_radix(text)
            return number ~= nil and number or 0 / 0
        end
        local sign = LIB.byte(text, 1)
        if sign == 43 or sign == 45 then
            local second = LIB.byte(text, 2)
            if second == 48 then
                local third = LIB.byte(text, 3)
                if third == 98 or third == 66 or third == 111 or third == 79 or
                        third == 120 or third == 88 then
                    return 0 / 0
                end
            end
        end
        local number = tonumber(text)
        if number ~= nil then
            return number
        end
        return 0 / 0
    end
    return 0 / 0
end

local function to_number(value)
    if type(value) == "number" then
        if value ~= value then
            return 0
        end
        return value
    end
    local number = js_number_raw(value)
    if number ~= number then
        return 0
    end
    return number
end

local G_FORMATS = {}
for precision = 1, 17 do
    G_FORMATS[precision] = "%." .. precision .. "g"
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
    local magnitude = abs(value)
    local text

    if magnitude < 1e16 and magnitude == floor(magnitude) then
        -- Integers inside the int64 range print exactly through tostring, which
        -- skips the printf machinery `%.0f` would run. LuaJIT has no integer
        -- subtype and no math.tointeger, so it takes the format path; `%.0f`
        -- prints the same digits for every magnitude the branch admits.
        local integer = tointeger and tointeger(magnitude)
        text = integer ~= nil and tostring(integer) or format("%.0f", magnitude)
    else
        -- For normal doubles the shortest round-tripping decimal has at least
        -- 15 significant digits; `%g` strips trailing zeros, so starting at 15
        -- yields the same text as scanning up from 1. Subnormals are the
        -- exception: their relative spacing is coarse enough that a shorter
        -- decimal can round-trip while `%.15g` prints a longer one.
        local start = magnitude < 2.2250738585072014e-308 and 1 or 15
        for p = start, 17 do
            local candidate = format(G_FORMATS[p], magnitude)
            if tonumber(candidate) == magnitude then
                text = candidate
                break
            end
        end
        if text == nil then
            text = format("%.17g", magnitude)
        end
        local mantissa, exponent = match(text, "^(.-)[eE]([-+]?%d+)$")
        if mantissa ~= nil then
            local exponent_number = tonumber(exponent)
            if exponent_number >= -6 and exponent_number <= 20 then
                local integer_part, fraction_part = match(mantissa, "^(%d+)%.?(%d*)$")
                if integer_part == nil then
                    integer_part, fraction_part = "0", mantissa
                end
                local digits = integer_part .. fraction_part
                local point = #integer_part + exponent_number
                if point <= 0 then
                    local zeros = rep("0", -point)
                    text = "0." .. zeros .. digits
                elseif point >= #digits then
                    text = digits .. rep("0", point - #digits)
                else
                    text = digits:sub(1, point) .. "." .. digits:sub(point + 1)
                end
                text = gsub(text, "(%..-)0+$", "%1")
                text = gsub(text, "%.$", "")
            else
                local sign = exponent_number >= 0 and "+" or "-"
                text = mantissa .. "e" .. sign .. tostring(abs(exponent_number))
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

local function is_whitespace(value)
    return value == nil or (type(value) == "string" and trim(value) == "")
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
            if radix_prefix(value) then
                local number = parse_radix(value)
                return number ~= nil and number or 0 / 0, false
            end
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
        if radix_prefix(text) then
            local number = parse_radix(text)
            return number ~= nil and number or 0 / 0, false
        end
        local sign = LIB.byte(text, 1)
        if sign == 43 or sign == 45 then
            local second = LIB.byte(text, 2)
            if second == 48 then
                local third = LIB.byte(text, 3)
                if third == 98 or third == 66 or third == 111 or third == 79 or
                        third == 120 or third == 88 then
                    return 0 / 0, false
                end
            end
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
    if a == "" then
        return -1
    end
    if b == "" then
        return 1
    end
    local ta = type(a)
    local tb = type(b)
    if ta == "string" or tb == "string" then
        -- A string whose first byte cannot start a number is definitely NaN,
        -- so Scratch compares both operands as text. Checking that before
        -- tonumber and js_number_blank keeps name lookups from running every
        -- string through two numeric coercions just to lowercase it.
        local non_numeric = false
        if ta == "string" then
            local first = LIB.byte(a, 1)
            if not ((first >= 48 and first <= 57) or first == 73 or first == 43 or
                    first == 45 or first == 46 or first == 32 or
                    (first >= 9 and first <= 13)) then
                non_numeric = true
            end
        end
        if not non_numeric and tb == "string" then
            local first = LIB.byte(b, 1)
            if not ((first >= 48 and first <= 57) or first == 73 or first == 43 or
                    first == 45 or first == 46 or first == 32 or
                    (first >= 9 and first <= 13)) then
                non_numeric = true
            end
        end
        if non_numeric then
            local s1 = ta == "string" and a or to_string(a)
            s1 = LIB.lower(s1)
            local s2 = tb == "string" and b or to_string(b)
            s2 = LIB.lower(s2)
            if s1 < s2 then
                return -1
            elseif s1 > s2 then
                return 1
            end
            return 0
        end
    end
    if ta == "number" and tb == "number" then
        if a == a and b == b then
            return a < b and -1 or 1
        end
    else
        local na = fast_number(a)
        if na ~= nil then
            local nb = fast_number(b)
            if nb ~= nil then
                if na == nb then
                    return 0
                end
                return na < nb and -1 or 1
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
        -- Scratch compares these case-insensitively. Lowercasing an already
        -- lowercase short string returns the interned original, which is
        -- cheaper than scanning it with a pattern first.
        local s1 = LIB.lower(to_string(a))
        local s2 = LIB.lower(to_string(b))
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
        return value == floor(value)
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
    return value - LIB.floor((value - low) / range) * range
end

local function round_half_up(value)
    if value ~= value or value == huge or value == -huge then
        return value
    end
    return LIB.floor(value + 0.5)
end

local function limit_precision(value)
    local rounded = round_half_up(value)
    if LIB.abs(value - rounded) < 1e-9 then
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
    local a = floor(value / 16777216)
    local r = floor(value / 65536) % 256
    local g = floor(value / 256) % 256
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
    local number = tonumber(value)
    if number ~= nil then
        if number ~= number then
            number = 0
        end
        return decimal_to_rgb(number)
    end
    if type(value) == "string" and LIB.sub(value, 1, 1) == "#" then
        local r, g, b = hex_to_rgb(value)
        return r, g, b, 255
    end
    return decimal_to_rgb(to_number(value))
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
    local h60 = h / 60
    local i = floor(h60)
    local f = h60 - i
    local p = v * (1 - s)
    local q = v * (1 - (s * f))
    local t = v * (1 - (s * (1 - f)))
    local r, g, b
    if i == 0 then
        r, g, b = v, t, p
    elseif i == 1 then
        r, g, b = q, v, p
    elseif i == 2 then
        r, g, b = p, v, t
    elseif i == 3 then
        r, g, b = p, q, v
    elseif i == 4 then
        r, g, b = t, p, v
    else
        r, g, b = v, p, q
    end
    return LIB.floor(r * 255), LIB.floor(g * 255), LIB.floor(b * 255)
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
        return format("\\u%04x", string.byte(character))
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
    return "{" .. table.concat(parts, ",") .. "}"
end

local function json_array(array)
    local parts = {}
    for i = 1, #array do
        parts[#parts + 1] = json_scalar(array[i])
    end
    return "[" .. table.concat(parts, ",") .. "]"
end

return {
    trim = trim,
    trim_from = trim_from,
    sorted_keys = sorted_keys,
    to_number = to_number,
    fast_number = fast_number,
    radix_prefix = radix_prefix,
    parse_radix = parse_radix,
    js_number_string = js_number_string,
    to_string = to_string,
    to_boolean = to_boolean,
    compare_values = compare_values,
    is_int_value = is_int_value,
    clamp = clamp,
    wrap_clamp = wrap_clamp,
    round_half_up = round_half_up,
    limit_precision = limit_precision,
    cast_color = cast_color,
    rgb_to_hsv = rgb_to_hsv,
    hsv_to_rgb = hsv_to_rgb,
    mix_rgb = mix_rgb,
    json_escape = json_escape,
    json_number = json_number,
    json_scalar = json_scalar,
    json_map = json_map,
    json_array = json_array,
}
