-- scratch.svg_hit -- SVG alpha hit testing for click picking.

local svg = {}
local svg_size = require("scratch.svg").size
local runtime_state = require("scratch.runtime.state")
local decode_slice = runtime_state.decode_slice
local os_clock = runtime_state.os_clock

-- Alpha hit testing ---------------------------------------------------------
--
-- Scratch's renderer picks sprites by alpha-testing the silhouette at the
-- clicked point.  The parser below flattens the common SVG shape elements
-- (paths, rects, circles, ellipses, polygons, polylines and lines) into
-- transformed polygons so click_target can test a point without rasterising
-- the whole costume.  Unsupported elements are ignored; callers fall back to
-- bounds when no shapes were found.

local function parse_attrs(text)
  local attrs = {}
  for name, value in string.gmatch(text, '([%w_:%-]+)%s*=%s*"([^"]*)"') do
    attrs[name] = value
  end
  for name, value in string.gmatch(text, "([%w_:%-]+)%s*=%s*'([^']*)'") do
    if attrs[name] == nil then
      attrs[name] = value
    end
  end
  return attrs
end

local function parse_length(value)
  if value == nil then
    return nil
  end
  local number = string.match(value, "^%s*([%-%+]?[%d%.]+)")
  if number == nil then
    return nil
  end
  return tonumber(number)
end

