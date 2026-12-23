return {
  bump = function(self, n)
    local stage = self.stage
    self.vars.local_count = self.vars.local_count + n
    stage.vars.score = stage.vars.score + n
  end,
}
