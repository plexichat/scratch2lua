-- String-builder locals and table.concat forms emitted by the decompiler:
-- builders sync through self:set_var / stage:set_var, reset and reload from
-- the target variable, multiple builders append in the same loop, generic
-- table.concat lowers through a hidden accumulator, and numeric list reads
-- use tonumber fallbacks.
local function join(a, b) return tostring(a) .. tostring(b) end

local function build(self)
  local vars = self.vars
  local stage = self.stage
  local _sb = {}
  local _sb2 = { join("", vars.tail) }
  local _sb3 = { join("", stage.vars.built) }
  for i = 1, 4 do
    _sb[#_sb + 1] = join("", i)
    -- Reset the builder at two.
    if i == 2 then
      _sb[#_sb + 1] = ","
      _sb = {}
    end
    _sb2[#_sb2 + 1] = join("", i * 10)
    _sb3[#_sb3 + 1] = join("", i)
  end
  self:set_var("out", table.concat(_sb))
  self:set_var("tail", table.concat(_sb2))
  stage:set_var("built", table.concat(_sb3))
  _sb = { join("", vars.out) }
  self:set_var("out", table.concat(_sb))
  _sb[#_sb + 1] = "Z"
  self:set_var("out", table.concat(_sb))

  local pieces = {}
  pieces[#pieces + 1] = "a"
  pieces[#pieces + 1] = "b"
  vars.generic = table.concat(pieces)

  self.lists.words = { "x", "y" }
  self.lists.words[#self.lists.words + 1] = "z"
  vars.list_joined = table.concat(self.lists.words)

  self.lists.nums = { "7", "bad" }
  vars.num_copy = (tonumber(self.lists.nums[1] or "") or 0) + 0
  vars.num_sum = (tonumber(self.lists.nums[2] or "") or 0) + 5
  vars.num_good = (tonumber(self.lists.nums[1] or "") or 0) + 5
end

return {
  name = "Idiomatic string builder",
  fps = 30,
  stage = {
    costumes = { "backdrop1" },
    variables = { built = "S" },
    lists = {},
    scripts = {},
  },
  sprites = {
    {
      name = "Builder",
      x = 0, y = 0, direction = 90, size = 100,
      visible = true,
      costumes = { "costume1" },
      variables = {
        out = "", tail = "T", generic = "", list_joined = "",
        num_copy = 0, num_sum = 0, num_good = 0,
      },
      lists = { words = {}, nums = {} },
      procedures = {
        build = {
          proccode = "build",
          params = {},
          warp = true,
          body = build,
        },
      },
      scripts = {
        function(self) self:build() end,
      },
    },
  },
}
