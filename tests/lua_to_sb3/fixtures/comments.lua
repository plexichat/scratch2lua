-- Helper procedure comment.
local function helper(self)
  -- Before the assignment.
  self.vars.x = 1
end

return {
  name = "comments",
  fps = 30,
  stage = {},
  sprites = {
    {
      name = "Commenter",
      x = 0, y = 0, direction = 90, size = 100,
      visible = true,
      costumes = { "costume1" },
      variables = { x = 0 },
      lists = {},
      procedures = {
        helper = {
          proccode = "helper",
          params = {},
          warp = true,
          body = helper,
        },
      },
      scripts = {
        function(self)
          -- Before the call.
          self:helper()
        end,
      },
    },
  },
}

-- Top-level workspace comment.
