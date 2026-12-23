-- Compaction truncation loop with a dynamic limit, list-to-list assignment,
-- and reversed append index (1 + #list).
local function compact(self)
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
    items[i] = nil
  end
  local kept = {}
  kept[1 + #kept] = "x"
  kept[1 + #kept] = "y"
  self.lists.items = kept
  self.lists.copy = kept
end

return {
  name = "truncation loop and list assignment",
  fps = 30,
  stage = {},
  sprites = {
    {
      name = "Trunc",
      x = 0, y = 0, direction = 90, size = 100,
      visible = true,
      costumes = { "costume1" },
      variables = { count = 0 },
      lists = {
        items = { "keep", "drop", "keep2", "drop", "keep3" },
        copy = {},
      },
      procedures = {
        compact = {
          proccode = "compact",
          params = {},
          warp = true,
          body = compact,
        },
      },
      scripts = {
        function(self)
          self:compact()
          self.vars.count = #self.lists.items
        end,
      },
    },
  },
}
