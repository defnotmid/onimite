package onimite_encode

import oksl "deps:oksl"
import video "deps:oicut/video"
import gpu "deps:oplat/gpu"

// Converts GPU-rendered frames to NV12 on the GPU (rgba_to_nv12.comp) and
// reads them back pipelined. Each frame is one submit: `gpu_nv12_begin`
// starts a slot's recorder, the caller records the frame's render into the
// slot's RGBA target through it, and `gpu_nv12_submit` records the
// conversion after it and submits. `feed` hands the frames that are done to
// the encoder as they are, in CPU-readable memory (the encoder reads them
// there: no copy), and `reserve` frees the oldest slot once the encoder is
// done with it. With GPU_NV12_SLOTS frames in flight the render loop records
// frame N+1 while earlier ones convert and encode, and it reads back 1.5
// bytes a pixel instead of 4. The samples are bit-identical to the CPU
// path's (oicut's rgba_to_i420 with the same coefficients).
//
// Each slot has its own recorder, RGBA target and planes: with shared ones,
// the next frame could overwrite them while the previous conversion or the
// encoder still used them. The slots' recorders stay where `init` made them
// (ovg and o3d keep a recorder's address until it is submitted), so a
// GPU_NV12 doesn't move while frames are in flight.
//
//     g: GPU_NV12
//     gpu_nv12_init(&g, device, w, h)
//     for f in frames {
//         gpu_nv12_reserve(&g, &e)
//         target, recorder := gpu_nv12_begin(&g)
//         render(f, target, recorder)
//         gpu_nv12_submit(&g, f)
//         gpu_nv12_feed(&g, &e, wait = false)
//     }
//     gpu_nv12_finish(&g, &e)

// Frames between render and encoder: rendering and converting, or queued in
// the encoder's ring (which reads them in place).
GPU_NV12_SLOTS :: 6

GPU_NV12 :: struct {
	device:   ^gpu.Device,
	pipeline: gpu.Compute_Pipeline,
	slots:    [GPU_NV12_SLOTS]GPU_NV12_Slot,
	head:     int, // oldest frame in flight
	count:    int,
	// Of the `count` from `head`, those handed to the encoder.
	handed:   int,
	// The slot `begin` started and `submit` hasn't submitted: -1 when none.
	open:     int,
	width:    int,
	height:   int,
	// Luma bytes per row (a multiple of 8); chroma rows are half of it.
	y_stride: int,
	size:     int,
	// The conversion's push block, its source and destination set per slot.
	push:     GPU_NV12_Push,
}

@(private)
GPU_NV12_Slot :: struct {
	recorder: gpu.Recorder,
	target:   gpu.Texture,
	// The planes, which the shader writes straight into CPU-readable memory.
	planes:   gpu.Slab,
	// The slot's submit.
	point:    gpu.Timeline,
	frame:    int,
	// The encoder's number for the frame once handed to it (`write_nv12`).
	queued:   i64,
	// `target` initialized (gpu.texture_init), in the slot's first frame.
	ready:    bool,
}

// rgba_to_nv12.comp's push block, field for field.
@(private)
GPU_NV12_Push :: struct {
	source:      gpu.Texture,
	destination: gpu.Gpu_Ptr,
	ky, ku, kv:  [4]i32, // R, G and B weights, then the y bias, the chroma bias, the chroma max
	size:        [4]u32, // width, height, y_stride (bytes), uv plane offset (bytes)
}

@(private)
RGBA_TO_NV12_COMP :: #load("rgba_to_nv12.comp", string)

// `.Gpu_Unsupported` when the device can't run the pass (the caller reads
// RGBA back and converts on the CPU instead). Sizes must be even, as for
// `open`.
gpu_nv12_init :: proc(g: ^GPU_NV12, device: ^gpu.Device, width, height: int) -> Error {
	g^ = {device = device, width = width, height = height, open = -1}
	g.y_stride = (width + 7) &~ 7
	g.size = g.y_stride * height * 3 / 2

	m, errors, compiled := oksl.compile(RGBA_TO_NV12_COMP, {profile = .Glsl, stage = .Compute, layout = .Oplat, no_cpu = true, no_spirv = ODIN_OS == .Darwin, no_msl = ODIN_OS != .Darwin})
	defer oksl.destroy(m)
	// The shader is fixed, so failing to compile it is a bug in it or in oksl.
	assert(compiled, oksl.format_errors(errors, context.temp_allocator))
	assert(m.push.size == size_of(GPU_NV12_Push))
	shader := gpu.Shader {
		spirv       = ([^]u8)(raw_data(m.spirv))[:len(m.spirv) * size_of(u32)],
		spirv_entry = oksl.SPIRV_ENTRY,
		msl         = m.msl,
		msl_entry   = oksl.MSL_ENTRY,
	}
	err: gpu.Error
	g.pipeline, err = gpu.compute_pipeline_create(device, {shader = shader, group_size = m.threadcount})
	ok := err == .None
	for &s in g.slots {
		if !ok do break
		ok = gpu.recorder_init(device, &s.recorder) == .None
		if !ok do break
		s.target, err = gpu.texture_create(device, {width = u32(width), height = u32(height), format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled}})
		ok = err == .None
		if !ok do break
		s.planes, err = gpu.slab_create(device, .Cpu_Read, g.size)
		ok = err == .None
	}
	if !ok {
		gpu_nv12_destroy(g)
		return .Gpu_Unsupported
	}

	c := video.rgb_to_yuv_coefficients(.BT709, false)
	g.push = {
		ky = {c.y[0], c.y[1], c.y[2], c.y_bias},
		ku = {c.u[0], c.u[1], c.u[2], c.c_bias},
		kv = {c.v[0], c.v[1], c.v[2], c.c_max},
		size = {u32(width), u32(height), u32(g.y_stride), u32(g.y_stride * height)},
	}
	return nil
}

