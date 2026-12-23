-- Verify scratch.obj and scratch.mesh against Mast 3D's own loader and filler.
--
--   lua tests/stdlib_ext/mast3d_parity.lua [decompile-dir]
--
-- The decompile is 1.3 MB of model data, so it is not committed and this is a
-- standalone harness rather than part of the default suite.  It runs the
-- project's own sprites/obj_loader.lua, sprites/processor.lua and
-- sprites/TexturedFiller.lua under the real runtime, then parses and renders
-- the same data with scratch.obj and scratch.mesh and compares the results.
--
-- The loader's split_face yields once per character, which is why the project
-- takes a long time to load; the harness stubs scratch.yield while the loader
-- runs so it finishes in one pass.  Yielding has no effect on the lists the
-- loader produces, only on how many frames it takes to produce them.

local script = (arg and arg[0]) or "tests/stdlib_ext/mast3d_parity.lua"
local root = script:match("^(.*)[/\\]tests[/\\]stdlib_ext[/\\]mast3d_parity%.lua$")
if root == nil or root == "" then
  root = "."
end
package.path = root .. "/stdlib/?.lua;" .. root .. "/stdlib/?/init.lua;"
    .. package.path

local decompile = (arg and arg[1]) or ((os.getenv("HOME") or ".")
    .. "/.capy/work/mast3d-3d3")
package.path = decompile .. "/?.lua;" .. package.path

local scratch = require("scratch")
local obj = require("scratch.obj")
local mesh = require("scratch.mesh")
local util = require("scratch.util")

local passed, failed = 0, 0
local failures = {}

