-- Numeric edge cases for the snapshot number formatter (#214).
-- Exercises negatives, large magnitudes, exponent boundaries, NaN/Inf and -0
-- in numeric variables and lists so the wasm engine and the native driver
-- format every snapshot number identically.
local scratch = require("scratch")

return scratch.project{
  name = "Numeric edges",
  fps = 30,
  stage = {
    costumes = { { name = "backdrop1" } },
    sounds = {},
    variables = {},
    lists = {},
  },
  sprites = {
    {
      name = "Numbers",
      x = 0, y = 0, direction = 90, size = 100, visible = true,
      rotation_style = "all around", layer_order = 1,
      costumes = { { name = "costume1" } },
      sounds = {},
      variables = {
        neg_small = 0,
        neg_large = 0,
        large_int = 0,
        beyond_u64 = 0,
        huge_int = 0,
        exp_negative = 0,
        exp_positive = 0,
        exp_low_edge = 0,
        exp_high_edge = 0,
        fraction = 0,
        third = 0,
        tiny = 0,
        max_double = 0,
        neg_exp = 0,
        nan = 0,
        inf = 0,
        neg_inf = 0,
        neg_zero = 0,
      },
      lists = {
        numbers = {},
      },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.neg_small = -42.5
          self.vars.neg_large = -1234567890123456
          self.vars.large_int = 9007199254740992
          self.vars.beyond_u64 = 18446744073709551616
          self.vars.huge_int = 50000000000000000000
          self.vars.exp_negative = 1e-7
          self.vars.exp_positive = 1e21
          self.vars.exp_low_edge = 1e-6
          self.vars.exp_high_edge = 1e20
          self.vars.fraction = 0.1 + 0.2
          self.vars.third = 1 / 3
          self.vars.tiny = 5e-324
          self.vars.max_double = 1.7976931348623157e308
          self.vars.neg_exp = -1.5e-7
          self.vars.nan = 0 / 0
          self.vars.inf = math.huge
          self.vars.neg_inf = -math.huge
          self.vars.neg_zero = -0.0
          self.lists.numbers = {
            -42.5,
            9007199254740992,
            18446744073709551616,
            1e-6,
            1e-7,
            1e20,
            1e21,
            0.1 + 0.2,
            1 / 3,
            0 / 0,
            math.huge,
            -math.huge,
            -0.0,
          }
          scratch.yield()
        end),
      },
    },
  },
}
