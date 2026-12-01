package onimite

import "core:slice"
import "core:sync"
import "deps:o3d"
import o3d_gpu "deps:o3d/oplatgpu"
import vg "deps:ovg"
import vggpu "deps:ovg/gpu"
import gpu "deps:oplat/gpu"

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

// Prepares the frame's jobs for the rows that record them
// (`view3d_job_run`): o3d makes
// and uploads what they draw. The tables stay read-locked until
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

// A canvas row's work (vg.run_external): records the job's render into its
// image on the frame's recorder, its video maps bound to the frames made by
// the rows before it, in `images` (the canvas's or the player's). ovg puts
// barriers before and after the row, which order the frames it samples
// and the layer's image, written by a copy, before the draws that read it.
// Once per prepare (a frame drawn again keeps what it drew).
view3d_job_run :: proc(user: rawptr, recorder: rawptr, images: ^vg.Image_Store) {
	job := (^View3d_Job)(user)
	if recorder == nil {
		view3d_job_run_software(job, images)
		return
	}
	if !job.prepared {
		return
	}
	job.prepared = false
	g, v := job.gpu, job.media
	r := (^gpu.Recorder)(recorder)
	target := vggpu.image_store_texture(images, job.image)
	if target == 0 {
		return
	}
	for b in job.videos {
		if frame := vggpu.image_store_texture(images, b.image); frame != 0 {
			o3d_gpu.texture_set_external(&g.renderer, &v.textures, b.texture, frame)
		}
	}
	job.err = o3d_gpu.record(&g.renderer, g.jobs[job.slot], target, r)
	if job.err == nil && vg.image_id_valid(job.depth_image) {
		if depth := vggpu.image_store_texture(images, job.depth_image); depth != 0 {
			job.err = o3d_gpu.record_depth_into(&g.renderer, g.jobs[job.slot], depth, job.far, r)
		}
	}
	for b in job.videos {
		o3d_gpu.texture_set_external(&g.renderer, &v.textures, b.texture, 0)
	}
}


// The CPU's turn at the job's row: the images it samples are drawn by now;
// it renders into the layer's image, and its depth image when a shader
// reads it. It reads the tables, which builders may add to meanwhile, under
// their shared lock, held only here: o3d's CPU render waits only for its
// own tasks, while a wider hold (the whole flush or play) could wait for a
// pool task that is a builder wanting the lock exclusively.
@(private)
view3d_job_run_software :: proc(job: ^View3d_Job, images: ^vg.Image_Store) {
	if job.software == nil {
		return
	}
	sync.shared_lock(&job.media.lock)
	defer sync.shared_unlock(&job.media.lock)
	pixels_of :: proc(images: ^vg.Image_Store, id: vg.Image_Id) -> []u8 {
		e, ok := vg.image_store_get(images, id)
		return e.image.pixels if ok else nil
	}
	v, sw := job.media, job.software
	for b in job.videos {
		if px := pixels_of(images, b.image); px != nil {
			if info, ok := vg.image_store_info(images, b.image); ok {
				o3d.software_set_external(sw, b.texture, px, int(info.width), int(info.height), halves = info.format == .RGBA16F)
			}
		}
	}
	defer for b in job.videos {
		o3d.software_set_external(sw, b.texture, nil, 0, 0)
	}
	w, h := int(job.width), int(job.height)
	// resolved straight into the layer's image (o3d keeps no frame of its own)
	o3d.software_render(sw, &job.scene, &v.geometries, &v.shaders, w, h, job.pool, &v.textures, out = pixels_of(images, job.image))
	if vg.image_id_valid(job.depth_image) {
		if out := pixels_of(images, job.depth_image); len(out) >= w * h * 8 {
			o3d.software_depth_image(sw, job.far, slice.reinterpret([]f16, out)[:w * h * 4])
		}
	}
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
