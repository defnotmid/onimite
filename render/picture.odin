package render

import "base:runtime"
import "core:sync"
import vg "deps:ovg"
import gpu "deps:oplat/gpu"

// A picture a thread other than the window's draws for the window to show
// (the preview's video frames, thumbnails, band strips and media images): a
// texture on the window's GPU device or, where the window has none, an image
// on its software canvas. Other threads make, write and let go of either
// through the window's `Pictures`. A software picture's rows wait in its
// queue until the window's thread runs them before it draws
// (pictures_run), as a texture's upload is submitted before the frames that
// draw it; so a thread writes a picture the same way on both, and only the
// window's thread touches a software picture's pixels.
Picture :: struct {
	texture: gpu.Texture,
	// A texture picture's number, its key in the window's vg.Renderer
	// (image_borrow): unique for the window's life, unlike the handle.
	serial:  u64,
	// A software picture: 1 + its row in the window's images (0: none).
	key:     u32,
	size:    [2]u32,
}

// What another thread asked of a software picture, in order.
@(private)
Picture_Op :: struct {
	key:   u32,
	kind:  enum u8 {
		Make,
		Write,
		Free,
	},
	premultiplied: bool,
	// Make: 0, 0 and its size; Write: x, y, width, height.
	rect:  [4]u32,
	// Write: where its pixels (rect's, tightly packed RGBA8) start in the
	// queue's bytes.
	bytes: int,
}

// The window's pictures: textures on its GPU device (`device`), or software
// pictures, whose rows other threads queue and the window's thread runs.
Pictures :: struct {
	device:    ^gpu.Device,
	// Queued by other threads, under `mutex`, with the keys given back, the
	// uploads into textures and the textures let go of.
	mutex:     sync.Mutex,
	uploads:   [PICTURE_UPLOADS]Picture_Upload,
	upload:    int, // the next one taken
	retired:   [dynamic]Picture_Retired,
	ops:       [dynamic]Picture_Op,
	bytes:     [dynamic]u8,
	free_keys: [dynamic]u32,
	keys:      u32,
	// Texture pictures made so far (atomic): the next one's serial.
	serials:   u64,
	// The window's thread's: the rows taken from the queue (the two swap
	// each frame), the images and reusable backings by key - 1, and the keys
	// let go of this frame, whose images go once it is shown.
	run_ops:     [dynamic]Picture_Op,
	run_bytes:   [dynamic]u8,
	images:      [dynamic]vg.Image,
	pixels:      [dynamic][]u8,
	sizes:       [dynamic][2]u32,
	flags:       [dynamic]vg.Image_Flags,
	dirty:       [dynamic]bool,
	reuse:       [dynamic]vg.Image,
	maker:       vg.Image_Maker,
	maker_ready: bool,
	freeing:     [dynamic]u32,
}

// A texture upload's recorder and staging memory, taken in turn: one is
// free again once its last submit is done.
@(private)
Picture_Upload :: struct {
	recorder: gpu.Recorder,
	ready:    bool,
	slab:     gpu.Slab,
	size:     int,
	point:    gpu.Timeline,
}

PICTURE_UPLOADS :: 3

// A texture let go of, destroyed once the device's newest submit when it
// was let go of is done (the window's frames may still sample it).
@(private)
Picture_Retired :: struct {
	texture: gpu.Texture,
	after:   gpu.Timeline,
}

pictures_release :: proc(ps: ^Pictures, vgr: ^vg.Renderer) {
	if ps.maker_ready {
		vg.image_maker_destroy(&ps.maker)
		ps.maker_ready = false
	}
	if vgr != nil {
		for &id in ps.images {
			if vg.image_valid(id) {
				vg.image_destroy(vgr, id)
				id = {}
			}
		}
		for &dev in ps.reuse {
			vg.image_destroy(vgr, dev)
			dev = {}
		}
	}
}

pictures_destroy :: proc(ps: ^Pictures) {
	if d := ps.device; d != nil {
		_ = gpu.wait(d, gpu.submitted(d))
		for r in ps.retired do gpu.texture_destroy(d, r.texture)
		for &u in ps.uploads {
			if u.slab != 0 do gpu.slab_destroy(d, u.slab)
			if u.ready do gpu.recorder_destroy(&u.recorder)
		}
	}
	for buf in ps.pixels {
		delete(buf)
	}
	delete(ps.retired)
	delete(ps.ops)
	delete(ps.bytes)
	delete(ps.free_keys)
	delete(ps.run_ops)
	delete(ps.run_bytes)
	delete(ps.images)
	delete(ps.pixels)
	delete(ps.sizes)
	delete(ps.flags)
	delete(ps.dirty)
	delete(ps.reuse)
	delete(ps.freeing)
}

