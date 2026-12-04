package onimite_encode

import "core:mem"
import "core:os"
import "core:reflect"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import native "deps:oicut/media/native"
import video "deps:oicut/video"
import vg "deps:ovg"
import om "../onimite"

// Video clip decoding for onimite' `Video_Source`: per clip, a stream per
// playhead (the n-th use of the clip in a frame is stream n), each a
// background thread that owns an oicut `video.Reader` and fills a small
// ring of frames ahead of the requested time, as the decoder's planes (GPU
// renders convert them on the GPU; software ones with `to_rgba`). Requests
// take frames from the ring without decoding on the caller's thread; a
// request outside what the ring can reach soon restarts the thread at the
// new time (the latest request wins, checked between frames), and one just
// behind it (playing backwards) decodes a chunk before it to serve back.

// Streams a clip can have: playheads in one frame beyond this share the last.
CLIP_STREAMS :: 4
// Ring slots: going forwards a stream fills FORWARD_SLOTS ahead; backwards
// a chunk of CLIP_RING_SLOTS - 2 frames (one more for its end, one leased).
CLIP_RING_SLOTS :: 32
FORWARD_SLOTS :: 6
// A request this far behind the oldest decoded frame (or less) is playing
// backwards: a chunk before it, not a seek to it.
REVERSE_REACH_SECONDS :: 2.0
// A request this far past the newest decoded frame seeks instead of
// decoding forward to it.
SEEK_AHEAD_SECONDS :: 1.0
// A blocked request with no progress this long restarts decoding at its time.
BLOCK_RESEEK :: 2 * time.Second

Video_Decoders :: struct {
	mutex:   sync.Mutex,
	// A clip's streams by handle; stream 0 is opened with the clip, the
	// others on their first use. Stable pointers: workers are shared with
	// their threads.
	workers: [dynamic][CLIP_STREAMS]^Clip_Worker,
	// By handle: the opens not closed yet (vs_close). At 0 the clip's
	// streams stop and go; its handle is never given again.
	refs:    [dynamic]int,
	// Decode with oicut's native codecs where this build has them
	// (`native_decodes`) rather than the system's. Backward seeks cost ~5 ms
	// native against 27-40 ms on Vulkan, so interactive previews set it;
	// exports keep hardware decoding. Read when a clip's thread starts.
	native:  bool,
	// Active GPU renderer workers upload decoded planes for directly
	// (`video_decoders_bind` / `video_decoders_unbind`).
	vgr:        ^vg.Renderer,
	vgr_is_gpu: bool,
	vgr_gen:    u64,
}

Clip_Slot_State :: enum u8 {
	Empty,
	Ready,
	Leased,
}

// One clip. Fields under "shared" are guarded by `mutex`; the reader and
// buffers it decodes into belong to the thread.
Clip_Worker :: struct {
	// The opener's allocator; the decode thread allocates with it too, so
	// whoever frees (the opener, at destroy) frees what the thread made.
	allocator:  mem.Allocator,
	path:       string,
	stamp:      [2]i64,
	owner:      ^Video_Decoders,
	info:       video.Video_Info,
	format:     om.Video_Format,
	fps:        f64,
	frame_dur:  f64,
	has_audio:  bool,
	reader:     video.Reader,
	thread:     ^thread.Thread,

	// shared
	mutex:      sync.Mutex,
	work:       sync.Cond, // wakes the thread
	ready:      sync.Cond, // wakes waiting requests
	made_cond:  sync.Cond, // wakes unbind waiting on worker's make_image
	target:     f64,
	generation: u64,
	stop:       bool,
	eos:        bool, // decoded to the end since the last seek
	// A seek is asked for or decoding and hasn't landed a frame yet, and
	// the time it seeks to. Requests just after it wait for it rather than
	// restart it: a seek off a keyframe takes longer than a preview frame,
	// and restarting it on every request would never land one.
	seeking:    bool,
	seek_to:    f64,
	// Playing backwards: the chunk being decoded or served, [chunk_lo,
	// chunk_hi], and whether it is complete (the thread then waits rather
	// than decode past it). `capacity`: the slots it may fill.
	chunk:      bool,
	chunk_lo:   f64,
	chunk_hi:   f64,
	chunk_done: bool,
	capacity:   int,
	failed:     bool,
	failure:    om.Video_Failure,
	// The ring: parallel arrays.
	state:      [CLIP_RING_SLOTS]Clip_Slot_State,
	time:       [CLIP_RING_SLOTS]f64, // the frame shows over [time, end)
	seconds:    [CLIP_RING_SLOTS]f64, // its own timestamp
	end:        [CLIP_RING_SLOTS]f64,
	// The end is the next frame's time (or the clip's end), not a guess.
	final:      [CLIP_RING_SLOTS]bool,
	index:      [CLIP_RING_SLOTS]int,
	// Each slot's planes (Y', Cb, Cr, alpha) in its own buffer, grown on
	// its first frame.
	buffers:    [CLIP_RING_SLOTS][dynamic]u8,
	planes:     [CLIP_RING_SLOTS][4][]u8,
	leased:     int, // slot lent to the caller, or -1
	// Worker GPU image upload state (bound renderer `maker_vgr`).
	maker:        vg.Image_Maker,
	maker_vgr:    ^vg.Renderer,
	maker_gen:    u64,
	making:       bool,
	dev_planes:   [CLIP_RING_SLOTS][4]vg.Image,
	dev_gen:      [CLIP_RING_SLOTS]u64,
	reuse_planes: [dynamic][4]vg.Image,
}

