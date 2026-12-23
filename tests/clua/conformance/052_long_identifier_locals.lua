-- Identifiers longer than the VM's short-string intern limit must still
-- resolve to the same local: the parser matches names by TString identity.
local function temporal_lerp_state_following_bool_limits_0_1_speed(x)
  return x + 1
end

local another_very_long_local_name_that_exceeds_forty_characters = 41
print(temporal_lerp_state_following_bool_limits_0_1_speed(another_very_long_local_name_that_exceeds_forty_characters))
local t = { body = temporal_lerp_state_following_bool_limits_0_1_speed }
print(type(t.body), t.body(1))
