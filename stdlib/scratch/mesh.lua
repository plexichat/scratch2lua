-- scratch.mesh -- a textured triangle filler for pen-based projects.
--
-- The renderer owns a colour buffer and a depth buffer the size of the stage
-- divided into square cells, transforms vertices with a vec.Mat4, projects
-- them, backface-culls, clips to the near plane and to the stage, and fills
-- each triangle with perspective-correct texture sampling and a z-buffer.
-- present() then paints the buffer through the same pen primitives
-- scratch.pen uses, so a decompiled project needs no renderer of its own.
--
--   local mesh = require("scratch.mesh")
--   local vec  = require("scratch.vec")
--
--   local r = mesh.new{ resolution = 3 }
--   r:set_matrix(vec.multiply(vec.perspective(1.1, 4 / 3, 0.1, 1000),
--                             vec.look_at(vec.v3(0, 1, 4), vec.v3(0, 0, 0))))
--   r:clear()
--   r:draw(vertices, triangles, texture)   -- vertices {x,y,z,u,v}
--   r:present(self)
--
-- Vertices are model space; the matrix is the view-projection.  A triangle is
-- a 1-based index triple into the vertex array.  A texture is either
-- { w = , h = , pixels = { ... } } with assets.pack pixels (v grows
-- downward, like scratch.assets), a plain 1-based array of pixels carrying w
-- and h fields, or a function (u, v) -> pixel.  A texture function returning
-- nil leaves the pixel unpainted, which is how a caller does alpha.
--
-- Rasterisation rule: a cell is painted when its lower-left corner falls
-- inside the triangle, and the cell grid is anchored at the stage's
-- lower-left corner.  That is the rule the Mast 3D filler uses, so the two
-- produce the same cells for the same input.
--
-- No bitwise operators, string.pack, utf8 or goto are used.

local pen = require("scratch.pen")
local util = require("scratch.util")

local mesh = {}

local Renderer = {}
Renderer.__index = Renderer

local function positive(value, default, name)
  if value == nil then
    return default
  end
  if type(value) ~= "number" or value ~= value or value <= 0 then
    error("scratch.mesh: " .. name .. " must be a positive number", 3)
  end
  return value
end

-- Construct a renderer.  Options:
--   width, height   stage size in stage units (default 480 x 360)
--   resolution      cell size in stage units (default 3)
--   near, far       clip planes in camera space (default 0.1, 1000)
--   cull            "back" (default), "front" or "none"
--   wrap            "repeat" (default) or "clamp"
--   matrix          initial view-projection (default identity)
function mesh.new(options)
  options = options or {}
  local width = positive(options.width, 480, "width")
  local height = positive(options.height, 360, "height")
  local resolution = positive(options.resolution, 3, "resolution")
  local near = positive(options.near, 0.1, "near")
  local far = positive(options.far, 1000, "far")
  if far <= near then
    error("scratch.mesh: far must be greater than near", 2)
  end
  local cull = options.cull or "back"
  if cull ~= "back" and cull ~= "front" and cull ~= "none" then
    error("scratch.mesh: cull must be 'back', 'front' or 'none'", 2)
  end
  local wrap = options.wrap or "repeat"
  if wrap ~= "repeat" and wrap ~= "clamp" then
    error("scratch.mesh: wrap must be 'repeat' or 'clamp'", 2)
  end
  local matrix = options.matrix or {
    1, 0, 0, 0,
    0, 1, 0, 0,
    0, 0, 1, 0,
    0, 0, 0, 1,
  }
  local renderer = setmetatable({
    width = width,
    height = height,
    resolution = resolution,
    cols = math.ceil(width / resolution),
    rows = math.ceil(height / resolution),
    near = near,
    far = far,
    cull = cull,
    wrap = wrap,
    matrix = matrix,
    color = {},
    depth = {},
    stats = { triangles = 0, culled = 0, clipped = 0, pixels = 0 },
  }, Renderer)
  return renderer
end

-- Buffers --------------------------------------------------------------------

-- Drop the colour and depth buffers.
function Renderer:clear()
  self.color = {}
  self.depth = {}
  self.stats = { triangles = 0, culled = 0, clipped = 0, pixels = 0 }
  return self
