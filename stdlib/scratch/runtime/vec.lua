-- vec -- Vector / matrix helper (S.vec).
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local LIB = state.LIB

local values = require("scratch.runtime.values")
local js_number_string = values.js_number_string

local oo = require("scratch.runtime.oo")
local make_class = oo.make_class

local type = type
local setmetatable = setmetatable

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

return {
    vec = vec,
}
