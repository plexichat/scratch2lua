local name = "clua_io_test.txt"
os.remove(name)
local f = assert(io.open(name, "wb"))
f:write("line1\n", "line2\n", 42)
f:close()
local g = assert(io.open(name, "rb"))
print(g:read("l"))
print(g:read("L"))
print(g:read("a"))
print(g:read("a"))
print(g:close())
print(io.type(g))
local h = io.open(name, "rb")
for line in h:lines() do print("L", line) end
h:close()
for line in io.lines(name) do print("I", line) end
os.remove(name)
print(io.open("no_such_file_xyz", "rb") == nil)