end

-- Drop the depth buffer only, keeping the colours; a caller that repaints the
-- whole stage every frame can use this instead of clear().
function Renderer:clear_depth()
  self.depth = {}
  return self
end

function Renderer:set_matrix(matrix)
  if type(matrix) ~= "table" or matrix[16] == nil then
    error("scratch.mesh: matrix must be a 16-element row-major table", 2)
  end
  self.matrix = matrix
  return self
end

-- The packed pixel at a buffer cell, or nil when nothing was painted there.
function Renderer:pixel(col, row)
  if col < 0 or col >= self.cols or row < 0 or row >= self.rows then
    return nil
  end
  return self.color[row * self.cols + col + 1]
end

-- The depth (1/w) at a buffer cell, or 0 when nothing was painted there.
function Renderer:depth_at(col, row)
  if col < 0 or col >= self.cols or row < 0 or row >= self.rows then
    return 0
  end
  return self.depth[row * self.cols + col + 1] or 0
end

-- Projection -----------------------------------------------------------------

-- Model space to clip space: {x, y, z, w}.  w is the camera-space depth, so
-- w > 0 is in front of the camera.
function Renderer:project(x, y, z)
  local m = self.matrix
  return {
    x = m[1] * x + m[2] * y + m[3] * z + m[4],
    y = m[5] * x + m[6] * y + m[7] * z + m[8],
    z = m[9] * x + m[10] * y + m[11] * z + m[12],
    w = m[13] * x + m[14] * y + m[15] * z + m[16],
  }
end

-- Clip space to stage space: {x, y, invw, uow, vow}.  x and y are stage
-- coordinates (y up), invw is 1/w for the depth test, and uow/vow are the
-- perspective-corrected texture coordinates u/w and v/w.
function Renderer:to_screen(vertex)
  local invw = 1 / vertex.w
  return {
    x = vertex.x * invw * (self.width / 2),
    y = vertex.y * invw * (self.height / 2),
    invw = invw,
    uow = (vertex.u or 0) * invw,
    vow = (vertex.v or 0) * invw,
  }
end

-- Clipping -------------------------------------------------------------------

