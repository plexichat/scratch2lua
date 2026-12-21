print(type(nil), type(true), type(0), type(1.5), type("x"), type({}), type(print))
print(nil == nil, not nil, not false, 1 == 1.0, "a" == "a", "a" ~= "b")
print(tostring(nil), tostring(true), tostring(false), tostring(42), tostring(-0.5))
local t = {}
print(type(t), rawequal(t, t), rawequal({}, {}))
print(_VERSION)
