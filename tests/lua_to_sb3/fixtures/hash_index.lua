-- Hash-index tables: dynamic string keys and sparse numeric keys lower to
-- hidden key/value lists instead of out-of-range list replacement.
local function cache(self, key, value)
  local seen = {}
  seen[key] = value
  local got = seen[key] or 0
  local missing = seen["nope"] or 0
  if seen["nope"] == nil then
    self.vars.flag = 1
  end
  self.vars.out = got + missing
end

local function sparse(self)
  local seen = {}
  seen[5] = 7
  seen[2] = 3
  self.vars.sparse = (seen[5] or 0) + (seen[2] or 0) + (seen[3] or 0)
end

return {
  name = "hash index tables",
  fps = 30,
  stage = {},
  sprites = {
    {
      name = "Hash",
      x = 0, y = 0, direction = 90, size = 100,
      visible = true,
      costumes = { "costume1" },
      variables = { out = 0, flag = 0, sparse = 0 },
      lists = {},
      procedures = {
        cache = {
          proccode = "cache %s %s",
          params = {
            { name = "key", type = "string", default = "" },
            { name = "value", type = "number", default = "" },
          },
          warp = true,
          body = cache,
        },
        sparse = {
          proccode = "sparse",
          params = {},
          warp = true,
          body = sparse,
        },
      },
      scripts = {
        function(self)
          self:cache("alpha", 7)
          self:cache("beta", 9)
          self:sparse()
        end,
      },
    },
  },
}
