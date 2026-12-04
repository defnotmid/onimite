package onimite

import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import vg "deps:ovg"

// Video clips in the media, drawn in sync with the frame clock (fframes'
// `get_synced_video_frame`). The core holds the clip table; decoding lives
// behind a `Video_Source` the host provides (onimite' `encode` package
// decodes with oicut on one background thread per clip).

Video_Info :: struct {
	width, height: int,
	// Seconds, after the container's edit list.
	duration:      f64,
	fps:           f64,
	frames:        int,
	// Clockwise degrees (0, 90, 180, 270) the container asks players to
	// rotate by; frames arrive unrotated and are turned when drawn.
	rotation:      int,
	// The file has a sound track (its sound is a clip of the same name).
	sound:         bool,
	// How its frames' planes read.
	format:        Video_Format,
}

// How a clip's decoded planes read (`Video_Frame.planes`), from the stream
// as the decoder resolved it.
Video_Format :: struct {
	// Bits per sample (8, 10 or 12); `wide`: two bytes per sample
	// (little-endian, LSB-aligned), else one.
	bit_depth:           int,
	wide:                bool,
	// Chroma subsampling as shifts (4:2:0 is 1, 1); no chroma planes when
	// monochrome.
	shift_x, shift_y:    int,
	monochrome:          bool,
	alpha:               bool,
	// The colour planes are premultiplied by alpha (else straight).
	alpha_premultiplied: bool,
	// H.273 codes (matrix 0 at 4:4:4: the planes are G', B', R').
	matrix_coeffs:       u8,
	transfer:            u8,
	primaries:           u8,
	full_range:          bool,
}

// What a frame request does when the frame isn't decoded yet.
Video_Wait :: enum u8 {
	// Wait for the exact frame (export renders, inspect, strips).
	Block,
	// Return the nearest decoded frame now (preview) and keep decoding.
	Nearest,
}

// A decoded frame lent to the caller until it calls `release` for the clip
// (or requests again): its planes, rows tight (`video_plane_size`), Y' (G'),
// Cb (B'), Cr (R') and alpha; empty planes the frame lacks.
Video_Frame :: struct {
	planes:        [4][]u8,
	format:        Video_Format,
	width, height: int,
	// Presentation index in the clip and its time.
	index:         int,
	seconds:       f64,
	// False when a nearer frame is still being decoded (`.Nearest`).
	exact:         bool,
	ok:            bool,
	// Set (and `ok` false) when the clip failed to decode after it opened.
	failure:       Video_Failure,
}

// The host's decoder. Every procedure is safe to call from any thread.
Video_Source :: struct {
	data:    rawptr,
	// Reads the clip's header; the decode thread starts on first request.
	// `why` says what failed (`err` is `.No_Video_Track` or `.Video_Decode`).
	open:    proc(data: rawptr, path: string) -> (clip: int, info: Video_Info, why: Video_Failure, err: Error),
	// `stream`: which of the clip's playheads (its n-th use in a frame), each
	// decoded on its own so two times of one clip don't seek each other.
	request: proc(data: rawptr, clip: int, stream: int, seconds: f64, wait: Video_Wait) -> Video_Frame,
	release: proc(data: rawptr, clip: int, stream: int),
	// Lets go of a clip `open` gave, once per open: a clip nothing holds
	// stops decoding and frees its frames. Nothing asks it for frames after.
	close:   proc(data: rawptr, clip: int),
	// Hints that frames from `seconds` on will be asked for (prefetch).
	prefetch: proc(data: rawptr, clip: int, stream: int, seconds: f64),
	// Converts a frame to premultiplied RGBA8 into `out` (`width * height
	// * 4` bytes) on the CPU, for software renders (GPU ones convert in a
	// program, video_yuv.odin).
	to_rgba:  proc(data: rawptr, frame: Video_Frame, out: []u8),
	// Optional decode-thread GPU upload: `take_images` claims the leased
	// frame's plane images for `vgr`, and `return_images` hands back the
	// planes drawn before them (vg.image_reusable) for reuse.
	take_images:   proc(data: rawptr, clip: int, stream: int, vgr: rawptr) -> (planes: [4]vg.Image, ok: bool),
	return_images: proc(data: rawptr, clip: int, stream: int, vgr: rawptr, planes: [4]vg.Image),
}

