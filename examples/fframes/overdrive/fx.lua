-- The effects: the headlights' beams, the landing's shock wave, flash and debris, the cannon's
-- charge, muzzle flash and beam, sparks where panels lock and where the robot lands and
-- fires, the rain and the dust. fx.at(t, s, frames, camera) gives what the view adds.

local robot = require("robot")
local story = require("story")
local stage = require("stage")
local CYAN = robot.CYAN
local impact = story.impact
local LAND, FIRE, CHARGE = story.LAND, story.FIRE, story.CHARGE

local F = {}
local FLAT = { -math.pi / 2, 0, 0 }
local UP = { 0, 1, 0 }

-- a soft round dot for the particles
local DOT = bake { name = "dot", w = 64, h = 64, draw = function()
  circle { cx = 32, cy = 32, r = 32, fill = radial_gradient { cx = 32, cy = 32, r = 32,
    stops = { { 0, "#ffffff" }, { 0.4, rgba(255, 255, 255, 0.6) }, { 1, rgba(255, 255, 255, 0) } } } }
end }

local function glow(color, level, extra)
  local m = { type = "MeshStandardMaterial", color = "#000000", roughness = 1, emissive = color, emissive_intensity = level,
    blending = "additive" }
  for k, v in pairs(extra or {}) do m[k] = v end
  return m
end
-- a random direction from seed i
local function direction(i)
  local z, a = 2 * hash(i, 21) - 1, 2 * math.pi * hash(i, 22)
  local r = math.sqrt(1 - z * z)
  return { r * math.cos(a), r * math.sin(a), z }
end

-- The debris thrown up by the landing: 18 rocks, each its size, launch and spin.
local ROCKS = {}
for i = 0, 17 do
  local d, h = direction(i * 13 + 200), hash(i, 23)
  ROCKS[#ROCKS + 1] = { size = 0.06 + 0.1 * h, velocity = { d[1] * 6, 3 + 6 * h, d[3] * 6 + 2 },
    spin = vec3_scale(direction(i * 13 + 201), 6 + 10 * hash(i, 24)) }
end

