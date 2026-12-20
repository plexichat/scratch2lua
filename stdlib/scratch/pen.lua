-- scratch.pen -- pen drawing helpers for Scratch target objects.
--
-- Every function takes the target as its first argument (the `self` a script
-- receives).  The target contract is deliberately small:
--
--   t:pen_down()            t:pen_up()
--   t:set_pen_size(n)       t:set_pen_color(color)
--   t:goto_xy(x, y)         -- or writable t.x / t.y properties
--
-- Methods may be stored on the target, on its metatable, or as plain
-- functions in the target table; the helpers always invoke them with the
-- target as the first argument.  If goto_xy is absent, positions are written
-- through t.x and t.y.
--
-- Helpers leave the pen up.  Filled shapes switch the pen to size 1 so their
-- scanlines meet, and text sets the pen size to one glyph pixel so strokes
-- fill their cells.  Colours are only changed when an optional colour argument
-- is supplied; otherwise the caller's current pen colour is used.
--
-- Coordinates are stage coordinates (x right, y up).  Text (x, y) is the top
-- of the first line's seven-row cell; align is "left", "center" or "right".

local font = require("scratch.font")

local pen = {}

local function target_call(t, name, ...)
  local fn = t[name]
  if fn == nil then
    error("scratch.pen: target has no '" .. name .. "' method", 3)
  end
  return fn(t, ...)
end

local function set_position(t, x, y)
  local goto_xy = t.goto_xy
  if goto_xy ~= nil then
    goto_xy(t, x, y)
  else
    t.x = x
    t.y = y
  end
end

local function set_color(t, color)
  if color ~= nil then
    target_call(t, "set_pen_color", color)
  end
end

local function set_size(t, size)
  if size ~= nil then
    if type(size) ~= "number" or size <= 0 then
      error("scratch.pen: pen size must be a positive number", 3)
    end
    target_call(t, "set_pen_size", size)
  end
end

-- Draw one segment from (x1,y1) to (x2,y2).  Pen up before moving to the
-- start so the travel move itself does not paint.
local function stroke(t, x1, y1, x2, y2)
  target_call(t, "pen_up")
  set_position(t, x1, y1)
  target_call(t, "pen_down")
  set_position(t, x2, y2)
  target_call(t, "pen_up")
end

local function valid_point(point)
  return type(point) == "table" and tonumber(point[1]) ~= nil
      and tonumber(point[2]) ~= nil
end

