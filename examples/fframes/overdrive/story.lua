-- What happens when: the car on the road, the launch and the flip in which it turns into the
-- robot, the landing, the power-up, the cannon and the shot, the leap back into the car and
-- the drive away. The beats are the song's cues (track.lua), so the picture lands on the
-- music; the rest is timed from them. robot_at gives the robot's state, camera_at the shot,
-- events the moments the sound effects answer.

local robot = require("robot")
local score = require("track").score
local T = score.time

local S = {}
S.LAUNCH, S.LAND, S.POWER, S.HUD = T("flight"), T("stand"), T("power"), T("hud")
S.AIM, S.CANNON, S.CHARGE, S.FIRE = T("aim"), T("cannon"), T("charge"), T("fire")
S.CROUCH, S.LEAP, S.CAR_LAND, S.TITLE = T("crouch"), T("leap"), T("car_land"), T("title")
S.MORPH_START, S.MORPH_END = S.LAUNCH + 0.08, S.LAUNCH + 1.5       -- the panels fly over the flip
S.RISE, S.STOOD = S.LAND + 0.55, S.LAND + 1.6                       -- up from the landing crouch
S.REMORPH_START, S.REMORPH_END = S.LEAP + 0.08, S.LEAP + 0.75       -- and back into the car

local CAR_SPEED, LAUNCH_Z, EXIT_SPEED, EXIT_Z = 28, -30, 30, 12
S.ROAD_CAMERA = { 2.6, 0.6, 20 }
S.PASS = S.CAR_LAND + (S.ROAD_CAMERA[3] - EXIT_Z) / EXIT_SPEED          -- the car passes the road camera

local SCALE, PELVIS, m4, poses = robot.SCALE, robot.PELVIS, robot.m4, robot.poses
local CENTER = { 0, PELVIS[2] * SCALE, 0 }                       -- the pelvis over the feet
local X = { 1, 0, 0 }
local function eio(x) return ease(ease_in_out, x, 1) end
local function rx(a) return quat_from_axis_angle(X, a) end
-- exponential decay after a hit at `at`, 0 before
local function impact(t, at, rate) return t < at and 0 or math.exp(-(t - at) * rate) end
S.impact = impact
-- cubic Hermite from p0 (tangent m0) to p1 (tangent m1)
local function hermite(p0, m0, p1, m1, s)
  local s2, s3 = s * s, s * s * s
  return (2 * s3 - 3 * s2 + 1) * p0 + (s3 - 2 * s2 + s) * m0 + (-2 * s3 + 3 * s2) * p1 + (s3 - s2) * m1
end

-- the robot in the car: lying on its back, head forward, scaled
local PACKED = mat4_multiply(m4({ 0, 0.55, -2 }, rx(math.pi / 2)), m4(nil, nil, SCALE))
local function car_matrix(position, pitch) return m4(position, rx(pitch)) end
local function packed_center(car) return vec3_apply_mat4(PELVIS, mat4_multiply(m4(car), PACKED)) end
-- the skeleton turned by `pitch` about its pelvis at `center`
local function flying_root(center, pitch)
  return mat4_multiply(m4(center, rx(pitch)), m4(vec3_scale(CENTER, -1), nil, SCALE))
end
local function approach_z(t) return LAUNCH_Z - CAR_SPEED * (S.LAUNCH - t) end
local function exit_z(t) return EXIT_Z + EXIT_SPEED * (t - S.CAR_LAND) end

-- how high the landing and the crouch stand the pelvis, from where their contacts touch
local STANDING = m4(nil, nil, SCALE)
local LAND_LIFT = robot.ground_offset(robot.skeleton(STANDING, poses.landing))
local CROUCH_LIFT = robot.ground_offset(robot.skeleton(STANDING, poses.crouch))

