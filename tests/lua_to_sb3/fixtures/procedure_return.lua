-- Value-returning procedures and local functions: terminal and early returns,
-- expression-position calls, and nested calls in arguments.
local function vert_index(self, obj_index)
  local vi = self.lists.verts[obj_index] or ""
  if vi == "" then
    vi = 0
  end
  return vi
end

local function add_one(self, x)
  local y = x + 1
  return y
end

return {
  name = "procedure return values",
  fps = 30,
  stage = {},
  sprites = {
    {
      name = "Returner",
      x = 0, y = 0, direction = 90, size = 100,
      visible = true,
      costumes = { "costume1" },
      variables = { out = 0, flag = 0, nested = 0 },
      lists = { verts = { "10", "20", "30" } },
      procedures = {
        get_vert = {
          proccode = "get vert %s",
          params = { { name = "idx", type = "number", default = "" } },
          warp = true,
          body = function(self, idx)
            local v = self.lists.verts[idx] or ""
            if v == "" then
              return 0
            end
            return v
          end,
        },
        combine = {
          proccode = "combine",
          params = {},
          warp = true,
          body = function(self)
            local a = vert_index(self, 2)
            local b = add_one(self, 4)
            local c = self:get_vert(3)
            local d = self:get_vert(4)
            self.vars.out = a + b + c + d
            if self:get_vert(1) == "10" then
              self.vars.flag = 1
            end
            self.vars.nested = self:get_vert(self:get_vert(1))
          end,
        },
      },
      scripts = {
        function(self)
          self:combine()
        end,
      },
    },
  },
}
