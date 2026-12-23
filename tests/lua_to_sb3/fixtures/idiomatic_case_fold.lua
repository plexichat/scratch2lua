-- Case-folded native comparisons emitted by the structure lane.
local function eq(a, b) return a == b end
local function lt(a, b) return a < b end
local function neq(a, b) return a ~= b end
return {
  name = "idiomatic case fold comparisons",
  stage = {},
  sprites = {
    {
      name = "Comparer",
      variables = {
        word = "Alpha",
        text = "mixed",
        eq = 0,
        ne = 0,
        both = 0,
        le = 0,
        ge = 0,
        literal = 0,
        lt = 0,
        hoist_eq = 0,
        hoist_ne = 0,
        hoist_chain = 0,
        helper_eq = 0,
        helper_lt = 0,
        helper_ne = 0,
      },
      scripts = {
        function(self)
          self.vars.word = "Alpha"
          self.vars.text = "mixed"
          if string.lower(tostring(self.vars.word)) == "alpha" then self.vars.eq = 1 end
          if string.lower(tostring(self.vars.word)) ~= "beta" then self.vars.ne = 1 end
          if string.lower(tostring(self.vars.text)) == string.lower(tostring("MiXeD")) then
            self.vars.both = 1
          end
          if string.lower(tostring(self.vars.word)) <= "alpha" then self.vars.le = 1 end
          if string.lower(tostring(self.vars.word)) >= "ALPHA" then self.vars.ge = 1 end
          if "ALPHA" == string.lower(tostring(self.vars.word)) then self.vars.literal = 1 end
          if string.lower(tostring(self.vars.word)) < "beta" then self.vars.lt = 1 end
          local word = string.lower(tostring(self.vars.word))
          if word == "alpha" then self.vars.hoist_eq = 1 end
          if word ~= "beta" then self.vars.hoist_ne = 1 end
          if word == "alpha" or word == "gamma" then self.vars.hoist_chain = 1 end
          if eq(word, "alpha") then self.vars.helper_eq = 1 end
          if lt(word, "beta") then self.vars.helper_lt = 1 end
          if neq(word, "beta") then self.vars.helper_ne = 1 end
        end,
      },
    },
  },
}
