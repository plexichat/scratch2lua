-- scratch.svg -- SVG root width/height probing.

local svg = {}

local SVG_UNITS = {
  [""] = 1,
  px = 1,
  pt = 96 / 72,
  pc = 16,
  ["in"] = 96,
  cm = 96 / 2.54,
  mm = 96 / 25.4,
  q = 96 / 101.6,
}

local function parse_svg_length(text)
  if not text then
    return nil
  end
  local number_part, unit = text:match("^%s*([%-%+]?[%d%.]+)%s*(%a*)%s*$")
  if not number_part then
    return nil
  end
  local value = tonumber(number_part)
  if value == nil then
    return nil
  end
  unit = string.lower(unit)
  local factor = SVG_UNITS[unit]
  if factor == nil then
    return nil
  end
  return value * factor
end

local function svg_attribute(tag, name)
  -- Attributes are whitespace-separated.  Requiring the leading whitespace
  -- prevents matching "width" inside "stroke-width" or "data-width".
  local pattern = "%s" .. name .. "%s*=%s*[\"']([^\"']*)[\"']"
  return string.match(tag, pattern)
end

-- Returns width, height on success, or nil, nil, error on failure so the
-- second result is always a height when the call succeeds.
function svg.size(data)
  local start = string.find(data, "<svg", 1, true)
  if not start then
    return nil, nil, "no <svg> element"
  end
  local close = string.find(data, ">", start, true)
  if not close then
    return nil, nil, "unterminated <svg> tag"
  end
  local tag = data:sub(start, close)
  local width = parse_svg_length(svg_attribute(tag, "width"))
  local height = parse_svg_length(svg_attribute(tag, "height"))
  local view_box = svg_attribute(tag, "viewBox")
      or svg_attribute(tag, "viewbox")
  local view_width, view_height
  if view_box then
    local parts = {}
    for part in string.gmatch(view_box, "[^%s,]+") do
      local value = tonumber(part)
      if value then
        parts[#parts + 1] = value
      end
    end
    if #parts >= 4 then
      view_width, view_height = parts[3], parts[4]
    end
  end
  if width and height then
    return width, height
  end
  if width and not height and view_width and view_height and view_width ~= 0 then
    return width, width * view_height / view_width
  end
  if height and not width and view_width and view_height and view_height ~= 0 then
    return height * view_width / view_height, height
  end
  if view_width and view_height then
    return view_width, view_height
  end
  return nil, nil, "SVG has no usable width/height or viewBox"
end

return svg