video_decoders_init :: proc(d: ^Video_Decoders, native := false) {
	d.workers = make([dynamic][CLIP_STREAMS]^Clip_Worker)
	d.refs = make([dynamic]int)
	d.native = native
}

// Stops every decode thread and frees the clips.
video_decoders_destroy :: proc(d: ^Video_Decoders) {
	if vgr := d.vgr; vgr != nil {
		video_decoders_unbind(d, vgr)
	}
	for streams in d.workers {
		clip_streams_free(streams, nil)
	}
	delete(d.workers)
	delete(d.refs)
	d^ = {}
}

// Binds decode workers to upload decoded frame planes onto `vgr` when `is_gpu`.
video_decoders_bind :: proc(d: ^Video_Decoders, vgr: ^vg.Renderer, is_gpu: bool) {
	sync.mutex_lock(&d.mutex)
	old := d.vgr
	sync.mutex_unlock(&d.mutex)
	if old != nil && old != vgr {
		video_decoders_unbind(d, old)
	}
	sync.mutex_lock(&d.mutex)
	d.vgr = vgr
	d.vgr_is_gpu = is_gpu
	d.vgr_gen += 1
	sync.mutex_unlock(&d.mutex)
}

// Detaches `vgr` from decode workers before `vg.renderer_destroy(vgr)`, waiting
// for any in-flight worker `make_image` calls and retiring pending images.
video_decoders_unbind :: proc(d: ^Video_Decoders, vgr: ^vg.Renderer) {
	if vgr == nil {
		return
	}
	sync.mutex_lock(&d.mutex)
	if d.vgr != vgr {
		sync.mutex_unlock(&d.mutex)
		return
	}
	d.vgr = nil
	d.vgr_is_gpu = false
	d.vgr_gen += 1
	workers := make([dynamic]^Clip_Worker, 0, len(d.workers), context.temp_allocator)
	for streams in d.workers {
		for w in streams {
			if w != nil {
				append(&workers, w)
			}
		}
	}
	sync.mutex_unlock(&d.mutex)

	for w in workers {
		sync.mutex_lock(&w.mutex)
		for w.making {
			sync.cond_wait(&w.made_cond, &w.mutex)
		}
		had_maker := w.maker_vgr == vgr
		maker := w.maker
		dev_planes := w.dev_planes
		reuse_copy := make([][4]vg.Image, len(w.reuse_planes), context.temp_allocator)
		copy(reuse_copy, w.reuse_planes[:])
		w.dev_planes = {}
		w.dev_gen = {}
		clear(&w.reuse_planes)
		w.maker = {}
		w.maker_vgr = nil
		w.maker_gen = 0
		sync.mutex_unlock(&w.mutex)
		if had_maker {
			for planes in dev_planes {
				for dev in planes {
					vg.image_destroy(vgr, dev)
				}
			}
			for planes in reuse_copy {
				for dev in planes {
					vg.image_destroy(vgr, dev)
				}
			}
			vg.image_maker_destroy(&maker)
		}
	}
}

