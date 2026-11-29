package onimite_encode

import "core:fmt"
import "core:log"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"
import om "../onimite"

@(private = "file")
fixture :: proc(name: string) -> string {
	for dir in ([2]string{"testdata/", "../testdata/"}) {
		p := string_concat(dir, name)
		if os.exists(p) {
			return p
		}
	}
	return ""
}

// oplat's gpu/ starting Vulkan for its device and oicut starting its own (a
// clip's first probe) on two threads at once crash NVIDIA's Vulkan loader:
// the tests that start either take turns. oicut keeps one Vulkan instance per
// process after that.
vulkan_start: sync.Mutex

@(private = "file")
string_concat :: proc(a, b: string) -> string {
	buf := make([]u8, len(a) + len(b), context.temp_allocator)
	copy(buf, a)
	copy(buf[len(a):], b)
	return string(buf)
}

// Frames fetched in order, by random seeks, and backwards are identical, for
// a High-profile clip with B-frames (reordered) and a Baseline one.
@(test)
test_video_seek_matches_sequential :: proc(t: ^testing.T) {
	for name in ([2]string{"clip_high.mp4", "clip_baseline.mp4"}) {
		path := fixture(name)
		if path == "" {
			testing.fail_now(t, "missing testdata fixture")
		}
		d: Video_Decoders
		video_decoders_init(&d, native = true)
		defer video_decoders_destroy(&d)
		src := video_source(&d)
		sync.lock(&vulkan_start)
		clip, info, why, err := src.open(src.data, path)
		sync.unlock(&vulkan_start)
		testing.expectf(t, err == nil && clip >= 0, "%s: %v", name, why)
		testing.expect_value(t, info.width, 320)
		testing.expect_value(t, info.frames, 90)

		// Sequential pass: keep a checksum per frame.
		sums := make([]u64, info.frames)
		defer delete(sums)
		began := time.tick_now()
		for i in 0 ..< info.frames {
			f := src.request(src.data, clip, 0, (f64(i) + 0.5) / info.fps, .Block)
			testing.expect(t, f.ok && f.exact)
			testing.expect_value(t, f.index, i)
			sums[i] = frame_checksum(f)
			src.release(src.data, clip, 0)
		}
		seq := time.duration_seconds(time.tick_since(began))

		// Random order, including backwards jumps across GOPs.
		order := [?]int{70, 3, 89, 44, 45, 46, 15, 14, 0, 61, 29, 30}
		began = time.tick_now()
		for i in order {
			f := src.request(src.data, clip, 0, (f64(i) + 0.5) / info.fps, .Block)
			testing.expectf(t, f.ok && f.index == i, "%s: frame %d came back as %d", name, i, f.index)
			testing.expectf(t, frame_checksum(f) == sums[i], "%s: frame %d differs after seeking", name, i)
			src.release(src.data, clip, 0)
		}
		seeks := time.duration_seconds(time.tick_since(began))
		log.infof("%s: sequential %.0f fps, random seeks %.1f ms each", name, f64(info.frames) / seq, seeks * 1000 / f64(len(order)))

		// The final frame stays through the clip's end.
		last := src.request(src.data, clip, 0, info.duration, .Block)
		testing.expect(t, last.ok && last.index == info.frames - 1)
		src.release(src.data, clip, 0)
	}
}

// Played backwards, every frame is the one played forwards, decoded a chunk
// at a time rather than a seek a frame; two playheads of one clip (streams
// 0 and 1) at times far apart each stay exact without seeking the other.
@(test)
test_video_backwards_and_streams :: proc(t: ^testing.T) {
	path := fixture("clip_high.mp4")
	if path == "" {
		testing.fail_now(t, "missing testdata fixture")
	}
	d: Video_Decoders
	video_decoders_init(&d, native = true)
	defer video_decoders_destroy(&d)
	src := video_source(&d)
	sync.lock(&vulkan_start)
	clip, info, _, _ := src.open(src.data, path)
	sync.unlock(&vulkan_start)
	at :: proc(i: int, fps: f64) -> f64 {return (f64(i) + 0.5) / fps}
	sums := make([]u64, info.frames)
	defer delete(sums)
	for i in 0 ..< info.frames {
		f := src.request(src.data, clip, 0, at(i, info.fps), .Block)
		sums[i] = frame_checksum(f)
		src.release(src.data, clip, 0)
	}
	w := d.workers[clip][0]
	sync.mutex_lock(&w.mutex)
	before := w.generation
	sync.mutex_unlock(&w.mutex)
	for i := info.frames - 1; i >= 0; i -= 1 {
		f := src.request(src.data, clip, 0, at(i, info.fps), .Block)
		testing.expectf(t, f.ok && f.index == i && frame_checksum(f) == sums[i], "backwards: frame %d came back as %d", i, f.index)
		src.release(src.data, clip, 0)
	}
	sync.mutex_lock(&w.mutex)
	seeks := w.generation - before
	sync.mutex_unlock(&w.mutex)
	// 90 frames in chunks of 29: a handful of seeks, not one a frame
	testing.expectf(t, seeks <= 5, "backwards took %d seeks", seeks)

	// two playheads: 10..29 on stream 0 and 60..79 on stream 1, interleaved;
	// after each one's first frame, neither seeks again
	first: [2]u64
	for k in 0 ..< 20 {
		for s in 0 ..< 2 {
			i := 10 + k + 50 * s
			f := src.request(src.data, clip, s, at(i, info.fps), .Block)
			testing.expectf(t, f.ok && f.index == i && frame_checksum(f) == sums[i], "stream %d: frame %d came back as %d", s, i, f.index)
			src.release(src.data, clip, s)
			ws := d.workers[clip][s]
			sync.mutex_lock(&ws.mutex)
			if k == 0 {
				first[s] = ws.generation
			}
			testing.expectf(t, ws.generation == first[s], "stream %d seeked again at frame %d", s, i)
			sync.mutex_unlock(&ws.mutex)
		}
	}
}

