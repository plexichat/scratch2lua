-- values -- Value coercion, comparison, colors and compact JSON encoding.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local CONST = state.CONST
local LIB = state.LIB

local type = type
local tonumber = tonumber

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
            return math.huge
        elseif text == "-Infinity" then
            return -math.huge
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
    elseif value == math.huge then
        return "Infinity"
    elseif value == -math.huge then
        return "-Infinity"
    elseif value == 0 then
        return "0"
    end

    local negative = value < 0
    local magnitude = math.abs(value)
    local text

    if magnitude < 1e21 and magnitude == math.floor(magnitude) then
        -- Integers inside the int64 range print exactly through tostring, which
        -- skips the printf machinery `%.0f` would run. LuaJIT has no integer
        -- subtype and no math.tointeger, so it takes the format path; `%.0f`
        -- prints the same digits for every magnitude the branch admits.
        local integer = math.tointeger and math.tointeger(magnitude)
        text = integer ~= nil and tostring(integer) or string.format("%.0f", magnitude)
    else
        local precision = 17
        for p = 1, 17 do
            local candidate = string.format(G_FORMATS[p], magnitude)
            if tonumber(candidate) == magnitude then
                text = candidate
                precision = p
                break
            end
        end
        if text == nil then
            text = string.format("%.17g", magnitude)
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
                    local zeros = string.rep("0", -point)
                    text = "0." .. zeros .. digits
                elseif point >= #digits then
                    text = digits .. string.rep("0", point - #digits)
                else
                    text = digits:sub(1, point) .. "." .. digits:sub(point + 1)
                end
                text = text:gsub("(%..-)0+$", "%1")
                text = text:gsub("%.$", "")
            else
                local sign = exponent_number >= 0 and "+" or "-"
                text = mantissa .. "e" .. sign .. tostring(math.abs(exponent_number))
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
            return math.huge, false
        elseif text == "-Infinity" then
            return -math.huge, false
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
    if type(a) == "number" and type(b) == "number" then
        if a == a and b == b then
            return a < b and -1 or 1
        end
    else
        local na = tonumber(a)
        if na ~= nil and na == na then
            local nb = tonumber(b)
            if nb ~= nil and nb == nb then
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
    if (n1 == math.huge and n2 == math.huge) or (n1 == -math.huge and n2 == -math.huge) then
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
        if value == math.huge or value == -math.huge then
            return false
        end
        return value == math.floor(value)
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
    if value ~= value or value == math.huge or value == -math.huge then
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
    local a = math.floor(value / 16777216)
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
    local i = math.floor(h60)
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
        return string.format("\\u%04x", string.byte(character))
    end) .. '"'
end

local function json_number(value)
    if value ~= value or value == math.huge or value == -math.huge then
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