// The clip table: parallel arrays indexed by clip number, plus a name
// index.
Video_Clips :: struct {
	names:   [dynamic]string,
	paths:   [dynamic]string,
	infos:   [dynamic]Video_Info,
	// The source's handle for each clip (-1 if it failed to open, and why).
	handles:  [dynamic]int,
	failures: [dynamic]Video_Failure,
	by_name: map[string]int,
	source:  Video_Source,
}

// Frees the table and lets go of its clips: a clip another table opened
// too (the next load's media) keeps decoding.
video_clips_destroy :: proc(v: ^Video_Clips) {
	if v.source.close != nil {
		for h in v.handles {
			if h >= 0 {
				v.source.close(v.source.data, h)
			}
		}
	}
	for s in v.names {delete(s)}
	for s in v.paths {delete(s)}
	delete(v.names)
	delete(v.paths)
	delete(v.infos)
	delete(v.handles)
	delete(v.failures)
	delete(v.by_name)
	v^ = {source = v.source}
}

// Registers the clip at `path` under `name`, reading its header through the
// media's video source. An error (kept for diagnostics) when it can't be
// opened.
media_add_video :: proc(m: ^Media, name, path: string) -> Error {
	return video_clips_add(&m.videos, name, path)
}

// Registers the clip at `path` under `name` in `v`, opened on its source.
video_clips_add :: proc(v: ^Video_Clips, name, path: string) -> Error {
	if i, exists := v.by_name[name]; exists && v.paths[i] == path && v.handles[i] >= 0 {
		// Reloading the media keeps clips already open (and their threads).
		return nil
	}
	handle := -1
	info: Video_Info
	why := Video_Failure{code = .No_Video_Decoder}
	err := Error.No_Video_Decoder
	if v.source.open != nil {
		handle, info, why, err = v.source.open(v.source.data, path)
	}
	if i, exists := v.by_name[name]; exists {
		// the clip it named before (another file) is let go
		if old := v.handles[i]; old >= 0 && v.source.close != nil {
			v.source.close(v.source.data, old)
		}
		v.infos[i], v.handles[i], v.failures[i] = info, handle, why
		delete(v.paths[i])
		v.paths[i] = strings.clone(path)
	} else {
		owned := strings.clone(name)
		v.by_name[owned] = len(v.names) // the key is the name's own string
		append(&v.names, owned)
		append(&v.paths, strings.clone(path))
		append(&v.infos, info)
		append(&v.handles, handle)
		append(&v.failures, why)
	}
	return err
}

// The clip's header from the media folder when the media wasn't loaded (a
// script loaded without it, as the preview's first load is): only the clip
// asked for is opened. Not while other threads share `m`.
media_video_open :: proc(m: ^Media, name: string) -> (Video_Info, bool) {
	if _, known := m.videos.by_name[name]; !known && m.dir != "" {
		// the media may be the clip itself (`onimite preview clip.mp4`)
		path := m.dir if os.is_file(m.dir) else filepath.join({m.dir, name}, context.temp_allocator) or_else ""
		if filepath.base(path) == name && os.is_file(path) {
			media_add_video(m, name, path)
		}
	}
	return media_video_info(m, name)
}

media_video_info :: proc(m: ^Media, name: string) -> (Video_Info, bool) {
	i, ok := m.videos.by_name[name]
	if !ok || m.videos.handles[i] < 0 {
		return {}, false
	}
	return m.videos.infos[i], true
}

// ---- the node ---------------------------------------------------------------------

