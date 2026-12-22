-- Tests for scratch.obj.

local obj = require("scratch.obj")

local CUBE = [[
# a unit cube
mtllib cube.mtl
o cube
v 0 0 0
v 1 0 0
v 1 1 0
v 0 1 0
vt 0 0
vt 1 0
vt 1 1
vt 0 1
vn 0 0 1
usemtl front
f 1/1/1 2/2/1 3/3/1 4/4/1
]]

return function(h)
  h.group("obj: parse")
  local model, err = obj.parse(CUBE)
  h.eq(err, nil, "cube parses")
  h.ok(model ~= nil, "cube model")
  h.eq(#model.vertices, 4, "vertex count")
  h.eq(#model.uvs, 4, "uv count")
  h.eq(#model.normals, 1, "normal count")
  h.eq(#model.faces, 1, "face count")
  h.eq(model.vertices[2].x, 1, "vertex x")
  h.eq(model.vertices[2].y, 0, "vertex y")
  h.eq(model.vertices[2].z, 0, "vertex z")
  h.eq(model.uvs[3].u, 1, "uv u")
  h.eq(model.uvs[3].v, 1, "uv v")
  h.eq(model.normals[1].z, 1, "normal z")
  h.eq(model.mtllib, "cube.mtl", "mtllib")
  h.eq(model.comments, { "a unit cube" }, "comments")
  h.eq(#model.objects, 1, "object count")
  h.eq(model.objects[1].name, "cube", "object name")
  h.eq(model.objects[1].first_face, 1, "object first face")
  h.eq(model.objects[1].face_count, 1, "object face count")
  h.eq(model.object_map.cube, model.objects[1], "object map")
  h.eq(model.materials, { "front" }, "materials in first-use order")
  h.eq(model.material_index.front, 1, "material index")

  local face = model.faces[1]
  h.eq(face.v, { 1, 2, 3, 4 }, "quad vertex indices")
  h.eq(face.vt, { 1, 2, 3, 4 }, "quad uv indices")
  h.eq(face.vn, { 1, 1, 1, 1 }, "quad normal indices")
  h.eq(face.material, "front", "face material")
  h.eq(face.object, "cube", "face object")
  h.eq(face.line, 14, "face line number")

  h.group("obj: index forms")
  local forms = obj.parse([[
v 0 0 0
v 1 0 0
v 0 1 0
vt 0 0
vt 1 0
vt 0 1
vn 0 0 1
f 1 2 3
f 1/1 2/2 3/3
f 1//1 2//1 3//1
f 1/1/1 2/2/1 3/3/1
]])
  h.eq(#forms.faces, 4, "four faces")
  h.eq(forms.faces[1].vt, nil, "bare face has no uvs")
  h.eq(forms.faces[1].vn, nil, "bare face has no normals")
  h.eq(forms.faces[2].vt, { 1, 2, 3 }, "v/vt face")
  h.eq(forms.faces[2].vn, nil, "v/vt face has no normals")
  h.eq(forms.faces[3].vt, nil, "v//vn face has no uvs")
  h.eq(forms.faces[3].vn, { 1, 1, 1 }, "v//vn face")
  h.eq(forms.faces[4].vt, { 1, 2, 3 }, "v/vt/vn uvs")
  h.eq(forms.faces[4].vn, { 1, 1, 1 }, "v/vt/vn normals")

  h.group("obj: negative indices")
  local relative = obj.parse([[
v 0 0 0
v 1 0 0
v 0 1 0
f -3 -2 -1
]])
  h.eq(relative.faces[1].v, { 1, 2, 3 }, "negative indices are relative")

  h.group("obj: groups and materials")
  local groups = obj.parse([[
o first
g wall
usemtl brick
v 0 0 0
v 1 0 0
v 0 1 0
f 1 2 3
g floor
usemtl tile
f 1 2 3
o second
f 1 2 3
]])
  h.eq(#groups.objects, 2, "two objects")
  h.eq(groups.objects[1].name, "first", "first object")
  h.eq(groups.objects[1].face_count, 2, "first object faces")
  h.eq(groups.objects[2].first_face, 3, "second object starts at face 3")
  h.eq(#groups.groups, 2, "two groups")
  h.eq(groups.groups[1].name, "wall", "first group")
  h.eq(groups.groups[1].face_count, 1, "first group faces")
  h.eq(groups.groups[2].name, "floor", "second group")
  h.eq(groups.faces[1].group, "wall", "face group")
  h.eq(groups.faces[2].group, "floor", "second face group")
  h.eq(groups.faces[3].group, "floor", "group carries over")
  h.eq(groups.faces[1].material, "brick", "face material")
  h.eq(groups.faces[2].material, "tile", "second face material")
  h.eq(groups.faces[3].material, "tile", "material carries over")
  h.eq(groups.materials, { "brick", "tile" }, "materials")

  h.group("obj: whitespace and endings")
  local crlf = obj.parse("v 0 0 0\r\nv 1 0 0\r\nv 0 1 0\r\nf 1 2 3\r\n")
  h.eq(#crlf.vertices, 3, "CRLF line endings")
  h.eq(#crlf.faces, 1, "CRLF face")
  local bom = obj.parse("\239\187\191v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n")
  h.eq(#bom.vertices, 3, "UTF-8 BOM is skipped")
  local padded = obj.parse("  v   0   0   0  \n\tv 1 0 0\nv 0 1 0\n  f  1  2  3  \n")
  h.eq(#padded.vertices, 3, "extra whitespace")
  h.eq(#padded.faces, 1, "padded face")
  local blank = obj.parse("\n\n\n")
  h.eq(#blank.vertices, 0, "blank text")
  h.eq(#blank.faces, 0, "blank text has no faces")

  h.group("obj: ignored keywords")
  local ignored = obj.parse([[
v 0 0 0
v 1 0 0
v 0 1 0
vp 0.5 0.5
l 1 2
p 1
s 1
curv 0 1 1 2
surf 0 1 1 2 3
f 1 2 3
]])
  h.eq(#ignored.faces, 1, "line and point geometry is ignored")
  h.eq(ignored.faces[1].smooth, "1", "smoothing group recorded")

  h.group("obj: malformed input")
  local function fails(text, needle, label)
    local value, message = obj.parse(text)
    h.eq(value, nil, label .. " returns nil")
    h.ok(type(message) == "string", label .. " returns a message")
    if type(message) == "string" then
      h.contains(message, needle, label .. " message")
    end
  end
  fails("v 0 0\n", "three coordinates", "short vertex")
  fails("v 0 0 x\n", "not a number", "bad vertex number")
  fails("vt\n", "u value", "empty texture coordinate")
  fails("vn 0 0\n", "three components", "short normal")
  fails("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2\n", "at least 3 corners",
      "two-corner face")
  fails("v 0 0 0\nf 1 2 9\n", "out of range", "vertex index out of range")
  fails("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1/9 2 3\n", "out of range",
      "texture index out of range")
  fails("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1/1/1 2 3\n", "out of range",
      "normal index out of range")
  fails("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1/1/1/1 2 3\n", "too many fields",
      "four-field corner")
  fails("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 0 1 2\n", "bad vertex index",
      "zero index")
  fails("v 0 0 0\nv 1 0 0\nv 0 1 0\nf x 1 2\n", "bad vertex index",
      "non-numeric index")
  local value, message = obj.parse(42)
  h.eq(value, nil, "non-string input")
  h.contains(message, "obj:", "non-string message prefix")
  local missing, missing_message = obj.read("no-such-model.obj")
  h.eq(missing, nil, "missing file")
  h.contains(missing_message, "obj:", "missing file message prefix")

  h.group("obj: triangulate")
  h.eq(obj.triangulate({ v = { 1, 2, 3 } }), { { 1, 2, 3 } }, "triangle")
  h.eq(obj.triangulate({ v = { 1, 2, 3, 4 } }), { { 1, 2, 3 }, { 1, 3, 4 } },
      "quad fans into two triangles")
  h.eq(#obj.triangulate({ v = { 1, 2, 3, 4, 5 } }), 3, "pentagon fans into three")
  h.eq(obj.triangulate({ v = { 1, 2 } }), {}, "degenerate face")
  h.eq(obj.triangulate(nil), {}, "nil face")

  h.group("obj: bounds and stats")
  local bounds = obj.bounds(model)
  h.eq(bounds.min, { x = 0, y = 0, z = 0 }, "bounds min")
  h.eq(bounds.max, { x = 1, y = 1, z = 0 }, "bounds max")
  h.eq(bounds.center, { x = 0.5, y = 0.5, z = 0 }, "bounds center")
  h.eq(bounds.size, { x = 1, y = 1, z = 0 }, "bounds size")
  h.eq(obj.bounds({ vertices = {} }), nil, "bounds of an empty model")
  local stats = obj.stats(model)
  h.eq(stats.vertices, 4, "stats vertices")
  h.eq(stats.uvs, 4, "stats uvs")
  h.eq(stats.normals, 1, "stats normals")
  h.eq(stats.faces, 1, "stats faces")
  h.eq(stats.triangles, 2, "stats triangles")
  h.eq(stats.objects, 1, "stats objects")
  h.eq(stats.materials, 1, "stats materials")
  h.eq(obj.stats(nil).faces, 0, "stats of nil")

  h.group("obj: read")
  local path = (os.getenv("TEMP") or os.getenv("TMP") or ".")
      .. "/s2l-test-obj.obj"
  local handle = assert(io.open(path, "wb"))
  handle:write("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n")
  handle:close()
  local from_file = obj.read(path)
  os.remove(path)
  h.ok(from_file ~= nil, "read parses a file")
  h.eq(#from_file.faces, 1, "read face count")
end
