package platform

import "core:testing"
import win "deps:oplat/window"

// Events' positions are window/'s logical pixels, scaled to framebuffer
// pixels by the window's scale, not by the user's UI scale.
@(test)
test_pointer_pixels_follow_the_window_scale :: proc(t: ^testing.T) {
	p := Platform {
		pixel_density = 1,
		dpi_scale     = 2,
	}
	defer delete(p.input.events)
	ev := win.Event{kind = .Mouse_Move, x = 100, y = 50}
	input_event(&p, &ev)
	testing.expect_value(t, p.input.mouse, [2]f32{100, 50})
	p.pixel_density, p.dpi_scale = 1.6, 1.6
	input_event(&p, &ev)
	testing.expect_value(t, p.input.mouse, [2]f32{160, 80})
}

@(test)
test_frame_input_changed_ignores_transport_only_events :: proc(t: ^testing.T) {
	p: Platform
	p.had_event = true
	testing.expect(t, !frame_input_changed(&p))

	p.input.mouse = {10, 20}
	testing.expect(t, frame_input_changed(&p))
	p.input.mouse_prev = p.input.mouse
	testing.expect(t, !frame_input_changed(&p))

	// Edges are the events this frame's pump saw; held keys are state.
	p.input.key_down[.A] = true
	testing.expect(t, !frame_input_changed(&p))
	append(&p.input.events, Event{kind = .Key_Release, key = .A})
	testing.expect(t, frame_input_changed(&p))
	delete(p.input.events)
}

// Each key window/ names maps to at most one Key, and every Key but F13 to
// F24 (which window/ doesn't name) comes from one of window/'s keys.
@(test)
test_keys_map_one_to_one :: proc(t: ^testing.T) {
	key_of := KEY_OF
	seen: [Key]int
	for k in key_of do seen[k] += 1
	for n, k in seen {
		#partial switch k {
		case .None:
		case .F13 ..= .F24:
			testing.expect_value(t, n, 0)
		case .Enter:
			testing.expectf(t, n == 2, "Enter comes from Enter and the keypad's Enter: %d", n)
		case:
			testing.expectf(t, n == 1, "%v comes from %d keys", k, n)
		}
	}
}

// The keypad's Enter is Return (RAD's window layer maps both to it).
@(test)
test_keypad_enter_is_return :: proc(t: ^testing.T) {
	key_of := KEY_OF
	testing.expect_value(t, key_of[.Numpad_Enter], Key.Enter)
	testing.expect_value(t, key_of[.Enter], Key.Enter)
}

// As RAD's window layer: a character is text whatever the modifiers (AltGr's,
// Control and Alt together on Windows), but one with Alt alone (WM_SYSCHAR)
// isn't, except on macOS, where Option types characters.
@(test)
test_text_typed_with_modifiers :: proc(t: ^testing.T) {
	testing.expect(t, text_typed({}))
	testing.expect(t, text_typed({.Shift}))
	testing.expect(t, text_typed({.Control, .Alt}))
	testing.expect(t, text_typed({.Control}))
	testing.expect_value(t, text_typed({.Alt}), ODIN_OS == .Darwin)
}

// Focus leaving the window lets go of what is held as state, with no
// release event (RAD's), and the window counts as unfocused.
@(test)
test_focus_lost_sends_no_release :: proc(t: ^testing.T) {
	inp: Input
	defer delete(inp.events)
	inp.focused = true
	inp.mb_down[.Left] = true
	inp.key_down[.LCtrl] = true
	inp.mods = {.Control}
	input_focus_lost(&inp)
	testing.expect(t, !inp.focused && !inp.mb_down[.Left] && !inp.key_down[.LCtrl] && inp.mods == {})
	testing.expect_value(t, len(inp.events), 0)
}

