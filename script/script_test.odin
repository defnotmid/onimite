package onimite_script

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"
import "deps:o3d"
import om "../onimite"
import "../speech"
import lua "vendor:lua/5.4"

// A test's video.lua in a temp directory, loaded with its own media and
// Shared (sounds may be added to the media before the load), and a renderer
// of it made on the first frame asked for.
@(private = "file")
Fixture :: struct {
	dir, path: string,
	media:     om.Media,
	shared:    Shared,
	script:    Script,
	r:         om.Renderer,
	rendering: bool,
}

@(private = "file")
fixture_init :: proc(t: ^testing.T, f: ^Fixture, src: string) {
	derr: os.Error
	f.dir, derr = os.make_directory_temp("", "onimite_test_*", context.temp_allocator)
	testing.expect(t, derr == nil)
	f.path, _ = filepath.join({f.dir, "video.lua"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(f.path, transmute([]u8)src) == nil)
	om.media_init(&f.media)
}

// Loads the fixture's script into `into` (the fixture's own by default);
// false, failing the test, when it doesn't load.
@(private = "file")
fixture_load :: proc(t: ^testing.T, f: ^Fixture, into: ^Script = nil, loc := #caller_location) -> bool {
	s := into if into != nil else &f.script
	ok := load(s, f.path, nil, &f.media, &f.shared) == nil
	testing.expectf(t, ok, "load failed: %s", error_message(s.failure, context.temp_allocator), loc = loc)
	return ok
}

// The fixture's renderer, made on first use.
@(private = "file")
fixture_renderer :: proc(t: ^testing.T, f: ^Fixture, loc := #caller_location) -> ^om.Renderer {
	if !f.rendering {
		testing.expect_value(t, om.renderer_init(&f.r, &f.script.video, &f.media), om.Error.None, loc = loc)
		f.rendering = true
	}
	return &f.r
}

// Frame `i` of the fixture's script, rendered.
@(private = "file")
fixture_frame :: proc(t: ^testing.T, f: ^Fixture, i: int, loc := #caller_location) -> []u8 {
	return om.render_frame(fixture_renderer(t, f, loc), i)
}

@(private = "file")
fixture_destroy :: proc(f: ^Fixture) {
	if f.rendering {
		om.renderer_destroy(&f.r)
	}
	unload(&f.script)
	shared_destroy(&f.shared)
	om.media_destroy(&f.media)
	os.remove_all(f.dir)
}

// text_width, text_fit and text_lines work at load, with the media the
// script was loaded with (no render in progress).
@(test)
test_measure_at_load :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local w = text_width { "Hello", size = 20 }
local fitted = text_fit { "A long title that does not fit", size = 20, max_width = 100 }
local lines = text_lines { "one two three four five six", size = 20, max_width = 80 }
assert(w > 30 and w < 80, w)
assert(#fitted < 30 and text_width { fitted, size = 20 } <= 100, fitted)
assert(#lines >= 3, #lines)
for _, l in ipairs(lines) do assert(text_width { l, size = 20 } <= 80, l) end
-- Unicode line breaks: after a hyphen, at a newline, between CJK characters;
-- a word wider than the width keeps a line of its own, unbroken
local hy = text_lines { "state-of-the-art", size = 20, max_width = 70 }
assert(#hy >= 2 and hy[1]:sub(-1) == "-", table.concat(hy, "|"))
assert(table.concat(hy) == "state-of-the-art", table.concat(hy, "|"))
local nl = text_lines { "one\ntwo", size = 20, max_width = 1000 }
assert(#nl == 2 and nl[1] == "one" and nl[2] == "two", table.concat(nl, "|"))
local long = text_lines { "a supercalifragilistic b", size = 20, max_width = 60 }
assert(long[1] == "a" and long[2] == "supercalifragilistic" and long[3] == "b", table.concat(long, "|"))
local cjk = text_lines { "日本語の文章です", size = 20, max_width = 50 }
assert(#cjk >= 2 and table.concat(cjk) == "日本語の文章です", table.concat(cjk, "|"))
assert(#text_lines { "", size = 20, max_width = 50 } == 1)
-- OpenType features: kerning off widens "AV" (measured, not the kerned width kept for "AV")
local kerned = text_width { "AV", size = 20 }
assert(text_width { "AV", size = 20, features = { kern = 0 } } > kerned + 0.5)
assert(text_width { "AV", size = 20, features = { kern = true } } == kerned)
assert(not pcall(text_width, { "AV", features = { "kerning" } }))
assert(not pcall(text_width, { "AV", features = { liga = "off" } }))
video { width = math.floor(w), height = 90, fps = 30, duration = 1 }
`)
	if !fixture_load(t, &f) {
		return
	}
	w, _ := om.text_width(&f.media, {size = 20}, "Hello")
	testing.expect_value(t, f.script.video.width, int(w))

	// Without the media, measuring at load is an error naming the call.
	s2: Script
	defer unload(&s2)
	testing.expect(t, load(&s2, f.path, nil) != nil)
}

// `shared` builds its value in the first state loaded with a `Shared`; the
// others get a copy (identity, cycles, integer/float subtypes and path
// handles kept) without running the build again.
@(test)
test_shared_values :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local built = false
local v = shared("data", function()
  built = true
  local inner = { 1, 2, 3 }
  local t = { a = inner, b = inner, n = 7, x = 0.1, s = "text", yes = true, no = false,
    d = path_data("M0 0 L10 0 L10 10 Z"), [0] = "zero" }
  t.self = t
  return t
end)
assert(v.a == v.b and v.self == v and #v.a == 3 and v.a[3] == 3)
assert(math.type(v.n) == "integer" and v.x == 0.1 and v.s == "text" and v.yes and v.no == false)
assert(v[0] == "zero" and v.d == path_data("M0 0 L10 0 L10 10 Z"))
assert(not pcall(shared, "bad", function() return { print } end))
video { width = built and 100 or 200, height = 90, fps = 30, duration = 1 }
`)
	first: Script
	defer unload(&first)
	if !fixture_load(t, &f, &first) || !fixture_load(t, &f) {
		return
	}
	testing.expect_value(t, first.video.width, 100)
	testing.expect_value(t, f.script.video.width, 200)
	testing.expect_value(t, len(f.shared.paths), 1)
	for _, a in f.shared.paths {
		// one closed contour: two lines and the line closing it
		testing.expect_value(t, len(a.path.contours), 1)
		testing.expect_value(t, len(a.path.kinds), 3)
		testing.expect(t, a.path.contours[0].closed)
	}
}

// std.lua: sequence, series, loop, freeze, stagger, beat_clock and the
// transitions' endpoints, checked at load (group and rect stubbed to
// record what a transition draws).
@(test)
test_std_lib :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local function near(a, b) return math.abs(a - b) < 1e-9 end
-- math helpers, noise and colour mixing
assert(near(lerp(0, 10, 0.25), 2.5) and clamp(5, 0, 3) == 3 and near(progress(5, 0, 10), 0.5))
assert(near(remap(5, 0, 10, 100, 200), 150) and near(smoothstep(0, 1, 0.5), 0.5))
assert(near(fract(-1.25), 0.75) and round(-2.5) == -3 and sign(-3) == -1)
local n1, n2 = noise(0.3, 0.7), noise(0.3, 0.7, nil, 7)
assert(n1 >= -1 and n1 <= 1 and n1 ~= n2 and noise(0.3, 0.7) == n1)
local half = mix_color("#ff0000", "#0000ff", 0.5, "srgb")
assert(near(half.r, 0.5) and near(half.b, 0.5) and near(half.a, 1))
local same = mix_color("#336699", "#336699", 0.3)
assert(math.abs(same.r - 0.2) < 1e-3 and math.abs(same.b - 0.6) < 1e-3)
local function frame(i) return { index = i, global_index = i, fps = 30, seconds = i / 30, global_seconds = i / 30 } end

-- sequence: local clock, progress, open end, nesting
local seen
assert(sequence(frame(29), 1, 2, function() return 1 end) == nil)
sequence(frame(30), 1, 2, function(g) seen = g end)
assert(seen.index == 0 and near(seen.seconds, 0) and near(seen.progress, 0) and seen.global_index == 30)
sequence(frame(45), 1, 2, function(g) seen = g end)
assert(seen.index == 15 and near(seen.seconds, 0.5) and near(seen.progress, 0.25))
assert(sequence(frame(90), 1, 2, function() return 1 end) == nil)
assert(sequence(frame(9000), 1, nil, function(g) return g.index end) == 8970)
local inner = sequence(frame(60), 1, 2, function(g)
  return sequence(g, 0.5, 1, function(h) return h end)
end)
assert(inner.index == 15 and near(inner.seconds, 0.5) and near(inner.progress, 0.5) and inner.global_index == 60)
assert(sequence(frame(90), 1, 2, function(g) return sequence(g, 0.5, 1, function() return 1 end) end) == nil)

-- series: back to back, open last item, nothing past a closed end
local function which(i)
  return series(frame(i), { { 0.1, function(g) return "a" .. g.index end },
                            { 0.2, function(g) return "b" .. g.index end },
                            { 0.3, function(g) return "c" .. g.index end } })
end
assert(which(0) == "a0" and which(2) == "a2" and which(3) == "b0" and which(8) == "b5" and which(9) == "c0")
assert(which(17) == "c8" and which(18) == nil)
assert(series(frame(300), { { 1, print }, { nil, function(g) return g.index end } }) == 270)

-- loop
local l = loop(frame(75), 1, function(g) return g end)
assert(l.index == 15 and near(l.seconds, 0.5) and near(l.progress, 0.5) and l.iteration == 2)
assert(loop(frame(60), 1, function(g) return g.index end) == 0)
assert(loop(frame(59), 1, function(g) return g.index end) == 29)

-- freeze
local fr = freeze(frame(200), 1.5, function(g) return g end)
assert(fr.index == 45 and near(fr.seconds, 1.5) and fr.global_index == 200)
assert(sequence(frame(100), 2, 3, function(g) return freeze(g, 0.25, function(h) return h.index end) end) == 7)

-- stagger
assert(stagger(1, 0.1) == 0 and near(stagger(4, 0.1), 0.3))
assert(near(stagger(1, 0.1, { n = 5, from = "end" }), 0.4) and stagger(5, 0.1, { n = 5, from = "end" }) == 0)
assert(stagger(3, 0.1, { n = 5, from = "center" }) == 0 and near(stagger(1, 0.1, { n = 5, from = "center" }), 0.2))
assert(near(stagger(2, 0.1, { n = 4, from = "center" }), 0.05))
assert(near(stagger(5, nil, { n = 5, amount = 2 }), 2) and near(stagger(3, nil, { n = 5, amount = 2 }), 1))
assert(near(stagger(3, 0.1, { n = 5, easing = ease_in }), 0.4 * 0.125))
assert(near(stagger(4, 0.1, { n = 7, from = 2 }), 0.2))
assert(not pcall(stagger, 1, 0.1, { from = "end" }))

-- beat_clock and pulse
local c = beat_clock(120, 0.5)
assert(near(c.beat(frame(60)), 3) and near(c.bar(2.5), 1) and near(c.time(4), 2.5) and near(c.seconds(4), 2))
assert(c.frame(1, 30) == 30 and near(c.pulse(2.5, 8), 1) and c.pulse(0, 8) == 0)
assert(near(pulse(3, 4), 1) and near(pulse(3.25, 4), math.exp(-1)) and pulse(-0.5, 4) == 0)

-- transitions: p <= 0 draws only a, p >= 1 only b, between both
local drawn, groups
local function A() drawn[#drawn + 1] = "a" end
local function B() drawn[#drawn + 1] = "b" end
group = function(props, fn) groups[#groups + 1] = props fn() end
rect = function() end
for _, kind in ipairs { "fade", "slide", "wipe", "clock_wipe", "zoom", "glitch" } do
  for _, opts in ipairs { {}, { from = "top", softness = 40 }, { from = "right", x = 10, y = 20, w = 300, h = 200 } } do
    drawn, groups = {}, {}
    transition(kind, 0, A, B, opts)
    assert(#drawn == 1 and drawn[1] == "a" and #groups == 0, kind)
    drawn = {}
    transition(kind, 1, A, B, opts)
    assert(#drawn == 1 and drawn[1] == "b", kind)
    drawn = {}
    transition(kind, -1, A, nil, opts)
    transition(kind, 2, nil, B, opts)
    assert(#drawn == 2 and drawn[1] == "a" and drawn[2] == "b", kind)
    drawn = {}
    transition(kind, 0.5, A, B, opts)
    local a, b = 0, 0
    for _, d in ipairs(drawn) do if d == "a" then a = a + 1 else b = b + 1 end end
    assert(a > 0 and b > 0, kind)
  end
end
drawn, groups = {}, {}
transition("fade", 0.25, A, B)
assert(near(groups[1].opacity, math.cos(0.125 * math.pi)) and near(groups[2].opacity, math.sin(0.125 * math.pi)))
drawn, groups = {}, {}
transition("zoom", 0.25, A, B)
assert(near(groups[2].opacity, math.cos(0.125 * math.pi)) and near(groups[3].opacity, math.sin(0.125 * math.pi)))
assert(not pcall(transition, "spin", 0.5, A, B))
assert(not pcall(transition, "slide", 0.5, A, B, { from = "up" }))

video { width = 64, height = 36, fps = 30, duration = 1 }
`)
	fixture_load(t, &f)
}

// 3D vectors and paths: the vec3 helpers on { x, y, z } lists; a path passes
// through its points, ends where it ends (open) or comes back (closed),
// travels at an even speed and eases its fraction.
@(test)
test_std_vec3_and_paths :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local function near(a, b, e) return math.abs(a - b) < (e or 1e-9) end
local function same(a, b, e) return near(a[1], b[1], e) and near(a[2], b[2], e) and near(a[3], b[3], e) end
assert(same(vec3_add({ 1, 2, 3 }, { 4, 5, 6 }), { 5, 7, 9 }) and same(vec3_sub({ 4, 5, 6 }, { 1, 2, 3 }), { 3, 3, 3 }))
assert(same(vec3_scale({ 1, -2, 3 }, 2), { 2, -4, 6 }) and same(vec3_lerp({ 0, 0, 0 }, { 2, 4, 6 }, 0.25), { 0.5, 1, 1.5 }))
assert(vec3_dot({ 1, 2, 3 }, { 4, 5, 6 }) == 32 and same(vec3_cross({ 1, 0, 0 }, { 0, 1, 0 }), { 0, 0, 1 }))
assert(vec3_length({ 3, 4, 0 }) == 5 and vec3_distance({ 1, 1, 1 }, { 1, 4, 5 }) == 5)
assert(same(vec3_normalize({ 0, 0, 2 }), { 0, 0, 1 }) and same(vec3_normalize({ 0, 0, 0 }), { 0, 0, 0 }))
-- turned as a mesh's rotation turns it: a quarter about z takes x to y; X then Y then Z as
-- three.js (Rx Ry Rz: a quarter about y takes x to -z, then a quarter about x takes that to y)
assert(same(vec3_apply_euler({ 1, 0, 0 }, { 0, 0, math.pi / 2 }), { 0, 1, 0 }, 1e-9))
assert(same(vec3_apply_euler({ 1, 0, 0 }, { math.pi / 2, math.pi / 2, 0 }), { 0, 1, 0 }, 1e-9))
assert(same(vec3_apply_euler({ 0, 1, 0 }, { 0, 0, -0.95 }), { math.sin(0.95), math.cos(0.95), 0 }, 1e-9))

local P = { { 0, 0, 0 }, { 4, 0, 0 }, { 4, 0, 3 }, { 10, 2, 3 } }
assert(same(path_at(P, 0), P[1], 1e-6) and same(path_at(P, 1), P[4], 1e-6) and same(path_at(P, 2), P[4], 1e-6))
-- even speed: equal steps of t cover about equal distances (as chords: a
-- little less where the path turns)
local steps = {}
for i = 1, 20 do steps[i] = vec3_distance(path_at(P, (i - 1) / 20), path_at(P, i / 20)) end
local lo, hi = math.huge, 0
for _, d in ipairs(steps) do lo, hi = math.min(lo, d), math.max(hi, d) end
assert(hi / lo < 1.1, hi / lo)
-- it passes through the inner points
local closest = math.huge
for i = 0, 400 do closest = math.min(closest, vec3_distance(path_at(P, i / 400), P[3])) end
assert(closest < 0.05, closest)
-- closed: t wraps, 1 is back at the start
local C = { { 1, 0, 0 }, { 0, 0, 1 }, { -1, 0, 0 }, { 0, 0, -1 } }
assert(same(path_at(C, 1, { closed = true }), C[1], 1e-6) and same(path_at(C, 1.25, { closed = true }), path_at(C, 0.25, { closed = true }), 1e-9))
-- the tangent: along the first segment at the start, unit length
local d = path_tangent(P, 0)
assert(near(vec3_length(d), 1, 1e-6) and d[1] > 0.99, d[1])
-- easing reshapes t: ease_in starts slower than linear
assert(vec3_distance(P[1], path_at(P, 0.2, { easing = ease_in })) < vec3_distance(P[1], path_at(P, 0.2)))
assert(not pcall(path_at, { { 0, 0, 0 } }, 0.5))

video { width = 64, height = 36, fps = 30, duration = 1 }
`)
	fixture_load(t, &f)
}

// A scene with `transition` gets its overlap from the transition's duration
// (unless it has one) and a wrapped render; the previous scene leaves by it.
@(test)
test_std_scene_transition :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 64, height = 36, fps = 30 }
scene { "A", duration = 2, render = function(f) end }
scene { "B", duration = 2, transition = { "fade", duration = 0.5 }, render = function(f) end }
scene { "C", duration = 1, overlap = { previous = 0.25 }, transition = { "wipe", duration = 1 }, render = function(f) end }
`)
	if !fixture_load(t, &f) {
		return
	}
	testing.expect_value(t, len(f.script.video.scenes), 3)
	testing.expect_value(t, f.script.video.scenes[1].overlap.previous, 0.5)
	testing.expect_value(t, f.script.video.scenes[2].overlap.previous, 0.25)
}

// An overlap is a crossfade: both scenes fade over all of it, whichever scene
// names it, so neither pops in or leaves in one frame; transition = false leaves
// it to their renders. Two whole pictures dip about a tenth at the middle.
@(test)
test_overlap_is_a_crossfade :: proc(t: ^testing.T) {
	// A's half and B's half of row 0, as they read at each frame.
	halves :: proc(t: ^testing.T, source: string, frames: []int) -> (out: [8][2]u8) {
		f: Fixture
		defer fixture_destroy(&f)
		fixture_init(t, &f, source)
		if !fixture_load(t, &f) do return
		// (transition = false isn't an unused field)
		testing.expect_value(t, len(f.script.load_problems), 0)
		for i, k in frames {
			px := fixture_frame(t, &f, i)
			out[k] = {px[8 * 4], px[40 * 4]}
		}
		return
	}
	scenes :: proc(b: string) -> string {
		return strings.concatenate({`
video { width = 64, height = 36, fps = 10, background = "#000000" }
scene { "A", duration = 2, render = function(f) rect { x = 0, y = 0, w = 32, h = 36, fill = "#ffffff" } end }
scene { "B", duration = 2, `, b, ` render = function(f) rect { x = 32, y = 0, w = 32, h = 36, fill = "#ffffff" } end }
`}, context.temp_allocator)
	}
	frames := []int{9, 11, 15, 19, 20}
	// Together over frames 10..19: A from whole down to almost nothing, B the other way.
	crossing :: proc(t: ^testing.T, name: string, h: [8][2]u8) {
		testing.expectf(t, h[0] == {255, 0}, "%s, before it: %v", name, h[0])
		testing.expectf(t, h[1][0] > 240 && h[1][1] < 60, "%s, just in: %v", name, h[1])
		testing.expectf(t, abs(int(h[2][0]) - 180) < 8 && abs(int(h[2][1]) - 180) < 8, "%s, the middle: %v", name, h[2])
		testing.expectf(t, h[3][0] < 60 && h[3][1] > 240, "%s, last frame: %v", name, h[3])
		testing.expectf(t, h[4] == {0, 255}, "%s, after it: %v", name, h[4])
	}
	crossing(t, "previous", halves(t, scenes("overlap = { previous = 1 },"), frames))
	// A next overlap: A runs half a second on and B starts half a second early.
	crossing(t, "next", halves(t, `
video { width = 64, height = 36, fps = 10, background = "#000000" }
scene { "A", duration = 1.5, overlap = { next = 0.5 }, render = function(f) rect { x = 0, y = 0, w = 32, h = 36, fill = "#ffffff" } end }
scene { "B", duration = 2, render = function(f) rect { x = 32, y = 0, w = 32, h = 36, fill = "#ffffff" } end }
`, frames))

	// Left to the renders: both whole until A goes in one frame.
	alone := halves(t, scenes("overlap = { previous = 1 }, transition = false,"), frames)
	testing.expectf(t, alone[1] == {255, 255} && alone[3] == {255, 255} && alone[4] == {0, 255}, "transition = false: %v", alone)
	// A plain cut stays one.
	cut := halves(t, scenes(""), {19, 20})
	testing.expectf(t, cut[0] == {255, 0} && cut[1] == {0, 255}, "a cut: %v", cut)

	whole := halves(t, `
video { width = 64, height = 36, fps = 10, background = "#000000" }
scene { "A", duration = 2, render = function(f) rect { x = 0, y = 0, w = 64, h = 36, fill = "#ffffff" } end }
scene { "B", duration = 2, overlap = { previous = 1 }, render = function(f) rect { x = 0, y = 0, w = 64, h = 36, fill = "#ffffff" } end }
`, {15})
	testing.expectf(t, whole[0][0] > 225, "white over white at the middle: %d", whole[0][0])
}

// A variable font's text with a span in another family: the span finds its
// own family. (A text with variations used to lay out in a collection of its
// instance alone, where another family fell back to the built-in font.)
@(test)
test_variable_text_spans :: proc(t: ^testing.T) {
	// A system variable font: Linux's Adwaita Sans, macOS's Skia (read before
	// the fixture's media, which it must outlive).
	data: []u8
	for path in ([?]string{"/usr/share/fonts/Adwaita/AdwaitaSans-Regular.ttf", "/System/Library/Fonts/Supplemental/Skia.ttf"}) {
		if d, err := os.read_entire_file(path, context.allocator); err == nil {
			data = d
			break
		}
	}
	defer delete(data)
	if data == nil {
		return
	}
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 400, height = 100, fps = 10, duration = 0.1, background = "#000000" }
scene { duration = 0.1, render = function(f)
  text { x = 4, y = 60, size = 40, variations = { wght = 700 }, fill = "#ffffff",
    spans = { { "Heavy " }, { "mono", font = "JetBrains Mono" } } }
end }
`)
	testing.expect(t, om.media_add_font(&f.media, data))
	if !fixture_load(t, &f) {
		return
	}
	_ = fixture_frame(t, &f, 0)
	for d in f.r.ctx.diagnostics {
		testing.expectf(t, d.code != .Missing_Font, "the span's family is missing: %v", d)
	}
}

// A text painted with a pattern that holds text: the tile's text lays out on
// its own, so the outer text still draws, its pattern span and its plain one.
@(test)
test_text_in_a_text_pattern :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 200, height = 60, fps = 10, duration = 0.1, background = "#000000" }
scene { duration = 0.1, render = function(f)
  text { x = 4, y = 50, size = 56, weight = 700, spans = {
    { "HH", fill = pattern { x = 0, y = 0, w = 30, h = 30, content = function()
      rect { x = 0, y = 0, w = 30, h = 30, fill = "#ff0000" }
      text { "x", x = 4, y = 24, size = 24, fill = "#00ff00" } end } },
    { "HH", fill = "#0000ff" },
  } }
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	px := fixture_frame(t, &f, 0)
	red, green, blue: int
	for i := 0; i + 3 < len(px); i += 4 {
		r, g, b := px[i], px[i + 1], px[i + 2]
		if r > 200 && g < 60 && b < 60 {red += 1}
		if g > 200 && r < 60 && b < 60 {green += 1}
		if b > 200 && r < 60 && g < 60 {blue += 1}
	}
	testing.expectf(t, red > 200, "the pattern span's tile: %d red pixels", red)
	testing.expectf(t, green > 0, "the tile's own text: %d green pixels", green)
	testing.expectf(t, blue > 200, "the plain span: %d blue pixels", blue)
}

// `hold`: what a presentation does at each scene's end (the default is
// alive); a held scene's clock runs on past its last frame (clock_offset);
// any other value is an error naming the choices.
@(test)
test_scene_hold :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 64, height = 36, fps = 10, background = "#000000" }
scene { "A", duration = 1, render = function(f) rect { x = 0, y = 0, w = f.seconds * 20, h = 36, fill = "#ffffff" } end }
scene { "B", duration = 1, hold = "loop" }
scene { "C", duration = 1, hold = "freeze" }
scene { "D", duration = 1, hold = false }
scene { "E", duration = 1, hold = true }
`)
	if !fixture_load(t, &f) {
		return
	}
	holds := [?]om.Hold{.Alive, .Loop, .Freeze, .Flow, .Alive}
	for h, i in holds {
		testing.expect_value(t, f.script.video.scenes[i].hold, h)
	}
	// A's last frame (0.9 s: 18 px lit) held 1 s on: 38 px
	lit :: proc(px: []u8) -> (n: int) {
		for x in 0 ..< 64 {
			n += 1 if px[x * 4] > 128 else 0
		}
		return
	}
	r := fixture_renderer(t, &f)
	testing.expect_value(t, lit(fixture_frame(t, &f, 9)), 18)
	r.clock_offset, r.held_through = 1, 9
	testing.expect_value(t, lit(fixture_frame(t, &f, 9)), 38)
	// a scene starting after the held frame runs on its own clock
	r.held_through = -1
	testing.expect_value(t, lit(fixture_frame(t, &f, 9)), 18)
	r.clock_offset, r.held_through = 0, 0

	bad: Fixture
	defer fixture_destroy(&bad)
	fixture_init(t, &bad, `scene { "A", duration = 1, hold = "wait" }`)
	failed := load(&bad.script, bad.path, nil, &bad.media, &bad.shared) != nil
	testing.expect(t, failed)
	testing.expect(t, strings.contains(error_message(bad.script.failure, context.temp_allocator), `hold is "alive", "loop", "freeze" or false`))
}

// f.now: the load clock's start (Video.now) plus the frame's time, held
// scenes' hold included.
@(test)
test_frame_now :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 8, height = 8, fps = 10, duration = 1, render = function(f) seen = f.now end }
`)
	if !testing.expect(t, load(&f.script, f.path, nil, &f.media, &f.shared, clock = {start = 1000, at = 1000}) == nil) {
		return
	}
	testing.expect_value(t, f.script.video.now, 1000)
	L := f.script.L
	fixture_frame(t, &f, 5)
	lua.getglobal(L, "seen")
	testing.expect_value(t, f64(lua.tonumber(L, -1)), 1000.5)
	lua.pop(L, 1)
	r := fixture_renderer(t, &f)
	r.clock_offset, r.held_through = 2, 9
	fixture_frame(t, &f, 9)
	lua.getglobal(L, "seen")
	testing.expect_value(t, f64(lua.tonumber(L, -1)), 1002.9)
	lua.pop(L, 1)
	r.clock_offset, r.held_through = 0, 0
}

// track_changes: rows matched with the previous load's by key (or by
// position), stamped with when they last changed and what they were
// before; equal whatever order their keys come in; errors name the row.
@(test)
test_track_changes :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 8, height = 8, fps = 10, duration = 1 }
list = track_changes("list", json_decode(props.rows), props.key and { key = props.key } or nil)
`)
	memory: Change_Memory
	defer change_memory_destroy(&memory)
	// Loads `rows` (JSON) at `at`, matched with what the last call kept,
	// then runs `check` (Lua asserts on `list`); "" for `key`: by position.
	step :: proc(t: ^testing.T, f: ^Fixture, memory: ^Change_Memory, rows, key: string, at: f64, check: string, loc := #caller_location) {
		props := fmt.tprintf(`{{"rows": %q%s}}`, rows, fmt.tprintf(`, "key": %q`, key) if key != "" else "")
		if !testing.expectf(t, load(&f.script, f.path, nil, &f.media, &f.shared, {props}, clock = {start = 0, at = at, rows = memory}) == nil, "load: %s", error_message(f.script.failure, context.temp_allocator), loc = loc) {
			return
		}
		L := f.script.L
		if lua.L_dostring(L, strings.clone_to_cstring(check, context.temp_allocator)) != 0 {
			testing.expectf(t, false, "check: %s", lua.tostring(L, -1), loc = loc)
			lua.pop(L, 1)
		}
		change_memory_destroy(memory)
		memory^ = change_memory_take(&f.script)
	}
	step(t, &f, &memory, `[{"id": "a", "v": 1}, {"id": "b", "v": 2}]`, "id", 100, `
assert(list[1].changed_at == 100 and list[1].before == nil and list[2].changed_at == 100)`)
	// b moved and kept, a changed (before: v 1), c new
	step(t, &f, &memory, `[{"id": "b", "v": 2}, {"id": "a", "v": 9}, {"id": "c", "v": 3}]`, "id", 200, `
assert(list[1].id == "b" and list[1].changed_at == 100 and list[1].before == nil)
assert(list[2].changed_at == 200 and list[2].before.v == 1 and list[2].before.id == "a")
assert(list[3].changed_at == 200 and list[3].before == nil)`)
	// the same again: every stamp and before kept
	step(t, &f, &memory, `[{"id": "b", "v": 2}, {"id": "a", "v": 9}, {"id": "c", "v": 3}]`, "id", 300, `
assert(list[1].changed_at == 100 and list[2].changed_at == 200 and list[2].before.v == 1 and list[3].changed_at == 200)`)
	// keys in another order, nested: the same row
	step(t, &f, &memory, `[{"id": "n", "t": {"p": 1, "q": [1, 2]}}]`, "id", 400, ``)
	step(t, &f, &memory, `[{"t": {"q": [1, 2], "p": 1}, "id": "n"}]`, "id", 500, `
assert(list[1].changed_at == 400)`)
	// a repeated key: the n-th with the n-th
	step(t, &f, &memory, `[{"id": 7, "v": 1}, {"id": 7, "v": 2}]`, "id", 600, ``)
	step(t, &f, &memory, `[{"id": 7, "v": 1}, {"id": 7, "v": 3}]`, "id", 700, `
assert(list[1].changed_at == 600 and list[2].changed_at == 700 and list[2].before.v == 2)`)
	// by position
	step(t, &f, &memory, `[{"s": "x"}, {"s": "y"}]`, "", 800, ``)
	step(t, &f, &memory, `[{"s": "x"}, {"s": "z"}, {"s": "w"}]`, "", 900, `
assert(list[1].changed_at == 800 and list[2].changed_at == 900 and list[2].before.s == "y" and list[3].before == nil)`)
	// no memory (any load but the preview's): every row new, at the load's moment
	if testing.expect(t, load(&f.script, f.path, nil, &f.media, &f.shared, {`{"rows": "[{\"s\": \"x\"}]"}`}, clock = {start = 5, at = 5}) == nil) {
		L := f.script.L
		testing.expect(t, lua.L_dostring(L, `assert(list[1].changed_at == 5 and list[1].before == nil)`) == 0)
	}

	bad :: proc(t: ^testing.T, src, want: string, loc := #caller_location) {
		f: Fixture
		defer fixture_destroy(&f)
		fixture_init(t, &f, src)
		testing.expect(t, load(&f.script, f.path, nil, &f.media, &f.shared) != nil, loc = loc)
		msg := error_message(f.script.failure, context.temp_allocator)
		testing.expectf(t, strings.contains(msg, want), "%q lacks %q", msg, want, loc = loc)
	}
	bad(t, `track_changes("l", { 3 })`, "track_changes(l): row 1 is a number; rows are tables")
	bad(t, `track_changes("l", { { changed_at = 1 } })`, "row 1 already has changed_at")
	bad(t, `track_changes("l", { { id = 1 }, { } }, { key = "id" })`, "row 2 has no id")
	bad(t, `track_changes("l", { { f = print } })`, "row 1 holds a function")
	bad(t, `track_changes("l", {}) track_changes("l", {})`, "called twice in one load")
}

// `props`: JSON objects merged in order (objects to tables, arrays from 1,
// integers stay integers, null is nil), then `key=value` arguments; and
// json_decode, which reads JSON text the same way.
@(test)
test_props :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
assert(props.title == "From set", props.title)
assert(math.type(props.count) == "integer" and props.count == 3)
assert(props.ratio == 0.5 and props.yes == true and props.no == false and props.none == nil)
assert(#props.list == 3 and props.list[1] == 1 and props.list[3].k == "v")
assert(props.nested.inner.deep == "x" and props.nested.empty ~= nil)
assert(props.base == "kept" and props.over == "second")
assert(math.type(props.size) == "integer" and props.size == 40 and props.zip == "007" and props.big == 2e3)
assert(arg.title == "From set" and arg.size == "40" and arg[1] == "pos")
-- json_decode reads JSON the same way; invalid JSON is a Lua error
local j = json_decode('{"color": {"brand": "#0ea5e9"}, "space": [4, 8.5], "none": null}')
assert(j.color.brand == "#0ea5e9" and math.type(j.space[1]) == "integer" and j.space[2] == 8.5 and j.none == nil)
assert(json_decode("[]") ~= nil and json_decode("3") == 3)
local ok, msg = pcall(json_decode, '{"a": ')
assert(not ok and msg:find("json_decode: invalid JSON", 1, true), msg)
video { width = 10, height = 10, fps = 30, duration = 1 }
`)
	props := []string {
		`{"title": "From file", "base": "kept", "over": "first", "count": 3, "ratio": 0.5, "yes": true, "no": false, "none": null,
		  "list": [1, 2, {"k": "v"}], "nested": {"inner": {"deep": "x"}, "empty": {}}}`,
		`{"over": "second"}`,
	}
	ok := load(&f.script, f.path, {"title=From set", "size=40", "zip=007", "big=2e3", "pos"}, &f.media, &f.shared, props)
	testing.expectf(t, ok == nil, "load failed: %s", error_message(f.script.failure, context.temp_allocator))

	// Not an object, or not JSON: the load fails naming props.
	bad: Script
	defer unload(&bad)
	testing.expect_value(t, load(&bad, f.path, nil, &f.media, &f.shared, {`[1, 2]`}), Error.Props_Not_Object)
	testing.expect_value(t, error_message(bad.failure, context.temp_allocator), `props: the JSON must be an object, e.g. {"title": "Hello"}`)
	testing.expect_value(t, load(&bad, f.path, nil, &f.media, &f.shared, {`{"a": `}), Error.Props_Json)
}

