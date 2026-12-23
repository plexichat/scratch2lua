-- Idiomatic warp loop guards emitted by the structure lane: a direct warp
-- procedure loop guard, a cached-variable procedure whose guard calls the
-- top-level _warp_yield prelude helper, a stage script guard, the legacy
-- scratch.warp_tick() form, and false guards in elseif/else chains.
local scratch = require("scratch")
local runtime = require("scratch")

local function _warp_yield(self, _v_cached, _n_cached)
  self.n.cached = _n_cached
  self.vars.cached = _v_cached
  self:yield()
  return self.vars.cached, self.n.cached
end

local function warp_inc(self)
  for _ = 1, 5 do
    local _v = self.n.warp_count + 1
    self.n.warp_count = _v
    self.vars.warp_count = _v
    if self:warp_tick() then
      self:yield()
    end
  end
end

local function cached_inc(self)
  local _v_cached = self.vars.cached
  local _n_cached = self.n.cached
  for _ = 1, 4 do
    _v_cached = _v_cached + 1
    _n_cached = _v_cached
    if self:warp_tick() then
      _v_cached, _n_cached = _warp_yield(self, _v_cached, _n_cached)
    end
  end
  _v_cached, _n_cached = _warp_yield(self, _v_cached, _n_cached)
  self.n.cached = _n_cached
  self.vars.cached = _v_cached
end

local function legacy_warp(self)
  for _ = 1, 2 do
    self.vars.legacy_count = self.vars.legacy_count + 1
    if scratch.warp_tick() then
      scratch.yield()
    end
  end
end

local function when_green_flag(self)
  self:warp_inc()
  self:cached_inc()
  self:legacy_warp()
  if self:warp_tick() then
    self:yield()
  elseif self.vars.mode == 1 then
    self.vars.elseif_taken = 1
  else
    self.vars.else_taken = 1
  end
  if self.vars.mode == 1 then
    self.vars.if_taken = 1
  elseif self:warp_tick() then
    self:yield()
  else
    self.vars.else_after_guard = 1
  end
  if self:warp_tick() then
    self:yield()
  else
    self.vars.guard_else = self.vars.guard_else + 1
  end
end

local function on_stage_flag(stage)
  for _ = 1, 3 do
    stage.vars.score = stage.vars.score + 1
    if stage:warp_tick() then
      stage:yield()
    end
  end
  if stage:warp_tick() then
    stage:yield()
  else
    stage.vars.stage_else = 1
  end
end

return {
  name = "Idiomatic warp guard",
  fps = 30,
  stage = {
    costumes = { "backdrop1" },
    variables = { score = 0, stage_else = 0 },
    lists = {},
    scripts = { on_stage_flag },
  },
  sprites = {
    {
      name = "Warped",
      x = 0, y = 0, direction = 90, size = 100,
      visible = true,
      costumes = { "costume1" },
      numeric_only = { "cached", "warp_count" },
      variables = {
        warp_count = 0, cached = 0, legacy_count = 0,
        mode = 1, elseif_taken = 0, else_taken = 0, if_taken = 0,
        else_after_guard = 0, guard_else = 0,
      },
      lists = {},
      procedures = {
        warp_inc = {
          proccode = "warp inc",
          params = {},
          warp = true,
          body = warp_inc,
        },
        cached_inc = {
          proccode = "cached inc",
          params = {},
          warp = true,
          body = cached_inc,
        },
        legacy_warp = {
          proccode = "legacy warp",
          params = {},
          warp = true,
          body = legacy_warp,
        },
      },
      scripts = { when_green_flag },
    },
  },
}
