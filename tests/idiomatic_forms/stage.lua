local runtime = require("scratch")
local helpers = require("helpers")
local to_number = helpers.to_number

local function compact(self)
  local list = self.lists.items
  for i = #list, 1, -1 do
    list[i] = nil
  end
end

local function strided(self)
  local items = self.lists.items
  for i = 1, #items, 2 do
    self.vars.score = self.vars.score + to_number(items[i])
  end
end

local function split(self, line, delimiter)
  local out = self.lists.log
  local start = 1
  while true do
    local p = string.find(line, delimiter, start, true)
    if not p then
      break
    end
    out[#out + 1] = string.sub(line, start, p - 1)
    start = p + #delimiter
  end
  out[#out + 1] = string.sub(line, start)
end

local function finite_forms(self)
  local items = self.lists.items
  local total = (items[1] or 0) + ((items[2] or 0) + 0)
  local items_len = #items
  if items_len < 200000 then
    items[items_len + 1] = (items[items_len] or "")
    items_len = items_len + 1
  end
  self.vars.score = self.vars.score + math.floor((items[1] or 0) + 0.5)
  self.n.score = total ~= total and 0 or total
  local _ss = self.s
  local _sn = self.n
  return total + #_ss + _sn.score
end

local function warp_loop(self)
  for _ = 1, 3 do
    if self:warp_tick() then
      self:yield()
    end
  end
end

local function on_go(stage)
  if stage:warp_tick() then
    stage:yield()
  end
  stage.vars.score = stage.vars.score + 1
end

return {
  name = "Stage",
  current_costume = 0,
  volume = 100,
  tempo = 60,
  costumes = { "backdrop1" },
  sounds = {},
  variables = { score = 0, ["x$2"] = 0, x = 0 },
  variable_names = { ["x$2"] = "x" },
  variable_order = { "x$2", "x", "score" },
  lists = {
    items = { "1", "2", "3", "4" },
    scores = { 1, 2 },
    log = {},
    ["items$2"] = {},
  },
  list_names = { ["items$2"] = "items" },
  list_order = { "items$2", "items", "scores", "log" },
  procedures = {},
  scripts = {
    function(self)
      compact(self)
      strided(self)
      finite_forms(self)
      split(self, "a,b,c", ",")
      warp_loop(self)
    end,
    { when = "broadcast", message = "Go", run = on_go },
  },
}
