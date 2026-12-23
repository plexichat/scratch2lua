-- Local helper functions standing for Scratch reporters and list actions.
local function to_number(v) return v + 0 end
local function to_string(v) return tostring(v) end
local function join(a, b) return tostring(a) .. tostring(b) end
local function letter_of(i, s) return string.sub(s, i, i) end
local function length(s) return #s end
local function contains(s, sub) return string.find(s, sub, 1, true) ~= nil end
local function lt(a, b) return a < b end
local function gt(a, b) return a > b end
local function eq(a, b) return a == b end
local function le(a, b) return a <= b end
local function ge(a, b) return a >= b end
local function neq(a, b) return a ~= b end
local function truthy(v) return v ~= 0 and v ~= "" end
local function sin(x) return math.sin(math.rad(x)) end
local function cos(x) return math.cos(math.rad(x)) end
local function tan(x) return math.tan(math.rad(x)) end
local function asin(x) return math.deg(math.asin(x)) end
local function acos(x) return math.deg(math.acos(x)) end
local function atan(x) return math.deg(math.atan(x)) end
local function random(a, b) return a end
local function round(x) return math.floor(x + 0.5) end
local function list_item(list, i) return list[i] end
local function list_length(list) return #list end
local function list_contains(list, item) return false end
local function list_index_of(list, item) return 1 end
local function list_contents(list) return table.concat(list, " ") end
local function list_set(list, i, v) list[i] = v end
local function list_add(list, item) list[#list + 1] = item end
local function list_delete(list, i) table.remove(list, i) end
local function list_insert(list, i, item) table.insert(list, i, item) end
local function list_remove(list, i) table.remove(list, i) end
local function list_replace(list, i, v) list[i] = v end
local function list_delete_all(list) for i = #list, 1, -1 do list[i] = nil end end

return {
  name = "idiomatic helpers",
  stage = {},
  sprites = {
    {
      name = "Helper",
      variables = {
        num = 0, str = "", joined = "", letter = "", len = 0, has = false,
        cmp = 0, truthy_ok = 0, falsy_ok = 0, sin30 = 0, cos60 = 0, asin1 = 0,
        rand = 0, rnd = 0, item = 0, llen = 0, lhas = false, idx = 0, contents = "",
        flag = 1, blank = "",
      },
      lists = {
        items = { 1, 2, 3 },
        other = { 5, 6 },
      },
      scripts = {
        function(self)
          self.vars.num = to_number("12") + 1
          self.vars.str = to_string(42)
          self.vars.joined = join("a", "b")
          self.vars.letter = letter_of(2, "hello")
          self.vars.len = length("hello")
          self.vars.has = contains("hello", "ell")
          if lt(1, 2) and gt(2, 1) and eq(2, 2) and le(2, 2) and ge(2, 2) and neq(1, 2) then
            self.vars.cmp = 1
          end
          if truthy(self.vars.flag) and not truthy(self.vars.blank) then
            self.vars.truthy_ok = 1
          end
          if not truthy(0) then self.vars.falsy_ok = 1 end
          self.vars.sin30 = sin(30)
          self.vars.cos60 = cos(60)
          self.vars.asin1 = asin(1)
          self.vars.rand = random(2, 2)
          self.vars.rnd = round(2.6)
          list_add(self.lists.items, 4)
          list_insert(self.lists.items, 1, 0)
          list_set(self.lists.items, 2, 9)
          list_remove(self.lists.items, 3)
          list_replace(self.lists.items, 4, 8)
          list_delete(self.lists.items, 1)
          self.vars.item = list_item(self.lists.items, 1)
          self.vars.llen = list_length(self.lists.items)
          self.vars.lhas = list_contains(self.lists.items, 3)
          self.vars.idx = list_index_of(self.lists.items, 3)
          self.vars.contents = list_contents(self.lists.items)
          list_delete_all(self.lists.other)
        end,
      },
    },
  },
}