local function sorted_xs(points, y)
  local xs = {}
  local count = #points
  for i = 1, count do
    local a = points[i]
    local b = points[i % count + 1]
    local ax, ay = tonumber(a[1]), tonumber(a[2])
    local bx, by = tonumber(b[1]), tonumber(b[2])
    if (ay <= y and by > y) or (by <= y and ay > y) then
      xs[#xs + 1] = ax + (y - ay) * (bx - ax) / (by - ay)
    end
  end
  table.sort(xs)
  return xs
end

-- Even-odd scanline fill: one horizontal pen run per integer stage row.
-- This is what filled triangles, circles and polygons use.
local function fill_scanlines(t, points)
  local min_y, max_y
  for i = 1, #points do
    local y = tonumber(points[i][2])
    if min_y == nil or y < min_y then
      min_y = y
    end
    if max_y == nil or y > max_y then
      max_y = y
    end
  end
  if min_y == nil then
    return
  end
  set_size(t, 1)
  local first_y = math.ceil(min_y)
  local last_y = math.floor(max_y)
  for y = first_y, last_y do
    local xs = sorted_xs(points, y)
    for i = 1, #xs - 1, 2 do
      local x1 = xs[i]
      local x2 = xs[i + 1]
      if x1 == x2 then
        stroke(t, x1, y, x1, y)
      else
        stroke(t, x1, y, x2, y)
      end
    end
  end
end

local function outline(t, points)
  local count = #points
  if count == 0 then
    return
  elseif count == 1 then
    local x, y = tonumber(points[1][1]), tonumber(points[1][2])
    stroke(t, x, y, x, y)
    return
  end
  for i = 1, count do
    local a = points[i]
    local b = points[i % count + 1]
    stroke(t, tonumber(a[1]), tonumber(a[2]), tonumber(b[1]), tonumber(b[2]))
  end
end

function pen.set_style(t, size, color)
  set_color(t, color)
  set_size(t, size)
end

function pen.line(t, x1, y1, x2, y2, color)
  set_color(t, color)
  stroke(t, tonumber(x1), tonumber(y1), tonumber(x2), tonumber(y2))
end

function pen.triangle(t, x1, y1, x2, y2, x3, y3, filled, color)
  local points = {
    { tonumber(x1), tonumber(y1) },
    { tonumber(x2), tonumber(y2) },
    { tonumber(x3), tonumber(y3) },
  }
  set_color(t, color)
  if filled then
    fill_scanlines(t, points)
  end
  outline(t, points)
end

function pen.circle(t, cx, cy, r, filled, color)
  cx = tonumber(cx)
  cy = tonumber(cy)
  r = tonumber(r) or 0
  if r < 0 then
    r = -r
  end
  set_color(t, color)
  if r == 0 then
    stroke(t, cx, cy, cx, cy)
    return
  end

  if filled then
    set_size(t, 1)
    local first_y = math.ceil(cy - r)
    local last_y = math.floor(cy + r)
    for y = first_y, last_y do
      local dy = y - cy
      local inside = r * r - dy * dy
      if inside > 0 then
        local half = math.sqrt(inside)
        stroke(t, cx - half, y, cx + half, y)
      end
    end
  end

  local segments = math.floor(2 * math.pi * r / 2)
  if segments < 16 then
    segments = 16
  elseif segments > 512 then
    segments = 512
  end
  local step = 2 * math.pi / segments
  local previous_x = cx + r
  local previous_y = cy
  for i = 1, segments do
    local angle = i * step
    local x = cx + r * math.cos(angle)
    local y = cy + r * math.sin(angle)
    stroke(t, previous_x, previous_y, x, y)
    previous_x = x
    previous_y = y
  end
end

function pen.polygon(t, points, filled, color)
  if type(points) ~= "table" then
    error("scratch.pen.polygon: points must be a table of {x,y} pairs", 3)
  end
  local copy = {}
  for i = 1, #points do
    if not valid_point(points[i]) then
      error("scratch.pen.polygon: point " .. tostring(i)
          .. " is not an {x,y} pair", 3)
    end
    copy[#copy + 1] = { tonumber(points[i][1]), tonumber(points[i][2]) }
  end
  set_color(t, color)
  if filled and #copy >= 3 then
    fill_scanlines(t, copy)
  end
  outline(t, copy)
end

local function split_lines(text)
  local lines = {}
  local start = 1
  while true do
    local newline = string.find(text, "\n", start, true)
    if not newline then
      lines[#lines + 1] = string.sub(text, start)
      return lines
    end
    lines[#lines + 1] = string.sub(text, start, newline - 1)
    start = newline + 1
  end
end

local function measure_impl(text, size)
  text = tostring(text or "")
  size = tonumber(size) or font.height
  local scale = font.scale(size)
  local lines = split_lines(text)
  local width = 0
  for i = 1, #lines do
    local line_width = font.text_width(lines[i], size)
    if line_width > width then
      width = line_width
    end
  end
  local line_height = font.height * scale
  local line_gap = (font.height + 1) * scale
  local height = 0
  if #text > 0 then
    height = line_height + (#lines - 1) * line_gap
  end
  return {
    width = width,
    height = height,
    lines = #text > 0 and #lines or 0,
    scale = scale,
    line_height = line_height,
    line_gap = line_gap,
  }
end

-- Text metrics for layout: width (widest line), height, line count, scale,
-- per-line height and line gap.
function pen.measure(text, size)
  return measure_impl(text, size)
end

function pen.text_width(text, size)
  return measure_impl(text, size).width
end

-- Draw text with glyph-row runs as pen strokes.  size is the height of the
-- 7-row cell in stage units (minimum 7); align anchors each line horizontally.
function pen.text(t, text, x, y, size, align, color)
  text = tostring(text or "")
  if text == "" then
    return
  end
  x = tonumber(x) or 0
  y = tonumber(y) or 0
  size = tonumber(size) or font.height
  align = string.lower(tostring(align or "left"))
  if align ~= "center" and align ~= "right" then
    align = "left"
  end

  local scale = font.scale(size)
  set_color(t, color)
  set_size(t, scale)

  local line_gap = (font.height + 1) * scale
  local lines = split_lines(text)
  for line_index = 1, #lines do
    local line = lines[line_index]
    local line_width = font.text_width(line, size)
    local left = x
    if align == "center" then
      left = x - line_width / 2
    elseif align == "right" then
      left = x - line_width
    end
    local top = y - (line_index - 1) * line_gap
    for char_index = 1, #line do
      local ch = string.sub(line, char_index, char_index)
      local glyph_x = left + (char_index - 1) * font.advance * scale
      for col = 1, font.width do
        local runs = font.column_runs(ch, col)
        local stroke_x = glyph_x + (col - 0.5) * scale
        for r = 1, #runs do
          local first_row = runs[r][1]
          local last_row = runs[r][2]
          -- Inset by the pen cap radius so the capsule covers exactly the
          -- glyph rows: a one-row run becomes a dot rather than a 2*scale bar.
          local y1 = top - (first_row - 1) * scale - scale / 2
          local y2 = top - last_row * scale + scale / 2
          stroke(t, stroke_x, y1, stroke_x, y2)
        end
      end
    end
  end
end

return pen