// Through the pump: focus leaving the window sends no release (RAD's
// window layer sends none), the pointer is parked at (-100, -100) only once
// the window has been unfocused and the pointer idle for half a second, and
// never while the window has the focus.
@(test)
test_pump_focus_loss_and_parking :: proc(t: ^testing.T) {
	p: Platform
	defer delete(p.input.events)
	defer delete(p.input.dropped_files)
	defer delete(p.waited)
	p.pixel_density = 1
	p.input.primed, p.input.focused = true, true
	p.input.mb_down[.Left] = true
	p.input.moved_ns = now_ns()
	append(&p.waited, win.Event{kind = .Focus, focused = false})
	_pump(&p)
	for e in p.input.events do testing.expect(t, e.kind != .Mouse_Release)
	testing.expect(t, !p.input.focused && !p.input.mb_down[.Left])
	testing.expect(t, p.input.mouse != {-100, -100}) // not idle half a second yet
	p.input.moved_ns = now_ns() - 600_000_000
	_pump(&p)
	testing.expect_value(t, p.input.mouse, [2]f32{-100, -100})
	append(&p.waited, win.Event{kind = .Focus, focused = true}, win.Event{kind = .Mouse_Move, x = 5, y = 5})
	_pump(&p)
	testing.expect(t, p.input.focused)
	testing.expect(t, p.input.mouse != {-100, -100})
	_pump(&p)
	testing.expect(t, p.input.mouse != {-100, -100}) // focused: never parked
}

// As RAD's target_hz (raddbg_core.c:12200-12247): the display's rate for the
// first 32 frames and while the frames keep up with it; else the first
// standard rate at or below it that the frames keep within, whose signed
// difference then stops the search (RAD's own rule).
@(test)
test_frame_rate_follows_rads_targets :: proc(t: ^testing.T) {
	work :: proc(us: u64) -> (w: [64]u64) {
		for &x in w do x = us
		return
	}
	fast, slow, slower := work(5000), work(10000), work(30000)
	testing.expect_value(t, frame_target_hz(144, slow[:], 32), 144)
	testing.expect_value(t, frame_target_hz(144, fast[:], 33), 144)
	testing.expect_value(t, frame_target_hz(144, slow[:], 33), 60)
	testing.expect_value(t, frame_target_hz(60, slower[:], 33), 60)
	testing.expect_value(t, frame_target_hz(144, slow[:4], 33), 60)
}

// Text that comes right after a mapped key press is that press's text
// (`from_press`), whatever its characters; text on its own (an input
// method's commit), after another event, composed (a dead key, an input
// method), or after a key the set doesn't map, is not.
@(test)
test_pump_marks_a_press_text :: proc(t: ^testing.T) {
	p: Platform
	defer delete(p.input.events)
	defer delete(p.input.dropped_files)
	defer delete(p.waited)
	p.pixel_density = 1
	p.input.primed, p.input.focused = true, true
	key :: proc(p: ^Platform, k: win.Key) {
		append(&p.waited, win.Event{kind = .Key_Down, key = k})
	}
	text :: proc(p: ^Platform, s: string, composed := false) {
		ev := win.Event{kind = .Text, composed = composed}
		copy(ev.text_buf[:], s)
		ev.text_len = u8(len(s))
		append(&p.waited, ev)
	}
	motion :: proc(p: ^Platform) {
		append(&p.waited, win.Event{kind = .Mouse_Move})
	}
	marks :: proc(p: ^Platform) -> (out: [dynamic]bool) {
		out = make([dynamic]bool, context.temp_allocator)
		for e in p.input.events do if e.kind == .Text do append(&out, e.from_press)
		return
	}
	key(&p, .R)
	text(&p, "к")
	text(&p, "日")
	_pump(&p)
	m := marks(&p)
	testing.expect(t, len(m) == 2 && m[0] && !m[1], "the press's text, then a commit of its own")
	key(&p, .R)
	motion(&p)
	text(&p, "r")
	_pump(&p)
	m = marks(&p)
	testing.expect(t, len(m) == 1 && !m[0], "after another event it isn't the press's")
	key(&p, .Enter)
	text(&p, "\n")
	_pump(&p)
	m = marks(&p)
	testing.expect(t, len(m) == 1 && m[0], "Enter's newline is its press's")
	// composed, or after a key the set doesn't map: not the press's
	key(&p, .R)
	text(&p, "é", composed = true)
	key(&p, .Unknown)
	text(&p, "¥")
	_pump(&p)
	m = marks(&p)
	testing.expect(t, len(m) == 2 && !m[0] && !m[1], "composed, and an unmapped key's")
	// a repeat is a press again, its text its own
	key(&p, .R)
	text(&p, "r")
	key(&p, .R)
	text(&p, "r")
	_pump(&p)
	m = marks(&p)
	testing.expect(t, len(m) == 2 && m[0] && m[1], "each repeat's text")
}