@(test)
test_scalar_value :: proc(t: ^testing.T) {
	testing.expect_value(t, scalar_value("42").(json.Integer), 42)
	testing.expect_value(t, scalar_value("-7").(json.Integer), -7)
	testing.expect_value(t, scalar_value("1.5").(json.Float), 1.5)
	testing.expect_value(t, scalar_value("2e3").(json.Float), 2000)
	testing.expect_value(t, scalar_value("0").(json.Integer), 0)
	for s in ([]string{"", "007", "1_000", "0x10", "1.", ".5", "1e", "inf", "nan", "12 ", "-", "#ff0000", "3 apples"}) {
		str, is_string := scalar_value(s).(json.String)
		testing.expectf(t, is_string && str == s, "%q should stay a string", s)
	}
}

// lottie{} / lottie(f, ...) and lottie_info: a red square moving 20 units
// over a 1 s animation at 10 fps, drawn by the scene's clock and a
// sequence's.
@(test)
test_lottie_api :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local ANIM = [[{"v": "5.7.0", "fr": 10, "ip": 0, "op": 10, "w": 40, "h": 20, "markers": [{"cm": "mid", "tm": 5, "dr": 0}],
  "layers": [{"ty": 1, "ind": 1, "ip": 0, "op": 10, "sc": "#ff0000", "sw": 20, "sh": 20,
    "ks": {"p": {"a": 1, "k": [{"t": 0, "s": [0, 0]}, {"t": 10, "s": [20, 0]}]}}},
   {"ty": 5, "nm": "Title", "ind": 2, "ip": 0, "op": 10, "ks": {"p": {"a": 0, "k": [100, 100]}},
    "t": {"d": {"k": [{"t": 0, "s": {"t": "x", "s": 10, "fc": [0, 0, 0], "lh": 12}}]}, "a": []}}]}]]
