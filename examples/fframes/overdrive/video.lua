-- OVERDRIVE: a 13 s trailer. A red sports car races down a wet night road, launches, and turns
-- into a robot in mid air as it flips, its panels flying onto the skeleton. It lands in a
-- shock wave, powers up under callouts, opens a cannon in its forearm, fires, leaps back
-- into a car and drives away into the fog under the title. A port of fframes' `overdrive`.
--
-- The modules: track.lua (the song, which is the clock, and the machine's sounds), story.lua
-- (what happens when: the robot's state and the shots), robot.lua (the skeleton, the poses
-- and the car panels), stage.lua (the road), fx.lua (beams, sparks, rain, the cannon's
-- shot) and hud.lua (the 2D over it).

local track = require("track")
local story = require("story")
local robot = require("robot")
local stage = require("stage")
local fx = require("fx")
local hud = require("hud")

local W, H, FPS, DURATION = 1920, 1080, 60, 13
local SFX = track.sfx

-- The sound: the song, the engine before the jump, the servos while it changes, and an
-- effect on every event of the story (story.events: the same moments the picture uses).
local audio = {
  { "score", start = 0, gain_db = 3, bus = "music" },
  { SFX.engine_first, start = 0, gain_db = -7, bus = "sfx" },
  { SFX.engine_second, start = 1, stop = story.LAUNCH + 0.4, fade_out = 0.4, gain_db = -7, bus = "sfx" },
  -- the servos whine from the launch and the leap through the change
  { SFX.servo, start = story.LAUNCH, stop = story.MORPH_END + 0.1, fade_out = 0.2, gain_db = -12, bus = "sfx" },
  { SFX.servo, start = story.LEAP, stop = story.REMORPH_END + 0.1, fade_out = 0.2, gain_db = -13, bus = "sfx" },
}
-- each event's clip, level and pan
local EFFECTS = {
  launch = { SFX.launch, -4 }, land = { SFX.impact, -1 }, power_up = { SFX.power_up, -6 },
  cannon_open = { SFX.cannon_open, -6, -0.2 }, charge = { SFX.charge, -8, -0.1 }, fire = { SFX.blast, -1.5 },
  leap = { SFX.launch, -6 }, car_land = { SFX.thud, -5 }, pass_by = { SFX.pass_by, -3, -0.5 }, title = { SFX.title, -3 },
}
for i, e in ipairs(story.events()) do
  local side = i % 2 == 1 and -1 or 1
  local clip, gain, pan
  if e.kind == "clank" then clip, gain, pan = SFX["clank" .. ((i - 1) % 4 + 1)], -9, 0.35 * side
  elseif e.kind == "blip" then clip, gain, pan = SFX.blip, -14, 0.5 * side
  else clip, gain, pan = EFFECTS[e.kind][1], EFFECTS[e.kind][2], EFFECTS[e.kind][3] end
  audio[#audio + 1] = { clip, start = e.time, gain_db = gain, pan = pan, bus = "sfx" }
end

video { width = W, height = H, fps = FPS, duration = DURATION, background = "#000000",
  buses = { music = {}, sfx = {} }, audio = audio, master_gain_db = 0, limiter = { ceiling_db = -1 },
  -- the fast shots blur: the drive, the flip and the landing; the leap and the car leaving
  motion_blur = { shutter = 180, during = { { 0, story.LAND + 0.25 }, { story.LEAP - 0.05, story.TITLE } } },
  render = function(f)
    local t = f.seconds
    local s, frames = story.shot_robot(t)
    local camera = story.camera_at(t, s)
    local meshes, lights, headlight, particles = fx.at(t, s, frames, camera)
    local all_meshes, all_lights = {}, stage.lights(fx.hero(t), headlight)
    for _, m in ipairs(stage.MESHES) do all_meshes[#all_meshes + 1] = m end
    for _, m in ipairs(meshes) do all_meshes[#all_meshes + 1] = m end
    for _, l in ipairs(lights) do all_lights[#all_lights + 1] = l end
    -- the night sky behind the road
    rect { x = 0, y = 0, w = W, h = H, fill = linear_gradient { x1 = 0, y1 = 0, x2 = 0, y2 = H,
      stops = { { 0, "#03040a" }, { 1, "#1c1030" } } } }
    view3d {
      camera = camera,
      tone_mapping = "aces_filmic", tone_mapping_exposure = 1.25,
      bloom = { threshold = 1, intensity = 0.43, radius = 29 },
      environment = stage.SKY, environment_intensity = stage.SKY_PEAK * 1.5,
      fog = { type = "FogExp2", color = "#120c22", density = 0.018 },
      lights = all_lights, meshes = all_meshes, groups = robot.groups(s, frames), particles = particles,
    }
    hud.overlay(t, s, frames, camera, DURATION)
  end }
