-- Loop-local promotion forms: vars_raw/n shadow reads and writes, NaN guards,
-- promoted for-each counters, and promoted globals.
local function promoted(self)
  local raw = self.vars_raw.x
  local raw_num = self.n.x
  local total = self.vars_raw.y
  local total_num = self.n.y
  local items = self.lists.items
  for i = 1, #items do
    raw = i
    raw_num = raw ~= raw and 0 or raw
    total = total + raw_num
    total_num = total ~= total and 0 or total
  end
  self.n.x = raw_num
  self.vars.x = raw
  self.n.y = total_num
  self.vars.y = total
  local raw2 = self.vars_raw["char i"]
  local raw2_num = self.n["char i"]
  for i = 1, #items do
    raw2 = items[i]
    raw2_num = raw2 ~= raw2 and 0 or raw2
  end
  self.n["char i"] = raw2_num
  self.vars["char i"] = raw2
  local ro = self.vars_raw.ro
  local ro_num = self.n.ro
  self.vars.seen = ro_num + ro
end

local function promoted_global(self)
  local raw = stage.vars_raw.gx
  local raw_num = stage.n.gx
  local total = stage.vars_raw.gy
  local total_num = stage.n.gy
  local gl = stage.lists.gl
  for i = 1, #gl do
    raw = i
    raw_num = raw ~= raw and 0 or raw
    total = total + raw_num
    total_num = total ~= total and 0 or total
  end
  stage.n.gx = raw_num
  stage.vars.gx = raw
  stage.n.gy = total_num
  stage.vars.gy = total
end

return {
  name = "promoted locals",
  fps = 30,
  stage = {
    variables = { gx = 0, gy = 0 },
    lists = { gl = { 10, 20, 30 } },
  },
  sprites = {
    {
      name = "Promoted",
      x = 0, y = 0, direction = 90, size = 100,
      visible = true,
      costumes = { "costume1" },
      variables = { x = 0, y = 0, ro = 7, seen = 0, ["char i"] = 0 },
      lists = { items = { 10, 20, 30 } },
      procedures = {
        promoted = { proccode = "promoted", params = {}, warp = true, body = promoted },
        promoted_global = { proccode = "promoted global", params = {}, warp = true, body = promoted_global },
      },
      scripts = {
        function(self)
          self:promoted()
          self:promoted_global()
        end,
      },
    },
  },
}
