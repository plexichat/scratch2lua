return {
  name = "Broadcast",
  broadcasts = { "ping" },
  stage = {
    variables = { pings = 0 },
  },
  sprites = {
    {
      name = "Sender",
      costumes = { "sender" },
      scripts = {
        function(self)
          self:broadcast("ping")
        end,
      },
    },
    {
      name = "Receiver",
      costumes = { "receiver" },
      scripts = {
        {
          when = "broadcast",
          message = "ping",
          run = function(self)
            pings = pings + 1
          end,
        },
      },
    },
  },
}