local function parse_numbers(text)
  local numbers = {}
  for number in string.gmatch(text or "", "[%-%+]?%d*%.?%d+") do
    numbers[#numbers + 1] = tonumber(number)
  end
  return numbers
end

local function mat_mul(m, n)
  return {
    m[1] * n[1] + m[3] * n[2],
    m[2] * n[1] + m[4] * n[2],
    m[1] * n[3] + m[3] * n[4],
    m[2] * n[3] + m[4] * n[4],
    m[1] * n[5] + m[3] * n[6] + m[5],
    m[2] * n[5] + m[4] * n[6] + m[6],
  }
end

local function parse_transform(text)
  local matrix = { 1, 0, 0, 1, 0, 0 }
  if text == nil then
    return matrix
  end
  for name, args in string.gmatch(text, "([%a]+)%s*%(([^)]*)%)") do
    local numbers = parse_numbers(args)
    local a, b, c, d, e, f = 1, 0, 0, 1, 0, 0
    if name == "translate" then
      e = numbers[1] or 0
      f = numbers[2] or 0
    elseif name == "scale" then
      a = numbers[1] or 1
      d = numbers[2] or a
    elseif name == "rotate" then
      local angle = (numbers[1] or 0) * math.pi / 180
      local cos, sin = math.cos(angle), math.sin(angle)
      a, b, c, d = cos, sin, -sin, cos
      if numbers[2] ~= nil then
        local cx, cy = numbers[2], numbers[3] or 0
        local rotated = { a, b, c, d, 0, 0 }
        local moved = mat_mul(mat_mul({ 1, 0, 0, 1, cx, cy }, rotated),
          { 1, 0, 0, 1, -cx, -cy })
        a, b, c, d, e, f = moved[1], moved[2], moved[3], moved[4], moved[5], moved[6]
      end
    elseif name == "matrix" then
      a = numbers[1] or 1
      b = numbers[2] or 0
      c = numbers[3] or 0
      d = numbers[4] or 1
      e = numbers[5] or 0
      f = numbers[6] or 0
    elseif name == "skewX" then
      c = math.tan((numbers[1] or 0) * math.pi / 180)
    elseif name == "skewY" then
      b = math.tan((numbers[1] or 0) * math.pi / 180)
    end
    matrix = mat_mul(matrix, { a, b, c, d, e, f })
  end
  return matrix
end

local function new_state()
  return {
    transform = { 1, 0, 0, 1, 0, 0 },
    fill = true,
    stroke = false,
    stroke_width = 1,
    fill_rule = "nonzero",
    opacity = 1,
    fill_opacity = 1,
    stroke_opacity = 1,
    hidden = false,
  }
end

local function copy_state(state)
  return {
    transform = state.transform,
    fill = state.fill,
    stroke = state.stroke,
    stroke_width = state.stroke_width,
    fill_rule = state.fill_rule,
    opacity = state.opacity,
    fill_opacity = state.fill_opacity,
    stroke_opacity = state.stroke_opacity,
    hidden = state.hidden,
  }
end

local function apply_attrs(state, attrs)
  local result = copy_state(state)
  if attrs.transform ~= nil then
    result.transform = mat_mul(result.transform, parse_transform(attrs.transform))
  end
  if attrs.style ~= nil then
    for declaration in string.gmatch(attrs.style, "[^;]+") do
      local name, value = string.match(declaration, "^%s*([%w%-]+)%s*:%s*(.-)%s*$")
      if name ~= nil then
        attrs[name] = value
      end
    end
  end
  if attrs.fill ~= nil then
    local value = string.lower(attrs.fill)
    result.fill = value ~= "none" and value ~= "transparent"
  end
  if attrs.stroke ~= nil then
    local value = string.lower(attrs.stroke)
    result.stroke = value ~= "none" and value ~= "transparent"
  end
  if attrs["stroke-width"] ~= nil then
    local width = parse_length(attrs["stroke-width"])
    if width ~= nil then
      result.stroke_width = width
    end
  end
  if attrs["fill-rule"] ~= nil then
    if string.lower(attrs["fill-rule"]) == "evenodd" then
      result.fill_rule = "evenodd"
    else
      result.fill_rule = "nonzero"
    end
  end
  if attrs.opacity ~= nil then
    local value = tonumber(attrs.opacity)
    if value ~= nil then
      result.opacity = result.opacity * value
    end
  end
  if attrs["fill-opacity"] ~= nil then
    local value = tonumber(attrs["fill-opacity"])
    if value ~= nil then
      result.fill_opacity = result.fill_opacity * value
    end
  end
  if attrs["stroke-opacity"] ~= nil then
    local value = tonumber(attrs["stroke-opacity"])
    if value ~= nil then
      result.stroke_opacity = result.stroke_opacity * value
    end
  end
  if attrs.display ~= nil and string.lower(attrs.display) == "none" then
    result.hidden = true
  end
  if attrs.visibility ~= nil and string.lower(attrs.visibility) == "hidden" then
    result.hidden = true
  end
  return result
end

local function transform_points(points, matrix)
  local out = {}
  local a, b, c, d, e, f = matrix[1], matrix[2], matrix[3], matrix[4], matrix[5], matrix[6]
  for i = 1, #points, 2 do
    local x, y = points[i], points[i + 1]
    out[i] = a * x + c * y + e
    out[i + 1] = b * x + d * y + f
  end
  return out
end

local function add_shape(parsed, state, subpaths)
  if state.hidden then
    return
  end
  local fill = state.fill and state.fill_opacity > 0 and state.opacity > 0
  local stroke = state.stroke and state.stroke_width > 0 and
    state.stroke_opacity > 0 and state.opacity > 0
  if not fill and not stroke then
    return
  end
  local matrix = state.transform
  local scale = math.sqrt(math.abs(matrix[1] * matrix[4] - matrix[2] * matrix[3]))
  if scale == 0 then
    return
  end
  local transformed = {}
  for i = 1, #subpaths do
    local subpath = subpaths[i]
    if #subpath.points >= 2 then
      transformed[#transformed + 1] = {
        points = transform_points(subpath.points, matrix),
        closed = subpath.closed,
      }
    end
  end
  if #transformed == 0 then
    return
  end
  parsed.shapes[#parsed.shapes + 1] = {
    subpaths = transformed,
    fill = fill,
    stroke = stroke,
    stroke_width = state.stroke_width * scale,
    fill_rule = state.fill_rule,
  }
end

local function path_number(data, index)
  local length = #data
  while index <= length do
    local ch = string.sub(data, index, index)
    if ch == " " or ch == "\t" or ch == "\n" or ch == "\r" or ch == "," then
      index = index + 1
    else
      break
    end
  end
  if index > length then
    return nil, index
  end
  local token = string.match(data, "^[+-]?%d*%.?%d+[eE][+-]?%d+", index)
  if token == nil then
    token = string.match(data, "^[+-]?%d+%.?%d*", index)
  end
  if token == nil then
    token = string.match(data, "^[+-]?%.%d+", index)
  end
  if token == nil then
    return nil, index
  end
  local value = tonumber(token)
  if value == nil and string.sub(token, -1) == "." then
    value = tonumber(string.sub(token, 1, -2))
  end
  return value, index + #token
end

local function path_flag(data, index)
  local length = #data
  while index <= length do
    local ch = string.sub(data, index, index)
    if ch == " " or ch == "\t" or ch == "\n" or ch == "\r" or ch == "," then
      index = index + 1
    else
      break
    end
  end
  local ch = string.sub(data, index, index)
  if ch == "0" or ch == "1" then
    return ch == "1", index + 1
  end
  return nil, index
end

local function parse_path_data(data)
  local subpaths = {}
  local current = nil
  local cx, cy = 0, 0
  local start_x, start_y = 0, 0
  local last_cmd = nil
  local last_cx, last_cy = nil, nil
  local index = 1
  local length = #data
  local started = os_clock()
  local ticks = 0

  local function skip_separators()
    while index <= length do
      local ch = string.sub(data, index, index)
      if ch == " " or ch == "\t" or ch == "\n" or ch == "\r" or ch == "," then
        index = index + 1
      else
        break
      end
    end
  end

  local function add_point(x, y)
    if current == nil then
      current = { points = {}, closed = false }
      subpaths[#subpaths + 1] = current
    end
    local points = current.points
    points[#points + 1] = x
    points[#points + 1] = y
  end

  local function finish_subpath()
    if current ~= nil then
      if #current.points < 2 then
        subpaths[#subpaths] = nil
      end
      current = nil
    end
  end

  local function read_number()
    local value
    value, index = path_number(data, index)
    return value
  end

  local function read_flag()
    local value
    value, index = path_flag(data, index)
    return value
  end

  local function flatten_cubic(x0, y0, x1, y1, x2, y2, x3, y3)
    local steps = 12
    for step = 1, steps do
      local t = step / steps
      local mt = 1 - t
      local a = mt * mt * mt
      local b = 3 * mt * mt * t
      local c = 3 * mt * t * t
      local d = t * t * t
      add_point(a * x0 + b * x1 + c * x2 + d * x3,
        a * y0 + b * y1 + c * y2 + d * y3)
    end
  end

  local function flatten_quadratic(x0, y0, x1, y1, x2, y2)
    local steps = 8
    for step = 1, steps do
      local t = step / steps
      local mt = 1 - t
      local a = mt * mt
      local b = 2 * mt * t
      local c = t * t
      add_point(a * x0 + b * x1 + c * x2, a * y0 + b * y1 + c * y2)
    end
  end

  local function flatten_arc(x0, y0, rx, ry, rotation, large, sweep, x, y)
    if rx == 0 or ry == 0 or (x0 == x and y0 == y) then
      add_point(x, y)
      return
    end
    rx = math.abs(rx)
    ry = math.abs(ry)
    local phi = rotation * math.pi / 180
    local cosphi, sinphi = math.cos(phi), math.sin(phi)
    local dx2 = (x0 - x) / 2
    local dy2 = (y0 - y) / 2
    local x1p = cosphi * dx2 + sinphi * dy2
    local y1p = -sinphi * dx2 + cosphi * dy2
    local lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
    if lambda > 1 then
      local scale = math.sqrt(lambda)
      rx = rx * scale
      ry = ry * scale
    end
    local rx2, ry2 = rx * rx, ry * ry
    local x1p2, y1p2 = x1p * x1p, y1p * y1p
    local numerator = rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2
    if numerator < 0 then
      numerator = 0
    end
    local denominator = rx2 * y1p2 + ry2 * x1p2
    local coefficient = 0
    if denominator > 0 then
      coefficient = math.sqrt(numerator / denominator)
      if large == sweep then
        coefficient = -coefficient
      end
    end
    local cxp = coefficient * (rx * y1p / ry)
    local cyp = coefficient * (-ry * x1p / rx)
    local center_x = cosphi * cxp - sinphi * cyp + (x0 + x) / 2
    local center_y = sinphi * cxp + cosphi * cyp + (y0 + y) / 2
    local function angle(ux, uy, vx, vy)
      local dot = ux * vx + uy * vy
      local lengths = math.sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy))
      local value = math.acos(math.max(-1, math.min(1, dot / lengths)))
      if ux * vy - uy * vx < 0 then
        value = -value
      end
      return value
    end
    local ux = (x1p - cxp) / rx
    local uy = (y1p - cyp) / ry
    local vx = (-x1p - cxp) / rx
    local vy = (-y1p - cyp) / ry
    local theta1 = angle(1, 0, ux, uy)
    local delta = angle(ux, uy, vx, vy)
    if not sweep and delta > 0 then
      delta = delta - 2 * math.pi
    elseif sweep and delta < 0 then
      delta = delta + 2 * math.pi
    end
    local steps = math.max(4, math.ceil(math.abs(delta) / (math.pi / 8)))
    for step = 1, steps do
      local t = theta1 + delta * step / steps
      local ct, st = math.cos(t), math.sin(t)
      add_point(center_x + cosphi * rx * ct - sinphi * ry * st,
        center_y + sinphi * rx * ct + cosphi * ry * st)
    end
  end

  while true do
    ticks = ticks + 1
    if ticks >= 256 then
      ticks = 0
      started = decode_slice(started)
    end
    skip_separators()
    if index > length then
      break
    end
    local ch = string.sub(data, index, index)
    local command
    if string.match(ch, "%a") then
      command = ch
      index = index + 1
    else
      command = last_cmd
      if command == nil then
        break
      end
    end
    if command == "M" or command == "m" then
      local x = read_number()
      local y = read_number()
      if x == nil or y == nil then break end
      if command == "m" then
        x = cx + x
        y = cy + y
      end
      finish_subpath()
      current = { points = { x, y }, closed = false }
      subpaths[#subpaths + 1] = current
      cx, cy = x, y
      start_x, start_y = x, y
      last_cmd = command == "m" and "l" or "L"
      last_cx, last_cy = nil, nil
    elseif command == "L" or command == "l" then
      local x = read_number()
      local y = read_number()
      if x == nil or y == nil then break end
      if command == "l" then
        x = cx + x
        y = cy + y
      end
      add_point(x, y)
      cx, cy = x, y
      last_cmd = command
      last_cx, last_cy = nil, nil
    elseif command == "H" or command == "h" then
      local x = read_number()
      if x == nil then break end
      if command == "h" then
        x = cx + x
      end
      add_point(x, cy)
      cx = x
      last_cmd = command
      last_cx, last_cy = nil, nil
    elseif command == "V" or command == "v" then
      local y = read_number()
      if y == nil then break end
      if command == "v" then
        y = cy + y
      end
      add_point(cx, y)
      cy = y
      last_cmd = command
      last_cx, last_cy = nil, nil
    elseif command == "C" or command == "c" then
      local x1 = read_number()
      local y1 = read_number()
      local x2 = read_number()
      local y2 = read_number()
      local x = read_number()
      local y = read_number()
      if x == nil or y == nil or x1 == nil or y1 == nil or x2 == nil or y2 == nil then break end
      if command == "c" then
        x1, y1 = x1 + cx, y1 + cy
        x2, y2 = x2 + cx, y2 + cy
        x, y = x + cx, y + cy
      end
      flatten_cubic(cx, cy, x1, y1, x2, y2, x, y)
      last_cx, last_cy = x2, y2
      cx, cy = x, y
      last_cmd = command
    elseif command == "S" or command == "s" then
      local x2 = read_number()
      local y2 = read_number()
      local x = read_number()
      local y = read_number()
      if x == nil or y == nil or x2 == nil or y2 == nil then break end
      if command == "s" then
        x2, y2 = x2 + cx, y2 + cy
        x, y = x + cx, y + cy
      end
      local x1, y1
      if last_cmd == "C" or last_cmd == "c" or last_cmd == "S" or last_cmd == "s" then
        x1, y1 = 2 * cx - last_cx, 2 * cy - last_cy
      else
        x1, y1 = cx, cy
      end
      flatten_cubic(cx, cy, x1, y1, x2, y2, x, y)
      last_cx, last_cy = x2, y2
      cx, cy = x, y
      last_cmd = command
    elseif command == "Q" or command == "q" then
      local x1 = read_number()
      local y1 = read_number()
      local x = read_number()
      local y = read_number()
      if x == nil or y == nil or x1 == nil or y1 == nil then break end
      if command == "q" then
        x1, y1 = x1 + cx, y1 + cy
        x, y = x + cx, y + cy
      end
      flatten_quadratic(cx, cy, x1, y1, x, y)
      last_cx, last_cy = x1, y1
      cx, cy = x, y
      last_cmd = command
    elseif command == "T" or command == "t" then
      local x = read_number()
      local y = read_number()
      if x == nil or y == nil then break end
      if command == "t" then
        x, y = x + cx, y + cy
      end
      local x1, y1
      if last_cmd == "Q" or last_cmd == "q" or last_cmd == "T" or last_cmd == "t" then
        x1, y1 = 2 * cx - last_cx, 2 * cy - last_cy
      else
        x1, y1 = cx, cy
      end
      flatten_quadratic(cx, cy, x1, y1, x, y)
      last_cx, last_cy = x1, y1
      cx, cy = x, y
      last_cmd = command
    elseif command == "A" or command == "a" then
      local rx = read_number()
      local ry = read_number()
      local rotation = read_number()
      local large = read_flag()
      local sweep = read_flag()
      local x = read_number()
      local y = read_number()
      if x == nil or y == nil or rx == nil or ry == nil or rotation == nil or
          large == nil or sweep == nil then break end
      if command == "a" then
        x, y = x + cx, y + cy
      end
      flatten_arc(cx, cy, rx, ry, rotation, large, sweep, x, y)
      cx, cy = x, y
      last_cmd = command
      last_cx, last_cy = nil, nil
    elseif command == "Z" or command == "z" then
      if current ~= nil then
        current.closed = true
      end
      cx, cy = start_x, start_y
      last_cmd = nil
      last_cx, last_cy = nil, nil
    else
      break
    end
  end
  finish_subpath()
  return subpaths
end

local function ellipse_points(cx, cy, rx, ry, steps)
  local points = {}
  for step = 0, steps - 1 do
    local angle = 2 * math.pi * step / steps
    points[#points + 1] = cx + rx * math.cos(angle)
    points[#points + 1] = cy + ry * math.sin(angle)
  end
  return points
end

local function rounded_rect_points(x, y, width, height, rx, ry)
  if rx > width / 2 then rx = width / 2 end
  if ry > height / 2 then ry = height / 2 end
  local points = {}
  local function add(px, py)
    points[#points + 1] = px
    points[#points + 1] = py
  end
  local steps = 4
  add(x + rx, y)
  add(x + width - rx, y)
  for step = 1, steps do
    local angle = -math.pi / 2 + (math.pi / 2) * step / steps
    add(x + width - rx + rx * math.cos(angle), y + ry + ry * math.sin(angle))
  end
  add(x + width, y + height - ry)
  for step = 1, steps do
    local angle = (math.pi / 2) * step / steps
    add(x + width - rx + rx * math.cos(angle), y + height - ry + ry * math.sin(angle))
  end
  add(x + rx, y + height)
  for step = 1, steps do
    local angle = math.pi / 2 + (math.pi / 2) * step / steps
    add(x + rx + rx * math.cos(angle), y + height - ry + ry * math.sin(angle))
  end
  add(x, y + ry)
  for step = 1, steps do
    local angle = math.pi + (math.pi / 2) * step / steps
    add(x + rx + rx * math.cos(angle), y + ry + ry * math.sin(angle))
  end
  return points
end

local function parse_shape(name, attrs, state, parsed)
  if state.hidden then
    return
  end
  if name == "rect" then
    local x = parse_length(attrs.x) or 0
    local y = parse_length(attrs.y) or 0
    local width = parse_length(attrs.width) or 0
    local height = parse_length(attrs.height) or 0
    if width <= 0 or height <= 0 then
      return
    end
    local rx = parse_length(attrs.rx) or 0
    local ry = parse_length(attrs.ry) or rx
    local points
    if rx > 0 and ry > 0 then
      points = rounded_rect_points(x, y, width, height, rx, ry)
    else
      points = { x, y, x + width, y, x + width, y + height, x, y + height }
    end
    add_shape(parsed, state, { { points = points, closed = true } })
  elseif name == "circle" then
    local cx = parse_length(attrs.cx) or 0
    local cy = parse_length(attrs.cy) or 0
    local radius = parse_length(attrs.r) or 0
    if radius <= 0 then
      return
    end
    add_shape(parsed, state, {
      { points = ellipse_points(cx, cy, radius, radius, 32), closed = true },
    })
  elseif name == "ellipse" then
    local cx = parse_length(attrs.cx) or 0
    local cy = parse_length(attrs.cy) or 0
    local rx = parse_length(attrs.rx) or 0
    local ry = parse_length(attrs.ry) or 0
    if rx <= 0 or ry <= 0 then
      return
    end
    add_shape(parsed, state, {
      { points = ellipse_points(cx, cy, rx, ry, 32), closed = true },
    })
  elseif name == "line" then
    local x1 = parse_length(attrs.x1) or 0
    local y1 = parse_length(attrs.y1) or 0
    local x2 = parse_length(attrs.x2) or 0
    local y2 = parse_length(attrs.y2) or 0
    local line_state = copy_state(state)
    line_state.fill = false
    add_shape(parsed, line_state, {
      { points = { x1, y1, x2, y2 }, closed = false },
    })
  elseif name == "polyline" or name == "polygon" then
    local points = parse_numbers(attrs.points)
    if #points < 4 then
      return
    end
    add_shape(parsed, state, {
      { points = points, closed = name == "polygon" },
    })
  elseif name == "path" then
    local data = attrs.d
    if data == nil or data == "" then
      return
    end
    local subpaths = parse_path_data(data)
    if #subpaths > 0 then
      add_shape(parsed, state, subpaths)
    end
  end
end

function svg.parse(data)
  if type(data) ~= "string" then
    return nil, "SVG data is not a string"
  end
  local start = string.find(data, "<svg", 1, true)
  if not start then
    return nil, "no <svg> element"
  end
  local close = string.find(data, ">", start, true)
  if not close then
    return nil, "unterminated <svg> tag"
  end
  local root_tag = string.sub(data, start, close)
  local root_attrs = parse_attrs(string.sub(root_tag, 5))
  local view_x, view_y, view_width, view_height = 0, 0, nil, nil
  local view_box = root_attrs.viewBox or root_attrs.viewbox
  if view_box ~= nil then
    local numbers = parse_numbers(view_box)
    if #numbers >= 4 then
      view_x, view_y, view_width, view_height = numbers[1], numbers[2], numbers[3], numbers[4]
    end
  end
  if view_width == nil or view_height == nil or view_width <= 0 or view_height <= 0 then
    local width, height = svg_size(data)
    if width ~= nil and height ~= nil then
      view_width, view_height = width, height
    end
  end
  if view_width == nil or view_height == nil or view_width <= 0 or view_height <= 0 then
    return nil, "SVG has no usable size"
  end
  local parsed = {
    view_x = view_x,
    view_y = view_y,
    view_w = view_width,
    view_h = view_height,
    shapes = {},
    has_text = false,
    has_unsupported = false,
  }
  local stack = { apply_attrs(new_state(), root_attrs) }
  local index = close + 1
  local length = #data
  local started = os_clock()
  local ticks = 0
  while index <= length do
    ticks = ticks + 1
    if ticks >= 256 then
      ticks = 0
      started = decode_slice(started)
    end
    local lt = string.find(data, "<", index, true)
    if not lt then
      break
    end
    if string.sub(data, lt, lt + 3) == "<!--" then
      local finish = string.find(data, "-->", lt + 4, true)
      if not finish then break end
      index = finish + 3
    elseif string.sub(data, lt, lt + 1) == "<?" or string.sub(data, lt, lt + 1) == "<!" then
      local finish = string.find(data, ">", lt + 2, true)
      if not finish then break end
      index = finish + 1
    else
      local gt = string.find(data, ">", lt + 1, true)
      if not gt then break end
      local raw = string.match(string.sub(data, lt + 1, gt - 1), "^%s*(.-)%s*$")
      if string.sub(raw, 1, 1) == "/" then
        if #stack > 1 then
          table.remove(stack)
        end
        index = gt + 1
      else
        local self_close = false
        if string.sub(raw, -1) == "/" then
          self_close = true
          raw = string.match(string.sub(raw, 1, -2), "^%s*(.-)%s*$")
        end
        local name, attr_text = string.match(raw, "^([%a][%w:_%-]*)(.*)$")
        if name == nil then
          index = gt + 1
        else
          local lower = string.lower(name)
          local attrs = parse_attrs(attr_text or "")
          if lower == "defs" or lower == "clippath" or lower == "mask" or
              lower == "style" or lower == "text" or lower == "title" or
              lower == "desc" or lower == "metadata" then
            if not self_close then
              local closing = string.find(data, "</" .. name, gt + 1, true)
              if closing then
                local finish = string.find(data, ">", closing, true)
                index = (finish or closing) + 1
              else
                index = gt + 1
              end
            else
              index = gt + 1
            end
            if lower == "text" then
              parsed.has_text = true
            end
          elseif lower == "g" or lower == "svg" or lower == "a" or lower == "switch" then
            local state = apply_attrs(stack[#stack], attrs)
            if not self_close then
              stack[#stack + 1] = state
            end
            index = gt + 1
          elseif lower == "use" or lower == "image" or lower == "foreignobject" or
              lower == "symbol" or lower == "pattern" or lower == "lineargradient" or
              lower == "radialgradient" then
            parsed.has_unsupported = true
            index = gt + 1
          else
            local state = apply_attrs(stack[#stack], attrs)
            parse_shape(lower, attrs, state, parsed)
            index = gt + 1
          end
        end
      end
    end
  end
  return parsed
end

local function point_in_fill(shape, x, y)
  local crossings = 0
  local winding = 0
  local subpaths = shape.subpaths
  for si = 1, #subpaths do
    local points = subpaths[si].points
    local count = #points / 2
    if count >= 3 then
      local previous = count
      for i = 1, count do
        local x1, y1 = points[(i - 1) * 2 + 1], points[(i - 1) * 2 + 2]
        local x2, y2 = points[(previous - 1) * 2 + 1], points[(previous - 1) * 2 + 2]
        if (y1 > y) ~= (y2 > y) then
          local crossing = x1 + (y - y1) * (x2 - x1) / (y2 - y1)
          if crossing > x then
            crossings = crossings + 1
            if y2 > y1 then
              winding = winding + 1
            else
              winding = winding - 1
            end
          end
        end
        previous = i
      end
    end
  end
  if shape.fill_rule == "evenodd" then
    return crossings % 2 == 1
  end
  return winding ~= 0
end

local function point_in_stroke(shape, x, y)
  local half = shape.stroke_width / 2
  if half <= 0 then
    return false
  end
  local half_squared = half * half
  local subpaths = shape.subpaths
  for si = 1, #subpaths do
    local subpath = subpaths[si]
    local points = subpath.points
    local count = #points / 2
    if count >= 2 then
      local segments = subpath.closed and count or (count - 1)
      for i = 1, segments do
        local j = i % count + 1
        local x1, y1 = points[(i - 1) * 2 + 1], points[(i - 1) * 2 + 2]
        local x2, y2 = points[(j - 1) * 2 + 1], points[(j - 1) * 2 + 2]
        local dx, dy = x2 - x1, y2 - y1
        local length_squared = dx * dx + dy * dy
        local t = 0
        if length_squared > 0 then
          t = ((x - x1) * dx + (y - y1) * dy) / length_squared
          if t < 0 then
            t = 0
          elseif t > 1 then
            t = 1
          end
        end
        local px, py = x1 + t * dx, y1 + t * dy
        local ex, ey = x - px, y - py
        if ex * ex + ey * ey <= half_squared then
          return true
        end
      end
    end
  end
  return false
end

function svg.contains(parsed, u, v)
  if parsed == nil or parsed.shapes == nil then
    return nil
  end
  if #parsed.shapes == 0 then
    if parsed.has_text and not parsed.has_unsupported then
      return false
    end
    return nil
  end
  local x = parsed.view_x + u * parsed.view_w
  local y = parsed.view_y + v * parsed.view_h
  for i = 1, #parsed.shapes do
    local shape = parsed.shapes[i]
    if shape.fill and point_in_fill(shape, x, y) then
      return true
    end
    if shape.stroke and point_in_stroke(shape, x, y) then
      return true
    end
  end
  return false
end

return svg
