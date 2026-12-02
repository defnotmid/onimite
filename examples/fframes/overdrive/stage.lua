-- The night road: wet asphalt, lane markings, neon pylons and their streaks on the wet road,
-- a skyline of lit windows in the fog, and the lights. Everything that doesn't move is made
-- once here; stage.view(fx) gives the view's settings for a frame.

local robot = require("robot")
local CYAN, MAGENTA = robot.CYAN, robot.MAGENTA

local G = {}
local FLAT = { -math.pi / 2, 0, 0 }

-- the reflections: a dark studio with neon strips, its brightest light at 3
G.SKY = bake { name = "night", w = 1024, h = 512, draw = function()
  shader { src = "night.sksl", x = 0, y = 0, w = 1024, h = 512 }
end }
G.SKY_PEAK = 3
-- a falloff along a texture's height: bright at one end, (1 - v)^2 (a headlight's cone)
local CONE = bake { name = "cone_falloff", w = 4, h = 256, draw = function()
  local stops = {}
  for i = 0, 8 do local v = i / 8; local a = (1 - v) ^ 2; stops[#stops + 1] = { v, rgba(255, 255, 255, a) } end
  rect { x = 0, y = 0, w = 4, h = 256, fill = "#000000" }
  rect { x = 0, y = 0, w = 4, h = 256, fill = linear_gradient { x1 = 0, y1 = 0, x2 = 0, y2 = 256, stops = stops } }
end }
-- bright in the middle, gone at both ends (a neon bar's streak on the wet road)
local STREAK = bake { name = "streak_falloff", w = 4, h = 256, draw = function()
  rect { x = 0, y = 0, w = 4, h = 256, fill = linear_gradient { x1 = 0, y1 = 0, x2 = 0, y2 = 256,
    stops = { { 0, "#000000" }, { 0.5, "#ffffff" }, { 1, "#000000" } } } }
end }
G.CONE = CONE
-- a tower's windows: 16 by 48 panes, three in ten lit, warm or cool
local WINDOWS = bake { name = "windows", w = 128, h = 256, draw = function()
  rect { x = 0, y = 0, w = 128, h = 256, fill = "#000000" }
  for cx = 0, 15 do
    for cy = 0, 47 do
      if hash(cx * 131 + cy * 7, 3) > 0.7 then
        rect { x = (cx + 0.3) * 8, y = (cy + 0.4) * 256 / 48, w = 8 * 0.7, h = 256 / 48 * 0.6,
          fill = hash(cx + cy * 17, 5) > 0.5 and "#ffc482" or "#a0d2ff" }
      end
    end
  end
end }

local function plane(w, h) return { type = "PlaneGeometry", width = w, height = h } end
local function glow(color, level, base, extra)
  local m = { type = "MeshStandardMaterial", color = base or "#000000", roughness = 1, emissive = color, emissive_intensity = level }
  for k, v in pairs(extra or {}) do m[k] = v end
  return m
end

-- the road's lane dashes, every 9 along it
local dashes = {}
for z = -300, 299, 9 do dashes[#dashes + 1] = { position = { 0, 0.01, z }, rotation = FLAT } end
-- pylons both sides every 12, cyan and magenta alternating, on posts, each with its streak
local bars, posts, streaks = { [CYAN] = {}, [MAGENTA] = {} }, {}, { [CYAN] = {}, [MAGENTA] = {} }
for i = -25, 24 do
  for _, side in ipairs { -1, 1 } do
    local x, z = side * 8.5, i * 12
    local color = (i + (side <= 0 and 1 or 0)) % 2 == 0 and CYAN or MAGENTA
    table.insert(bars[color], { position = { x, 2.6, z } })
    table.insert(streaks[color], { position = { x, 0.015, z }, rotation = FLAT })
    posts[#posts + 1] = { position = { x, 0.15, z } }
  end
end
-- the skyline: 44 dark towers far off both sides
local towers = {}
for i = 0, 43 do
  local side = i % 2 == 0 and 1 or -1
  local width, height = 12 + hash(i * 3 + 1, 11) * 14, 30 + hash(i * 11, 11) * 70
  towers[#towers + 1] = { position = { side * (40 + hash(i * 5 + 2, 11) * 50), height / 2, -200 + i * 10 + hash(i * 7, 11) * 6 },
    scale = { width, height, width } }
end

local function streak_material(color)
  return { type = "MeshBasicMaterial", color = color, map = STREAK, blending = "additive", opacity = 0.5 }
end
G.MESHES = {
  -- wet asphalt
  { geometry = plane(160, 600), rotation = FLAT, receive_shadow = true,
    material = { type = "MeshStandardMaterial", color = "#0b0c10", roughness = 0.3, environment_intensity = 0.35 } },
  { geometry = plane(0.16, 3), material = glow("#ffcf6a", 1.4), instances = dashes },
  { geometry = plane(0.14, 600), material = glow("#dfe8ff", 1.1),
    instances = { { position = { 5.2, 0.01, 0 }, rotation = FLAT }, { position = { -5.2, 0.01, 0 }, rotation = FLAT } } },
  { geometry = { type = "RoundedBoxGeometry", width = 0.14, height = 4.6, depth = 0.14, radius = 0.05, segments = 2 },
    material = glow(CYAN, 5, "#050505", { roughness = 0.5 }), instances = bars[CYAN] },
  { geometry = { type = "RoundedBoxGeometry", width = 0.14, height = 4.6, depth = 0.14, radius = 0.05, segments = 2 },
    material = glow(MAGENTA, 5, "#050505", { roughness = 0.5 }), instances = bars[MAGENTA] },
  { geometry = { type = "RoundedBoxGeometry", width = 0.5, height = 0.3, depth = 0.5, radius = 0.06, segments = 2 },
    material = { type = "MeshStandardMaterial", color = "#24262c", metalness = 1, roughness = 0.4 }, instances = posts },
  { geometry = plane(0.5, 7), material = streak_material(CYAN), instances = streaks[CYAN] },
  { geometry = plane(0.5, 7), material = streak_material(MAGENTA), instances = streaks[MAGENTA] },
  { geometry = { type = "BoxGeometry" }, instances = towers,
    material = { type = "MeshStandardMaterial", color = "#07080c", roughness = 0.6, emissive = "#ffffff", emissive_map = WINDOWS } },
}

-- The lights: a cool moon with shadows, the night's hemisphere, the two rim lights that come
-- on while the robot is the hero, and the car's headlight.
function G.lights(hero, headlight)
  local lights = {
    { type = "DirectionalLight", color = "#c8d8ff", intensity = 3.2, position = { -5, 12, 7 }, target = { 0, 0, 0 },
      cast_shadow = true, shadow = { map_size = 2048 } },
    { type = "HemisphereLight", color = "#4a5ca8", ground_color = "#1a0c20", intensity = 2.2 },
    { type = "PointLight", color = CYAN, intensity = 70 * hero, position = { 5, 3.5, -2 } },
    { type = "PointLight", color = MAGENTA, intensity = 60 * hero, position = { -5, 3, -1.5 } },
  }
  if headlight then lights[#lights + 1] = headlight end
  return lights
end

return G
