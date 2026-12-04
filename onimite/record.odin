package onimite

import "core:strings"
import "core:sync"
import "deps:o3d"
import work "deps:oplat/work"
import vg "deps:ovg"
import vggpu "deps:ovg/gpu"
import gpu "deps:oplat/gpu"

// Frames built on one thread and drawn on another: a recording renderer
// (`renderer_init` given a target of the player's vg.Renderer) runs the
// render procs and records the ovg frame on any thread (`record_frame`); a
// `Frame_Player` on the thread that owns the backend draws the records in
// frame order (`play_frame`). Several recording renderers, each with its
// own script state and its own owner in the player's vg.Renderer, can build
// frames at once while one thread plays them all. The pixels are those of
// `render_frame` on the player's backend.

// A clip frame to upload when the frame is played: decoders serve requests
// in frame order, so recording threads only name the frame. The record
// draws it through slot images the player fills (vg.slot_image).
Video_Upload :: struct {
	// What the record draws: the target the planes convert into on the GPU,
	// the frame's slot on the CPU.
	image:   vg.Image,
	// On the GPU: the planes' slots, which the recorded program converts
	// into `image` (video_yuv.odin); none: the player converts on the CPU.
	planes:  [4]vg.Image,
	// The video source's handle and the clip's stream.
	clip:    int,
	stream:  int,
	seconds: f64,
}

// One recorded frame, handed whole from the recording thread to the player:
// flat arrays, reused frame after frame.
Frame_Record :: struct {
	frame:       int,
	// The main frame, and the content frames its 3D layers sample (the
	// first `content_count`; play_passes).
	canvas:      vg.Frame,
	contents:    [dynamic]vg.Frame,
	content_count: int,
	video:       [dynamic]Video_Upload,
	// The 3D layers' renders, run between the frames.
	view3d:      View3d_Jobs,
	// Its 3D jobs are prepared and the 3D tables read-locked until drawn.
	view3d_locked: bool,
	// What building and drawing the frame reported.
	diagnostics: [dynamic]Diagnostic,
	// Earlier frames' feedback buffer passes to play first, when the
	// renderer caught up (feedback.odin); the first `sim_count` are used.
	sims:        [dynamic]Frame_Record,
	sim_count:   int,
	// The frame has multipass shaders.
	feedback:    bool,
	// What its renderer let go of while recording it, destroyed once it is
	// drawn (frames recorded before it, played before it, may draw them).
	retired:     Retired_Images,
}

// Images a recording renderer let go of (`vgr_destroy_image`): canvas images
// and device images not published.
Retired_Images :: struct {
	images: [dynamic]vg.Image,
}

retired_images_destroy :: proc(vgr: ^vg.Renderer, ri: ^Retired_Images) {
	for img in ri.images {
		vg.image_destroy(vgr, img)
	}
	clear(&ri.images)
}

frame_record_destroy :: proc(f: ^Frame_Record) {
	for &s in f.sims {
		frame_record_destroy(&s)
	}
	delete(f.sims)
	vg.frame_destroy(&f.canvas)
	for &c in f.contents {
		vg.frame_destroy(&c)
	}
	delete(f.contents)
	// (its owner destroys the images of a record never played first)
	delete(f.retired.images)
	delete(f.video)
	view3d_jobs_destroy(&f.view3d)
	diagnostics_free(f.diagnostics[:])
	delete(f.diagnostics)
	f^ = {}
}

// Builds and records frame `index` into `out`, which takes the frame's
// diagnostics too (clear them with `frame_record_clear_diagnostics`).
record_frame :: proc(r: ^Renderer, index: int, out: ^Frame_Record) {
	assert(r.recording)
	frame_record_clear_diagnostics(out)
	out.sim_count = 0
	build_frame_shown(r, index)
	feedback_catch_up(r, index, out)
	draw_frame(r)
	out.feedback = r.shader_state.feedback.drew
	vg.canvas_take(&r.canvas, &out.canvas)
	out.content_count = record_content_frames(r, &out.contents, out.canvas.width, out.canvas.height)
	out.frame = index
	r.video_uploads, out.video = out.video, r.video_uploads
	clear(&r.video_uploads)
	// (a record taken back unplayed still holds its images: they go with this one)
	r.retired, out.retired = out.retired, r.retired
	r.view3d.jobs, out.view3d = out.view3d, r.view3d.jobs
	r.view3d.jobs.count = 0
	r.ctx.diagnostics, out.diagnostics = out.diagnostics, r.ctx.diagnostics
}

