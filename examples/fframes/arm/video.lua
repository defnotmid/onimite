-- FFRAMES, ASSEMBLED: arm, after fframes' examples/arm. A 36 second film about a lab robot
-- with a camera eye: the lab lights flicker on, it wakes, spells `fframes` with letter pieces
-- from a rack, throws the "a" across the floor by mistake, and fixes it. 1920x1080 at 60 fps; the
-- score and every effect are the original's, written by its arm-soundtrack
-- (examples/fframes/fetch.sh runs it).
--
--     onimite render examples/fframes/arm/video.lua -o arm.mp4
--
-- arm.lua: the robot and its inverse kinematics; lab.lua: the lab, its textures and its
-- lights; studio.sksl: the studio light; story.lua: the performance and the throw. README.md
-- says where the film differs from the original.

local A = require("arm")
local L = require("lab")
local S = require("story")

local W, H, FPS = 1920, 1080, 60
-- the word the robot spells, the row it spells it on, and the rack the pieces wait in
local WORD, WORD_Z, RACK_Z = "fframes", 1.25, -1.3
local MONO, INK, ORANGE = "IBM Plex Mono", "#1c1d20", "#ff4a00"
local PI = math.pi
local add, sc = vec3_add, vec3_scale


-- ------------------------------------------------------------------ built once

local letters = S.letters(WORD, WORD_Z, RACK_Z)
local story = S.new(letters, WORD_Z, RACK_Z)
local beats, la = story.beats, story.dropped
local DURATION = beats["end"] + 0.6
local BASE, J, FINGERS = A.parts()
local LAB = L.build(RACK_Z)
-- the letters: lacquered, 10 cm deep, edges rounded 12 mm
local LACQUER = A.mat("#111113", 0.2, 0, { clearcoat = 1, clearcoat_roughness = 0.05 })
for _, l in ipairs(letters) do
  l.mesh = A.M({ type = "ExtrudeGeometry", shape = l.shape, depth = 0.076, bevel_thickness = 0.012,
    bevel_size = 0.0118, bevel_offset = -0.0118, bevel_segments = 2, crease_angle = PI / 4 }, LACQUER, { 0, 0, -0.038 })
end
-- the eye: the iris that glows, the lid that blinks; the status light; the base's ring
local IRIS = { type = "CircleGeometry", radius = 0.008, segments = 24 }
local DOT = { type = "SphereGeometry", radius = 0.008, width_segments = 16, height_segments = 8 }
local RING = { type = "TorusGeometry", radius = 0.336, tube = 0.008, radial_segments = 8, tubular_segments = 128 }
local function glow(color, intensity)
  return A.mat("#111111", 0.5, 0, { emissive = color, emissive_intensity = intensity })
end

-- ------------------------------------------------------------------ the story at t

local SHOW_OFF, REACTION = letters[3].placed + 0.45, beats.drop + 1.25
local R_START, LAST = letters[3].placed - 1.2, letters[7].placed

-- the light level of the lab: off, a flicker, then on
local function lights(t)
  local x = t - beats.lights
  if x < 0 then return 0 end
  if x < 0.35 then
    local n = 0
    for _, f in ipairs { 0, 0.06, 0.12, 0.2, 0.27 } do if x >= f then n = n + 1 end end
    return n % 2 == 1 and 0.75 or 0.08
  end
  return smoothstep(0.35, 0.6, x) * 0.25 + 0.75
end
-- how open the eye is: it opens after the boot and blinks
local function lid(t)
  local blink = 0
  for _, b in ipairs(story.blinks) do blink = math.max(blink, 1 - smoothstep(0, 0.07, math.abs(t - b))) end
  return smoothstep(beats.wake + 0.6, beats.wake + 1.0, t) * (1 - blink)
end

-- ------------------------------------------------------------------ the cameras

-- the mean of a point of the arm over the last 0.2 s, so that the cameras follow smoothly
local function lagged(t, point)
  local s = { 0, 0, 0 }
  for k = 0, 4 do s = add(s, point((S.sample(math.max(t - k * 0.05, 0))))) end
  return sc(s, 0.2)
end
local function tip(q) return (mat4_decompose(A.tip(q))) end
-- a camera through a lens: sharp at `focus` (a point or a distance), at `f_stop` (the lab is a
-- miniature, so its shallow focus is a wide aperture)
local function cam(fov, position, target, focus, f_stop)
  return { type = "PerspectiveCamera", fov = fov, near = 0.05, far = 500, position = position, target = target,
    focus = focus, f_stop = f_stop }
end
local function orbit(target, d, az, el)
  az, el = math.rad(az), math.rad(el)
  return add(target, sc({ math.sin(az) * math.cos(el), math.sin(el), math.cos(az) * math.cos(el) }, d))
end

