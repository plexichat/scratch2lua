-- Pen Garden: a native-Lua Scratch project used by the end-to-end test.
--
-- It exercises the documented project format and stdlib across four targets:
-- stage backdrops and hats, pen drawing with warp and non-warp custom blocks,
-- clones, broadcasts, lists, operators, sensing and looks.  Every loop yields
-- once per iteration so the Lua runtime and scratch-vm advance in lockstep.
local scratch = require("scratch")

local PETALS = 6
local BASE_RADIUS = 40
local SPAWN_COUNT = 3

return scratch.project{
  name = "Pen Garden",
  fps = 30,
  broadcasts = { "setup", "draw", "spawn", "pulse" },
  stage = {
    costumes = {
      { name = "Dusk", w = 480, h = 360, cx = 240, cy = 180 },
      { name = "Dawn", w = 480, h = 360, cx = 240, cy = 180 },
    },
    sounds = {},
    variables = {
      score = 0,
      phase = 0,
      ticks = 0,
      clones_alive = 0,
      total = 0,
      last_key = "",
      timer_hit = 0,
    },
    lists = {
      log = {},
      trail = {},
    },
    scripts = {
      scratch.when_green_flag(function(stage)
        scratch.reset_timer()
        stage.vars.score = 0
        stage.vars.phase = 0
        stage.vars.ticks = 0
        stage.vars.clones_alive = 0
        stage.vars.total = 0
        stage.vars.last_key = ""
        stage.vars.timer_hit = 0
        stage.lists.log = {}
        stage.lists.trail = {}
        stage:switch_backdrop("Dusk")
        scratch.broadcast("setup")
        scratch.wait(0.3)
        scratch.broadcast_and_wait("draw")
        stage.vars.phase = 1
        while true do
          stage.vars.ticks = stage.vars.ticks + 1
          if stage.vars.ticks % 5 == 0 then
            table.insert(stage.lists.log, "tick" .. stage.vars.ticks)
          end
          if stage.vars.ticks == 12 then
            stage:switch_backdrop("Dawn")
          end
          scratch.yield()
        end
      end),
      scratch.when_broadcast("setup", function(stage)
        table.insert(stage.lists.log, "setup")
        stage.vars.total = 0
      end),
      scratch.when_backdrop_switches_to("Dawn", function(stage)
        table.insert(stage.lists.log, "dawn")
        stage.vars.phase = 2
      end),
      scratch.when_greater_than("timer", 0.5, function(stage)
        stage.vars.timer_hit = 1
        table.insert(stage.lists.log, "timer")
      end),
      scratch.when_stage_clicked(function(stage)
        stage.vars.score = stage.vars.score + 1
        table.insert(stage.lists.log, "click")
      end),
    },
  },
  sprites = {
    {
      name = "Painter",
      x = -60, y = 0, direction = 90, size = 100, visible = true,
      rotation_style = "all around", layer_order = 2,
      costumes = {
        { name = "brush", w = 16, h = 16, cx = 8, cy = 8 },
        { name = "brush2", w = 16, h = 16, cx = 8, cy = 8 },
        { name = "brush3", w = 16, h = 16, cx = 8, cy = 8 },
      },
      sounds = {},
      variables = {
        steps = 0,
        hue = 0,
        drawn = 0,
        active = 0,
        k = 0,
        path_text = "",
      },
      lists = { path = {} },
      procedures = {
        draw_petal = {
          proccode = "draw petal %s sides radius %s hue %s",
          params = {
            { name = "sides", type = "number", default = 6 },
            { name = "radius", type = "number", default = 40 },
            { name = "hue", type = "number", default = 50 },
          },
          warp = true,
          body = function(self, sides, radius, hue)
            self:set_pen_color_param("color", hue)
            self:set_pen_color_param("saturation", 80)
            self:set_pen_color_param("brightness", 90)
            self:set_pen_size(3)
            self:pen_down()
            for _ = 1, sides do
              self:move(radius * 2 / sides)
              self:turn_right(360 / sides)
              scratch.yield()
            end
            self:pen_up()
            self:stamp()
            self.vars.steps = self.vars.steps + sides
            table.insert(self.lists.path, sides)
          end,
        },
        spiral = {
          proccode = "spiral turns %s step %s",
          params = {
            { name = "turns", type = "number", default = 3 },
            { name = "step", type = "number", default = 8 },
          },
          warp = false,
          body = function(self, turns, step)
            self.vars.k = 0
            for _ = 1, turns * 4 do
              self.vars.k = self.vars.k + 1
              self:move(step + self.vars.k)
              self:turn_right(24)
              self:change_pen_color_param("color", 3)
              self:change_pen_size(1)
              self.lists.path[#self.lists.path + 1] = self.vars.k
              scratch.yield()
            end
          end,
        },
        record = {
          proccode = "record %s value %s",
          params = {
            { name = "label", type = "number", default = "" },
            { name = "value", type = "number", default = 0 },
          },
          warp = true,
          body = function(self, label, value)
            table.insert(scratch.stage.lists.log, label .. "=" .. value)
          end,
        },
        toggle = {
          proccode = "toggle %b",
          params = { { name = "flag", type = "boolean", default = "false" } },
          warp = true,
          body = function(self, flag)
            if flag then
              self.vars.active = 1
            else
              self.vars.active = 0
            end
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          self:pen_clear()
          self:goto_xy(-60, 0)
          self.direction = 90
          self.size = 100
          self:switch_costume("brush")
          self:set_pen_size(3)
          self:set_pen_hue(50)
          self:change_pen_hue(5)
          self:set_pen_shade(40)
          self:change_pen_shade(5)
          self:go_forward_backward(1)
          self.vars.steps = 0
          self.vars.drawn = 0
          self.vars.k = 0
          self.vars.path_text = ""
          self.lists.path = {}
          self:draw_petal(PETALS, BASE_RADIUS, 35)
          self:spiral(2, 6)
          self.lists.path[1] = 99
          self.vars.path_text = table.concat(self.lists.path, " ")
          self:record("steps", self.vars.steps)
          self:toggle(true)
          self:say("garden ready")
          self.vars.drawn = 1
          scratch.broadcast("spawn")
        end),
        scratch.when_broadcast("draw", function(self)
          self:goto_xy(-60, 0)
          self.direction = 90
          self:draw_petal(4, 30, 70)
          self:record("draw", self.vars.steps)
        end),
        scratch.when_broadcast("pulse", function(self)
          self:change_size(10)
          self:set_effect("color", 25)
          self:next_costume()
          scratch.wait(0.1)
          self:clear_graphic_effects()
          self:change_size(-10)
          self:think("pulse")
        end),
        scratch.when_key_pressed("space", function(self)
          self.vars.hue = self.vars.hue + 10
          self:set_effect("ghost", 20)
          self:record("space", self.vars.hue)
          scratch.broadcast("pulse")
        end),
      },
    },
    {
      name = "Orbiter",
      x = 0, y = 0, direction = 90, size = 100, visible = true,
      rotation_style = "all around", layer_order = 3,
      costumes = {
        { name = "orb", w = 12, h = 12, cx = 6, cy = 6 },
        { name = "orb2", w = 12, h = 12, cx = 6, cy = 6 },
      },
      sounds = {},
      variables = {
        id = 0,
        angle = 0,
        speed = 0,
        radius = 0,
        laps = 0,
        step = 0,
        spawned = 0,
      },
      lists = { marks = {} },
      procedures = {
        orbit = {
          proccode = "orbit radius %s speed %s steps %s",
          params = {
            { name = "radius", type = "number", default = 40 },
            { name = "speed", type = "number", default = 20 },
            { name = "steps", type = "number", default = 6 },
          },
          warp = false,
          body = function(self, radius, speed, steps)
            self.vars.radius = radius
            self.vars.speed = speed
            self.vars.step = 0
            for _ = 1, steps do
              self.vars.step = self.vars.step + 1
              self.vars.angle = self.vars.angle + speed
              self:goto_xy(radius * scratch.mathop("cos", self.vars.angle),
                radius * scratch.mathop("sin", self.vars.angle))
              table.insert(self.lists.marks, self.vars.step)
              table.insert(scratch.stage.lists.trail, self.vars.id)
              scratch.yield()
            end
          end,
        },
        countdown = {
          proccode = "countdown %s",
          params = { { name = "n", type = "number", default = 0 } },
          warp = true,
          body = function(self, n)
            if n > 0 then
              self.vars.laps = self.vars.laps + 1
              self:countdown(n - 1)
            end
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          self.x = 0
          self.y = 0
          self.direction = 90
          self.size = 100
          self.visible = true
          self:set_rotation_style("left-right")
          self:show()
          self:switch_costume("orb")
          self.vars.id = 0
          self.vars.angle = 0
          self.vars.laps = 0
          self.vars.spawned = 0
          self.lists.marks = {}
          self:glide_to_xy(0.2, 20, 150)
          self:point_towards("Painter")
          self:turn_left(15)
          self:change_y(5)
          self:countdown(3)
          self:say("orbiter")
          self.direction = 80
          while true do
            self:move(8)
            self:bounce_on_edge()
            scratch.yield()
          end
        end),
        scratch.when_broadcast("spawn", function(self)
          self.vars.spawned = 0
          for _ = 1, SPAWN_COUNT do
            self.vars.spawned = self.vars.spawned + 1
            self.vars.id = self.vars.spawned
            self.vars.angle = self.vars.spawned * 60
            self:create_clone("_myself_")
            scratch.yield()
          end
        end),
        scratch.when_cloned(function(self)
          scratch.stage.vars.clones_alive = scratch.stage.vars.clones_alive + 1
          self:set_size(50 + self.vars.id * 10)
          self:switch_costume("orb2")
          self:set_pen_color(0x3366FF)
          self:set_pen_size(2)
          self:pen_down()
          self:orbit(40 + self.vars.id * 15, 20 + self.vars.id * 5, 6)
          self:pen_up()
          scratch.stage.vars.clones_alive = scratch.stage.vars.clones_alive - 1
          self:delete_clone()
        end),
        scratch.when_broadcast("pulse", function(self)
          self:set_effect("whirl", 30)
          scratch.wait(0.1)
          self:clear_graphic_effects()
        end),
        scratch.when_key_pressed("right arrow", function(self)
          self:change_x(10)
          self:set_effect("brightness", 20)
          self:hide()
          scratch.stage.vars.last_key = "right"
          self:say_for("right", 0.1)
        end),
        scratch.when_key_pressed("left arrow", function(self)
          self:change_x(-10)
          self:clear_graphic_effects()
          self:show()
          scratch.stage.vars.last_key = "left"
          self:think_for("left", 0.1)
        end),
      },
    },
    {
      name = "HUD",
      x = 120, y = 120, direction = 90, size = 80, visible = true,
      rotation_style = "don't rotate", layer_order = 1,
      costumes = {
        { name = "hud", w = 20, h = 20, cx = 10, cy = 10 },
        { name = "hud2", w = 20, h = 20, cx = 10, cy = 10 },
      },
      sounds = {
        { name = "blip", rate = 22050, samples = 2205 },
      },
      variables = {
        display = "",
        clicks = 0,
        last = "",
        seen_x = 0,
        seen_y = 0,
        near = 0,
        painter_x = 0,
        calc = 0,
        roll = 0,
        word = "",
        dist = 0,
        clock = 0,
        down = false,
        k = 0,
        costume = 0,
        backdrop = 0,
        vol = 0,
        sz = 0,
        hx = 0,
        hy = 0,
        hd = 0,
        has_setup = 0,
        dawn_at = 0,
      },
      lists = { history = {} },
      procedures = {
        announce = {
          proccode = "announce %s",
          params = { { name = "text", type = "number", default = "" } },
          warp = true,
          body = function(self, text)
            self:say(text)
            table.insert(scratch.stage.lists.log, "announce:" .. text)
          end,
        },
        summarize = {
          proccode = "summarize %s and %s",
          params = {
            { name = "a", type = "number", default = 0 },
            { name = "b", type = "number", default = 0 },
          },
          warp = true,
          body = function(self, a, b)
            self.vars.display = a .. "/" .. b
            self:say(self.vars.display)
          end,
        },
        check_mouse = {
          proccode = "check mouse",
          params = {},
          warp = true,
          body = function(self)
            self.vars.seen_x = scratch.mouse_x()
            self.vars.seen_y = scratch.mouse_y()
            self.vars.painter_x = self:of("x position", "Painter")
            self.vars.dist = self:distance_to("Orbiter")
            self.vars.clock = scratch.timer()
            self.vars.down = scratch.mouse_down()
            self.vars.costume = self.costume_number
            self.vars.backdrop = self.backdrop_number
            self.vars.vol = self.volume
            self.vars.sz = self.size
            self.vars.hx = self.x
            self.vars.hy = self.y
            self.vars.hd = self.direction
            if self:touching("_mouse_") then
              self.vars.near = 1
            else
              self.vars.near = 0
            end
          end,
        },
        wait_frames = {
          proccode = "wait frames %s",
          params = { { name = "n", type = "number", default = 1 } },
          warp = false,
          body = function(self, n)
            self.vars.k = 0
            repeat
              self.vars.k = self.vars.k + 1
              scratch.yield()
            until self.vars.k >= n
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          self:goto_xy(120, 120)
          self:switch_costume("hud")
          self.size = 80
          self:set_volume(80)
          self:go_to_front_back("front")
          self.vars.display = ""
          self.vars.clicks = 0
          self.vars.last = ""
          self.vars.near = 0
          self.vars.k = 0
          self.vars.has_setup = 0
          self.vars.dawn_at = 0
          self.lists.history = {}
          self.vars.calc = math.floor(7 / 2) + math.sqrt(16) + scratch.abs(-5) +
            scratch.round(2.6) + math.floor(math.pi * 100)
          self.vars.roll = scratch.random(1, 6)
          self.vars.word = scratch.join(scratch.letter_of(2, "garden"),
            scratch.length("garden"))
          if scratch.contains("garden", "den") then
            self.vars.last = "found"
          else
            self.vars.last = "missing"
          end
          self:announce("ready")
          while true do
            self:check_mouse()
            if scratch.stage.vars.phase == 0 then
              self.vars.display = "boot"
            elseif scratch.stage.vars.phase == 1 then
              self.vars.display = "grow"
            else
              self.vars.display = "dawn"
            end
            self:say(self.vars.display)
            if scratch.key_pressed("space") then
              self:set_effect("color", 30)
            else
              self:clear_graphic_effects()
            end
            if scratch.list_contains(scratch.stage.lists.log, "setup") then
              self.vars.has_setup = 1
            else
              self.vars.has_setup = 0
            end
            self.vars.dawn_at = scratch.list_index_of(scratch.stage.lists.log, "dawn")
            scratch.yield()
          end
        end),
        scratch.when_broadcast("pulse", function(self)
          self.vars.clicks = self.vars.clicks + 1
          table.insert(self.lists.history, self.vars.clicks)
          if #self.lists.history > 1 then
            table.remove(self.lists.history, 1)
          end
          self.vars.last = "pulse" .. self.vars.clicks
          self:announce("pulse" .. self.vars.clicks)
          self:summarize(self.vars.clicks, scratch.stage.vars.score)
          self:change_volume(-5)
          self:change_effect("brightness", 10)
          self:play_sound("blip")
          self:set_sound_effect("pitch", 10)
          self:change_sound_effect("pan", 5)
          self:clear_sound_effects()
          self:think("pulse")
          self:wait_frames(2)
          self:play_sound_until_done("blip")
          self:announce("after")
        end),
      },
    },
  },
}
