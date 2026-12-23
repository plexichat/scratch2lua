local runtime = require("scratch")

local function on_go(stage)
  stage.vars.score = stage.vars.score + 10
  stage.lists.log[#stage.lists.log + 1] = "go"
end

return {
  name = "Stage",
  current_costume = 0,
  volume = 100,
  tempo = 60,
  costumes = { "backdrop1" },
  sounds = {},
  variables = { score = 0, ready = 0 },
  lists = { log = {} },
  procedures = {},
  scripts = {
    function(stage)
      stage.vars.ready = 1
    end,
    { when = "broadcast", message = "Go", run = on_go },
  },
}