video { width = 40, height = 40, fps = 10, background = "#ffffff" }
scene { "Intro", duration = 1, render = function(f) end }
scene { "Main", duration = 1, render = function(f)
  local info = lottie_info { data = ANIM }
  assert(info.width == 40 and info.fps == 10 and info.frames == 10 and info.duration == 1)
  assert(#info.markers == 1 and info.markers[1].name == "mid" and info.markers[1].time == 0.5)
  assert(lottie_info("missing.json") == nil)
  lottie { data = ANIM, overrides = { ["Title"] = { text = "Hello" } } }
  sequence(f, 0.5, nil, function(g) lottie(g, { data = ANIM, y = 20, loop = false }) end)
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	// Video frame 17: the scene's frame 7 (square at x = 14), the
	// sequence's frame 2 (x = 4).
	px := fixture_frame(t, &f, 17)
	at :: proc(px: []u8, x, y: int) -> [4]u8 {
		i := (y * 40 + x) * 4
		return {px[i], px[i + 1], px[i + 2], px[i + 3]}
	}
	testing.expect_value(t, at(px, 12, 10), [4]u8{255, 255, 255, 255})
	testing.expect_value(t, at(px, 16, 10), [4]u8{255, 0, 0, 255})
	testing.expect_value(t, at(px, 2, 30), [4]u8{255, 255, 255, 255})
	testing.expect_value(t, at(px, 6, 30), [4]u8{255, 0, 0, 255})
	// Only the expected miss is reported.
	for d in f.r.ctx.diagnostics {
		testing.expectf(t, d.severity < .Error || om.diagnostic_key(d, context.temp_allocator) == "missing_media:missing.json", "unexpected: %s", om.diagnostic_message(d, context.temp_allocator))
	}
}

// A multipass program from Lua: Common, a pass from a file beside the
// script, buffer channels (itself: the previous frame) and a group channel;
// a channel naming a missing buffer is an error at the channel's use.
@(test)
test_shader_multipass_api :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 20, height = 10, fps = 10, duration = 2, background = "#000", render = function(f)
  shader(f, { x = 0, y = 0, w = 20, h = 10, shadertoy = {
    common = "#define STEP 0.1",
    buffer_a = { source = "void mainImage(out vec4 o, in vec2 p) { vec2 uv = p / iResolution.xy; o = texture(iChannel0, uv) + vec4(STEP, 0.0, 0.0, 0.0) + texture(iChannel1, uv).a * vec4(0.0, 0.0, 1.0, 0.0); }",
      channels = { "buffer_a", function() rect { x = 10, y = 0, w = 10, h = 10, fill = "#fff" } end } },
    image = { src = "image.glsl", channels = { "buffer_a" } } } })
  shader(f, { x = 0, y = 0, w = 1, h = 1, shadertoy = {
    image = { source = "void mainImage(out vec4 o, in vec2 p) {\n  o = texture(iChannel2, p);\n}", channels = { [3] = "buffer_c" } } } })
end }
`)
	image_path, _ := filepath.join({f.dir, "image.glsl"}, context.temp_allocator)
	image := "void mainImage(out vec4 o, in vec2 p) { o = texture(iChannel0, p / iResolution.xy); }"
	testing.expect(t, os.write_entire_file(image_path, transmute([]u8)image) == nil)
	if !fixture_load(t, &f) {
		return
	}
	// Frame 3 (a seek: frames 0..2 run first): four steps of 0.1 in red;
	// blue where the group's square is.
	px := fixture_frame(t, &f, 3)
	testing.expect_value(t, px[(5 * 20 + 2) * 4 + 0], u8(102))
	testing.expect_value(t, px[(5 * 20 + 2) * 4 + 2], u8(0))
	testing.expect_value(t, px[(5 * 20 + 15) * 4 + 2], u8(255))
	bad := false
	for d in f.r.ctx.diagnostics {
		if d.severity == .Error && om.diagnostic_message(d, context.temp_allocator) == "shader <inline>: Image:2:15: iChannel2 reads Buffer C, which the program does not have" {
			bad = true
		} else {
			testing.expectf(t, d.severity < .Error, "unexpected: %s", om.diagnostic_message(d, context.temp_allocator))
		}
	}
	testing.expect(t, bad)
}

// The passes form: an SkSL pass reading an earlier one, an SkSL pass
// reading its own last frame (a seek runs the frames before; the output is
// read, so the box shows its buffer), SkSL feeding a GLSL pass by sampler
// name, and a reference to a pass the program lacks (an error at the
// channel's use) or an output it lacks.
@(test)
test_shader_passes_api :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local HALF = "half4 main(float2 p) { return half4(0.25, 0.0, 0.0, 1.0); }"
local DOUBLE = "uniform shader uIn;\nhalf4 main(float2 p) { return uIn.eval(p) * 2.0; }"
local ACC = "uniform shader uLast;\nuniform float uStep;\nhalf4 main(float2 p) { return uLast.eval(p) + half4(uStep, 0.0, 0.0, 0.0) + half4(0.0, 0.0, 0.0, 0.1); }"
local LEFT = "uniform float3 iResolution;\nhalf4 main(float2 p) { return p.x < iResolution.x * 0.5 ? half4(0.0, 1.0, 0.0, 1.0) : half4(0.0, 0.0, 0.0, 1.0); }"
video { width = 20, height = 40, fps = 10, duration = 2, background = "#000", render = function(f)
  shader(f, { x = 0, y = 0, w = 20, h = 10, passes = {
    { name = "half", sksl = HALF },
    { name = "double", sksl = DOUBLE, inputs = { uIn = "half" } } } })
  shader(f, { x = 0, y = 10, w = 20, h = 10, uniforms = { uStep = 0.1 }, passes = {
    { name = "acc", sksl = ACC, inputs = { uLast = { previous = "acc" } } } } })
  shader(f, { x = 0, y = 20, w = 20, h = 10, output = "show", passes = {
    { name = "left", sksl = LEFT },
    { name = "show", src = "show.frag", inputs = { uSrc = "left" } } } })
  shader(f, { x = 0, y = 30, w = 1, h = 1, passes = {
    { name = "a", sksl = DOUBLE, inputs = { uIn = { previous = "nope" } } } } })
  shader(f, { x = 0, y = 30, w = 1, h = 1, output = "nope", passes = { { name = "a", sksl = HALF } } })
end }
`)
	frag_path, _ := filepath.join({f.dir, "show.frag"}, context.temp_allocator)
	frag := "#version 300 es\nprecision highp float;\nlayout(location = 0) in vec2 uv;\nlayout(location = 0) out vec4 color;\nuniform sampler2D uSrc;\nvoid main() { color = texture(uSrc, uv); }\n"
	testing.expect(t, os.write_entire_file(frag_path, transmute([]u8)frag) == nil)
	if !fixture_load(t, &f) {
		return
	}
	at :: proc(px: []u8, x, y: int) -> [4]u8 {
		i := (y * 20 + x) * 4
		return {px[i], px[i + 1], px[i + 2], px[i + 3]}
	}
	// Frame 3, a seek: frames 0..2 run first, so the accumulator has
	// four steps of 0.1 in red.
	px := fixture_frame(t, &f, 3)
	testing.expect_value(t, at(px, 10, 5), [4]u8{128, 0, 0, 255})
	testing.expect_value(t, at(px, 10, 15), [4]u8{102, 0, 0, 255})
	testing.expect_value(t, at(px, 2, 25), [4]u8{0, 255, 0, 255})
	testing.expect_value(t, at(px, 17, 25), [4]u8{0, 0, 0, 255})
	no_pass, no_output := false, false
	for d in f.r.ctx.diagnostics {
		msg := om.diagnostic_message(d, context.temp_allocator)
		switch msg {
		case "shader <inline>: a:2:31: uIn reads nope, which the program does not have":
			no_pass = true
		case `invalid shader output "nope" (want a)`:
			no_output = true
		case:
			testing.expectf(t, d.severity < .Error, "unexpected: %s", msg)
		}
	}
	testing.expect(t, no_pass && no_output)
}

// captions_load (text and word lists) and caption_pages at load,
// caption_words while rendering.
@(test)
test_captions_api :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
assert(captions_load("a.vtt", "WEBVTT\n\n00:00.000 --> 00:01.000\none <00:00.200>two three\n") == 3)
assert(captions_load("w", { { text = "x", start = 0, stop = 0.5 }, { text = "y", start = 0.5, stop = 1 } }) == 2)
local pages = caption_pages("w", { max_words = 1 })
assert(#pages == 2 and pages[2].text == "y" and pages[2].start == 0.5 and pages[2].words[1].stop == 1)
assert(caption_pages("a.vtt")[1].text == "one two three")
video { width = 40, height = 40, fps = 10, duration = 2, render = function(f)
  local ws = caption_words(0.5, "a.vtt")
  assert(#ws == 3 and ws.page == 1 and ws.time == 0.5)
  assert(ws[1].text == "one" and math.abs(ws[1].stop - 0.2) < 1e-6 and ws[1].progress == 1 and not ws[1].active)
  assert(ws[2].active and math.abs(ws[2].progress - 0.75) < 1e-3 and ws[3].progress == 0)
  assert(caption_words(1.5, "a.vtt") == nil)
  assert(caption_words(1.1, "a.vtt", { hold = 0.2 }) ~= nil)
  captions(f, { src = "w", x = 0, y = 20, w = 40, size = 10, highlight = "box" })
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	fixture_frame(t, &f, 3)
	for d in f.r.ctx.diagnostics {
		testing.expectf(t, d.severity < .Error, "unexpected: %s", om.diagnostic_message(d, context.temp_allocator))
	}
}

// The calls that set the video up (scenes, tracks, cues, media) raise a Lua
// error while rendering instead of changing what the render reads.
@(test)
test_load_only_while_rendering :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 40, height = 40, fps = 10 }
scene { "S", duration = 1, render = function(f)
  local calls = {
    video = function() video { width = 80, height = 80, fps = 30 } end,
    scene = function() scene { "A", duration = 1 } end,
    cue = function() cue("x", 0.5) end,
    physics = function() physics { duration = 1, bodies = {} } end,
    physics3d = function() physics3d { duration = 1, bodies = {} } end,
    audio_add = function() audio_add("n", { { 0, 0 } }) end,
    captions_load = function() captions_load("c", { { text = "a", start = 0, stop = 1 } }) end,
    say = function() say("a", "hi") end,
  }
  for name, call in pairs(calls) do
    local ok, err = pcall(call)
    assert(not ok and err:find(name .. "() works at load, not while rendering a frame", 1, true), name)
    assert(err:find("^video%.lua:%d+: "), err) -- the script's line, not std.lua's
  end
  rect { x = 0, y = 0, width = 40, height = 40, fill = "#fff" }
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	fixture_frame(t, &f, 3)
	// The render ran to its rect: no Lua error, no empty frame.
	for d in f.r.ctx.diagnostics {
		testing.expectf(t, false, "unexpected: %s", om.diagnostic_message(d, context.temp_allocator))
	}
	testing.expect_value(t, len(f.script.scenes), 1)
	testing.expect_value(t, len(f.script.cues), 0)
	testing.expect_value(t, f.script.video.width, 40)
	testing.expect(t, "n" not_in f.media.audio && "c" not_in f.media.captions)
}

// Script lines are named from the script's folder, cleaned, however the
// script's path is spelled: a scene made in a required file, a cue in a
// dofile'd one, and the files' own source names.
@(test)
test_source_names :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "onimite_script_test_*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	scenes, _ := filepath.join({dir, "scenes"}, context.temp_allocator)
	testing.expect(t, os.make_directory(scenes) == nil)
	files := [?][2]string {
		{"video.lua", `video { width = 40, height = 40, fps = 10 }
require("scenes.a")
local b = dofile("scenes/../scenes/b.lua")
assert(b.source == "@scenes/b.lua", b.source)
`},
		{"scenes/a.lua", `scene { "A", duration = 1 }`},
		{"scenes/b.lua", `cue("b", 0.5)
return { source = debug.getinfo(1, "S").source }`},
	}
	for f in files {
		path, _ := filepath.join({dir, f[0]}, context.temp_allocator)
		testing.expect(t, os.write_entire_file(path, transmute([]u8)f[1]) == nil)
	}
	for spelled in ([?]string{"video.lua", "scenes/../video.lua", "./scenes/./../video.lua"}) {
		path := fmt.tprintf("%s/%s", dir, spelled)
		s: Script
		defer unload(&s)
		testing.expectf(t, load(&s, path) == nil, "load %s failed: %s", spelled, error_message(s.failure, context.temp_allocator))
		testing.expect_value(t, len(s.scenes), 1)
		testing.expect_value(t, len(s.cues), 1)
		if len(s.scenes) == 1 && len(s.cues) == 1 {
			testing.expect_value(t, s.scenes[0].source, "scenes/a.lua:1")
			testing.expect_value(t, s.cues[0].at, "scenes/b.lua:1")
		}
	}
}

// The SVG 1.1 filter primitives from Lua: a dilated square grows, a
// component transfer zeroes red, turbulence fills its region, lighting
// lights a flat surface fully, and every primitive parses without errors.
@(test)
test_filter_primitives :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 80, height = 40, fps = 10, background = "#000000" }
scene { "Main", duration = 1, render = function(f)
  local user = function(x, y, w, h) return { x = x, y = y, w = w, h = h, units = "userSpaceOnUse" } end
  group({ filter = { { "morphology", operator = "dilate", radius = 2 }, region = user(0, 0, 20, 20) } }, function()
    rect { x = 8, y = 8, w = 4, h = 4, fill = "#ffffff" }
  end)
  group({ filter = { { "component_transfer", r = { type = "linear", slope = 0 }, g = { type = "table", values = {0, 1} } },
                     region = user(20, 0, 20, 20) } }, function()
    rect { x = 20, y = 0, w = 20, h = 20, fill = "#ffff00" }
  end)
  group({ filter = { { "turbulence", type = "fractalNoise", base_frequency = 0.1, octaves = 2, seed = 3 },
                     region = user(40, 0, 20, 20) } }, function()
    rect { x = 41, y = 1, w = 1, h = 1, fill = "#ffffff" }
  end)
  group({ filter = { { "diffuse_lighting", color = "#ffffff", light = { "distant", elevation = 90 } },
                     region = user(60, 0, 20, 20) } }, function()
    rect { x = 61, y = 1, w = 1, h = 1, fill = "#ffffff" }
  end)
  group({ filter = {
    { "turbulence", base_frequency = 0.2, result = "n" },
    { "displacement_map", input = "SourceGraphic", input2 = "n", scale = 4, x_channel = "R", y_channel = "G", result = "d" },
    { "convolve_matrix", kernel = {0, -1, 0, -1, 5, -1, 0, -1, 0}, edge = "wrap" },
    { "specular_lighting", surface_scale = 2, exponent = 8, light = { "spot", x = 10, y = 30, z = 40, points_at = {10, 30, 0}, cone = 30 } },
    { "tile", subregion = {0, 20, 40, 20} },
    { "image", src = "missing.png" },
    region = user(0, 20, 40, 20) } }, function()
    rect { x = 5, y = 25, w = 10, h = 10, fill = "#ff0000" }
  end)
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	px := fixture_frame(t, &f, 0)
	at :: proc(px: []u8, x, y: int) -> [4]u8 {
		i := (y * 80 + x) * 4
		return {px[i], px[i + 1], px[i + 2], px[i + 3]}
	}
	// Dilated by 2: (6, 6) .. (13, 13) white, (5, 10) black.
	testing.expect_value(t, at(px, 6, 10), [4]u8{255, 255, 255, 255})
	testing.expect_value(t, at(px, 13, 13), [4]u8{255, 255, 255, 255})
	testing.expect_value(t, at(px, 5, 10), [4]u8{0, 0, 0, 255})
	// Red to 0, green through an identity table.
	testing.expect_value(t, at(px, 30, 10), [4]u8{0, 255, 0, 255})
	// Noise everywhere in its region, varying.
	a, b := at(px, 45, 5), at(px, 55, 15)
	testing.expect(t, a != b && a != [4]u8{0, 0, 0, 255})
	// Lit from straight above: full white.
	testing.expect_value(t, at(px, 70, 10), [4]u8{255, 255, 255, 255})
	for d in f.r.ctx.diagnostics {
		testing.expectf(t, d.severity < .Error || om.diagnostic_key(d, context.temp_allocator) == "missing_media:missing.png", "unexpected: %s", om.diagnostic_message(d, context.temp_allocator))
	}
}