// Stops a clip's decode threads and frees its streams.
@(private = "file")
clip_streams_free :: proc(streams: [CLIP_STREAMS]^Clip_Worker, vgr: ^vg.Renderer) {
	for w in streams {
		if w == nil {
			continue
		}
		if w.thread != nil {
			sync.mutex_lock(&w.mutex)
			w.stop = true
			sync.cond_broadcast(&w.work)
			sync.mutex_unlock(&w.mutex)
			thread.join(w.thread)
			thread.destroy(w.thread)
		}
		if vgr != nil && w.maker_vgr == vgr {
			for planes in w.dev_planes {
				for dev in planes {
					vg.image_destroy(vgr, dev)
				}
			}
			for planes in w.reuse_planes {
				for dev in planes {
					vg.image_destroy(vgr, dev)
				}
			}
			vg.image_maker_destroy(&w.maker)
		}
		delete(w.reuse_planes)
		video.close_reader(&w.reader)
		for b in w.buffers {
			delete(b)
		}
		delete(w.path, w.allocator)
		free(w, w.allocator)
	}
}

// The `Video_Source` for onimite' media.
video_source :: proc(d: ^Video_Decoders) -> om.Video_Source {
	return {
		data          = d,
		open          = vs_open,
		request       = vs_request,
		release       = vs_release,
		close         = vs_close,
		prefetch      = vs_prefetch,
		to_rgba       = vs_to_rgba,
		take_images   = vs_take_images,
		return_images = vs_return_images,
	}
}

// One open of `clip` let go: the last stops its threads and frees it (off
// the table's lock, as joining waits for a decode).
@(private = "file")
vs_close :: proc(data: rawptr, clip: int) {
	d := (^Video_Decoders)(data)
	sync.mutex_lock(&d.mutex)
	if clip < 0 || clip >= len(d.refs) || d.refs[clip] <= 0 {
		sync.mutex_unlock(&d.mutex)
		return
	}
	d.refs[clip] -= 1
	if d.refs[clip] > 0 {
		sync.mutex_unlock(&d.mutex)
		return
	}
	streams := d.workers[clip]
	d.workers[clip] = {}
	vgr := d.vgr
	sync.mutex_unlock(&d.mutex)
	clip_streams_free(streams, vgr)
}

@(private = "file")
vs_open :: proc(data: rawptr, path: string) -> (clip: int, info: om.Video_Info, why: om.Video_Failure, err: om.Error) {
	d := (^Video_Decoders)(data)
	stamp: [2]i64
	stamped := false
	if fi, stat_err := os.stat(path, context.temp_allocator); stat_err == nil {
		stamp = {fi.size, time.to_unix_nanoseconds(fi.modification_time)}
		stamped = true
	}
	if stamped {
		sync.mutex_lock(&d.mutex)
		for streams, idx in d.workers {
			if first := streams[0]; first != nil && first.path == path && first.stamp == stamp {
				v := first.info
				info = {v.width, v.height, v.duration, first.fps, v.frame_count, v.rotation, first.has_audio, first.format}
				d.refs[idx] += 1
				sync.mutex_unlock(&d.mutex)
				return idx, info, {}, nil
			}
		}
		sync.mutex_unlock(&d.mutex)
	}
	w := new(Clip_Worker)
	w.allocator = context.allocator
	w.path = strings.clone(path)
	w.stamp = stamp
	w.owner = d
	w.leased = -1
	w.capacity = FORWARD_SLOTS
	cfg := video.Reader_Config {
		preference          = .Automatic,
		// ovg composites premultiplied, and SkSL children `.eval` it.
		premultiplied_alpha = true,
	}
	if e := video.open_reader(&w.reader, path, cfg); e != .None {
		why = decode_failure(e, w.reader.error_detail)
		video.close_reader(&w.reader)
		delete(w.path)
		free(w)
		return -1, {}, why, why.code
	}
	if w.reader.video_index < 0 {
		video.close_reader(&w.reader)
		delete(w.path)
		free(w)
		return -1, {}, {code = .No_Video_Track}, .No_Video_Track
	}
	v := w.reader.video
	if !v.decodable {
		// No decoder admits the track (probed at open): found when the
		// media loads, not at the first frame drawn.
		why = decode_failure(.Unsupported, w.reader.error_detail)
		video.close_reader(&w.reader)
		delete(w.path)
		free(w)
		return -1, {}, why, why.code
	}
	w.info = v
	w.format = clip_format(&w.reader, path, cfg)
	fps := f64(v.fps_num) / f64(max(v.fps_den, 1)) if v.fps_num > 0 else 30
	w.fps = fps
	w.frame_dur = 1 / fps
	w.has_audio = w.reader.audio.track >= 0
	sync.mutex_lock(&d.mutex)
	clip = len(d.workers)
	append(&d.workers, [CLIP_STREAMS]^Clip_Worker{w, nil, nil, nil})
	append(&d.refs, 1)
	sync.mutex_unlock(&d.mutex)
	return clip, {v.width, v.height, v.duration, fps, v.frame_count, v.rotation, w.has_audio, w.format}, {}, nil
}

