local runtime = require("scratch")
local helpers = require("helpers")
local acos = helpers.acos
local asin = helpers.asin
local atan = helpers.atan
local contains = helpers.contains
local cos = helpers.cos
local eq = helpers.eq
local ge = helpers.ge
local gt = helpers.gt
local join = helpers.join
local le = helpers.le
local length = helpers.length
local letter_of = helpers.letter_of
local list_add = helpers.list_add
local list_contains = helpers.list_contains
local list_contents = helpers.list_contents
local list_delete = helpers.list_delete
local list_delete_all = helpers.list_delete_all
local list_index_of = helpers.list_index_of
local list_insert = helpers.list_insert
local list_item = helpers.list_item
local list_remove = helpers.list_remove
local list_set = helpers.list_set
local lt = helpers.lt
local mod = helpers.mod
local nan_zero = helpers.nan_zero
local neq = helpers.neq
local round = helpers.round
local sin = helpers.sin
local tan = helpers.tan
local to_number = helpers.to_number
local to_string = helpers.to_string
local truthy = helpers.truthy

local part_1 = require("sprites.Sprite1.part_1")
local procedures_1 = require("sprites.Sprite1.procedures_1")

local function finite_forms(self)
  local nums = self.lists.nums
  local words = self.lists.words
  local total = (nums[1] or 0) + ((nums[2] or 0) + 0)
  local label = (nums[math.floor(self.vars.out)] or "")
  local numeric = (tonumber(words[1] or "") or 0)
  local numeric_item = to_number((nums[math.floor(self.vars.out)] or ""))
  self.n.out = total ~= total and 0 or total
  self.vars.out = self.n.out
  if (nums[1] or 0) < (nums[2] or 0) then
    self.vars.out = total + numeric + numeric_item
  end
  if (nums[1] or 0) == 0 then
    self.vars.out = self.vars.out + 1
  end
  local scaled = (2 * (nums[1] or 0) - 1) * (nums[2] or 0)
  local rounded = math.floor((nums[1] or 0) + 0.5)
  self.vars.out = self.vars.out + scaled + rounded
  local items = self.lists.items
  local items_len = #items
  if items_len < 200000 then
    items[items_len + 1] = label
    items_len = items_len + 1
  end
  local stage = self.stage
  local stage_lists = stage.lists
  local scores = stage_lists["scores"]
  local _s = self.s
  local _sn = stage.n
  local _ss = stage.s
  local _vars_2 = self.vars
  local _n_2 = self.n
  local items_2 = self.lists.items
  local scratch_lists_2 = self.lists
  if stage:warp_tick() then
    stage:yield()
  end
  return scores, _s, _sn, _ss, _vars_2, _n_2, items_2, scratch_lists_2
end

local function helper_aliases(self)
  local flag = truthy(eq(1, 1)) and not neq(1, 2)
  local text = join(to_string(round(1.5)), letter_of(1, "abc"))
  local n = length(text) + (contains(text, "a") and 1 or 0)
  local cmp = (lt(1, 2) and 1 or 0) + (gt(2, 1) and 1 or 0) +
    (le(1, 1) and 1 or 0) + (ge(1, 1) and 1 or 0)
  local math_value = mod(5, 2) + sin(0) + cos(0) + tan(0) +
    asin(0) + acos(1) + atan(0)
  local list_value = list_index_of(self.lists.items, "a") +
    #list_contents(self.lists.items)
  list_add(self.lists.items, "z")
  list_insert(self.lists.items, 1, "y")
  list_remove(self.lists.items, 1)
  list_delete(self.lists.items, 1)
  self.vars.out = n + cmp + math_value + list_value + (flag and 1 or 0)
  return list_contains(self.lists.items, "a")
end

local function show_hide(self)
  self:show_variable("out")
  self:hide_variable("out")
  self:show_variable("score", "global")
  self:hide_variable("score", "global")
  self:show_list("items")
  self:hide_list("items")
  self:show_list("items", "global")
  self:hide_list("items", "global")
  self:switch_costume("2")
  self:switch_costume("costume1")
  self:switch_backdrop("3")
  self:switch_backdrop_and_wait("4")
end

local function warp_promoted(self)
  local x = self.vars_raw.out
  local x_num = self.n.out
  for i = 1, #self.lists.items do
    x = self.lists.items[i]
    x_num = x ~= x and 0 or x
    x = x_num + 1
    x_num = x
  end
  self.n.out = x_num
  self.vars.out = x
  local y = self.vars_raw.y
  local y_num = self.n.y
  for i = 1, 3 do
    y = i
    y_num = y
  end
  self.n.y = y_num
  self.vars.y = y
end

