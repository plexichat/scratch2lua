-- Object-oriented Lua helpers: classes, inheritance and vector maths.
local scratch = require("scratch")

local Shape = scratch.oo.class("Shape", {
  init = function(self, x, y)
    self.x = x or 0
    self.y = y or 0
  end,
  area = function(self)
    return 0
  end,
  describe = function(self)
    return string.format("%s at (%.1f, %.1f), area %.2f",
      self.__class.__name, self.x, self.y, self:area())
  end,
})

local Circle = Shape:extend("Circle", {
  init = function(self, x, y, radius)
    Shape.init(self, x, y)
    self.radius = radius or 1
  end,
  area = function(self)
    return math.pi * self.radius * self.radius
  end,
})

local Rect = Shape:extend("Rect", {
  init = function(self, x, y, w, h)
    Shape.init(self, x, y)
    self.w, self.h = w or 1, h or 1
  end,
  area = function(self)
    return self.w * self.h
  end,
})

return scratch.project{
  name = "OO demo",
  fps = 30,
  stage = {
    costumes = { { name = "backdrop1" } },
    sounds = {},
    variables = {},
    lists = {},
  },
  sprites = {
    {
      name = "Painter",
      x = 0, y = 0,
      costumes = { { name = "costume1" } },
      sounds = {},
      variables = { area = 0 },
      lists = {},
      scripts = {
        scratch.when_green_flag(function(self)
          local circle = Circle.new(10, 20, 3)
          local rect = Rect.new(-5, 4, 6, 7)
          self.vars.area = circle:area() + rect:area()
          self:say(circle:describe() .. " | " .. rect:describe())
          self:set_pen_color(0, 128, 255)
          scratch.pen.text("OOP", 0, 0, 24)
        end),
      },
    },
  },
}
