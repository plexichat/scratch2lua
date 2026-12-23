-- Renamed procedure keys with sidecar proccode metadata and explicit order.
local function get_vert(self, idx)
  return self.lists.verts[idx] or ""
end

local function double(self, x)
  return x * 2
end

return {
  name = "procedure metadata",
  fps = 30,
  stage = {},
  sprites = {
    {
      name = "ProcMeta",
      x = 0, y = 0, direction = 90, size = 100,
      visible = true,
      costumes = { "costume1" },
      variables = { out = 0 },
      lists = { verts = { "10", "20" } },
      procedure_names = { get_vert_renamed = "get vert %s" },
      procedure_order = { "get_vert_renamed", "double_meta" },
      procedure_meta = {
        double_meta = { proccode = "double %s", warp = true },
      },
      procedures = {
        get_vert_renamed = {
          params = { { name = "idx", type = "number", default = "" } },
          warp = true,
          body = get_vert,
        },
        double_meta = {
          params = { { name = "x", type = "number", default = "" } },
          body = double,
        },
      },
      scripts = {
        function(self)
          self.vars.out = self:get_vert_renamed(2) + self:double_meta(5)
        end,
      },
    },
  },
}
