-- New emitter forms: counted strided loops with the post-loop counter update,
-- capped string splitter loops with accumulator and loop-variable updates, and
-- finiteness/nonnegative list reads and appends.
local function to_string(value)
  return tostring(value)
end

local function strided(self)
  local items = self.lists.items
  local _vars = self.vars
  local _n = self.n
  _vars.i = "0"
  local count = math.floor(#items / 2 + 0.5)
  for k = 0, count - 1 do
    local i = _n.i + k * 2
    _vars.total = _vars.total + (tonumber(items[i]) or 0)
  end
  if count > 0 then
    _vars.i = _n.i + count * 2
  end
end

local function split(self, line, delimiter)
  local _vars = self.vars
  local split_line = self.lists["split line"]
  for i = #split_line, 1, -1 do split_line[i] = nil end
  local line_text = to_string(line)
  local start = 1
  while true do
    local p = string.find(line_text, delimiter, start, true)
    if not p then break end
    if #split_line < 200000 then split_line[#split_line + 1] = string.sub(line_text, start, p - 1) end
    start = p + #delimiter
  end
  if #split_line < 200000 then split_line[#split_line + 1] = string.sub(line_text, start) end
  _vars.substr = string.sub(line_text, start)
  if #line_text >= 1 then _vars["char i"] = #line_text end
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
end

return {
  name = "idiomatic emitter forms",
  fps = 30,
  stage = {},
  sprites = {
    {
      name = "Forms",
      x = 0, y = 0, direction = 90, size = 100,
      visible = true,
      costumes = { "costume1" },
      variables = {
        i = 0, total = 0, substr = "", ["char i"] = 0, score = 0,
      },
      lists = {
        items = { "10", "20", "30", "40" },
        ["split line"] = {},
      },
      procedures = {
        strided = { proccode = "strided", params = {}, warp = true, body = strided },
        split = {
          proccode = "split %s %s",
          params = {
            { name = "line", type = "string", default = "" },
            { name = "delimiter", type = "string", default = "" },
          },
          warp = true,
          body = split,
        },
        finite_forms = { proccode = "finite forms", params = {}, warp = true, body = finite_forms },
      },
      scripts = {
        function(self)
          self:strided()
          self:split("a,b,,c", ",")
          self:finite_forms()
        end,
      },
    },
  },
}