// How the clip's planes read. The header says it all except, for VP9, the
// bit depth and, with alpha, whether colour is premultiplied by it: then the
// first frame is decoded to see, and the reader opened again.
@(private = "file")
clip_format :: proc(r: ^video.Reader, path: string, cfg: video.Reader_Config) -> om.Video_Format {
	v := r.video
	f := om.Video_Format {
		bit_depth     = v.bit_depth,
		monochrome    = v.chroma == .Monochrome,
		alpha         = v.has_alpha,
		matrix_coeffs = v.color.matrix_coeffs,
		transfer      = v.color.transfer,
		primaries     = v.color.primaries,
		full_range    = v.color.full_range,
	}
	#partial switch v.chroma {
	case .YUV420:
		f.shift_x, f.shift_y = 1, 1
	case .YUV422:
		f.shift_x = 1
	}
	if v.bit_depth == 0 || v.has_alpha {
		if p, err := video.read_planar(r, []u8{}); err == .Output_Too_Small {
			f.bit_depth = p.bit_depth
			f.alpha = p.alpha_stride > 0
			f.alpha_premultiplied = p.alpha_premultiplied
		}
		video.close_reader(r)
		_ = video.open_reader(r, path, cfg)
	}
	f.bit_depth = max(f.bit_depth, 8)
	f.wide = f.bit_depth > 8
	return f
}

// The CPU conversion (software renders): oicut's own, from the planes.
@(private = "file")
vs_to_rgba :: proc(data: rawptr, frame: om.Video_Frame, out: []u8) {
	f := frame.format
	bytes := 2 if f.wide else 1
	p := video.Planar {
		width               = frame.width,
		height              = frame.height,
		bit_depth           = f.bit_depth,
		storage_bits        = 8 * bytes,
		color               = {primaries = f.primaries, transfer = f.transfer, matrix_coeffs = f.matrix_coeffs, full_range = f.full_range},
		alpha_premultiplied = f.alpha_premultiplied,
		chroma              = .Monochrome if f.monochrome else .YUV444 if f.shift_x == 0 else .YUV422 if f.shift_y == 0 else .YUV420,
	}
	at := 0
	planes := 1 if f.monochrome else 3
	contiguous := len(frame.planes[0]) > 0
	base := raw_data(frame.planes[0])
	for i in 0 ..< planes {
		w, _ := om.video_plane_size(f, frame.width, frame.height, i)
		p.strides[i] = w * bytes
		p.offsets[i] = at
		n := len(frame.planes[i])
		contiguous &&= n == 0 || uintptr(raw_data(frame.planes[i])) == uintptr(base) + uintptr(at)
		at += n
	}
	if len(frame.planes[3]) > 0 {
		p.alpha_stride = frame.width * bytes
		p.alpha_offset = at
		n := len(frame.planes[3])
		contiguous &&= uintptr(raw_data(frame.planes[3])) == uintptr(base) + uintptr(at)
		at += n
	}
	p.size = at
	src: []u8
	if contiguous {
		src = base[:at]
	} else {
		buf := make([]u8, at, context.temp_allocator)
		for i in 0 ..< planes {
			copy(buf[p.offsets[i]:], frame.planes[i])
		}
		if len(frame.planes[3]) > 0 {
			copy(buf[p.alpha_offset:], frame.planes[3])
		}
		src = buf
	}
	_ = video.planar_to_rgba(p, src, out, premultiplied = true)
}

// oicut's error as the core's failure: its name and detail (static strings).
@(private = "file")
decode_failure :: proc(e: video.Error, detail: string) -> om.Video_Failure {
	return {code = .Video_Decode, cause = reflect.enum_string(e), detail = detail}
}

