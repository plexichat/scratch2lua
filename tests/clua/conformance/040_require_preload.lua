package.preload.mymod = function(name) return {name = name, n = 1} end
print(require("mymod").name, require("mymod").n)
print(package.loaded.mymod == require("mymod"))
package.preload.other = function(name)
  return {name = name}
end
print(require("other").name)
print(package.loaded.other.name)
print(type(package.searchpath))
print(package.searchpath("nonexistent_xyz", "./?.lua") == nil)