// Builds frame `index` (nothing is drawn or kept) and decodes the media
// images it shows (and makes what its 3D layers need), so that renderers
// recording it later find them ready: a render's look-ahead. The images count as used by that frame, so
// evictions before it is played spare them.
prefetch_frame_images :: proc(r: ^Renderer, index: int) {
	build_frame(r, index)
	for n in r.ctx.tree.nodes {
		#partial switch k in n.kind {
		case Image:
			media_image(r.media, k.src, index)
		case Shader:
			for chs in k.channels {
				for ch in chs {
					if ch.kind == .Image {
						media_image(r.media, ch.image, index)
					}
				}
			}
		case View3d:
			view3d_make_textures(r.media, k, index)
		}
	}
	diagnostics_clear(&r.ctx)
}

frame_record_clear_diagnostics :: proc(f: ^Frame_Record) {
	diagnostics_free(f.diagnostics[:])
	clear(&f.diagnostics)
}

// What an output frame draws besides its clip frames: its main ovg frame
// and its content frames (content frame k is `contents[k - 1]`, recorded
// after the main frame: record_content_frames), the 3D layers between
// them, and the images its slot images name.
Passes :: struct {
	main:     ^vg.Frame,
	contents: []vg.Frame,
	jobs:     []^View3d_Job,
	slots:    []vg.Image,
}

// Records the content frames of the 3D layers drawn so far, level by level
// (view3d_record_contents; a panel's own layer adds a level), each taken
// from the canvas into `frames`, at the main frame's `width x height`.
// Returns how many.
record_content_frames :: proc(r: ^Renderer, frames: ^[dynamic]vg.Frame, width, height: u32) -> int {
	n := 0
	for view3d_record_contents(r, n, width, height) {
		if n == len(frames) {
			append(frames, vg.Frame{})
		}
		vg.canvas_take(&r.canvas, &frames[n])
		n += 1
	}
	return n
}

// Applies the work of the frames `main` and `contents` logged, in the order
// they were recorded, ahead of drawing them; the first failure.
passes_apply :: proc(vgr: ^vg.Renderer, main: ^vg.Frame, contents: []vg.Frame, failures: ^[dynamic]vg.Render_Failure) -> (err: vg.Error) {
	err = vg.renderer_apply(vgr, main, failures)
	for &c in contents {
		if e := vg.renderer_apply(vgr, &c, failures); err == nil {
			err = e
		}
	}
	return
}

// Sets how many ovg frames a GPU backend leaves running for a frame of
// `contents` content frames, before its draw (play_passes): twice them,
// two output frames' worth (each also draws its main frame), as a frame of
// one ovg frame keeps with the default (0: two slots, each submit of ovg's
// own waited for). With the default, a 3D frame's content frame, submitted
// by ovg, would wait for itself and its main frame for the whole frame
// before. ovg takes at most MAX_FRAMES_IN_FLIGHT - 1.
passes_in_flight :: proc(vgr: ^vg.Renderer, contents: int) {
	b := (^vggpu.Gpu_Backend)(vgr.backend.data)
	b.frames_in_flight = min(2 * contents, vggpu.MAX_FRAMES_IN_FLIGHT - 1)
}