// Stream `stream` of clip `clip`, opened on its first use (another reader
// of the clip's file, set up as stream 0's was).
@(private = "file")
worker_of :: proc(d: ^Video_Decoders, clip: int, stream: int) -> ^Clip_Worker {
	sync.mutex_lock(&d.mutex)
	defer sync.mutex_unlock(&d.mutex)
	if clip < 0 || clip >= len(d.workers) {
		return nil
	}
	streams := &d.workers[clip]
	k := clamp(stream, 0, CLIP_STREAMS - 1)
	if streams[0] == nil {
		return nil // closed
	}
	if streams[k] == nil {
		first := streams[0]
		context.allocator = first.allocator
		w := new(Clip_Worker)
		w^ = {allocator = first.allocator, owner = d, leased = -1, capacity = FORWARD_SLOTS}
		w.path = strings.clone(first.path)
		w.info, w.format, w.fps, w.frame_dur, w.has_audio = first.info, first.format, first.fps, first.frame_dur, first.has_audio
		if video.open_reader(&w.reader, w.path, first.reader.config) != .None {
			video.close_reader(&w.reader)
			delete(w.path)
			free(w)
			return first
		}
		streams[k] = w
	}
	return streams[k]
}

// The ready slot showing time `t`, or -1. With `exact`, only a frame whose
// end is known (the next frame is decoded): until then a guessed end could
// claim a time the next frame shows, depending on how far decoding got.
// Call with the mutex held.
@(private = "file")
slot_at :: proc(w: ^Clip_Worker, t: f64, exact := false) -> int {
	last := -1
	for s in 0 ..< CLIP_RING_SLOTS {
		if w.state[s] == .Empty {
			continue
		}
		if t >= w.time[s] && t < w.end[s] && (w.final[s] || !exact) {
			return s
		}
		if last < 0 || w.time[s] > w.time[last] {
			last = s
		}
	}
	// The clip's final frame stays on screen through its end.
	if w.eos && last >= 0 && t >= w.time[last] {
		return last
	}
	return -1
}

// Restarts decoding at `t`. Call with the mutex held.
@(private = "file")
seek_locked :: proc(w: ^Clip_Worker, t: f64) {
	w.generation += 1
	w.seeking = true
	w.seek_to = t
}

// Moves the thread's target to `t`, restarting it if the ring can't reach
// `t` soon: just behind it (backwards), a chunk before `t`. Starts the
// thread on first use. Call with the mutex held.
@(private = "file")
retarget :: proc(w: ^Clip_Worker, t: f64) {
	w.target = t
	if w.chunk && t > w.chunk_hi {
		// forwards again past the chunk: decoding goes on from where it
		// stopped (a seek below if that is too far)
		w.chunk, w.chunk_done, w.capacity = false, false, FORWARD_SLOTS
	}
	if slot_at(w, t) < 0 {
		lo, hi := max(f64), min(f64)
		any := false
		for s in 0 ..< CLIP_RING_SLOTS {
			if w.state[s] != .Empty {
				lo = min(lo, w.time[s])
				hi = max(hi, w.end[s])
				any = true
			}
		}
		in_chunk := w.chunk && t >= w.chunk_lo && t <= w.chunk_hi
		backwards := any && t < lo && t >= lo - REVERSE_REACH_SECONDS
		far := !any || t < lo || t > hi + SEEK_AHEAD_SECONDS || (w.eos && !w.chunk)
		coming := w.seeking && (in_chunk || (!w.chunk && t >= w.seek_to && t <= w.seek_to + SEEK_AHEAD_SECONDS))
		switch {
		case coming:
		case backwards:
			// the frames before `t`, decoded forwards and served backwards
			w.chunk, w.chunk_done, w.capacity = true, false, CLIP_RING_SLOTS
			w.chunk_hi = t
			w.chunk_lo = max(t - f64(CLIP_RING_SLOTS - 3) * w.frame_dur, 0)
			seek_locked(w, w.chunk_lo)
		case far:
			w.chunk, w.chunk_done, w.capacity = false, false, FORWARD_SLOTS
			seek_locked(w, t)
		}
	}
	if w.thread == nil {
		w.thread = thread.create_and_start_with_poly_data(w, worker_run)
	}
	sync.cond_broadcast(&w.work)
}

@(private = "file")
vs_prefetch :: proc(data: rawptr, clip: int, stream: int, seconds: f64) {
	w := worker_of((^Video_Decoders)(data), clip, stream)
	if w == nil {
		return
	}
	sync.mutex_lock(&w.mutex)
	retarget(w, seconds)
	sync.mutex_unlock(&w.mutex)
}

