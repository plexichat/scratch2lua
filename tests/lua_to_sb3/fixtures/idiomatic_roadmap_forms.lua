-- Readability roadmap forms that stay ordinary Lua: strided loops, list
-- compaction, batch cap checks, constant folding and empty branches.
local function load_strided(self)
  local f = self.lists.f
  local first = 1
  local last = #f
  if last <= #f then
    local count = math.floor((last - first) / 10 + 0.5)
    for k = 0, count - 1 do
      local i = first + k * 10
      local a, b, c = f[i + 1], f[i + 4], f[i + 7]
      self.lists.out[#self.lists.out + 1] = a .. b .. c .. f[i + 3] .. f[i + 6] .. f[i + 9]
    end
  end
end

local function empty_proc(self)
end

return {
  name = "idiomatic roadmap forms",
  fps = 30,
  stage = {},
  sprites = {
    {
      name = "Roadmap",
      x = 0, y = 0, direction = 90, size = 100,
      visible = true,
      costumes = { "costume1" },
      variables = { num = 5, flag = 1, else_hit = 0 },
      lists = {
        f = {
          "a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9", "a10",
          "b1", "b2", "b3", "b4", "b5", "b6", "b7", "b8", "b9", "b10",
        },
        out = {},
        items = { "keep", "drop", "keep2", "drop", "keep3" },
      },
      procedures = {
        load_strided = {
          proccode = "load strided",
          params = {},
          warp = true,
          body = load_strided,
        },
        empty_proc = {
          proccode = "empty proc",
          params = {},
          warp = true,
          body = empty_proc,
        },
      },
      scripts = {
        function(self)
          self:load_strided()
          self:empty_proc()
          local items = self.lists.items
          local write = 1
          for read = 1, #items do
            local item = items[read] or ""
            if item ~= "drop" then
              items[write] = item
              write = write + 1
            end
          end
          for i = #items, write, -1 do
            table.remove(items)
          end
          if self.vars.flag == 1 then
          else
            self.vars.else_hit = 1
          end
          if #self.lists.out < 200000 then
            self.lists.out[#self.lists.out + 1] = "cap"
          end
          local list_len = #self.lists.out
          if list_len < 200000 then
            self.lists.out[list_len + 1] = "cap2"
            list_len = list_len + 1
          end
          local x = 1 * self.vars.num
          self.vars.num = math.ceil(#self.lists.f) + x
        end,
      },
    },
  },
}