// A clip frame placed like an image. `start_from` is the time on the frame
// clock where playback begins (before it, nothing is drawn); past the end
// the clip disappears unless it loops (fframes semantics). `clip_start`
// skips into the clip; `speed` is clip seconds per second (negative plays
// backwards from `clip_start`, 0 holds it).
Video_Clip_Params :: struct {
	src:          string,
	x, y, w, h:   f32,
	start_from:   f32,
	clip_start:   f32,
	speed:        f32,
	looping:      bool,
	// How the frame fits the box and sits in it (`fit_box`).
	fit:          Image_Fit,
	align:        Maybe(Vec2),
	opacity:      Maybe(f32),
}

// The node: which clip, on which of its streams, and the clip time this
// frame shows.
Video_Clip :: struct {
	clip:       int,
	stream:     int,
	seconds:    f64,
	x, y, w, h: f32,
	fit:        Image_Fit,
	align:      Maybe(Vec2),
	opacity:    Maybe(f32),
}

// Adds the clip's frame for `f` (or nothing before `start_from` / after a
// non-looping clip ends). Returns false and reports when the clip is
// missing.
video_clip :: proc(ctx: ^Context, f: Frame, p: Video_Clip_Params) -> bool {
	v := ctx.videos
	i, ok := v.by_name[p.src]
	if !ok {
		report(ctx, .Error, {code = .Missing_Video, name = p.src})
		return false
	}
	if v.handles[i] < 0 {
		report(ctx, .Error, {code = .Undecodable_Video, name = p.src, video = v.failures[i]})
		return false
	}
	t, showing := video_clip_time(v.infos[i], f, p.start_from, p.clip_start, p.speed, p.looping)
	if !showing {
		return true
	}
	stream := clip_stream(ctx, i)
	tree_add(&ctx.tree, Video_Clip{i, stream, t, p.x, p.y, p.w, p.h, p.fit, p.align, p.opacity})
	if v.source.prefetch != nil && !ctx.recording {
		v.source.prefetch(v.source.data, v.handles[i], stream, t)
	}
	return true
}

// Which stream of clip `clip` its next use in the frame being built plays
// on: the n-th use the n-th (a single playhead, however it jumps, is 0).
clip_stream :: proc(ctx: ^Context, clip: int) -> int {
	for len(ctx.clip_uses) <= clip {
		append(&ctx.clip_uses, 0)
	}
	n := ctx.clip_uses[clip]
	ctx.clip_uses[clip] += 1
	return int(n)
}

// The clip time frame `f` shows: playback starts at `start_from` on the
// frame clock, `clip_start` seconds into the clip, `speed` clip seconds a
// second; false before the start or after a non-looping clip runs off
// either end.
video_clip_time :: proc(info: Video_Info, f: Frame, start_from, clip_start, speed: f32, looping: bool) -> (t: f64, showing: bool) {
	start_frame := frame_at(f64(start_from), f.fps)
	if f.index < start_frame {
		return 0, false
	}
	t = f64(f.index - start_frame) / f64(f.fps) * f64(speed) + f64(clip_start)
	if looping && info.duration > 0 {
		t = math.mod(t, info.duration)
		if t < 0 {
			t += info.duration
		}
	} else if t > info.duration || t < 0 {
		return t, false
	}
	// fframes shows the first clip frame whose timestamp is at or after this
	// time (its decoder's `decode_up_to`: pts >= target), the last one past
	// it: snap to the middle of that frame's interval.
	if info.fps > 0 && info.frames > 0 {
		k := min(math.ceil(t * info.fps - 1e-6), f64(info.frames - 1))
		t = (k + 0.5) / info.fps
	}
	return t, true
}

// ---- drawing ----------------------------------------------------------------------

// Canvas images showing clip frames, reused across frames: parallel arrays.
Video_Images :: struct {
	clip:         [dynamic]int,
	image:        [dynamic]vg.Image,
	width:        [dynamic]int,
	height:       [dynamic]int,
	// Frame index uploaded, and the render that last used the image.
	shown:        [dynamic]int,
	used_frame:   [dynamic]int,
	// The ovg frame of that render whose program converted it (Renderer.level):
	// a frame drawn before that one (a content frame of a higher level) can't
	// show it yet.
	level:        [dynamic]int,
	// The frame's planes (GPU renders convert them into `image`; invalid
	// ids for planes the clip lacks), and the program that converts them.
	planes:       [dynamic][4]vg.Image,
	reuse_planes: [dynamic][4]vg.Image,
	reuse_rgba:   [dynamic]vg.Image,
	yuv:          Yuv_Program,
	// Software renders: the frame converted on the CPU before its upload.
	rgba:         [dynamic]u8,
	// Clip frames drawn inexactly in the last render (still decoding).
	pending:      int,
	// How frame requests wait; set `.Nearest` for interactive previews.
	wait:         Video_Wait,
}

