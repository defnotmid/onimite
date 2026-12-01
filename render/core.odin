// Package render is the preview's frame, as onib's: ovg draws the whole
// frame (the UI's boxes and text, the timeline, the video frame and
// thumbnails other threads render, `Picture`s) as one canvas into the frame
// image, then the image is shown. On the GPU device the canvas records into
// the frame's recorder, its last draw the frame image scaled over the
// surface's image; with no device (a machine whose only GPU is a software
// one, or none) the canvas draws on the CPU and the image's pixels are
// copied into the window's own pixels, which oplat's window shows without a
// GPU.
package render

import "core:time"
import vg "deps:ovg"
import vgg "deps:ovg/gpu"
import gpu "deps:oplat/gpu"
import win "deps:oplat/window"

Renderer :: struct {
	// Nil: the frame is drawn on the CPU and shown as the window's pixels.
	device:         ^gpu.Device,
	// The surface the frames present to, and its images' format.
	surface:        gpu.Surface,
	surface_format: gpu.Format,
	// 0: headless, with nothing to show the CPU's frames in.
	window:         win.Window,
	// What draws the window's canvas (the caller's, on its backend).
	vgr:            ^vg.Renderer,
	// What other threads draw for the window (image_borrow).
	pictures:       ^Pictures,
	fb_w, fb_h:     u32,
	// The ovg image the frame is drawn into (so its layers can read what is
	// drawn, as a backdrop blur does), shown each frame or read back by
	// end_frame_capture.
	frame:          vg.Image_Id,
	// The frames' recorders, used in turn: one records while the GPU runs
	// the other (ovg keeps a recorder's address until it is submitted).
	recorders:      [2]gpu.Recorder,
	ready:          bool,
	next:           int,
	// onimite: the texture pictures made elsewhere that the canvas names
	// (the worker's video frame, thumbnails, band strips; image_borrow), by
	// picture, and whether this frame drew each: one it didn't goes at its
	// end (end_frame), before the texture can be.
	borrowed:       [dynamic]Borrowed,
}

// A texture picture bound to the window's vg.Renderer under its key, and
// the canvas's image naming it.
@(private)
Borrowed :: struct {
	key:   u64,
	id:    vg.Image_Id,
	flags: vg.Image_Flags,
	used:  bool,
}

// The keys of the texture pictures the window's vg.Renderer borrows, apart
// from the media images' (decode keys) and ovg's own (SVG and Lottie).
@(private)
PICTURE_KEYS :: u64(1) << 62

// What failed to set up the preview's drawing (onimite).
Error :: enum u8 {
	None,
	// ovg's GPU backend didn't start on the device.
	Backend,
	// The UI's font doesn't load.
	Font,
}

init :: proc(r: ^Renderer, vgr: ^vg.Renderer, device: ^gpu.Device, surface: gpu.Surface, window: win.Window, pictures: ^Pictures) {
	r.vgr, r.device, r.surface, r.window, r.pictures = vgr, device, surface, window, pictures
	if device != nil {
		r.surface_format = gpu.surface_format(device, surface)
		r.ready = true
		for &rec in r.recorders {
			r.ready &&= gpu.recorder_init(device, &rec) == .None
		}
	}
}

destroy :: proc(r: ^Renderer) {
	if r.device != nil {
		_ = gpu.wait(r.device, gpu.submitted(r.device))
		for &rec in r.recorders {
			if rec.device != nil do gpu.recorder_destroy(&rec)
		}
	}
	delete(r.borrowed)
}

// The frame image, at the window's size: made on the first frame, resized
// in place (the same id) when the window is.
begin_frame :: proc(r: ^Renderer, c: ^vg.Canvas, w, h: u32) -> vg.Image_Id {
	if !vg.image_id_valid(r.frame) {
		r.frame, _ = vg.create_image_empty(c, w, h, .RGBA8, {.Premultiplied})
	} else if w != r.fb_w || h != r.fb_h {
		vg.realloc_image(c, r.frame, w, h, .RGBA8, {.Premultiplied})
	}
	r.fb_w, r.fb_h = w, h
	for &b in r.borrowed {
		b.used = false
	}
	return r.frame
}