// Misspelled options and globals are reported: unused fields with the
// closest field read, a forgotten stop on animate's last key, undefined
// globals as errors; `require` returns the module only.
@(test)
test_script_checks :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local parts = { require("mod") }
assert(#parts == 1 and parts[1] == 7)
local ok, err = pcall(function() return eas_out end)
assert(not ok and err:find("undefined global 'eas_out' %(did you mean 'ease_out'%?%)"), err)
assert(rawget(_G, "not_set") == nil)
stagger(2, 0.1, { n = 3, form = "center" })
animate(1, { { 0, 0.5, 0, 1 }, { 0.6, nil, 1, 0, ease_in } })
animate(1, { { 0, nil, 0, 1, spring { stiffness = 200, damping = 20 } } })
video { width = 100, height = 90, fps = 30, backgroud = "#000",
  audio = { { "a.wav", gain = -6 } } }
scene { "A", duraton = 1, duration = 1 }
`)
	mod, _ := filepath.join({f.dir, "mod.lua"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(mod, transmute([]u8)string("return 7")) == nil)
	if !fixture_load(t, &f) {
		return
	}
	want := [?]string {
		"video.lua:7: `stagger.form` is not used (did you mean `from`?)",
		"video.lua:8: animate's last key has no stop, so it jumps to its `to` at 0.6s (give it a stop; stop = start for a jump)",
		"video.lua:10: `audio track.gain` is not used (did you mean `gain_db`?)",
		"video.lua:10: `video.backgroud` is not used (did you mean `background`?)",
		"video.lua:12: `scene.duraton` is not used (did you mean `duration`?)",
	}
	testing.expect_value(t, len(f.script.load_problems), len(want))
	for d, i in f.script.load_problems {
		if i < len(want) {
			testing.expect_value(t, om.diagnostic_message(d, context.temp_allocator), want[i])
		}
	}
}

// Option tables nested in a checked one are checked too: a track's ducking
// and start time, the limiter, a scene's overlap and duration, caption
// words at load; a filter's shadow, list, region and its primitives'
// light, transfer and subregion tables while rendering.
@(test)
test_nested_option_checks :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
captions_load("w", { { text = "x", start = 0, stpo = 0.5 } })
video { width = 40, height = 40, fps = 10, limiter = { ceiling = -1 },
  audio = { { "a.wav", ducked = { dept_db = -9 }, start = { seconds = 1, frmes = 2 } } } }
scene { "A", duration = { frames = 10, secs = 1 }, overlap = { previous = 0.5, nxt = 0 }, render = function(f)
  group({ shadow = { dx = 1, blurr = 2 }, srgb = true,
    filter = { { "diffuse_lighting", light = { "distant", elevaton = 90 } },
      { "component_transfer", r = { type = "linear", slop = 0 }, subregion = { x = 0, y = 0, w = 10, hh = 10 } },
      region = { x = 0, y = 0, w = 40, h = 40, unit = "user" }, srgbb = true } }, function()
    rect { x = 0, y = 0, w = 40, h = 40, fill = "#fff" }
  end)
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	want := [?]string {
		"video.lua:2: `captions_load word.stpo` is not used (did you mean `stop`?)",
		"video.lua:3: `time.frmes` is not used (did you mean `frames`?)",
		"video.lua:3: `ducked.dept_db` is not used (did you mean `depth_db`?)",
		"video.lua:3: `limiter.ceiling` is not used (did you mean `ceiling_db`?)",
		"video.lua:5: `duration.secs` is not used",
		"video.lua:5: `overlap.nxt` is not used (did you mean `next`?)",
	}
	testing.expect_value(t, len(f.script.load_problems), len(want))
	for d, i in f.script.load_problems {
		got := om.diagnostic_message(d, context.temp_allocator)
		testing.expectf(t, i < len(want) && got == want[i], "load problem %d: %s", i, got)
	}
	fixture_frame(t, &f, 0)
	frame_want := [?]string {
		"video.lua:6: `shadow.blurr` is not used (did you mean `blur`?)",
		"video.lua:6: `filter.srgbb` is not used (did you mean `srgb`?)",
		"video.lua:6: `region.unit` is not used (did you mean `units`?)",
		"video.lua:6: `light.elevaton` is not used (did you mean `elevation`?)",
		"video.lua:6: `transfer.slop` is not used (did you mean `slope`?)",
		"video.lua:6: `subregion.hh` is not used (did you mean `h`?)",
	}
	got := make([dynamic]string, context.temp_allocator)
	for d in f.r.ctx.diagnostics {
		append(&got, om.diagnostic_message(d, context.temp_allocator))
	}
	for w in frame_want {
		testing.expectf(t, slice.contains(got[:], w), "missing %q in %v", w, got[:])
	}
}

// say() for a line that can't be synthesized (an unknown voice: no engine,
// no download): a silent placeholder with estimated times and a
// `tts_unavailable` warning, the script still loads. Its clip and its
// captions (a cue per sentence) are in the media; a track playing it with
// no bus goes on the voice bus; say_cue names a word's video time.
@(test)
test_say_unavailable :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local AT = 1.5
local O = { voice = "nobody", seed = 2 }
local line = say("intro", "The keeper climbed the stairs. Then the lamp went dark!", O)
assert(line.ready == false and line.name == "intro" and line.voice == "nobody" and line.seed == 2)
assert(#line.words == 10 and #line.chunks == 2, #line.words .. " words")
assert(line.words[1].text == "The" and line.words[1].estimated and line.words[10].chunk == 2)
assert(line.chunks[2].first == 6 and line.chunks[2].count == 5, line.chunks[2].first)
assert(say("intro", "The keeper climbed the stairs. Then the lamp went dark!", O).duration == line.duration)
assert(not pcall(say, "intro", "Something else.", O))
local LAMP = say_cue(line, AT, "lamp")
assert(math.abs(LAMP - (AT + line.words[8].start)) < 1e-9)
local THE2 = say_cue(line, AT, "the", { nth = 3, name = "the_lamp" })
assert(THE2 == AT + line.words[7].start)
assert(not pcall(say_cue, line, AT, "the", { nth = 4 }))
local pages = caption_pages("intro")
assert(#pages == 2 and pages[2].words[1].text == "Then", #pages)
local shifted = caption_pages("intro", { start = AT })
assert(math.abs(shifted[1].start - (AT + pages[1].start)) < 1e-6)
video { width = 100, height = 100, fps = 30, duration = { audio = "intro" }, buses = { speech = { kind = "voice" } },
  audio = { { "intro", start = AT } } }
`)
	if !fixture_load(t, &f) {
		return
	}

	testing.expect_value(t, len(f.script.load_problems), 1)
	if len(f.script.load_problems) == 1 {
		testing.expect_value(t, f.script.load_problems[0].code, om.Diagnostic_Code.Tts_Unavailable)
		testing.expect_value(t, f.script.load_problems[0].a, "intro")
	}
	testing.expect(t, "intro" in f.media.audio)
	cap := &f.media.captions["intro"]
	testing.expect_value(t, om.caption_count(cap), 10)
	testing.expect(t, cap.segmented)
	testing.expect_value(t, cap.cues[5], 1)
	testing.expect_value(t, om.caption_word(cap, 5), "Then")
	testing.expect_value(t, f.script.video.audio[0].bus, "speech")
	testing.expect(t, !f.script.video.audio[0].voice)

	l, have := said_line(&f.script, "intro")
	testing.expect(t, have && !l.ready && len(l.words) == 10)
}

// A line's captions: its words with their times, a cue per sentence, even
// inside one chunk.
@(test)
test_line_captions :: proc(t: ^testing.T) {
	two := speech.Line {
		words  = {{0, 0.2, 3, 0, false}, {0.2, 0.4, 6, 0, false}, {0.7, 0.9, 11, 0, false}},
		chunks = {{0, 0.9, 26, 0, 3}},
		text   = transmute([]u8)string("OnetwoThreeOne two. Three!"),
	}
	c1 := line_captions(two)
	defer om.captions_destroy(&c1)
	testing.expect_value(t, c1.cues[0], 0)
	testing.expect_value(t, c1.cues[1], 0)
	testing.expect_value(t, c1.cues[2], 1)

	l := speech.placeholder("One two. Three!")
	defer speech.line_destroy(&l)
	l.words[2].start, l.words[2].stop = 1.25, 1.5
	c := line_captions(l)
	defer om.captions_destroy(&c)
	testing.expect_value(t, om.caption_count(&c), 3)
	testing.expect_value(t, om.caption_word(&c, 2), "Three")
	testing.expect_value(t, c.starts[2], 1250)
	testing.expect_value(t, c.stops[2], 1500)
	testing.expect_value(t, c.cues[1], 0)
	testing.expect_value(t, c.cues[2], 1)
	testing.expect(t, c.segmented)
}

// view3d{} in three.js's names: the tables become the node's camera,
// lights, meshes (geometry parameters in constructor order, least counts)
// and materials; misspelled or misplaced keys warn in every nested table,
// unknown types are invalid values and leave their entry out; the frame
// draws the lit red box.
@(test)
test_view3d_api :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 64, height = 48, fps = 10, background = "#000000" }
scene { "A", duration = 1, render = function(f)
  view3d {
    tone_mapping = "agx",
    tone_mapping_exposure = 1.2,
    fog = { type = "FogExp2", color = "#102030", density = 0.05 },
    camera = { position = { 0, 0, 4 }, fov = 45, fvo = 1 },
    lights = {
      { type = "AmbientLight", intensity = 0.5, ground_color = "#fff" },
      { type = "DirectionalLight", color = 0xffffff, intensity = 3, position = { 1, 2, 3 }, cast_shadow = true,
        shadow = { map_size = 256, baias = 0 } },
      { type = "SpotLight", color = "#fff", intensity = 2, position = { 0, 3, 2 }, angle = 0.5, penumbra = 0.2, cast_shadow = true },
      { type = "RectAreaLight", color = "#fff" },
    },
    meshes = {
      { geometry = { type = "BoxGeometry", width = 2, height = 1.5, width_segments = 0 },
        material = { color = "#ff0000", roughness = 0.5, metalnes = 1 }, rotation = { 0.1, 0.2, 0 }, scale = 1.5, cast_shdow = true },
      { geometry = { type = "SphereGeometry", radius = 0.5, radial = 3 }, position = { 1, 0, 0 },
        material = { type = "MeshBasicMaterial", color = "#00ff00", roughness = 1 },
        instances = { { position = { -0.5, 0, 0 }, scale = 0.8, color = "#ffff00" } } },
      { geometry = { type = "LineGeometry", points = { { -1, -1, 0 }, { 1, 1, 0 } }, closed = true },
        material = { linewidth = 0.04, size_attenuation = false } },
      { geometry = { type = "PointsGeometry", points = { 0, 0, 0, 0.5, 0.5, 0 } },
        material = { size = 0.08, color = "#00ffff" } },
      { geometry = { type = "Cube" } },
    },
    models = { { src = "duck.glb", animaton = "Walk" } },
  }
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	px := fixture_frame(t, &f, 0)

	v: om.View3d
	for n in f.r.ctx.tree.nodes {
		if node, ok := n.kind.(om.View3d); ok {
			v = node
		}
	}
	testing.expect_value(t, v.w, 64)
	testing.expect_value(t, v.camera.fov, 45)
	testing.expect_value(t, v.tone_mapping, o3d.Tone_Mapping.AgX)
	testing.expect_value(t, v.tone_mapping_exposure, 1.2)
	testing.expect_value(t, v.fog.kind, o3d.Fog_Kind.Exp2)
	testing.expect_value(t, v.fog.density, 0.05)
	testing.expect_value(t, len(v.lights), 3)
	testing.expect_value(t, len(v.meshes), 4)
	if len(v.lights) == 3 && len(v.meshes) == 4 {
		testing.expect_value(t, v.lights[1].color, [3]f32{1, 1, 1})
		testing.expect(t, v.lights[1].cast_shadow && v.lights[1].shadow.map_size == 256)
		testing.expect_value(t, v.lights[0].decay, 2)
		testing.expect_value(t, v.lights[2].kind, o3d.Light_Kind.Spot)
		testing.expect_value(t, v.lights[2].angle, 0.5)
		testing.expect_value(t, v.lights[2].penumbra, 0.2)
		testing.expect(t, v.lights[2].cast_shadow)
		box := v.meshes[0]
		testing.expect_value(t, box.geometry.kind, .Box)
		testing.expect_value(t, box.geometry.params, [7]f32{2, 1.5, 1, 1, 1, 1, 0})
		testing.expect_value(t, box.scale, [3]f32{1.5, 1.5, 1.5})
		testing.expect_value(t, box.material.color, [3]f32{1, 0, 0})
		testing.expect_value(t, box.material.flags, o3d.Material_Flags{})
		testing.expect_value(t, v.meshes[1].material.flags, o3d.Material_Flags{.Basic})
		testing.expect_value(t, len(v.meshes[1].instances), 1)
		if len(v.meshes[1].instances) == 1 {
			testing.expect(t, v.meshes[1].instances[0].has_color)
			testing.expect_value(t, v.meshes[1].instances[0].color, [3]f32{1, 1, 0})
		}
		testing.expect_value(t, v.meshes[2].path_kind, om.Path_Kind.Polyline)
		testing.expect(t, v.meshes[2].path_closed)
		testing.expect_value(t, len(v.meshes[2].points), 2)
		testing.expect_value(t, v.meshes[2].material.mode, o3d.Draw_Mode.Lines)
		testing.expect_value(t, v.meshes[2].material.flags, o3d.Material_Flags{.Basic, .No_Size_Attenuation})
		testing.expect_value(t, v.meshes[3].path_kind, om.Path_Kind.Points)
		testing.expect_value(t, len(v.meshes[3].points), 2)
		testing.expect_value(t, v.meshes[3].material.mode, o3d.Draw_Mode.Points)
	}
	want := [?]string {
		"video.lua:4: `camera.fvo` is not used (did you mean `fov`?)",
		"video.lua:4: `light.ground_color` is not used",
		"video.lua:4: `shadow.baias` is not used (did you mean `bias`?)",
		`invalid light type "RectAreaLight" (want AmbientLight, HemisphereLight, DirectionalLight, PointLight or SpotLight)`,
		"video.lua:4: `material.metalnes` is not used (did you mean `metalness`?)",
		"video.lua:4: `mesh.cast_shdow` is not used (did you mean `cast_shadow`?)",
		"video.lua:4: `geometry.radial` is not used (did you mean `radius`?)",
		"video.lua:4: `material.roughness` is not used",
		`invalid geometry type "Cube" (want BoxGeometry, SphereGeometry, PlaneGeometry, CylinderGeometry, TorusGeometry, CapsuleGeometry, RoundedBoxGeometry, CircleGeometry, RingGeometry, LatheGeometry, TubeGeometry, ShapeGeometry, ExtrudeGeometry, LineGeometry, LineSegmentsGeometry or PointsGeometry)`,
		"video.lua:4: `model.animaton` is not used (did you mean `animation`?)",
		`no model "duck.glb" in the media`,
	}
	got := make([dynamic]string, context.temp_allocator)
	for d in f.r.ctx.diagnostics {
		append(&got, om.diagnostic_message(d, context.temp_allocator))
	}
	testing.expectf(t, len(got) == len(want), "diagnostics: %v", got[:])
	for w in want {
		testing.expectf(t, slice.contains(got[:], w), "missing %q in %v", w, got[:])
	}
	mid := px[(24 * 64 + 32) * 4:][:4]
	testing.expectf(t, mid[0] > 150 && mid[0] > mid[1], "the box: %v", mid)
}

// MeshPhysicalMaterial: the standard fields plus its layers, in three.js's
// defaults (white sheen and attenuation colours) and its sheen scaled in
// linear light; the layers are not used on a MeshStandardMaterial.
@(test)
test_view3d_physical_material :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 64, height = 48, fps = 10 }
scene { "A", duration = 1, render = function(f)
  view3d {
    camera = { position = { 0, 0, 4 } },
    meshes = {
      { geometry = { type = "SphereGeometry" },
        material = { type = "MeshPhysicalMaterial", color = "#ffffff", roughness = 0.2, ior = 1.33, clearcoat = 1,
          clearcoat_roughness = 0.1, sheen = 0.5, sheen_roughness = 0.3, transmission = 1, thickness = 0.5,
          attenuation_distance = 2, clearcoat_map = "coat.png" } },
      { geometry = { type = "SphereGeometry" }, material = { type = "MeshPhysicalMaterial" } },
      { geometry = { type = "BoxGeometry" }, material = { transmission = 1 } },
    },
  }
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	fixture_frame(t, &f, 0)

	v: om.View3d
	for n in f.r.ctx.tree.nodes {
		if node, ok := n.kind.(om.View3d); ok {
			v = node
		}
	}
	testing.expect_value(t, len(v.meshes), 3)
	if len(v.meshes) == 3 {
		m := v.meshes[0].material
		testing.expect_value(t, m.flags, o3d.Material_Flags{})
		testing.expect_value(t, m.roughness, 0.2)
		testing.expect_value(t, m.ior, 1.33)
		testing.expect_value(t, m.clearcoat, 1)
		testing.expect_value(t, m.clearcoat_roughness, 0.1)
		half := o3d.linear_to_srgb(0.5)
		testing.expect_value(t, m.sheen_color, o3d.Vec3{half, half, half})
		testing.expect_value(t, m.sheen_roughness, 0.3)
		testing.expect_value(t, m.transmission, 1)
		testing.expect_value(t, m.thickness, 0.5)
		testing.expect_value(t, m.attenuation_color, o3d.Vec3{1, 1, 1})
		testing.expect_value(t, m.attenuation_distance, 2)
		testing.expect_value(t, v.meshes[0].maps[.Clearcoat], "coat.png")
		d := v.meshes[1].material
		testing.expect_value(t, d.ior, 1.5)
		testing.expect_value(t, d.sheen_color, o3d.Vec3{})
		testing.expect_value(t, d.sheen_roughness, 1)
		testing.expect_value(t, d.transmission, 0)
		testing.expect_value(t, v.meshes[2].material.transmission, 0)
	}
	got := make([dynamic]string, context.temp_allocator)
	for d in f.r.ctx.diagnostics {
		append(&got, om.diagnostic_message(d, context.temp_allocator))
	}
	testing.expectf(t, slice.contains(got[:], "video.lua:4: `material.transmission` is not used"), "diagnostics: %v", got[:])
}