video_images_destroy :: proc(vi: ^Video_Images, r: ^Renderer) {
	for id in vi.image {
		vgr_destroy_image(r, id)
	}
	for planes in vi.planes {
		for id in planes {
			vgr_destroy_image(r, id)
		}
	}
	for planes in vi.reuse_planes {
		for dev in planes {
			vgr_destroy_image(r, dev)
		}
	}
	for dev in vi.reuse_rgba {
		vgr_destroy_image(r, dev)
	}
	yuv_program_destroy(&vi.yuv, &r.canvas)
	delete(vi.clip)
	delete(vi.image)
	delete(vi.width)
	delete(vi.height)
	delete(vi.shown)
	delete(vi.used_frame)
	delete(vi.level)
	delete(vi.planes)
	delete(vi.reuse_planes)
	delete(vi.reuse_rgba)
	delete(vi.rgba)
	vi^ = {wait = vi.wait}
}

// Initial RGBA8 image for slot `slot`: a render target on GPU (YUV conversion
// writes into it) and a device image on software (each upload makes the next).
@(private = "file")
video_slot_make_image :: proc(r: ^Renderer, w, h: int) -> (vg.Image, vg.Error) {
	if video_on_gpu(r) {
		return vgr_create_target(r, u32(w), u32(h), .RGBA8, {.Premultiplied})
	}
	zero := make([]u8, w * h * 4, context.temp_allocator)
	return vgr_make_image(r, vg.image_source_rgba(zero, u32(w), u32(h)), {.Premultiplied})
}

// The image showing clip `clip` at `seconds` (an index into
// `r.video_images`): fetched, and uploaded when it changed. False when
// nothing is decoded.
video_clip_image :: proc(r: ^Renderer, clip: int, stream: int, seconds: f64) -> (slot: int, ok: bool) {
	v := r.ctx.videos
	vi := &r.video_images
	src := v.source
	if src.request == nil {
		return -1, false
	}
	if r.recording {
		return video_clip_image_recorded(r, clip, stream, seconds)
	}
	handle := v.handles[clip]
	frame := src.request(src.data, handle, stream, seconds, vi.wait)
	defer src.release(src.data, handle, stream)
	if frame.failure.code != nil {
		report(&r.ctx, .Error, {code = .Undecodable_Video, name = v.names[clip], video = frame.failure})
		return -1, false
	}
	if !frame.exact {
		vi.pending += 1
	}

	// An image of this clip already showing this frame, else a free one.
	slot = -1
	frame_no := r.ctx.frame.global_index
	for c, k in vi.clip {
		if c != clip {continue}
		if frame.ok && vi.shown[k] == frame.index && vi.width[k] == frame.width && vi.height[k] == frame.height && (vi.used_frame[k] != frame_no || vi.level[k] >= r.level) {
			slot = k
			break
		}
		if slot < 0 && vi.used_frame[k] != frame_no {
			slot = k
		}
	}
	if !frame.ok {
		// Nothing decoded yet (non-blocking): keep whatever this clip showed.
		if slot < 0 || vi.shown[slot] < 0 {
			return -1, false
		}
	} else {
		if slot < 0 || vi.width[slot] != frame.width || vi.height[slot] != frame.height {
			if slot >= 0 {
				vgr_destroy_image(r, vi.image[slot])
				vgr_destroy_image(r, vi.reuse_rgba[slot])
				vi.image[slot], vi.reuse_rgba[slot] = {}, {}
				video_slot_planes_free(r, slot)
			} else {
				slot = video_slot_add(vi, clip)
			}
			id, err := video_slot_make_image(r, frame.width, frame.height)
			if err != nil {
				report(&r.ctx, .Error, {code = .Video_Frame_Image, gpu = err})
				return -1, false
			}
			vi.image[slot], vi.width[slot], vi.height[slot], vi.shown[slot] = id, frame.width, frame.height, -1
		}
		if vi.shown[slot] != frame.index {
			if !video_frame_upload(r, clip, stream, slot, frame) {
				return -1, false
			}
			vi.shown[slot], vi.level[slot] = frame.index, r.level
		}
	}
	vi.used_frame[slot] = frame_no
	return slot, true
}

