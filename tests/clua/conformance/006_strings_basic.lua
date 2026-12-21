local s = "Hello, World"
print(s:len(), #s, s:upper(), s:lower())
print(s:sub(1, 5), s:sub(-5), s:sub(0, 3), s:sub(20), s:sub(3, 2))
print(s:rep(2), s:rep(2, "-"), s:rep(0), s:rep(-1))
print(s:reverse())
print(("abc"):byte(), ("abc"):byte(2), ("abc"):byte(1, 3))
print(string.char(72, 105, 0, 255):byte(1, 4))
print(("x"):rep(3, ","))