// Non-blocking requests answer at once and become exact as decoding catches up.
@(test)
test_video_nearest_does_not_block :: proc(t: ^testing.T) {
	path := fixture("clip_high.mp4")
	if path == "" {
		testing.fail_now(t, "missing testdata fixture")
	}
	d: Video_Decoders
	video_decoders_init(&d, native = true)
	defer video_decoders_destroy(&d)
	src := video_source(&d)
	sync.lock(&vulkan_start)
	clip, info, _, _ := src.open(src.data, path)
	sync.unlock(&vulkan_start)
	target := 2.0
	f := src.request(src.data, clip, 0, target, .Nearest)
	src.release(src.data, clip, 0)
	exact := f.ok && f.exact
	deadline := time.tick_now()
	for !exact && time.tick_since(deadline) < 5 * time.Second {
		time.sleep(2 * time.Millisecond)
		f = src.request(src.data, clip, 0, target, .Nearest)
		exact = f.ok && f.exact
		src.release(src.data, clip, 0)
	}
	testing.expect(t, exact)
	testing.expect_value(t, f.index, int(target * info.fps))
	_ = om.Video_Wait.Nearest
}

// A preview playing into a clip off a keyframe: `.Nearest` requests arrive
// faster than the seek decodes (back from the keyframe), each a little
// later. They must wait for the seek in flight rather than restart it, or
// no frame ever lands and the clip stays blank (the suite's later cuts).
@(test)
test_video_nearest_seek_lands_while_playing :: proc(t: ^testing.T) {
	path := fixture("clip_high.mp4")
	if path == "" {
		testing.fail_now(t, "missing testdata fixture")
	}
	d: Video_Decoders
	video_decoders_init(&d, native = true)
	defer video_decoders_destroy(&d)
	src := video_source(&d)
	sync.lock(&vulkan_start)
	clip, info, _, _ := src.open(src.data, path)
	sync.unlock(&vulkan_start)
	start := 0.45 // keyframes every 0.5 s: the seek decodes 13 frames
	// Twenty preview frames asked before the seek can finish restart it
	// at most once (the first request starts it).
	for k in 0 ..< 20 {
		src.prefetch(src.data, clip, 0, start + f64(k) / 60)
	}
	w := d.workers[clip][0]
	sync.mutex_lock(&w.mutex)
	restarts := w.generation
	sync.mutex_unlock(&w.mutex)
	testing.expectf(t, restarts <= 2, "the seek restarted %d times", restarts)
	began := time.tick_now()
	shown := -1
	for shown < 0 && time.tick_since(began) < 3 * time.Second {
		// Playback at a quarter speed, asked as fast as the caller can.
		at := start + time.duration_seconds(time.tick_since(began)) / 4
		src.prefetch(src.data, clip, 0, at)
		f := src.request(src.data, clip, 0, at, .Nearest)
		if f.ok {
			shown = f.index
		}
		src.release(src.data, clip, 0)
	}
	testing.expectf(t, shown >= int(start * info.fps), "no frame landed while playing from %.2f s (got %d)", start, shown)
}

@(private = "file")
checksum :: proc(b: []u8) -> u64 {
	h: u64 = 1469598103934665603
	for x in b {
		h = (h ~ u64(x)) * 1099511628211
	}
	return h
}