-- Clip a polygon against one axis-aligned plane, keeping the side where
-- axis - value >= 0 (or value - axis >= 0 when keep_greater is false).
-- Numeric fields are interpolated at the crossing, so a clip-space vertex
-- keeps its u and v.
local function clip_axis(poly, axis, value, keep_greater)
  local out = {}
  local count = #poly
  if count == 0 then
    return out
  end
  for i = 1, count do
    local a = poly[i]
    local b = poly[i % count + 1]
    local da, db
    if keep_greater then
      da = a[axis] - value
      db = b[axis] - value
    else
      da = value - a[axis]
      db = value - b[axis]
    end
    if da >= 0 then
      out[#out + 1] = a
    end
    if (da >= 0) ~= (db >= 0) then
      local t = da / (da - db)
      local point = {}
      for key, field in pairs(a) do
        point[key] = field
      end
      for key, field in pairs(b) do
        local start = a[key]
        if type(field) == "number" and type(start) == "number" then
          point[key] = start + (field - start) * t
        end
      end
      out[#out + 1] = point
    end
  end
  return out
end

-- Clip a clip-space polygon against the near plane (w >= near).
function mesh.clip_near(poly, near)
  return clip_axis(poly, "w", near, true)
end

-- Clip a stage-space polygon to a rectangle.  Points are tables with numeric
-- x and y fields; other numeric fields are interpolated at the crossings.
function mesh.clip_rect(poly, x0, y0, x1, y1)
  local out = clip_axis(poly, "x", x0, true)
  out = clip_axis(out, "x", x1, false)
  out = clip_axis(out, "y", y0, true)
  out = clip_axis(out, "y", y1, false)
  return out
end

-- Texture sampling -----------------------------------------------------------

-- Sample a texture at (u, v).  u and v are normalised; v grows downward, so
-- (0, 0) is the top-left pixel, matching scratch.assets.sample.  Returns a
-- packed pixel, or nil when the texture has no pixel there.
function mesh.sample(texture, u, v, wrap)
  if type(texture) == "function" then
    return texture(u, v)
  end
  if type(texture) ~= "table" then
    return nil
  end
  local width = texture.w
  local height = texture.h
  local pixels = texture.pixels or texture
  if type(width) ~= "number" or type(height) ~= "number"
      or width < 1 or height < 1 then
    return nil
  end
  if u ~= u or v ~= v then
    return nil
  end
  if wrap == "clamp" then
    u = util.clamp(u, 0, 1)
    v = util.clamp(v, 0, 1)
  else
    u = u - math.floor(u)
    v = v - math.floor(v)
  end
  local col = math.floor(u * width)
  local row = math.floor(v * height)
  if col >= width then
    col = width - 1
  end
  if row >= height then
    row = height - 1
  end
  return pixels[row * width + col + 1]
end

-- Rasterisation --------------------------------------------------------------

local function edge_x(ax, ay, bx, by, y)
  if ay == by then
    return ax
  end
  return ax + (bx - ax) * (y - ay) / (by - ay)
end

-- Fill one stage-space triangle.  a, b and c carry x, y, invw, uow and vow.
function Renderer:fill(a, b, c, texture, options)
  local resolution = self.resolution
  local half_width = self.width / 2
  local half_height = self.height / 2
  local cols = self.cols
  local rows = self.rows
  local color = self.color
  local depth = self.depth
  local wrap = options.wrap or self.wrap
  local flat = options.color

  -- Sort by y descending so the scanline walk always has a top and a bottom.
  local top, middle, bottom = a, b, c
  if top.y < middle.y then
    top, middle = middle, top
  end
  if middle.y < bottom.y then
    middle, bottom = bottom, middle
  end
  if top.y < middle.y then
    top, middle = middle, top
  end

  local y_top, y_bottom = top.y, bottom.y
  if y_top == y_bottom then
    return 0
  end

  local x1, y1 = top.x, top.y
  local x2, y2 = middle.x, middle.y
  local x3, y3 = bottom.x, bottom.y
  local denom = (y2 - y3) * (x1 - x3) + (x3 - x2) * (y1 - y3)
  if denom == 0 then
    return 0
  end
  local inv_denom = 1 / denom

  local row_first = math.ceil((y_bottom + half_height) / resolution)
  local row_last = math.floor((y_top + half_height) / resolution)
  if row_first < 0 then
    row_first = 0
  end
  if row_last > rows - 1 then
    row_last = rows - 1
  end
  if row_first > row_last then
    return 0
  end

  -- Barycentric weights are linear in x, so each row sets them up once at the
  -- first cell and steps by one cell width.
  local w1_dx = (y2 - y3) * inv_denom
  local w2_dx = (y3 - y1) * inv_denom
  local w3_dx = -(w1_dx + w2_dx)
  local step = resolution
  local painted = 0

  for row = row_first, row_last do
    local y = -half_height + row * resolution
    local left, right
    if y >= y2 then
      left = edge_x(x1, y1, x3, y3, y)
      right = edge_x(x1, y1, x2, y2, y)
    else
      left = edge_x(x1, y1, x3, y3, y)
      right = edge_x(x2, y2, x3, y3, y)
    end
    if left > right then
      left, right = right, left
    end
    local col_first = math.ceil((left + half_width) / resolution)
    local col_last = math.floor((right + half_width) / resolution)
    if col_first < 0 then
      col_first = 0
    end
    if col_last > cols - 1 then
      col_last = cols - 1
    end
    if col_first <= col_last then
      local x = -half_width + col_first * resolution
      local w1 = ((y2 - y3) * (x - x3) + (x3 - x2) * (y - y3)) * inv_denom
      local w2 = ((y3 - y1) * (x - x3) + (x1 - x3) * (y - y3)) * inv_denom
      local w3 = 1 - w1 - w2
      local index = row * cols + col_first + 1
      for _ = col_first, col_last do
        local invw = w1 * top.invw + w2 * middle.invw + w3 * bottom.invw
        if invw > (depth[index] or 0) then
          local pixel
          if flat ~= nil then
            pixel = flat
          else
            local u = (w1 * top.uow + w2 * middle.uow + w3 * bottom.uow) / invw
            local v = (w1 * top.vow + w2 * middle.vow + w3 * bottom.vow) / invw
            pixel = mesh.sample(texture, u, v, wrap)
          end
          if pixel ~= nil then
            depth[index] = invw
            color[index] = pixel
            painted = painted + 1
          end
        end
        w1 = w1 + w1_dx * step
        w2 = w2 + w2_dx * step
        w3 = w3 + w3_dx * step
        index = index + 1
      end
    end
  end
  return painted
end

-- Draw one stage-space triangle after the backface test.
function Renderer:triangle(a, b, c, texture, options)
  local area = (b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y)
  local cull = options.cull or self.cull
  if cull == "back" and area <= 0 then
    self.stats.culled = self.stats.culled + 1
    return 0
  elseif cull == "front" and area >= 0 then
    self.stats.culled = self.stats.culled + 1
    return 0
  end
  self.stats.triangles = self.stats.triangles + 1
  local painted = self:fill(a, b, c, texture, options)
  self.stats.pixels = self.stats.pixels + painted
  return painted
end

-- Draw a clip-space triangle: clip against the near plane, project, then fill
-- each piece.
function Renderer:clip_triangle(a, b, c, texture, options)
  local poly
  if a.w >= self.near and b.w >= self.near and c.w >= self.near then
    poly = { a, b, c }
  else
    poly = mesh.clip_near({ a, b, c }, self.near)
    if #poly < 3 then
      self.stats.clipped = self.stats.clipped + 1
      return 0
    end
    self.stats.clipped = self.stats.clipped + 1
  end
  local screen = {}
  for i = 1, #poly do
    screen[i] = self:to_screen(poly[i])
  end
  local painted = 0
  for i = 2, #screen - 1 do
    painted = painted + self:triangle(screen[1], screen[i], screen[i + 1],
        texture, options)
  end
  return painted
end

-- Drawing --------------------------------------------------------------------

-- Draw a triangle given three model-space vertices {x, y, z, u, v}.
function Renderer:draw_triangle(a, b, c, texture, options)
  options = options or {}
  local pa = self:project(a.x, a.y, a.z)
  pa.u, pa.v = a.u or 0, a.v or 0
  local pb = self:project(b.x, b.y, b.z)
  pb.u, pb.v = b.u or 0, b.v or 0
  local pc = self:project(c.x, c.y, c.z)
  pc.u, pc.v = c.u or 0, c.v or 0
  return self:clip_triangle(pa, pb, pc, texture, options)
end

-- Draw an indexed mesh.  Accepts either draw(vertices, triangles, texture) or
-- draw({vertices = , triangles = }, texture).  Options: texture, color (a
-- flat packed pixel instead of sampling), cull, wrap.
function Renderer:draw(vertices, triangles, texture, options)
  if type(vertices) == "table" and vertices.vertices ~= nil then
    local data = vertices
    local opts = triangles or {}
    return self:draw(data.vertices, data.triangles, opts.texture, opts)
  end
  options = options or {}
  texture = texture or options.texture
  local projected = {}
  for i = 1, #vertices do
    local vertex = vertices[i]
    local clip = self:project(vertex.x, vertex.y, vertex.z)
    clip.u = vertex.u or 0
    clip.v = vertex.v or 0
    projected[i] = clip
  end
  local painted = 0
  for i = 1, #triangles do
    local triangle = triangles[i]
    local a = projected[triangle[1]]
    local b = projected[triangle[2]]
    local c = projected[triangle[3]]
    if a ~= nil and b ~= nil and c ~= nil then
      painted = painted + self:clip_triangle(a, b, c, texture, options)
    end
  end
  return painted
end

-- Presenting -----------------------------------------------------------------

-- Paint the colour buffer through the target's pen.  Each run of equal
-- neighbouring pixels becomes one horizontal stroke at the cell centre, so a
-- full stage costs a few thousand strokes rather than one per pixel.
--
-- Options:
--   color   pen colour for every painted cell (a silhouette)
--   size    pen size in stage units (default resolution * 1.1)
--   alpha   0..255 stroke alpha; 0 is treated as opaque by the runtime
--
-- Returns the number of strokes drawn.
function Renderer:present(target, options)
  options = options or {}
  local resolution = self.resolution
  local half_width = self.width / 2
  local half_height = self.height / 2
  local cols = self.cols
  local color = self.color
  local size = options.size or resolution * 1.1
  local alpha = options.alpha
  local override = options.color
  pen.set_style(target, size)
  local strokes = 0
  for row = 0, self.rows - 1 do
    local y = -half_height + (row + 0.5) * resolution
    local base = row * cols
    local col = 0
    while col < cols do
      local pixel = color[base + col + 1]
      if pixel == nil then
        col = col + 1
      else
        local start = col
        if override ~= nil then
          while col + 1 < cols and color[base + col + 2] ~= nil do
            col = col + 1
          end
        else
          while col + 1 < cols and color[base + col + 2] == pixel do
            col = col + 1
          end
        end
        local x1 = -half_width + (start + 0.5) * resolution
        local x2 = -half_width + (col + 0.5) * resolution
        local pen_color = override or util.pixel_to_pen(pixel)
        if alpha ~= nil and alpha ~= 255 then
          pen_color = util.clamp(alpha, 1, 255) * 16777216 + pen_color
        end
        pen.line(target, x1, y, x2, y, pen_color)
        strokes = strokes + 1
        col = col + 1
      end
    end
  end
  return strokes
end

-- OBJ glue -------------------------------------------------------------------

-- Turn a parsed OBJ model into an indexed mesh the renderer can draw.  OBJ
-- keeps separate index spaces for positions, texture coordinates and normals;
-- a filler needs one, so every face corner becomes a vertex.  Faces are
-- fan-triangulated and carry their material and object name.
--
-- Options:
--   uv_flip = "v"   flip v, for files that put the origin at the bottom left
--
-- Returns { vertices = , triangles = , objects = }, where objects is an array
-- of { name, first_triangle, triangle_count } in first-use order.
function mesh.from_obj(model, options)
  options = options or {}
  local flip_v = options.uv_flip == "v"
  local vertices = {}
  local triangles = {}
  local objects = {}
  local object_map = {}
  if type(model) ~= "table" or type(model.faces) ~= "table" then
    return { vertices = vertices, triangles = triangles, objects = objects }
  end
  local positions = model.vertices or {}
  local uvs = model.uvs or {}
  local normals = model.normals or {}
  for f = 1, #model.faces do
    local face = model.faces[f]
    local base = #vertices
    for i = 1, #face.v do
      local position = positions[face.v[i]]
      if position == nil then
        return nil, "mesh: face " .. tostring(f) .. " references missing vertex "
            .. tostring(face.v[i])
      end
      local u, v = 0, 0
      if face.vt ~= nil then
        local uv = uvs[face.vt[i]]
        if uv ~= nil then
          u, v = uv.u, uv.v
        end
      end
      if flip_v then
        v = 1 - v
      end
      local nx, ny, nz = 0, 0, 0
      if face.vn ~= nil then
        local normal = normals[face.vn[i]]
        if normal ~= nil then
          nx, ny, nz = normal.x, normal.y, normal.z
        end
      end
      vertices[#vertices + 1] = {
        x = position.x, y = position.y, z = position.z,
        u = u, v = v, nx = nx, ny = ny, nz = nz,
      }
    end
    local entry = nil
    if face.object ~= nil then
      entry = object_map[face.object]
      if entry == nil then
        entry = {
          name = face.object,
          first_triangle = #triangles + 1,
          triangle_count = 0,
        }
        object_map[face.object] = entry
        objects[#objects + 1] = entry
      end
    end
    for i = 2, #face.v - 1 do
      triangles[#triangles + 1] = {
        base + 1, base + i, base + i + 1,
        material = face.material,
        object = face.object,
      }
      if entry ~= nil then
        entry.triangle_count = entry.triangle_count + 1
      end
    end
  end
  return { vertices = vertices, triangles = triangles, objects = objects }
end

mesh.Renderer = Renderer

return mesh