// A picture `size` big, for any thread: a texture on the device (`target`:
// one a GPU canvas draws into), else a software picture, written before the
// window draws it. Zero when the device has no texture to give.
picture_make :: proc(ps: ^Pictures, size: [2]u32, target := false, premultiplied := false) -> Picture {
	if ps.device != nil {
		usage := gpu.Texture_Usage{.Sampled}
		if target do usage += {.Color_Target}
		texture, err := gpu.texture_create(ps.device, {width = size.x, height = size.y, format = .RGBA8_Unorm, usage = usage})
		if err != .None {
			return {}
		}
		// Initialized at once, in an upload of its own, so whichever thread
		// first uses it (a write, or a render into it) finds it ready.
		sync.guard(&ps.mutex)
		u, ok := upload_take(ps)
		if !ok {
			gpu.texture_destroy(ps.device, texture)
			return {}
		}
		gpu.begin(&u.recorder)
		gpu.texture_init(&u.recorder, texture)
		u.point = gpu.submit(&u.recorder)
		return {texture = texture, serial = sync.atomic_add(&ps.serials, 1) + 1, size = size}
	}
	sync.guard(&ps.mutex)
	key: u32
	if n := len(ps.free_keys); n > 0 {
		key = pop(&ps.free_keys)
	} else {
		ps.keys += 1
		key = ps.keys
	}
	append(&ps.ops, Picture_Op{key = key, kind = .Make, premultiplied = premultiplied, rect = {0, 0, size.x, size.y}})
	return {key = key, size = size}
}

// `pixels` (RGBA8, tightly packed) into `rect` (x, y, width, height) of `p`,
// for any thread. A texture's upload runs on the device's queue before any
// frame that draws it (`wait`: and has run when this returns); a software
// picture's, on the window's thread before it draws.
picture_write :: proc(ps: ^Pictures, p: Picture, pixels: []u8, rect: [4]u32, wait := false) {
	n := int(rect[2] * rect[3] * 4)
	if n == 0 || len(pixels) < n {
		return
	}
	if p.texture != 0 {
		d := ps.device
		sync.guard(&ps.mutex)
		u, ok := upload_take(ps)
		if !ok do return
		if u.size < n {
			if u.slab != 0 do gpu.slab_destroy(d, u.slab)
			slab, err := gpu.slab_create(d, .Cpu_Write, max(n, 2 * u.size))
			if err != .None {
				u.slab, u.size = 0, 0
				return
			}
			u.slab, u.size = slab, max(n, 2 * u.size)
		}
		runtime.mem_copy_non_overlapping(raw_data(gpu.slab_cpu(d, u.slab)), raw_data(pixels), n)
		gpu.begin(&u.recorder)
		gpu.copy_buffer_to_texture(&u.recorder, gpu.slab_gpu(d, u.slab), p.texture, {x = rect[0], y = rect[1], width = rect[2], height = rect[3]})
		// Before the window's frames that sample it.
		gpu.barrier(&u.recorder, {.Copy}, {.Fragment, .Copy, .Compute})
		u.point = gpu.submit(&u.recorder)
		if wait do _ = gpu.wait(d, u.point)
		return
	}
	if p.key == 0 {
		return
	}
	sync.guard(&ps.mutex)
	start := len(ps.bytes)
	append(&ps.bytes, ..pixels[:n])
	append(&ps.ops, Picture_Op{key = p.key, kind = .Write, rect = rect, bytes = start})
}

// The next upload, taken in turn and free once its last submit is done
// (under `ps.mutex`); false when its recorder won't start.
@(private = "file")
upload_take :: proc(ps: ^Pictures) -> (^Picture_Upload, bool) {
	u := &ps.uploads[ps.upload]
	ps.upload = (ps.upload + 1) % PICTURE_UPLOADS
	if !u.ready {
		if gpu.recorder_init(ps.device, &u.recorder) != .None do return nil, false
		u.ready = true
	}
	_ = gpu.wait(ps.device, u.point)
	return u, true
}

// Lets go of `p`, for any thread: a texture is destroyed by the window's
// thread once the work that may sample it is done (pictures_after_frame);
// a software picture's image goes once the window has shown the frame that
// runs this.
picture_retire :: proc(ps: ^Pictures, p: Picture) {
	if p.texture != 0 {
		sync.guard(&ps.mutex)
		append(&ps.retired, Picture_Retired{p.texture, gpu.submitted(ps.device)})
		return
	}
	if p.key == 0 {
		return
	}
	sync.guard(&ps.mutex)
	append(&ps.ops, Picture_Op{key = p.key, kind = .Free})
}