@(private = "file")
vs_request :: proc(data: rawptr, clip: int, stream: int, seconds: f64, wait: om.Video_Wait) -> (f: om.Video_Frame) {
	w := worker_of((^Video_Decoders)(data), clip, stream)
	if w == nil {
		return
	}
	sync.mutex_lock(&w.mutex)
	defer sync.mutex_unlock(&w.mutex)
	release_locked(w)
	retarget(w, seconds)
	s := slot_at(w, seconds, wait == .Block)
	exact := s >= 0
	if s < 0 && wait == .Block {
		for s < 0 && !w.failed && !(w.eos && !w.seeking) {
			if !sync.cond_wait_with_timeout(&w.ready, &w.mutex, BLOCK_RESEEK) {
				// No frame for this time arrived: restart decoding at it rather
				// than wait on a ring that can't reach it.
				w.chunk, w.chunk_done, w.capacity = false, false, FORWARD_SLOTS
				seek_locked(w, seconds)
				sync.cond_broadcast(&w.work)
			}
			s = slot_at(w, seconds, true)
		}
		exact = s >= 0
	} else if s < 0 {
		// The nearest decoded frame: the latest at or before `seconds`, else
		// the earliest after it.
		for k in 0 ..< CLIP_RING_SLOTS {
			if w.state[k] == .Empty {continue}
			if s < 0 {
				s = k
				continue
			}
			before, best_before := w.time[k] <= seconds, w.time[s] <= seconds
			switch {
			case before && !best_before:
				s = k
			case before && best_before && w.time[k] > w.time[s]:
				s = k
			case !before && !best_before && w.time[k] < w.time[s]:
				s = k
			}
		}
	}
	if s < 0 {
		if w.failed {
			f.failure = w.failure
		}
		return
	}
	w.state[s] = .Leased
	w.leased = s
	return {w.planes[s], w.format, w.info.width, w.info.height, w.index[s], w.seconds[s], exact, true, {}}
}

@(private = "file")
release_locked :: proc(w: ^Clip_Worker) {
	if w.leased >= 0 {
		w.state[w.leased] = .Ready
		w.leased = -1
		// A freed slot may be what the thread waits for.
		sync.cond_broadcast(&w.work)
	}
}

@(private = "file")
vs_release :: proc(data: rawptr, clip: int, stream: int) {
	w := worker_of((^Video_Decoders)(data), clip, stream)
	if w == nil {
		return
	}
	sync.mutex_lock(&w.mutex)
	release_locked(w)
	sync.mutex_unlock(&w.mutex)
}

// Whether oicut decodes `codec` natively in this build: ProRes, VP9 and AV1
// always, H.264 and H.265 only with -define:OICUT_PATENTED=true.
@(private = "file")
vs_take_images :: proc(data: rawptr, clip, stream: int, vgr_raw: rawptr) -> (planes: [4]vg.Image, ok: bool) {
	vgr := (^vg.Renderer)(vgr_raw)
	if vgr == nil {
		return
	}
	w := worker_of((^Video_Decoders)(data), clip, stream)
	if w == nil {
		return
	}
	sync.mutex_lock(&w.mutex)
	defer sync.mutex_unlock(&w.mutex)
	s := w.leased
	if s < 0 || w.maker_vgr != vgr || w.dev_gen[s] != w.maker_gen || w.dev_planes[s][0].info.width == 0 {
		return
	}
	planes = w.dev_planes[s]
	w.dev_planes[s] = {}
	w.dev_gen[s] = 0
	return planes, true
}

@(private = "file")
vs_return_images :: proc(data: rawptr, clip, stream: int, vgr_raw: rawptr, planes: [4]vg.Image) {
	vgr := (^vg.Renderer)(vgr_raw)
	w := worker_of((^Video_Decoders)(data), clip, stream)
	if w != nil {
		sync.mutex_lock(&w.mutex)
		keep := vgr != nil && w.maker_vgr == vgr
		if keep {
			context.allocator = w.allocator
			append(&w.reuse_planes, planes)
		}
		sync.mutex_unlock(&w.mutex)
		if keep {
			return
		}
	}
	if vgr != nil {
		for dev in planes {
			vg.image_destroy(vgr, dev)
		}
	}
}