// Recording: the clip's frame as slot images the player fills when it plays
// the record (each upload's four slots from `4 * its index` on): on the GPU
// its planes, which the recorded program converts into the slot's target
// image (of the clip's frame size, `Video_Info`, which is what the decoder
// delivers); on the CPU the frame it converts itself.
@(private = "file")
video_clip_image_recorded :: proc(r: ^Renderer, clip: int, stream: int, seconds: f64) -> (slot: int, ok: bool) {
	v := r.ctx.videos
	vi := &r.video_images
	info := v.infos[clip]
	frame_no := r.ctx.frame.global_index
	slot = -1
	for c, k in vi.clip {
		if c == clip && vi.used_frame[k] != frame_no {
			slot = k
			break
		}
	}
	if slot < 0 {
		slot = video_slot_add(vi, clip)
	}
	at := u32(4 * len(r.video_uploads))
	planes: [4]vg.Image
	if video_on_gpu(r) {
		if vi.width[slot] != info.width || vi.height[slot] != info.height {
			vgr_destroy_image(r, vi.image[slot])
			vi.image[slot] = {}
			id, err := video_slot_make_image(r, info.width, info.height)
			if err != nil {
				report(&r.ctx, .Error, {code = .Video_Frame_Image, gpu = err})
				return -1, false
			}
			vi.image[slot], vi.width[slot], vi.height[slot] = id, info.width, info.height
		}
		planes = video_plane_slots(info.format, info.width, info.height, at)
		if !video_yuv_run(r, slot, info, planes) {
			return -1, false
		}
	} else {
		vi.image[slot] = vg.slot_image(at, {{.Premultiplied}, u32(info.width), u32(info.height), .RGBA8})
		vi.width[slot], vi.height[slot] = info.width, info.height
	}
	vi.used_frame[slot] = frame_no
	append(&r.video_uploads, Video_Upload{vi.image[slot], planes, v.handles[clip], stream, seconds})
	return slot, true
}

// A new slot for `clip`'s frames.
@(private = "file")
video_slot_add :: proc(vi: ^Video_Images, clip: int) -> int {
	append(&vi.clip, clip)
	append(&vi.image, vg.Image{})
	append(&vi.width, 0)
	append(&vi.height, 0)
	append(&vi.shown, -1)
	append(&vi.used_frame, -1)
	append(&vi.level, 0)
	append(&vi.planes, [4]vg.Image{})
	append(&vi.reuse_planes, [4]vg.Image{})
	append(&vi.reuse_rgba, vg.Image{})
	return len(vi.clip) - 1
}

