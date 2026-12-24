local runtime = require("scratch")

local function get_vert(self, idx)
  return self.lists.verts[idx] or ""
end

local function double(self, x)
  return x * 2
end

local function bump(self, n)
  local _n = self.n
  local result = _n.result
  if n > 0 then
    result = result + 1
    _n.result = result
    self:bump(n - 1)
    result = _n.result
  else
    _n.done = 1
  end
  _n.result = result
end

local function _warp_yield(self, x)
  self.n.x = x
  self:yield()
  return self.n.x
end

local function warp_bump(self)
  local _n = self.n
  local warp_depth = _n.warp_depth
  local x = _n.x
  for _ = 1, 5 do
    warp_depth = warp_depth + 1
    _n.warp_depth = warp_depth
    x = x + 1
    x = _warp_yield(self, x)
  end
  _n.warp_depth = warp_depth
  _n.x = x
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
  bump = {
    proccode = "bump %s",
    params = { { name = "n", type = "number", default = "" } },
    warp = false,
    stops = false,
    body = bump,
  },
  warp_bump = {
    proccode = "warp bump",
    params = {},
    warp = true,
    stops = false,
    body = warp_bump,
  },
}
