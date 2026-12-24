local scratch = require("scratch")

return scratch.project{
  name = "broadcast forms",
  stage = {
    variables = { hits123 = 0, hitstrue = 0, hitsnull = 0, hitsgo = 0 },
    scripts = {
      scratch.when_broadcast("123", function(stage)
        stage.vars.hits123 = stage.vars.hits123 + 1
      end),
      scratch.when_broadcast("true", function(stage)
        stage.vars.hitstrue = stage.vars.hitstrue + 1
      end),
      scratch.when_broadcast("null", function(stage)
        stage.vars.hitsnull = stage.vars.hitsnull + 1
      end),
      scratch.when_broadcast("go", function(stage)
        stage.vars.hitsgo = stage.vars.hitsgo + 1
      end),
    },
  },
  sprites = {
    {
      name = "Sender",
      variables = { msg = "go", done = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          self:broadcast_and_wait(123)
          self:broadcast_and_wait(true)
          self:broadcast_and_wait(nil)
          scratch.broadcast_and_wait(self.vars.msg)
          self.vars.done = 1
        end),
      },
    },
  },
}
