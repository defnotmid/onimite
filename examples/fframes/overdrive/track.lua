-- The sound of OVERDRIVE, after the original's soundtrack.rs: a song{} that is the film's
-- clock, and the sounds the machine makes, as sound{} clips placed on story.lua's events.
--
-- Why: a 13 s trailer for a car that turns into a robot: electro at 120 bpm in D minor, the
-- trailer kind: a pulsing sixteenth saw bass that opens up under the drive, a hit and a crash
-- at the launch, bullet time (a heartbeat kick and a wide saw pad over the flip, a roll into
-- the landing), a driven bass riff with off-beat supersaw stabs once it stands, a build while
-- the cannon charges, the drop on the shot, and a long chord on the title. Its markers are the
-- story's beats: the launch on bar 1, the landing on bar 2, the shot on 4:1, the title on 5:2.
-- The drums are the 909's rows; every other voice is a row of the song's own.

local S = {}
local LIB = "../../../../skills/onimite-video/library/"   -- from media/
local DM, BB = { "D4", "F4", "A4" }, { "Bb3", "D4", "F4" }

-- the instruments: rows of nodes
local SAW_BASS = { nodes = {
  a = { "Osc", wave = "sawtooth" },
  b = { "Osc", wave = "sawtooth", ratio = 1.005, gain_db = -4.4 },
  both = { "Mix", "a", "b" },
  pluck = { "Decay", time = 1 / 14 },
  lp = { "Ladder", "both", q = 2.5, frequency = { { 180, by = "pluck", octaves = 3.2 } } },
  grit = { "Drive", "lp", amount = 0.6 },
  env = { "Env", attack = 0.002, decay = 0.25, sustain = 0.2, release = 0.03 },
  out = { "Mix", "grit", amp = "env" },
}, out = "out", mono = true, options = { cutoff = "lp/frequency" } }

-- seven saws a few cents apart, through a low-pass that closes after the hit
local function supersaw(cutoff, length)
  return { nodes = {
    saw = { "Osc", wave = "fatsawtooth", count = 7, spread = 22 },
    close = { "Decay", time = 1 / 6 },
    lp = { "Filter", "saw", frequency = { cutoff, by = "close", octaves = 1.4 }, q = 0.8 },
    env = { "Decay", attack = 0.004, time = length },
    out = { "Mix", "lp", amp = "env" },
  }, out = "out" }
end

-- the bullet-time pad: the saws opening from 500 Hz over the note
local PAD = { nodes = {
  saw = { "Osc", wave = "fatsawtooth", count = 7, spread = 22 },
  open = { "Ramp", from = 0, to = 1, time = 0, curve = 2 },
  lp = { "Filter", "saw", frequency = { 500, by = "open", octaves = 2.6 }, q = 0.7 },
  env = { "Env", attack = 0.6, sustain = 1, release = 0.05 },
  out = { "Mix", "lp", amp = "env" },
}, out = "out" }

-- a riser over its note: noise through a band-pass sweeping up from 300 Hz, a saw climbing
-- two and a half octaves, both swelling
local RISER = { nodes = {
  n = { "Noise" },
  up = { "Ramp", from = 0, to = 1, time = 0, curve = 2 },
  band = { "Filter", "n", type = "bandpass", frequency = { 300, by = "up", amount = 7000 }, q = 2, gain_db = 3.5 },
  climb = { "Ramp", from = 0, to = 1, time = 0 },
  saw = { "Osc", wave = "sawtooth", frequency = { by = "climb", octaves = 2.5 }, amp = "climb", gain_db = -20 },
  out = { "Mix", "band", "saw", amp = "up" },
}, out = "out" }

-- a sub boom falling onto its note
local BOOM = { nodes = {
  fall = { "Decay", time = 1 / 3 },
  sub = { "Osc", wave = "sine", frequency = { by = "fall", index = 1.3 } },
  drive = { "Drive", "sub", amount = 0.4 },
  env = { "Decay", attack = 0.004, time = 1 / 2.2 },
  out = { "Mix", "drive", amp = "env" },
}, out = "out" }

