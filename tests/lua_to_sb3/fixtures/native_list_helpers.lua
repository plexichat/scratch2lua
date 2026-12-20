local scratch = require("scratch")
local ZERO = "0"

return scratch.project{
  name = "native list helpers",
  stage = {
    lists = { Data = { "1", "0", "2" } },
  },
  sprites = {
    {
      name = "Checker",
      variables = { found = 0, length = 0, first = "", combined = "", at = 0 },
      procedures = {
        check = {
          proccode = "check",
          params = {},
          body = function(self)
            if not scratch.list_contains(scratch.stage.lists.Data, ZERO) then
              self.vars.found = -1
            else
              self.vars.found = 1
            end
            self.vars.length = scratch.list_length(scratch.stage.lists.Data)
            self.vars.first = scratch.list_item(scratch.stage.lists.Data, 1)
            self.vars.combined = scratch.list_contents(scratch.stage.lists.Data)
            self.vars.at = scratch.list_index_of(scratch.stage.lists.Data, ZERO)
            scratch.list_set(scratch.stage.lists.Data, 3, "9")
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          self:check()
        end),
      },
    },
  },
}