-- The robot at `t`: car and root transforms, pose, morph (0 car .. 1 robot), wheel spin, the
-- glows' levels, the cannon, its charge and the chest plates.
function S.robot_at(t)
  local s = { car = m4(), root = m4(), pose = poses.packed, morph = 0, wheel_spin = 0, eyes = 0, reactor = 0,
    seams = 0, headlights = 7, taillights = 6, cannon = 0, charge = 0, chest_open = 0 }
  local LAUNCH, LAND, LEAP, CAR_LAND = S.LAUNCH, S.LAND, S.LEAP, S.CAR_LAND
  if t < LAUNCH then
    local z = approach_z(t)
    local bounce = 0.015 * math.sin(t * 31) + 0.01 * math.sin(t * 17)
    s.car = car_matrix({ 0, bounce, z }, 0.004 * math.sin(t * 23))
    s.root = mat4_multiply(s.car, PACKED)
    s.wheel_spin = z / 0.36 * 0.12
  elseif t < LAND then
    local flight, x = LAND - LAUNCH, (t - LAUNCH) / (LAND - LAUNCH)
    local start = packed_center { 0, 0, LAUNCH_Z }
    local stop = vec3_add(vec3_add(CENTER, { 0, LAND_LIFT, 0 }), vec3_scale(poses.landing.pelvis, SCALE))
    local z = hermite(start[3], CAR_SPEED * flight, stop[3], 2 * flight, x)
    local y = start[2] + (stop[2] - start[2]) * smoothstep(0, 1, x) + 16.8 * x * (1 - x) * (1 - 0.25 * x)
    local pitch = math.pi / 2 + math.rad(270) * eio(progress(t, LAUNCH + 0.05, LAND - 0.12))
    s.root = flying_root({ 0, y, z }, pitch)
    s.car = mat4_multiply(s.root, mat4_invert(PACKED))
    s.morph = eio(progress(t, S.MORPH_START, S.MORPH_END))
    local p = progress(t, LAUNCH, LAND - 0.05)
    s.pose = p < 0.45 and robot.blend(poses.packed, poses.tuck, eio(p / 0.45))
      or robot.blend(poses.tuck, poses.landing, eio((p - 0.45) / 0.55))
    s.pose = { joints = s.pose.joints, pelvis = { 0, 0, 0 } }   -- the root holds the pelvis in the air
    s.wheel_spin = approach_z(LAUNCH) / 0.36 + (t - LAUNCH) * 40 * (1 - x)
    s.headlights, s.taillights = 7 * (1 - s.morph), 6 * (1 - s.morph * 0.6)
    s.seams = 4 * smoothstep(0.3, 1, s.morph)
  elseif t < LEAP then
    s.grounded, s.morph, s.root = true, 1, STANDING
    local squash = impact(t, LAND, 9) * (1 - math.exp(-(t - LAND) * 40))
    local landing = { joints = poses.landing.joints, pelvis = vec3_sub(poses.landing.pelvis, { 0, 0.12 * squash, 0 }) }
    local p = robot.blend(landing, poses.stand, eio(progress(t, S.RISE, S.STOOD)))
    p = robot.bend(p, "chest", 0.025 * math.sin(t * 2.6))       -- breathing
    local aim = eio(progress(t, S.AIM, S.AIM + 0.5)) * (1 - eio(progress(t, S.FIRE + 0.25, S.CROUCH)))
    p = robot.blend(p, poses.aim, aim)
    local recoil = impact(t, S.FIRE, 7) * smoothstep(S.FIRE, S.FIRE + 0.03, t)
    p = robot.bend(robot.bend(p, "shoulder_r", -recoil * 0.12), "chest", -recoil * 0.12)
    s.pose = robot.blend(p, poses.crouch, eio(progress(t, S.CROUCH, LEAP)))
    s.cannon = eio(progress(t, S.CANNON, S.CANNON + 0.5)) * (1 - eio(progress(t, S.FIRE + 0.3, S.CROUCH)))
    s.charge = 10 * smoothstep(S.CHARGE, S.FIRE, t) * (1 - smoothstep(S.FIRE, S.FIRE + 0.5, t)) + 40 * impact(t, S.FIRE, 12)
    s.headlights, s.taillights = 0, 3
  else
    local flight, x = CAR_LAND - LEAP, progress(t, LEAP, CAR_LAND)
    local start = vec3_add(vec3_add(CENTER, { 0, CROUCH_LIFT, 0 }), vec3_scale(poses.crouch.pelvis, SCALE))
    local stop = packed_center { 0, 0, EXIT_Z }
    if t < CAR_LAND then
      local z = hermite(start[3], 4 * flight, stop[3], EXIT_SPEED * flight, x)
      local y = start[2] + (stop[2] - start[2]) * x + 10.4 * x * (1 - x)
      s.root = flying_root({ 0, y, z }, math.pi / 2 * eio(progress(t, LEAP, CAR_LAND - 0.1)))
      s.car = mat4_multiply(s.root, mat4_invert(PACKED))
      local p = robot.blend(poses.crouch, poses.packed, eio(progress(t, LEAP, CAR_LAND - 0.1)))
      s.pose = { joints = p.joints, pelvis = { 0, 0, 0 } }
      s.morph = 1 - eio(progress(t, S.REMORPH_START, S.REMORPH_END))
      s.wheel_spin = math.max(t - S.REMORPH_START, 0) * 60
    else
      local z = exit_z(t)
      local settle = impact(t, CAR_LAND, 10) * math.sin(t * 40) * 0.04
      s.car = car_matrix({ 0, -math.abs(settle), z }, settle * 0.3)
      s.root = mat4_multiply(s.car, PACKED)
      s.wheel_spin = (CAR_LAND - S.REMORPH_START) * 60 + (z - EXIT_Z) / 0.36 * 0.12
    end
    s.headlights = 7 * (1 - s.morph)
    s.taillights = 6 + 4 * smoothstep(CAR_LAND, CAR_LAND + 0.3, t)
    s.seams = 4 * s.morph
  end
  -- powering up: the eyes flicker on, the reactor and the seams pulse twice a second
  if t >= LAND - 0.05 and t < LEAP + 0.5 then
    local P = S.POWER
    local flicker = t < P and 0 or t < P + 0.25 and (hash(math.floor((t - P) * 60), 7) > 0.4 and 1 or 0) or 1
    local pulse = 1 + 0.25 * math.max(math.sin((t - P) * 2 * math.pi * 2), 0)
    s.eyes = 9 * flicker * pulse + 3 * smoothstep(LAND - 0.05, LAND + 0.2, t) * (1 - flicker)
    s.reactor = 7 * smoothstep(P, P + 0.6, t) * pulse
    s.seams = 4 * smoothstep(P + 0.1, P + 0.7, t) * pulse + 2 * impact(t, LAND, 4)
    s.chest_open = ease(ease_out, progress(t, P, P + 0.4), 1) * (1 - eio(progress(t, S.CROUCH, LEAP)))
    if t > LEAP then s.eyes, s.reactor = s.eyes * s.morph, s.reactor * s.morph end
  elseif t >= S.MORPH_START and t < LAND then
    s.eyes = 2 * smoothstep(0.7, 1, s.morph)
  end
  return s
