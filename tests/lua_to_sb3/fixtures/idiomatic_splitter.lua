-- String splitter idiom: string.find with plain search and string.sub with
-- differing or omitted bounds, including negative indices.
local function split(self, line, delimiter)
  local out = self.lists.out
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

local function edges(self)
  self.vars.edge1 = string.sub("abcdef", 4, 2)
  self.vars.edge2 = string.sub("abcdef", -2)
  self.vars.edge3 = string.sub("abcdef", 2, -2)
  self.vars.edge4 = tostring(string.find("abc", "z", 1, true))
  self.vars.edge5 = string.find("abc", "b", 1, true)
end

return {
  name = "idiomatic splitter",
  fps = 30,
  stage = {},
  sprites = {
    {
      name = "Splitter",
      x = 0, y = 0, direction = 90, size = 100,
      visible = true,
      costumes = { "costume1" },
      variables = { edge1 = "", edge2 = "", edge3 = "", edge4 = "", edge5 = 0 },
      lists = { out = {} },
      procedures = {
        split = {
          proccode = "split %s %s",
          params = {
            { name = "line", type = "string", default = "" },
            { name = "delimiter", type = "string", default = "" },
          },
          warp = true,
          body = split,
        },
        edges = {
          proccode = "edges",
          params = {},
          warp = true,
          body = edges,
        },
      },
      scripts = {
        function(self)
          self:split("a,b,,c", ",")
          self:edges()
        end,
      },
    },
  },
}
