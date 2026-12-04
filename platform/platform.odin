// Package platform is the only place that touches the window, the GPU
// device, events and the clock, on oplat (window/ and gpu/). Ported from
// ../paf/platform (itself from odincade's sketch_and_extrude). It exposes a
// native, immediate-mode-friendly surface: open a window and its GPU
// surface, `tick` once per frame to pump input and advance the clock, and
// query edge-detected keyboard/mouse state. No Raylib shapes.
package platform

import "base:intrinsics"
import "core:c"
import "core:c/libc"
import "core:sync"
import "core:thread"
import tm "core:time"
import gpu "deps:oplat/gpu"
import win "deps:oplat/window"

Platform :: struct {
	// 0: headless (`init`'s `headless`): no window, and the frames go to a
	// GPU surface nobody sees, or nowhere on the CPU.
	window:         win.Window,
	// The process's GPU device (gpu_device), nil when frames draw on the
	// CPU, and the surface its frames present to.
	device:         ^gpu.Device,
	surface:        gpu.Surface,
	surface_format: gpu.Format,
	width, height:  u32, // framebuffer size in pixels
	dpi_scale:      f32, // framebuffer pixels per UI point (display content scale)
	pixel_density:  f32, // framebuffer pixels per window coordinate
	refresh_ns:     i64, // display refresh interval in nanoseconds
	// The presentation init chose: mailbox doesn't wait for the display, so
	// the caller paces its frames (as it does a window without a device,
	// whose frames wait for nothing either).
	present_mode:   gpu.Present_Mode,
	should_close:   bool,
	resized:        bool, // framebuffer size changed since last tick
	had_event:      bool, // any event was consumed by the current tick
	input:          Input,
	cursor:         Cursor,
	// What idle_wait woke for, handled by the next tick's pump.
	waited:         [dynamic]win.Event,

	// clock
	start_ns:       u64,
	last_ns:        u64,
	frame_time:     f32, // seconds elapsed during the previous frame
	// What a frame animates by: one refresh at the rate the frames keep up
	// with, never the time measured (RAD's frame_dt).
	frame_dt:       f32,
	frame_index:    u64,
	frame_work_us:  [64]u64, // the last frames' work, an idle wait left out (RAD's frame_time_us_history)
	idle_slept:     bool, // set by idle_wait for the next tick
	idle_start_ns:  u64, // when it began to wait
}

// How frames reach the screen: Auto is mailbox where the surface supports
// it, else vsync; Immediate runs unthrottled where supported, so a
// benchmark can read frame time as GPU time.
Present :: enum u8 {
	Auto,
	Vsync,
	Mailbox,
	Immediate,
}

// The pointer's shapes, as RAD Debugger's WM_Cursor: the arrow, an
// expander's pointing hand, a text field's I-beam, and a divider's or
// slider's resize arrows.
Cursor :: enum u8 {
	Pointer,
	Hand_Point,
	IBar,
	Left_Right,
	Up_Down,
}

// What failed to open the window.
Error :: enum u8 {
	None,
	Window,
	Surface,
}

// The size a headless platform draws at, in pixels.
HEADLESS_SIZE :: [2]u32{1280, 820}