@(test)
test_view3d_shader_material :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 64, height = 48, fps = 10, background = "#000000" }
scene { "A", duration = 1, render = function(f)
  view3d {
    meshes = {
      { geometry = { type = "SphereGeometry", radius = 1 },
        material = {
          params = "vec3 uColor; float uAmount; int uFlag;",
          surface = "vec4 surface(Surface_In s, Params p) { return vec4(p.uColor * p.uAmount * (p.uFlag == 1 ? 1.0 : 0.5), 1.0); }",
          values = { uAmount = 0.5, uColor = "#ff00aa", uFlag = true, uVec = { 1, 2, 3 } },
          transparent = true,
          side = "double",
          roughness = 0.5,
          surfce = "",
        } },
      { geometry = { type = "BoxGeometry" }, material = { type = "ShaderMaterial", fragment_shader = "" } },
    },
    models = {
      { src = "duck.glb", morphs = { Smile = 0.8, [1] = 0.5 }, material = { type = "MeshBasicMaterial", color = "#00ff00", side = "back", metalness = 1 } },
    },
  }
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	fixture_frame(t, &f, 0)

	v: om.View3d
	for n in f.r.ctx.tree.nodes {
		if node, ok := n.kind.(om.View3d); ok {
			v = node
		}
	}
	testing.expect_value(t, len(v.meshes), 2)
	testing.expect_value(t, len(v.models), 1)
	if len(v.meshes) == 2 {
		m := v.meshes[0]
		testing.expect_value(t, m.material.flags, o3d.Material_Flags{.Transparent})
		testing.expect_value(t, m.material.side, o3d.Side.Double)
		sh, has_sh := m.shader.?
		testing.expect(t, has_sh)
		testing.expect_value(t, sh.params, "vec3 uColor; float uAmount; int uFlag;")
		testing.expect_value(t, sh.position, "")
		testing.expect_value(t, len(sh.values), 4)
		if len(sh.values) == 4 {
			testing.expect_value(t, sh.values[0].name, "uAmount")
			testing.expect_value(t, sh.values[0].value[0], 0.5)
			testing.expect_value(t, sh.values[1].name, "uColor")
			testing.expect(t, abs(sh.values[1].value[0] - 1) < 1e-4 && abs(sh.values[1].value[2] - o3d.srgb_to_linear(f32(0xaa) / 255)) < 1e-4)
			testing.expect_value(t, sh.values[2].name, "uFlag")
			testing.expect_value(t, sh.values[2].value[0], 1)
			testing.expect_value(t, sh.values[3].name, "uVec")
			testing.expect_value(t, len(sh.values[3].value), 3)
		}
		_, old := v.meshes[1].shader.?
		testing.expect(t, !old)
	}
	if len(v.models) == 1 {
		over, has_over := v.models[0].material.?
		testing.expect(t, has_over)
		testing.expect_value(t, over.material.flags, o3d.Material_Flags{.Basic})
		testing.expect_value(t, over.material.side, o3d.Side.Back)
		testing.expect_value(t, over.material.color, [3]f32{0, 1, 0})
		testing.expect_value(t, len(v.models[0].morphs), 2)
		if len(v.models[0].morphs) == 2 {
			testing.expect_value(t, v.models[0].morphs[0], o3d.Morph_Weight{index = 0, weight = 0.5})
			testing.expect_value(t, v.models[0].morphs[1], o3d.Morph_Weight{name = "Smile", weight = 0.8})
		}
	}
	want := [?]string {
		"video.lua:4: `material.roughness` is not used",
		"video.lua:4: `material.surfce` is not used (did you mean `surface`?)",
		"video.lua:4: `material.metalness` is not used",
		`invalid material type "ShaderMaterial" (want a custom material, which has no ` + "`type` but `params`, `position`, `surface`, `textures` and `values`; ShaderMaterial is gone)",
		"video.lua:4: `material.fragment_shader` is not used",
		"shader material: `uVec` is not one of its params",
		`no model "duck.glb" in the media`,
	}
	got := make([dynamic]string, context.temp_allocator)
	for d in f.r.ctx.diagnostics {
		append(&got, om.diagnostic_message(d, context.temp_allocator))
	}
	testing.expectf(t, len(got) == len(want), "diagnostics: %v", got[:])
	for w in want {
		testing.expectf(t, slice.contains(got[:], w), "missing %q in %v", w, got[:])
	}
}

// Outlines: path data, text and an SVG element as path handles with their
// bounds; a morph's ends are its outlines; a ring-shaped outline body (a
// hole) rests at its height and collides with all of itself; extruded
// outlines draw, a bevel deeper than the outline's teeth too (the skeleton
// offset closes them up instead of folding).
@(test)
test_outline_api :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local function near(a, b) return math.abs(a - b) < 0.5 end
local SQ = outline { d = "M0 0H100V100H0Z" }
local x, y, w, h = outline_bounds(SQ)
assert(near(x, 0) and near(y, 0) and near(w, 100) and near(h, 100))
-- kept by all of its content: the same commands from the same first point are another outline
assert(outline { d = "M0 0H300V50H0Z" } ~= SQ)
-- an SVG element by id (hidden, as silhouettes are), placed as svg{} would place the file
local S = outline { svg = "mark.svg", id = "s", x = 10, y = 20, w = 200 }
x, y, w, h = outline_bounds(S)
assert(near(x, 50) and near(y, 60) and near(w, 120) and near(h, 120), string.format("%g %g %g %g", x, y, w, h))
local A = outline { "A", font = "Bebas Neue", size = 100, align = "center", baseline = "middle" }
x, y, w, h = outline_bounds(A)
assert(w > 20 and h > 50 and near(x + w / 2, 0), string.format("%g %g %g %g", x, y, w, h))
assert(outline { "A", font = "Bebas Neue", size = 100, align = "center", baseline = "middle" } == A)  -- by content
local M = morph(A, SQ)
assert(morph(A, SQ) == M)
local ax, ay, aw, ah = outline_bounds(morph_at(M, 0))
local bx, by, bw, bh = outline_bounds(morph_at(M, 1))
assert(near(aw, w) and near(ah, h) and near(bw, 100) and near(bh, 100))
-- Booleans of two overlapping squares (0..100 and 50..150 across).
local SQ2 = outline { d = "M50 0H150V100H50Z" }
x, y, w, h = outline_bounds(outline_union(SQ, SQ2))
assert(near(x, 0) and near(w, 150) and near(h, 100))
assert(outline_union({ SQ, SQ2 }) == outline_union(SQ, SQ2))  -- a list or the arguments
x, y, w, h = outline_bounds(outline_subtract(SQ, SQ2))
assert(near(x, 0) and near(w, 50), string.format("%g %g", x, w))
x, y, w, h = outline_bounds(outline_intersect(SQ, SQ2))
assert(near(x, 50) and near(w, 50), string.format("%g %g", x, w))
x, y, w, h = outline_bounds(outline_exclude(SQ, SQ2))
assert(near(x, 0) and near(w, 150))
local pieces = outline_divide(SQ, SQ2)
assert(#pieces == 3)
local both = 0
for _, p in ipairs(pieces) do
  x, y, w, h = outline_bounds(p.outline)
  assert(near(w, 50) and near(h, 100))
  if #p.inside == 2 then both = both + 1; assert(near(x, 50)) end
end
assert(both == 1)
local okb, err = pcall(outline_union)
assert(not okb and err:find("outline_union: expected outlines"), err)
-- A 100 px ring (a 60 px hole) dropped on a floor: rests on its edge, centre 50 px up.
local RING = outline { d = "M-50 -50H50V50H-50Z M-30 -30V30H30V-30Z" }
local sim = physics { duration = 2, gravity = 2000, bodies = {
  { static = true, box = { 1000, 40 }, x = 0, y = 520 },
  { name = "ring", outline = RING, x = 0, y = 300 },
} }
local _, ry = physics_at(sim, "ring", 2)
assert(near(ry, 450), tostring(ry))
COMB = outline { d = "M0 0H5V-10H6V0H7V-10H8V0H9V-10H10V0H15V3H0Z" }  -- 1-wide teeth
video { width = 64, height = 64, fps = 10, duration = 0.1, render = function(f)
  view3d { camera = { position = { 0, 0, 30 } }, meshes = {
    { geometry = { type = "ExtrudeGeometry", shape = A, depth = 10, bevel_enabled = false } },
    { geometry = { type = "ExtrudeGeometry", shape = COMB, depth = 1, bevel_size = 0.6, bevel_offset = -0.6 } },
  } }
end }
`)
	font, _ := filepath.join({f.dir, "BebasNeue-Regular.ttf"}, context.temp_allocator)
	svg, _ := filepath.join({f.dir, "mark.svg"}, context.temp_allocator)
	font_data, ferr := os.read_entire_file("assets/fonts/BebasNeue-Regular.ttf", context.temp_allocator)
	testing.expect(t, ferr == nil)
	testing.expect(t, os.write_entire_file(font, font_data) == nil)
	mark := `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10" width="100" height="100">` +
		`<rect x="0" y="0" width="10" height="10" fill="#f00"/><g id="s" display="none"><path d="M2 2H8V8H2Z"/></g></svg>`
	testing.expect(t, os.write_entire_file(svg, transmute([]u8)mark) == nil)
	testing.expect_value(t, om.media_load_dir(&f.media, f.dir), om.Error.None)
	if !fixture_load(t, &f) {
		return
	}
	testing.expect_value(t, len(f.script.load_problems), 0)
	fixture_frame(t, &f, 0)
	for d in f.r.ctx.diagnostics {
		testing.expectf(t, d.severity == .Info, "%v", d.code)
	}
}

// ShapeGeometry draws from its curves (an exact shape) unless its material
// draws triangles (a wireframe here): a transparent white square covers the
// middle, the background shows outside it.
@(test)
test_view3d_exact_shape :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local SQ = outline { d = "M-1 -1H1V1H-1Z" }
video { width = 64, height = 64, fps = 10, duration = 0.1, background = "#000000", render = function(f)
  view3d { camera = { position = { 0, 0, 5 } }, meshes = {
    { geometry = { type = "ShapeGeometry", shape = SQ }, material = { type = "MeshBasicMaterial", color = "#ffffff", transparent = true } },
    { geometry = { type = "ShapeGeometry", shape = SQ }, position = { 0, 0, -50 }, material = { wireframe = true } },
  } }
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	px := fixture_frame(t, &f, 0)
	testing.expect_value(t, len(f.r.ctx.diagnostics), 0)
	for n in f.r.ctx.tree.nodes {
		if v, ok := n.kind.(om.View3d); ok && len(v.meshes) == 2 {
			testing.expect_value(t, v.meshes[0].outline.kind, om.Outline_Kind.Exact)
			testing.expect_value(t, v.meshes[1].outline.kind, om.Outline_Kind.Shape)
		}
	}
	mid := px[(32 * 64 + 32) * 4:][:4]
	corner := px[(2 * 64 + 2) * 4:][:4]
	testing.expectf(t, mid[0] > 240 && mid[1] > 240 && mid[2] > 240, "the square: %v", mid)
	testing.expectf(t, corner[0] < 10, "outside it: %v", corner)
}

// physics{} bodies of several shapes: a table on two legs rests on its legs
// (each `shapes` entry placed by its x, y, angle in the body's frame).
@(test)
test_physics_shapes :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local sim = shared("table", function()
  return physics { duration = 2, gravity = 2000, bodies = {
    { static = true, box = { 2000, 40 }, x = 500, y = 520 },           -- top at 500
    { name = "table", x = 500, y = 300, shapes = {
      { box = { 200, 20 } },                                             -- the top, about the origin
      { box = { 20, 60 }, x = -90, y = 40 }, { box = { 20, 60 }, x = 90, y = 40 },
      { polygon = { -10, 0, 10, 0, 0, 20 }, x = 0, y = -20, angle = 180 } } },
  } }
end)
local x, y, a = physics_at(sim, "table", 2)
assert(math.abs(y - 430) < 2 and math.abs(a) < 0.5, string.format("rests at %.1f, %.2f°", y, a))
video { width = 32, height = 32, fps = 10, duration = 1 }
`)
	if !fixture_load(t, &f) {
		return
	}
	testing.expect_value(t, len(f.script.load_problems), 0)
}

// physics{} joints start where they are made: a hinge held at zero by its
// limit and a weld keep the angle their body had, both bodies turned, under
// gravity (each body's joint frame lines up with the world at the anchor,
// Box2D 3.2's local frames for 3.1's anchors and reference angle).
@(test)
test_physics_joints_start_at_rest :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local sim = shared("joints", function()
  return physics { duration = 1, gravity = 2000, bodies = {
    { static = true, name = "post", box = { 40, 40 }, x = 300, y = 300, angle = 20 },
    { name = "arm", box = { 160, 20 }, x = 380, y = 300, angle = 50 },
    { static = true, name = "wall", box = { 40, 40 }, x = 700, y = 300, angle = -10 },
    { name = "plate", box = { 120, 30 }, x = 760, y = 300, angle = 45 },
  }, joints = {
    { "hinge", a = "post", b = "arm", at = { 300, 300 }, limit = { 0, 0 } },
    { "weld", a = "wall", b = "plate", at = { 700, 300 } },
  } }
end)
local _, _, arm = physics_at(sim, "arm", 1)
local _, _, plate = physics_at(sim, "plate", 1)
assert(math.abs(arm - 50) < 3, string.format("the hinged arm turned to %.2f°", arm))
assert(math.abs(plate - 45) < 3, string.format("the welded plate turned to %.2f°", plate))
video { width = 32, height = 32, fps = 10, duration = 1 }
`)
	if !fixture_load(t, &f) {
		return
	}
	testing.expect_value(t, len(f.script.load_problems), 0)
}

// physics3d{}, physics3d_at (and physics_at dispatch), physics3d_instances,
// primitive/compound/model colliders, 3D joints, kicks, shared{} cloning and
// self-checks (overlap, offscreen, unsettled and unused fields).
@(test)
test_physics3d_api :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local sim = shared("sim3d", function()
  return physics3d {
    duration = 1.5,
    rate = 120,
    gravity = { 0, -9.81, 0 },
    bounds = { x = { -20, 20 }, y = { -5, 25 }, z = { -20, 20 } },
    bodies = {
      { name = "floor", box = { 30, 1, 30 }, position = { 0, -0.5, 0 }, static = true, friction = 0.8 },
      { name = "cube", box = 1, position = { 0, 2, 0 }, bounce = 0.1 },
      { name = "ball", sphere = 0.5, position = { 2, 2, 0 } },
      { name = "pill", capsule = { radius = 0.25, height = 1 }, position = { -2, 2, 0 } },
      { name = "drum", cylinder = { radius = 0.4, height = 0.8, segments = 12 }, position = { 4, 2, 0 } },
      { name = "tip", cone = { radius = 0.4, height = 0.8, segments = 12 }, position = { -4, 2, 0 } },
      { name = "frustum", cone = { radius = 0.4, radius_top = 0.2, height = 0.8, segments = 32 }, position = { 10, 2, 0 } },
      { name = "tetra", hull = { { 0, 0, 0 }, { 1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 } }, position = { 6, 2, 0 } },
      { name = "crate_dyn", hull = "crate.obj", scale = 0.8, position = { -6, 2, 0 } },
      { name = "crate_stat", mesh = "crate.obj", position = { -8, 0.5, 0 }, static = true },
      { name = "ramp", mesh = { vertices = { -1, 0, -1, 1, 0, -1, 1, 0, 1, -1, 0, 1 }, indices = { 1, 3, 2, 1, 4, 3 } }, position = { 8, 0, 0 }, static = true },
      { name = "compound", shapes = { { box = 0.4, position = { -0.3, 0, 0 } }, { sphere = 0.2, position = { 0.3, 0, 0 } } }, position = { 0, 4, 2 } },
      { name = "mover", box = 0.5, position = { 0, 6, 0 }, kinematic = true, move = function(t) return { t * 2, 6, 0 }, { 0, t, 0 } end },
      { name = "pend", sphere = 0.3, position = { 1, 8, 0 }, leaves = true },
    },
    joints = {
      { "hinge", b = "pend", at = { 0, 8, 0 }, axis = { 0, 0, 1 } },
      { "spring", a = "cube", b = "ball", hertz = 1, damping = 0.5 },
    },
    kicks = {
      { t = 0.1, body = "ball", velocity = { 0.5, 0, 0 }, spin = { 0, 0.2, 0 } },
    },
  }
end)

local p0, r0 = physics3d_at(sim, "cube", 0)
local p1, r1 = physics_at(sim, "cube", 1.2)
assert(math.abs(p0[2] - 2) < 1e-4 and p1[2] < 0.6 and p1[2] > 0.4, tostring(p1[2]))
-- cylinders and cones are about their centres: each rests on its base with its centre half its height up
for _, name in ipairs({ "drum", "tip", "frustum" }) do
  local p = physics3d_at(sim, name, 1.2)
  assert(math.abs(p[2] - 0.4) < 0.02, name .. " rests at " .. p[2])
