-- Stage script: updates score, big and the items list every frame, and
-- shows/hides the hidden "secret" variable and "log" list at fixed frames.
local scratch = require("scratch")

local function when_green_flag(stage)
  local tick = 0
  while true do
    tick = tick + 1
    stage.vars.tick = tick
    stage.vars.score = stage.vars.score + 1
    stage.vars.big = tick * 10
    stage.lists.items[#stage.lists.items + 1] = tick
    if tick == 4 then
      stage.vars.secret = 42
      scratch.show_variable("secret")
    elseif tick == 8 then
      scratch.hide_variable("secret")
    end
    if tick == 6 then
      table.insert(stage.lists.log, "shown")
      scratch.show_list("log")
    elseif tick == 12 then
      scratch.hide_list("log")
    end
    scratch.yield()
  end
end

return {
  name = "Stage",
  current_costume = 0,
  volume = 100,
  tempo = 60,
  costumes = {
    { name = "backdrop", asset = "stage/backdrop.svg", resolution = 1,
      cx = 240, cy = 180, w = 480, h = 360 },
  },
  sounds = {},
  variables = {
    score = 0,
    big = 0,
    secret = 0,
    answer = "",
    tick = 0,
  },
  lists = {
    items = {},
    log = {},
  },
  procedures = {},
  scripts = {
    scratch.when_green_flag(when_green_flag),
  },
}
