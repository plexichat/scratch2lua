-- Tests for scratch.mesh.

local mesh = require("scratch.mesh")
local util = require("scratch.util")

local IDENTITY = {
  1, 0, 0, 0,
  0, 1, 0, 0,
  0, 0, 1, 0,
  0, 0, 0, 1,
}

-- w = z, so a vertex at depth z projects with 1/z and the depth buffer has
-- something to order.
local DEPTH = {
  1, 0, 0, 0,
  0, 1, 0, 0,
  0, 0, 1, 0,
  0, 0, 1, 0,
}

local function vertex(x, y, z, u, v)
  return { x = x, y = y, z = z, u = u or 0, v = v or 0 }
end

-- A texture whose red channel is the column index, so a sample says exactly
-- which texel it read.
local function column_texture(width, height)
  local pixels = {}
  for row = 0, height - 1 do
    for col = 0, width - 1 do
      pixels[row * width + col + 1] = util.rgba(col, row, 0, 255)
    end
  end
  return { w = width, h = height, pixels = pixels }
end

return function(h)
  h.group("mesh: new")
  local defaults = mesh.new()
  h.eq(defaults.width, 480, "default width")
  h.eq(defaults.height, 360, "default height")
  h.eq(defaults.resolution, 3, "default resolution")
  h.eq(defaults.cols, 160, "default columns")
  h.eq(defaults.rows, 120, "default rows")
  h.eq(defaults.cull, "back", "default cull")
  h.eq(defaults.wrap, "repeat", "default wrap")
  h.eq(defaults.matrix, IDENTITY, "default matrix")
  local custom = mesh.new{ width = 100, height = 50, resolution = 7 }
  h.eq(custom.cols, 15, "columns round up")
  h.eq(custom.rows, 8, "rows round up")
  h.fails(function() mesh.new{ resolution = 0 } end, "zero resolution")
  h.fails(function() mesh.new{ width = -1 } end, "negative width")
  h.fails(function() mesh.new{ near = 5, far = 1 } end, "far before near")
  h.fails(function() mesh.new{ cull = "sideways" } end, "bad cull")
  h.fails(function() mesh.new{ wrap = "mirror" } end, "bad wrap")

  h.group("mesh: sample")
  local texture = column_texture(4, 2)
  local function texel(u, v, wrap)
    local r, g = util.unpack_rgba(mesh.sample(texture, u, v, wrap))
    return r, g
  end
  local r, g = texel(0, 0)
  h.eq(r, 0, "top left column")
  h.eq(g, 0, "top left row")
  r, g = texel(0.9, 0)
  h.eq(r, 3, "last column")
  h.eq(g, 0, "last column row")
  r, g = texel(0, 0.9)
  h.eq(r, 0, "last row column")
  h.eq(g, 1, "last row")
  r, g = texel(0.9, 0.9)
  h.eq(r, 3, "bottom right column")
  h.eq(g, 1, "bottom right row")
  r = texel(1.2, 0)
  h.eq(r, 0, "repeat wraps u")
  r = texel(-0.1, 0)
  h.eq(r, 3, "repeat wraps negative u")
  r = texel(1.2, 0, "clamp")
  h.eq(r, 3, "clamp u")
  r = texel(-0.1, 0, "clamp")
  h.eq(r, 0, "clamp low u")
  h.eq(mesh.sample(texture, 0 / 0, 0), nil, "NaN u")
  h.eq(mesh.sample(nil, 0, 0), nil, "nil texture")
  h.eq(mesh.sample({ w = 0, h = 0 }, 0, 0), nil, "empty texture")
  h.eq(mesh.sample(function(u) return u * 10 end, 0.5, 0), 5, "function texture")
  local flat = { 11, 22, 33, 44, w = 2, h = 2 }
  h.eq(mesh.sample(flat, 0.9, 0.9), 44, "flat array texture")

  h.group("mesh: clipping")
  local near = mesh.clip_near({
    { x = 0, y = 0, z = 0, w = 1, u = 0, v = 0 },
    { x = 1, y = 0, z = 0, w = 0.05, u = 1, v = 0 },
    { x = 0, y = 1, z = 0, w = 1, u = 0, v = 1 },
  }, 0.1)
  h.eq(#near, 4, "near clip adds two vertices")
  local saw_near = false
  for i = 1, #near do
    if math.abs(near[i].w - 0.1) < 1e-9 then
      saw_near = true
    end
  end
  h.ok(saw_near, "clipped vertices sit on the near plane")
  local inside = mesh.clip_near({
    { x = 0, y = 0, z = 0, w = 1 },
    { x = 1, y = 0, z = 0, w = 1 },
    { x = 0, y = 1, z = 0, w = 1 },
  }, 0.1)
  h.eq(#inside, 3, "fully visible triangle is unchanged")
  local behind = mesh.clip_near({
    { x = 0, y = 0, z = 0, w = 0.01 },
    { x = 1, y = 0, z = 0, w = 0.01 },
    { x = 0, y = 1, z = 0, w = 0.01 },
  }, 0.1)
  h.eq(#behind, 0, "fully clipped triangle is empty")

  local rect = mesh.clip_rect({
    { x = -10, y = 0 },
    { x = 10, y = 0 },
    { x = 0, y = 10 },
  }, 0, -100, 100, 100)
  h.eq(#rect, 4, "rect clip adds a vertex")
  local min_x = math.huge
  for i = 1, #rect do
    if rect[i].x < min_x then
      min_x = rect[i].x
    end
  end
  h.eq(min_x, 0, "rect clip lands on the edge")

  h.group("mesh: projection")
  local renderer = mesh.new{ resolution = 3, matrix = IDENTITY }
  local clip = renderer:project(0.5, -0.25, 2)
  h.eq(clip.x, 0.5, "clip x")
  h.eq(clip.y, -0.25, "clip y")
  h.eq(clip.z, 2, "clip z")
  h.eq(clip.w, 1, "clip w")
  local screen = renderer:to_screen(clip)
  h.eq(screen.x, 120, "screen x")
  h.eq(screen.y, -45, "screen y")
  h.eq(screen.invw, 1, "screen inverse w")
  renderer:set_matrix(DEPTH)
  local depth_clip = renderer:project(1, 0, 2)
  h.eq(depth_clip.w, 2, "w follows z")
  h.eq(renderer:to_screen(depth_clip).invw, 0.5, "inverse w")
  h.fails(function() renderer:set_matrix({ 1, 2, 3 }) end, "short matrix")

  h.group("mesh: raster")
  local flat = mesh.new{ resolution = 3, matrix = IDENTITY }
  flat:clear()
  local painted = flat:draw_triangle(
      vertex(0, 0, 0), vertex(0.2, 0, 0), vertex(0, 0.2, 0), nil,
      { color = util.rgba(10, 20, 30, 255) })
  h.ok(painted > 0, "triangle paints cells")
  h.eq(flat.stats.triangles, 1, "one triangle drawn")
  h.eq(flat:pixel(80, 60), util.rgba(10, 20, 30, 255), "bottom row first cell")
  h.eq(flat:pixel(96, 60), util.rgba(10, 20, 30, 255), "bottom row last cell")
  h.eq(flat:pixel(97, 60), nil, "past the right edge")
  h.eq(flat:pixel(80, 72), util.rgba(10, 20, 30, 255), "apex cell")
  h.eq(flat:pixel(80, 73), nil, "above the apex")
  h.eq(flat:pixel(-1, 0), nil, "out of range read")
  h.ok(flat:depth_at(80, 60) > 0, "depth recorded")

  h.group("mesh: culling")
  local function draw_wound(winding, cull)
    local r = mesh.new{ resolution = 3, matrix = IDENTITY, cull = cull }
    r:clear()
    local a = vertex(0, 0, 0)
    local b = vertex(0.2, 0, 0)
    local c = vertex(0, 0.2, 0)
    if winding == "cw" then
      b, c = c, b
    end
    r:draw_triangle(a, b, c, nil, { color = 0xFFFFFF * 256 + 255 })
    return r
  end
  h.eq(draw_wound("ccw", "back").stats.triangles, 1, "counter-clockwise is front")
  h.eq(draw_wound("cw", "back").stats.triangles, 0, "clockwise is culled")
  h.eq(draw_wound("cw", "back").stats.culled, 1, "cull counted")
  h.eq(draw_wound("cw", "front").stats.triangles, 1, "front cull keeps clockwise")
  h.eq(draw_wound("ccw", "front").stats.triangles, 0, "front cull drops counter-clockwise")
  h.eq(draw_wound("cw", "none").stats.triangles, 1, "no culling")

  h.group("mesh: depth buffer")
  local depth = mesh.new{ resolution = 3, matrix = DEPTH }
  depth:clear()
  local far = util.rgba(200, 0, 0, 255)
  local close = util.rgba(0, 200, 0, 255)
  depth:draw_triangle(vertex(-2, -2, 2), vertex(2, -2, 2), vertex(0, 2, 2),
      nil, { color = far })
  depth:draw_triangle(vertex(-1, -1, 1), vertex(1, -1, 1), vertex(0, 1, 1),
      nil, { color = close })
  h.eq(depth:pixel(80, 60), close, "nearer triangle wins when drawn second")
  depth:clear()
  depth:draw_triangle(vertex(-1, -1, 1), vertex(1, -1, 1), vertex(0, 1, 1),
      nil, { color = close })
  depth:draw_triangle(vertex(-2, -2, 2), vertex(2, -2, 2), vertex(0, 2, 2),
      nil, { color = far })
  h.eq(depth:pixel(80, 60), close, "nearer triangle wins when drawn first")
  h.eq(depth.stats.triangles, 2, "both triangles drawn")

  h.group("mesh: perspective correct sampling")
  local textured = mesh.new{ resolution = 3, matrix = DEPTH }
  textured:clear()
  local columns = column_texture(256, 256)
  textured:draw_triangle(
      vertex(0, 0, 1, 0, 0),
      vertex(1, 0, 2, 1, 0),
      vertex(0, 1, 1, 0, 0),
      columns)
  local sampled = textured:pixel(93, 80)
  h.ok(sampled ~= nil, "perspective triangle paints the probe cell")
  if sampled ~= nil then
    local column = util.unpack_rgba(sampled)
    -- Barycentric weights at the cell's sample point (39, 60) are
    -- 0.341667, 0.325 and 0.333333; 1/w is 1, 0.5 and 1, and u/w is 0, 0.5
    -- and 0, so u = 0.1625 / 0.8375 = 0.19403 and the texel is 49.
    h.eq(column, 49, "perspective correct texel")
  end

  h.group("mesh: present")
  local present = mesh.new{ resolution = 3, matrix = IDENTITY }
  present:clear()
  present:draw_triangle(vertex(0, 0, 0), vertex(0.2, 0, 0), vertex(0, 0.2, 0),
      nil, { color = util.rgba(255, 0, 0, 255) })
  local target = h.fake_target()
  local strokes = present:present(target)
  h.ok(strokes > 0, "present draws strokes")
  h.eq(#target.segments, strokes, "one segment per stroke")
  h.eq(target.pen_size, 3 * 1.1, "pen size is the cell size plus a tenth")
  h.eq(target.segments[1].color, 0xFF0000, "pen colour drops alpha")
  h.eq(target.segments[1].y1, target.segments[1].y2, "strokes are horizontal")
  h.eq(target.down, false, "present leaves the pen up")
  local first = target.segments[1]
  h.eq(first.x1, -240 + 80 * 3 + 1.5, "stroke starts at a cell centre")
  h.eq(first.x2, -240 + 96 * 3 + 1.5, "stroke ends at a cell centre")
  local silhouette = h.fake_target()
  present:present(silhouette, { color = 0x00FF00, size = 2 })
  h.eq(silhouette.pen_size, 2, "pen size override")
  h.eq(#silhouette.segments, 13, "silhouette merges each row into one stroke")
  h.eq(silhouette.segments[1].color, 0x00FF00, "silhouette colour")
  local alpha = h.fake_target()
  present:present(alpha, { alpha = 128 })
  h.eq(alpha.segments[1].color, 128 * 16777216 + 0xFF0000,
       "alpha becomes the pen transparency byte")

  h.group("mesh: draw")
  local bulk = mesh.new{ resolution = 3, matrix = IDENTITY }
  bulk:clear()
  local vertices = {
    vertex(0, 0, 0), vertex(0.2, 0, 0), vertex(0, 0.2, 0),
    vertex(0.5, 0.5, 0), vertex(0.7, 0.5, 0), vertex(0.5, 0.7, 0),
  }
  local triangles = { { 1, 2, 3 }, { 4, 5, 6 }, { 1, 2, 99 } }
  local count = bulk:draw(vertices, triangles, nil, { color = 0xFFFFFF * 256 + 255 })
  h.ok(count > 0, "draw paints")
  h.eq(bulk.stats.triangles, 2, "missing indices are skipped")
  bulk:clear()
  local wrapped = bulk:draw({ vertices = vertices, triangles = { { 1, 2, 3 } } },
      { color = 0xFFFFFF * 256 + 255 })
  h.ok(wrapped > 0, "draw accepts a mesh table")

  h.group("mesh: from_obj")
  local obj = require("scratch.obj")
  local model = obj.parse([[
o wall
v 0 0 0
v 1 0 0
v 1 1 0
v 0 1 0
vt 0 0
vt 1 0
vt 1 1
vt 0 1
f 1/1 2/2 3/3 4/4
o floor
f 1/1 2/2 3/3
]])
  local built = mesh.from_obj(model)
  h.eq(#built.vertices, 7, "one vertex per face corner")
  h.eq(#built.triangles, 3, "quad fans into two triangles")
  h.eq(built.triangles[1][1], 1, "first triangle starts at the first corner")
  h.eq(built.triangles[2][1], 1, "second triangle reuses the first corner")
  h.eq(built.triangles[3][1], 5, "second object starts at its own corner")
  h.eq(built.vertices[3].u, 1, "uv carried through")
  h.eq(built.vertices[3].v, 1, "uv v carried through")
  h.eq(built.triangles[1].material, nil, "no material")
  h.eq(built.triangles[1].object, "wall", "triangle object")
  h.eq(#built.objects, 2, "two objects")
  h.eq(built.objects[1].name, "wall", "first object name")
  h.eq(built.objects[1].first_triangle, 1, "first object start")
  h.eq(built.objects[1].triangle_count, 2, "first object triangles")
  h.eq(built.objects[2].first_triangle, 3, "second object start")
  h.eq(built.objects[2].triangle_count, 1, "second object triangles")
  local flipped = mesh.from_obj(model, { uv_flip = "v" })
  h.eq(flipped.vertices[3].v, 0, "uv flip")
  local empty = mesh.from_obj(nil)
  h.eq(#empty.vertices, 0, "nil model gives an empty mesh")

  h.group("mesh: real runtime")
  local loaded, scratch = pcall(require, "scratch")
  if loaded then
    local live = mesh.new{ resolution = 3, matrix = IDENTITY }
    live:clear()
    live:draw_triangle(vertex(0, 0, 0), vertex(0.2, 0, 0), vertex(0, 0.2, 0),
        nil, { color = util.rgba(255, 0, 0, 255) })
    local project = scratch.project{
      stage = {
        costumes = { { name = "backdrop", asset = "", resolution = 1 } },
        variables = {}, lists = {}, scripts = {},
      },
      sprites = { {
        name = "Pen", x = 0, y = 0, direction = 90, size = 100,
        visible = true, draggable = false, rotation_style = "all around",
        layer_order = 1, current_costume = 0, volume = 100,
        costumes = { { name = "icon", asset = "", resolution = 1 } },
        sounds = {}, variables = {}, lists = {}, procedures = {},
        scripts = {
          scratch.when_green_flag(function(self)
            live:present(self)
          end),
        },
      } },
    }
    local frame
    scratch.run(project, {
      frames = 1,
      trace_pen = "full",
      trace = function(snapshot) frame = snapshot end,
    })
    h.ok(frame ~= nil and type(frame.pen) == "table", "runtime produced a frame")
    if frame ~= nil and type(frame.pen) == "table" then
      local pen = scratch.pen_entries(frame)
      h.ok(#pen > 0, "present draws through the runtime's pen")
      h.eq(pen[1].color, 0xFF0000, "runtime pen colour")
      h.eq(pen[1].size, 3 * 1.1, "runtime pen size")
      h.eq(pen[1].y1, pen[1].y2, "runtime stroke is horizontal")
    end
  end
end
