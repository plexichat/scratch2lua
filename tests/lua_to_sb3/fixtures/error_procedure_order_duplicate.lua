return {
  name = "error procedure order duplicate",
  stage = {},
  sprites = {
    {
      name = "ProcOrder",
      procedure_order = { "real", "real" },
      procedures = {
        real = {
          proccode = "real",
          params = {},
          warp = true,
          body = function(self)
          end,
        },
      },
      scripts = {},
    },
  },
}