@(private = "file")
native_decodes :: proc "contextless" (codec: video.Video_Codec) -> bool {
	switch codec {
	case .H264:
		return native.OICUT_NATIVE_H264
	case .H265:
		return native.OICUT_NATIVE_H265
	case .ProRes, .VP9, .AV1:
	}
	return true
}

// ---- the decode thread ----------------------------------------------------------

@(private = "file")
worker_run :: proc(w: ^Clip_Worker) {
	context.allocator = w.allocator
	// The backend is chosen at the first decode, so this still applies.
	if w.owner.native && native_decodes(w.reader.video.codec) {
		w.reader.config.preference = .Native
		w.reader.preference = .Native
	}
	seen_gen: u64 = max(u64)
	for {
		sync.mutex_lock(&w.mutex)
		// Work: a seek, or a free slot to prefetch into.
		slot := -1
		for !w.stop {
			if w.generation != seen_gen {
				break
			}
			if !w.eos && !w.failed && !(w.chunk && w.chunk_done) {
				slot = free_slot(w)
				if slot >= 0 {
					break
				}
			}
			sync.cond_wait(&w.work, &w.mutex)
		}
		if w.stop {
			sync.mutex_unlock(&w.mutex)
			return
		}
		seek := w.generation != seen_gen
		gen := w.generation
		// where a seek lands: the request's time, or a chunk's start
		target := w.seek_to
		if seek {
			// Everything decoded so far is from the old position.
			for k in 0 ..< CLIP_RING_SLOTS {
				if w.state[k] == .Ready {
					w.state[k] = .Empty
					if w.dev_gen[k] == w.maker_gen && w.dev_planes[k][0].info.width > 0 {
						append(&w.reuse_planes, w.dev_planes[k])
						w.dev_planes[k] = {}
						w.dev_gen[k] = 0
					}
				}
			}
			w.eos = false
			slot = free_slot(w)
			seen_gen = gen
		}
		if slot >= 0 {
			w.state[slot] = .Empty
		}
		sync.mutex_unlock(&w.mutex)
		if slot < 0 {
			continue
		}

		// Decode without the lock.
		p: video.Planar
		err: video.Error
		if seek {
			p, err = video.read_planar_at(&w.reader, target, &w.buffers[slot])
		} else {
			p, err = video.read_planar(&w.reader, &w.buffers[slot])
		}
		if err == .None {
			slot_planes(w, slot, p)
			worker_make_slot_images(w, slot, p, gen)
		}

		sync.mutex_lock(&w.mutex)
		switch {
		case w.generation != gen:
		// A newer request moved on; drop this frame.
		case err == .End_Of_Stream:
			w.eos = true
			w.seeking = false
			// The newest frame lasts to the end of the clip.
			newest := -1
			for k in 0 ..< CLIP_RING_SLOTS {
				if w.state[k] != .Empty && (newest < 0 || w.time[k] > w.time[newest]) {
					newest = k
				}
			}
			if newest >= 0 {
				w.end[newest] = max(w.end[newest], w.info.duration)
				w.final[newest] = true
			}
		case err != .None:
			w.failed = true
			w.seeking = false
			w.failure = decode_failure(err, w.reader.error_detail)
		case:
			// The previous frame ends where this one starts.
			for k in 0 ..< CLIP_RING_SLOTS {
				if w.state[k] != .Empty && w.index[k] == p.index - 1 {
					w.end[k] = p.time
					w.final[k] = true
				}
			}
			w.seeking = false
			w.state[slot] = .Ready
			w.final[slot] = false
			w.time[slot] = p.time
			if seek {
				// The frame a seek lands on is the one on screen at the target,
				// even when the target precedes its timestamp (before the first
				// frame, or rounding to the nearest tick).
				w.time[slot] = min(p.time, target)
			}
			w.end[slot] = (max(p.time, target) if seek else p.time) + w.frame_dur
			w.index[slot] = p.index
			w.seconds[slot] = p.time
			if w.chunk && p.time > w.chunk_hi {
				// one frame past the chunk: its last frame's end is known
				w.chunk_done = true
			}
		}
		sync.cond_broadcast(&w.ready)
		sync.mutex_unlock(&w.mutex)
	}
}

