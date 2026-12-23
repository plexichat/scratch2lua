-- Native list forms emitted by the readability pass: guarded table.remove,
-- floored list reads with an empty fallback, and reverse delete-all loops.
return {
  name = "idiomatic native list forms",
  fps = 30,
  stage = {},
  sprites = {
    {
      name = "Lists",
      x = 0, y = 0, direction = 90, size = 100,
      visible = true,
      costumes = { "costume1" },
      variables = {
        idx = 0, item = "", out_of_range = "", removed = 0,
        len = 0, joined = "", trig = 0,
      },
      lists = {
        items = { "a", "b", "c", "d" },
        cleared = { "x", "y", "z" },
      },
      scripts = {
        function(self)
          local items = self.lists.items
          self.vars.idx = 2.7
          local idx = self.vars.idx
          self.vars.item = items[math.floor(idx)] or ""
          self.vars.out_of_range = items[math.floor(9)] or ""
          self.vars.idx = 2
          local remove_idx = self.vars.idx
          if remove_idx >= 1 and remove_idx <= #items then
            table.remove(items, remove_idx)
          end
          self.vars.idx = 9
          local bad_idx = self.vars.idx
          if bad_idx >= 1 and bad_idx <= #items then
            table.remove(items, bad_idx)
          end
          self.vars.removed = #items
          local cleared = self.lists.cleared
          for i = #cleared, 1, -1 do
            cleared[i] = nil
          end
          self.vars.len = #cleared
          self.vars.joined = "a" .. "b"
          self.vars.trig = math.cos(math.rad(60))
        end,
      },
    },
  },
}