local function check(condition, message)
  if condition then
    passed = passed + 1
  else
    failed = failed + 1
    failures[#failures + 1] = message
  end
  return condition
end

local function check_equal(actual, expected, message)
  return check(actual == expected, message .. " (actual=" .. tostring(actual)
      .. ", expected=" .. tostring(expected) .. ")")
end

local function read_file(path)
  local handle = io.open(path, "rb")
  if handle == nil then
    return nil
  end
  local text = handle:read("*a")
  handle:close()
  return text
end

if read_file(decompile .. "/sprites/obj_loader.lua") == nil then
  io.write("SKIP mast3d parity: no decompile at " .. decompile .. "\n")
  os.exit(0)
end

-- The project's stage defaults, from stage.lua.
local CAM = {
  x = -0.65, y = 0.0734, z = 1.65,
  rot_x = 70, rot_z = 287,
  f = 0.7002075382303581,
  resolution = 3,
  zclip = 0.1,
  region = "pod",
}

local WIDTH, HEIGHT = 480, 360

-- A synthetic 256x256 texture, so both renderers sample identical colours.
-- The project's own textures come from a compressed text image; the filler
-- only cares that the pixels are the same for both.  The project's
-- "loaded textures" list holds pen colours (0xRRGGBB); the renderer's colour
-- buffer holds assets-style packed pixels (r g b a), so both are built from
-- the same channels.
local function build_texture()
  local width, height = 256, 256
  local pixels = {}
  local pen_colors = {}
  for row = 0, height - 1 do
    for col = 0, width - 1 do
      local r = (col * 3) % 256
      local g = (row * 5) % 256
      local b = ((col + row) * 7) % 256
      local index = row * width + col + 1
      pixels[index] = util.rgba(r, g, b, 255)
      pen_colors[index] = util.rgb(r, g, b)
    end
  end
  return { w = width, h = height, pixels = pixels, pen_colors = pen_colors }
end

local texture = build_texture()

local function load_sprite(name)
  local chunk = assert(loadfile(decompile .. "/sprites/" .. name .. ".lua"))
  return chunk()
end

local loader = load_sprite("obj_loader")
local processor = load_sprite("processor")
local filler = load_sprite("TexturedFiller")

local captured = {}

local function append_script(sprite, hat)
  sprite.scripts[#sprite.scripts + 1] = hat
end

append_script(loader, scratch.when_broadcast("parity load", function(self)
  if #self.lists.f == 0 then
    self:cache_WORLD_obj()
  end
  self:load_region_geometry_from_obj_file(CAM.region)
end))

append_script(processor, scratch.when_broadcast("parity project", function(self)
  self:project_vertices()
end))

-- The project's Inner_Fill calls "stop this script" when a triangle's middle
-- vertex is above the top of the stage. Inside a custom procedure that ends
-- only the procedure and resumes the caller, so the render continues. The
-- first pass runs with that behaviour intact; a second pass re-renders the
-- full frame for comparison.

append_script(filler, scratch.when_broadcast("parity render", function(self)
  self:INTERNAL_Internal_Setup()
  self:render_textured_scene()
  scratch.stage:set_var("parity first tris", scratch.stage.vars["rendered tris"])
end))

append_script(filler, scratch.when_broadcast("parity render full", function(self)
  self:INTERNAL_Internal_Setup()
  self:render_textured_scene()
  scratch.stage:set_var("parity full tris", scratch.stage.vars["rendered tris"])
end))

-- A second green-flag thread waits a couple of frames, so the harness can
-- snapshot the truncated frame before the full one runs.
append_script(filler, scratch.when_green_flag(function(self)
  scratch.wait(0.05)
  scratch.broadcast("parity render full")
end))

append_script(loader, scratch.when_broadcast("parity capture", function(self)
  captured.loader = self
end))

append_script(filler, scratch.when_broadcast("parity capture", function(self)
  captured.filler = self
end))

append_script(loader, scratch.when_green_flag(function(self)
  scratch.broadcast("parity load")
  scratch.broadcast("parity project")
  scratch.broadcast("parity render")
  scratch.broadcast("parity capture")
end))

local project = scratch.project{
  stage = {
    costumes = { { name = "backdrop", asset = "", resolution = 1 } },
    variables = {
      ["cam x"] = CAM.x, ["cam y"] = CAM.y, ["cam z"] = CAM.z,
      ["cam rot x"] = CAM.rot_x, ["cam rot z"] = CAM.rot_z,
      f = CAM.f,
      ["DISPLAY: Resolution"] = CAM.resolution,
      zclip = CAM.zclip,
      region = CAM.region,
      ["render mode"] = "normal",
      ["3D: This Frame"] = 0,
      ["rendered tris"] = 0,
      ["! dev"] = "0",
      ["wall dist"] = 0.35,
    },
    lists = {
      ["loaded textures"] = texture.pen_colors,
      ["loaded textures metadata"] = { "region_pod", 0, texture.w, texture.h },
      ["verts projected"] = {},
      ["verts cam space"] = {},
      ["verts extra data"] = {},
      verts = {},
      tris = {},
      ["floor tris"] = {},
      ["bounding boxes"] = {},
      boundaries = {},
      limits = {},
    },
    scripts = {},
  },
  sprites = { loader, processor, filler },
}

scratch.run(project, { frames = 0, trace_pen = "full" })

local real_yield = scratch.yield
scratch.yield = function() end
local started = os.clock()
scratch.step(project)
scratch.yield = real_yield
local elapsed = os.clock() - started
io.write(string.format("loaded and rendered in %.2f s\n", elapsed))

local first_pen = scratch.pen_entries(scratch.trace(project))
project._rt.pen_n = 0
project._rt.pen_segments = 0
project._rt.pen_stamp_n = 0
scratch.step(project)
scratch.step(project)
scratch.step(project)
local full_pen = scratch.pen_entries(scratch.trace(project))

local function live_lists(target)
  if target == nil then
    return nil
  end
  if target.lists ~= nil then
    return target.lists
  end
  return target
end

local loader_lists = live_lists(captured.loader)
local filler_lists = live_lists(captured.filler)
if loader_lists == nil or filler_lists == nil then
  io.write("FAIL mast3d parity: could not reach the project's lists\n")
  os.exit(1)
end

-- Part 1: OBJ parse parity ---------------------------------------------------

local lines = require("data.WORLD_obj")
local model, parse_error = obj.parse(table.concat(lines, "\n"))
check(model ~= nil, "obj.parse accepts WORLD.obj: " .. tostring(parse_error))
if model == nil then
  os.exit(1)
end

local stats = obj.stats(model)
check_equal(#loader_lists["v.x"], stats.vertices, "vertex count")
check_equal(#loader_lists["vt.u"], stats.uvs, "texture coordinate count")
check_equal(#loader_lists["vn.x"], stats.normals, "normal count")
check_equal(#loader_lists.f, stats.faces * 10, "face list length")

local vertex_mismatch = 0
for i = 1, stats.vertices do
  local vertex = model.vertices[i]
  if vertex.x ~= loader_lists["v.x"][i]
      or vertex.y ~= loader_lists["v.y"][i]
      or vertex.z ~= loader_lists["v.z"][i] then
    vertex_mismatch = vertex_mismatch + 1
  end
end
check_equal(vertex_mismatch, 0, "every vertex position matches")

local uv_mismatch = 0
for i = 1, stats.uvs do
  local uv = model.uvs[i]
  if uv.u ~= loader_lists["vt.u"][i] or uv.v ~= loader_lists["vt.v"][i] then
    uv_mismatch = uv_mismatch + 1
  end
end
check_equal(uv_mismatch, 0, "every texture coordinate matches")

local normal_mismatch = 0
for i = 1, stats.normals do
  local normal = model.normals[i]
  if normal.x ~= loader_lists["vn.x"][i]
      or normal.y ~= loader_lists["vn.y"][i]
      or normal.z ~= loader_lists["vn.z"][i] then
    normal_mismatch = normal_mismatch + 1
  end
end
check_equal(normal_mismatch, 0, "every normal matches")

local face_mismatch = 0
local quad_count = 0
for f = 1, stats.faces do
  local face = model.faces[f]
  local base = (f - 1) * 10
  if #face.v == 4 then
    quad_count = quad_count + 1
  end
  local expected = {
    face.v[1], face.vt and face.vt[1] or 0, face.vn and face.vn[1] or 0,
    face.v[2], face.vt and face.vt[2] or 0, face.vn and face.vn[2] or 0,
    face.v[3], face.vt and face.vt[3] or 0, face.vn and face.vn[3] or 0,
  }
  for i = 1, 9 do
    if loader_lists.f[base + i] ~= expected[i] then
      face_mismatch = face_mismatch + 1
      break
    end
  end
  if (face.material or "") ~= loader_lists.f[base + 10] then
    face_mismatch = face_mismatch + 1
  end
end
check_equal(face_mismatch, 0, "every face index triple and material matches")

-- The loader writes a four-entry directory record per object: "#", name, "",
-- and the face-list position where the object starts.
local directory = loader_lists["obj directory"]
check_equal(#directory, (#model.objects + 1) * 4, "object directory length")
local directory_mismatch = 0
for i = 1, #model.objects do
  local entry = model.objects[i]
  local base = (i - 1) * 4
  if directory[base + 1] ~= "#"
      or directory[base + 2] ~= entry.name
      or directory[base + 3] ~= ""
      or directory[base + 4] ~= (entry.first_face - 1) * 10 then
    directory_mismatch = directory_mismatch + 1
  end
end
check_equal(directory_mismatch, 0, "every object directory record matches")
check_equal(directory[#directory - 3], "END DIRECTORY", "directory terminator")
check_equal(directory[#directory], #loader_lists.f, "directory end face index")

io.write(string.format(
    "obj: %d vertices, %d uvs, %d normals, %d faces (%d quads), %d objects\n",
    stats.vertices, stats.uvs, stats.normals, stats.faces, quad_count,
    stats.objects))

-- Part 2: the project's scene, as the loader built it ------------------------

local verts = scratch.stage.lists.verts
local tris = scratch.stage.lists.tris
local boxes = scratch.stage.lists["bounding boxes"]
check(#verts > 0, "loader produced vertices")
check(#tris > 0, "loader produced triangles")
check(#boxes > 0, "loader produced bounding boxes")
io.write(string.format("scene: %d vertices, %d triangles, %d bounding boxes\n",
    #verts / 3, #tris / 14, #boxes / 16))

-- Part 3: filler parity ------------------------------------------------------

-- Rasterise pen entries back to the cell grid both renderers draw on.  Both
-- draw at cell centres, so a segment maps to the cells between its ends.
local function rasterise(entries, resolution)
  local cols = math.ceil(WIDTH / resolution)
  local rows = math.ceil(HEIGHT / resolution)
  local grid = {}
  local function cell(x, y)
    local col = math.floor((x + WIDTH / 2) / resolution)
    local row = math.floor((y + HEIGHT / 2) / resolution)
    if col < 0 or col >= cols or row < 0 or row >= rows then
      return nil
    end
    return row * cols + col + 1
  end
  for i = 1, #entries do
    local entry = entries[i]
    if entry.op == "line" or entry.op == "dot" then
      local first = cell(entry.x1, entry.y1)
      local last = cell(entry.x2, entry.y2)
      if first ~= nil and last ~= nil then
        local step = last >= first and 1 or -1
        for index = first, last, step do
          grid[index] = entry.color
        end
      end
    end
  end
  return grid, cols, rows
end

-- The runtime stores pen colours as HSV, so setting an RGB colour and
-- reading it back can be off by one in a channel.  A cell counts as matching
-- when every channel is within one step.
local function colour_close(a, b)
  if a == b then
    return true
  end
  local ar, ag, ab = util.unpack_rgb(a)
  local br, bg, bb = util.unpack_rgb(b)
  return math.abs(ar - br) <= 1 and math.abs(ag - bg) <= 1
      and math.abs(ab - bb) <= 1
end

local function compare_grids(mine, theirs, cols, rows, label)
  local both, only_mine, only_theirs, colour_diff = 0, 0, 0, 0
  for index = 1, cols * rows do
    local a = mine[index]
    local b = theirs[index]
    if a ~= nil and b ~= nil then
      both = both + 1
      if not colour_close(a, b) then
        colour_diff = colour_diff + 1
      end
    elseif a ~= nil then
      only_mine = only_mine + 1
    elseif b ~= nil then
      only_theirs = only_theirs + 1
    end
  end
  io.write(string.format(
      "%s: %d shared, %d colour differences, %d only mesh, %d only project\n",
      label, both, colour_diff, only_mine, only_theirs))
  return both, only_mine, only_theirs, colour_diff
end

-- A fake target that records the pen segments a renderer emits.
local function recording_target()
  local target = { x = 0, y = 0, down = false, pen_size = 1, color = 0,
                   entries = {} }
  function target.pen_down(self) self.down = true end
  function target.pen_up(self) self.down = false end
  function target.set_pen_size(self, size) self.pen_size = size end
  function target.set_pen_color(self, color) self.color = color end
  function target.goto_xy(self, x, y)
    if self.down then
      self.entries[#self.entries + 1] = {
        op = "line", x1 = self.x, y1 = self.y, x2 = x, y2 = y,
        color = self.color,
      }
    end
    self.x, self.y = x, y
  end
  return target
end

-- Build an indexed mesh from the project's own flat lists.
local function mesh_from_lists(verts, tris)
  local vertices, triangles = {}, {}
  for i = 2, #tris, 14 do
    local base = #vertices
    for corner = 0, 2 do
      local index = tris[i + 1 + corner]
      vertices[#vertices + 1] = {
        x = verts[index * 3 + 1],
        y = verts[index * 3 + 2],
        z = verts[index * 3 + 3],
        u = tris[i + 7 + corner * 2],
        v = tris[i + 8 + corner * 2],
      }
    end
    triangles[#triangles + 1] = { base + 1, base + 2, base + 3 }
  end
  return { vertices = vertices, triangles = triangles }
end

-- The project's camera as a view-projection matrix.  Mast projects with
-- 240 * f * x / z on both axes, so the y row carries the 4/3 aspect to make
-- the renderer's height/2 scaling land on the same number.  swap_axes adds
-- the OBJ (x, y, z) to project world (x, -z, y) rotation, which the loader
-- already applied to its own vertex list.
local function camera_matrix(swap_axes)
  local cz = math.rad(CAM.rot_z)
  local cx = math.rad(CAM.rot_x)
  local cos_z, sin_z = math.cos(cz), math.sin(cz)
  local cos_x, sin_x = math.cos(cx), math.sin(cx)
  local r = {
    cos_z, -sin_z, 0,
    sin_z * cos_x, cos_z * cos_x, sin_x,
    sin_z * sin_x, cos_z * sin_x, -cos_x,
  }
  local view = {
    r[1], r[2], r[3], -(r[1] * CAM.x + r[2] * CAM.y + r[3] * CAM.z),
    r[4], r[5], r[6], -(r[4] * CAM.x + r[5] * CAM.y + r[6] * CAM.z),
    r[7], r[8], r[9], -(r[7] * CAM.x + r[8] * CAM.y + r[9] * CAM.z),
    0, 0, 0, 1,
  }
  local projection = {
    CAM.f, 0, 0, 0,
    0, CAM.f * (WIDTH / HEIGHT), 0, 0,
    0, 0, 1, 0,
    0, 0, 1, 0,
  }
  -- OBJ (x, y, z) to the project's world (x, -z, y).
  local swap = {
    1, 0, 0, 0,
    0, 0, -1, 0,
    0, 1, 0, 0,
    0, 0, 0, 1,
  }
  local function multiply(a, b)
    local out = {}
    for row = 0, 3 do
      for col = 0, 3 do
        local sum = 0
        for k = 0, 3 do
          sum = sum + a[row * 4 + k + 1] * b[k * 4 + col + 1]
        end
        out[row * 4 + col + 1] = sum
      end
    end
    return out
  end
  if not swap_axes then
    return multiply(projection, view)
  end
  return multiply(multiply(projection, view), swap)
end

local matrix = camera_matrix(false)

local renderer = mesh.new{
  width = WIDTH, height = HEIGHT,
  resolution = CAM.resolution,
  near = CAM.zclip,
  matrix = matrix,
}

local project_mesh = mesh_from_lists(verts, tris)
renderer:clear()
local drawn = renderer:draw(project_mesh.vertices, project_mesh.triangles, texture)
io.write(string.format("mesh: %d triangles drawn, %d cells painted\n",
    renderer.stats.triangles, drawn))

local mesh_target = recording_target()
local strokes = renderer:present(mesh_target)
io.write(string.format("mesh: %d strokes\n", strokes))
local mine_grid, cols, rows = rasterise(mesh_target.entries, CAM.resolution)

local entries = full_pen
io.write(string.format(
    "project: %d pen entries in first pass, %d for the full frame\n",
    #first_pen, #entries))
local project_grid = rasterise(entries, CAM.resolution)
local first_grid = rasterise(first_pen, CAM.resolution)

local both, only_mine, only_theirs, colour_diff =
    compare_grids(mine_grid, project_grid, cols, rows, "filler parity")

-- The project's filler leaves the pen down while it steps to the next cell, so
-- every drawn cell smears into the cell to its right.  A cell that disagrees
-- is explained when the project's colour there is its left neighbour's, and a
-- cell only the project paints is explained when its left neighbour is
-- painted.  Anything else would be a real difference.
local bleed_explained, bleed_unexplained = 0, 0
local extra_explained, extra_unexplained = 0, 0
for index = 1, cols * rows do
  local a = mine_grid[index]
  local b = project_grid[index]
  local col = (index - 1) % cols
  local left = col > 0 and project_grid[index - 1] or nil
  if a ~= nil and b ~= nil and not colour_close(a, b) then
    if left ~= nil and colour_close(left, b) then
      bleed_explained = bleed_explained + 1
    else
      bleed_unexplained = bleed_unexplained + 1
    end
  elseif a == nil and b ~= nil then
    if left ~= nil then
      extra_explained = extra_explained + 1
    else
      extra_unexplained = extra_unexplained + 1
    end
  end
end
io.write(string.format(
    "bleed: %d colour differences and %d extra cells explained by the "
    .. "one-cell pen smear, %d and %d unexplained\n",
    bleed_explained, extra_explained, bleed_unexplained, extra_unexplained))

if os.getenv("PARITY_DEBUG") then
  for index = 1, cols * rows do
    local a = mine_grid[index]
    local b = project_grid[index]
    local col = (index - 1) % cols
    local row = math.floor((index - 1) / cols)
    local left = col > 0 and project_grid[index - 1] or nil
    if a ~= nil and b ~= nil and not colour_close(a, b)
        and not (left ~= nil and colour_close(left, b)) then
      io.write(string.format(
          "  unexplained cell (%d,%d) mesh %06x project %06x left %s depth %s\n",
          col, row, a, b, left and string.format("%06x", left) or "none",
          tostring(renderer:depth_at(col, row))))
    end
  end
end

if os.getenv("PARITY_DEBUG") then
  io.write("rendered tris: " .. tostring(scratch.stage.vars["rendered tris"])
      .. "\n")
  local projected = scratch.stage.lists["verts projected"]
  io.write(string.format("verts projected: %d entries for %d vertices\n",
      #projected, #verts / 3))
  local probe = mesh.new{ width = WIDTH, height = HEIGHT,
      resolution = CAM.resolution, near = CAM.zclip, matrix = matrix }
  for v = 0, math.min(4, #verts / 3 - 1) do
    local clip = probe:project(verts[v * 3 + 1], verts[v * 3 + 2],
        verts[v * 3 + 3])
    local screen = probe:to_screen(clip)
    io.write(string.format(
        "  vert %d project (%s,%s,%s) mesh (%s,%s,%s)\n", v,
        tostring(projected[v * 3 + 1]), tostring(projected[v * 3 + 2]),
        tostring(projected[v * 3 + 3]),
        tostring(screen.x), tostring(screen.y), tostring(clip.w)))
  end
  local cam = { x = CAM.x, y = CAM.y, z = CAM.z }
  local above, first_above = 0, nil
  for t = 0, #tris / 14 - 1 do
    local i = 3 + t * 14
    local ys = {}
    for corner = 0, 2 do
      local v = tris[i + corner] * 3
      local clip = probe:project(verts[v + 1], verts[v + 2], verts[v + 3])
      ys[corner + 1] = probe:to_screen(clip).y
    end
    table.sort(ys)
    if ys[2] > 180 then
      above = above + 1
      if first_above == nil then
        first_above = t
      end
    end
  end
  io.write(string.format(
      "triangles with middle y above the stage: %d (first at %s)\n",
      above, tostring(first_above)))
  for t = 0, math.min(6, #tris / 14 - 1) do
    local i = 3 + t * 14
    local v1 = tris[i] * 3
    local dot = tris[i + 3] * (verts[v1 + 1] - cam.x)
        + tris[i + 4] * (verts[v1 + 2] - cam.y)
        + tris[i + 5] * (verts[v1 + 3] - cam.z)
    io.write(string.format("  tri %d normal (%s,%s,%s) dot %s\n", t,
        tostring(tris[i + 3]), tostring(tris[i + 4]), tostring(tris[i + 5]),
        tostring(dot)))
  end
  for i = 1, math.min(6, #entries) do
    local e = entries[i]
    io.write(string.format("  project %s (%s,%s)-(%s,%s) colour %s\n",
        e.op, tostring(e.x1), tostring(e.y1), tostring(e.x2), tostring(e.y2),
        tostring(e.color)))
  end
  for i = 1, math.min(6, #mesh_target.entries) do
    local e = mesh_target.entries[i]
    io.write(string.format("  mesh    %s (%s,%s)-(%s,%s) colour %s\n",
        e.op, tostring(e.x1), tostring(e.y1), tostring(e.x2), tostring(e.y2),
        tostring(e.color)))
  end
  local shown = 0
  for index = 1, cols * rows do
    local a, b = mine_grid[index], project_grid[index]
    if a ~= nil and b ~= nil and not colour_close(a, b) and shown < 8 then
      shown = shown + 1
      local row = math.floor((index - 1) / cols)
      local col = (index - 1) % cols
      local function decode(color)
        local r, g, bl = util.unpack_rgb(color)
        return string.format("%06x", color), r, g, bl
      end
      local ah, ar, ag, ab = decode(a)
      local bh, br, bg, bb = decode(b)
      io.write(string.format(
          "  cell (%d,%d) mesh %s rgb(%d,%d,%d) project %s rgb(%d,%d,%d)\n",
          col, row, ah, ar, ag, ab, bh, br, bg, bb))
    end
  end
end

check(both > 0, "the two renderers painted something in common")
check(only_mine == 0, "mesh painted no cell the project did not paint")
-- The project's pen smear accounts for almost every disagreement.  What is
-- left is the last column, where the project clamps its final sample to the
-- stage edge instead of the cell's left edge, plus the odd depth tie.
check(colour_diff / both <= 0.02, "at least 98% of shared cells match")
check(bleed_explained / math.max(colour_diff, 1) >= 0.95,
    "at least 95% of colour differences are the project's pen smear")
check(extra_unexplained == 0, "every extra project cell is the project's pen smear")

local same_both, same_only_first, same_only_full, same_diff =
    compare_grids(first_grid, project_grid, cols, rows, "first vs full render")
check(same_only_first == 0 and same_only_full == 0 and same_diff == 0,
    "the first render with stop this script intact matches the full render")

local trunc_both, trunc_only_mine, trunc_only_theirs, trunc_diff =
    compare_grids(first_grid, mine_grid, cols, rows, "first render vs mesh")
check(trunc_both > 0, "the first render painted something")
check(trunc_only_theirs == 0, "the mesh frame is a subset of the first render")

-- Part 4: end to end, from the OBJ text --------------------------------------

local region_mesh = mesh.from_obj(model)
check(region_mesh ~= nil, "mesh.from_obj accepts the parsed model")
local region_vertices, region_triangles = {}, {}
for i = 1, #region_mesh.objects do
  local entry = region_mesh.objects[i]
  local region, kind = entry.name:match("^([^,]*),([^,]*)$")
  if region == CAM.region and kind == "VZ" then
    for t = entry.first_triangle, entry.first_triangle + entry.triangle_count - 1 do
      local triangle = region_mesh.triangles[t]
      local base = #region_vertices
      for corner = 1, 3 do
        region_vertices[#region_vertices + 1] = region_mesh.vertices[triangle[corner]]
      end
      region_triangles[#region_triangles + 1] = { base + 1, base + 2, base + 3 }
    end
  end
end
io.write(string.format("end to end: %d triangles in region '%s'\n",
    #region_triangles, CAM.region))

local end_renderer = mesh.new{
  width = WIDTH, height = HEIGHT,
  resolution = CAM.resolution,
  near = CAM.zclip,
  matrix = camera_matrix(true),
}
end_renderer:clear()
end_renderer:draw(region_vertices, region_triangles, texture)
local end_target = recording_target()
end_renderer:present(end_target)
local end_grid = rasterise(end_target.entries, CAM.resolution)
local end_both, end_only_mine, end_only_theirs, end_colour_diff =
    compare_grids(end_grid, project_grid, cols, rows, "end to end")
check(end_both > 0, "the end-to-end render painted something in common")
check(end_only_mine == 0, "the end-to-end render painted no extra cell")
check(end_colour_diff / end_both <= 0.02,
    "at least 98% of the end-to-end cells match")

-- Report ---------------------------------------------------------------------

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
if failed > 0 then
  for _, failure in ipairs(failures) do
    io.write("  - " .. failure .. "\n")
  end
  os.exit(1)
end