-- The spark bursts, made once: one where each panel locks or comes off (moving with it), one
-- at the landing and one at the muzzle when it fires.
local BURSTS = {}
for n, lock in ipairs(story.panel_locks()) do
  local t, i = lock[1], lock[2]
  local s, frames = story.shot_robot(t)
  local s0, frames0 = story.shot_robot(t - 0.01)
  local p = robot.panel_position(s, frames, i)
  local v = vec3_scale(vec3_sub(p, robot.panel_position(s0, frames0, i)), 100 * 0.8)
  BURSTS[#BURSTS + 1] = { t = t, position = p, velocity = v, count = 10, speed = 5, seed = n * 31, color = "#ffa040" }
end
BURSTS[#BURSTS + 1] = { t = LAND, position = { 0, 0.1, 0.6 }, velocity = { 0, 0, 0 }, count = 90, speed = 9, seed = 900, color = "#ffb050" }
do
  local _, frames = story.shot_robot(FIRE)
  BURSTS[#BURSTS + 1] = { t = FIRE, position = vec3_apply_mat4({ 0, 0, 0 }, frames.muzzle), velocity = { 0, 0, 0 },
    count = 50, speed = 7, seed = 950, color = "#9ff4ff" }
end
local SPARKS = {}
for _, b in ipairs(BURSTS) do
  SPARKS[#SPARKS + 1] = { rate = 0, bursts = { { t = b.t, count = b.count } }, seed = b.seed, lifetime = 0.45,
    position = b.position, spread = 0.03, velocity = vec3_add(b.velocity, { 0, 0.45 * b.speed, 0 }),
    velocity_spread = { 0.7 * b.speed, 0.4 * b.speed, 0.7 * b.speed }, gravity = { 0, -9.8, 0 },
    size = 0.035, size_end = 0.01, color = b.color, opacity = 1, opacity_end = 0, map = DOT, additive = true }
end
-- the dust the landing raises, spreading out and fading
SPARKS[#SPARKS + 1] = { rate = 0, bursts = { { t = LAND, count = 50 } }, seed = 400, lifetime = 1.8,
  position = { 0, 0.25, 0.6 }, spread = 0.3, velocity = { 0, 0.3, 0 }, velocity_spread = { 4.5, 0.3, 4.5 },
  size = 0.35, size_end = 1.25, color = "#6a6878", opacity = 0.22, opacity_end = 0, map = DOT }

-- two directions square to `d` and to each other
local function across(d)
  local a = math.abs(d[2]) < 0.9 and UP or { 1, 0, 0 }
  local u = vec3_normalize(vec3_cross(d, a))
  return u, vec3_cross(d, u)
end

function F.at(t, s, frames, camera)
  local meshes, lights = {}, {}
  local function add(m) meshes[#meshes + 1] = m end

  -- the headlight and its two beams while the car is a car
  local headlights = s.headlights / 7 * (1 - s.morph)
  local car_turn = select(2, robot.trs(s.car))
  local lamp = vec3_apply_mat4({ 0, 0.62, 2.3 }, s.car)
  local spot = { type = "SpotLight", color = "#e8f2ff", intensity = 30 * headlights, position = lamp,
    target = vec3_add(lamp, vec3_apply_quat({ 0, -0.18, 1 }, car_turn)), angle = math.rad(28), penumbra = 0.5 }
  -- each beam a cone 10 long from its lamp, tipped 5 degrees down, fading along it
  local beam_turn = quat_multiply(car_turn, robot.q(5 - 90))
  for _, side in ipairs { -1, 1 } do
    add { position = vec3_add(vec3_apply_mat4({ side * 0.6, 0.64, 2.2 }, s.car), vec3_apply_quat({ 0, -5, 0 }, beam_turn)),
      rotation = quat_to_euler(beam_turn),
      geometry = { type = "CylinderGeometry", radius_top = 0, radius_bottom = 1.5, height = 10, radial_segments = 32, open_ended = true },
      material = { type = "MeshBasicMaterial", color = "#cfe4ff", map = stage.CONE, opacity = 0.022 * headlights,
        blending = "additive", side = "double" } }
  end

  -- the landing: a shock wave ring, a flash of light and the debris
  local age = t - LAND
  if age >= 0 and age < 1 then
    local r = 0.5 + 16 * (1 - math.exp(-age * 3.5))
    add { geometry = { type = "RingGeometry", inner_radius = 0.86, outer_radius = 1, theta_segments = 128 },
      position = { 0, 0.04, 0.4 }, rotation = FLAT, scale = { r, r, 1 },
      material = glow(CYAN, 14 * (1 - age) ^ 2, { side = "double" }) }
  end
  lights[#lights + 1] = { type = "PointLight", color = CYAN, intensity = 450 * impact(t, LAND, 8), position = { 0, 0.7, 0.9 } }
  if age > 0 then
    local a, rocks = math.min(age, 1.6), {}
    for i, rock in ipairs(ROCKS) do
      local p = vec3_add(vec3_add({ 0, 0.15, 0.6 }, vec3_scale(rock.velocity, a)), { 0, -4.9 * a * a, 0 })
      p[2] = math.max(p[2], 0.06)
      local spin = vec3_length(rock.spin)
      rocks[i] = { position = p, scale = rock.size,
        rotation = quat_to_euler(quat_from_axis_angle(vec3_scale(rock.spin, 1 / spin), spin * math.min(a, 1.2))) }
    end
    add { geometry = { type = "SphereGeometry", radius = 1, width_segments = 5, height_segments = 3 }, instances = rocks,
      material = { type = "MeshStandardMaterial", color = "#1a1b20", roughness = 0.8, flat_shading = true }, cast_shadow = true }
  end

  -- the cannon: the charge glowing at the muzzle, the shot's flash and its beam
  local muzzle = vec3_apply_mat4({ 0, 0, 0 }, frames.muzzle)
  local dir = vec3_sub(vec3_apply_mat4({ 0, -1, 0 }, frames.muzzle), muzzle)
  dir = vec3_length(dir) > 1e-6 and vec3_normalize(dir) or { 0, 0, 1 }
  local fired = smoothstep(FIRE - 0.01, FIRE, t)
  local flash = 0.08 * math.min(s.charge / 10, 1) + 0.35 * impact(t, FIRE, 12) * fired
  if flash > 0.002 then
    add { geometry = { type = "SphereGeometry", radius = 1, width_segments = 24, height_segments = 12 }, position = muzzle,
      scale = flash, material = glow("#bff6ff", 4 + s.charge * 0.5) }
  end
  lights[#lights + 1] = { type = "PointLight", color = CYAN, intensity = 4 * s.charge + 140 * impact(t, FIRE, 10) * fired,
    position = vec3_add(muzzle, vec3_scale(dir, 0.3)) }
  local beam = fired * (1 - smoothstep(FIRE + 0.12, FIRE + 0.45, t))
  if beam > 0 then
    local along = quat_to_euler(quat_from_unit_vectors(UP, dir))
    for _, b in ipairs { { 0.16, CYAN, 6, 24 }, { 0.05, "#ffffff", 14, 16 } } do
      local r = b[1] * (0.4 + 0.6 * beam)
      add { geometry = { type = "CylinderGeometry", radius_top = 1, radius_bottom = 1, height = 1, radial_segments = b[4] },
        position = vec3_add(muzzle, vec3_scale(dir, 40)), rotation = along, scale = { r, 80, r },
        material = glow(b[2], b[3] * beam, { side = "double" }) }
    end
  end

  -- streaks of light: the charge spiralling into the muzzle, and the rain
  local points, colors = {}, {}
  if t >= CHARGE and t < FIRE then
    local u_axis, v_axis = across(dir)
    for i = 0, 69 do
      local u = ((t - CHARGE) * 1.6 + hash(i, 31)) % 1
      local radius, angle = 1.8 * (1 - u) ^ 2, i * 2.4 + u * 9
      local p = vec3_add(vec3_add(muzzle, vec3_add(vec3_scale(u_axis, math.cos(angle) * radius), vec3_scale(v_axis, math.sin(angle) * radius))),
        vec3_scale(dir, (1 - u) * 0.9))
      points[#points + 1] = p
      points[#points + 1] = vec3_add(p, vec3_scale(vec3_sub(muzzle, p), 0.08))
      local c = rgba(127, 240, 255, math.min((3 + 12 * u) / 15, 1))
      colors[#colors + 1] = c
      colors[#colors + 1] = c
    end
  end
  if #points > 0 then
    add { geometry = { type = "LineSegmentsGeometry", points = points, colors = colors },
      material = { type = "LineBasicMaterial", color = "#ffffff", linewidth = 0.024, blending = "additive" } }
  end
  -- the rain: 900 drops falling through a 22 by 12 by 22 box that moves with the camera;
  -- drops near the lens fade out (every drop stays in the list, so motion blur pairs each
  -- with itself)
  local rain, wet, cam = {}, {}, camera.position
  for i = 0, 899 do
    local x = cam[1] + (hash(i * 3, 41) * 22 - cam[1]) % 22 - 11
    local z = cam[3] + (hash(i * 3 + 2, 41) * 22 - cam[3]) % 22 - 11
    local drop = { x, (hash(i * 3 + 1, 41) * 12 - t * 16) % 12, z }
    local c = rgba(168, 200, 255, 0.35 * smoothstep(2, 4, vec3_distance(drop, cam)))
    rain[#rain + 1] = drop
    rain[#rain + 1] = vec3_add(drop, { 0.15, 0.45, 0 })
    wet[#wet + 1] = c
    wet[#wet + 1] = c
  end
  add { geometry = { type = "LineSegmentsGeometry", points = rain, colors = wet },
    material = { type = "LineBasicMaterial", color = "#ffffff", linewidth = 0.01, blending = "additive" } }

  return meshes, lights, spot, SPARKS
end

-- how much the rim lights are on: from the landing to the leap
function F.hero(t)
  return smoothstep(LAND - 0.1, LAND + 0.4, t) * (1 - smoothstep(story.LEAP, story.LEAP + 0.5, t))
end

return F
