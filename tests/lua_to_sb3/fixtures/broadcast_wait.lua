local scratch = require("scratch")

return scratch.project{
  name = "broadcast wait",
  broadcasts = { "go" },
  stage = {
    variables = { hits = 0 },
  },
  sprites = {
    {
      name = "Sender",
      variables = { done = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          scratch.broadcast_and_wait("Go")
          scratch.change("hits", 1, "global")
          scratch.broadcast("go")
          self.vars.done = 1
        end),
      },
    },
    {
      name = "Receiver",
      scripts = {
        scratch.when_broadcast("go", function(self)
          scratch.change("hits", 1, "global")
        end),
      },
    },
  },
}