// The window's thread, before it draws (after taking what the other threads
// published with their pictures, which they wrote first): the software
// pictures' rows queued so far, in order, uploaded as device images on `vgr`.
pictures_run :: proc(ps: ^Pictures, vgr: ^vg.Renderer) {
	if ps.device != nil {
		return
	}
	sync.mutex_lock(&ps.mutex)
	ps.ops, ps.run_ops = ps.run_ops, ps.ops
	ps.bytes, ps.run_bytes = ps.run_bytes, ps.bytes
	sync.mutex_unlock(&ps.mutex)
	for op in ps.run_ops {
		k := int(op.key) - 1
		switch op.kind {
		case .Make:
			if k >= len(ps.images) {
				n := k + 1
				resize(&ps.images, n)
				resize(&ps.pixels, n)
				resize(&ps.sizes, n)
				resize(&ps.flags, n)
				resize(&ps.dirty, n)
				resize(&ps.reuse, n)
			}
			delete(ps.pixels[k])
			w, h := op.rect[2], op.rect[3]
			ps.pixels[k] = make([]u8, int(w * h * 4))
			ps.sizes[k] = {w, h}
			ps.flags[k] = {.Premultiplied} if op.premultiplied else {}
			ps.dirty[k] = true
		case .Write:
			if k < len(ps.pixels) && ps.pixels[k] != nil {
				sx, sy, sw, sh := int(op.rect[0]), int(op.rect[1]), int(op.rect[2]), int(op.rect[3])
				dw := int(ps.sizes[k].x)
				row := sw * 4
				for r in 0 ..< sh {
					dst_at := ((sy + r) * dw + sx) * 4
					src_at := op.bytes + r * row
					if dst_at >= 0 && dst_at + row <= len(ps.pixels[k]) && src_at + row <= len(ps.run_bytes) {
						copy(ps.pixels[k][dst_at:][:row], ps.run_bytes[src_at:][:row])
					}
				}
				ps.dirty[k] = true
			}
		case .Free:
			append(&ps.freeing, op.key)
		}
	}
	clear(&ps.run_ops)
	clear(&ps.run_bytes)

	for is_dirty, k in ps.dirty {
		if !is_dirty || ps.pixels[k] == nil {
			continue
		}
		ps.dirty[k] = false
		if !ps.maker_ready {
			if vg.image_maker_init(&ps.maker, vgr) != nil {
				continue
			}
			ps.maker_ready = true
		}
		sz := ps.sizes[k]
		reuse := ps.reuse[k]
		ps.reuse[k] = {}
		dev, err := vg.make_image(&ps.maker, vg.image_source_rgba(ps.pixels[k], sz.x, sz.y), ps.flags[k], reuse)
		if err != nil {
			continue
		}
		// The last image is drawn by a frame already submitted: the next
		// one's backing.
		if old := ps.images[k]; vg.image_valid(old) {
			ps.reuse[k] = vg.image_reusable(vgr, old)
		}
		ps.images[k] = dev
	}
}

// The window's thread, once the frame is shown: the textures let go of
// whose work is done, and the images of the software pictures let go of,
// go, and their keys back to the other threads.
pictures_after_frame :: proc(ps: ^Pictures, vgr: ^vg.Renderer) {
	if d := ps.device; d != nil {
		sync.guard(&ps.mutex)
		kept := 0
		for r in ps.retired {
			if gpu.done(d, r.after) {
				gpu.texture_destroy(d, r.texture)
			} else {
				ps.retired[kept] = r
				kept += 1
			}
		}
		resize(&ps.retired, kept)
	}
	if len(ps.freeing) == 0 {
		return
	}
	for key in ps.freeing {
		k := int(key) - 1
		if k >= 0 && k < len(ps.images) {
			vg.image_destroy(vgr, ps.images[k])
			vg.image_destroy(vgr, ps.reuse[k])
			delete(ps.pixels[k])
			ps.images[k], ps.reuse[k], ps.pixels[k], ps.sizes[k], ps.flags[k], ps.dirty[k] = {}, {}, nil, {}, {}, false
		}
	}
	sync.guard(&ps.mutex)
	append(&ps.free_keys, ..ps.freeing[:])
	clear(&ps.freeing)
}