-- the cut list: one camera for each part of the story
local function camera(t)
  if t < beats.work then
    -- hello: a low camera at the front right; the robot looks into this lens
    local x, e = progress(t, 0, beats.work), lagged(t, A.eye)
    local position = add(S.HELLO, { 0.25 * (1 - x), 0.05 * x, 0.35 * (1 - x) })
    return cam(30, position, vec3_lerp(e, { 0, 0.9, 0.6 }, 0.35), e, 0.94)
  elseif t < R_START then
    -- work: a slow orbit that follows the gripper
    local x, p = progress(t, beats.work, R_START), lagged(t, tip)
    local target = vec3_lerp({ 0, 0.75, 0.2 }, p, 0.25)
    return cam(32, orbit(target, 5.4 - 0.4 * x, -42 + 24 * x, 13), target, p, 0.9)
  elseif t < SHOW_OFF then
    -- low at the word when the r arrives
    local target = { -0.35, 0.33, WORD_Z }
    return cam(30, { 1.35, 0.42, 3.15 }, target, target, 1.5)
  elseif t < REACTION then
    -- wide for the swing and the throw
    local x = progress(t, SHOW_OFF, REACTION)
    return cam(36, { 3.7 - 0.3 * x, 1.75, 4.4 - 0.3 * x }, { -0.25, 0.75, 0.25 }, 5.6, 1.1)
  elseif t < beats.recover then
    -- close on the eye; the robot looks into the lens
    local e = lagged(t, A.eye)
    return cam(28, S.GUILTY, vec3_lerp(e, { -0.2, 0.6, 0.6 }, 0.15), e, 1.8)
  elseif t < beats.finish then
    -- low near the fallen letter while the robot moves over carefully
    local letter = mat4_decompose(S.world(story, la, t))
    local target = vec3_lerp(letter, lagged(t, tip), 0.4)
    return cam(34, { 2.9, 0.75, 2.9 }, add(target, { 0, 0.1, 0 }), target, 1.2)
  elseif t < LAST + 0.3 then
    -- high and wide for the fast work
    local x = progress(t, beats.finish, LAST + 0.3)
    return cam(32, orbit({ 0, 0.55, 0.35 }, 6.4, 28 - 18 * x, 24 - 4 * x), { 0, 0.55, 0.35 }, 6.4, 1.6)
  end
  -- the word, with the robot behind it as it bows
  local x = smoothstep(LAST + 0.3, beats["end"], t)
  return cam(30, add(S.FINAL, { 0, -0.05 * x, -0.5 * x }), { 0, 0.92, 0.55 }, S.FINAL[3] - WORD_Z - 0.5 * x, 1.3)
end

-- ------------------------------------------------------------------ a moment: the scene at t

