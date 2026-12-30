local runtime = require("scratch")
local helpers = require("helpers")
local gt_num = helpers.gt_num
local list_index_of = helpers.list_index_of
local nan_zero = helpers.nan_zero
local to_number = helpers.to_number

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

local function gt_num_forms(self, x, min)
  local vars, n = self.vars, self.n
  local _n = n
  local gt_num = gt_num
  local nan_zero = nan_zero
  local to_number = to_number
  local min = to_number(min)
  local t = (x - min) / nan_zero(to_number(x) - min)
  n.t = t ~= t and 0 or t
  vars.t = t
  if gt_num(_n.t, "0.2") then
    _n.t = _n.t + 1
  end
  return min + _n.t
end

local function list_alias_forms(self)
  local vars, lists = self.vars, self.lists
  local _vars = vars
  local items = lists.items
  local items_len = #items
  for i = 1, items_len do
    _vars.items = items[i]
  end
  return vars.items
end

local function n_lists_forms(self)
  local n, lists = self.n, self.lists
  local _n = n
  local items = lists.items
  local _cse1 = list_index_of(items, "2048")
  local _cse2 = string.sub(to_string(self.vars_raw.data3), 2, 2)
  if _cse1 > 0 then
    _n.i = _n.i + 1
  end
  return _cse1 + to_number(_cse2)
end

local function all_alias_forms(self)
  local vars, n, lists = self.vars, self.n, self.lists
  local _n = n
  local _vars = self.vars_raw
  local items = lists.items
  local items_len = #items
  _vars.i = items_len
  n.i = items_len
  vars.i = items_len
  return _n.i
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
  gt_num_forms = {
    proccode = "gt num forms %s %s",
    params = {
      { name = "x", type = "number", default = "" },
      { name = "min", type = "number", default = "" },
    },
    warp = false,
    stops = false,
    body = gt_num_forms,
  },
  list_alias_forms = {
    proccode = "list alias forms",
    params = {},
    warp = false,
    stops = false,
    body = list_alias_forms,
  },
  n_lists_forms = {
    proccode = "n lists forms",
    params = {},
    warp = false,
    stops = false,
    body = n_lists_forms,
  },
  all_alias_forms = {
    proccode = "all alias forms",
    params = {},
    warp = false,
    stops = false,
    body = all_alias_forms,
  },
  dispatch = {
    proccode = "dispatch",
    params = {},
    warp = false,
    stops = false,
    body = dispatch,
  },
}