local function numeric_only_forms(self)
  local items = self.lists.items
  local empty = self.lists.empty
  local log = self.lists.log
  local _n = self.n
  local _vars = self.vars
  local stage = self.stage
  local _sn = stage.n
  local _svars = stage.vars
  _n.add = 5
  _n.i = _n.i + 1
  _n.score = _n.score + 1
  _n.read_local = _n.score
  _n.read_global = _svars.score
  _sn.i = _n.i
  _svars.i = _n.i
  _n.length = #"hello"
  _n.m13 = 10 ^ (2)
  _n.m4 = sin(30)
  _n.r1 = self:random("0.0", "1.0")
  _n.b_x = self:of("x position", "B")
  _n.t0 = self:timer()
  _n.mx = self:mouse_x()
  _n.loud0 = self:loudness()
  _n.days0 = self:days_since_2000()
  _n.year = self:current("YEAR")
  _n.vol = self.volume
  _n.sz = self.size
  _n.rx = self.x
  _n.dir = self.direction
  _n.bdnum = self.backdrop_number
  _n.cnum = self.costume_number
  _n.idx = list_index_of(items, "cc")
  _n.len = #items
  _n.empty_len = #empty
  _n.result = _n.score + _n.i
  _n.total = _n.score * 2
  _n.result = _n.result + _n.i
  _n.sum = 0
  _n.sum = _n.sum + _n.i
  _n.sum2 = 0
  _n.sum2 = _n.sum2 + _n.j
  _n.id = _n.id + 10
  _n.i = _n.i + -2
  _n.while_count = _n.while_count + 1
  _n.n = 2.1
  for i = 1, math.ceil(to_number(_n.n)) do
    _vars.j = i
    _n.sum2 = _n.sum2 + _n.j
  end
  if #log < 200000 then
    log[#log + 1] = _n.i
  end
  self.n.cnum = self.costume_number
  self.n.phase = 0
  self.n.coin = self:random(0, 1)
  self.n.hat_fired = 1
  self.n.in_proc = 1
  self.vars.text = self.vars.out .. "!"
  _n.x = nan_zero((self.lists.nums[1] or 0))
  local y = nan_zero(nan_zero((self.lists.nums[1] or 0)) * _n.x) +
    nan_zero(nan_zero((self.lists.nums[2] or 0)) * _n.score)
  local z = nan_zero(_n.score - _n.i) - 2
  local w = nan_zero(self.size - (100 + (self:touching("_mouse_") and 1 or 0) * 18)) / -5
  _vars.out = y + z + w
  local warp_count = _n.warp_count
  for _ = 1, 5 do
    warp_count = warp_count + 1
  end
  _n.warp_count = warp_count
  local depth = _n.depth
  depth = depth + 1
  _n.depth = depth
  depth = _n.depth
  return _vars.out
end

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
  finite_forms(self)
  helper_aliases(self)
  show_hide(self)
  warp_promoted(self)
  numeric_only_forms(self)
  self:bump(3)
  self:warp_bump()
end

return {
  name = "Sprite1",
  x = 0, y = 0, direction = 90, size = 100,
  visible = true,
  costumes = { "costume1" },
  sounds = {},
  numeric_only = {
    "add",
    "b_x",
    "bdnum",
    "cnum",
    "coin",
    "days0",
    "depth",
    "dir",
    "done",
    "empty_len",
    "hat_fired",
    "i",
    "id",
    "idx",
    "in_proc",
    "len",
    "length",
    "loud0",
    "m13",
    "m4",
    "mx",
    "n",
    "phase",
    "r1",
    "read_global",
    "read_local",
    "result",
    "rx",
    "score",
    "sum",
    "sum2",
    "sz",
    "t0",
    "total",
    "vol",
    "warp_count",
    "warp_depth",
    "while_count",
    "x",
    "year",
  },
  variables = {
    add = 0,
    b_x = 0,
    bdnum = 0,
    cnum = 0,
    coin = 0,
    days0 = 0,
    depth = 0,
    dir = 0,
    done = 0,
    empty_len = 0,
    hat_fired = 0,
    i = 0,
    id = 0,
    idx = 0,
    in_proc = 0,
    j = 0,
    len = 0,
    length = 0,
    loud0 = 0,
    m13 = 0,
    m4 = 0,
    mx = 0,
    n = 0,
    out = 0,
    phase = 0,
    r1 = 0,
    read_global = 0,
    read_local = 0,
    result = 0,
    rx = 0,
    score = 0,
    sum = 0,
    sum2 = 0,
    sz = 0,
    t0 = 0,
    text = "",
    total = 0,
    vol = 0,
    warp_count = 0,
    warp_depth = 0,
    while_count = 0,
    x = 0,
    ["x$2"] = 0,
    y = 0,
    year = 0,
  },
  variable_names = { ["x$2"] = "x" },
  variable_order = {
    "add",
    "b_x",
    "bdnum",
    "cnum",
    "coin",
    "days0",
    "depth",
    "dir",
    "done",
    "empty_len",
    "hat_fired",
    "i",
    "id",
    "idx",
    "in_proc",
    "j",
    "len",
    "length",
    "loud0",
    "m13",
    "m4",
    "mx",
    "n",
    "out",
    "phase",
    "r1",
    "read_global",
    "read_local",
    "result",
    "rx",
    "score",
    "sum",
    "sum2",
    "sz",
    "t0",
    "text",
    "total",
    "vol",
    "warp_count",
    "warp_depth",
    "while_count",
    "x",
    "x$2",
    "y",
    "year",
  },
  lists = {
    cleared = { "x" },
    empty = {},
    items = { "a", "b", "c" },
    ["items$2"] = {},
    log = {},
    nums = { 1, 2, 3 },
    out = {},
    verts = { "10", "20" },
    words = { "a", "b" },
  },
  list_names = { ["items$2"] = "items" },
  list_order = { "cleared", "empty", "items", "items$2", "log", "nums", "out", "verts", "words" },
  procedures = {
    get_vert_renamed = procedures_1.get_vert_renamed,
    double_meta = procedures_1.double_meta,
    bump = procedures_1.bump,
    warp_bump = procedures_1.warp_bump,
  },
  procedure_names = { get_vert_renamed = "get vert %s" },
  procedure_order = { "get_vert_renamed", "double_meta", "bump", "warp_bump" },
  procedure_meta = {
    double_meta = { proccode = "double %s", warp = true, stops = false },
    bump = { proccode = "bump %s", warp = false, stops = false },
    warp_bump = { proccode = "warp bump", warp = true, stops = false },
  },
  scripts = {
    when_green_flag,
  },
}
