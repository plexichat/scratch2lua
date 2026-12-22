-- Input Lab: a native-Lua project driven by the scripted input harness.
--
-- It covers the full input surface (key hats, key pressed?, mouse state,
-- sprite and stage clicks, touching mouse-pointer, drag mode, ask-and-wait)
-- and the edge cases the harness exercises: rapid repeats, held keys,
-- simultaneous keys, moving while down, clicks on a moving sprite, outside
-- clicks, and an input arriving on the same frame as a broadcast.
local scratch = require("scratch")

return scratch.project{
  name = "Input Lab",
  fps = 30,
  broadcasts = { "pulse" },
  stage = {
    costumes = {
      { name = "Backdrop", w = 480, h = 360, cx = 240, cy = 180 },
    },
    sounds = {},
    variables = {
      ticks = 0,
      space_presses = 0,
      a_presses = 0,
      left_presses = 0,
      right_presses = 0,
      any_presses = 0,
      stage_clicks = 0,
      pulse_hits = 0,
      pulse_ticks = 0,
      pulse_key = false,
      pulse_mouse = false,
    },
    lists = {
      log = {},
    },
    scripts = {
      scratch.when_green_flag(function(stage)
        stage.vars.ticks = 0
        stage.vars.space_presses = 0
        stage.vars.a_presses = 0
        stage.vars.left_presses = 0
        stage.vars.right_presses = 0
        stage.vars.any_presses = 0
        stage.vars.stage_clicks = 0
        stage.vars.pulse_hits = 0
        stage.vars.pulse_ticks = 0
        stage.vars.pulse_key = false
        stage.vars.pulse_mouse = false
        stage.lists.log = {}
        while true do
          stage.vars.ticks = stage.vars.ticks + 1
          if stage.vars.ticks == 10 then
            scratch.broadcast("pulse")
          end
          scratch.yield()
        end
      end),
      scratch.when_key_pressed("space", function(stage)
        stage.vars.space_presses = stage.vars.space_presses + 1
        table.insert(stage.lists.log, "space")
      end),
      scratch.when_key_pressed("a", function(stage)
        stage.vars.a_presses = stage.vars.a_presses + 1
        table.insert(stage.lists.log, "a")
      end),
      scratch.when_key_pressed("left arrow", function(stage)
        stage.vars.left_presses = stage.vars.left_presses + 1
        table.insert(stage.lists.log, "left")
      end),
      scratch.when_key_pressed("right arrow", function(stage)
        stage.vars.right_presses = stage.vars.right_presses + 1
        table.insert(stage.lists.log, "right")
      end),
      scratch.when_key_pressed("any", function(stage)
        stage.vars.any_presses = stage.vars.any_presses + 1
        table.insert(stage.lists.log, "any")
      end),
      scratch.when_stage_clicked(function(stage)
        stage.vars.stage_clicks = stage.vars.stage_clicks + 1
        table.insert(stage.lists.log, "stage")
      end),
      scratch.when_broadcast("pulse", function(stage)
        stage.vars.pulse_hits = stage.vars.pulse_hits + 1
        stage.vars.pulse_ticks = stage.vars.ticks
        stage.vars.pulse_key = scratch.key_pressed("a")
        stage.vars.pulse_mouse = scratch.mouse_down()
        table.insert(stage.lists.log, "pulse")
      end),
    },
  },
  sprites = {
    {
      name = "Watcher",
      x = -200, y = 150,
      direction = 90, size = 100, visible = true, draggable = false,
      rotation_style = "all around",
      layer_order = 1,
      current_costume = 0,
      volume = 100,
      costumes = {
        { name = "watcher", w = 20, h = 20, cx = 10, cy = 10 },
      },
      sounds = {},
      variables = {
        mx = 0, my = 0, down = false, touching_mouse = false,
        space = false, a = false, any = false, left = false, right = false,
        frames = 0,
      },
      lists = {},
      procedures = {},
      scripts = {
        scratch.when_green_flag(function(self)
          while true do
            self.vars.mx = scratch.mouse_x()
            self.vars.my = scratch.mouse_y()
            self.vars.down = scratch.mouse_down()
            self.vars.touching_mouse = self:touching("_mouse_")
            self.vars.space = scratch.key_pressed("space")
            self.vars.a = scratch.key_pressed("a")
            self.vars.any = scratch.key_pressed("any")
            self.vars.left = scratch.key_pressed("left arrow")
            self.vars.right = scratch.key_pressed("right arrow")
            self.vars.frames = self.vars.frames + 1
            scratch.yield()
          end
        end),
      },
    },
    {
      name = "Hover",
      x = 100, y = 100,
      direction = 90, size = 100, visible = true, draggable = false,
      rotation_style = "all around",
      layer_order = 2,
      current_costume = 0,
      volume = 100,
      costumes = {
        { name = "hover", w = 40, h = 40, cx = 20, cy = 20 },
      },
      sounds = {},
      variables = { touching = false, dist = 0, mx = 0, my = 0 },
      lists = {},
      procedures = {},
      scripts = {
        scratch.when_green_flag(function(self)
          while true do
            self.vars.touching = self:touching("_mouse_")
            self.vars.dist = self:distance_to("_mouse_")
            self.vars.mx = scratch.mouse_x()
            self.vars.my = scratch.mouse_y()
            scratch.yield()
          end
        end),
      },
    },
    {
      name = "Button",
      x = -100, y = -100,
      direction = 90, size = 100, visible = true, draggable = false,
      rotation_style = "all around",
      layer_order = 3,
      current_costume = 0,
      volume = 100,
      costumes = {
        { name = "button", w = 60, h = 60, cx = 30, cy = 30 },
      },
      sounds = {},
      variables = { clicks = 0 },
      lists = {},
      procedures = {},
      scripts = {
        scratch.when_this_sprite_clicked(function(self)
          self.vars.clicks = self.vars.clicks + 1
          table.insert(scratch.stage.lists.log, "button")
        end),
      },
    },
    {
      name = "Mover",
      x = -120, y = 0,
      direction = 90, size = 100, visible = true, draggable = false,
      rotation_style = "all around",
      layer_order = 4,
      current_costume = 0,
      volume = 100,
      costumes = {
        { name = "mover", w = 40, h = 40, cx = 20, cy = 20 },
      },
      sounds = {},
      variables = { clicks = 0, dir = 1 },
      lists = {},
      procedures = {},
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.dir = 1
          while true do
            if self.x >= 120 then
              self.vars.dir = -1
            end
            if self.x <= -120 then
              self.vars.dir = 1
            end
            self:change_x(self.vars.dir * 10)
            scratch.yield()
          end
        end),
        scratch.when_this_sprite_clicked(function(self)
          self.vars.clicks = self.vars.clicks + 1
          table.insert(scratch.stage.lists.log, "mover")
        end),
      },
    },
    {
      name = "Draggable",
      x = 0, y = -100,
      direction = 90, size = 100, visible = true, draggable = false,
      rotation_style = "all around",
      layer_order = 5,
      current_costume = 0,
      volume = 100,
      costumes = {
        { name = "draggable", w = 40, h = 40, cx = 20, cy = 20 },
      },
      sounds = {},
      variables = { clicks = 0 },
      lists = {},
      procedures = {},
      scripts = {
        scratch.when_green_flag(function(self)
          self:set_drag_mode("draggable")
        end),
        scratch.when_this_sprite_clicked(function(self)
          self.vars.clicks = self.vars.clicks + 1
          table.insert(scratch.stage.lists.log, "draggable")
        end),
      },
    },
    {
      name = "Asker",
      x = 0, y = 150,
      direction = 90, size = 100, visible = true, draggable = false,
      rotation_style = "all around",
      layer_order = 6,
      current_costume = 0,
      volume = 100,
      costumes = {
        { name = "asker", w = 40, h = 40, cx = 20, cy = 20 },
      },
      sounds = {},
      variables = { asked = 0, answer = "", done = 0 },
      lists = {},
      procedures = {},
      scripts = {
        scratch.when_green_flag(function(self)
          scratch.wait(0.5)
          self.vars.asked = 1
          scratch.ask_and_wait("Name?")
          self.vars.answer = scratch.answer()
          self.vars.done = 1
          table.insert(scratch.stage.lists.log, "answer1:" .. self.vars.answer)
          scratch.wait(0.2)
          self.vars.asked = 2
          self:ask_and_wait("Color?")
          self.vars.answer = scratch.answer()
          self.vars.done = 2
          table.insert(scratch.stage.lists.log, "answer2:" .. self.vars.answer)
        end),
      },
    },
  },
}