-- hits at seconds into the range: { seconds, note, velocity, duration }
local function hits(list, note, duration)
  local out = {}
  for _, h in ipairs(list) do
    out[#out + 1] = { time = h[1], note = h[2] or note, velocity = h[3] or 1, duration = h[4] or duration }
  end
  return out
end
-- a roll of claps from `from` to `to` (seconds into the range), quickening: eighths for its
-- first half, sixteenths to 0.8 (or for the rest when `fast`), then thirty-seconds; louder
-- as it goes
local function roll(from, to, fast, quiet, loud)
  local out, t = {}, from
  while t < to do
    local x = (t - from) / (to - from)
    out[#out + 1] = { time = t, note = "clap", velocity = quiet + loud * x * x }
    t = t + (fast and (x < 0.5 and 0.125 or 0.0625) or (x < 0.5 and 0.25 or x < 0.8 and 0.125 or 0.0625))
  end
  return out
end
-- the drive's hats: every sixteenth, from a whisper to full
local DRIVE_HATS = {}
for i = 0, 15 do DRIVE_HATS[#DRIVE_HATS + 1] = { time = i * 0.125, note = "hat", velocity = 0.25 + 0.75 * i / 16 } end
-- the stabs: on the off-beats from the landing to the aim and from the shot to the title
local function stabs(beats, chord)
  local out = {}
  for _, b in ipairs(beats) do
    for _, n in ipairs(chord) do out[#out + 1] = { time = b * 0.5 + 0.25, note = n, duration = "16n", velocity = 0.8 } end
  end
  return out
end
local STABS = {}
for _, list in ipairs { stabs({ 8, 9, 10, 11 }, DM), stabs({ 12, 13 }, BB), stabs({ 17, 18, 19, 20 }, DM), stabs({ 21 }, BB) } do
  for _, e in ipairs(list) do e.time = e.time - 4; STABS[#STABS + 1] = e end   -- seconds into "stand"
end

local RIFF_A = "D1 D1 D2 D1 D1 C2 D1 F1 D1 D1 D2 D1 D1 C2 D1 F1"
local RIFF_B = "D1 D1 D2 D1 D1 C2 D1 F1 D1 D1 D2 D1 F1 Eb2 F1 Ab1"

S.score = song { "score", key = "D minor", bpm = 120, seed = 7, gain_db = -11.5,
  instruments = { {
    bass = SAW_BASS, stab = supersaw(1670, 0.055), chord = supersaw(1250, 0.73), pad = PAD, riser = RISER, boom = BOOM,
  } },
  sections = {
    { "drive", duration = "1m" }, { "flight", duration = "1m" }, { "stand", duration = "2m" },
    { "fight", duration = "2m" }, { "tail", duration = "1m" },
  },
  markers = {
    { "power", at = "2:2:0" }, { "hud", at = "2:3:0" }, { "aim", at = "3:2:0" }, { "cannon", at = "3:2:2" },
    { "charge", at = "3:3:0" }, { "fire", at = "4:1:0" }, { "crouch", at = "4:2:0" }, { "leap", at = "4:3:0" },
    { "car_land", at = "5:1:0" }, { "title", at = "5:2:0" },
  },
  returns = { hall = { { "Reverb", decay = 2.4, pre_delay = 0.02 } } },
  parts = {
    drums = { role = "drums", instrument = { LIB .. "machines/909.json" }, gain_db = 0, sends = { hall = -24 }, play = {
      { "drive", events = DRIVE_HATS, velocity = 0.45 },
      { "drive", steps = { kick = "x...x...x...x..." }, velocity = 0.6 },
      -- the launch: a hit and a crash, then a heartbeat, and a roll into the landing
      { "flight", steps = { kick = "X.......x.......", crash = "X..............." }, velocity = 1 },
      { "flight", events = roll(1, 1.94, false, 0.25, 0.75) },
      -- standing: the groove from the landing to the aim, two kicks, then a roll into the shot
      { "stand", humanize = 0.004, velocity = 0.95, steps = {
        kick = { "X...x...x...x...", "x...x...x...x..." }, clap = { "....x.......x...", "....x..........." },
        crash = { "X...............", "" } } },
      { "stand", humanize = 0.004, velocity = 0.5, steps = {
        hat = { "xxXxxxXxxxXxxx.x", "xxXxxxXx........" }, open_hat = { "..............x.", "" } } },
      { "stand..fight", events = roll(3.5, 4.45, true, 0.2, 0.7) },
      -- the drop on the shot, the groove to the title, and the title's hit
      { "fight", humanize = 0.004, velocity = 0.95, steps = {
        kick = { "....X...x...x...", "x...x...X......." }, clap = { "........x.......", "x..............." },
        crash = { "....X...........", "........X......." } } },
      { "fight", humanize = 0.004, velocity = 0.5, steps = {
        hat = { "....xxXxxxXxxxXx", "xx.xxxXx........" }, open_hat = { "", "..x....." } } },
    } },
    bass = { role = "bass", instrument = "bass", gain_db = 3.5, sends = { hall = -18 }, play = {
      { "drive", notes = "D1 D1 D1 D1 D1 D1 F1 D1 D1 D1 D1 D1 D1 D1 F1 D1", subdivision = "16n", velocity = 0.8 },
      { "stand", notes = RIFF_A .. " " .. RIFF_B:sub(1, 23) .. " . . . . . . . .", subdivision = "16n", velocity = 0.9, humanize = 0.003 },
      { "fight", notes = ". . . . " .. RIFF_A .. " D1 D1 D2 D1", subdivision = "16n", velocity = 0.9, humanize = 0.003 },
    } },
    stabs = { role = "comp", instrument = "stab", gain_db = 2.7, sends = { hall = -6 }, play = {
      { "stand..fight", events = STABS },
    } },
    pad = { role = "pad", instrument = "pad", gain_db = -12.5, sends = { hall = -8 }, play = {
      { "flight", events = hits({ { 0, "D3" }, { 0, "F3" }, { 0, "A3" }, { 0, "D4" } }, nil, 1.94) },
    } },
    chord = { role = "comp", instrument = "chord", gain_db = -5, sends = { hall = -6 }, play = {
      { "fight", events = hits({ { 3, "D3" }, { 3, "A3" }, { 3, "D4" }, { 3, "F4" }, { 3, "A4" } }, nil, 1.6) },
    } },
    risers = { role = "fx", instrument = "riser", gain_db = 7, sends = { hall = -12 }, play = {
      { "drive..fight", events = hits({ { 0.8, nil, 0.8, 1.2 }, { 3, nil, 0.9, 0.97 }, { 7, nil, 0.7, 1.47 }, { 10.5, nil, 0.6, 0.48 } }, "A2") },
    } },
    booms = { role = "fx", instrument = "boom", gain_db = 4, play = {
      { "drive..fight", events = hits({ { 2, nil, 0.9, 1.6 }, { 11, nil, 0.9, 2.5 } }, "D1") },
    } },
  },
  automation = {
    -- the drive's bass opens up into the launch
    ["parts/bass/cutoff"] = { { "drive", 140 }, { "flight", 400 }, { "stand", 180, "step" } },
  },
}

-- The machine's sounds ------------------------------------------------------------------------

-- the five inharmonic modes of a struck metal part at `base` Hz, rung by node `excite`
local MODES = { 1, 2.76, 5.40, 8.93, 13.34 }
local function ring(nodes, mix, base, excite, prefix, gain_db)
  for i, m in ipairs(MODES) do
    local fade, mode = prefix .. "fade" .. i, prefix .. "mode" .. i
    nodes[fade] = { "Decay", time = 1 / (9 + (i - 1) * 4) }
    nodes[mode] = { "Filter", excite, type = "bandpass", frequency = base * m, q = 30, amp = fade, gain_db = gain_db }
    mix[#mix + 1] = mode
  end
end
-- a strike of noise at `delay` seconds
local function strike(nodes, name, delay)
  nodes[name .. "hit"] = { "Decay", delay = delay, time = 1 / 260 }
  nodes[name] = { "Mul", "noise", name .. "hit" }
end

-- a heavy part locking into place: a thump, a click and the ring of its modes
local function clank(base)
  local nodes = { noise = { "Noise" }, fall = { "Decay", time = 1 / 40 }, boom = { "Decay", time = 1 / 18 } }
  strike(nodes, "x", 0)
  nodes.thump = { "Osc", wave = "sine", frequency = { 70, by = "fall", amount = 60 }, amp = "boom", gain_db = -1 }
  nodes.click = { "Mix", "x", gain_db = -8 }
  local mix = { "Mix", "thump", "click" }
  ring(nodes, mix, base, "x", "", 15.6)
  nodes.sum, nodes.out = mix, { "Drive", "sum", amount = 0.5 }
  return { length = 0.5, nodes = nodes, out = "out" }
end

-- the cannon opening: a hiss of air and three clanks as it unfolds, each ringing its three
-- strongest modes
local function cannon_open()
  local nodes = { noise = { "Noise" }, air = { "Decay", attack = 0.05, time = 1 / 5 } }
  nodes.hiss = { "Filter", "noise", type = "highpass", frequency = 2500, q = 0.7, amp = "air", gain_db = -8 }
  local mix = { "Mix", "hiss" }
  for i, at in ipairs { 0, 0.12, 0.3 } do
    strike(nodes, "x" .. i, at)
    for k = 1, 3 do
      local fade, mode = ("c%dfade%d"):format(i, k), ("c%dmode%d"):format(i, k)
      nodes[fade] = { "Decay", delay = at, time = 1 / (9 + (k - 1) * 4) }
      nodes[mode] = { "Filter", "x" .. i, type = "bandpass", frequency = (380 + (i - 1) * 140) * MODES[k], q = 30, amp = fade, gain_db = 12.5 }
      mix[#mix + 1] = mode
    end
  end
  nodes.out = mix
  return { length = 0.8, nodes = nodes, out = "out" }
end

local ROWS = {
  clank1 = clank(310), clank2 = clank(420), clank3 = clank(520), clank4 = clank(380),
  cannon_open = cannon_open(),
  -- a servo whining through its gears as it climbs, with gear ticks
  servo = { length = 1.8, nodes = {
    climb = { "Ramp", from = 0, to = 1, time = 1.8 },
    gears = { "Lfo", wave = "square", rate = 5.5 },
    a = { "Osc", wave = "sawtooth", frequency = { { 195, by = "gears", amount = 35 }, { by = "climb", amount = 90 } } },
    b = { "Osc", wave = "sawtooth", frequency = { { 392, by = "gears", amount = 70 }, { by = "climb", amount = 181 } }, gain_db = -10.5 },
    both = { "Mix", "a", "b" },
    whine = { "Filter", "both", type = "bandpass", frequency = 900, q = 3, gain_db = 3.5 },
    noise = { "Noise" },
    teeth = { "Lfo", wave = "square", rate = 42 },
    click = { "Map", "teeth", scale = 0.5, offset = 0.5 },
    ticks = { "Filter", "noise", type = "highpass", frequency = 4000, q = 0.7, amp = "click", gain_db = -14 },
    env = { "Env", attack = 0.05, sustain = 1, release = 0.1 },
    out = { "Mix", "whine", "ticks", amp = "env" },
  }, out = "out" },
  -- the jump: a whoosh sweeping up and down, and a low thump
  launch = { length = 1, nodes = {
    noise = { "Noise" },
    sweep = { "Env", attack = 0.25, decay = 0.33, sustain = 0, release = 0.01 },
    swell = { "Decay", attack = 0.2, time = 0.25 },
    whoosh = { "Filter", "noise", type = "bandpass", frequency = { 200, by = "sweep", amount = 2600 }, q = 1.4, amp = "swell", gain_db = 6 },
    fall = { "Decay", time = 1 / 8 },
    thump = { "Decay", time = 1 / 7 },
    sub = { "Osc", wave = "sine", frequency = { 55, by = "fall", amount = 40 }, amp = "thump", gain_db = -2 },
    out = { "Mix", "whoosh", "sub" },
  }, out = "out" },
  -- the landing: a crack, a boom and the ring of the frame
  impact = (function()
    local nodes = { noise = { "Noise" }, open = { "Decay", time = 1 / 9 }, crackle = { "Decay", time = 1 / 5 },
      fall = { "Decay", time = 1 / 6 }, swell = { "Decay", attack = 0.003, time = 1 / 1.6 } }
    nodes.crack = { "Filter", "noise", frequency = { 300, by = "open", amount = 5000 }, q = 0.7, amp = "crackle", gain_db = 1.6 }
    nodes.boom = { "Osc", wave = "sine", frequency = { 32, by = "fall", amount = 70 }, amp = "swell", gain_db = 3.5 }
    strike(nodes, "x", 0)
    local mix = { "Mix", "crack", "boom" }
    ring(nodes, mix, 140, "x", "", 9.5)
    nodes.sum, nodes.out = mix, { "Drive", "sum", amount = 0.6 }
    return { length = 2.8, nodes = nodes, out = "out" }
  end)(),
  -- powering up: a filtered saw sweeping up four octaves, and a ding at the top
  power_up = { length = 1.4, nodes = {
    climb = { "Ramp", from = 0, to = 1, time = 0.7 },
    saw = { "Osc", wave = "sawtooth", frequency = { 70, by = "climb", octaves = 4.2 } },
    lp = { "Filter", "saw", frequency = { 410, by = "climb", octaves = 3.3 }, q = 4 },
    level = { "Env", attack = 0.7, decay = 0.7, sustain = 0, release = 0.01 },
    sweep = { "Mix", "lp", amp = "level", gain_db = -2 },
    ring = { "Decay", delay = 0.7, attack = 0.005, time = 1 / 3.5 },
    ding = { "Osc", wave = "sine", frequency = 1760, amp = "ring", gain_db = -6 },
    out = { "Mix", "sweep", "ding" },
  }, out = "out" },
  -- a callout's two-tone blip
  blip = { length = 0.3, nodes = {
    low = { "Decay", attack = 0.003, hold = 0.042, time = 0.002 },
    high = { "Decay", delay = 0.045, hold = 0.045, time = 0.002 },
    a = { "Osc", wave = "sine", frequency = 1900, amp = "low" },
    b = { "Osc", wave = "sine", frequency = 2500, amp = "high" },
    out = { "Mix", "a", "b", gain_db = -4 },
  }, out = "out" },
  -- the charge: a tone rising three and a half octaves, wobbling, crackling louder
  charge = { length = 1, nodes = {
    climb = { "Ramp", from = 0, to = 1, time = 1 },
    grow = { "Ramp", from = 0.15, to = 1, time = 1, curve = 2 },
    crackling = { "Ramp", from = 0, to = 1, time = 1, curve = 2 },
    wobble = { "Lfo", rate = 12 },
    a = { "Osc", wave = "sine", frequency = { { 220, by = "climb", octaves = 3.4 }, { by = "wobble", octaves = 0.014 } }, gain_db = -4.4 },
    b = { "Osc", wave = "sawtooth", frequency = { 110, by = "climb", octaves = 3.4 }, gain_db = -16.5 },
    noise = { "Noise" },
    crackle = { "Filter", "noise", type = "bandpass", frequency = { 440, by = "climb", octaves = 3.4 }, q = 6, amp = "crackling", gain_db = -4.4 },
    out = { "Mix", "a", "b", "crackle", amp = "grow" },
  }, out = "out" },
  -- the shot: a zap falling from 2.5 kHz, a burst of noise and a boom
  blast = { length = 2.2, nodes = {
    noise = { "Noise" },
    drop = { "Decay", time = 1 / 14 }, zapping = { "Decay", time = 1 / 5 },
    zap = { "Osc", wave = "sawtooth", frequency = { 120, by = "drop", amount = 2400 }, amp = "zapping", gain_db = -2 },
    open = { "Decay", time = 1 / 6 }, rush = { "Decay", time = 1 / 3 },
    burst = { "Filter", "noise", frequency = { 400, by = "open", amount = 6000 }, q = 0.7, amp = "rush", gain_db = 1.6 },
    fall = { "Decay", time = 1 / 10 }, swell = { "Decay", attack = 0.003, time = 1 / 2 },
    boom = { "Osc", wave = "sine", frequency = { 36, by = "fall", amount = 90 }, amp = "swell", gain_db = 2.9 },
    sum = { "Mix", "zap", "burst", "boom" },
    out = { "Drive", "sum", amount = 0.6 },
  }, out = "out" },
  -- the car landing on the road
  thud = { length = 0.9, nodes = {
    fall = { "Decay", time = 1 / 12 }, body = { "Decay", time = 1 / 6 }, dust = { "Decay", time = 1 / 14 },
    sub = { "Osc", wave = "sine", frequency = { 45, by = "fall", amount = 60 }, amp = "body", gain_db = 2.9 },
    noise = { "Noise" },
    low = { "Filter", "noise", frequency = 600, q = 0.7, amp = "dust" },
    sum = { "Mix", "sub", "low" },
    out = { "Drive", "sum", amount = 0.5 },
  }, out = "out" },
  -- a gong for the title: six inharmonic partials of 73 Hz, the higher dying sooner
  title = (function()
    local nodes, mix = {}, { "Mix" }
    for i, p in ipairs { 1, 2.32, 3.98, 5.4, 6.8, 8.9 } do
      nodes["fade" .. i] = { "Decay", attack = 0.004, time = 1 / (1.2 + (i - 1) * 0.6) }
      nodes["p" .. i] = { "Osc", wave = "sine", frequency = 73 * p, amp = "fade" .. i, gain_db = -20 * math.log(1 + (i - 1) * 0.5, 10) }
      mix[#mix + 1] = "p" .. i
    end
    nodes.out = mix
    return { length = 3, nodes = nodes, out = "out" }
  end)(),
}

-- a V8's roar: its firing frequency climbing from `from` to `to` Hz over `time`, a saw's
-- harmonics through a low-pass, roughened with noise and driven
local function engine(from, to, time, length)
  return { length = length, nodes = {
    rev = { "Ramp", from = 0, to = 1, time = time },
    fire = { "Osc", wave = "sawtooth", frequency = { from, by = "rev", octaves = math.log(to / from, 2) } },
    noise = { "Noise" },
    rough = { "Filter", "noise", frequency = 900, q = 0.7, gain_db = -12 },
    sum = { "Mix", "fire", "rough" },
    lp = { "Filter", "sum", frequency = 1800, q = 0.9 },
    out = { "Drive", "lp", amount = 0.6 },
  }, out = "out" }
end
ROWS.engine_first = engine(280, 420, 1, 1.05)          -- revving up, then a change of gear on the beat
ROWS.engine_second = engine(307, 480, 1.5, 1.9)
-- the car passing the camera at 0.3 s: the pitch falls, the level peaks there
ROWS.pass_by = { length = 1.8, nodes = {
  drop = { "Decay", hold = 0.3, time = 1 / 18 },
  fire = { "Osc", wave = "sawtooth", frequency = { 367, by = "drop", amount = 111 } },
  tone = { "Filter", "fire", frequency = 1800, q = 0.9 },
  noise = { "Noise" },
  wind = { "Filter", "noise", type = "bandpass", frequency = 800, q = 0.8, gain_db = -2 },
  near = { "Ramp", from = 0.07, to = 1, time = 0.27, curve = 3 },
  far = { "Decay", hold = 0.33, time = 0.15 },
  level = { "Mul", "near", "far" },
  body = { "Mix", "tone", "wind", amp = "level" },
  out = { "Drive", "body", amount = 0.5 },
}, out = "out" }

-- each row as a clip, in its room
local ROOMS = { clank1 = { 0.6, 0.18 }, clank2 = { 0.6, 0.18 }, clank3 = { 0.6, 0.18 }, clank4 = { 0.6, 0.18 },
  cannon_open = { 0.6, 0.18 },
  launch = { 0.7, 0.2 }, impact = { 2.4, 0.3 }, power_up = { 1.6, 0.3 }, blip = { 0.5, 0.2 }, blast = { 2.6, 0.35 },
  title = { 3, 0.45 } }
S.sfx = {}
for name, row in pairs(ROWS) do
  local room = ROOMS[name]
  S.sfx[name] = sound { name, instruments = { [name] = row }, duration = row.length,
    effects = room and { { "Reverb", decay = room[1], wet = room[2] } } or nil }
end

return S