end

-- The robot at `t`, standing on the floor when grounded, with its frames (bones, fists,
-- cannon, muzzle).
function S.shot_robot(t)
  local s = S.robot_at(t)
  local world = robot.skeleton(s.root, s.pose)
  if s.grounded then
    s.root = mat4_multiply(m4 { 0, robot.ground_offset(world), 0 }, s.root)
    world = robot.skeleton(s.root, s.pose)
  end
  return s, robot.frames(world, s.cannon)
end

function S.center_of(s) return vec3_apply_mat4(PELVIS, s.root) end

-- The camera: position, a point it looks at, its roll, and hand-held shake (smooth noise
-- moving the point across the image and rolling it, `amount` about the angle in radians).
local function lens(fov, position, target, roll, shake, seed, t)
  local f = vec3_normalize(vec3_sub(target, position))
  local right = vec3_normalize(vec3_cross(f, { 0, 1, 0 }))
  local up = vec3_cross(right, f)
  roll = roll or 0
  if shake and shake > 0 then
    local dx = noise(t * 4.5, seed) + 0.5 * noise(t * 10.35, seed + 17)
    local dy = noise(t * 4.5, seed + 31) + 0.5 * noise(t * 9.45, seed + 47)
    local reach = shake * vec3_distance(position, target)
    target = vec3_add(target, vec3_add(vec3_scale(right, dx * reach), vec3_scale(up, dy * reach)))
    roll = roll + noise(t * 3.15, seed + 59) * shake * 0.5
  end
  return { type = "PerspectiveCamera", fov = fov, near = 0.05, far = 500, position = position, target = target,
    up = vec3_apply_quat(up, quat_from_axis_angle(f, roll)) }
end
local function orbit(target, distance, azimuth, elevation)
  local az, el = math.rad(azimuth), math.rad(elevation)
  return vec3_add(target, vec3_scale({ math.sin(az) * math.cos(el), math.sin(el), math.cos(az) * math.cos(el) }, distance))
end