end
local mp, mr = physics3d_at(sim, "mover", 0.5)
assert(math.abs(mp[1] - 1.0) < 1e-2 and math.abs(mr[2] - 0.5) < 1e-2)
local inst = physics3d_instances(sim, 1.0, { "cube", "ball", "crate_dyn" })
assert(#inst == 3 and #inst[1].position == 3 and #inst[1].rotation == 3)
local default_inst = physics3d_instances(sim, 1.0)
assert(#default_inst == 11, tostring(#default_inst))

-- Diagnostics check: overlap, offscreen, unsettled and unused option fields.
local bad = physics3d {
  duration = 0.5,
  gravty = -9.8,
  bounds = { y = { -2, 10 }, w = 1 },
  bodies = {
    { name = "a", box = 1, position = { 0, 2, 0 }, static = true, mas = 1 },
    { name = "b", box = 1, position = { 0, 2.2, 0 } },
    { name = "faller", sphere = 0.3, position = { 5, 0, 0 }, velocity = { 0, -20, 0 } },
  },
}

video { width = 32, height = 32, fps = 10, duration = 1 }
scene { "A", duration = 1, render = function(f)
  physics3d_at(bad, "faller", 1.0)
  view3d {
    meshes = {
      { geometry = { type = "BoxGeometry" }, instances = physics3d_instances(sim, f.seconds, { "cube", "crate_dyn" }) },
    },
  }
end }
`)
	obj_path, _ := filepath.join({f.dir, "crate.obj"}, context.temp_allocator)
	obj := `
v -0.5 -0.5 -0.5
v  0.5 -0.5 -0.5
v  0.5  0.5 -0.5
v -0.5  0.5 -0.5
v -0.5 -0.5  0.5
v  0.5 -0.5  0.5
v  0.5  0.5  0.5
v -0.5  0.5  0.5
f 1 2 3 4
f 5 8 7 6
f 1 5 6 2
f 2 6 7 3
f 3 7 8 4
f 4 8 5 1
`
	testing.expect(t, os.write_entire_file(obj_path, transmute([]u8)obj) == nil)
	testing.expect_value(t, om.media_load_dir(&f.media, f.dir), om.Error.None)
	if !fixture_load(t, &f) {
		return
	}

	bodies := physics_bodies(&f.script)
	testing.expect(t, len(bodies) >= 13)
	if len(bodies) >= 2 {
		testing.expect(t, bodies[1].is_3d)
		testing.expect_value(t, bodies[1].label, "cube")
		testing.expect(t, bodies[1].start.y > 1.9 && bodies[1].stop.y < 0.6)
	}

	// Second load reuses the shared 3D tracks without re-simulating `sim`.
	s2: Script
	defer unload(&s2)
	fixture_load(t, &f, &s2)

	fixture_frame(t, &f, 0)

	testing.expect_value(t, len(f.script.load_problems), 5)
	has_overlap, has_offscreen, has_unsettled := false, false, false
	for d in f.script.load_problems {
		#partial switch d.code {
		case .Physics3d_Overlap:
			has_overlap = d.a == "b" && d.b == "a"
		case .Physics3d_Offscreen:
			has_offscreen = d.a == "faller"
		}
	}
	for d in f.r.ctx.diagnostics {
		if d.code == .Physics_Unsettled && d.a == "faller" {
			has_unsettled = true
		}
	}
	testing.expect(t, has_overlap)
	testing.expect(t, has_offscreen)
	testing.expect(t, has_unsettled)
}


// physics3d's Euler XYZ <-> quaternion conversions turn bodies the way
// view3d does (o3d.compose), and an angle comes back as it went in.
@(test)
test_physics3d_euler :: proc(t: ^testing.T) {
	rots := [?]o3d.Vec3{{0.3, 0.5, 0}, {-1.2, 0.4, 2.5}, {0, 0, 0}, {2.9, -1.1, 0.2}}
	for r in rots {
		q := euler_xyz_to_quat(r)
		want := o3d.compose({}, r)
		got := linalg.matrix4_from_quaternion(q)
		for col in 0 ..< 3 {
			for row in 0 ..< 3 {
				testing.expectf(t, abs(got[col][row] - want[col][row]) < 1e-5, "rotation %v: [%d][%d] is %v, view3d has %v", r, col, row, got[col][row], want[col][row])
			}
		}
		back := o3d.compose({}, quat_to_euler_xyz(q))
		for col in 0 ..< 3 {
			for row in 0 ..< 3 {
				testing.expectf(t, abs(back[col][row] - want[col][row]) < 1e-5, "rotation %v does not come back", r)
			}
		}
	}
}

@(test)
test_new_3d_audio_bloom_features :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `

audio_add("tone.wav", function()
  local samples = {}
  for i = 1, 22050 do
    samples[i] = math.sin(2 * math.pi * 110 * (i - 1) / 44100) * 0.7
  end
  return { samples, samples, rate = 44100 }
end)

video {
  width = 64, height = 64, fps = 10, duration = 0.5, background = "#000000",
  audio = { { "tone.wav", start = 0 } },
}

scene { "A", duration = 0.5, render = function(f)
  local e = audio_energy(f)
  local low = audio_energy(f, { src = "tone.wav", smooth = 1 }).low
  assert(e.rms > 0.05 and e.peak > 0.1 and low >= 0)

  group({ bloom = { threshold = 0.5, intensity = 0.8, radius = 4 } }, function()
    rect { x = 8, y = 8, w = 16, h = 16, fill = "#ffffff" }
  end)

  view3d {
    bloom = 4,
    lights = {
      { type = "AmbientLight", intensity = 0.8 },
      { type = "DirectionalLight", position = { 2, 4, 5 }, intensity = 1.2 },
    },
    meshes = {
      {
        geometry = { type = "CapsuleGeometry", radius = 0.25, height = 0.8, cap_segments = 6, radial_segments = 12 },
        from = { -1, -0.5, 0 },
        to = { 1, 0.5, 0 },
        stretch = true,
        material = {
          surface = "vec4 surface(Surface_In s, Params p) { return vec4(s.instance_color + vec3(float(s.instance_id) * 0.1), 1.0); }",
        },
        instances = {
          { from = { -0.8, -0.4, 0 }, to = { 0.8, 0.4, 0 }, color = "#00ff88" },
          { position = { 0, 0, 0 }, look_at = { 0, 0, 5 }, color = "#ff0055" },
        },
      },
      {
        geometry = {
          type = "TubeGeometry",
          radius = 0.12,
          radial_segments = 10,
          points = { { -1, 0, 0 }, { 0, 0.5, 0 }, { 1, 0, 0 } },
        },
        material = { type = "MeshStandardMaterial", color = "#38bdf8" },
      },
    },
  }
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	fixture_frame(t, &f, 1)
	testing.expectf(t, len(f.r.ctx.diagnostics) == 0, "unexpected diagnostics: %v", f.r.ctx.diagnostics[:])
}


// view3d's blending, per-point colours and lens flares read into the node:
// an additive material, points with a colour each (a count that differs is
// an error), a flare's elements as flare panels; a misspelled flare key
// is an unused field.
@(test)
test_view3d_blending_colors_flares :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 64, height = 48, fps = 10, duration = 0.1, background = "#000000", render = function(f)
  view3d { camera = { position = { 0, 0, 5 } },
    meshes = {
      { geometry = { type = "SphereGeometry" }, material = { type = "MeshBasicMaterial", color = "#204080", blending = "additive" } },
      { geometry = { type = "PointsGeometry", points = { { -1, 0, 0 }, { 1, 0, 0 } }, colors = { "#ff0000", rgba(0, 255, 0, 0.5) } },
        material = { size = 0.2 } },
    },
    lensflares = { { position = { 1.5, 1, 0 }, occlusion_radus = 4, elements = {
      { size = 12, distance = 0, draw = function() rect { x = 0, y = 0, w = 12, h = 12, fill = "#fff" } end },
      { size = 6, distance = 0.6, draw = function() rect { x = 0, y = 0, w = 6, h = 6, fill = "#88f" } end },
    } } },
  }
  assert(not pcall(view3d, { meshes = { { geometry = { type = "PointsGeometry", points = { { 0, 0, 0 } }, colors = { "#fff", "#000" } } } } }))
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	fixture_frame(t, &f, 0)
	unused := 0
	for d in f.r.ctx.diagnostics {
		testing.expectf(t, d.code == .Unused_Field, "diagnostic: %v", d)
		unused += 1 if d.code == .Unused_Field else 0
	}
	testing.expect_value(t, unused, 1)
	found := false
	for n in f.r.ctx.tree.nodes {
		v, ok := n.kind.(om.View3d)
		if !ok || len(v.meshes) != 2 {
			continue
		}
		found = true
		testing.expect(t, .Additive in v.meshes[0].material.flags)
		testing.expect_value(t, len(v.meshes[1].colors), 2)
		if len(v.meshes[1].colors) == 2 {
			testing.expect_value(t, v.meshes[1].colors[1], o3d.Vec4{0, 1, 0, 0.5})
		}
		testing.expect_value(t, len(v.labels), 2)
		if len(v.labels) == 2 {
			testing.expect(t, v.labels[0].flare && v.labels[1].flare)
			testing.expect_value(t, v.labels[1].distance, 0.6)
			testing.expect_value(t, v.labels[1].w, 6)
			testing.expect_value(t, v.labels[0].occlusion_radius, 8) // the misspelled key leaves the default
		}
	}
	testing.expect(t, found)
}

// The quaternion and 4x4 helpers agree with each other and with
// vec3_apply_euler: Euler round trips, compose/decompose, invert, slerp.
@(test)
test_std_mat4_quat :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local function near(a, b) for i = 1, #a do if math.abs(a[i] - b[i]) > 1e-9 then return false end end return true end
local e, v = { 0.3, -0.7, 1.1 }, { 1, 2, 3 }
assert(near(quat_to_euler(quat_from_euler(e)), e))
assert(near(vec3_apply_quat(v, quat_from_euler(e)), vec3_apply_euler(v, e)))
local m = mat4_compose({ 1, 2, 3 }, e, { 2, 3, 4 })
local p, r, s = mat4_decompose(m)
assert(near(p, { 1, 2, 3 }) and near(r, e) and near(s, { 2, 3, 4 }))
assert(near(mat4_multiply(mat4_invert(m), m), mat4_identity()))
assert(near(vec3_apply_mat4(v, m), vec3_add(vec3_apply_euler({ 2, 6, 12 }, e), { 1, 2, 3 })))
assert(near(mat4_compose(nil, quat_from_euler(e)), mat4_compose(nil, e)))
local q = quat_slerp({ 0, 0, 0, 1 }, quat_from_axis_angle({ 0, 1, 0 }, math.pi / 2), 0.5)
assert(near(quat_to_euler(q), { 0, math.pi / 4, 0 }))
assert(near(vec3_apply_quat({ 1, 0, 0 }, quat_from_unit_vectors({ 1, 0, 0 }, { 0, 1, 0 })), { 0, 1, 0 }))
assert(near(quat_multiply(quat_from_axis_angle({ 0, 0, 1 }, 0.4), quat_from_axis_angle({ 0, 0, 1 }, 0.6)), quat_from_axis_angle({ 0, 0, 1 }, 1.0)))
local bx, by, bz = mat4_extract_basis(mat4_make_basis({ 0, 1, 0 }, { -1, 0, 0 }, { 0, 0, 1 }))
assert(near(bx, { 0, 1, 0 }) and near(by, { -1, 0, 0 }) and near(bz, { 0, 0, 1 }))
local base = { a = 1, b = 2, t = { 1 } }
local m2 = merge(base, { b = 3 }, nil, { c = 4 })
assert(m2.a == 1 and m2.b == 3 and m2.c == 4 and m2.t == base.t and base.b == 2)
video { width = 16, height = 16, fps = 10, duration = 0.1, render = function(f) end }
`)
	fixture_load(t, &f)
}

// bake{}: drawn once per render into a media image that image{} shows
// (straight alpha: half-transparent red over white is light red), and a
// second load sharing the render's Shared finds it made without drawing.
@(test)
test_bake :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
draws = 0
local decal = bake { name = "decal", w = 16, h = 16, background = "transparent", draw = function()
  draws = draws + 1
  rect { x = 0, y = 0, w = 16, h = 16, fill = "rgba(255, 0, 0, 0.5)" }
end }
assert(decal == "decal")
assert(not pcall(bake, { w = 4, h = 4, draw = function() end }))
video { width = 32, height = 32, fps = 10, duration = 0.1, background = "#ffffff", render = function(f)
  image { src = decal, x = 0, y = 0, w = 32, h = 32 }
end }
`)
	draws :: proc(s: ^Script) -> int {
		lua.getglobal(s.L, "draws")
		defer lua.pop(s.L, 1)
		return int(lua.tointeger(s.L, -1))
	}
	first: Script
	defer unload(&first)
	if !fixture_load(t, &f, &first) || !fixture_load(t, &f) {
		return
	}
	testing.expect_value(t, draws(&first), 1)
	testing.expect_value(t, draws(&f.script), 0)
	px := fixture_frame(t, &f, 0)
	i := (16 * 32 + 16) * 4
	p := [4]u8{px[i], px[i + 1], px[i + 2], px[i + 3]}
	testing.expectf(t, p.r == 255 && p.g > 120 && p.g < 135 && p.b > 120 && p.b < 135 && p.a == 255, "half red over white: %v", p)
	testing.expectf(t, len(f.r.ctx.diagnostics) == 0, "diagnostics: %v", f.r.ctx.diagnostics[:])
}

// A drawn node takes `transform` as SVG's elements do: a rect translated 20
// pixels lands there, the next node isn't moved, and the field counts as
// used.
@(test)
test_leaf_transform :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 64, height = 48, fps = 10, duration = 0.1, background = "#000000", render = function(f)
  rect { x = 0, y = 0, w = 10, h = 10, fill = "#ff0000", transform = "translate(20 0)" }
  text { "x", x = 0, y = 40, size = 12, fill = "#ffffff", transform = { rotate = 0 } }
  rect { x = 50, y = 0, w = 10, h = 10, fill = "#00ff00" }
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	px := fixture_frame(t, &f, 0)
	at :: proc(px: []u8, x, y: int) -> [4]u8 {
		i := (y * 64 + x) * 4
		return {px[i], px[i + 1], px[i + 2], px[i + 3]}
	}
	testing.expect_value(t, at(px, 25, 5), [4]u8{255, 0, 0, 255})
	testing.expect_value(t, at(px, 5, 5), [4]u8{0, 0, 0, 255})
	testing.expect_value(t, at(px, 55, 5), [4]u8{0, 255, 0, 255})
	for d in f.r.ctx.diagnostics {
		testing.expectf(t, d.code != .Unused_Field, "diagnostic: %v", d)
	}
}

// audio_info: a sound of the media's length, rate and channels; nil for a
// name the media lacks.
@(test)
test_audio_info :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local i = audio_info("beep.wav")
assert(math.abs(i.duration - 0.5) < 1e-6, i.duration)
assert(i.rate == 24000 and i.channels == 1)
assert(audio_info("nothing.wav") == nil)
video { width = 64, height = 48, fps = 10, duration = 0.1, background = "#000000", render = function(f) end }
`)
	om.media_add_audio_samples(&f.media, "beep.wav", make([]f32, 12000, context.temp_allocator), 24000, 1)
	fixture_load(t, &f)
}

// o3d v0.0.38-39's: the reflector and a surface showing it, a material's
// environment intensity, a lens focused on a point, the keyed
// RoundedBox, Circle and Ring geometries, a partial sphere, and a lathe made
// once however many frames draw it.
@(test)
test_view3d_reflector_geometries :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 64, height = 48, fps = 10, duration = 0.3, background = "#000000", render = function(f)
  view3d { camera = { position = { 0, 0, 5 }, f_stop = 2.8, focus = { 0, 0, 1 } },
    reflector = { point = { 0, 0, 0 }, normal = { 0, 1, 0 }, scale = 0.25 }, background = rgba(0, 128, 255, 1),
    meshes = {
      { geometry = { type = "PlaneGeometry" }, material = { reflector = true, environment_intensity = 0.9 } },
      { geometry = { type = "RoundedBoxGeometry", radius = 0.2, segments = 3 } },
      { geometry = { type = "CircleGeometry", radius = 0.5 } },
      { geometry = { type = "RingGeometry", inner_radius = 0.2 } },
      { geometry = { type = "SphereGeometry", phi_length = math.pi } },
      { geometry = { type = "LatheGeometry", points = { { 0.2, 0 }, { 0.4, 0.5 }, { 0.1, 1 } } } },
    } }
  assert(not pcall(view3d, { meshes = { { geometry = { type = "LatheGeometry", points = { { 1, 0 } } } } } }))
  assert(not pcall(view3d, { camera = { f_stop = 2 } }))  -- an aperture needs a focus
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	for i in 0 ..< 3 {
		fixture_frame(t, &f, i)
	}
	testing.expectf(t, len(f.r.ctx.diagnostics) == 0, "diagnostics: %v", f.r.ctx.diagnostics[:])
	testing.expect_value(t, len(f.media.view3d.lathes), 1)
	found := false
	for n in f.r.ctx.tree.nodes {
		v, ok := n.kind.(om.View3d)
		if !ok || len(v.meshes) != 6 {
			continue
		}
		found = true
		testing.expect_value(t, v.reflector.scale, 0.25)
		testing.expect(t, .Reflector in v.meshes[0].material.flags)
		testing.expect_value(t, v.meshes[0].material.env_intensity, 0.9)
		testing.expect_value(t, v.camera.focus, 4) // the point's distance along the camera's axis
		testing.expect_value(t, v.camera.f_stop, 2.8)
		testing.expect_value(t, v.background, "rgba(0, 128, 255, 1)") // a colour table, not dropped
		testing.expect_value(t, v.meshes[1].geometry.kind, o3d.Primitive.Rounded_Box)
		testing.expect_value(t, v.meshes[4].geometry.params[4], f32(math.PI))
		testing.expect_value(t, v.meshes[4].geometry.params[6], f32(math.PI))
		testing.expect_value(t, v.meshes[5].path_kind, om.Path_Kind.Lathe)
	}
	testing.expect(t, found)
}

// view3d's panels: read in name order with their sizes (512 by default), a
// map naming one finds it (no missing image), a misspelled panel key is an
// unused field and a panel that isn't a table is an error.
@(test)
test_view3d_panels_read :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 64, height = 48, fps = 10, duration = 0.1, background = "#000000", render = function(f)
  view3d { camera = { position = { 0, 0, 5 } },
    panels = {
      screen = { w = 32, h = 16, draw = function() rect { x = 0, y = 0, w = 32, h = 16, fill = "#ff0000" } end },
      logo = { colour = "#fff", draw = function() circle { cx = 256, cy = 256, r = 200, fill = "#ffffff" } end },
    },
    meshes = {
      { geometry = { type = "BoxGeometry" }, material = { type = "MeshStandardMaterial", map = "screen", emissive_map = "logo" } },
    },
  }
  assert(not pcall(view3d, { panels = { screen = "screen.png" } }))
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	fixture_frame(t, &f, 0)
	unused := 0
	for d in f.r.ctx.diagnostics {
		testing.expectf(t, d.code == .Unused_Field, "diagnostic: %v", d)
		unused += 1 if d.code == .Unused_Field else 0
	}
	testing.expect_value(t, unused, 1)
	found := false
	for n in f.r.ctx.tree.nodes {
		v, ok := n.kind.(om.View3d)
		if !ok || len(v.panels) == 0 {
			continue
		}
		found = true
		testing.expect_value(t, len(v.panels), 2)
		if len(v.panels) == 2 {
			testing.expect_value(t, v.panels[0].name, "logo")
			testing.expect_value(t, v.panels[0].w, 512)
			testing.expect_value(t, v.panels[1].name, "screen")
			testing.expect_value(t, v.panels[1].h, 16)
		}
	}
	testing.expect(t, found)
}

// thrusts push a body by its mass times an acceleration, held over a window,
// in its own frame: 2 m/s² for a second moves a body 1 m in that second and
// 2 m a second after; off its centre the same push turns it as well. In 2D
// the same in pixels.
@(test)
test_physics_thrusts :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local sim = physics3d { duration = 3, gravity = 0, bounds = false,
  bodies = { { name = "centred", box = 1, density = 2 }, { name = "off", box = 1, position = { 5, 0, 0 } } },
  thrusts = {
    { from = 0, to = 1, body = "centred", acceleration = { 0, 0, 2 } },
    { from = 0, to = 1, body = "off", acceleration = { 0, 0, 2 }, at = { 0.5, 0, 0 } },
  } }
local function near(a, b, eps, what) assert(math.abs(a - b) < eps, what .. ": " .. a .. " ~= " .. b) end
local p1 = physics3d_at(sim, "centred", 1)
local p2, r2 = physics3d_at(sim, "centred", 2)
near(p1[3], 1, 0.03, "a second of 2 m/s²")
near(p2[3], 3, 0.05, "then 2 m/s")
near(p2[1], 0, 1e-4, "straight") near(r2[2], 0, 1e-4, "no turn")
local _, ro = physics3d_at(sim, "off", 2)
assert(math.abs(ro[2]) > 0.1, "off its centre it turns: " .. ro[2])

-- turned a quarter about y: along its own z is the world's x; world_space keeps the world's z
local turned = physics3d { duration = 2, gravity = 0, bounds = false,
  bodies = { { name = "own", box = 1, rotation = { 0, math.pi / 2, 0 } },
    { name = "world", box = 1, position = { 0, 5, 0 }, rotation = { 0, math.pi / 2, 0 } } },
  thrusts = { { from = 0, to = 1, body = "own", acceleration = { 0, 0, 2 } },
    { from = 0, to = 1, body = "world", acceleration = { 0, 0, 2 }, world_space = true } } }
local po = physics3d_at(turned, "own", 1)
local pw = physics3d_at(turned, "world", 1)
near(po[1], 1, 0.03, "its own z is the world's x") near(po[3], 0, 1e-3, "not the world's z")
near(pw[3], 1, 0.03, "world_space: the world's z") near(pw[1], 0, 1e-3, "not its own z")

local flat = physics { duration = 3, gravity = 0,
  bodies = { { name = "tile", box = { 40, 40 }, x = 100, y = 100, leaves = true } },
  thrusts = { { from = 0, to = 1, body = "tile", ax = 0, ay = 200 } } }
local _, y1 = physics_at(flat, "tile", 1)
local _, y2 = physics_at(flat, "tile", 2)
near(y1, 200, 3, "a second of 200 px/s²") near(y2, 400, 5, "then 200 px/s")
local tilted = physics { duration = 2, gravity = 0,
  bodies = { { name = "own", box = { 40, 40 }, x = 100, y = 100, angle = 90, leaves = true },
    { name = "world", box = { 40, 40 }, x = 300, y = 100, angle = 90, leaves = true } },
  thrusts = { { from = 0, to = 1, body = "own", ax = 0, ay = 200 },
    { from = 0, to = 1, body = "world", ax = 0, ay = 200, world_space = true } } }
local ox, oy = physics_at(tilted, "own", 1)
local wx, wy = physics_at(tilted, "world", 1)
near(ox, 0, 3, "turned 90°, its own y is across the canvas") near(oy, 100, 3, "not down it")
near(wy, 200, 3, "world_space: down the canvas") near(wx, 300, 3, "not across")
video { width = 32, height = 32, fps = 10, duration = 0.1 }
`)
	fixture_load(t, &f)
}

