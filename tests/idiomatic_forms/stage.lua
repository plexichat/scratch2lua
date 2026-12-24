local runtime = require("scratch")
local helpers = require("helpers")
local to_number = helpers.to_number
local nan_zero = helpers.nan_zero

local function compact(self)
  local list = self.lists.items
  for i = #list, 1, -1 do
    list[i] = nil
  end
end

local function strided(self)
  local items = self.lists.items
  for i = 1, #items, 2 do
    self.vars.score = self.vars.score + to_number(items[i])
  end
end

local function split(self, line, delimiter)
  local out = self.lists.log
  local start = 1
  while true do
    local p = string.find(line, delimiter, start, true)
    if not p then
      break
    end
    out[#out + 1] = string.sub(line, start, p - 1)
    start = p + #delimiter
  end
  out[#out + 1] = string.sub(line, start)
end

local function finite_forms(self)
  local items = self.lists.items
  local total = (items[1] or 0) + ((items[2] or 0) + 0)
  local items_len = #items
  if items_len < 200000 then
    items[items_len + 1] = (items[items_len] or "")
    items_len = items_len + 1
  end
  self.vars.score = self.vars.score + math.floor((items[1] or 0) + 0.5)
  self.n.score = total ~= total and 0 or total
  local Timer = self.vars_raw.Timer
  local i_2 = self.vars_raw.i
  local cam_rot_z = self.vars_raw["cam rot z"]
  local physics_queue = self.lists.physics_queue
  local local_sfx_data = self.lists["! local sfx data"]
  local _svars = self.vars_raw
  local _ss = self.s
  local _sn = self.n
  local score = total
  local score_num = total
  self.n.score = score_num
  self.vars.score = score
  score = self.vars_raw.score
  return total + #_ss + _sn.score + #physics_queue + #local_sfx_data + #_svars + Timer + i_2 + #cam_rot_z
end

local function _warp_yield(self, vert_z, vert_z_num, f_num)
  self.stage.n.f = f_num
  self.stage.vars_raw.vert_z = vert_z
  self:yield()
  return self.vars["vert z"], self.n["vert z"], self.stage.n.f
end

local function warp_loop(self)
  for _ = 1, 3 do
    if self:warp_tick() then
      self:yield()
    end
  end
end

local function warp_promoted(self)
  local x = self.vars_raw.score
  local x_num = self.n.score
  for i = 1, #self.lists.items do
    x = self.lists.items[i]
    x_num = x ~= x and 0 or x
  end
  self.n.score = x_num
  self.vars.score = x
  local unlocked_level = self.vars_raw["unlocked level"]
  local unlocked_level_num = self.n["unlocked level"]
  unlocked_level = unlocked_level_num + 1
  unlocked_level_num = unlocked_level
  self.n["unlocked level"] = unlocked_level_num
  self.vars["unlocked level"] = unlocked_level
  local t_tileIdx = self.vars.out
  local t_tileIdx_num = self.n.out
  t_tileIdx = t_tileIdx_num + 1
  t_tileIdx_num = t_tileIdx
  self.n.out = t_tileIdx_num
  self.vars.out = t_tileIdx
end

local function stage_numeric_only(stage)
  local _n = stage.n
  local _vars = stage.vars
  local _sn = stage.n
  local _svars = stage.vars
  _n.score = 5
  _n.i = _n.i + 1
  _sn.i = _n.i
  _n.x = nan_zero((stage.lists.items[1] or 0))
  local y = nan_zero(nan_zero((stage.lists.items[1] or 0)) * _n.rax) +
    nan_zero(nan_zero((stage.lists.items[2] or 0)) * _n.ray)
  _vars.score = y
  return _vars.score
end

local function on_go(stage)
  if stage:warp_tick() then
    stage:yield()
  end
  stage.vars.score = stage.vars.score + 1
  stage:show_variable("score")
  stage:hide_variable("score")
  stage:show_list("items")
  stage:hide_list("items")
  stage:switch_backdrop("backdrop1")
  stage_numeric_only(stage)
end

return {
  name = "Stage",
  current_costume = 0,
  volume = 100,
  tempo = 60,
  costumes = { "backdrop1" },
  sounds = {},
  variables = { score = 0, ["x$2"] = 0, x = 0 },
  variable_names = { ["x$2"] = "x" },
  variable_order = { "x$2", "x", "score" },
  lists = {
    items = { "1", "2", "3", "4" },
    scores = { 1, 2 },
    log = {},
    ["items$2"] = {},
  },
  list_names = { ["items$2"] = "items" },
  list_order = { "items$2", "items", "scores", "log" },
  numeric_only = { "score", "x" },
  procedures = {},
  scripts = {
    function(self)
      compact(self)
      strided(self)
      finite_forms(self)
      split(self, "a,b,c", ",")
      warp_loop(self)
      warp_promoted(self)
    end,
    { when = "broadcast", message = "Go", run = on_go },
  },
}
