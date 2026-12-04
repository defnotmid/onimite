package onimite

import "core:slice"
import "core:sync"
import "deps:o3d"
import o3d_gpu "deps:o3d/oplatgpu"
import vg "deps:ovg"
import vggpu "deps:ovg/gpu"
import gpu "deps:oplat/gpu"
import work "deps:oplat/work"

// What custom materials compile to besides the CPU's code: this OS's GPU
// shaders (SPIR-V, or MSL on macOS), always, so a shader compiled while a
// frame draws in software also draws when a 3D layer renders on the GPU.
VIEW3D_SHADER_FORMATS :: o3d.Shader_Formats{o3d_gpu.SHADER_FORMAT}

// The GPU 3D layers render on: o3d's renderer on oplat's gpu/, on the
// process's one device, set up the first time a frame has a 3D layer. One
// per device owner (the app, the preview's worker), used on its thread
// only. It mirrors whichever media's tables a job draws from: handed
// another media's (a reload), o3d starts its mirror over. o3d keeps the
// address of every recorder it records into until it is submitted (its
// recorder rule), which the frame's owner does before the next frame.
View3d_Gpu :: struct {
	device:  ^gpu.Device,
	renderer: o3d_gpu.GPU,
	state:   enum u8 {
		Untried,
		Ready,
		Failed,
	},
	// Why setting it up failed.
	failure: o3d.Error,
	// o3d's jobs, one per 3D layer of a frame (in its order), reused frame
	// after frame and freed with the GPU.
	jobs:    [dynamic]^o3d_gpu.Job,
	// Converts frames between RGBA8 and o3d's light format for frame motion
	// blur (`frame_blur_gpu`), and records it when the frame's own recorder
	// was ovg's and is submitted.
	blit:     Blit,
	recorder: gpu.Recorder,
}

view3d_gpu_destroy :: proc(g: ^View3d_Gpu) {
	if g.state == .Ready {
		for job in g.jobs {
			o3d_gpu.job_destroy(&g.renderer, job)
		}
		o3d_gpu.destroy(&g.renderer)
		blit_destroy(&g.blit)
		_ = gpu.wait(g.device, g.recorder.point)
		gpu.recorder_destroy(&g.recorder)
	}
	for job in g.jobs {
		free(job)
	}
	delete(g.jobs)
	g^ = {}
}

// Prepares the frame's jobs for their GPU runs (`view3d_gpu_run`): o3d
// makes and uploads what they draw. The tables stay read-locked until
// `view3d_gpu_done`, after the frame is drawn (`locked`: false when the
// GPU can't render).
view3d_gpu_prepare :: proc(g: ^View3d_Gpu, v: ^View3d_Media, jobs: []^View3d_Job) -> (err: o3d.Error, locked: bool) {
	if !view3d_gpu_ready(g) {
		return g.failure, false
	}
	locked = true
	sync.shared_lock(&v.lock)
	for job, i in jobs {
		if i == len(g.jobs) {
			append(&g.jobs, new(o3d_gpu.Job))
		}
		job.gpu, job.slot, job.media, job.err = g, i, v, nil
		e := o3d_gpu.prepare(&g.renderer, g.jobs[i], &job.scene, &v.geometries, &v.shaders, job.width, job.height, &v.textures)
		job.prepared = e == nil
		if e != nil && err == nil {
			err = e
		}
	}
	return
}

// After the frame the prepared jobs drew in: the tables unlocked, and the
// first error a job's record met.
view3d_gpu_done :: proc(v: ^View3d_Media, jobs: []^View3d_Job) -> (err: o3d.Error) {
	sync.shared_unlock(&v.lock)
	for job in jobs {
		if job.err != nil && err == nil {
			err = job.err
		}
		job.prepared = false
	}
	return
}

// What a 3D run's barriers order: ovg's draws and copies and o3d's
// passes, either side.
@(private = "file")
VIEW3D_STAGES :: gpu.Stages{.Color_Output, .Fragment, .Compute, .Copy}

