-- values -- Value coercion, comparison, colors and compact JSON encoding.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local CONST = state.CONST
local LIB = state.LIB

local type = type
local tonumber = tonumber
local tostring = tostring
local huge = math.huge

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

return {
    trim = trim,
    sorted_keys = sorted_keys,
    num_slow = num_slow,
    to_number = to_number,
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
