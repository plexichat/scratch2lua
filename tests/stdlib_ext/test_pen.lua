-- Tests for scratch.pen, using fake target objects that record pen strokes.

local pen = require("scratch.pen")

local function segment_count(t)
  return #t.segments
end

return function(h)
  h.group("pen: line")
  local t = h.fake_target()
  pen.line(t, 2, 3, 12, 3)
  h.eq(segment_count(t), 1, "one segment")
  local s = t.segments[1]
  h.near(s.x1, 2, 0.000001, "start x")
  h.near(s.y1, 3, 0.000001, "start y")
  h.near(s.x2, 12, 0.000001, "end x")
  h.near(s.y2, 3, 0.000001, "end y")
  h.eq(t.down, false, "pen left up")
  h.near(t.x, 12, 0.000001, "target x")
  h.near(t.y, 3, 0.000001, "target y")
  h.eq(t.pen_down_calls, 1, "one pen down")
  h.eq(t.pen_up_calls, 2, "pen up before and after")
  h.eq(s.size, nil, "line leaves pen size alone")

  h.group("pen: line colour")
  local coloured = h.fake_target()
  pen.line(coloured, 0, 0, 1, 1, 12345)
  h.eq(coloured.color, 12345, "colour applied")
  h.eq(coloured.segments[1].color, 12345, "segment carries colour")

  h.group("pen: target API shapes")
  local classy = h.class_target()
  pen.line(classy, 0, 0, 4, 5)
  h.eq(#classy.segments, 1, "metatable methods work")
  h.near(classy.x, 4, 0.000001, "metatable target x")
  local property = h.property_target()
  pen.line(property, 0, 0, 5, 5)
  h.ok(#property.segments >= 1, "property target records movement")
  local last = property.segments[#property.segments]
  h.near(last.x2, 5, 0.000001, "property target final x")
  h.near(last.y2, 5, 0.000001, "property target final y")
  h.near(property.x, 5, 0.000001, "property target state x")
  h.near(property.y, 5, 0.000001, "property target state y")

  h.group("pen: triangle")
  local filled = h.fake_target()
  pen.triangle(filled, 0, 0, 10, 0, 0, 10, true)
  h.eq(filled.pen_size, 1, "filled triangle uses size 1")
  h.eq(#filled.segments, 13, "ten scanlines plus three edges")
  for y = 0, 9 do
    local scanline = filled.segments[y + 1]
    h.near(scanline.y1, y, 0.000001, "scanline " .. y .. " y1")
    h.near(scanline.y2, y, 0.000001, "scanline " .. y .. " y2")
    h.near(scanline.x1, 0, 0.000001, "scanline " .. y .. " x1")
    h.near(scanline.x2, 10 - y, 0.000001, "scanline " .. y .. " x2")
  end
  h.near(filled.segments[11].x1, 0, 0.000001, "first edge start x")
  h.near(filled.segments[11].y1, 0, 0.000001, "first edge start y")
  h.near(filled.segments[11].x2, 10, 0.000001, "first edge end x")

  local outline = h.fake_target()
  pen.triangle(outline, 0, 0, 10, 0, 0, 10, false)
  h.eq(#outline.segments, 3, "outline triangle has three edges")
  h.eq(outline.pen_size, nil, "outline does not resize the pen")

  h.group("pen: circle")
  local circle = h.fake_target()
  pen.circle(circle, 0, 0, 10, false)
  h.eq(#circle.segments, 31, "outline segment count")
  h.near(circle.segments[1].x1, 10, 0.000001, "starts at angle 0 x")
  h.near(circle.segments[1].y1, 0, 0.000001, "starts at angle 0 y")
  for _, s in ipairs(circle.segments) do
    h.near(math.sqrt(s.x2 * s.x2 + s.y2 * s.y2), 10, 0.000001,
           "outline point on radius")
  end
  local final = circle.segments[#circle.segments]
  h.near(final.x2, 10, 0.000001, "outline closes x")
  h.near(final.y2, 0, 0.000001, "outline closes y")

  local disc = h.fake_target()
  pen.circle(disc, 0, 0, 5, true)
  h.eq(disc.pen_size, 1, "filled circle uses size 1")
  local fill_rows = {}
  for _, s in ipairs(disc.segments) do
    if s.y1 == s.y2 and s.y1 > -5 and s.y1 < 5 then
      fill_rows[#fill_rows + 1] = s
    end
  end
  h.eq(#fill_rows, 9, "nine interior scanlines")
  for offset, s in ipairs(fill_rows) do
    local y = offset - 5
    h.near(s.y1, y, 0.000001, "disc row " .. y)
    local half = math.sqrt(25 - y * y)
    h.near(s.x1, -half, 0.000001, "disc row " .. y .. " left")
    h.near(s.x2, half, 0.000001, "disc row " .. y .. " right")
  end

  local dot = h.fake_target()
  pen.circle(dot, 3, 4, 0, false)
  h.eq(#dot.segments, 1, "zero radius draws a dot")
  h.near(dot.segments[1].x1, 3, 0.000001, "dot x")
  h.near(dot.segments[1].y1, 4, 0.000001, "dot y")
  local negative = h.fake_target()
  pen.circle(negative, 0, 0, -3, false)
  h.eq(#negative.segments, #(function()
    local positive = h.fake_target()
    pen.circle(positive, 0, 0, 3, false)
    return positive.segments
  end)(), "negative radius acts like positive")

  h.group("pen: polygon")
  local square = { { 0, 0 }, { 10, 0 }, { 10, 10 }, { 0, 10 } }
  local filled_square = h.fake_target()
  pen.polygon(filled_square, square, true)
  h.eq(#filled_square.segments, 14, "ten fill rows plus four edges")
  for y = 0, 9 do
    local s = filled_square.segments[y + 1]
    h.near(s.y1, y, 0.000001, "square row " .. y)
    h.near(s.x1, 0, 0.000001, "square row " .. y .. " left")
    h.near(s.x2, 10, 0.000001, "square row " .. y .. " right")
  end
  local unfilled_square = h.fake_target()
  pen.polygon(unfilled_square, square, false)
  h.eq(#unfilled_square.segments, 4, "unfilled square has four edges")
  h.fails(function()
    pen.polygon(h.fake_target(), { { 0, 0 }, { 1 } }, true)
  end, "invalid polygon point errors")
  local two_points = h.fake_target()
  pen.polygon(two_points, { { 0, 0 }, { 3, 4 } }, false)
  h.eq(#two_points.segments, 2, "two-point polygon goes there and back")

  h.group("pen: text metrics")
  h.near(pen.text_width("A", 7), 5, 0.000001, "A width")
  h.near(pen.text_width("AB", 7), 11, 0.000001, "AB width")
  h.near(pen.text_width("A B", 7), 17, 0.000001, "spaces advance")
  h.near(pen.text_width("", 7), 0, 0.000001, "empty width")
  h.near(pen.text_width("A\nBB", 7), 11, 0.000001, "widest line")
  local metrics = pen.measure("A\nBB", 7)
  h.near(metrics.width, 11, 0.000001, "measure width")
  h.near(metrics.height, 15, 0.000001, "measure height")
  h.eq(metrics.lines, 2, "measure line count")
  h.near(metrics.scale, 1, 0.000001, "measure scale")
  h.near(metrics.line_height, 7, 0.000001, "measure line height")
  h.near(metrics.line_gap, 8, 0.000001, "measure line gap")
  h.eq(pen.measure("", 7).lines, 0, "empty measure lines")
  h.near(pen.measure("", 7).height, 0, 0.000001, "empty measure height")

  h.group("pen: text drawing")
  local text = h.fake_target()
  pen.text(text, "A", 0, 0, 7, "left")
  h.eq(#text.segments, 8, "A uses eight column runs")
  h.eq(text.pen_size, 1, "text pen size equals one pixel")
  local first = text.segments[1]
  h.near(first.x1, 0.5, 0.000001, "A first stroke x")
  h.near(first.y1, -1.5, 0.000001, "A first stroke top")
  h.near(first.y2, -6.5, 0.000001, "A first stroke bottom")

  local centred = h.fake_target()
  pen.text(centred, "A", 10, 0, 7, "center")
  h.near(centred.segments[1].x1, 8, 0.000001, "centred A x")
  local right = h.fake_target()
  pen.text(right, "A", 10, 0, 7, "right")
  h.near(right.segments[1].x1, 5.5, 0.000001, "right aligned A x")

  local pair = h.fake_target()
  pen.text(pair, "AB", 0, 0, 7, "left")
  h.eq(#pair.segments, 20, "A and B run count")
  h.near(pair.segments[9].x1, 6.5, 0.000001, "B first stroke x")

  local multiline = h.fake_target()
  pen.text(multiline, "A\nB", 0, 0, 7, "left")
  h.eq(#multiline.segments, 20, "two lines of runs")
  h.near(multiline.segments[9].x1, 0.5, 0.000001, "B column 1 x")
  h.near(multiline.segments[9].y1, -8.5, 0.000001, "second line top")
  h.near(multiline.segments[9].y2, -14.5, 0.000001, "second line bottom")

  local big = h.fake_target()
  pen.text(big, "A", 0, 0, 70, "left")
  h.eq(big.pen_size, 10, "large text pen size")
  h.near(big.segments[1].x1, 5, 0.000001, "large A x")
  h.near(big.segments[1].y1, -15, 0.000001, "large A top")
  h.near(big.segments[1].y2, -65, 0.000001, "large A bottom")

  local blank = h.fake_target()
  pen.text(blank, " ", 0, 0, 7, "left")
  h.eq(#blank.segments, 0, "space draws nothing")
  pen.text(blank, "", 0, 0, 7, "left")
  h.eq(#blank.segments, 0, "empty string draws nothing")

  local unknown = h.fake_target()
  local question = h.fake_target()
  pen.text(unknown, "\1", 0, 0, 7, "left")
  pen.text(question, "?", 0, 0, 7, "left")
  h.eq(#unknown.segments, #question.segments, "unknown glyph uses ?")

  local coloured_text = h.fake_target()
  pen.text(coloured_text, "A", 0, 0, 7, "left", 999)
  h.eq(coloured_text.color, 999, "text colour applied")
  h.eq(coloured_text.segments[1].color, 999, "text segment colour")

  h.group("pen: all printable glyphs")
  local printable = {}
  for code = 32, 126 do
    printable[#printable + 1] = string.char(code)
  end
  local all = h.fake_target()
  pen.text(all, table.concat(printable), 0, 0, 7, "left")
  h.ok(#all.segments > 100, "all printable ASCII renders strokes")

  h.group("pen: style")
  local styled = h.fake_target()
  pen.set_style(styled, 3, 42)
  h.eq(styled.pen_size, 3, "set_style size")
  h.eq(styled.color, 42, "set_style colour")
  h.fails(function() pen.set_style(styled, -1) end, "invalid size errors")
end