// Failures are codes with fields: a file that is not a video, and an
// encoder asked for odd dimensions.
@(test)
test_errors :: proc(t: ^testing.T) {
	d: Video_Decoders
	video_decoders_init(&d, native = true)
	defer video_decoders_destroy(&d)
	src := video_source(&d)
	// This source file.
	sync.lock(&vulkan_start)
	clip, _, why, err := src.open(src.data, #location().file_path)
	sync.unlock(&vulkan_start)
	testing.expect_value(t, clip, -1)
	testing.expect_value(t, err, om.Error.Video_Decode)
	testing.expect_value(t, why.code, om.Error.Video_Decode)
	testing.expect(t, why.cause != "")

	e: Encoder
	defer destroy(&e)
	testing.expect_value(t, open(&e, "odd.mp4", 641, 361, 30), Error.Odd_Size)
	testing.expect_value(t, error_message(e.failure, context.temp_allocator), "4:2:0 video needs even dimensions, got 641x361")
}

// The frame's planes, summed in order.
frame_checksum :: proc(f: om.Video_Frame) -> u64 {
	h: u64 = 0
	for p in f.planes {
		h = h * 31 + checksum(p)
	}
	return h
}

// AV1, oicut's own encoder in every build: frames written at the default
// draft-free quantizer read back at the size and count written, close to
// what went in, and the same by seek as in order.
@(test)
test_av1_round_trip :: proc(t: ^testing.T) {
	W, H, N :: 128, 96, 24
	tmp := os.get_env("TMPDIR", context.temp_allocator)
	path := fmt.tprintf("%s/onimite_av1_test.mp4", tmp if tmp != "" else "/tmp")
	defer os.remove(path)

	// A diagonal gradient moving a pixel a frame, flat grey chroma.
	frames := make([]u8, i420_size(W, H) * N)
	defer delete(frames)
	for i in 0 ..< N {
		f := frames[i * i420_size(W, H):][:i420_size(W, H)]
		for y in 0 ..< H {
			for x in 0 ..< W {
				f[y * W + x] = u8(16 + (x + y + i) * 2 % 200)
			}
		}
		for &c in f[W * H:] {
			c = 128
		}
	}

	e: Encoder
	testing.expect_value(t, open(&e, path, W, H, 30, {codec = .AV1, qp = 23}), nil)
	for i in 0 ..< N {
		testing.expect_value(t, write_i420(&e, frames[i * i420_size(W, H):][:i420_size(W, H)], W), nil)
	}
	testing.expect_value(t, close(&e), nil)
	destroy(&e)

	d: Video_Decoders
	video_decoders_init(&d, native = true)
	defer video_decoders_destroy(&d)
	src := video_source(&d)
	sync.lock(&vulkan_start)
	clip, info, why, err := src.open(src.data, path)
	sync.unlock(&vulkan_start)
	testing.expectf(t, err == nil && clip >= 0, "%v", why)
	testing.expect_value(t, info.width, W)
	testing.expect_value(t, info.height, H)
	testing.expect_value(t, info.frames, N)

	sums: [N]u64
	for i in 0 ..< N {
		f := src.request(src.data, clip, 0, (f64(i) + 0.5) / info.fps, .Block)
		testing.expect(t, f.ok && f.index == i)
		sums[i] = frame_checksum(f)
		// Luma within a few levels of the source on average.
		want := frames[i * i420_size(W, H):][:W * H]
		diff := 0
		for v, k in f.planes[0][:W * H] {
			diff += abs(int(v) - int(want[k]))
		}
		testing.expectf(t, f64(diff) / (W * H) < 2, "frame %d: mean luma error %.2f", i, f64(diff) / (W * H))
		src.release(src.data, clip, 0)
	}
	for i in ([?]int{17, 2, 23, 0, 11}) {
		f := src.request(src.data, clip, 0, (f64(i) + 0.5) / info.fps, .Block)
		testing.expectf(t, f.ok && f.index == i && frame_checksum(f) == sums[i], "frame %d differs after seeking", i)
		src.release(src.data, clip, 0)
	}
}

// VP9 WebM, oicut's own encoder in every build: a transparent video keeps
// its alpha (straight, as VP9 carries it) and its sound (Opus), and reads
// back with every frame, the alpha where the picture was drawn and clear
// elsewhere.
@(test)
test_vp9_transparent_round_trip :: proc(t: ^testing.T) {
	W, H, N, S :: 128, 96, 24, 32
	tmp := os.get_env("TMPDIR", context.temp_allocator)
	path := fmt.tprintf("%s/onimite_vp9_test.webm", tmp if tmp != "" else "/tmp")
	defer os.remove(path)

	// A premultiplied opaque square moving two pixels a frame over nothing.
	rgba := make([]u8, W * H * 4)
	defer delete(rgba)
	frame := make([]u8, i420_size(W, H, alpha = true))
	defer delete(frame)
	scratch: Alpha_Scratch
	defer alpha_scratch_destroy(&scratch)
	mix := make([]f32, om.MIX_RATE * 2 * N / 30)
	defer delete(mix)
	for &v, k in mix {
		v = 0.25 if k / 2 % 100 < 50 else -0.25
	}

	e: Encoder
	testing.expect_value(t, open(&e, path, W, H, 30, {codec = .VP9, qp = 23, audio = true, transparent = true}), nil)
	testing.expect_value(t, write_audio(&e, mix), nil)
	for i in 0 ..< N {
		x0 := 8 + 2 * i
		for y in 0 ..< H {
			for x in 0 ..< W {
				inside := x >= x0 && x < x0 + S && y >= 32 && y < 32 + S
				px := [4]u8{200, 60, 40, 255} if inside else {}
				copy(rgba[(y * W + x) * 4:][:4], px[:])
			}
		}
		rgba_to_i420a(rgba, W, H, frame, &scratch)
		testing.expect_value(t, write_i420(&e, frame, W), nil)
	}
	testing.expect_value(t, close(&e), nil)
	destroy(&e)

	d: Video_Decoders
	video_decoders_init(&d, native = true)
	defer video_decoders_destroy(&d)
	src := video_source(&d)
	sync.lock(&vulkan_start)
	clip, info, why, err := src.open(src.data, path)
	sync.unlock(&vulkan_start)
	testing.expectf(t, err == nil && clip >= 0, "%v", why)
	testing.expect_value(t, info.width, W)
	testing.expect_value(t, info.height, H)
	testing.expect_value(t, info.frames, N)
	testing.expect(t, info.sound, "the WebM has no sound track")
	testing.expect(t, info.format.alpha, "the WebM has no alpha")
	for i in ([?]int{0, 11, 23}) {
		f := src.request(src.data, clip, 0, (f64(i) + 0.5) / info.fps, .Block)
		testing.expect(t, f.ok && f.index == i)
		alpha := f.planes[3]
		testing.expectf(t, len(alpha) == W * H, "frame %d: alpha plane of %d bytes", i, len(alpha))
		if len(alpha) == W * H {
			in_square := int(alpha[(32 + S / 2) * W + 8 + 2 * i + S / 2])
			clear := int(alpha[(H - 4) * W + W - 4])
			testing.expectf(t, in_square > 240 && clear < 16, "frame %d: alpha %d in the square, %d outside", i, in_square, clear)
		}
		src.release(src.data, clip, 0)
	}
}

// A clip decodes while something holds it: each open is a hold and each
// close lets one go. Two clip tables naming the same file share its decoder
// (a reload keeps its threads); the last to go stops its threads and frees
// its frames, and its handle is never given again.
@(test)
test_video_clip_goes_when_nothing_holds_it :: proc(t: ^testing.T) {
	path := fixture("clip_high.mp4")
	if path == "" {
		testing.fail_now(t, "missing testdata fixture")
	}
	d: Video_Decoders
	video_decoders_init(&d, native = true)
	defer video_decoders_destroy(&d)
	src := video_source(&d)
	old, next: om.Video_Clips
	old.source, next.source = src, src
	sync.lock(&vulkan_start)
	testing.expect(t, om.video_clips_add(&old, "a.mp4", path) == nil)
	sync.unlock(&vulkan_start)
	testing.expect(t, om.video_clips_add(&next, "a.mp4", path) == nil)
	clip := old.handles[0]
	testing.expect(t, clip >= 0 && next.handles[0] == clip)
	testing.expect_value(t, d.refs[clip], 2)
	for stream in 0 ..< 2 {
		f := src.request(src.data, clip, stream, 0.5, .Block)
		testing.expect(t, f.ok)
		src.release(src.data, clip, stream)
	}
	testing.expect(t, d.workers[clip][1] != nil && d.workers[clip][1].thread != nil)

	// The old table goes: the next one still decodes the clip.
	om.video_clips_destroy(&old)
	testing.expect_value(t, d.refs[clip], 1)
	f := src.request(src.data, clip, 0, 1.0, .Block)
	testing.expect(t, f.ok)
	src.release(src.data, clip, 0)

	// The last goes: its streams stop and go, and nothing answers for it.
	om.video_clips_destroy(&next)
	testing.expect_value(t, d.refs[clip], 0)
	testing.expect(t, d.workers[clip] == [CLIP_STREAMS]^Clip_Worker{})
	gone := src.request(src.data, clip, 0, 1.0, .Block)
	testing.expect(t, !gone.ok)
	src.release(src.data, clip, 0)
	src.close(src.data, clip) // one close too many is ignored
	testing.expect_value(t, d.refs[clip], 0)

	// The file opened again is a new clip.
	again: om.Video_Clips
	again.source = src
	defer om.video_clips_destroy(&again)
	testing.expect(t, om.video_clips_add(&again, "a.mp4", path) == nil)
	testing.expect(t, again.handles[0] >= 0 && again.handles[0] != clip)
	f = src.request(src.data, again.handles[0], 0, 0.5, .Block)
	testing.expect(t, f.ok)
	src.release(src.data, again.handles[0], 0)
}
