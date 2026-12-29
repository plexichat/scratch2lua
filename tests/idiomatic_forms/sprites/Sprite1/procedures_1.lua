local runtime = require("scratch")
local helpers = require("helpers")
local nan_zero = helpers.nan_zero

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
  self.n.x = nan_zero(x)
  self:yield()
  return nan_zero(self.n.x)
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

local function nan_param(self, x, y)
  local _n = self.n
  local _vars = self.vars
  local t_tileIdx = nan_zero(nan_zero(math.floor(y) * _n.lsx_num) + math.floor(nan_zero(x))) + 1
  local t_tileIdx_num = t_tileIdx
  _n.t_tileIdx = t_tileIdx_num
  _vars.t_tileIdx = t_tileIdx
  self:draw_player(_n.playerX - nan_zero(camX), _n.playerY - nan_zero(camY), quality)
end

local function dispatch(self)
  return self:get_var("out")
end

return {
  get_vert_renamed = {
    proccode = "get vert %s",
    params = { { name = "idx", type = "number", default = "" } },
    warp = true,
    stops = false,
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
  nan_param = {
    proccode = "nan param %s %s",
    params = {
      { name = "x", type = "number", default = "1" },
      { name = "y", type = "number", default = "1" },
    },
    warp = true,
    stops = false,
    body = nan_param,
  },
  dispatch = {
    proccode = "dispatch",
    params = {},
    warp = false,
    stops = false,
    body = dispatch,
  },
}
