local scratch = require("scratch")

return scratch.project{
  name = "nested table",
  stage = {},
  sprites = {
    {
      name = "Nester",
      variables = { px = 0, py = 0, total = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          local cfg = {
            player = { x = 10, y = 20 },
            bonus = 5,
          }
          self.vars.px = cfg.player.x
          self.vars.py = cfg.player.y
          cfg.player.x = cfg.player.x + 1
          self.vars.total = cfg.player.x + cfg.player.y + cfg.bonus
        end),
      },
    },
  },
}