// A body that falls off the canvas for good is reported at its physics{}
// line, also when physics{} runs before video{} gives the canvas (a scene
// file required first); one that may leave (`leaves = true`) and one that
// lands on a floor aren't.
@(test)
test_physics_offscreen :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local sim = physics { duration = 2, gravity = 2000, bodies = {
  { name = "drop", box = { 20, 20 }, x = 50, y = 50 },
  { name = "free", box = { 20, 20 }, x = 150, y = 50, leaves = true },
  { name = "kept", box = { 20, 20 }, x = 250, y = 50 },
  { static = true, box = { 100, 10 }, x = 250, y = 90 },
} }
video { width = 320, height = 100, fps = 30, duration = 1 }
`)
	if !fixture_load(t, &f) {
		return
	}
	testing.expect_value(t, len(f.script.load_problems), 1)
	if len(f.script.load_problems) == 1 {
		d := f.script.load_problems[0]
		testing.expect_value(t, d.code, om.Diagnostic_Code.Physics_Offscreen)
		testing.expect_value(t, d.a, "drop")
		testing.expectf(t, strings.has_suffix(d.name, ":2"), "where: %s", d.name)
		// From y 50 at 2000 px/s², its corners (14 px out) leave the 100 px
		// canvas after about 0.25 s.
		testing.expectf(t, d.x > 0.22 && d.x < 0.3, "left at %v s", d.x)
	}
}

// A one-sided additive plane facing away from the camera draws nothing and
// is reported; a plain one-sided plane facing away (a card's back) isn't,
// nor is one turned to the camera with look_at from inside a group turned
// half round; a rotation given with look_at is reported unused.
@(test)
test_view3d_back_facing :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local glow = { type = "MeshBasicMaterial", color = "#ffd080", blending = "additive" }
video { width = 64, height = 36, fps = 10, duration = 0.1, render = function(f)
  view3d { camera = { position = { 0, 0, 6 } },
    meshes = {
      { geometry = { type = "PlaneGeometry" }, material = glow, rotation = { 0, math.pi, 0 } },
      { geometry = { type = "PlaneGeometry" }, material = { type = "MeshBasicMaterial" }, rotation = { 0, math.pi, 0 } },
      { geometry = { type = "CircleGeometry" }, material = glow, rotation = { 1, 0, 0 }, look_at = { 0, 0, 6 } },
    },
    groups = { { rotation = { 0, math.pi, 0 }, meshes = { { geometry = { type = "PlaneGeometry" }, material = glow, look_at = { 0, 0, 6 } } } } } }
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	fixture_frame(t, &f, 0)
	back, unused := 0, 0
	for d in f.r.ctx.diagnostics {
		#partial switch d.code {
		case .View3d_Back_Facing:
			back += 1
			testing.expect_value(t, d.n, 1)
		case .Unused_Field:
			unused += 1
			testing.expectf(t, strings.contains(d.a, "rotation"), "unused: %v", d.a)
		}
	}
	testing.expect_value(t, back, 1)
	testing.expect_value(t, unused, 1)
}

// A view3d panel keeps more than 8 bits: a faint flare (a gradient, and a
// shader's falloff, from 0.12 alpha to 0) brightened 400 times steps one
// output level at a time across its tail, where an 8-bit panel's levels
// jumped up to 6.
@(test)
test_view3d_panel_precision :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local FALL = [[
uniform float2 iResolution;
half4 main(float2 p) {
  float a = 0.12 * clamp(1.0 - length(p - iResolution * 0.5) / (iResolution.x * 0.5), 0.0, 1.0);
  return half4(half3(1.0, 0.78, 0.55) * a, a);
}
]]
video { width = 480, height = 240, fps = 10, duration = 0.1, render = function(f)
  view3d { camera = { position = { 0, 0, 4 } }, background = "#000", tone_mapping = "linear", tone_mapping_exposure = 400,
    panels = {
      gradient = { w = 256, h = 256, draw = function()
        circle { cx = 128, cy = 128, r = 128, fill = radial_gradient { cx = 128, cy = 128, r = 128,
          stops = { { 0, "rgba(255,200,140,0.12)" }, { 1, "rgba(255,200,140,0)" } } } }
      end },
      shaded = { w = 256, h = 256, draw = function() shader { sksl = FALL, x = 0, y = 0, w = 256, h = 256 } end },
    },
    meshes = {
      { geometry = { type = "PlaneGeometry", width = 2.2, height = 2.2 }, position = { -1.2, 0, 0 },
        material = { type = "MeshBasicMaterial", map = "gradient", blending = "additive" } },
      { geometry = { type = "PlaneGeometry", width = 2.2, height = 2.2 }, position = { 1.2, 0, 0 },
        material = { type = "MeshBasicMaterial", map = "shaded", blending = "additive" } },
    } }
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	px := fixture_frame(t, &f, 0)
	if len(px) != 480 * 240 * 4 {
		testing.fail_now(t, "no frame")
	}
	row := px[120 * 480 * 4:][:480 * 4]
	// Banding is flat runs between jumps: an 8-bit panel held a level for
	// 9 to 11 pixels here. Saturated and near-black pixels aside.
	run, longest := 0, 0
	prev := -1
	for x in 0 ..< 480 {
		v := int(row[x * 4])
		if v < 20 || v > 250 {
			run, prev = 0, -1
			continue
		}
		run = run + 1 if v == prev else 1
		longest = max(longest, run)
		prev = v
	}
	testing.expectf(t, longest <= 3, "a flat run of %d pixels in the flares' tails", longest)
}

// attach = { sim, body } rides a physics3d body (meshes and emitters alike);
// an emitter's start, stop and bursts read into it; world_space without a
// body is an error.
@(test)
test_view3d_attach_body :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local sim = physics3d { duration = 2, gravity = 0, bodies = { { name = "ship", box = 1, velocity = { 1, 0, 0 } } } }
video { width = 32, height = 32, fps = 10, duration = 0.1, render = function(f)
  view3d { camera = { position = { 0, 0, 10 } },
    meshes = { { geometry = { type = "BoxGeometry" }, attach = { sim = sim, body = "ship" } } },
    particles = { { rate = 0, bursts = { { t = 0, count = 4 } }, start = 0.2, stop = 0.5, world_space = true,
      attach = { sim = sim, body = 1 } } } }
  assert(not pcall(view3d, { particles = { { rate = 5, world_space = true } } }))
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	fixture_frame(t, &f, 0)
	testing.expectf(t, len(f.r.ctx.diagnostics) == 0, "diagnostics: %v", f.r.ctx.diagnostics[:])
	found := false
	for n in f.r.ctx.tree.nodes {
		v, ok := n.kind.(om.View3d)
		if !ok || len(v.particles) != 1 {
			continue
		}
		found = true
		testing.expect(t, v.meshes[0].attach.track.sample != nil)
		e := v.particles[0]
		testing.expect(t, e.world_space && e.attach.track.sample != nil)
		testing.expect_value(t, e.start, 0.2)
		testing.expect_value(t, e.stop, 0.5)
		testing.expect_value(t, len(e.bursts), 1)
		if len(e.bursts) == 1 {
			testing.expect_value(t, e.bursts[0].count, 4)
		}
	}
	testing.expect(t, found)
}

// model_info's parts: each named node's own pose, what `nodes` replaces
// (Body: 2 up, a quarter turn about z), and the rest box of it and what is
// under it in the model's space (Tip, 1 along Body's x, is 1 up: its
// triangle spans y 2.5..3.5). sky{} bakes an image by name at load, once
// for the same sky, which environment and background take.
@(test)
test_model_parts_and_sky :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local function near(a, b) return math.abs(a - b) < 1e-4 end
local info = model_info("tri.gltf")
local body, tip = info.parts.Body, info.parts.Tip
assert(near(body.position[2], 2) and near(body.rotation[3], math.pi / 2) and near(body.scale[1], 1))
assert(near(body.min[1], -0.5) and near(body.max[1], 0.5) and near(body.min[2], 2.5) and near(body.max[2], 3.5))
assert(near(tip.position[1], 1) and near(tip.rotation[3], 0) and near(tip.min[2], 2.5) and near(tip.center[2], 3))
local dawn = sky { name = "dawn", sun = { 1, 0.1, 0 }, turbidity = 10, size = 64 }
assert(dawn == "dawn" and sky { name = "dawn", sun = { 1, 0.1, 0 }, turbidity = 10, size = 64 } == "dawn")
video { width = 32, height = 32, fps = 10, duration = 0.1, render = function(f)
  view3d { camera = { position = { 0, 0, 5 } }, environment = dawn, background = dawn,
    models = { { src = "tri.gltf" } } }
end }
`)
	Bin :: struct #packed {
		pos: [3][3]f32,
		idx: [3]u16,
		_:   u16,
	}
	b := Bin{pos = {{-0.5, -0.5, 0}, {0.5, -0.5, 0}, {0, 0.5, 0}}, idx = {0, 1, 2}}
	data, _ := base64.encode(mem.ptr_to_bytes(&b), allocator = context.temp_allocator)
	gltf := fmt.tprintf(`{{
  "asset": {{"version": "2.0"}},
  "buffers": [{{"uri": "data:application/octet-stream;base64,%s", "byteLength": 44}}],
  "bufferViews": [{{"buffer": 0, "byteOffset": 0, "byteLength": 36}}, {{"buffer": 0, "byteOffset": 36, "byteLength": 6}}],
  "accessors": [
    {{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3", "min": [-0.5, -0.5, 0], "max": [0.5, 0.5, 0]}},
    {{"bufferView": 1, "componentType": 5123, "count": 3, "type": "SCALAR"}}
  ],
  "meshes": [{{"primitives": [{{"attributes": {{"POSITION": 0}}, "indices": 1}}]}}],
  "nodes": [
    {{"name": "Body", "translation": [0, 2, 0], "rotation": [0, 0, 0.70710678, 0.70710678], "children": [1]}},
    {{"name": "Tip", "mesh": 0, "translation": [1, 0, 0]}}
  ],
  "scenes": [{{"nodes": [0]}}],
  "scene": 0
}}`, data)
	model_path, _ := filepath.join({f.dir, "tri.gltf"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(model_path, transmute([]u8)gltf) == nil)
	testing.expect_value(t, om.media_load_dir(&f.media, f.dir), om.Error.None)
	if !fixture_load(t, &f) {
		return
	}
	testing.expect_value(t, len(f.media.view3d.skies), 1)
	fixture_frame(t, &f, 0)
	testing.expectf(t, len(f.r.ctx.diagnostics) == 0, "diagnostics: %v", f.r.ctx.diagnostics[:])
}

// Each of several groups keeps what it holds, whatever the groups before it
// held (a first group without meshes once had the next one start the
// lists over, losing its models and particles), and an emitter left behind
// (world_space) may ride its group's body.
@(test)
test_view3d_groups_items :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local sim = physics3d { duration = 2, gravity = 0, bodies = { { name = "ship", box = 1 } } }
video { width = 32, height = 32, fps = 10, duration = 0.1, render = function(f)
  view3d { camera = { position = { 0, 0, 10 } },
    groups = {
      { position = { 1, 0, 0 }, particles = { { rate = 0, bursts = { { t = 0, count = 2 } } } } },
      { position = { 2, 0, 0 }, attach = { sim = sim, body = "ship" },
        particles = { { rate = 0, bursts = { { t = 0, count = 2 } }, world_space = true } } },
      { position = { 3, 0, 0 }, meshes = { { geometry = { type = "BoxGeometry" } } } },
    } }
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	fixture_frame(t, &f, 0)
	testing.expectf(t, len(f.r.ctx.diagnostics) == 0, "diagnostics: %v", f.r.ctx.diagnostics[:])
	found := false
	for n in f.r.ctx.tree.nodes {
		v, ok := n.kind.(om.View3d)
		if !ok {
			continue
		}
		found = true
		testing.expect_value(t, len(v.particles), 2)
		testing.expect_value(t, len(v.meshes), 1)
		if len(v.particles) == 2 && len(v.meshes) == 1 {
			testing.expect_value(t, om.group_transform(v.particles[0].group)[3].x, 1)
			testing.expect_value(t, om.group_transform(v.particles[1].group)[3].x, 2)
			testing.expect_value(t, om.group_transform(v.meshes[0].group)[3].x, 3)
			testing.expect(t, v.particles[1].world_space && v.particles[1].attach.track.sample != nil)
		}
	}
	testing.expect(t, found)
}

