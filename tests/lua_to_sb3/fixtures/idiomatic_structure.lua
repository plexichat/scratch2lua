-- Idiomatic structure forms emitted by the structure lane: plain project
-- table, prelude script functions, event tables, target methods and
-- self.stage field access.
local function on_go(self)
  local stage = self.stage
  stage.vars.go = stage.vars.go + 1
  self.vars.loops = self.vars.loops + 1
end

local function on_stage_go(stage)
  stage.vars.score = stage.vars.score + 5
  stage.lists.log[#stage.lists.log + 1] = "go"
end

return {
  name = "Idiomatic structure",
  fps = 30,
  broadcasts = { "Go" },
  stage = {
    costumes = { "backdrop1" },
    variables = { score = 0, go = 0, stage_self = 0 },
    lists = { log = {} },
    scripts = {
      function(stage)
        stage.vars.stage_self = 1
      end,
      { when = "broadcast", message = "Go", run = on_stage_go },
    },
  },
  sprites = {
    {
      name = "Actor",
      x = 0, y = 0, direction = 90, size = 100,
      visible = true,
      costumes = { "costume1" },
      variables = {
        loops = 0, rand = 0, mouse = 0, timer_ok = 0, key = 0,
        answer_ok = 0, loud = 0, x_seen = 0,
      },
      lists = { items = { 2, 4, 6 } },
      scripts = {
        function(self)
          local stage = self.stage
          local stage_vars = stage.vars_raw
          stage_vars.score = stage_vars.score + 1
          stage.lists.log[#stage.lists.log + 1] = "start"
          self:broadcast("Go")
          self:yield()
          while self.vars.loops < 3 do
            self.vars.loops = self.vars.loops + 1
            self:yield()
          end
          self.vars.rand = self:random(3, 3)
          self.vars.mouse = self:mouse_x()
          if self:timer() >= 0 then self.vars.timer_ok = 1 end
          if not self:key_pressed("space") then self.vars.key = 1 end
          if not self:mouse_down() then self.vars.answer_ok = 1 end
          if self:answer() == "" then self.vars.loud = self:loudness() end
          self.vars.x_seen = #self.lists.items
        end,
        { when = "key_pressed", key = "space", run = on_go },
      },
    },
  },
}
