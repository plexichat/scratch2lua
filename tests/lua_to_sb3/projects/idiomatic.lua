-- Idiomatic: ordinary Lua written in the plain project style.
--
-- It exercises the idiomatic project surface (plain return table, plain
-- functions as green-flag scripts, table-form events, plain-function
-- procedures, self.score/self.items/global score access, string costumes,
-- self:broadcast) together with ordinary Lua constructs (locals, shadowing,
-- ipairs, nested tables, math.random, nested void functions). `break` is
-- covered by tests/lua_to_sb3/fixtures/break_loops.lua: a compiled Scratch
-- loop yields on the iteration that takes a break, so frame-for-frame e2e
-- comparison would differ by one frame per break.
local scratch = require("scratch")

return {
  name = "Idiomatic",
  fps = 30,
  broadcasts = { "ping" },
  stage = {
    costumes = { "backdrop" },
    variables = { score = 0, pings = 0, ticks = 0 },
    lists = { log = {} },
    scripts = {
      function(stage)
        score = 0
        pings = 0
        ticks = 0
        log = {}
        while true do
          ticks = ticks + 1
          scratch.yield()
        end
      end,
      {
        when = "key_pressed",
        key = "space",
        run = function(stage)
          score = score + 1
          table.insert(log, "space")
        end,
      },
      {
        when = "broadcast",
        message = "ping",
        run = function(stage)
          pings = pings + 1
          table.insert(log, "ping")
        end,
      },
    },
  },
  sprites = {
    {
      name = "Worker",
      x = 0, y = 0,
      costumes = { "worker" },
      variables = { total = 0, last = 0, shadow = 0 },
      lists = { items = {} },
      procedures = {
        bump = function(self, n)
          self.total = self.total + n
        end,
      },
      scripts = {
        function(self)
          local cfg = {
            player = { x = 10, y = 20 },
            bonus = 5,
          }
          local function add(n)
            self.total = self.total + n
          end
          local sum = 0
          local nums = { 3, 4, 5 }
          for i, v in ipairs(nums) do
            sum = sum + v
            scratch.yield()
          end
          table.insert(self.items, 2)
          table.insert(self.items, 6)
          for i, v in ipairs(self.items) do
            sum = sum + v
            scratch.yield()
          end
          for i = 1, 3 do
            sum = sum + i
            scratch.yield()
          end
          local n = 0
          while n < 1 do
            n = n + 1
            sum = sum + n
            scratch.yield()
          end
          local x = 1
          local shadow_sum = 0
          do
            local x = 2
            shadow_sum = shadow_sum + x
          end
          shadow_sum = shadow_sum + x
          self.shadow = shadow_sum
          add(cfg.player.x + cfg.player.y + cfg.bonus)
          self:bump(sum)
          self.last = math.random(1, 6)
          self:say("done")
          self:broadcast("ping")
        end,
      },
    },
  },
}
