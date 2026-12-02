-- OD-7, a red sports car that is a robot: a skeleton of sixteen bones in poses, its parts as
-- rows on the bones, and the 22 car panels that leave the car and lock onto the bones.
-- The poses blend as quaternions, the skeleton is mat4 forward kinematics (each bone's world
-- transform is its parent's times its own), and a panel goes from its place on the car to
-- its place on a bone as the morph passes its delay.
--
--   local robot = require("robot")
--   local world = robot.skeleton(root, robot.blend(robot.poses.stand, robot.poses.aim, 0.5))
--   robot.groups(state, world)          -- the view3d groups: panels, then the skeleton

local R = {}
local rad, I = math.rad, { 0, 0, 0, 1 }

R.SCALE = 1.3
R.PELVIS = { 0, 1.32, 0 }
R.CYAN, R.MAGENTA = "#22e8ff", "#ff2bd6"

local function q(x, y, z) return quat_from_euler { rad(x), rad(y or 0), rad(z or 0) } end
local function qx(a) return quat_from_axis_angle({ 1, 0, 0 }, a) end
local function m4(position, rotation, scale) return mat4_compose(position or { 0, 0, 0 }, rotation or I, scale or 1) end
R.q, R.m4 = q, m4

-- a transform's position, quaternion and scale (as three numbers)
local function trs(m)
  local p, r, s = mat4_decompose(m)
  if #r == 3 then r = quat_from_euler(r) end
  if type(s) == "number" then s = { s, s, s } end
  return p, r, s
end
R.trs = trs

-- The skeleton: each bone, its parent and where it sits on it, parents first.
local BONES = {
  { "pelvis", nil, R.PELVIS }, { "spine", "pelvis", { 0, 0.2, 0 } }, { "chest", "spine", { 0, 0.36, 0 } },
  { "neck", "chest", { 0, 0.42, 0.02 } },
  { "shoulder_l", "chest", { 0.64, 0.22, 0 } }, { "elbow_l", "shoulder_l", { 0, -0.56, 0 } }, { "wrist_l", "elbow_l", { 0, -0.5, 0 } },
  { "shoulder_r", "chest", { -0.64, 0.22, 0 } }, { "elbow_r", "shoulder_r", { 0, -0.56, 0 } }, { "wrist_r", "elbow_r", { 0, -0.5, 0 } },
  { "hip_l", "pelvis", { 0.25, -0.1, 0 } }, { "knee_l", "hip_l", { 0, -0.58, 0 } }, { "ankle_l", "knee_l", { 0, -0.5, 0 } },
  { "hip_r", "pelvis", { -0.25, -0.1, 0 } }, { "knee_r", "hip_r", { 0, -0.58, 0 } }, { "ankle_r", "knee_r", { 0, -0.5, 0 } },
}

-- A pose: joint turns in degrees (XYZ), and the pelvis moved from its rest.
local function pose(joints, pelvis)
  local p = { joints = {}, pelvis = pelvis or { 0, 0, 0 } }
  for name, e in pairs(joints) do p.joints[name] = q(e[1], e[2], e[3]) end
  return p
end
R.poses = {
  packed = pose { neck = { 35 }, ankle_l = { 60 }, ankle_r = { 60 }, shoulder_l = { 0, 0, -6 }, shoulder_r = { 0, 0, 6 } },
  tuck = pose { spine = { 25 }, chest = { 15 }, neck = { 20 }, shoulder_l = { -50, 0, 20 }, shoulder_r = { -50, 0, -20 },
    elbow_l = { -100 }, elbow_r = { -100 }, hip_l = { -105, 0, 8 }, hip_r = { -105, 0, -8 }, knee_l = { 125 }, knee_r = { 125 } },
  landing = pose({ pelvis = { 10, 8, 0 }, spine = { 22 }, chest = { 14, -8, 0 }, neck = { -32, 6, 0 },
    hip_l = { -88, 0, 14 }, knee_l = { 92 }, ankle_l = { -12 }, hip_r = { -8, 0, -10 }, knee_r = { 110 }, ankle_r = { 55 },
    shoulder_r = { -42, 0, -6 }, elbow_r = { -6 }, shoulder_l = { 35, 0, 38 }, elbow_l = { -55 } }, { 0, -0.62, -0.05 }),
  stand = pose { chest = { -4 }, neck = { 2 }, shoulder_l = { 4, 0, 16 }, shoulder_r = { 4, 0, -16 }, elbow_l = { -22 },
    elbow_r = { -22 }, hip_l = { -4, 0, 9 }, hip_r = { 4, 0, -9 }, knee_l = { 6 }, knee_r = { 4 }, ankle_l = { 0, 0, -9 },
    ankle_r = { 0, 0, 9 } },
  aim = pose({ pelvis = { 0, -18, 0 }, spine = { 6, 8, 0 }, chest = { 2, 14, 0 }, neck = { 4, -6, 0 },
    shoulder_r = { -86, -8, -4 }, elbow_r = { -4 }, shoulder_l = { -58, 0, -28 }, elbow_l = { -78 },
    hip_l = { -22, 0, 12 }, knee_l = { 26 }, ankle_l = { 0, 0, -10 }, hip_r = { 16, 0, -12 }, knee_r = { 14 },
    ankle_r = { -12, 0, 10 } }, { 0, -0.12, 0 }),
  crouch = pose({ spine = { 28 }, chest = { 12 }, neck = { -30 }, shoulder_l = { 40, 0, 20 }, shoulder_r = { 40, 0, -20 },
    elbow_l = { -30 }, elbow_r = { -30 }, hip_l = { -75, 0, 10 }, hip_r = { -75, 0, -10 }, knee_l = { 100 },
    knee_r = { 100 }, ankle_l = { -25 }, ankle_r = { -25 } }, { 0, -0.45, -0.1 }),
}

-- `t` of the way from pose a to pose b
function R.blend(a, b, t)
  local p = { joints = {}, pelvis = vec3_lerp(a.pelvis, b.pelvis, t) }
  for _, bone in ipairs(BONES) do
    local ja, jb = a.joints[bone[1]], b.joints[bone[1]]
    if ja or jb then p.joints[bone[1]] = quat_slerp(ja or I, jb or I, t) end
  end
  return p
end

-- the pose with one joint turned `a` radians further about its x (a recoil)
function R.bend(p, bone, a)
  local joints = {}
  for k, v in pairs(p.joints) do joints[k] = v end
  joints[bone] = quat_multiply(joints[bone] or I, qx(a))
  return { joints = joints, pelvis = p.pelvis }
end

-- Every bone's world transform for the skeleton's root transform and a pose.
function R.skeleton(root, p)
  local world = {}
  for _, b in ipairs(BONES) do
    local name, parent, rest = b[1], b[2], b[3]
    local at = name == "pelvis" and vec3_add(rest, p.pelvis) or rest
    world[name] = mat4_multiply(parent and world[parent] or root, m4(at, p.joints[name]))
  end
  return world
end

-- The points that touch the floor: toes and heels, knees, the right fist.
local CONTACTS = {
  { "ankle_l", { 0, -0.14, 0.34 } }, { "ankle_l", { 0, -0.14, -0.13 } }, { "ankle_r", { 0, -0.14, 0.34 } },
  { "ankle_r", { 0, -0.14, -0.13 } }, { "knee_l", { 0, 0, 0.2 } }, { "knee_r", { 0, 0, 0.2 } }, { "wrist_r", { 0, -0.25, 0 } },
}
-- how far the lowest contact is below the floor: add it to the root's height to stand on it
function R.ground_offset(world)
  local low = math.huge
  for _, c in ipairs(CONTACTS) do low = math.min(low, vec3_apply_mat4(c[2], world[c[1]])[2]) end
  return -low
end

-- The materials, the glowing ones at the state's levels.
function R.materials(s)
  local function metal(color, roughness) return { type = "MeshStandardMaterial", color = color, metalness = 1, roughness = roughness } end
  local function plain(color, roughness) return { type = "MeshStandardMaterial", color = color, roughness = roughness } end
  local function glow(color, level, base)
    return { type = "MeshStandardMaterial", color = base or "#000000", roughness = 0.5, emissive = color, emissive_intensity = level }
  end
  return {
    paint = { type = "MeshPhysicalMaterial", color = "#f2380c", metalness = 0.25, roughness = 0.34, clearcoat = 1 },
    stripe = { type = "MeshPhysicalMaterial", color = "#0b0c0e", roughness = 0.3, clearcoat = 1 },
    frame = metal("#30343c", 0.42), frame_light = metal("#5d636d", 0.32), chrome = metal("#e4e8ee", 0.1),
    trim = plain("#0d0e11", 0.55), rubber = plain("#0e0e10", 0.85), caliper = plain("#ffc21a", 0.4),
    glass = { type = "MeshStandardMaterial", color = "#040507", roughness = 0.04, environment_intensity = 1.6 },
    eyes = glow(R.CYAN, s.eyes), reactor = glow(R.CYAN, s.reactor), seams = glow(R.CYAN, s.seams),
    cannon = glow(R.CYAN, s.charge), headlights = glow("#d8f0ff", s.headlights, "#101418"),
    taillights = glow("#ff1430", s.taillights, "#140406"),
  }
end

-- Shapes ------------------------------------------------------------------------------------

local function rbox(w, h, d, r, n) return { type = "RoundedBoxGeometry", width = w, height = h, depth = d, radius = r, segments = n } end
local function cyl(top, bottom, h, n) return { type = "CylinderGeometry", radius_top = top, radius_bottom = bottom, height = h, radial_segments = n } end
local function ball(r, w, h) return { type = "SphereGeometry", radius = r, width_segments = w, height_segments = h } end
local function torus(r, tube, n, m) return { type = "TorusGeometry", radius = r, tube = tube, radial_segments = n, tubular_segments = m } end
-- a pipe: a ring of `outer` and `inner` radius, `h` long along y
local function pipe(outer, inner, h, n)
  return { type = "LatheGeometry", segments = n,
    points = { { inner, -h / 2 }, { outer, -h / 2 }, { outer, h / 2 }, { inner, h / 2 }, { inner, -h / 2 } } }
end
-- An outline of points (x, y) extruded `depth` thick, centred on z, its bevel inside the
-- outline. Rows carry its z offset (`z`) and the turn about y that stands it up (`turn`).
local function slab(points, depth, bevel)
  local d = {}
  for i, p in ipairs(points) do d[i] = ("%s%.4f %.4f"):format(i == 1 and "M" or "L", p[1], -p[2]) end
  local inner = depth - 2 * bevel
  return { type = "ExtrudeGeometry", shape = outline { d = table.concat(d, " ") .. " Z" }, depth = inner,
    bevel_thickness = bevel, bevel_size = bevel, bevel_offset = -bevel, bevel_segments = 3 }, -inner / 2
end

local CREST, CREST_Z = slab({ { -0.16, 0 }, { 0.12, 0 }, { 0, 0.16 } }, 0.03, 0.008)
local FIN, FIN_Z = slab({ { -0.1, 0 }, { 0.08, 0 }, { -0.04, 0.22 } }, 0.03, 0.008)
local FOOT, FOOT_Z = slab({ { -0.13, -0.12 }, { 0.34, -0.12 }, { 0.34, -0.05 }, { 0.1, 0.03 }, { -0.1, 0.03 } }, 0.24, 0.03)
local DOOR, DOOR_Z = slab({ { -0.7, -0.44 }, { 0.72, -0.44 }, { 0.72, 0.18 }, { -0.7, 0.2 } }, 0.06, 0.02)
local WINDOW, WINDOW_Z = slab({ { -0.62, 0.23 }, { 0.62, 0.23 }, { -0.1, 0.44 }, { -0.6, 0.44 } }, 0.03, 0.01)
-- a wheel arch: from the sill up over the wheel (an arc of 0.42 about it) and back over the top
local function fender(z0, z1, wz, top1, top0)
  local p = { { z0, 0.3 } }
  for i = 0, 14 do
    local a = math.pi * (1 - i / 14)
    p[#p + 1] = { wz + 0.42 * math.cos(a), 0.36 + 0.42 * math.sin(a) }
  end
  for _, v in ipairs { { z1, 0.3 }, { z1, top1 }, { z0, top0 } } do p[#p + 1] = v end
  for i, v in ipairs(p) do p[i] = { v[1] - wz, v[2] - 0.6 } end
  return slab(p, 0.07, 0.025)
end
local FENDER_F, FENDER_F_Z = fender(0.74, 2.02, 1.36, 0.8, 0.92)
local FENDER_R, FENDER_R_Z = fender(-2.04, -0.74, -1.36, 0.94, 0.94)
local TIRE = { type = "LatheGeometry", segments = 40,
  points = { { 0.2, -0.13 }, { 0.3, -0.14 }, { 0.35, -0.11 }, { 0.36, 0 }, { 0.35, 0.11 }, { 0.3, 0.14 }, { 0.2, 0.13 } } }

local Z90, TURN = { 0, 0, math.pi / 2 }, math.pi / 2

-- The skeleton's parts: { frame, geometry, material, position, rotation, turn, z }. Frames are
-- bones, and the hands and the cannon, which scale on their bones.
local BODY = {
  { "pelvis", rbox(0.6, 0.28, 0.4, 0.06, 3), "frame", { 0, -0.03, 0 } },
  { "pelvis", rbox(0.3, 0.18, 0.46, 0.04, 2), "frame_light", { 0, -0.12, 0 } },
  { "spine", cyl(0.17, 0.2, 0.36, 24), "frame", { 0, 0.1, 0 } },
  { "chest", rbox(0.92, 0.6, 0.5, 0.09, 3), "frame", { 0, 0.05, -0.02 } },
  { "chest", rbox(1, 0.16, 0.46, 0.05, 2), "frame_light", { 0, 0.32, -0.02 } },
  { "chest", torus(0.13, 0.035, 12, 40), "chrome", { 0, 0.08, 0.235 } },
  { "chest", { type = "CircleGeometry", radius = 0.11, segments = 40 }, "reactor", { 0, 0.08, 0.232 } },
  { "neck", cyl(0.09, 0.11, 0.2, 16), "frame_light", { 0, 0.05, 0 } },
  { "neck", rbox(0.34, 0.3, 0.36, 0.09, 3), "frame", { 0, 0.28, 0 } },
  { "neck", rbox(0.36, 0.12, 0.28, 0.05, 2), "paint", { 0, 0.42, -0.03 } },
  { "neck", rbox(0.3, 0.14, 0.06, 0.03, 2), "trim", { 0, 0.29, 0.17 } },
  { "neck", rbox(0.26, 0.035, 0.03, 0.012, 1), "eyes", { 0, 0.31, 0.2 } },
  { "neck", CREST, "paint", { 0, 0.47, 0.02 }, nil, TURN, CREST_Z },
  { "barrel", pipe(0.075, 0.05, 0.42, 32), "chrome", { 0, -0.2, 0 } },
  { "barrel", cyl(0.05, 0.05, 0.36, 24), "cannon", { 0, -0.2, 0 } },
  { "cannon", pipe(0.11, 0.075, 0.3, 32), "frame_light" },
  { "cannon", torus(0.115, 0.018, 8, 32), "chrome", { 0, -0.15, 0 }, { math.pi / 2, 0, 0 } },
}
local function add(row) BODY[#BODY + 1] = row end
for i = 0, 2 do add { "spine", torus(0.19, 0.035, 10, 32), "frame_light", { 0, i * 0.11, 0 }, { math.pi / 2, 0, 0 } } end
for _, side in ipairs { 1, -1 } do
  local s = side == 1 and "_l" or "_r"
  add { "pelvis", ball(0.13, 24, 12), "frame_light", { side * 0.25, -0.1, 0 } }
  add { "spine", cyl(0.025, 0.025, 0.42, 12), "chrome", { side * 0.2, 0.12, -0.05 }, { 0, 0, side * 0.12 } }
  add { "spine", rbox(0.03, 0.26, 0.03, 0.01, 1), "seams", { side * 0.12, 0.12, 0.17 } }
  add { "chest", cyl(0.16, 0.16, 0.2, 24), "frame_light", { side * 0.5, 0.22, 0 }, Z90 }
  add { "chest", rbox(0.22, 0.03, 0.02, 0.01, 1), "seams", { side * 0.28, -0.16, 0.235 } }
  add { "neck", FIN, "chrome", { side * 0.19, 0.3, -0.04 }, { 0, 0, -side * 0.35 }, TURN, FIN_Z }
  -- the arm: shoulder, upper arm and piston; elbow, forearm and seam; the fist
  add { "shoulder" .. s, ball(0.15, 24, 12), "frame_light" }
  add { "shoulder" .. s, rbox(0.22, 0.42, 0.24, 0.06, 2), "frame", { 0, -0.28, 0 } }
  add { "shoulder" .. s, cyl(0.022, 0.022, 0.38, 10), "chrome", { side * 0.03, -0.3, 0.15 } }
  add { "elbow" .. s, ball(0.12, 20, 10), "frame_light" }
  add { "elbow" .. s, rbox(0.25, 0.42, 0.27, 0.07, 2), "frame", { 0, -0.25, 0 } }
  add { "elbow" .. s, rbox(0.02, 0.24, 0.02, 0.008, 1), "seams", { side * 0.06, -0.27, 0.14 } }
  add { "hand" .. s, rbox(0.2, 0.17, 0.15, 0.04, 2), "frame", { 0, -0.08, 0 } }
  for f = 0, 3 do add { "hand" .. s, rbox(0.044, 0.08, 0.12, 0.018, 2), "frame_light", { (f - 1.5) * 0.05, -0.2, 0.03 } } end
  add { "hand" .. s, rbox(0.05, 0.1, 0.07, 0.02, 2), "frame_light", { -side * 0.12, -0.12, 0.05 }, { 0, 0, side * 0.4 } }
  -- the leg: thigh, piston and seam; knee, pad and shin; ankle and foot
  add { "hip" .. s, rbox(0.28, 0.48, 0.3, 0.07, 2), "frame", { 0, -0.28, 0 } }
  add { "hip" .. s, cyl(0.026, 0.026, 0.44, 10), "chrome", { side * 0.16, -0.3, 0.06 } }
  add { "hip" .. s, rbox(0.02, 0.3, 0.02, 0.008, 1), "seams", { -side * 0.06, -0.3, 0.155 } }
  add { "knee" .. s, ball(0.14, 24, 12), "frame_light" }
  add { "knee" .. s, rbox(0.2, 0.18, 0.12, 0.05, 2), "paint", { 0, 0.02, 0.14 }, { -0.2, 0, 0 } }
  add { "knee" .. s, rbox(0.24, 0.42, 0.26, 0.07, 2), "frame", { 0, -0.26, -0.01 } }
  add { "ankle" .. s, ball(0.09, 16, 8), "frame_light" }
  add { "ankle" .. s, FOOT, "frame", { 0, -0.02, 0 }, nil, -TURN, FOOT_Z }
end

-- One part as a mesh, or as a group that stands an extruded outline up.
local function part(row, M)
  local geometry, material, position, rotation, turn, z = row[2], M[row[3]], row[4], row[5], row[6], row[7]
  if not turn then
    return { geometry = geometry, material = material, position = position, rotation = rotation, cast_shadow = true, receive_shadow = true }, false
  end
  return { position = position, rotation = rotation, groups = { { rotation = { 0, turn, 0 },
    meshes = { { geometry = geometry, material = material, position = { 0, 0, z }, cast_shadow = true, receive_shadow = true } } } } }, true
end
-- the parts of `rows`, as what goes in a group
local function content(rows, M)
  local meshes, groups = {}, {}
  for _, row in ipairs(rows) do
    local node, is_group = part(row, M)
    if is_group then groups[#groups + 1] = node else meshes[#meshes + 1] = node end
  end
  return { meshes = meshes, groups = groups }
end

-- The panels -----------------------------------------------------------------------------------

-- { name, rows (as BODY's, framed by the panel), on the car (position, turn), the bone and
-- the place on it (position, turn, scale), delay, spin (axis times turns), arc }
local PANELS = {}
local function panel(p)
  p.car = m4(p.car[1], p.car[2])
  p.robot = m4(p.robot[1], p.robot[2], p.robot[3])
  PANELS[#PANELS + 1] = p
end
-- a wheel on the left; the right one is it turned about y
local WHEEL = {
  { "", TIRE, "rubber", nil, Z90 }, { "", cyl(0.22, 0.22, 0.2, 40), "frame", nil, Z90 },
  { "", cyl(0.05, 0.05, 0.25, 16), "chrome", nil, Z90 }, { "", rbox(0.06, 0.14, 0.1, 0.02, 1), "caliper", { 0.07, 0.12, 0.1 } },
}
for i = 0, 4 do
  local a = rad(72 * i)
  -- a spoke 0.1 out from the axle, turned i fifths of the way round, at the rim's face
  WHEEL[#WHEEL + 1] = { "", rbox(0.05, 0.36, 0.04, 0.015, 1), "chrome", { 0.11, 0.1 * math.cos(a), 0.1 * math.sin(a) }, { a, 0, 0 } }
end
local SPUN = { 0, math.pi, 0 }

for _, side in ipairs { 1, -1 } do
  local s = side == 1 and "_l" or "_r"
  panel { name = "hood" .. s, side = side, hood = true, delay = 0.1, spin = { 0, 0, side * 2 }, arc = 0.6, bone = "chest",
    rows = { { "", rbox(0.84, 0.07, 1.3, 0.035, 3), "paint" }, { "", rbox(0.16, 0.075, 1.31, 0.03, 2), "stripe", { -side * 0.3, 0.004, 0 } } },
    car = { { side * 0.43, 0.86, 1.36 }, q(6) },
    robot = { { side * 0.25, 0.08, 0.27 }, quat_multiply(q(90), q(0, side * -12)), { 0.56, 1, 0.5 } } }
  panel { name = "tail" .. s, delay = 0.5, spin = { 0, side * 2, 0 }, arc = 0.7, bone = "ankle" .. s,
    rows = { { "", rbox(0.92, 0.58, 0.26, 0.08, 3), "paint" }, { "", rbox(0.6, 0.14, 0.04, 0.02, 2), "trim", { side * 0.08, -0.15, -0.13 } },
      { "", rbox(0.5, 0.07, 0.05, 0.02, 2), "taillights", { side * 0.12, 0.13, -0.13 } } },
    car = { { side * 0.46, 0.6, -2.06 } }, robot = { { 0, -0.06, 0.26 }, q(-20, 180, 0), { 0.27, 0.26, 0.5 } } }
  panel { name = "door" .. s, delay = 0, spin = { 0, side * 3, 0 }, arc = 0.6, bone = "chest",
    rows = { { "", DOOR, "paint", nil, nil, -TURN, DOOR_Z }, { "", WINDOW, "glass", { -side * 0.04, 0, 0 }, nil, -TURN, WINDOW_Z },
      { "", rbox(0.07, 0.025, 1.36, 0.01, 1), "chrome", { side * 0.01, 0.19, 0 } } },
    car = { { side * 0.93, 0.72, 0 } }, robot = { { side * 0.36, -0.42, -0.36 }, q(-14, side * -62, side * 38), 0.62 } }
  panel { name = "fender_f" .. s, delay = 0.24, spin = { side * 2, 0, 0 }, arc = 0.6, bone = "shoulder" .. s,
    rows = { { "", FENDER_F, "paint", nil, nil, -TURN, FENDER_F_Z } },
    car = { { side * 0.9, 0.6, 1.36 } }, robot = { { side * 0.16, 0, 0 }, q(0, 0, side * 20), { 0.62, 0.58, 0.48 } } }
  panel { name = "fender_r" .. s, delay = 0.36, spin = { side * 2, 0, 0 }, arc = 0.5, bone = "knee" .. s,
    rows = { { "", FENDER_R, "paint", nil, nil, -TURN, FENDER_R_Z } },
    car = { { side * 0.9, 0.6, -1.36 } }, robot = { { side * 0.13, -0.24, -0.04 }, q(-90), { 0.6, 0.5, 0.5 } } }
  panel { name = "wheel_f" .. s, wheel = true, mirror = side < 0, delay = 0.52, arc = 0.4, bone = "shoulder" .. s, rows = WHEEL,
    car = { { side * 0.8, 0.36, 1.36 } }, robot = { { side * 0.24, -0.02, 0 }, q(0, 0, side * 20), 0.62 } }
  panel { name = "wheel_r" .. s, wheel = true, mirror = side < 0, delay = 0.48, arc = 0.4, bone = "knee" .. s, rows = WHEEL,
    car = { { side * 0.8, 0.36, -1.36 } }, robot = { { side * 0.2, -0.3, -0.14 }, nil, 0.6 } }
  panel { name = "skirt" .. s, delay = 0.4, spin = { 0, 0, side * 2 }, arc = 0.5, bone = "elbow" .. s,
    rows = { { "", rbox(0.1, 0.14, 1.46, 0.04, 2), "trim" } },
    car = { { side * 0.93, 0.22, 0 } }, robot = { { side * 0.15, -0.24, 0 }, q(90), { 1, 1.4, 0.32 } } }
end
panel { name = "bumper", delay = 0.18, spin = { 2.5, 0, 0 }, arc = 0.5, bone = "chest",
  rows = { { "", rbox(1.86, 0.5, 0.32, 0.1, 3), "paint" }, { "", rbox(1.2, 0.16, 0.06, 0.03, 2), "trim", { 0, -0.12, 0.15 } },
    { "", rbox(0.42, 0.06, 0.05, 0.02, 2), "headlights", { 0.6, 0.12, 0.15 } }, { "", rbox(0.42, 0.06, 0.05, 0.02, 2), "headlights", { -0.6, 0.12, 0.15 } } },
  car = { { 0, 0.52, 2.02 } }, robot = { { 0, -0.22, 0.25 }, nil, { 0.5, 0.42, 0.5 } } }
panel { name = "windshield", delay = 0.3, spin = { -3, 0, 0 }, arc = 0.8, bone = "chest",
  rows = { { "", rbox(1.56, 0.04, 0.9, 0.02, 2), "glass" } },
  car = { { 0, 1.05, 0.29 }, q(18) }, robot = { { 0, 0.14, -0.3 }, q(-100), { 0.55, 1, 0.45 } } }
panel { name = "roof", delay = 0.34, spin = { 0, 3, 0 }, arc = 1, bone = "chest",
  rows = { { "", rbox(1.5, 0.06, 0.74, 0.03, 3), "paint" }, { "", rbox(0.32, 0.065, 0.75, 0.03, 2), "stripe" } },
  car = { { 0, 1.18, -0.5 } }, robot = { { 0, -0.14, -0.29 }, q(-80), { 0.55, 1, 0.55 } } }
panel { name = "rear_window", delay = 0.4, spin = { 3, 0, 0 }, arc = 0.8, bone = "pelvis",
  rows = { { "", rbox(1.44, 0.04, 0.84, 0.02, 2), "glass" } },
  car = { { 0, 1.09, -1.25 }, q(-15) }, robot = { { 0, 0, -0.22 }, q(-90), { 0.42, 1, 0.3 } } }
panel { name = "deck", delay = 0.44, spin = { 0, 0, 2 }, arc = 0.6, bone = "pelvis",
  rows = { { "", rbox(1.72, 0.06, 0.44, 0.03, 3), "paint" } },
  car = { { 0, 0.96, -1.86 } }, robot = { { 0, -0.04, 0.22 }, q(90), { 0.3, 1, 0.6 } } }
panel { name = "spoiler", delay = 0.58, spin = { 0, 4, 0 }, arc = 1.2, bone = "chest",
  rows = { { "", rbox(1.7, 0.04, 0.3, 0.015, 2), "stripe" }, { "", rbox(0.05, 0.16, 0.12, 0.02, 1), "trim", { 0.55, -0.09, 0 } },
    { "", rbox(0.05, 0.16, 0.12, 0.02, 1), "trim", { -0.55, -0.09, 0 } } },
  car = { { 0, 1.2, -1.95 } }, robot = { { 0, 0.46, -0.3 }, q(-25), { 0.75, 1, 1 } } }
R.PANELS = PANELS

-- the body's rows by frame, in the order the frames first appear
local BY_FRAME = {}
do
  local seen = {}
  for _, row in ipairs(BODY) do
    if not seen[row[1]] then seen[row[1]] = { frame = row[1] }; BY_FRAME[#BY_FRAME + 1] = seen[row[1]] end
    table.insert(seen[row[1]], row)
  end
end

local function ease_back(t) return 1 + 2.4 * (t - 1) ^ 3 + 1.4 * (t - 1) ^ 2 end

-- The frames the parts hang on: the bones, the fists (the right one shrinks into the arm as the
-- cannon comes out) and the cannon (its shroud grows out of the forearm, the barrel slides
-- out of it) with the muzzle at its end.
function R.frames(world, cannon)
  local c = clamp(cannon, 0, 1)
  local f = setmetatable({}, { __index = world })
  f.hand_l = world.wrist_l
  f.hand_r = mat4_multiply(world.wrist_r, m4(nil, nil, math.max(1 - smoothstep(0, 0.5, c), 0.001)))
  f.cannon = mat4_multiply(world.elbow_r, m4({ 0, -0.25 - 0.1 * c, 0 }, nil, math.max(c, 0.001)))
  f.barrel = mat4_multiply(f.cannon, m4({ 0, -0.22 * smoothstep(0.4, 1, c), 0 }))
  f.muzzle = mat4_multiply(f.barrel, m4({ 0, -0.42, 0 }))
  return f
end

-- Panel P's world position, turn (a quaternion) and scale in `state` (s.car and s.root are
-- mat4s): between its car place and its bone place, swinging out and spinning on the way.
local function panel_transform(s, frames, P)
  local ct, cq, cs = trs(mat4_multiply(s.car, P.car))
  local rt, rq, rs = trs(mat4_multiply(frames[P.bone], P.robot))
  local t = smoothstep(P.delay, P.delay + 0.42, s.morph)
  local bump = math.sin(math.pi * t)
  local away = vec3_sub(ct, vec3_apply_mat4({ 0, 0, 0 }, s.root))
  away = vec3_length(away) > 1e-6 and vec3_normalize(away) or { 0, 1, 0 }
  local rotation = quat_slerp(cq, rq, t)
  if P.spin then
    local turns = vec3_length(P.spin)
    rotation = quat_multiply(quat_from_axis_angle(vec3_scale(P.spin, 1 / turns), turns * bump), rotation)
  end
  if P.wheel then rotation = quat_multiply(rotation, qx(s.wheel_spin * (1 - t))) end
  local position = vec3_add(vec3_lerp(ct, rt, ease_back(t)), vec3_scale(vec3_add(away, { 0, 0.5, 0 }), P.arc * bump))
  if P.hood then   -- the chest plates open while the robot powers up
    local slide = vec3_sub(vec3_apply_mat4({ P.side * 0.12, 0, 0.06 }, frames.chest), vec3_apply_mat4({ 0, 0, 0 }, frames.chest))
    position = vec3_add(position, vec3_scale(slide, s.chest_open))
  end
  return position, rotation, vec3_lerp(cs, rs, t)
end
function R.panel_position(s, frames, i) return (panel_transform(s, frames, PANELS[i])) end

-- The view3d groups of the robot: the panels, then the skeleton (none while it is packed in
-- the car).
function R.groups(s, frames)
  local M = R.materials(s)
  local groups = {}
  for i, P in ipairs(PANELS) do
    local position, rotation, scale = panel_transform(s, frames, P)
    local g = content(P.rows, M)
    if P.mirror then g.rotation = SPUN; g = { groups = { g } } end
    g.position, g.rotation, g.scale = position, quat_to_euler(rotation), scale
    groups[i] = g
  end
  if s.morph > 0.002 then
    for _, rows in ipairs(BY_FRAME) do
      local p, r, sc = trs(frames[rows.frame])
      local g = content(rows, M)
      g.position, g.rotation, g.scale = p, quat_to_euler(r), sc
      groups[#groups + 1] = g
    end
  end
  return groups
end

return R
