-- UNIT 01: assembly, after fframes' examples/assembly. Thirteen parts glide in from out of
-- frame and snap together into a slender robot in a white studio, a part on each beat of a
-- 100 bpm drone and then on each half beat; the orange line across the visor lights up, the
-- head turns to the lens and the title comes in. 1920x1080 at 60 fps, 11 seconds.
--
--     onimite render examples/fframes/assembly/video.lua -o assembly.mp4
--
-- track.lua: the drone (a song{}) and the sounds of the parts (sound{} clips); studio.sksl:
-- the studio light. README.md says where the film differs from the original.

local sound = require("track")

local W, H, FPS, DURATION = 1920, 1080, 60, 11
local MONO, INK, ORANGE = "IBM Plex Mono", "#161616", "#ff4a00"
local PI, rad = math.pi, math.rad
local add, sc = vec3_add, vec3_scale

-- ------------------------------------------------------------------ the beats

-- The song is the clock: each part snaps on a beat, from beat 7 on every half beat, the head
-- on a beat of its own; a part travels for 1.5 s before its snap.
local T = sound.score.time
local SNAPS = {}
for i, b in ipairs { 3, 4, 5, 6, 7, 8, 8.5, 9, 9.5, 10, 10.5, 11, 12 } do SNAPS[i] = T(b) end
cue("snap", SNAPS)
local ACCENT = cue("accent", T(13))  -- the orange line across the visor lights up
local TURN = T(13.5)                 -- the head turns to the camera
local TITLE = cue("title", T(14))    -- the title comes in
local TRAVEL, GLIDE = 1.5, 0.78      -- the travel, and the share of it that glides

-- ------------------------------------------------------------------ the studio

local STUDIO_PEAK = 2.5
local STUDIO = bake { name = "studio", w = 1024, h = 512, draw = function()
  shader { src = "studio.sksl", x = 0, y = 0, w = 1024, h = 512 }
end }

-- ------------------------------------------------------------------ the robot, built once

local CERAMIC = { type = "MeshPhysicalMaterial", color = "#f2f2ef", roughness = 0.55, clearcoat = 0.3 }
local GRAPHITE = { color = "#2a2b2e", metalness = 1, roughness = 0.38 }
local CHROME = { color = "#e2e5e9", metalness = 1, roughness = 0.14 }

local function mesh(geometry, material, position, extra)
  return merge({ geometry = geometry, material = material, position = position, cast_shadow = true,
    receive_shadow = true }, extra)
end
-- the joints are one sphere, scaled
local BALL = { type = "SphereGeometry", radius = 1, width_segments = 32, height_segments = 16 }
local function ball(r, material, position) return mesh(BALL, material, position, { scale = r }) end
local function capsule(r, length)
  return { type = "CapsuleGeometry", radius = r, height = length, cap_segments = 8, radial_segments = 40 }
end
local function rbox(w, h, d, r, segments)
  return { type = "RoundedBoxGeometry", width = w, height = h, depth = d, radius = r, segments = segments }
end

-- The foot: a wedge in profile, 13 cm wide with its edges rounded 3 cm, the toe forward. An
-- outline is y down, so the profile's heights are negative.
local FOOT = { type = "ExtrudeGeometry", shape = outline { d = "M-0.1 0 L0.2 0 L0.2 -0.04 L0.02 -0.09 L-0.1 -0.09 Z" },
  depth = 0.07, bevel_thickness = 0.03, bevel_size = 0.03, bevel_offset = -0.03, bevel_segments = 3 }
-- the torso: a turned profile, flattened front to back
local TORSO = { type = "LatheGeometry", segments = 96, points = { { 0, 0 }, { 0.1, 0.005 }, { 0.13, 0.05 },
  { 0.15, 0.14 }, { 0.21, 0.32 }, { 0.245, 0.45 }, { 0.25, 0.52 }, { 0.23, 0.58 }, { 0.15, 0.63 }, { 0, 0.645 } } }
local ACCENT_MATERIAL = { color = "#1a1a1a", roughness = 0.5, emissive = ORANGE, emissive_intensity = 0 }