// init opens a resizable window, `w` x `h` logical pixels, and a surface
// for it on the process's GPU device (gpu_device), presenting as `present`
// says; where no device opens, a window whose frames the caller draws on
// the CPU and shows as its pixels (`device` nil). `headless`: no window, as
// a scripted drive or a capture runs, so nothing shows on the desktop: a
// surface nobody sees on the device, or nothing at all on the CPU. On
// failure `detail` says what failed (static).
init :: proc(p: ^Platform, title: string, w, h: i32, present := Present.Auto, headless := false, software := false) -> (err: Error, detail: string) {
	// SIGINT/SIGTERM close the window at the next tick.
	libc.signal(libc.SIGINT, _on_signal)
	libc.signal(libc.SIGTERM, _on_signal)
	thread.create_and_start(_signal_watchdog, self_cleanup = true)
	if !headless {
		win, werr := win.open({title = title, app_id = "onimite", width = w, height = h, flags = {.Resizable}})
		if werr != .None {
			return .Window, "the window doesn't open"
		}
		p.window = win
	}
	p.input.focused = true
	p.input.moved_ns = now_ns()
	if !software {
		p.device, _ = gpu_device(ODIN_DEBUG)
	}
	p.present_mode = .Mailbox
	if p.device != nil {
		mode: gpu.Present_Mode
		switch present {
		case .Auto, .Mailbox:
			mode = .Mailbox
		case .Vsync:
			mode = .Fifo
		case .Immediate:
			mode = .Immediate
		}
		desc := gpu.Surface_Desc{present = mode, latency = 1}
		if !headless {
			nh := win.native_handle(p.window)
			desc.display, desc.surface = nh.display, nh.surface
		}
		s, serr := gpu.surface_create(p.device, desc)
		if serr != .None {
			if p.window != 0 do win.close(p.window)
			return .Surface, "the window's GPU surface doesn't open"
		}
		p.surface, p.surface_format, p.present_mode = s, gpu.surface_format(p.device, s), mode
	}
	_update_size(p)
	p.start_ns = now_ns()
	p.last_ns = p.start_ns
	return .None, ""
}

shutdown :: proc(p: ^Platform) {
	if p.device != nil && p.surface != 0 {
		_ = gpu.wait(p.device, gpu.submitted(p.device))
		gpu.surface_destroy(p.device, p.surface)
	}
	if p.window != 0 {
		win.close(p.window)
	}
	win.shutdown()
	input_dropped_files_clear(&p.input)
	delete(p.input.dropped_files)
	delete(p.input.events)
	delete(p.waited)
	p^ = {}
}

// tick advances the clock and pumps one frame of events/input. Returns false when
// the window has been asked to close (drives `for platform.tick(&p) { ... }`).
tick :: proc(p: ^Platform) -> bool {
	now := now_ns()
	p.frame_time = f32(f64(now - p.last_ns) / 1e9)
	work_end := p.idle_slept ? p.idle_start_ns : now
	p.frame_work_us[p.frame_index % len(p.frame_work_us)] = (work_end - p.last_ns) / 1000
	p.frame_index += 1
	p.frame_dt = f32(1 / frame_target_hz(1e9 / f64(max(p.refresh_ns, 1)), p.frame_work_us[:min(p.frame_index, len(p.frame_work_us))], p.frame_index))
	p.last_ns = now
	p.idle_slept = false
	_pump(p)
	if intrinsics.atomic_load(&_signaled) {
		p.should_close = true
	}
	return !p.should_close
}

// The rate frames animate at: the display's, or after 32 frames the one of
// the standard rates at or below it that RAD's search settles on, nearest
// the frames' average work that keeps within it, its best difference kept
// signed as RAD keeps it (raddbg_core.c:12200-12247).
frame_target_hz :: proc(display_hz: f64, work_us: []u64, frame_index: u64) -> f64 {
	target := display_hz
	if frame_index <= 32 || len(work_us) == 0 do return target
	sum: u64
	for w in work_us do sum += w
	avg := i64(sum / u64(len(work_us)))
	best_diff := max(i64)
	for candidate in ([?]f64{display_hz, 60, 75, 120, 144, 165, 240, 360}) {
		if candidate > display_hz do continue
		candidate_us := i64(1_000_000 / u64(candidate))
		diff := avg - candidate_us
		if abs(diff) < best_diff && avg < candidate_us + candidate_us / 4 {target, best_diff = candidate, diff}
	}
	return target
}

// SIGINT/SIGTERM close the window at the next tick. Presenting can block in
// the driver for as long as the display is off (DPMS), so if the process is
// still there a second later the watchdog ends it.
@(private = "file")
_signaled: bool
@(private = "file")
_signal: c.int
@(private = "file")
_signal_sema: sync.Sema