// Records the prepared jobs of frame `level` into `rec` (the host's
// recorder the frame that shows them goes into), or, nil, into the GPU's
// own, submitted: each into its image, its external textures bound to its
// video maps' and labels' images. A barrier before orders the content
// frame that drew what they sample (submitted before); one after orders
// what they write before the draws that read it, in `rec` or a later
// submit.
view3d_gpu_run :: proc(g: ^View3d_Gpu, jobs: []^View3d_Job, level: int, rec: ^gpu.Recorder) {
	found := false
	for job in jobs {
		if job.level == level && job.prepared {
			found = true
		}
	}
	if !found {
		return
	}
	r := rec
	if r == nil {
		// Its last submit is done before it records again.
		_ = gpu.wait(g.device, g.recorder.point)
		r = &g.recorder
		gpu.begin(r)
	}
	gpu.barrier(r, VIEW3D_STAGES, VIEW3D_STAGES)
	for job in jobs {
		if job.level != level || !job.prepared {
			continue
		}
		job.prepared = false
		v := job.media
		target := image_texture(job.image)
		if target == 0 {
			continue
		}
		for b in job.videos {
			if t := image_texture(b.image); t != 0 {
				o3d_gpu.texture_set_external(&g.renderer, &v.textures, b.texture, t)
			}
		}
		job.err = o3d_gpu.record(&g.renderer, g.jobs[job.slot], target, r)
		if job.err == nil && vg.image_valid(job.depth_image) {
			if depth := image_texture(job.depth_image); depth != 0 {
				job.err = o3d_gpu.record_depth_into(&g.renderer, g.jobs[job.slot], depth, job.far, r)
			}
		}
		for b in job.videos {
			o3d_gpu.texture_set_external(&g.renderer, &v.textures, b.texture, 0)
		}
	}
	gpu.barrier(r, VIEW3D_STAGES, VIEW3D_STAGES)
	if rec == nil {
		_ = gpu.submit(r)
	}
}

// The texture of a GPU backend's image (0: none).
@(private = "file")
image_texture :: proc "contextless" (img: vg.Image) -> gpu.Texture {
	#partial switch img.backing.kind {
	case .Texture, .Host_Texture:
		return gpu.Texture(img.backing.handle)
	}
	return 0
}

// Renders the jobs of frame `level` on the CPU, each into its image, with
// `sw`. Lane code: every lane calls it with the same arguments, and o3d's
// renders share the lanes.
view3d_software_run :: proc(sw: ^o3d.Software, jobs: []^View3d_Job, level: int, slots: []vg.Image) {
	for job in jobs {
		if job.level == level {
			view3d_job_run_software(job, sw, slots)
		}
	}
}

// Renders `job` into its image, and its depth image when a shader reads
// it, its external textures bound to its images' texels (a slot image:
// the one `slots` holds there). It reads the tables, which builders may
// add to meanwhile, under their shared lock, held only here. Lane code;
// lane 0 binds the textures and writes the depth image.
@(private = "file")
view3d_job_run_software :: proc(job: ^View3d_Job, sw: ^o3d.Software, slots: []vg.Image) {
	lane, _ := work.lane_here()
	sync.shared_lock(&job.media.lock)
	defer sync.shared_unlock(&job.media.lock)
	resolve :: proc(img: vg.Image, slots: []vg.Image) -> vg.Image {
		if img.backing.kind == .Slot {
			i := int(img.backing.handle)
			return slots[i] if i < len(slots) else {}
		}
		return img
	}
	v := job.media
	if lane == 0 {
		for b in job.videos {
			img := resolve(b.image, slots)
			if px := vg.image_pixels(img); px != nil {
				o3d.software_set_external(sw, b.texture, px, int(img.info.width), int(img.info.height), halves = img.info.format == .RGBA16F)
			}
		}
	}
	work.lane_sync()
	w, h := int(job.width), int(job.height)
	// resolved straight into the layer's image (o3d keeps no frame of its own)
	o3d.software_render(sw, &job.scene, &v.geometries, &v.shaders, w, h, &v.textures, out = vg.image_pixels(job.image))
	work.lane_sync()
	if lane == 0 {
		if vg.image_valid(job.depth_image) {
			if out := vg.image_pixels(job.depth_image); len(out) >= w * h * 8 {
				o3d.software_depth_image(sw, job.far, slice.reinterpret([]f16, out)[:w * h * 4])
			}
		}
		for b in job.videos {
			o3d.software_set_external(sw, b.texture, nil, 0, 0)
		}
	}
	work.lane_sync()
}

// Sets up o3d on the device on first use; false when it can't (`failure`).
@(private)
view3d_gpu_ready :: proc(g: ^View3d_Gpu) -> bool {
	switch g.state {
	case .Untried:
		if g.failure = o3d_gpu.init(&g.renderer, g.device); g.failure != nil {
			o3d_gpu.destroy(&g.renderer)
			g.state = .Failed
			return false
		}
		if gpu.recorder_init(g.device, &g.recorder) != .None {
			o3d_gpu.destroy(&g.renderer)
			g.failure, g.state = .Device, .Failed
			return false
		}
		blit_init(&g.blit, g.device)
		g.state = .Ready
	case .Failed:
		return false
	case .Ready:
	}
	return true
}