// A slot to decode into: empty, or ready but already behind the target.
// Call with the mutex held.
@(private = "file")
free_slot :: proc(w: ^Clip_Worker) -> int {
	for k in 0 ..< w.capacity {
		if w.state[k] == .Empty {
			return k
		}
	}
	if w.chunk {
		// a chunk keeps what it decoded: it is served backwards
		return -1
	}
	oldest := -1
	for k in 0 ..< CLIP_RING_SLOTS {
		if w.state[k] == .Ready && w.end[k] <= w.target && (oldest < 0 || w.time[k] < w.time[oldest]) {
			oldest = k
		}
	}
	return oldest
}

// Points slot `slot`'s plane slices into its own buffer after a read_planar.
@(private = "file")
slot_planes :: proc(w: ^Clip_Worker, slot: int, p: video.Planar) {
	buf := w.buffers[slot][:]
	sh := 2 if p.chroma == .YUV420 else 1
	ch := (p.height + sh - 1) / sh
	w.planes[slot][0] = buf[p.offsets[0]:][:p.strides[0] * p.height]
	w.planes[slot][1] = buf[p.offsets[1]:][:p.strides[1] * ch] if p.strides[1] > 0 else nil
	w.planes[slot][2] = buf[p.offsets[2]:][:p.strides[2] * ch] if p.strides[2] > 0 else nil
	w.planes[slot][3] = buf[p.alpha_offset:][:p.alpha_stride * p.height] if p.alpha_stride > 0 else nil
}

// Uploads decoded slot planes on this worker thread when `w.owner` is bound
// to a GPU `vg.Renderer`.
@(private = "file")
worker_make_slot_images :: proc(w: ^Clip_Worker, slot: int, p: video.Planar, gen: u64) {
	d := w.owner
	sync.mutex_lock(&d.mutex)
	vgr := d.vgr
	vgr_gen := d.vgr_gen
	active := vgr != nil && d.vgr_is_gpu
	abort := false
	if active {
		sync.mutex_lock(&w.mutex)
		abort = w.generation != gen || w.stop
		if !abort {
			w.making = true
		}
		sync.mutex_unlock(&w.mutex)
	}
	sync.mutex_unlock(&d.mutex)
	if !active || abort {
		return
	}

	finish := proc(w: ^Clip_Worker) {
		sync.mutex_lock(&w.mutex)
		w.making = false
		sync.cond_broadcast(&w.made_cond)
		sync.mutex_unlock(&w.mutex)
	}

	if w.maker_vgr != vgr || w.maker_gen != vgr_gen {
		if vg.image_maker_init(&w.maker, vgr, w.allocator) != nil {
			finish(w)
			return
		}
		w.maker_vgr = vgr
		w.maker_gen = vgr_gen
	}

	reuse: [4]vg.Image
	sync.mutex_lock(&w.mutex)
	if w.dev_gen[slot] == vgr_gen && w.dev_planes[slot][0].info.width > 0 {
		reuse = w.dev_planes[slot]
		w.dev_planes[slot] = {}
		w.dev_gen[slot] = 0
	} else if len(w.reuse_planes) > 0 {
		reuse = pop(&w.reuse_planes)
	}
	sync.mutex_unlock(&w.mutex)

	sources: [4]vg.Image_Source
	for i in 0 ..< 4 {
		pw, ph := om.video_plane_size(w.format, p.width, p.height, i)
		if pw == 0 || len(w.planes[slot][i]) == 0 {
			continue
		}
		if w.format.wide {
			sources[i] = vg.image_source_gray16(w.planes[slot][i], u32(pw), u32(ph))
		} else {
			sources[i] = vg.image_source_gray(w.planes[slot][i], u32(pw), u32(ph))
		}
	}

	made: [4]vg.Image
	ok := true
	for i in 0 ..< 4 {
		if sources[i].format == {} {
			continue
		}
		dev, err := vg.make_image(&w.maker, sources[i], {}, reuse[i])
		reuse[i] = {}
		if err != nil {
			ok = false
		} else {
			made[i] = dev
		}
	}

	sync.mutex_lock(&w.mutex)
	if ok {
		w.dev_planes[slot] = made
		w.dev_gen[slot] = vgr_gen
	} else {
		// Stash any partially created images in `reuse_planes` so unbind/later
		// uploads reclaim them on the render thread instead of leaking.
		any := false
		for dev in made {
			if dev.info.width > 0 {
				any = true
			}
		}
		if any {
			append(&w.reuse_planes, made)
		}
	}
	w.making = false
	sync.cond_broadcast(&w.made_cond)
	sync.mutex_unlock(&w.mutex)
}
