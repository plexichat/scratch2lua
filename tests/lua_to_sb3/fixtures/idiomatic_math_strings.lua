-- Idiomatic trig and string expressions lowered to Scratch blocks.
return {
  name = "idiomatic math and strings",
  stage = {},
  sprites = {
    {
      name = "Trig",
      variables = {
        sin_rad30 = 0,
        cos_rad60 = 0,
        tan_rad45 = 0,
        sin_rad90 = 0,
        asin1 = 0,
        acos0 = 0,
        atan1 = 0,
        sin_pi2 = 0,
        deg_rad180 = 0,
        len_literal = 0,
        char_two = "",
        len_string = 0,
      },
      scripts = {
        function(self)
          self.sin_rad30 = math.sin(math.rad(30))
          self.cos_rad60 = math.cos(math.rad(60))
          self.tan_rad45 = math.tan(math.rad(45))
          self.sin_rad90 = math.sin(math.rad(90))
          self.asin1 = math.deg(math.asin(1))
          self.acos0 = math.deg(math.acos(0))
          self.atan1 = math.deg(math.atan(1))
          self.sin_pi2 = math.sin(math.pi / 2)
          self.deg_rad180 = math.deg(math.rad(180))
          self.len_literal = #"hello"
          self.char_two = string.sub("hello", 2, 2)
          self.len_string = string.len("hello")
        end,
      },
    },
  },
}