// Puts `frame` into slot `slot`'s image: its planes uploaded and converted
// on the GPU, or converted on the CPU and uploaded.
@(private = "file")
video_frame_upload :: proc(r: ^Renderer, clip: int, stream: int, slot: int, frame: Video_Frame) -> bool {
	vi := &r.video_images
	src := r.ctx.videos.source
	vgr := vgr_of(r)
	if video_on_gpu(r) {
		info := r.ctx.videos.infos[clip]
		if !video_slot_planes(r, slot, info) {
			return false
		}
		handle := r.ctx.videos.handles[clip]
		if src.take_images != nil {
			if dev_planes, got := src.take_images(src.data, handle, stream, vgr); got {
				// the slot's last planes (drawn by frames already submitted)
				// go back to the decoder
				prev: [4]vg.Image
				vgr_lock(r)
				for id, i in vi.planes[slot] {
					if vg.image_valid(id) {
						prev[i] = vg.image_reusable(vgr, id)
						vi.planes[slot][i] = dev_planes[i]
					}
				}
				vgr_unlock(r)
				src.return_images(src.data, handle, stream, vgr, prev)
				return video_yuv_run(r, slot, info, vi.planes[slot])
			}
		}
		if err := vgr_ensure_maker(r); err != nil {
			report(&r.ctx, .Error, {code = .Video_Frame_Image, gpu = err})
			return false
		}
		sources := video_plane_sources(frame)
		for id, i in vi.planes[slot] {
			if vg.image_valid(id) {
				reuse := vi.reuse_planes[slot][i]
				vi.reuse_planes[slot][i] = {}
				dev, err := vg.make_image(&r.maker, sources[i], {}, reuse)
				if err != nil {
					report(&r.ctx, .Error, {code = .Video_Frame_Image, gpu = err})
					return false
				}
				vgr_lock(r)
				vi.reuse_planes[slot][i] = vg.image_reusable(vgr, id)
				vgr_unlock(r)
				vi.planes[slot][i] = dev
			}
		}
		return video_yuv_run(r, slot, info, vi.planes[slot])
	}
	if err := vgr_ensure_maker(r); err != nil {
		report(&r.ctx, .Error, {code = .Video_Frame_Image, gpu = err})
		return false
	}
	resize(&vi.rgba, frame.width * frame.height * 4)
	src.to_rgba(src.data, frame, vi.rgba[:])
	reuse := vi.reuse_rgba[slot]
	vi.reuse_rgba[slot] = {}
	dev, err := vg.make_image(&r.maker, vg.image_source_rgba(vi.rgba[:], u32(frame.width), u32(frame.height)), {.Premultiplied}, reuse)
	if err != nil {
		report(&r.ctx, .Error, {code = .Video_Frame_Image, gpu = err})
		return false
	}
	// the slot's last image (drawn by frames already submitted) is the next
	// one's backing
	if old := vi.image[slot]; vg.image_valid(old) {
		vgr_lock(r)
		vi.reuse_rgba[slot] = vg.image_reusable(vgr, old)
		vgr_unlock(r)
	}
	vi.image[slot] = dev
	return true
}

draw_video_clip :: proc(r: ^Renderer, n: Video_Clip) {
	v := r.ctx.videos
	vi := &r.video_images
	slot, ok := video_clip_image(r, n.clip, n.stream, n.seconds)
	if !ok {
		return
	}

	// Fit the frame, as shown (turned by the clip's rotation), into the box.
	rotation := v.infos[n.clip].rotation
	fw, fh := rotated_size(f32(vi.width[slot]), f32(vi.height[slot]), rotation)
	box, pic := fit_box(n.x, n.y, n.w, n.h, fw, fh, n.fit, n.align)
	c := &r.canvas
	vg.save(c)
	defer vg.restore(c)
	if n.fit == .Cover {
		vg.intersect_scissor(c, box.x, box.y, box.w, box.h)
	}
	// Draw around the picture's centre so the clip's rotation turns it in place.
	vg.translate(c, pic.x + pic.w / 2, pic.y + pic.h / 2)
	if rotation != 0 {
		vg.rotate(c, f32(rotation) * math.RAD_PER_DEG)
	}
	// The frame's own sides: the picture turned back.
	iw, ih := rotated_size(pic.w, pic.h, rotation)
	p := vg.paint_image(vi.image[slot], -iw / 2, -ih / 2, iw, ih, 0, n.opacity.? or_else 1)
	vg.path_reset(&r.path)
	vg.path_rect(&r.path, -iw / 2, -ih / 2, iw, ih)
	vg.fill_path(c, &r.path, p)
}

// The sides of a `w x h` frame turned by `rotation` degrees (0, 90, 180,
// 270): a sideways one swaps them.
@(private)
rotated_size :: proc "contextless" (w, h: f32, rotation: int) -> (f32, f32) {
	if rotation == 90 || rotation == 270 {
		return h, w
	}
	return w, h
}
