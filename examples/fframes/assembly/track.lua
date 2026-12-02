-- The sound of UNIT 01, after the original's soundtrack.rs: a song{} that carries the drone
-- and the tempo (100 bpm: the parts snap on its beats, and video.lua reads them with
-- score.time), and the sounds the parts make, as sound{} clips placed on their events: the
-- air a part pushes as it comes in, its snap into place, and the chime of the visor. Every
-- voice is a row of nodes of its own.
--
--   local sound = require("track")
--   sound.score.time(3)            -- the first snap, on beat 3
--   sound.snap(1.12)               -- a snap a little higher

local S = {}

-- A deep drone: A1 and its fifth, each a sine a little flat on the left and a little sharp on
-- the right, and air under them, low-passed noise, its own on each side. It breathes (a
-- swell of a quarter of its level over ten seconds) and comes in over two.
local DRONE = { nodes = {
  l1 = { "Osc", wave = "sine", ratio = 0.997, pan = -1 },
  r1 = { "Osc", wave = "sine", ratio = 1.003, pan = 1 },
  l5 = { "Osc", wave = "sine", ratio = 0.997 * 1.4982, pan = -1, gain_db = -7.6 },
  r5 = { "Osc", wave = "sine", ratio = 1.003 * 1.4982, pan = 1, gain_db = -7.6 },
  nl = { "Noise" },
  nr = { "Noise" },
  airl = { "Filter", "nl", frequency = 400, q = 0.7, pan = -1, gain_db = -7.6 },
  airr = { "Filter", "nr", frequency = 400, q = 0.7, pan = 1, gain_db = -7.6 },
  breath = { "Lfo", rate = 0.6 / (2 * math.pi) },
  swell = { "Map", "breath", scale = 0.25, offset = 0.75 },
  env = { "Env", attack = 2, sustain = 1, release = 1 },
  level = { "Mul", "env", "swell" },
  out = { "Mix", "l1", "r1", "l5", "r5", "airl", "airr", amp = "level" },
}, out = "out" }

-- The film is one held note: the parts come in over the first three bars, the unit stands in
-- the last two. The sections are cues: `frame video.lua unit` is the head's snap.
S.score = song { "score", key = "A dorian", bpm = 100, seed = 1,
  instruments = { drone = DRONE },
  sections = { { "parts", duration = "3m" }, { "unit", duration = "2m" } },
  parts = {
    drone = { role = "pad", instrument = "drone", gain_db = 0,
      play = { { "parts..unit", notes = "A1 - - - -", subdivision = "1m", velocity = 0.8 } } },
  },
}

-- The air a part pushes on its way in: noise through a band-pass sweeping up from 300 Hz,
-- swelling into the snap over 0.6 s.
local AIR = { length = 0.6, nodes = {
  n = { "Noise" },
  sweep = { "Ramp", from = 300, to = 2800, time = 0.6, curve = 2 },
  swell = { "Ramp", from = 0, to = 1, time = 0.6, curve = 2 },
  out = { "Filter", "n", type = "bandpass", frequency = { 0, by = "sweep", amount = 1 }, q = 0.9, amp = "swell" },
}, out = "out" }

-- A part snapping into place: a click of high noise, a wooden body (the noise struck through
-- a narrow band-pass at 900 Hz on its note, ringing for a moment) and a sub falling onto
-- the note (70 Hz). The body follows the note, so one row plays the three pitches.
local SUB_NOTE = 69 + 12 * math.log(70 / 440, 2)
local SNAP = { length = 0.5, nodes = {
  n = { "Noise" },
  tick = { "Decay", time = 1 / 600 },
  click = { "Filter", "n", type = "highpass", frequency = 3000, q = 0.7, amp = "tick", gain_db = -1.9 },
  strike = { "Decay", time = 1 / 200 },
  struck = { "Mul", "n", "strike" },
  ring = { "Decay", time = 1 / 25 },
  track = { "Map", "key", offset = -SUB_NOTE },
  body = { "Filter", "struck", type = "bandpass", frequency = { 900, by = "track", octaves = 1 / 12 }, q = 6,
    amp = "ring", gain_db = 15.6 },
  fall = { "Decay", time = 1 / 50 },
  boom = { "Decay", time = 1 / 14 },
  sub = { "Osc", wave = "sine", frequency = { by = "fall", index = 0.7 }, amp = "boom", gain_db = -1.9 },
  out = { "Mix", "click", "body", "sub" },
}, out = "out" }

-- A soft bell for the visor: A5 with its fifth and its twelfth above, the upper two dying
-- faster, in a long room.
local CHIME = { length = 3, nodes = {
  env = { "Decay", attack = 0.004, time = 1 / 1.3 },
  fade2 = { "Decay", time = 1 / 1.5 },
  fade3 = { "Decay", time = 1 / 4 },
  p1 = { "Osc", wave = "sine" },
  p2 = { "Osc", wave = "sine", ratio = 1318.5 / 880, amp = "fade2", gain_db = -4.7 },
  p3 = { "Osc", wave = "sine", ratio = 2637 / 880, amp = "fade3", gain_db = -14 },
  out = { "Mix", "p1", "p2", "p3", amp = "env" },
}, out = "out" }

S.air = sound { "air", instruments = { air = AIR }, duration = 0.6 }
-- a snap `pitch` times the first one's (each clip is made once, named by its content)
function S.snap(pitch)
  return sound { "snap", instruments = { snap = SNAP }, note = ("%.2f"):format(SUB_NOTE + 12 * math.log(pitch, 2)),
    duration = 0.5, effects = { { "Reverb", decay = 0.8, wet = 0.12 } } }
end
S.chime = sound { "chime", instruments = { chime = CHIME }, note = "A5", duration = 3,
  effects = { { "Reverb", decay = 2.6, wet = 0.4 } } }

return S
