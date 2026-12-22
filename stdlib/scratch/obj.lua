-- scratch.obj -- a Wavefront OBJ parser.
--
-- obj.parse(text) returns a plain-table model, or nil plus a message when the
-- text is malformed.  It never raises, matching the loader convention in
-- scratch.assets: messages start with "obj:" for argument problems and
-- otherwise name the offending line.
--
-- A model is:
--
--   {
--     vertices = { {x=, y=, z=}, ... },        -- 1-based, as written
--     uvs      = { {u=, v=}, ... },
--     normals  = { {x=, y=, z=}, ... },
--     faces    = {
--       { v = {1,2,3}, vt = {1,2,3}, vn = {1,2,3},
--         material = "wall", object = "pod", group = "g",
--         smooth = "1", line = 42 },
--       ...
--     },
--     objects   = { {name=, first_face=, face_count=, material=}, ... },
--     groups    = { ... same shape ... },
--     object_map = { [name] = entry },
--     group_map  = { [name] = entry },
--     materials = { "wall", ... },             -- first-use order
--     material_index = { [name] = position },
--     mtllib = "world.mtl",
--     comments = { "Blender 5.2.0 LTS", ... },
--   }
--
-- Face indices are resolved to positive 1-based positions at parse time, so
-- negative (relative) indices never reach the caller.  face.vt and face.vn
-- are present only when every corner of that face supplied one; a face that
-- mixes forms keeps its positions and drops the partial attribute list.
--
-- Supported keywords: v, vt, vn, f, o, g, usemtl, mtllib, s and comments.
-- Line, point and free-form geometry (l, p, vp, curv, surf, ...) is ignored,
-- as are unknown keywords, so a file written by any exporter parses.
--
-- No bitwise operators, string.pack, utf8 or goto are used.

local obj = {}

local function line_error(line, message)
  return nil, "line " .. tostring(line) .. ": " .. message
end

-- Iterate lines without building the whole array first; CRLF and a leading
-- UTF-8 BOM are handled.
local function line_iterator(text)
  local position = 1
  local length = #text
  if length >= 3 and string.sub(text, 1, 3) == "\239\187\191" then
    position = 4
  end
  return function()
    if position > length then
      return nil
    end
    local start = position
    local newline = string.find(text, "\n", position, true)
    local line
    if newline == nil then
      line = string.sub(text, start)
      position = length + 1
    else
      line = string.sub(text, start, newline - 1)
      position = newline + 1
    end
    if string.sub(line, -1) == "\r" then
      line = string.sub(line, 1, -2)
    end
    return line
  end
end