// What blurring a frame drawn on the GPU by its motion needs, kept by
// whoever draws frames there (a renderer, or a render's player, one frame
// at a time): o3d's tables, and the frame as light and blurred
// (LIGHT_FORMAT) at its size.
Frame_Blur_Gpu :: struct {
	tables:     o3d_gpu.Motion_Tables,
	color, out: gpu.Texture,
	size:       [2]u32,
	// `color` and `out` were made since the last blur: initialized
	// (gpu.texture_init) in the recorder that uses them next.
	fresh:      bool,
}

frame_blur_gpu_destroy :: proc(g: ^View3d_Gpu, b: ^Frame_Blur_Gpu) {
	if g != nil && g.state == .Ready {
		o3d_gpu.motion_tables_destroy(&g.renderer, &b.tables)
		// The recorder that last used them is submitted by now, and its work
		// may still run.
		_ = gpu.wait(g.device, gpu.submitted(g.device))
		for t in ([]gpu.Texture{b.color, b.out}) {
			if t != 0 do gpu.texture_destroy(g.device, t)
		}
	}
	b^ = {}
}

// Blurs the frame ovg's backend `vgb` just drew into `target` (`size`
// pixels, RGBA8; 0: its own screen) by the motion its draws left, with
// o3d's pass (the one a 3D view blurs with), recorded after the frame into
// `r`, the host's recorder the frame went into, or (nil: ovg recorded and
// submitted the frame) into a submit of its own after it: the frame drawn
// into light as it is blended (as frame_blur_software takes it), blurred,
// and drawn back. Nothing when it kept none.
frame_blur_gpu :: proc(g: ^View3d_Gpu, b: ^Frame_Blur_Gpu, vgb: ^vggpu.Gpu_Backend, r: ^gpu.Recorder, target: gpu.Texture, size: [2]u32) -> o3d.Error {
	velocity, nearness := vggpu.velocity_textures(vgb)
	target := target if target != 0 else vggpu.offscreen_texture(vgb)
	if velocity == 0 || target == 0 || size.x == 0 || size.y == 0 {
		return nil
	}
	if !view3d_gpu_ready(g) {
		return g.failure
	}
	d := g.device
	if b.size != size || b.color == 0 {
		// Made for this size; the old pair waits for the frames that used them.
		_ = gpu.wait(d, gpu.submitted(d))
		for t in ([]gpu.Texture{b.color, b.out}) {
			if t != 0 do gpu.texture_destroy(d, t)
		}
		desc := gpu.Texture_Desc{width = size.x, height = size.y, format = o3d_gpu.LIGHT_FORMAT, usage = {.Sampled, .Color_Target}}
		e1, e2: gpu.Error
		b.color, e1 = gpu.texture_create(d, desc)
		b.out, e2 = gpu.texture_create(d, desc)
		b.size = size
		b.fresh = true
		if e1 != .None || e2 != .None {
			for t in ([]gpu.Texture{b.color, b.out}) {
				if t != 0 do gpu.texture_destroy(d, t)
			}
			b.color, b.out = 0, 0
			return .Device
		}
	}
	r := r
	own := r == nil
	if own {
		// Its last submit is done before it records again.
		_ = gpu.wait(d, g.recorder.point)
		r = &g.recorder
		gpu.begin(r)
	}
	// After the frame's draws (a barrier also waits for earlier submits).
	gpu.barrier(r, {.Color_Output}, {.Fragment})
	if b.fresh {
		gpu.texture_init(r, b.color)
		gpu.texture_init(r, b.out)
		b.fresh = false
	}
	err: o3d.Error
	if !blit(&g.blit, r, target, b.color, o3d_gpu.LIGHT_FORMAT, .Nearest) {
		err = .Device
	}
	if err == nil {
		params := o3d.Motion_Blur{max_blur = o3d.MOTION_MAX_BLUR * f32(size.y), depth_scale = FRAME_BLUR_DEPTH_SCALE}
		err = o3d_gpu.record_motion_blur(&g.renderer, &b.tables, r, b.color, velocity, nearness, b.out, size.x, size.y, params)
	}
	if err == nil {
		gpu.barrier(r, {.Color_Output}, {.Fragment})
		if !blit(&g.blit, r, b.out, target, .RGBA8_Unorm, .Nearest) {
			err = .Device
		}
	}
	if own {
		gpu.barrier(r, {.Color_Output}, {.Fragment, .Copy, .Compute})
		_ = gpu.submit(r)
	}
	return err
}
