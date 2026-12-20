-- Tiny test harness and fake target objects for tests/stdlib_ext.

local h = {
  passed = 0,
  failed = 0,
  failures = {},
  current = "tests",
}

function h.group(name)
  h.current = name
end

local function deep_equal(a, b)
  if a == b then
    return true
  end
  if type(a) ~= "table" or type(b) ~= "table" then
    return false
  end
  for key, value in pairs(a) do
    if not deep_equal(value, b[key]) then
      return false
    end
  end
  for key in pairs(b) do
    if a[key] == nil then
      return false
    end
  end
  return true
end

h.deep_equal = deep_equal

function h.ok(value, message)
  if value then
    h.passed = h.passed + 1
    return true
  end
  h.failed = h.failed + 1
  h.failures[#h.failures + 1] = h.current .. ": " .. (message or "assertion failed")
  return false
end

function h.eq(actual, expected, message)
  local equal = deep_equal(actual, expected)
  if not equal then
    h.failures[#h.failures + 1] = h.current .. ": "
        .. (message or "values differ") .. " (actual="
        .. tostring(actual) .. ", expected=" .. tostring(expected) .. ")"
  end
  return h.ok(equal, message)
end

function h.near(actual, expected, tolerance, message)
  tolerance = tolerance or 0.000001
  local ok = type(actual) == "number"
      and math.abs(actual - expected) <= tolerance
  if not ok then
    h.failures[#h.failures + 1] = h.current .. ": "
        .. (message or "values differ") .. " (actual=" .. tostring(actual)
        .. ", expected=" .. tostring(expected) .. " +/- "
        .. tostring(tolerance) .. ")"
  end
  return h.ok(ok, message)
end

function h.contains(haystack, needle, message)
  local ok = type(haystack) == "string"
      and string.find(haystack, needle, 1, true) ~= nil
  if not ok then
    h.failures[#h.failures + 1] = h.current .. ": "
        .. (message or "missing substring") .. " (text="
        .. tostring(haystack) .. ", needle=" .. tostring(needle) .. ")"
  end
  return h.ok(ok, message)
end

function h.fails(fn, message)
  local ok = pcall(fn)
  if ok then
    h.failures[#h.failures + 1] = h.current .. ": "
        .. (message or "expected an error")
  end
  return h.ok(not ok, message)
end

function h.finish()
  if h.failed > 0 then
    io.write("\nFAILURES\n")
    for _, failure in ipairs(h.failures) do
      io.write("  - " .. failure .. "\n")
    end
  end
  io.write(string.format("\n%d passed, %d failed\n", h.passed, h.failed))
  if h.failed > 0 then
    os.exit(1)
  end
end

-- Fake target objects --------------------------------------------------------

local function record(t, x, y)
  if t.down then
    t.segments[#t.segments + 1] = {
      x1 = t.x,
      y1 = t.y,
      x2 = x,
      y2 = y,
      size = t.pen_size,
      color = t.color,
    }
  end
end

local function install_methods(t)
  t.pen_down = function(self)
    self.down = true
    self.pen_down_calls = self.pen_down_calls + 1
  end
  t.pen_up = function(self)
    self.down = false
    self.pen_up_calls = self.pen_up_calls + 1
  end
  t.set_pen_size = function(self, size)
    self.pen_size = size
    self.pen_size_calls = self.pen_size_calls + 1
  end
  t.set_pen_color = function(self, color)
    self.color = color
    self.pen_color_calls = self.pen_color_calls + 1
  end
  t.goto_xy = function(self, x, y)
    record(self, x, y)
    self.x = x
    self.y = y
    self.moves = self.moves + 1
  end
end

-- A target whose methods are ordinary Lua functions taking the target first
-- (the older functional shape as well as normal colon calls).
function h.fake_target()
  local t = {
    x = 0, y = 0, down = false,
    segments = {}, moves = 0,
    pen_down_calls = 0, pen_up_calls = 0,
    pen_size_calls = 0, pen_color_calls = 0,
    pen_size = nil, color = nil,
  }
  install_methods(t)
  return t
end

-- A target that finds its methods through a metatable.
function h.class_target()
  local methods = {}
  local t = {
    x = 0, y = 0, down = false,
    segments = {}, moves = 0,
    pen_down_calls = 0, pen_up_calls = 0,
    pen_size_calls = 0, pen_color_calls = 0,
    pen_size = nil, color = nil,
  }
  function methods.pen_down(self)
    self.down = true
    self.pen_down_calls = self.pen_down_calls + 1
  end
  function methods.pen_up(self)
    self.down = false
    self.pen_up_calls = self.pen_up_calls + 1
  end
  function methods.set_pen_size(self, size)
    self.pen_size = size
    self.pen_size_calls = self.pen_size_calls + 1
  end
  function methods.set_pen_color(self, color)
    self.color = color
    self.pen_color_calls = self.pen_color_calls + 1
  end
  function methods.goto_xy(self, x, y)
    record(self, x, y)
    self.x = x
    self.y = y
    self.moves = self.moves + 1
  end
  return setmetatable(t, { __index = methods })
end

-- A target with no goto_xy; positions are plain x/y properties behind a
-- metatable so this fake can still observe the painted segments.
function h.property_target()
  local state = {
    x = 0, y = 0, down = false,
    segments = {}, moves = 0,
    pen_size = nil, color = nil,
  }
  local methods = {}
  function methods.pen_down(self)
    self.down = true
  end
  function methods.pen_up(self)
    self.down = false
  end
  function methods.set_pen_size(self, size)
    self.pen_size = size
  end
  function methods.set_pen_color(self, color)
    self.color = color
  end
  local t = {}
  setmetatable(t, {
    __index = function(_, key)
      if key == "x" or key == "y" or key == "down" or key == "segments"
          or key == "pen_size" or key == "color" then
        return state[key]
      end
      return methods[key]
    end,
    __newindex = function(_, key, value)
      if key == "x" then
        if state.down then
          state.segments[#state.segments + 1] = {
            x1 = state.x, y1 = state.y, x2 = value, y2 = state.y,
            size = state.pen_size, color = state.color,
          }
        end
        state.x = value
        state.moves = state.moves + 1
      elseif key == "y" then
        if state.down then
          state.segments[#state.segments + 1] = {
            x1 = state.x, y1 = state.y, x2 = state.x, y2 = value,
            size = state.pen_size, color = state.color,
          }
        end
        state.y = value
        state.moves = state.moves + 1
      else
        state[key] = value
      end
    end,
  })
  return t
end

function h.horizontal(segments)
  local result = {}
  for _, segment in ipairs(segments) do
    if segment.y1 == segment.y2 then
      result[#result + 1] = segment
    end
  end
  return result
end

return h