// Draws `ps` into `output`, their work applied (passes_apply) and their
// GPU 3D layers prepared (view3d_gpu_prepare): from the last content frame
// back, content frame k, which draws into images only (on the GPU into the
// output's texture with no recorder: ovg submits it), then the 3D layers
// of frame k - 1 (with `gpu3d`, on the output's recorder for the main
// frame's layers, else in a submit of their own; else on the CPU with
// `sw`, on the lanes), and last the main frame. `hub`, when shared with
// recording renderers, is held around each draw. Lane code, as ovg's draws
// are: every lane calls it with the same arguments. Returns the first
// draw's failure (lane 0's).
play_passes :: proc(vgr: ^vg.Renderer, hub: ^Image_Hub, gpu3d: ^View3d_Gpu, sw: ^o3d.Software, ps: Passes, output: vg.Render_Output) -> (err: vg.Error) {
	lane, _ := work.lane_here()
	host: ^gpu.Recorder
	content_output := output
	content: vggpu.Output
	if gpu3d != nil && output != 0 {
		out := (^vggpu.Output)(uintptr(output))
		host = out.recorder
		content = out^
		content.recorder = nil
		content_output = vggpu.output(&content)
	}
	for level := len(ps.contents) - 1; level >= 0; level -= 1 {
		if e := pass_draw(vgr, hub, &ps.contents[level], content_output, ps.slots); err == nil {
			err = e
		}
		if gpu3d != nil {
			if lane == 0 {
				view3d_gpu_run(gpu3d, ps.jobs, level, host if level == 0 else nil)
			}
		} else if sw != nil {
			view3d_software_run(sw, ps.jobs, level, ps.slots)
		}
	}
	if e := pass_draw(vgr, hub, ps.main, output, ps.slots); err == nil {
		err = e
	}
	return
}

// One ovg frame's draw (lane code), `hub` held on lane 0.
@(private = "file")
pass_draw :: proc(vgr: ^vg.Renderer, hub: ^Image_Hub, f: ^vg.Frame, output: vg.Render_Output, slots: []vg.Image) -> vg.Error {
	lane, _ := work.lane_here()
	if lane == 0 && hub != nil {
		sync.mutex_lock(&hub.mutex)
	}
	err := vg.renderer_draw(vgr, f, output, slots)
	if lane == 0 && hub != nil {
		sync.mutex_unlock(&hub.mutex)
	}
	return err
}

// Shared `vg.Renderer` access and shared media device-image cache across
// recording renderers and their `Frame_Player`.
Image_Hub :: struct {
	mutex: sync.Mutex,
	vgr:   ^vg.Renderer,
	media: map[u64]vg.Image,
}

image_hub_init :: proc(h: ^Image_Hub, vgr: ^vg.Renderer) {
	h^ = {vgr = vgr}
	h.media = make(map[u64]vg.Image)
}

image_hub_destroy :: proc(h: ^Image_Hub) {
	if h.vgr != nil {
		for _, id in h.media {
			if vg.image_valid(id) {
				vg.image_destroy(h.vgr, id)
			}
		}
	}
	delete(h.media)
	h^ = {}
}

// Frees device images for evicted media decode keys once frames using them
// have played.
image_hub_evict :: proc(h: ^Image_Hub, keys: []u64) {
	if h == nil || h.vgr == nil || len(keys) == 0 {
		return
	}
	sync.guard(&h.mutex)
	for key in keys {
		if id, ok := h.media[key]; ok {
			if vg.image_valid(id) {
				vg.image_destroy(h.vgr, id)
			}
			delete_key(&h.media, key)
		}
	}
}

// Draws recording renderers' frames, in order, with the vg.Renderer whose
// targets they record against (it holds every renderer's images and
// programs under their own ids, and the keyed media images once for all),
// plus the clip frames the records ask for. The vg.Renderer is the owner's.
Frame_Player :: struct {
	renderer:     ^vg.Renderer,
	hub:          ^Image_Hub,
	media:        ^Media,
	// The GPU the records' 3D layers render on (set by the owner after
	// `frame_player_init`; nil on the CPU, where they come drawn).
	gpu3d:        ^View3d_Gpu,
	// The clip streams' current frames, and the images a record's slots
	// take for its draw (play_video_upload).
	streams:      [dynamic]Player_Stream,
	slots:        [dynamic]vg.Image,
	maker:        vg.Image_Maker,
	maker_ready:  bool,
	// On the CPU: the frame converted before its upload.
	rgba:         [dynamic]u8,
	// The CPU's 3D renderer (unused on the GPU).
	software3d:   o3d.Software,
	// Motion blur on the CPU (set by the owner when the video's shutter is
	// open): the backend the player draws on and its blur.
	software:     ^vg.Software_Backend,
	blur:         ^Frame_Blur,
	// The same on the GPU: the blur and the frame's size (on `gpu3d`'s
	// device, the backend's).
	blur_gpu:     ^Frame_Blur_Gpu,
	blur_size:    [2]u32,
}

