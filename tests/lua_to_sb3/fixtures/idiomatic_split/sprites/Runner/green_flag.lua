local part_1 = require("sprites.Runner.part_1")
local function to_number(v) return v + 0 end

return {
  function(self)
    local stage = self.stage
    local stage_vars = stage.vars_raw
    stage_vars.score = stage_vars.score + 10
    self:move(to_number(5))
    self:bump(2)
    self:yield()
    self:broadcast("Go")
    part_1(self)
    self.vars.answer = #self.lists.items
    if not (stage.vars.score < 5) then
      self:say("big")
    end
  end,
}