gpu_nv12_destroy :: proc(g: ^GPU_NV12) {
	d := g.device
	if d == nil {
		return
	}
	// Every slot's submit is done before what it used goes.
	for s in g.slots {
		_ = gpu.wait(d, s.point)
	}
	for &s in g.slots {
		if s.planes != 0 {gpu.slab_destroy(d, s.planes)}
		if s.target != 0 {gpu.texture_destroy(d, s.target)}
		if s.recorder.device != nil {gpu.recorder_destroy(&s.recorder)}
	}
	if g.pipeline != 0 {gpu.compute_pipeline_destroy(d, g.pipeline)}
	g^ = {}
}

// Starts recording the next frame into a free slot (`gpu_nv12_reserve`):
// the caller records its render into `target` (RGBA8, the size given to
// init) through `recorder`, then calls `gpu_nv12_submit`.
gpu_nv12_begin :: proc(g: ^GPU_NV12) -> (target: gpu.Texture, recorder: ^gpu.Recorder) {
	assert(g.count < GPU_NV12_SLOTS && g.open < 0)
	g.open = (g.head + g.count) % GPU_NV12_SLOTS
	s := &g.slots[g.open]
	gpu.begin(&s.recorder)
	if !s.ready {
		gpu.texture_init(&s.recorder, s.target)
		s.ready = true
	}
	return s.target, &s.recorder
}

// Records the conversion of the frame rendered since `gpu_nv12_begin` and
// submits the slot's recorder.
gpu_nv12_submit :: proc(g: ^GPU_NV12, frame: int) -> Error {
	assert(g.open >= 0)
	s := &g.slots[g.open]
	g.open = -1
	push := g.push
	push.source = s.target
	push.destination = gpu.slab_gpu(g.device, s.planes)
	gpu.barrier(&s.recorder, {.Color_Output}, {.Compute})
	gpu.dispatch(&s.recorder, g.pipeline, &push, u32(g.y_stride / 8 + 7) / 8, u32(g.height / 2 + 7) / 8)
	gpu.barrier(&s.recorder, {.Compute}, {.Host})
	s.point = gpu.submit(&s.recorder)
	s.frame = frame
	g.count += 1
	return nil
}

// Waits for the oldest frame in flight and gives its planes: Y, then
// interleaved U and V, both `y_stride` bytes per row. Valid until
// `gpu_nv12_release`.
gpu_nv12_wait :: proc(g: ^GPU_NV12) -> (data: []u8, frame: int, err: Error) {
	assert(g.count > 0)
	s := &g.slots[g.head]
	return slot_planes(g, s), s.frame, nil
}

// Frees the oldest slot.
gpu_nv12_release :: proc(g: ^GPU_NV12) {
	assert(g.count > 0)
	g.head = (g.head + 1) % GPU_NV12_SLOTS
	g.count -= 1
	g.handed = max(g.handed - 1, 0)
}

// Hands the converted frames not handed yet to the encoder, oldest first:
// those whose submit is done, and with `wait` at least the oldest.
gpu_nv12_feed :: proc(g: ^GPU_NV12, e: ^Encoder, wait: bool) -> Error {
	must := wait
	for g.handed < g.count {
		s := &g.slots[(g.head + g.handed) % GPU_NV12_SLOTS]
		if !must && !gpu.done(g.device, s.point) {
			break
		}
		must = false
		s.queued = write_nv12(e, slot_planes(g, s), g.y_stride) or_return
		g.handed += 1
	}
	return nil
}

// Frees the oldest slot when every one is in use, once the encoder is done
// with its frame (handed to it first if it wasn't).
gpu_nv12_reserve :: proc(g: ^GPU_NV12, e: ^Encoder) -> Error {
	if g.count < GPU_NV12_SLOTS {
		return nil
	}
	return free_oldest(g, e)
}

// Hands every frame left to the encoder and frees the slots as it finishes
// them.
gpu_nv12_finish :: proc(g: ^GPU_NV12, e: ^Encoder) -> Error {
	for g.count > 0 {
		free_oldest(g, e) or_return
	}
	return nil
}

@(private = "file")
free_oldest :: proc(g: ^GPU_NV12, e: ^Encoder) -> Error {
	if g.handed == 0 {
		gpu_nv12_feed(g, e, wait = true) or_return
	}
	wait_frame(e, g.slots[g.head].queued) or_return
	gpu_nv12_release(g)
	return nil
}

// Waits for the slot's submit and gives its planes.
@(private = "file")
slot_planes :: proc(g: ^GPU_NV12, s: ^GPU_NV12_Slot) -> []u8 {
	_ = gpu.wait(g.device, s.point)
	return gpu.slab_cpu(g.device, s.planes)[:g.size]
}
