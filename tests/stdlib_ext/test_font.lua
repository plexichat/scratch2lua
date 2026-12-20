-- Tests for scratch.font.

local font = require("scratch.font")

return function(h)
  h.group("font: dimensions")
  h.eq(font.width, 5, "glyph width")
  h.eq(font.height, 7, "glyph height")
  h.eq(font.advance, 6, "character advance")
  h.eq(font.first, 32, "first printable code")
  h.eq(font.last, 126, "last printable code")

  h.group("font: glyph table")
  local covered = 0
  for code = 32, 126 do
    local rows = font.glyph(code)
    if h.ok(rows ~= nil, "missing glyph " .. code) then
      covered = covered + 1
      h.eq(#rows, 7, "glyph " .. code .. " row count")
      for row = 1, 7 do
        local mask = rows[row]
        h.ok(type(mask) == "number" and mask >= 0 and mask <= 31,
             "glyph " .. code .. " row " .. row .. " mask range")
      end
    end
  end
  h.eq(covered, 95, "all printable ASCII glyphs present")

  h.group("font: known glyphs")
  h.eq(font.glyph("A"), { 14, 17, 17, 31, 17, 17, 17 }, "A bitmap")
  h.eq(font.glyph("!"), { 2, 2, 2, 2, 2, 0, 2 }, "! bitmap")
  h.eq(font.glyph(" "), { 0, 0, 0, 0, 0, 0, 0 }, "space bitmap")
  h.ok(font.glyph("A") ~= font.glyph("B"), "A and B differ")
  h.ok(font.glyph("0") ~= font.glyph("O"), "0 and O differ")
  h.eq(font.glyph("\1"), font.glyph("?"), "control codes fall back to ?")
  h.eq(font.glyph(""), font.glyph("?"), "empty string falls back to ?")
  h.eq(font.glyph(200), font.glyph("?"), "out-of-range code falls back to ?")

  h.group("font: pixels and runs")
  h.ok(font.pixel("A", 1, 1) == false, "A top-left is blank")
  h.ok(font.pixel("A", 1, 2) == true, "A left stem starts on row 2")
  h.ok(font.pixel("A", 3, 4) == true, "A crossbar")
  h.ok(font.pixel("A", 0, 2) == false, "column below range")
  h.ok(font.pixel("A", 6, 2) == false, "column above range")
  h.eq(font.row_runs(31), { { 1, 5 } }, "full row run")
  h.eq(font.row_runs(0), {}, "empty row runs")
  h.eq(font.row_runs(21), { { 1, 1 }, { 3, 3 }, { 5, 5 } }, "split row runs")
  h.eq(font.column_runs("A", 1), { { 2, 7 } }, "A column 1 run")
  h.eq(font.column_runs("A", 2), { { 1, 1 }, { 4, 4 } }, "A column 2 runs")
  h.eq(font.column_runs(" ", 1), {}, "space has no runs")

  h.group("font: metrics")
  h.near(font.text_width("A", 7), 5, 0.000001, "one glyph width")
  h.near(font.text_width("AB", 7), 11, 0.000001, "two glyph width")
  h.near(font.text_width("A B", 7), 17, 0.000001, "three glyph width")
  h.near(font.text_width("", 7), 0, 0.000001, "empty width")
  h.near(font.text_width("AB", 14), 22, 0.000001, "scaled width")
  h.near(font.text_height(14), 14, 0.000001, "scaled height")
  h.near(font.scale(7), 1, 0.000001, "unit scale")
  h.near(font.scale(70), 10, 0.000001, "scale 10")
  h.near(font.scale(1), 1, 0.000001, "tiny sizes clamp to scale 1")
  h.eq(font.fit("ABCD", 7, 17), "ABC", "fit three glyphs")
  h.eq(font.fit("ABCD", 7, 0), "", "fit into zero width")
  h.eq(font.fit("ABCD", 7, 1000), "ABCD", "fit all glyphs")
end
