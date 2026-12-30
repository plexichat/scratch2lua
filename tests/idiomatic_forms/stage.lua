local runtime = require("scratch")
local helpers = require("helpers")
local join = helpers.join
local nan_zero = helpers.nan_zero
local to_number = helpers.to_number

local function compact(stage)
  local list = stage.lists.items
  for i = #list, 1, -1 do
    list[i] = nil
  end
end

local function strided(stage)
  local items = stage.lists.items
  for i = 1, #items, 2 do
    stage.vars.score = stage.n.score + to_number(items[i])
  end
end

local function split(stage, line, delimiter)
  local out = stage.lists.log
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

local function finite_forms(stage)
  local stage_lists = stage.lists
  local _svars = stage.vars
  local _sn = stage.n
  local items = stage_lists.items
  local total = (items[1] or 0) + ((items[2] or 0) + 0)
  local items_len = #items
  if items_len < 200000 then
    items[items_len + 1] = (items[items_len] or "")
    items_len = items_len + 1
  end
  stage.vars.score = stage.n.score + math.floor((items[1] or 0) + 0.5)
  _sn.score = total ~= total and 0 or total
  local Timer = stage.vars.Timer
  local i_2 = stage.vars.i
  local cam_rot_z = stage.vars["cam rot z"]
  local physics_queue = stage_lists.physics_queue
  local local_sfx_data = stage_lists["! local sfx data"]
  local score = total
  local score_num = total
  stage.n.score = score_num
  stage.vars.score = score
  score = stage.vars.score
  return total + #stage.s + _sn.score + #physics_queue + #local_sfx_data + #_svars + Timer + i_2 + #cam_rot_z
end

local function warp_loop(stage)
  for _ = 1, 3 do
    if stage:warp_tick() then
      stage:yield()
    end
  end
end

local function warp_promoted(stage)
  local _sn = stage.n
  local _svars = stage.vars
  local x = stage.vars.score
  local x_num = stage.n.score
  for i = 1, #stage.lists.items do
    x = stage.lists.items[i]
    x_num = x ~= x and 0 or x
  end
  stage.n.score = x_num
  stage.vars.score = x
  local unlocked_level = stage.vars["unlocked level"]
  local unlocked_level_num = stage.n["unlocked level"]
  unlocked_level = unlocked_level_num + 1
  unlocked_level_num = unlocked_level
  _sn["unlocked level"] = unlocked_level_num
  _svars["unlocked level"] = unlocked_level
  local t_tileIdx = stage.vars.out
  local t_tileIdx_num = stage.n.out
  t_tileIdx = t_tileIdx_num + 1
  t_tileIdx_num = t_tileIdx
  _sn.out = t_tileIdx_num
  _svars.out = t_tileIdx
end

local function stage_receiver_forms(stage)
  local _sn = stage.n
  local _svars = stage.vars
  stage.n.score = 5
  stage.vars.score = 5
  stage.n.x = nan_zero((stage.lists.items[1] or 0))
  local y = nan_zero(nan_zero((stage.lists.items[1] or 0)) * _sn.x) +
    nan_zero(nan_zero((stage.lists.items[2] or 0)) * _sn.score)
  _svars.score = y
  _sn.score = y
  return _svars.score
end

local function stage_raw_promoted(stage)
  local _svars = stage.vars_raw
  local _sn = stage.n
  local i_2 = _svars.i
  local i_num = _sn.i
  _sn.i = i_num
  _svars.i = i_2
  stage.vars_raw.i = i_2
  local goon = _svars.goon
  local goon_num = _sn.goon
  while not (goon_num == 1) do
    goon = "1"
    goon_num = 1
  end
  _sn.goon = goon_num
  _svars.goon = goon
end

local function hoisted_lengths(stage)
  local stage_lists = stage.lists
  local items = stage_lists.items
  local items_len = #items
  for i = 1, items_len do
    items[i] = (items[i] or "")
  end
  local resize = stage_lists.resize
  local resize_len2 = #resize
  local i_num = stage.n.i
  if i_num >= 1 and i_num <= resize_len2 then
    resize[i_num] = "30"
  end
  if items_len >= 1 then
    table.remove(items, 1)
  end
  if i_num >= 1 and i_num <= items_len then
    table.remove(items, i_num)
  end
end

local function zero_and_builder(stage)
  local _svars = stage.vars
  local _sn = stage.n
  stage.vars.score = 0
  _svars.x = 0
  _sn.score = 0
  local _sb = { _svars["//output"] }
  for i = 1, 3 do
    _sb[#_sb + 1] = join("", i)
  end
  stage:set_var("//output", table.concat(_sb))
  local built = stage:get_var("//output")
  stage:change("score", 1)
  return built
end

local function on_go(stage)
  if stage:warp_tick() then
    stage:yield()
  end
  stage.vars.score = stage.n.score + 1
  stage:show_variable("score")
  stage:hide_variable("score")
  stage:show_list("items")
  stage:hide_list("items")
  stage:switch_backdrop("backdrop1")
  stage_receiver_forms(stage)
  stage_raw_promoted(stage)
  hoisted_lengths(stage)
  zero_and_builder(stage)
end

return {
  name = "Stage",
  current_costume = 0,
  volume = 100,
  tempo = 60,
  costumes = { "backdrop1" },
  sounds = {},
  variables = {
    Timer = 0,
    ["cam rot z"] = 0,
    goon = 0,
    i = 0,
    out = 0,
    score = 0,
    ["unlocked level"] = 0,
    x = 0,
    ["x$2"] = 0,
    ["//output"] = "",
  },
  variable_names = { ["x$2"] = "x" },
  variable_order = { "Timer", "cam rot z", "goon", "i", "out", "score", "unlocked level", "x", "x$2", "//output" },
  lists = {
    ["! local sfx data"] = {},
    ["items$2"] = {},
    items = { "1", "2", "3", "4" },
    log = {},
    physics_queue = {},
    resize = {},
    scores = { 1, 2 },
  },
  list_names = { ["items$2"] = "items" },
  list_order = { "! local sfx data", "items", "items$2", "log", "physics_queue", "resize", "scores" },
  procedures = {},
  scripts = {
    function(stage)
      compact(stage)
      strided(stage)
      finite_forms(stage)
      split(stage, "a,b,c", ",")
      warp_loop(stage)
      warp_promoted(stage)
    end,
    { when = "broadcast", message = "Go", run = on_go },
  },
}
