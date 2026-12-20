-- Performance smoke test: 2000 rendered glyphs must finish well under a
-- second on the reference Lua 5.4 interpreter.

local pen = require("scratch.pen")

return function(h)
  h.group("perf: 2000 glyphs")
  local target = h.fake_target()
  local text = string.rep("A", 2000)
  local started = os.clock()
  pen.text(target, text, 0, 0, 7, "left")
  local elapsed = os.clock() - started
  io.write(string.format(
    "  rendered 2000 glyphs as %d pen strokes in %.4fs\n",
    #target.segments, elapsed))
  h.eq(#target.segments, 16000, "2000 A glyphs produce 16000 strokes")
  h.ok(elapsed < 1.0, string.format(
    "2000 glyphs should render under 1s (took %.4fs)", elapsed))
  h.near(pen.text_width(text, 7), 2000 * 6 - 1, 0.000001,
         "2000 glyph width")
end