-- The lab at t.
local function moment(t)
  local q, gap = S.sample(t)
  local level = lights(t)
  local c = camera(t)
  local world = A.joints_world(q)
  local booting = smoothstep(beats.wake, beats.wake + 0.5, t)
  -- the eye flickers when it comes on; it glows up to 7
  local waking = t >= beats.wake + 0.5 and t < beats.wake + 0.8
  local flicker = (waking and hash(math.floor((t - beats.wake) * 40), 5) > 0.5) and 0.3 or 1
  local iris = 7 * smoothstep(beats.wake + 0.5, beats.wake + 0.8, t) * flicker
  local open = clamp01(lid(t))
  local ring = 0.8 + booting * (2.2 + 0.8 * math.max(math.sin(t * 2), 0)) + 3 * smoothstep(beats.tada, beats.tada + 0.3, t)

  -- the letters: in the gripper (in J6) or in the world
  local carrying, held, placed = false, {}, {}
  for _, l in ipairs(letters) do
    local p = S.phase(l, t)
    if p.carried then
      carrying = true
      local position, rotation = mat4_decompose(mat4_multiply(mat4_compose({ 0, 0, A.GRIP }), p.carried))
      held[#held + 1] = { position = position, rotation = rotation, meshes = { l.mesh } }
    else
      local position, rotation = mat4_decompose(S.world(story, l, t))
      placed[#placed + 1] = { position = position, rotation = rotation, meshes = { l.mesh } }
    end
  end
  gap = clamp(gap, 0, A.OPEN)
  held[#held + 1] = { position = { -gap, 0, 0 }, meshes = FINGERS[1] }
  held[#held + 1] = { position = { gap, 0, 0 }, meshes = FINGERS[2] }
  -- J6: the status light, the eye and the gripper
  local j6 = {
    A.M(DOT, glow(ORANGE, carrying and 7 or 0.5 * booting), { 0.11, -0.043, 0.09 }),
    A.M(IRIS, glow("#ffb070", iris), add(A.EYE, { 0, 0, 0.0325 }), nil, { scale = { 1, math.max(open, 0.05), 1 } }),
    A.rbox(0.056, 0.03, 0.006, 0.003, 1, A.P.graphite, add(A.EYE, { 0, 0.012 + 0.018 * open, 0.036 }), nil,
      { scale = { 1, 1 - 0.7 * open, 1 } }),
  }
  for _, m in ipairs(J[6]) do j6[#j6 + 1] = m end
  local g = { position = A.JOINT_AT[6], rotation = A.joint_euler(q, 6), meshes = j6, groups = held }
  for i = 5, 1, -1 do
    g = { position = A.JOINT_AT[i], rotation = A.joint_euler(q, i), meshes = J[i], groups = { g } }
  end
  local base = { A.M(RING, glow(ORANGE, ring), { 0, 0.385, 0 }, { PI / 2, 0, 0 }) }
  for _, m in ipairs(BASE) do base[#base + 1] = m end
  placed[#placed + 1] = { meshes = base, groups = { g } }

  local meshes = A.spring(world)
  for _, m in ipairs(LAB) do meshes[#meshes + 1] = m end
  L.STRIPS.emissive_intensity = 2.2 * level
  local lamps, air = L.lights(level)
  local view = { x = 0, y = 0, w = W, h = H, camera = c, background = air,
    fog = { type = "FogExp2", color = air, density = 0.045 },
    tone_mapping = "neutral", tone_mapping_exposure = 0.92, bloom = { threshold = 1.2, intensity = 0.2, radius = 24 },
    environment = L.STUDIO, environment_intensity = L.STUDIO_PEAK * 0.6 * math.max(level, 0.04), reflector = L.REFLECTOR,
    lights = lamps, meshes = meshes, groups = placed }
  view3d(view)
end

-- ------------------------------------------------------------------ the overlay

-- the console, the counter, the caption and the fades
local function overlay(t)
  local placed = 0
  for _, l in ipairs(letters) do if S.phase(l, t).placed then placed = placed + 1 end end
  -- the console is dark ink; it shows once the robot wakes
  local ui = smoothstep(beats.wake, beats.wake + 0.4, t) * (1 - smoothstep(beats["end"] - 0.6, beats["end"], t))
  group({ opacity = ui }, function()
    local function line(s, x, y, o)
      text(merge({ s, x = x, y = y, font = MONO, weight = 600, size = 14, letter_spacing = 3, fill = INK }, o))
    end
    line("OD-ARM 7.2", 96, 100)
    line("LAB 3  /  CELL R-07", 96, 122, { opacity = 0.5 })
    line(string.format("%02d / %02d", placed, #letters), 1824, 100, { align = "right" })
    line("PIECES IN PLACE", 1824, 122, { align = "right", opacity = 0.5 })
    -- the last five lines type out, the newest at the bottom with a cursor
    local shown = {}
    for _, l in ipairs(story.log) do if l.t <= t then shown[#shown + 1] = l end end
    local first = math.max(#shown - 4, 1)
    local n = #shown - first + 1
    for i = first, #shown do
      local l, k = shown[i], i - first
      local cursor = (k == n - 1 and fract(t * 2.5) < 0.5) and "_" or ""
      line("> " .. l.text:sub(1, math.floor((t - l.t) * 45)) .. cursor, 96, 1000 - (n - 1 - k) * 24,
        { weight = 400, size = 15, letter_spacing = 1.5, fill = l.alert and ORANGE or INK, opacity = 0.35 + 0.65 * (k + 1) / n })
    end
  end)
  group({ opacity = smoothstep(beats.tada + 0.3, beats.tada + 0.8, t) }, function()
    rect { x = 938, y = 968, w = 44, h = 2, fill = ORANGE }
    text { "BUILT WITH FFRAMES-3D", x = 960, y = 1004, align = "center", font = MONO, size = 13, letter_spacing = 6,
      fill = INK, opacity = 0.6 }
  end)
  local black = math.max(1 - smoothstep(0, 0.4, t), smoothstep(DURATION - 0.5, DURATION, t))
  rect { x = 0, y = 0, w = W, h = H, fill = "#000000", opacity = black }
end

-- ------------------------------------------------------------------ the sound

local GAINS = { lights = -4, boot = -16, blink = -16, curious = -15, happy = -16, grip = -10, place = -5, whoosh = -16,
  scratch = -4, uhoh = -13, sigh = -14, pat = -9, proud = -15, tada = -14 }
local tracks = { { "music.wav", start = 0, gain_db = -4 }, { "room.wav", start = 0, gain_db = -18, fade_in = 0.5 },
  { "servos.wav", start = 0, gain_db = -11 } }
for _, s in ipairs(story.sounds) do
  tracks[#tracks + 1] = { s.name .. ".wav", start = math.max(s.t, 0), gain_db = s.gain or GAINS[s.name] }
end

video { width = W, height = H, fps = FPS, duration = { frames = math.floor(DURATION * FPS + 1e-4) },
  background = "#000000", audio = tracks, master_gain_db = 6.5, limiter = { ceiling_db = -1.3 },
  render = function(f)
    moment(f.seconds)
    overlay(f.seconds)
  end }