local function split_slash(token)
  local parts = {}
  local start = 1
  while true do
    local slash = string.find(token, "/", start, true)
    if slash == nil then
      parts[#parts + 1] = string.sub(token, start)
      return parts
    end
    parts[#parts + 1] = string.sub(token, start, slash - 1)
    start = slash + 1
  end
end

-- Resolve one OBJ index.  Returns 0 when the field is empty, a positive
-- 1-based index when it is valid, or nil plus a message.
local function resolve_index(text, count, line, what)
  if text == "" then
    return 0
  end
  local index = tonumber(text)
  if index == nil or index ~= math.floor(index) or index == 0 then
    return nil, "line " .. tostring(line) .. ": bad " .. what
        .. " index '" .. text .. "'"
  end
  if index < 0 then
    index = count + index + 1
  end
  if index < 1 or index > count then
    return nil, "line " .. tostring(line) .. ": " .. what .. " index "
        .. text .. " out of range (1.." .. tostring(count) .. ")"
  end
  return index
end

local function parse_number(text, line, what)
  local value = tonumber(text)
  if value == nil or value ~= value then
    return nil, "line " .. tostring(line) .. ": " .. what
        .. " is not a number ('" .. text .. "')"
  end
  return value
end

-- Parse one "f" corner: v, v/vt, v//vn or v/vt/vn.
local function parse_corner(token, line, counts)
  local parts = split_slash(token)
  if #parts > 3 then
    return nil, "line " .. tostring(line) .. ": face corner '" .. token
        .. "' has too many fields"
  end
  local v, err = resolve_index(parts[1], counts.vertices, line, "vertex")
  if err ~= nil then
    return nil, err
  end
  if v == 0 then
    return nil, "line " .. tostring(line) .. ": face corner '" .. token
        .. "' has no vertex index"
  end
  local vt = 0
  if parts[2] ~= nil and parts[2] ~= "" then
    vt, err = resolve_index(parts[2], counts.uvs, line, "texture")
    if err ~= nil then
      return nil, err
    end
  end
  local vn = 0
  if parts[3] ~= nil and parts[3] ~= "" then
    vn, err = resolve_index(parts[3], counts.normals, line, "normal")
    if err ~= nil then
      return nil, err
    end
  end
  return { v = v, vt = vt, vn = vn }
end

local function new_directory_entry(name, first_face, material)
  return {
    name = name,
    first_face = first_face,
    face_count = 0,
    material = material,
  }
end

function obj.parse(text)
  if type(text) ~= "string" then
    return nil, "obj: text must be a string"
  end

  local model = {
    vertices = {},
    uvs = {},
    normals = {},
    faces = {},
    objects = {},
    groups = {},
    object_map = {},
    group_map = {},
    materials = {},
    material_index = {},
    comments = {},
  }

  local counts = { vertices = 0, uvs = 0, normals = 0 }
  local current_object = nil
  local current_group = nil
  local current_material = nil
  local current_smooth = nil
  local line_number = 0

  for line in line_iterator(text) do
    line_number = line_number + 1
    local hash = string.find(line, "#", 1, true)
    if hash ~= nil then
      local comment = string.sub(line, hash + 1):match("^%s*(.-)%s*$")
      if comment ~= "" then
        model.comments[#model.comments + 1] = comment
      end
      line = string.sub(line, 1, hash - 1)
    end
    line = line:match("^%s*(.-)%s*$")
    if line ~= "" then
      local keyword = line:match("^(%S+)")
      local rest = line:match("^%S+%s+(.*)$") or ""

      if keyword == "v" then
        local x, y, z
        local fields = 0
        for token in rest:gmatch("%S+") do
          fields = fields + 1
          if fields <= 3 then
            local value, err = parse_number(token, line_number, "vertex")
            if err ~= nil then
              return nil, err
            end
            if fields == 1 then
              x = value
            elseif fields == 2 then
              y = value
            else
              z = value
            end
          end
        end
        if fields < 3 then
          return line_error(line_number,
              "vertex needs three coordinates, got " .. tostring(fields))
        end
        counts.vertices = counts.vertices + 1
        model.vertices[counts.vertices] = { x = x, y = y, z = z }
      elseif keyword == "vt" then
        local u, v = 0, 0
        local fields = 0
        for token in rest:gmatch("%S+") do
          fields = fields + 1
          if fields <= 2 then
            local value, err = parse_number(token, line_number, "texture coordinate")
            if err ~= nil then
              return nil, err
            end
            if fields == 1 then
              u = value
            else
              v = value
            end
          end
        end
        if fields < 1 then
          return line_error(line_number, "texture coordinate needs a u value")
        end
        counts.uvs = counts.uvs + 1
        model.uvs[counts.uvs] = { u = u, v = v }
      elseif keyword == "vn" then
        local x, y, z
        local fields = 0
        for token in rest:gmatch("%S+") do
          fields = fields + 1
          if fields <= 3 then
            local value, err = parse_number(token, line_number, "normal")
            if err ~= nil then
              return nil, err
            end
            if fields == 1 then
              x = value
            elseif fields == 2 then
              y = value
            else
              z = value
            end
          end
        end
        if fields < 3 then
          return line_error(line_number,
              "normal needs three components, got " .. tostring(fields))
        end
        counts.normals = counts.normals + 1
        model.normals[counts.normals] = { x = x, y = y, z = z }
      elseif keyword == "f" then
        local corners = {}
        for token in rest:gmatch("%S+") do
          local corner, err = parse_corner(token, line_number, counts)
          if err ~= nil then
            return nil, err
          end
          corners[#corners + 1] = corner
        end
        if #corners < 3 then
          return line_error(line_number, "face needs at least 3 corners, got "
              .. tostring(#corners))
        end
        local face = {
          v = {},
          material = current_material,
          object = current_object and current_object.name or nil,
          group = current_group and current_group.name or nil,
          smooth = current_smooth,
          line = line_number,
        }
        local has_uv, has_normal = true, true
        for i = 1, #corners do
          local corner = corners[i]
          face.v[i] = corner.v
          if corner.vt == 0 then
            has_uv = false
          end
          if corner.vn == 0 then
            has_normal = false
          end
        end
        if has_uv then
          face.vt = {}
          for i = 1, #corners do
            face.vt[i] = corners[i].vt
          end
        end
        if has_normal then
          face.vn = {}
          for i = 1, #corners do
            face.vn[i] = corners[i].vn
          end
        end
        model.faces[#model.faces + 1] = face
        if current_object ~= nil then
          current_object.face_count = current_object.face_count + 1
        end
        if current_group ~= nil then
          current_group.face_count = current_group.face_count + 1
        end
      elseif keyword == "o" or keyword == "g" then
        local name = rest:match("^%s*(.-)%s*$")
        if name == "" then
          name = "default"
        end
        local entry = new_directory_entry(name, #model.faces + 1,
            current_material)
        if keyword == "o" then
          model.objects[#model.objects + 1] = entry
          model.object_map[name] = entry
          current_object = entry
        else
          model.groups[#model.groups + 1] = entry
          model.group_map[name] = entry
          current_group = entry
        end
      elseif keyword == "usemtl" then
        local name = rest:match("^%s*(.-)%s*$")
        current_material = name ~= "" and name or nil
        if current_material ~= nil
            and model.material_index[current_material] == nil then
          model.materials[#model.materials + 1] = current_material
          model.material_index[current_material] = #model.materials
        end
      elseif keyword == "mtllib" then
        local name = rest:match("^%s*(.-)%s*$")
        if name ~= "" then
          model.mtllib = name
        end
      elseif keyword == "s" then
        local value = rest:match("^%s*(.-)%s*$")
        current_smooth = value ~= "" and value or nil
      end
    end
  end

  return model
end

-- Read and parse a file.  Returns nil plus a message when the file cannot be
-- opened, so a missing model never aborts a project.
function obj.read(path)
  if type(path) ~= "string" or path == "" then
    return nil, "obj: path must be a non-empty string"
  end
  local handle = io.open(path, "rb")
  if handle == nil then
    return nil, "obj: cannot open " .. path
  end
  local text = handle:read("*a")
  handle:close()
  if text == nil then
    return nil, "obj: cannot read " .. path
  end
  return obj.parse(text)
end

-- Fan-triangulate one face into 1-based index triples.  A quad gives two
-- triangles, an n-gon gives n - 2.  Faces with fewer than three corners give
-- an empty list.
function obj.triangulate(face)
  local triangles = {}
  if type(face) ~= "table" or type(face.v) ~= "table" then
    return triangles
  end
  local count = #face.v
  if count < 3 then
    return triangles
  end
  for i = 2, count - 1 do
    triangles[#triangles + 1] = { face.v[1], face.v[i], face.v[i + 1] }
  end
  return triangles
end

-- Axis-aligned bounds of every vertex.  Returns nil for a model with no
-- vertices.
function obj.bounds(model)
  if type(model) ~= "table" or type(model.vertices) ~= "table" then
    return nil
  end
  local first = model.vertices[1]
  if first == nil then
    return nil
  end
  local min_x, min_y, min_z = first.x, first.y, first.z
  local max_x, max_y, max_z = first.x, first.y, first.z
  for i = 2, #model.vertices do
    local vertex = model.vertices[i]
    if vertex.x < min_x then min_x = vertex.x end
    if vertex.y < min_y then min_y = vertex.y end
    if vertex.z < min_z then min_z = vertex.z end
    if vertex.x > max_x then max_x = vertex.x end
    if vertex.y > max_y then max_y = vertex.y end
    if vertex.z > max_z then max_z = vertex.z end
  end
  return {
    min = { x = min_x, y = min_y, z = min_z },
    max = { x = max_x, y = max_y, z = max_z },
    center = { x = (min_x + max_x) / 2, y = (min_y + max_y) / 2,
               z = (min_z + max_z) / 2 },
    size = { x = max_x - min_x, y = max_y - min_y, z = max_z - min_z },
  }
end

-- Counts for a parsed model, including the triangle count after fan
-- triangulation.
function obj.stats(model)
  local stats = {
    vertices = 0, uvs = 0, normals = 0, faces = 0, triangles = 0,
    objects = 0, groups = 0, materials = 0,
  }
  if type(model) ~= "table" then
    return stats
  end
  stats.vertices = #(model.vertices or {})
  stats.uvs = #(model.uvs or {})
  stats.normals = #(model.normals or {})
  stats.faces = #(model.faces or {})
  stats.objects = #(model.objects or {})
  stats.groups = #(model.groups or {})
  stats.materials = #(model.materials or {})
  for i = 1, stats.faces do
    local count = #model.faces[i].v
    if count >= 3 then
      stats.triangles = stats.triangles + count - 2
    end
  end
  return stats
end

return obj
