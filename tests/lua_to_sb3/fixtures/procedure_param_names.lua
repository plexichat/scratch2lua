local function echo_self(self, self_2)
  self.vars.out = self_2
end

local function echo_stage(self, stage_2)
  self.vars.out2 = stage_2
end

return {
  name = "procedure param names",
  fps = 30,
  stage = {},
  sprites = {
    {
      name = "ParamNames",
      x = 0, y = 0, direction = 90, size = 100,
      visible = true,
      costumes = { "costume1" },
      variables = { out = "", out2 = "" },
      procedures = {
        echo_self = {
          proccode = "echo self %s",
          params = { { name = "self", type = "string", default = "" } },
          body = echo_self,
        },
        echo_stage = {
          proccode = "echo stage %s",
          params = { { name = "stage", type = "string", default = "" } },
          body = echo_stage,
        },
      },
      scripts = {
        function(self)
          self:echo_self("hi")
          self:echo_stage("there")
        end,
      },
    },
  },
}