@(private = "file")
_on_signal :: proc "c" (sig: c.int) {
	intrinsics.atomic_store(&_signal, sig)
	intrinsics.atomic_store(&_signaled, true)
	sync.sema_post(&_signal_sema)
}

@(private = "file")
_signal_watchdog :: proc() {
	sync.sema_wait(&_signal_sema)
	tm.sleep(tm.Second)
	libc._Exit(128 + intrinsics.atomic_load(&_signal))
}

// The clock every tick and input timestamp reads: nanoseconds since the
// process's first reading.
@(private = "file")
_clock_origin: tm.Tick
@(private = "file")
_clock_started: bool

now_ns :: proc() -> u64 {
	if !intrinsics.atomic_load(&_clock_started) {
		_clock_origin = tm.tick_now()
		intrinsics.atomic_store(&_clock_started, true)
	}
	return u64(tm.tick_since(_clock_origin))
}

// seconds since init (analogous to a wall clock for animations).
time :: proc(p: ^Platform) -> f64 {
	return f64(now_ns() - p.start_ns) / 1e9
}

set_clipboard :: proc(text: string) {
	_ = win.clipboard_set(text)
}

// The clipboard's text, frame-lived; empty when it holds none.
clipboard :: proc() -> string {
	text, _ := win.clipboard_get(context.temp_allocator)
	return text
}

// set_fullscreen switches the window to fullscreen and back; the size
// change arrives as a resize on a later tick.
set_fullscreen :: proc(p: ^Platform, on: bool) {
	if p.window != 0 do win.set_fullscreen(p.window, on)
}

// set_cursor gives the pointer `c`'s shape over the window.
set_cursor :: proc(p: ^Platform, c: Cursor) {
	if c == p.cursor do return
	p.cursor = c
	if p.window == 0 do return
	SHAPES :: [Cursor]win.Cursor{.Pointer = .Default, .Hand_Point = .Pointer, .IBar = .Text, .Left_Right = .Resize_EW, .Up_Down = .Resize_NS}
	shapes := SHAPES
	win.set_cursor(p.window, shapes[c])
}

request_close :: proc(p: ^Platform) {
	p.should_close = true
}

// The viewer uses this only after it has proven that no visible state is
// changing: it waits for the window's next event instead of polling at
// 125 Hz. What it wakes for stays for the next tick's single owning pump,
// so input wakes it immediately without splitting event dispatch across
// two paths. Headless, it sleeps.
idle_wait :: proc(p: ^Platform, milliseconds: u32 = 250) {
	// The next tick's frame_time spans this sleep — anywhere from microseconds
	// (an event lands immediately) to the full timeout — so mark it as not
	// measuring frame work.
	p.idle_slept = true
	p.idle_start_ns = now_ns()
	if p.window == 0 {
		tm.sleep(tm.Duration(milliseconds) * tm.Millisecond)
		return
	}
	buf: [64]win.Event
	got := win.wait(buf[:], tm.Duration(milliseconds) * tm.Millisecond)
	append(&p.waited, ..got)
}

_update_size :: proc(p: ^Platform) {
	if p.window == 0 {
		p.width, p.height = HEADLESS_SIZE.x, HEADLESS_SIZE.y
		p.pixel_density, p.dpi_scale = 1, 1
		p.refresh_ns = 1_000_000_000 / 60
		return
	}
	pw, ph := win.pixel_size(p.window)
	p.width = u32(max(pw, 1))
	p.height = u32(max(ph, 1))
	p.pixel_density = win.scale(p.window)
	if p.pixel_density <= 0 do p.pixel_density = 1
	p.dpi_scale = p.pixel_density
	hz := win.refresh_hz(p.window)
	p.refresh_ns = i64(1e9 / f64(hz if hz > 0 else 60))
}