// view3d_project's depth runs 0 at the near plane to 1 at the far one
// (o3d's own is reversed): nearer points have less, and a point 10 units out
// with near 1, far 100 is at far (z - near) / (z (far - near)).
@(test)
test_view3d_project_depth :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local cam = { position = { 0, 0, 0 }, target = { 0, 0, -1 }, near = 1, far = 100 }
local a = view3d_project(cam, { 0, 0, -10 }, { width = 100, height = 100 })
local b = view3d_project(cam, { 0, 0, -50 }, { width = 100, height = 100 })
assert(a.in_front and b.in_front and a.depth < b.depth, a.depth .. " " .. b.depth)
local want = 100 * (10 - 1) / (10 * (100 - 1))
assert(math.abs(a.depth - want) < 1e-4, a.depth .. " ~= " .. want)
assert(math.abs(a.x - 50) < 1e-3 and math.abs(a.y - 50) < 1e-3)
video { width = 32, height = 32, fps = 10, duration = 0.1 }
`)
	fixture_load(t, &f)
}

// A material's projection: its maps by the mesh's uvs (the default) or
// projected along three axes in the mesh's own space or the world's, with
// the repeats per unit and the blend's sharpness; another name is
// invalid_value, naming the ones there are.
@(test)
test_view3d_projection :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 32, height = 32, fps = 10, duration = 0.1, render = function(f)
  view3d { camera = { position = { 0, 0, 5 } }, meshes = {
    { geometry = { type = "BoxGeometry" }, material = { projection = "object", projection_scale = 0.5, projection_sharpness = 6 } },
    { geometry = { type = "BoxGeometry" }, material = { type = "MeshBasicMaterial", projection = "world" } },
    { geometry = { type = "BoxGeometry" } },
  } }
  view3d { meshes = { { geometry = { type = "BoxGeometry" }, material = { projection = "cubic" } } } }
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	fixture_frame(t, &f, 0)
	testing.expect_value(t, len(f.r.ctx.diagnostics), 1)
	if len(f.r.ctx.diagnostics) == 1 {
		d := f.r.ctx.diagnostics[0]
		testing.expect(t, d.code == .Invalid_Value && d.name == "material projection" && d.a == "cubic")
	}
	found := false
	for n in f.r.ctx.tree.nodes {
		v, ok := n.kind.(om.View3d)
		if !ok || len(v.meshes) != 3 {
			continue
		}
		found = true
		testing.expect_value(t, v.meshes[0].material.projection, o3d.Map_Projection.Object)
		testing.expect_value(t, v.meshes[0].material.projection_scale, 0.5)
		testing.expect_value(t, v.meshes[0].material.projection_sharpness, 6)
		testing.expect_value(t, v.meshes[1].material.projection, o3d.Map_Projection.World)
		testing.expect_value(t, v.meshes[2].material.projection, o3d.Map_Projection.Uv)
	}
	testing.expect(t, found)
}

// The motion table pairs each draw of a frame with itself at the shutter's
// opening: a rect moved by the clock moves as fast as the clock says, a
// circle turned by its group moves along its turn, a text whose string
// changes is still the same text, a circle that appears within the shutter
// is unpaired without unpairing the rest, a rect moved by the frame index
// doesn't move within the frame, nothing moves on the first frame of the
// video or of a scene, and the opening's build reports nothing of its own.
@(test)
test_motion_table :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 640, height = 360, fps = 60 }
scene { "A", duration = 2, render = function(f)
  local t = f.seconds
  if t >= 1 then circle { cx = 50, cy = 300, r = 5 } end
  rect { x = 100 + 240 * t, y = 50, w = 40, h = 40 }
  group({ transform = rotate(90 * t, 320, 180) }, function()
    circle { cx = 420, cy = 180, r = 10 }
  end)
  text { text = string.format("%d", math.floor(t * 100)), x = 300 + 60 * t, y = 330, size = 24 }
  rect { x = f.index * 2, y = 200, w = 10, h = 10 }
end }
scene { "B", duration = 1, render = function(f)
  rect { x = 100 + 240 * f.seconds, y = 50, w = 40, h = 40 }
  -- only at the opening: what it reports isn't the frame's
  if f.seconds < f.index / f.fps then rect { x = 0, y = 0, w = 1, h = 1, fill = "nope" } end
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	r := fixture_renderer(t, &f)
	shift := om.motion_shift(&f.script.video)
	m := &r.motion

	// Frame 60, 1 s: root, the new circle, the rect, the group, its circle,
	// the text, the rect moved by the index.
	om.build_motion(r, 60, shift)
	testing.expect_value(t, len(m.state), 7)
	testing.expect_value(t, m.state[0], om.Motion_State.None)
	testing.expect_value(t, m.state[1], om.Motion_State.Unpaired)
	testing.expect_value(t, m.state[3], om.Motion_State.None)
	speed, dir := om.motion_speed(r, 2)
	testing.expectf(t, abs(speed - 4) < 1e-3 && abs(dir.x - 4) < 1e-3 && abs(dir.y) < 1e-3, "rect: %v %v", speed, dir)
	// 90° a second at 100 px from the turn's centre: 100 * (pi / 2) / 60 a frame.
	_, dir = om.motion_speed(r, 4)
	testing.expectf(t, abs(linalg.length(dir) - 100 * math.PI / 2 / 60) < 1e-2, "turning circle: %v", dir)
	speed, _ = om.motion_speed(r, 5)
	testing.expectf(t, m.state[5] == .Paired && abs(speed - 1) < 1e-3, "text: %v %v", m.state[5], speed)
	speed, _ = om.motion_speed(r, 6)
	testing.expectf(t, m.state[6] == .Paired && speed == 0, "index rect: %v %v", m.state[6], speed)

	// The first frame of the video and of scene B: nothing moves.
	for frame in ([2]int{0, 120}) {
		om.build_motion(r, frame, shift)
		for state, i in m.state {
			speed, _ = om.motion_speed(r, i)
			testing.expectf(t, state != .Paired || speed == 0, "frame %d node %d: %v", frame, i, speed)
		}
	}
	om.build_motion(r, 121, shift)
	speed, _ = om.motion_speed(r, 1)
	testing.expectf(t, abs(speed - 4) < 1e-3, "scene B's second frame: %v", speed)
	testing.expect_value(t, len(r.ctx.diagnostics), 0)
}

// A group that appears among its siblings doesn't take another's pair: a
// crate poured in at 1 s, after the crates before it and ahead of a block
// another function draws, appears; the block is still paired with itself.
@(test)
test_motion_group_appears :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 640, height = 360, fps = 60 }
scene { "A", duration = 2, render = function(f)
  for k = 1, f.seconds >= 1 and 3 or 2 do
    group({ transform = translate(40 * k, 300) }, function() rect { x = 0, y = 0, w = 10, h = 10 } end)
  end
  group({ transform = translate(100 + 240 * f.seconds, 50) }, function()
    rect { x = 0, y = 0, w = 40, h = 40 }
    text { "block", x = 0, y = 60, size = 24 }
  end)
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	r := fixture_renderer(t, &f)
	m := &r.motion

	// Frame 60, 1 s: root, three crates (a group and its rect each), the
	// block's group, its rect and its text.
	om.build_motion(r, 60, om.motion_shift(&f.script.video))
	testing.expect_value(t, len(m.state), 10)
	for i in ([2]int{2, 4}) {
		speed, _ := om.motion_speed(r, i)
		testing.expectf(t, m.state[i] == .Paired && speed == 0, "crate %d: %v %v", i, m.state[i], speed)
	}
	testing.expect_value(t, m.state[6], om.Motion_State.Unpaired)
	for i in ([2]int{8, 9}) {
		speed, _ := om.motion_speed(r, i)
		testing.expectf(t, m.state[i] == .Paired && abs(speed - 4) < 1e-3, "block node %d: %v %v", i, m.state[i], speed)
	}
}


// motion_blur: a box that is still for a second, then moves 60 units a
// second. Still, its frame is the same with the shutter open; moving, the
// shutter streaks it (its frame changes).
@(test)
test_motion_blur :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 96, height = 64, fps = 30, duration = 2, background = "#000000", motion_blur = { shutter = 180 },
  render = function(f)
    local x = f.seconds < 1 and 0 or (f.seconds - 1) * 60
    view3d { camera = { position = { 0, 0, 6 } }, meshes = {
      { geometry = { type = "BoxGeometry" }, position = { x, 0, 0 }, material = { type = "MeshBasicMaterial", color = "#ffffff" } },
    } }
  end }
`)
	if !fixture_load(t, &f) {
		return
	}
	testing.expect_value(t, f.script.video.shutter, 180)
	differs :: proc(t: ^testing.T, f: ^Fixture, frame: int) -> int {
		f.script.video.shutter = 180
		blurred := slice.clone(fixture_frame(t, f, frame), context.temp_allocator)
		f.script.video.shutter = 0
		sharp := fixture_frame(t, f, frame)
		n := 0
		for b, i in blurred {
			n += int(b != sharp[i])
		}
		return n
	}
	testing.expect_value(t, differs(t, &f, 10), 0)
	testing.expectf(t, differs(t, &f, 31) > 0, "a moving box isn't streaked")
}

// The frame has motion of its own only when a draw moved: not with a box
// moving inside a 3D view that stays put (the view blurs that itself), and
// again as soon as a rect moves over it.
@(test)
test_motion_moves :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 96, height = 64, fps = 30, duration = 2, background = "#000000", motion_blur = { shutter = 180 },
  render = function(f)
    view3d { camera = { position = { 0, 0, 6 } }, meshes = {
      { geometry = { type = "BoxGeometry" }, position = { f.seconds, 0, 0 }, material = { type = "MeshBasicMaterial", color = "#ffffff" } },
    } }
    rect { x = f.seconds < 1 and 0 or (f.seconds - 1) * 60, y = 0, w = 8, h = 8, fill = "#ff0000" }
  end }
`)
	if !fixture_load(t, &f) {
		return
	}
	r := fixture_renderer(t, &f)
	shift := om.motion_shift(&f.script.video)
	om.build_motion(r, 10, shift)
	testing.expectf(t, !r.motion.moves, "nothing 2D moved at frame 10")
	om.build_motion(r, 40, shift)
	testing.expectf(t, r.motion.moves, "the rect moved at frame 40")
	om.build_motion(r, 10, shift)
	testing.expectf(t, !r.motion.moves, "it doesn't stay on from the frame before")
}

// `during` opens the shutter in its seconds only, and a frame with it closed is
// built once, nothing paired.
@(test)
test_motion_blur_during :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 96, height = 64, fps = 30, duration = 4, background = "#000000",
  motion_blur = { shutter = 90, during = { { 1, 2 }, { 3, 3.5 } } },
  render = function(f) rect { x = f.seconds * 20, y = 0, w = 8, h = 8, fill = "#ff0000" } end }
`)
	if !fixture_load(t, &f) {
		return
	}
	v := &f.script.video
	r := fixture_renderer(t, &f)
	for row in ([][2]f32{{29, 0}, {30, 90}, {59, 90}, {60, 0}, {90, 90}, {104, 90}, {105, 0}}) {
		testing.expect_value(t, om.frame_shutter(v, r.ctx.timeline, int(row[0])), row[1])
	}
	testing.expect(t, om.motion_blur_used(v, r.ctx.timeline))
	om.build_frame_shown(r, 40)
	testing.expect_value(t, r.shutter, 90)
	testing.expect(t, r.motion.moves, "the rect moves with the shutter open")
	om.build_frame_shown(r, 70)
	testing.expect_value(t, r.shutter, 0)
}

// A scene's motion_blur is in place of the video's while it plays, false
// closing it; where scenes overlap the widest wins; a scene alone opens it in a
// video with none.
@(test)
test_motion_blur_scenes :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 96, height = 64, fps = 10, background = "#000000", motion_blur = { shutter = 180 } }
scene { "Video's", duration = 1, render = function(f) end }
scene { "Closed", duration = 1, motion_blur = false, render = function(f) end }
scene { "Own", duration = 1, motion_blur = { shutter = 45 }, overlap = { next = 0.5 }, render = function(f) end }
scene { "Wider", duration = 1, motion_blur = { shutter = 270 }, render = function(f) end }
`)
	if !fixture_load(t, &f) {
		return
	}
	v := &f.script.video
	r := fixture_renderer(t, &f)
	tl := r.ctx.timeline
	testing.expect_value(t, om.frame_shutter(v, tl, tl.scenes[0].start_frame), 180)
	testing.expect_value(t, om.frame_shutter(v, tl, tl.scenes[1].start_frame), 0)
	testing.expect_value(t, om.frame_shutter(v, tl, tl.scenes[2].start_frame), 45)
	testing.expect_value(t, om.frame_shutter(v, tl, tl.scenes[3].start_frame), 270)
	testing.expect_value(t, om.frame_shutter(v, tl, tl.scenes[2].end_frame - 1), 270)
	none := om.Video{}
	testing.expect(t, om.motion_blur_used(&none, tl), "a scene's shutter is enough")
}

@(test)
test_motion_blur_during_errors :: proc(t: ^testing.T) {
	for source in ([]string{
		`video { width = 96, height = 64, fps = 30, duration = 1, motion_blur = { during = { { 2, 1 } } } }`,
		`video { width = 96, height = 64, fps = 30, duration = 1, motion_blur = { during = { 1 } } }`,
		`video { width = 96, height = 64, fps = 30, duration = 1, motion_blur = { shutter = 400 } }`,
	}) {
		f: Fixture
		defer fixture_destroy(&f)
		fixture_init(t, &f, source)
		testing.expectf(t, load(&f.script, f.path, nil, &f.media, &f.shared) != nil, "%s should not load", source)
	}
}

// A view's bloom reaches its scene with its radius in the view's pixels, and
// leaves the tree without a group for it.
@(test)
test_view3d_bloom :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 96, height = 64, fps = 30, duration = 1, background = "#000000",
  render = function(f)
    view3d { camera = { position = { 0, 0, 6 } }, bloom = { threshold = 1.5, intensity = 0.25, radius = 8 }, meshes = {
      { geometry = { type = "BoxGeometry" }, material = { type = "MeshBasicMaterial", color = "#ffffff" } },
    } }
  end }
`)
	if !fixture_load(t, &f) {
		return
	}
	r := fixture_renderer(t, &f)
	om.build_frame(r, 0)
	found := false
	for n in r.ctx.tree.nodes {
		#partial switch k in n.kind {
		case om.View3d:
			found = true
			testing.expect_value(t, k.bloom.threshold, 1.5)
			testing.expect_value(t, k.bloom.strength, 0.25)
			testing.expect_value(t, k.bloom.radius, 8)
		case om.Group:
			_, filtered := k.filter.?
			testing.expect(t, !filtered, "no filter group for a view's bloom")
		}
	}
	testing.expect(t, found)
}

// motion_blur in 2D: a rect sliding 900 px a second streaks along its way
// (the pixel ahead of where it is drawn takes some of it), a still circle
// in front of it stays sharp, and a still frame is what it is without.
@(test)
test_motion_blur_2d :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 160, height = 200, fps = 30, duration = 1, background = "#000000", motion_blur = { shutter = 180 },
  render = function(f)
    local x = f.seconds < 0.5 and 20 or 20 + 900 * (f.seconds - 0.5)
    rect { x = x, y = 80, w = 40, h = 40, fill = "#ffffff" }
    circle { cx = 140, cy = 100, r = 10, fill = "#ff0000" }
  end }
`)
	if !fixture_load(t, &f) {
		return
	}
	at :: proc(px: []u8, x, y: int) -> [4]u8 {
		return {px[4 * (y * 160 + x)], px[4 * (y * 160 + x) + 1], px[4 * (y * 160 + x) + 2], px[4 * (y * 160 + x) + 3]}
	}
	still_blurred := slice.clone(fixture_frame(t, &f, 5), context.temp_allocator)
	f.script.video.shutter = 0
	testing.expect(t, slice.equal(still_blurred, fixture_frame(t, &f, 5)))
	// Frame 17: the rect's left edge at 20 + 900 * (17 / 30 - 0.5) = 80, its
	// opening 7.5 px back: the streak reaches left of 80 (under the cap, 4%
	// of the height: 8 px).
	sharp := slice.clone(fixture_frame(t, &f, 17), context.temp_allocator)
	f.script.video.shutter = 180
	blurred := fixture_frame(t, &f, 17)
	testing.expectf(t, at(sharp, 76, 100).r == 0 && at(blurred, 76, 100).r > 0, "no streak behind the rect: %v %v", at(sharp, 76, 100), at(blurred, 76, 100))
	testing.expectf(t, at(blurred, 140, 100) == at(sharp, 140, 100), "the still circle moved: %v %v", at(blurred, 140, 100), at(sharp, 140, 100))
}

// A hold runs a script's shaders on: past the held frame, iTime keeps the
// held clock and a feedback pass steps once a held frame (its state the
// frame's plus the held frames), at video level as in a scene.
@(test)
test_shader_runs_on_while_held :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
video { width = 20, height = 10, fps = 10, duration = 1, background = "#000", render = function(f)
  shader(f, { x = 0, y = 0, w = 10, h = 10, shadertoy = {
    buffer_a = { source = "void mainImage(out vec4 o, in vec2 p) { o = texelFetch(iChannel0, ivec2(p), 0) + vec4(0.05, 0.0, 0.0, 0.0); }", channels = { "buffer_a" } },
    image = { source = "void mainImage(out vec4 o, in vec2 p) { o = vec4(texelFetch(iChannel0, ivec2(p), 0).rgb, 1.0); }", channels = { "buffer_a" } } } })
  shader(f, { x = 10, y = 0, w = 10, h = 10, shadertoy = "void mainImage(out vec4 o, in vec2 p) { o = vec4(fract(iTime / 4.0), 0.0, 0.0, 1.0); }" })
end }
`)
	if !fixture_load(t, &f) {
		return
	}
	red :: proc(px: []u8, x: int) -> int {return int(px[(5 * 20 + x) * 4])}
	r := fixture_renderer(t, &f)
	for i in 0 ..< 10 {
		fixture_frame(t, &f, i)
	}
	px := fixture_frame(t, &f, 9)
	steps, clock := red(px, 5), red(px, 15)
	testing.expectf(t, abs(clock - 57) <= 1, "iTime 0.9: red %d", clock)
	r.held_through = 9
	for k in 1 ..= 3 {
		r.clock_offset = f64(k) / 10
		px = fixture_frame(t, &f, 9)
		testing.expectf(t, red(px, 5) > steps, "held %d: the feedback pass stepped (%d after %d)", k, red(px, 5), steps)
		want := int(math.round(math.mod(0.9 + f64(k) / 10, 4) / 4 * 255))
		testing.expectf(t, abs(red(px, 15) - want) <= 1, "held %d: iTime's red %d, want %d", k, red(px, 15), want)
		steps = red(px, 5)
	}
	r.clock_offset, r.held_through = 0, 0
}

// A track that isn't a table (a bare name) is an error naming the fix, not a
// crash reading it as one.
@(test)
test_audio_track_not_a_table :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `video { width = 8, height = 8, fps = 10, duration = 1, audio = { "tone.wav" } }`)
	failed := load(&f.script, f.path, nil, &f.media, &f.shared) != nil
	testing.expect(t, failed)
	message := error_message(f.script.failure, context.temp_allocator)
	testing.expectf(t, strings.contains(message, `audio track 1 is string, not a table: write { "tone.wav", start = 0 }`), "message: %s", message)
}

// A sound as a shader input is Shadertoy's audio texture, in both dialects:
// its spectrum at SkSL's y 1.5 and Shadertoy's v 0.25, its waveform at 0.5
// and 0.75: what a clip sounds at the frame.
@(test)
test_sound_input :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	fixture_init(t, &f, `
local SK = [[
uniform shader uSound;
uniform float uBin;
half4 main(float2 c) { return half4(uSound.eval(float2(uBin, c.y < 5.0 ? 1.5 : 0.5)).rrr, 1.0); }]]
local ST = [[
uniform float uBin;
void mainImage(out vec4 o, in vec2 p) { o = vec4(vec3(texture(iChannel0, vec2(uBin / 512.0, p.y > 5.0 ? 0.25 : 0.75)).r), 1.0); }]]
video { width = 20, height = 10, fps = 10, duration = 1, background = "#000", render = function(f)
  -- the clip: 750 Hz (bin 16 of 512)
  shader(f, { sksl = SK, x = 0, y = 0, w = 10, h = 10, uniforms = { uSound = { sound = "tone" }, uBin = 16.5 } })
  shader(f, { shadertoy = ST, x = 10, y = 0, w = 10, h = 10, uniforms = { iChannel0 = { sound = "tone" }, uBin = 16.5 } })
end }
`)
	samples := make([]f32, 2 * om.MIX_RATE, context.temp_allocator)
	for i in 0 ..< om.MIX_RATE {
		v := 0.8 * f32(math.sin(2 * math.PI * 750 * f64(i) / f64(om.MIX_RATE)))
		samples[2 * i], samples[2 * i + 1] = v, v
	}
	om.media_add_audio_samples(&f.media, "tone", samples, om.MIX_RATE, 2)
	if !fixture_load(t, &f) {
		return
	}
	px := fixture_frame(t, &f, 5)
	at :: proc(px: []u8, x, y: int) -> int {return int(px[(y * 20 + x) * 4])}
	for x in ([]int{5, 15}) {
		testing.expectf(t, at(px, x, 2) > 240, "x %d: the spectrum's bin reads %d", x, at(px, x, 2))
		w := at(px, x, 7)
		testing.expectf(t, w > 20 && w < 235, "x %d: the waveform reads %d, inside the sine's range (0.1..0.9 at most)", x, w)
	}
}