// A clip stream's decoded frame as the player holds it.
Player_Stream :: struct {
	clip, stream: int,
	// The clip frame `images` show (-1: none).
	shown:        int,
	// On the GPU its planes (`taken`: the decoder's, given back to it when
	// let go of), on the CPU its RGBA ([0]).
	images:       [4]vg.Image,
	taken:        bool,
	// Images no frame draws any more: the next upload's backings.
	reuse:        [4]vg.Image,
}

frame_player_init :: proc(p: ^Frame_Player, renderer: ^vg.Renderer, media: ^Media, hub: ^Image_Hub = nil) {
	p^ = {renderer = renderer, media = media, hub = hub}
}

frame_player_destroy :: proc(p: ^Frame_Player) {
	if p.maker_ready {
		vg.image_maker_destroy(&p.maker)
		p.maker_ready = false
	}
	// Every frame is played: the streams' images go.
	for &st in p.streams {
		player_stream_let_go(p, &st)
		for img in st.reuse {
			vg.image_destroy(p.renderer, img)
		}
	}
	delete(p.streams)
	delete(p.slots)
	delete(p.rgba)
	o3d.software_destroy(&p.software3d)
	p^ = {}
}

// Draws a record (frames of one renderer, in order) into `output`: the
// frames its renderer caught up with, then its own.
//
// Lane code: alone on a thread that is no lane; in lanes, every lane calls
// it with the same arguments. Lane 0 does the image work; the lanes share
// the draw (ovg's), the shaders' shading, 3D and the blur, and all return
// together. Returns the first draw's failure (lane 0's; .Device_Lost: the
// GPU is gone).
play_frame :: proc(p: ^Frame_Player, f: ^Frame_Record, output: vg.Render_Output = 0) -> (err: vg.Error) {
	for &s in f.sims[:f.sim_count] {
		if e := play_frame(p, &s); err == nil {
			err = e
		}
	}
	if lane, _ := work.lane_here(); lane == 0 {
		// (alone: the other lanes wait at the sync point below)
		work.lane_alone()
		play_frame_images(p, f)
	}
	work.lane_sync()
	if e := play_frame_draw(p, f, output); err == nil {
		err = e
	}
	return
}

// Plays `f` as play_frame does, on every lane of `t`; lane 0's failure.
play_frame_on :: proc(t: ^Lane_Team, p: ^Frame_Player, f: ^Frame_Record, output: vg.Render_Output = 0) -> vg.Error {
	Play :: struct {
		p:      ^Frame_Player,
		f:      ^Frame_Record,
		output: vg.Render_Output,
		err:    vg.Error,
	}
	play := Play{p = p, f = f, output = output}
	lane_team_run(t, proc(data: rawptr) {
		play := (^Play)(data)
		err := play_frame(play.p, play.f, play.output)
		if lane, _ := work.lane_here(); lane == 0 {
			play.err = err
		}
	}, rawptr(&play))
	return play.err
}

