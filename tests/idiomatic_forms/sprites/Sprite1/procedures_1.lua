local runtime = require("scratch")

local function get_vert(self, idx)
  return self.lists.verts[idx] or ""
end

local function double(self, x)
  return x * 2
end

return {
  get_vert_renamed = {
    proccode = "get vert %s",
    params = { { name = "idx", type = "number", default = "" } },
    warp = true,
    body = get_vert,
  },
  double_meta = {
    proccode = "double %s",
    params = { { name = "x", type = "number", default = "" } },
    warp = true,
    stops = false,
    body = double,
  },
}
