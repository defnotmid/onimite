-- The 2D over the 3D: a vignette, the readouts (speed, the transform counter, the plasma
-- charge), callouts pinned to parts of the robot, ENGAGE, the title, the letterbox, the
-- flashes and the fade.

local robot = require("robot")
local story = require("story")
local impact = story.impact

local H = {}
local W, HT = 1920, 1080
local DISPLAY, MONO = "Anton", "IBM Plex Mono"
local CYAN, MAGENTA, BONE = robot.CYAN, robot.MAGENTA, "#eef3ff"

-- the first part of `s`, `amount` (0..1) of it
local function typed(s, amount) return s:sub(1, math.floor(#s * clamp(amount, 0, 1) + 0.5)) end

-- a small label with a large value under it
local function readout(x, y, label, value, opacity)
  group({ opacity = opacity }, function()
    text { label, x = x, y = y, font = MONO, weight = 600, size = 18, letter_spacing = 4, fill = CYAN }
    text { value, x = x, y = y + 46, font = DISPLAY, size = 48, letter_spacing = 2, fill = BONE }
  end)
end
-- a bar of `count` cells, `fill` (0..1) of them lit
local function cells(x, y, count, fill, color, opacity)
  local lit = math.floor(clamp(fill, 0, 1) * count + 0.5)
  group({ opacity = opacity }, function()
    for i = 0, count - 1 do rect { x = x + i * 16, y = y, w = 11, h = 22, fill = color, opacity = i < lit and 1 or 0.18 } end
  end)
end

-- A dot on a part, a leader line growing out of it, and a label that types out at its end.
local function callout(at, label, value, appear, right)
  local reach, typing = smoothstep(0, 0.35, appear), progress(appear, 0.3, 0.9)
  local dir = right and 1 or -1
  local elbow = { at.x + dir * 120, at.y - 90 }
  local stop = { elbow[1] + dir * 230, elbow[2] }
  local first, second = math.min(reach * 2, 1), clamp(reach * 2 - 1, 0, 1)
  group({ opacity = smoothstep(0, 0.1, appear) }, function()
    circle { cx = at.x, cy = at.y, r = 6 + 10 * (1 - reach), fill = "none", stroke = CYAN, stroke_width = 2, opacity = 0.8 - 0.6 * reach }
    circle { cx = at.x, cy = at.y, r = 4.5, fill = CYAN }
    line { x1 = at.x, y1 = at.y, x2 = at.x + (elbow[1] - at.x) * first, y2 = at.y + (elbow[2] - at.y) * first, stroke = CYAN, stroke_width = 2 }
    if second > 0 then line { x1 = elbow[1], y1 = elbow[2], x2 = elbow[1] + (stop[1] - elbow[1]) * second, y2 = stop[2], stroke = CYAN, stroke_width = 2 } end
    local align = right and "right" or "left"
    text { typed(label, typing), x = stop[1], y = elbow[2] - 14, align = align, font = MONO, weight = 600, size = 19, letter_spacing = 3, fill = CYAN }
    text { typed(value, progress(typing, 0.4, 1)), x = stop[1], y = elbow[2] + 34, align = align, font = DISPLAY, size = 34, letter_spacing = 1, fill = BONE }
  end)
end

-- crop marks around a box centred on (cx, cy)
local function brackets(cx, cy, half, arm, opacity)
  local x0, y0, x1, y1 = cx - half, cy - half, cx + half, cy + half
  group({ opacity = opacity }, function()
    for _, c in ipairs { { x0, y0, 1, 1 }, { x1, y0, -1, 1 }, { x1, y1, -1, -1 }, { x0, y1, 1, -1 } } do
      line { x1 = c[1], y1 = c[2] + c[4] * arm, x2 = c[1], y2 = c[2], stroke = CYAN, stroke_width = 3 }
      line { x1 = c[1], y1 = c[2], x2 = c[1] + c[3] * arm, y2 = c[2], stroke = CYAN, stroke_width = 3 }
    end
  end)
end

-- the parts the callouts point at: frame, point on it, label, value, right of it
local ANCHORS = {
  { "chest", { 0, 0.08, 0.24 }, "ARC CORE", "9.6 GW", true },
  { "shoulder_r", { -0.25, 0, 0 }, "DRIVE UNITS", "4 x 840 KW", false },
  { "elbow_l", { 0.15, -0.25, 0.1 }, "SERVOS", "112 ACTIVE", true },
  { "ankle_r", { 0, -0.05, 0.3 }, "MASS", "4.2 TONNES", false },
}

function H.overlay(t, s, frames, camera, duration)
  local S = story
  local function project(frame, point)
    local p = view3d_project(camera, vec3_apply_mat4(point, frames[frame]))
    return p.in_front and p or nil
  end
  rect { x = 0, y = 0, w = W, h = HT, fill = radial_gradient { units = "bbox", cx = 0.5, cy = 0.5, r = 0.75,
    stops = { { 0.55, rgba(0, 0, 0, 0) }, { 1, rgba(0, 0, 0, 0.7) } } } }

  -- the vehicle readout
  if t < S.LAUNCH + 0.3 then
    local o = smoothstep(0.15, 0.45, t) * (1 - smoothstep(S.LAUNCH, S.LAUNCH + 0.3, t))
    readout(96, 150, "OD-7  //  VEHICLE MODE", ("%.0f KM/H"):format(101 + math.sin(t * 7) * 1.5), o)
    cells(96, 220, 24, 0.55 + 0.1 * math.sin(t * 5), CYAN, o)
  end
  -- the transformation counter, and ENGAGE at the launch
  if t >= S.LAUNCH and t < S.LAND + 0.4 then
    local o = smoothstep(S.LAUNCH, S.LAUNCH + 0.1, t) * (1 - smoothstep(S.LAND, S.LAND + 0.3, t))
    readout(96, 860, "TRANSFORM SEQUENCE", ("%03.0f%%"):format(s.morph * 100), o)
    cells(96, 930, 32, s.morph, CYAN, o)
    local engage = smoothstep(S.LAUNCH, S.LAUNCH + 0.05, t) * (1 - smoothstep(S.LAUNCH + 0.35, S.LAUNCH + 0.6, t))
    if engage > 0 then
      text { "ENGAGE", x = 960, y = 560, align = "center", font = DISPLAY, size = 150, fill = BONE, opacity = engage * 0.9,
        letter_spacing = 30 + 40 * progress(t, S.LAUNCH, S.LAUNCH + 0.6) }
    end
  end
  -- the callouts while the robot stands
  if t >= S.HUD and t < S.AIM then
    local fade = 1 - smoothstep(S.AIM - 0.25, S.AIM, t)
    local head = project("neck", { 0, 0.32, 0 })
    if head then
      -- the head's height on screen: 0.7 m of the robot
      local top = view3d_project(camera, vec3_add(vec3_apply_mat4({ 0, 0.32, 0 }, frames.neck), vec3_scale(camera.up, 0.7 * robot.SCALE)))
      local size = math.abs(top.y - head.y)
      local grow = 1 + 0.6 * (1 - smoothstep(S.HUD, S.HUD + 0.3, t))
      brackets(head.x, head.y, size * 0.5 * grow, size * 0.18, smoothstep(S.HUD, S.HUD + 0.15, t) * fade)
    end
    group({ opacity = fade }, function()
      for i, a in ipairs(ANCHORS) do
        local p = project(a[1], a[2])
        local start = S.callout(i - 1)
        if p then callout(p, a[3], a[4], progress(t, start, start + 0.9), a[5]) end
      end
    end)
    readout(96, 150, "UNIT OD-7  //  ROBOT MODE", "ONLINE", smoothstep(S.HUD, S.HUD + 0.2, t) * fade)
  end
  -- the cannon's charge
  if t >= S.CANNON and t < S.FIRE + 0.3 then
    local o = smoothstep(S.CANNON, S.CANNON + 0.2, t) * (1 - smoothstep(S.FIRE, S.FIRE + 0.2, t))
    local charge = progress(t, S.CHARGE, S.FIRE)
    readout(1500, 150, "PLASMA ARRAY", ("%03.0f%%"):format(charge * 100), o)
    cells(1500, 220, 20, charge, MAGENTA, o)
  end
  -- the title: the letters close up, a cyan and a magenta copy splitting off it
  if t >= S.TITLE - 0.05 then
    local x = progress(t, S.TITLE, S.TITLE + 0.9)
    local e = 1 - (1 - x) ^ 3
    local spacing = 70 - 52 * e
    local split = 26 * (1 - e) + 3 * math.abs(math.sin(t * 37)) * (1 - x)
    group({ opacity = smoothstep(S.TITLE - 0.05, S.TITLE + 0.1, t) }, function()
      rect { x = 0, y = 0, w = W, h = HT, fill = "#03040a", opacity = 0.55 }
      for _, c in ipairs { { -split, CYAN, 0.75 }, { split, MAGENTA, 0.75 }, { 0, BONE, 1 } } do
        text { "OVERDRIVE", x = 960 + c[1], y = 600, align = "center", font = DISPLAY, size = 250, letter_spacing = spacing,
          fill = c[2], opacity = c[3] }
      end
      text { "3D SCENES IN FFRAMES", x = 960, y = 690, align = "center", font = MONO, weight = 600, size = 24,
        letter_spacing = 10, fill = CYAN, opacity = smoothstep(S.TITLE + 0.6, S.TITLE + 1, t) }
      text { "fframes-3d  /  scene graph, PBR, shadows, bloom  /  CPU + Skia GPU", x = 960, y = 980, align = "center",
        font = MONO, weight = 600, size = 16, letter_spacing = 5, fill = BONE, opacity = smoothstep(S.TITLE + 0.9, S.TITLE + 1.3, t) * 0.7 }
    end)
  end

  -- the letterbox, the flashes on the launch, the landing, the shot and the title, the fade out
  local bars = 62 * (1 - smoothstep(S.TITLE, S.TITLE + 0.4, t))
  if bars > 0 then
    rect { x = 0, y = 0, w = W, h = bars, fill = "#000000" }
    rect { x = 0, y = HT - bars, w = W, h = bars, fill = "#000000" }
  end
  local function hit(at, level, rate) return level * impact(t, at, rate) * smoothstep(at - 0.01, at, t) end
  local flash = math.max(hit(S.FIRE, 0.3, 16), hit(S.LAND, 0.6, 9), hit(S.TITLE, 0.8, 5), hit(S.LAUNCH, 0.3, 10))
  if flash > 0.002 then rect { x = 0, y = 0, w = W, h = HT, fill = "#ffffff", opacity = flash } end
  local fade = smoothstep(duration - 0.35, duration, t)
  if fade > 0 then rect { x = 0, y = 0, w = W, h = HT, fill = "#000000", opacity = fade } end
end

return H