// The first half of `play_frame`, on lane 0: the record's image work and
// its clip frames (requested from the decoders, which serve them in frame
// order).
@(private = "file")
play_frame_images :: proc(p: ^Frame_Player, f: ^Frame_Record) {
	failures: [dynamic]vg.Render_Failure
	failures.allocator = context.temp_allocator
	if p.hub != nil {
		sync.mutex_lock(&p.hub.mutex)
	}
	apply_err := passes_apply(p.renderer, &f.canvas, f.contents[:f.content_count], &failures)
	if p.hub != nil {
		sync.mutex_unlock(&p.hub.mutex)
	}
	if apply_err != nil {
		// (named by the recording renderer when it can: not here)
		for fail in failures {
			d := render_failure_diagnostic(fail, "")
			d.severity, d.frame = .Error, f.frame
			append(&f.diagnostics, d)
		}
	}
	// each upload's four slots, from 4 * its index on (video_clips.odin)
	resize(&p.slots, 4 * len(f.video))
	for &img in p.slots {
		img = {}
	}
	for up, k in f.video {
		play_video_upload(p, f, up, p.slots[4 * k:][:4])
	}
	if p.gpu3d != nil {
		passes_in_flight(p.renderer, f.content_count)
	}
	if jobs := &f.view3d; jobs.count > 0 && p.gpu3d != nil {
		// recorded between the frames as they are drawn
		err: o3d.Error
		err, f.view3d_locked = view3d_gpu_prepare(p.gpu3d, &p.media.view3d, jobs.list[:jobs.count])
		if err != nil {
			append(&f.diagnostics, Diagnostic{severity = .Error, code = .View3d_Render, frame = f.frame, o3d = err})
		}
	}
}

// The second half of `play_frame`, on every lane: draws the record's
// frames and 3D layers with the backend.
@(private = "file")
play_frame_draw :: proc(p: ^Frame_Player, f: ^Frame_Record, output: vg.Render_Output = 0) -> (err: vg.Error) {
	lane, _ := work.lane_here()
	ps := Passes{&f.canvas, f.contents[:f.content_count], f.view3d.list[:f.view3d.count], p.slots[:]}
	err = play_passes(p.renderer, p.hub, p.gpu3d, &p.software3d if p.gpu3d == nil else nil, ps, output)
	if lane == 0 {
		// Every frame that drew them is drawn now (a GPU backend frees the
		// textures once that work is done).
		if p.hub != nil {
			sync.mutex_lock(&p.hub.mutex)
		}
		retired_images_destroy(p.renderer, &f.retired)
		if p.hub != nil {
			sync.mutex_unlock(&p.hub.mutex)
		}
	}
	if p.blur != nil && p.software != nil {
		frame_blur_software(p.blur, p.software)
	}
	if lane != 0 {
		return
	}
	// (alone: the other lanes have gone on to the caller's next sync point)
	work.lane_alone()
	if p.blur_gpu != nil && p.gpu3d != nil {
		out := (^vggpu.Output)(uintptr(output))
		if blur_err := frame_blur_gpu(p.gpu3d, p.blur_gpu, (^vggpu.Gpu_Backend)(p.renderer.backend.data), out.recorder if out != nil else nil, out.texture if out != nil else 0, p.blur_size); blur_err != nil {
			append(&f.diagnostics, Diagnostic{severity = .Error, code = .View3d_Render, frame = f.frame, o3d = blur_err})
		}
	}
	if f.view3d_locked {
		f.view3d_locked = false
		if done_err := view3d_gpu_done(&p.media.view3d, f.view3d.list[:f.view3d.count]); done_err != nil {
			append(&f.diagnostics, Diagnostic{severity = .Error, code = .View3d_Render, frame = f.frame, o3d = done_err})
		}
	}
	return
}

@(private = "file")
player_ensure_maker :: proc(p: ^Frame_Player) -> vg.Error {
	if p.maker_ready {
		return nil
	}
	vg.image_maker_init(&p.maker, p.renderer) or_return
	p.maker_ready = true
	return nil
}

