-- Watches the inputs the host feeds the engine and stops the project with a
-- marker error the moment it sees one, so tests/test_input.c and the hidden
-- windowed run can prove that a key press and a mouse button reach the running
-- project. It never errors on its own: a run that reports no error is a run
-- that saw no input.
local scratch = require("scratch")

local function _watch(self)
  for _ = 1, 1000000 do
    if scratch.key_pressed("space") then
      error("SEEN-KEY")
    end
    if scratch.mouse_down() then
      error("SEEN-MOUSE")
    end
    scratch.yield()
  end
end

return {
  name = "Stage",
  current_costume = 0,
  volume = 100,
  scripts = {
    scratch.when_green_flag(_watch),
  },
}
