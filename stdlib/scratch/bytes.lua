-- scratch.bytes -- big- and little-endian scalar readers over byte strings.

local bytes = {}

function bytes.be16(s, i)
  local a, b = s:byte(i, i + 1)
  if not a or not b then
    return nil
  end
  return a * 256 + b
end

function bytes.be32(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  if not a or not b or not c or not d then
    return nil
  end
  return ((a * 256 + b) * 256 + c) * 256 + d
end

function bytes.le16(s, i)
  local a, b = s:byte(i, i + 1)
  if not a or not b then
    return nil
  end
  return a + b * 256
end

function bytes.le32(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  if not a or not b or not c or not d then
    return nil
  end
  return a + b * 256 + c * 65536 + d * 16777216
end

return bytes