// Requests clip frame `up` from the decoders and puts its images in
// `slots` (the upload's four): its planes on the GPU, the RGBA frame on the
// CPU. A clip stream's images stay until a later frame of it replaces
// them, so an unchanged frame is not uploaded again.
@(private = "file")
play_video_upload :: proc(p: ^Frame_Player, f: ^Frame_Record, up: Video_Upload, slots: []vg.Image) {
	v := p.media.videos
	src := v.source
	frame := src.request(src.data, up.clip, up.stream, up.seconds, .Block)
	defer src.release(src.data, up.clip, up.stream)
	if frame.failure.code != nil {
		name := ""
		for h, i in v.handles {
			if h == up.clip {
				name = v.names[i]
			}
		}
		append(&f.diagnostics, Diagnostic{severity = .Error, code = .Undecodable_Video, frame = f.frame, name = strings.clone(name), video = frame.failure})
		return
	}
	st := player_stream(p, up.clip, up.stream)
	if frame.ok && st.shown != frame.index {
		if err := player_stream_upload(p, st, up, frame); err != nil {
			append(&f.diagnostics, Diagnostic{severity = .Error, code = .Video_Frame_Image, frame = f.frame, gpu = err})
		}
	}
	copy(slots, st.images[:])
}

// The player's images of clip stream (`clip`, `stream`).
@(private = "file")
player_stream :: proc(p: ^Frame_Player, clip, stream: int) -> ^Player_Stream {
	for &st in p.streams {
		if st.clip == clip && st.stream == stream {
			return &st
		}
	}
	append(&p.streams, Player_Stream{clip = clip, stream = stream, shown = -1})
	return &p.streams[len(p.streams) - 1]
}

// Makes the images of decoded `frame` for stream `st` (planes on the GPU,
// where `up` recorded planes; the RGBA frame on the CPU).
@(private = "file")
player_stream_upload :: proc(p: ^Frame_Player, st: ^Player_Stream, up: Video_Upload, frame: Video_Frame) -> vg.Error {
	src := p.media.videos.source
	if vg.image_valid(up.planes[0]) {
		if src.take_images != nil {
			if planes, got := src.take_images(src.data, up.clip, up.stream, p.renderer); got {
				player_stream_let_go(p, st)
				st.images, st.taken, st.shown = planes, true, frame.index
				return nil
			}
		}
		player_ensure_maker(p) or_return
		sources := video_plane_sources(frame)
		made: [4]vg.Image
		for i in 0 ..< 4 {
			if sources[i].format == {} {
				continue
			}
			dev, err := vg.make_image(&p.maker, sources[i], {}, st.reuse[i])
			st.reuse[i] = {}
			if err != nil {
				for m in made {
					vg.image_destroy(p.renderer, m)
				}
				return err
			}
			made[i] = dev
		}
		player_stream_let_go(p, st)
		st.images, st.taken, st.shown = made, false, frame.index
		return nil
	}
	player_ensure_maker(p) or_return
	resize(&p.rgba, frame.width * frame.height * 4)
	src.to_rgba(src.data, frame, p.rgba[:])
	dev := vg.make_image(&p.maker, vg.image_source_rgba(p.rgba[:], u32(frame.width), u32(frame.height)), {.Premultiplied}, st.reuse[0]) or_return
	st.reuse[0] = {}
	player_stream_let_go(p, st)
	st.images, st.taken, st.shown = {dev, {}, {}, {}}, false, frame.index
	return nil
}

// Lets go of stream `st`'s images, drawn by frames already submitted: the
// decoder's go back to it, the player's become the next upload's backings.
@(private = "file")
player_stream_let_go :: proc(p: ^Frame_Player, st: ^Player_Stream) {
	prev: [4]vg.Image
	if p.hub != nil {
		sync.mutex_lock(&p.hub.mutex)
	}
	for img, i in st.images {
		if vg.image_valid(img) {
			prev[i] = vg.image_reusable(p.renderer, img)
		}
	}
	if p.hub != nil {
		sync.mutex_unlock(&p.hub.mutex)
	}
	if st.taken {
		src := p.media.videos.source
		src.return_images(src.data, st.clip, st.stream, p.renderer, prev)
	} else {
		for img, i in prev {
			if vg.image_valid(img) {
				vg.image_destroy(p.renderer, st.reuse[i])
				st.reuse[i] = img
			}
		}
	}
	st.images, st.taken, st.shown = {}, false, -1
}
