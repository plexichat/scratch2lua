-- Multi-return local function and multi-assign, matching the decompiler's
-- _warp_yield cache reload shape.
local function _warp_yield(self, i_2, vert_a, vert_a_num, tri_v1_index, tri_v1_index_num)
  self.n.i = i_2
  self.vars.i = i_2
  self.n["vert a"] = vert_a_num
  self.vars["vert a"] = vert_a
  self.n["tri v1 index"] = tri_v1_index_num
  self.vars["tri v1 index"] = tri_v1_index
  self:yield()
  return self.vars.i, self.n.i, self.vars["vert a"], self.n["vert a"], self.vars["tri v1 index"], self.n["tri v1 index"]
end

local function proc(self)
  local i_2 = 1
  local vert_a = "a"
  local vert_a_num = 2
  local tri_v1_index = "b"
  local tri_v1_index_num = 3
  i_2, vert_a, vert_a_num, tri_v1_index, tri_v1_index_num = _warp_yield(self, i_2, vert_a, vert_a_num, tri_v1_index, tri_v1_index_num)
  self.vars.out = i_2
end

return {
  name = "warp yield multi",
  fps = 30,
  stage = {},
  sprites = {
    {
      name = "Warp",
      x = 0, y = 0, direction = 90, size = 100,
      visible = true,
      costumes = { "costume1" },
      variables = { i = 0, ["vert a"] = "", ["tri v1 index"] = "", out = 0 },
      procedures = {
        proc = { proccode = "proc", params = {}, warp = true, body = proc },
      },
      scripts = { function(self) self:proc() end },
    },
  },
}
