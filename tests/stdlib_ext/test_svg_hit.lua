-- Tests for scratch.svg_hit: SVG alpha hit testing.

local svg_hit = require("scratch.svg_hit")

return function(h)
  h.group("svg_hit: rect fill")
  local rect = svg_hit.parse(
    '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">' ..
    '<rect x="10" y="10" width="80" height="80" fill="#ff0000"/></svg>')
  h.ok(rect ~= nil, "rect parsed")
  h.eq(svg_hit.contains(rect, 0.5, 0.5), true, "rect center hit")
  h.eq(svg_hit.contains(rect, 0.05, 0.5), false, "rect left outside")
  h.eq(svg_hit.contains(rect, 0.5, 0.95), false, "rect bottom outside")

  h.group("svg_hit: circle and viewBox")
  local circle = svg_hit.parse(
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 32">' ..
    '<circle cx="32" cy="16" r="8"/></svg>')
  h.ok(circle ~= nil, "circle parsed")
  h.eq(svg_hit.contains(circle, 0.5, 0.5), true, "circle center hit")
  h.eq(svg_hit.contains(circle, 0.1, 0.1), false, "circle corner miss")

  h.group("svg_hit: fill none and stroke")
  local stroke = svg_hit.parse(
    '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">' ..
    '<rect x="0" y="0" width="100" height="100" fill="none" ' ..
    'stroke="black" stroke-width="10"/></svg>')
  h.ok(stroke ~= nil, "stroke parsed")
  h.eq(svg_hit.contains(stroke, 0.5, 0.5), false, "stroke-only center miss")
  h.eq(svg_hit.contains(stroke, 0.05, 0.5), true, "stroke edge hit")

  h.group("svg_hit: transform")
  local rotated = svg_hit.parse(
    '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">' ..
    '<rect x="40" y="10" width="20" height="80" fill="black" ' ..
    'transform="rotate(90 50 50)"/></svg>')
  h.ok(rotated ~= nil, "rotated parsed")
  h.eq(svg_hit.contains(rotated, 0.5, 0.5), true, "rotated center hit")
  h.eq(svg_hit.contains(rotated, 0.1, 0.5), true, "rotated horizontal hit")
  h.eq(svg_hit.contains(rotated, 0.5, 0.1), false, "rotated vertical miss")
end