-- Nine shots.
function S.camera_at(t, s)
  local car, rad = vec3_apply_mat4({ 0, 0, 0 }, s.car), math.rad
  local LAND = S.LAND
  if t < 1 then          -- low in front of the car, which comes nearer
    return lens(34, vec3_add(car, { 1.7, 0.55, 8.5 - 3 * t }), vec3_add(car, { 0, 0.75, 0.4 }), rad(-4))
  elseif t < S.LAUNCH then -- by the front wheel, the horizon tilted
    local x = t - 1
    return lens(34, vec3_add(car, { 5.6 - 0.6 * x, 0.75, 3.4 - 3.6 * x }), vec3_add(car, { 0, 0.6, 0.3 - 0.8 * x }), rad(6))
  elseif t < LAND - 0.15 then -- bullet time: an orbit around the flip
    local c, e = S.center_of(s), eio(progress(t, S.LAUNCH, LAND - 0.15))
    return lens(40, orbit(c, 9.5 - 2.5 * e, 70 - 200 * e, 6 + 10 * e), c, rad(6) * (1 - e))
  elseif t < LAND + 0.85 then -- the landing, wide and low; the impact shakes it
    return lens(36, { 3.2, 0.9, 11 - 0.6 * (t - LAND) }, { 0, 1.7, 0 }, 0, 0.06 * impact(t, LAND, 5), 3, t)
  elseif t < S.AIM then  -- the hero shot: from the feet up to the face, a slow push
    local x, drift = eio(progress(t, LAND + 0.85, 6.6)), progress(t, 6.6, S.AIM)
    local p = vec3_add(vec3_lerp({ 1.4, 0.35, 5.6 }, { 1.6, 2.4, 9 }, x), { -0.8 * drift, 0.1 * drift, -0.4 * drift })
    return lens(34, p, { 0, 2 + 0.5 * x, 0 }, 0, 0.004, 8, t)
  elseif t < 8.2 then    -- over the right shoulder while the cannon opens
    local x = progress(t, S.AIM, 8.2)
    return lens(36, { -7.4 + 0.8 * x, 2.5 + 0.3 * x, 1.2 - 0.6 * x }, { -0.6, 2.7, 1.4 }, rad(-2))
  elseif t < S.CROUCH then -- along the barrel
    local push = 0.5 * ease(ease_out, progress(t, S.FIRE, S.FIRE + 0.4), 1)
    return lens(38, { -4.6 - push * 0.3, 2.3, 6.4 + push }, { -0.4, 2.6, 2.6 }, 0, 0.04 * impact(t, S.FIRE, 6) + 0.003, 5, t)
  elseif t < S.TITLE - 0.08 then -- low on the road: the robot jumps at it, the car passes it
    local target = vec3_add(vec3_lerp({ 0, 1.2, 0 }, S.center_of(s), 0.85), { 0, 0.4, 0 })
    return lens(40, S.ROAD_CAMERA, target, 0, 0.02 * impact(t, S.CAR_LAND, 6), 9, t)
  end
  -- the tail lights go away into the fog
  return lens(34, { -1.2, 1.1, 24 + (t - S.TITLE) * 2 }, { 0, 0.9, 80 }, 0)
end

-- When a panel locks onto its bone, and comes off it again: the morph times of its
-- delay, through the inverse of the morph's ease.
local function inverse_ease(y)
  local lo, hi = 0, 1
  for _ = 1, 30 do
    local mid = (lo + hi) / 2
    if eio(mid) < y then lo = mid else hi = mid end
  end
  return (lo + hi) / 2
end
function S.panel_locks()
  local out = {}
  for i, p in ipairs(robot.PANELS) do
    out[#out + 1] = { S.MORPH_START + inverse_ease(math.min(p.delay + 0.42, 1)) * (S.MORPH_END - S.MORPH_START), i }
    out[#out + 1] = { S.REMORPH_START + inverse_ease(1 - p.delay) * (S.REMORPH_END - S.REMORPH_START), i }
  end
  table.sort(out, function(a, b) return a[1] < b[1] end)
  return out
end

-- The moments the sound answers, in time order: a clank per lock (locks within 30 ms share
-- one), then the story's own, and a blip per callout.
function S.events()
  local ev = {}
  for _, lock in ipairs(S.panel_locks()) do
    if #ev == 0 or lock[1] - ev[#ev].time > 0.03 then ev[#ev + 1] = { time = lock[1], kind = "clank" } end
  end
  for _, e in ipairs {
    { S.LAUNCH, "launch" }, { S.LAND, "land" }, { S.POWER, "power_up" }, { S.CANNON, "cannon_open" },
    { S.CHARGE, "charge" }, { S.FIRE, "fire" }, { S.LEAP, "leap" }, { S.CAR_LAND, "car_land" },
    { score.snap(S.PASS - 0.3, "8n"), "pass_by" }, { S.TITLE, "title" } } do
    ev[#ev + 1] = { time = e[1], kind = e[2] }
  end
  for i = 0, 3 do ev[#ev + 1] = { time = S.callout(i), kind = "blip" } end
  return ev
end

-- When callout i (0..3) starts: every 0.35 s from 0.3 s after the HUD, each on the nearest
-- half beat, so its blip is on the groove.
function S.callout(i) return score.snap(S.HUD + 0.3 + 0.35 * i, "8n") end

return S
