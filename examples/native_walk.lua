-- Broadcast, wait, clones, lists and native loops.
local scratch = require("scratch")

return scratch.project{
  name = "Native walk",
  fps = 30,
  broadcasts = { "start" },
  stage = {
    costumes = { { name = "backdrop1" } },
    variables = { total = 0 },
    lists = { log = {} },
  },
  sprites = {
    {
      name = "Worker",
      x = 0, y = 0, direction = 90, size = 100, visible = true,
      costumes = { { name = "worker" } },
      variables = { id = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          scratch.stage.vars.total = 0
          for i = 1, 3 do
            self.vars.id = i
            scratch.create_clone("_myself_")
            scratch.yield()
          end
          scratch.broadcast_and_wait("start")
          self:say("total " .. scratch.stage.vars.total)
        end),
        scratch.when_cloned(function(self)
          self.vars.id = self.vars.id + 1
          scratch.wait(0.1)
          scratch.stage.vars.total = scratch.stage.vars.total + self.vars.id
          table.insert(scratch.stage.lists.log, self.vars.id)
          self:delete_clone()
        end),
        scratch.when_broadcast("start", function(self)
          scratch.wait(0.2)
          table.insert(scratch.stage.lists.log, "done")
        end),
      },
    },
  },
}