// Run what `c` recorded this frame (all of it into the frame image) and show
// the image, if the surface gives an image to show it in (`shown`). Returns
// the time spent flushing `c`. onimite: the window's thread never waits on
// the compositor: a window nobody sees (hidden, minimized, occluded, or on
// a display that's asleep) may give no image back, and none ready shows
// nothing this time. The caller paces.
end_frame :: proc(r: ^Renderer, c: ^vg.Canvas) -> (flush_ns: i64, shown: bool) {
	t0 := time.tick_now()
	if r.device == nil {
		_ = vg.renderer_flush(r.vgr, c)
		flush_ns = i64(time.tick_diff(t0, time.tick_now()))
		// The frame image's pixels (premultiplied over an opaque background),
		// copied into the window's.
		if src, ok := vg.renderer_image_pixels(r.vgr, r.frame); ok {
			shown = show_pixels(r, src)
		}
		borrowed_sweep(r, c)
		pictures_after_frame(r.pictures, c)
		return
	}
	if !r.ready {
		_ = vg.renderer_flush(r.vgr, c)
		borrowed_sweep(r, c)
		return i64(time.tick_diff(t0, time.tick_now())), false
	}
	rec := &r.recorders[r.next]
	r.next = (r.next + 1) % len(r.recorders)
	// Its last frame is done before it records again.
	_ = gpu.wait(r.device, rec.point)
	gpu.begin(rec)
	image, ok := gpu.acquire(rec, r.surface, r.fb_w, r.fb_h)
	if ok {
		// The frame image over the surface's image, scaled to its size.
		w, h := gpu.texture_size(r.device, image)
		draw_frame_over_screen(r, c, f32(w), f32(h))
		out := vgg.Output{texture = image, format = r.surface_format, width = w, height = h, recorder = rec}
		_ = vg.renderer_flush(r.vgr, c, vgg.output(&out))
		shown = true
	} else {
		_ = vg.renderer_flush(r.vgr, c)
	}
	flush_ns = i64(time.tick_diff(t0, time.tick_now()))
	if ok {
		_ = gpu.submit(rec)
	}
	borrowed_sweep(r, c)
	pictures_after_frame(r.pictures, c)
	return
}

// The frame image drawn over the whole screen target, `w` x `h` pixels.
@(private = "file")
draw_frame_over_screen :: proc(r: ^Renderer, c: ^vg.Canvas, w, h: f32) {
	vg.save(c)
	defer vg.restore(c)
	vg.set_render_target(c, nil)
	vg.reset_transform(c)
	path: vg.Path
	defer vg.path_destroy(&path)
	vg.path_rect(&path, 0, 0, w, h)
	vg.fill_path(c, &path, vg.paint_image(r.frame, 0, 0, w, h, 0, 1))
}

// The CPU frame's pixels (RGBA8) shown as the window's own, row by row;
// false when the window gives none to write. Headless, there is nothing to
// show them in, and the frame counts as shown.
@(private = "file")
show_pixels :: proc(r: ^Renderer, src: vg.Image_Source) -> bool {
	if r.window == 0 do return true
	w, h := min(src.width, r.fb_w), min(src.height, r.fb_h)
	frame, err := win.begin_frame(r.window, i32(w), i32(h))
	if err != .None do return false
	row := int(w) * 4
	stride := int(src.row_stride) if src.row_stride != 0 else int(src.width) * 4
	for y in 0 ..< int(h) {
		copy(frame.pixels[y * int(frame.stride_bytes):][:row], src.data[y * stride:][:row])
	}
	return win.end_frame(r.window, frame) == .None
}

// onimite: end_frame_capture finishes the frame into the frame image and
// returns it as tightly packed RGBA8 (for smoke tests and screenshots
// without a compositor).
end_frame_capture :: proc(r: ^Renderer, c: ^vg.Canvas, allocator := context.allocator) -> (pixels: []u8, ok: bool) {
	_ = vg.renderer_flush(r.vgr, c)
	borrowed_sweep(r, c)
	pictures_after_frame(r.pictures, c)
	read, err := vg.renderer_read_image(r.vgr, r.frame, allocator)
	return read, err == nil
}

// onimite: picture `p` (made on another thread) as an image to paint with
// vg.paint_image, sampled by `flags`: a texture bound under the picture's
// key on its first frame, a software picture as its own image (pictures_run
// wrote it).
image_borrow :: proc(r: ^Renderer, c: ^vg.Canvas, p: Picture, flags: vg.Image_Flags = {}) -> vg.Image_Id {
	if p.texture == 0 {
		if p.key == 0 || int(p.key) > len(r.pictures.images) do return {}
		id := r.pictures.images[p.key - 1]
		if info, ok := vg.image_info(c, id); ok && info.flags != flags {
			vg.image_set_flags(c, id, flags)
		}
		return id
	}
	key := PICTURE_KEYS | p.serial
	for &b in r.borrowed {
		if b.key == key {
			if b.flags != flags {
				vg.image_set_flags(c, b.id, flags)
				b.flags = flags
			}
			b.used = true
			return b.id
		}
	}
	vgg.borrow_texture(r.vgr, key, p.texture, {width = p.size.x, height = p.size.y, format = .RGBA8})
	id, err := vg.create_image_shared_empty(c, key, p.size.x, p.size.y, .RGBA8, flags)
	if err != nil {
		vg.renderer_release(r.vgr, key)
		return {}
	}
	append(&r.borrowed, Borrowed{key = key, id = id, flags = flags, used = true})
	return id
}

// The texture pictures this frame didn't draw: the canvas lets go of their
// images and the renderer of their textures (the picture's owner destroys
// the texture once the work that sampled it is done).
@(private = "file")
borrowed_sweep :: proc(r: ^Renderer, c: ^vg.Canvas) {
	kept := 0
	for b in r.borrowed {
		if b.used {
			r.borrowed[kept] = b
			kept += 1
		} else {
			vg.delete_image(c, b.id)
			vg.renderer_release(r.vgr, b.key)
		}
	}
	resize(&r.borrowed, kept)
}
