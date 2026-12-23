local runtime = require("scratch")
local helpers = require("helpers")
local to_number = helpers.to_number
local join = helpers.join
local list_item = helpers.list_item
local list_set = helpers.list_set
local list_delete_all = helpers.list_delete_all

local part_1 = require("sprites.Sprite1.part_1")
local procedures_1 = require("sprites.Sprite1.procedures_1")

local function when_green_flag(self)
  local items = self.lists.items
  local out = self.lists.out
  local stage = self.stage
  local first = 1
  local count = math.floor((#items - first) / 10 + 0.5)
  for k = 0, count - 1 do
    local i = first + k * 10
    out[#out + 1] = join(list_item(items, i), part_1.value)
  end
  local write = 1
  for read = 1, #items do
    local item = items[read] or ""
    if item ~= "drop" then
      list_set(items, write, item)
      write = write + 1
    end
  end
  for i = #items, write, -1 do
    items[i] = nil
  end
  for i = #items, write, -1 do
    table.remove(items)
  end
  local line = "a,b,c"
  local delimiter = ","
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
  for _ = 1, 3 do
    if self:warp_tick() then
      self:yield()
    end
  end
  if stage:warp_tick() then
    stage:yield()
  end
  self.vars["x$2"] = self.vars["x$2"] + 1
  self.vars.out = to_number(self:get_vert_renamed(2)) + to_number(self:double_meta(5))
  list_delete_all(self.lists.cleared)
end

return {
  name = "Sprite1",
  x = 0, y = 0, direction = 90, size = 100,
  visible = true,
  costumes = { "costume1" },
  sounds = {},
  variables = { out = 0, ["x$2"] = 0, x = 0 },
  variable_names = { ["x$2"] = "x" },
  variable_order = { "x$2", "x", "out" },
  lists = {
    items = { "a", "b", "c" },
    out = {},
    verts = { "10", "20" },
    cleared = { "x" },
    ["items$2"] = {},
  },
  list_names = { ["items$2"] = "items" },
  list_order = { "items$2", "items", "out", "verts", "cleared" },
  procedures = {
    get_vert_renamed = procedures_1.get_vert_renamed,
    double_meta = procedures_1.double_meta,
  },
  procedure_names = { get_vert_renamed = "get vert %s" },
  procedure_order = { "get_vert_renamed", "double_meta" },
  procedure_meta = {
    double_meta = { proccode = "double %s", warp = true },
  },
  scripts = {
    when_green_flag,
  },
}