-- The parts in the order they snap: a name for the readout, a place, a turn, a start beside
-- the robot out of frame (relative to the place) and the meshes, in the part's own frame.
-- The robot is slender: 2.3 m tall, with long limbs and a tapered torso.
local PARTS = {}
local function part(name, at, from, meshes, turn)
  PARTS[#PARTS + 1] = { name = name, at = at, from = from, meshes = meshes, turn = turn or { 0, 0, 0, 1 } }
end
local function side(s, up, z) return { 4.2 * s, up, z } end
local function lr(name, s) return name .. (s > 0 and " L" or " R") end
local function zx(z, x) -- a turn about Z, then about the turned X
  return quat_multiply(quat_from_axis_angle({ 0, 0, 1 }, rad(z)), quat_from_axis_angle({ 1, 0, 0 }, rad(x)))
end
for _, s in ipairs { 1, -1 } do
  part(lr("FOOT", s), { s * 0.13, 0, 0 }, side(s, 0.6, 1.0),
    { mesh(FOOT, GRAPHITE, { 0.035, 0, 0 }, { rotation = { 0, -PI / 2, 0 } }) })
end
for _, s in ipairs { 1, -1 } do
  part(lr("SHIN", s), { s * 0.13, 0.36, 0 }, side(s, 1.4, -0.6),
    { ball(0.055, CHROME, { 0, -0.27, 0 }), mesh(capsule(0.06, 0.4), CERAMIC, { 0, 0.02, 0 }) })
end
for _, s in ipairs { 1, -1 } do
  part(lr("THIGH", s), { s * 0.13, 0.88, 0 }, side(s, 2.2, 0.8),
    { ball(0.064, CHROME, { 0, -0.27, 0 }), mesh(capsule(0.078, 0.38), CERAMIC, { 0, 0.03, 0 }) })
end
part("PELVIS", { 0, 1.2, 0 }, { 0, 0.4, -4.5 }, { mesh(rbox(0.34, 0.14, 0.2, 0.06, 5), GRAPHITE) })
part("TORSO", { 0, 1.28, 0 }, { 0, 3.6, 0 }, {
  mesh(TORSO, CERAMIC, nil, { scale = { 1, 1, 0.62 } }),
  mesh(rbox(0.12, 0.01, 0.01, 0.004, 2), GRAPHITE, { 0, 0.3, 0.128 }),
  mesh({ type = "CylinderGeometry", radius_top = 0.035, radius_bottom = 0.04, height = 0.12, radial_segments = 32 },
    CHROME, { 0, 0.68, 0 }),
})
for _, s in ipairs { 1, -1 } do
  part(lr("ARM", s), { s * 0.33, 1.56, 0 }, side(s, 2.6, -0.4), {
    ball(0.06, CHROME, { 0, 0.19, 0 }),
    mesh({ type = "SphereGeometry", radius = 0.085, width_segments = 48, height_segments = 24,
      theta_length = rad(100) }, GRAPHITE, { 0, 0.21, 0 }),
    mesh(capsule(0.056, 0.3), CERAMIC, { 0, -0.04, 0 }),
  }, zx(s * 6, 0))
end
for _, s in ipairs { 1, -1 } do
  part(lr("FOREARM", s), { s * 0.36, 1.12, 0.03 }, side(s, 0.9, 1.2), {
    ball(0.048, CHROME, { 0, 0.2, 0 }),
    mesh(capsule(0.05, 0.28), GRAPHITE),
    mesh({ type = "CapsuleGeometry", radius = 0.045, height = 0.06, cap_segments = 8, radial_segments = 32 },
      CERAMIC, { 0, -0.25, 0.01 }),
  }, zx(s * 3, -5))
end
part("HEAD", { 0, 2.1, 0 }, { 0, 4.0, 0.6 }, {
  mesh({ type = "SphereGeometry", radius = 1, width_segments = 64, height_segments = 32 }, CERAMIC, nil,
    { scale = { 0.13, 0.17, 0.15 } }),
  mesh(rbox(0.235, 0.055, 0.15, 0.027, 5), GRAPHITE, { 0, 0.02, 0.085 }),
})
local HEAD = PARTS[#PARTS]
-- Each part comes in tumbling: turned 70 to 130 degrees about a direction of its own, which
-- it turns out of as it glides.
for i, p in ipairs(PARTS) do
  local u, phi = hash(i, 1) * 2 - 1, hash(i, 2) * 2 * PI
  local r = math.sqrt(1 - u * u)
  p.spin = quat_from_axis_angle({ r * math.cos(phi), u, r * math.sin(phi) }, rad(70 + 60 * hash(i, 3)))
  p.away = vec3_normalize(p.from)
end

-- ------------------------------------------------------------------ the robot at t

local NO_TURN = { 0, 0, 0, 1 }
-- an exponential decay from `at`, 0 before
local function after(t, at, rate) return t < at and 0 or math.exp(-(t - at) * rate) end

-- The parts in the scene at t, each a group: a slow glide that stops 18 cm short and hovers,
-- then a fast snap into place. Each snap pushes the whole body down a little.
local function robot(t)
  local settle = 0
  for _, s in ipairs(SNAPS) do settle = settle + after(t, s, 18) * clamp(t - s, 0, 0.2) * 0.02 end
  local turn = ease(ease_in_out, progress(t, TURN, TURN + 0.7), 1)
  local groups = {}
  for i, p in ipairs(PARTS) do
    local x = progress(t, SNAPS[i] - TRAVEL, SNAPS[i])
    if t >= SNAPS[i] - TRAVEL then
      local glide = ease(ease_in_out, x / GLIDE, 1)
      local snap = ease(ease_in, (x - GLIDE) / (1 - GLIDE), 1)
      local offset = add(sc(p.from, 1 - glide), sc(p.away, 0.18 * (1 - snap) * glide))
      local q = quat_multiply(quat_slerp(p.spin, NO_TURN, glide), p.turn)
      local meshes = p.meshes
      if p == HEAD then
        -- the head turns to the camera, and the line across its visor lights up with a flicker
        q = quat_multiply(quat_multiply(quat_from_axis_angle({ 0, 1, 0 }, rad(-16 * turn)),
          quat_from_axis_angle({ 1, 0, 0 }, rad(-4 * turn))), q)
        local flicker = 1
        if t >= ACCENT and t < ACCENT + 0.18 and hash(math.floor((t - ACCENT) * 50), 4) <= 0.45 then flicker = 0.2 end
        meshes = { meshes[1], meshes[2], mesh(rbox(0.16, 0.006, 0.01, 0.003, 2), merge(ACCENT_MATERIAL,
          { emissive_intensity = 6 * smoothstep(ACCENT, ACCENT + 0.05, t) * flicker }), { 0, 0.02, 0.161 }) }
      end
      groups[#groups + 1] = { position = add(add(p.at, offset), { 0, -settle, 0 }), rotation = quat_to_euler(q),
        meshes = meshes }
    end
  end
  return groups
end

-- A camera at `distance` from `target`, `azimuth` degrees round from +Z and `elevation` up.
local function orbit(target, distance, azimuth, elevation)
  local az, el = rad(azimuth), rad(elevation)
  return add(target, sc({ math.sin(az) * math.cos(el), math.sin(el), math.cos(az) * math.cos(el) }, distance))
end
-- Hand-held shake: smooth noise moves the target across the image and rolls the camera,
-- `amount` about the angle in radians.
local function shake(c, t, amount, seed)
  local f = vec3_normalize(vec3_sub(c.target, c.position))
  local right = vec3_normalize(vec3_cross(f, { 0, 1, 0 }))
  local up = vec3_cross(right, f)
  local dx = noise(t * 4.5, seed) + 0.5 * noise(t * 10.35, seed + 17)
  local dy = noise(t * 4.5, seed + 31) + 0.5 * noise(t * 9.45, seed + 47)
  local reach = amount * vec3_distance(c.position, c.target)
  c.target = add(c.target, add(sc(right, dx * reach), sc(up, dy * reach)))
  c.up = vec3_apply_quat(up, quat_from_axis_angle(f, noise(t * 3.15, seed + 59) * amount * 0.5))
  return c
end

-- One slow orbit, and a slow push in from the head's turn to the end; each snap shakes it.
local function camera(t)
  local x, push = t / DURATION, ease(ease_in_out, progress(t, TURN, DURATION), 1)
  local target = { 0, 1.14 + 0.1 * push, 0 }
  local position = orbit(target, 5.9 - 0.7 * x - 0.3 * push, -38 + 50 * ease(ease_in_out, x, 1), 7 + 4 * x)
  local hit = 0
  for _, s in ipairs(SNAPS) do hit = hit + after(t, s, 25) end
  return shake({ type = "PerspectiveCamera", fov = 28, position = position, target = target }, t, hit * 0.0012, 4)
end

-- ------------------------------------------------------------------ the overlay

-- The readout (the count and the last part's name), the title and the fades.
local function overlay(t)
  local n = 0
  for _, s in ipairs(SNAPS) do if s <= t then n = n + 1 end end
  group({ opacity = smoothstep(0.4, 1, t) * (1 - smoothstep(TITLE - 0.3, TITLE, t)) }, function()
    local function line(s, x, y, o)
      text(merge({ s, x = x, y = y, font = MONO, weight = 600, size = 14, letter_spacing = 4, fill = INK }, o))
    end
    line("UNIT 01", 96, 104)
    line("ASSEMBLY SEQUENCE", 96, 128, { opacity = 0.45 })
    line(("%02d / %02d"):format(n, #SNAPS), 1824, 104, { align = "right" })
    if n > 0 then line(PARTS[n].name, 1824, 128, { align = "right", opacity = 0.45 }) end
    rect { x = 1584, y = 972, w = 240, h = 1, fill = INK, opacity = 0.2 }
    if n > 0 then rect { x = 1584, y = 972, w = n / #SNAPS * 240, h = 1, fill = INK } end
  end)
  group({ opacity = smoothstep(TITLE, TITLE + 0.6, t) }, function()
    text { "UNIT 01", x = 96, y = 940, font = MONO, weight = 600, size = 34, fill = INK,
      letter_spacing = 40 - 22 * ease(ease_in_out, progress(t, TITLE, TITLE + 1.2), 1) }
    rect { x = 98, y = 962, w = 44, h = 2, fill = ORANGE }
    text { "ASSEMBLED IN FFRAMES-3D", x = 96, y = 1000, font = MONO, size = 13, letter_spacing = 6, fill = INK,
      opacity = 0.5 }
  end)
  rect { x = 0, y = 0, w = W, h = H, fill = "#f4f4f2",
    opacity = math.max(1 - smoothstep(0, 0.6, t), smoothstep(DURATION - 0.4, DURATION, t)) }
end

-- ------------------------------------------------------------------ the sound

-- The drone on the music bus; on the sfx bus each part's air, from the side it comes from,
-- swelling into its snap, the snap (higher on every other part, lower for the head) and the
-- visor's chime.
local audio = { { "score", start = 0, gain_db = -8, bus = "music" } }
for i, p in ipairs(PARTS) do
  local pan = clamp(p.from[1] / 4.2, -1, 1) * 0.5
  audio[#audio + 1] = { sound.air, start = SNAPS[i] - 0.55, gain_db = -10, pan = pan, bus = "sfx" }
  local pitch = i == #PARTS and 0.8 or (i % 2 == 1 and 1 or 1.12)
  audio[#audio + 1] = { sound.snap(pitch), start = SNAPS[i], gain_db = 6, pan = pan * 0.6, bus = "sfx",
    cue = ("snap[%d]"):format(i - 1) }
end
audio[#audio + 1] = { sound.chime, start = ACCENT, gain_db = 0, bus = "sfx", cue = "accent" }

video { width = W, height = H, fps = FPS, duration = DURATION, background = "#ffffff",
  buses = { music = {}, sfx = {} }, audio = audio, master_gain_db = 2, limiter = { ceiling_db = -1.3 },
  render = function(f)
    local t = f.seconds
    -- the white void: a soft radial gradient under the robot's transparent view
    rect { x = 0, y = 0, w = W, h = H, fill = radial_gradient { units = "bbox", cx = 0.5, cy = 0.45, r = 0.8,
      stops = { { 0, "#fbfbfa" }, { 0.6, "#efefec" }, { 1, "#d6d6d2" } } } }
    view3d {
      camera = camera(t),
      tone_mapping = "neutral", tone_mapping_exposure = 1.05,
      bloom = { threshold = 1.3, intensity = 0.25, radius = 21 },
      environment = STUDIO, environment_intensity = STUDIO_PEAK * 0.85,
      lights = {
        { type = "HemisphereLight", color = "#ffffff", ground_color = "#9a9690", intensity = 2.2 },
        { type = "DirectionalLight", color = "#fffaf2", intensity = 2.6, position = { 2.5, 9, 4 }, target = { 0, 0, 0 },
          cast_shadow = true, shadow = { map_size = 2048 } },
      },
      -- the floor shows only the robot's shadow
      meshes = { { geometry = { type = "PlaneGeometry", width = 40, height = 40 }, rotation = { -PI / 2, 0, 0 },
        material = { type = "ShadowMaterial", opacity = 0.32 } } },
      groups = robot(t),
    }
    overlay(t)
  end }
