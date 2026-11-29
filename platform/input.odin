package platform

import "core:strings"
import win "deps:oplat/window"

// The keyboard's keys, by position (window/'s keys, mapped below).
Key :: enum u8 {
	None,
	A,
	B,
	C,
	D,
	E,
	F,
	G,
	H,
	I,
	J,
	K,
	L,
	M,
	N,
	O,
	P,
	Q,
	R,
	S,
	T,
	U,
	V,
	W,
	X,
	Y,
	Z,
	Zero,
	One,
	Two,
	Three,
	Four,
	Five,
	Six,
	Seven,
	Eight,
	Nine,
	F1,
	F2,
	F3,
	F4,
	F5,
	F6,
	F7,
	F8,
	F9,
	F10,
	F11,
	F12,
	F13,
	F14,
	F15,
	F16,
	F17,
	F18,
	F19,
	F20,
	F21,
	F22,
	F23,
	F24,
	Space,
	Enter,
	Escape,
	Backspace,
	Delete,
	Tab,
	Home,
	End,
	Page_Up,
	Page_Down,
	Insert,
	Left,
	Right,
	Up,
	Down,
	Grave,
	Minus,
	Equal,
	Left_Bracket,
	Right_Bracket,
	Backslash,
	Semicolon,
	Apostrophe,
	Comma,
	Period,
	Slash,
	Caps_Lock,
	Scroll_Lock,
	Num_Lock,
	Print_Screen,
	Pause,
	Menu,
	Num_0,
	Num_1,
	Num_2,
	Num_3,
	Num_4,
	Num_5,
	Num_6,
	Num_7,
	Num_8,
	Num_9,
	Num_Slash,
	Num_Star,
	Num_Minus,
	Num_Plus,
	Num_Period,
	LShift,
	RShift,
	LCtrl,
	RCtrl,
	LAlt,
	RAlt,
}

Mouse_Button :: enum u8 {
	Left,
	Middle,
	Right,
}

// A modifier held with an event; Control is ⌘ on macOS.
Modifier :: enum u8 {
	Control,
	Shift,
	Alt,
}
Modifiers :: bit_set[Modifier;u8]

// One OS event, as RAD Debugger's window layer gives them (WM_Event): in
// the order they came, each at its own pointer position with the modifiers
// held then. A key's press (`repeat`: auto-repeated while held) or release;
// a mouse button's; a character typed (Enter types '\n', as RAD's window
// layer gives it; a chord with Control or Alt types nothing); the wheel, in
// RAD's units (120 a notch, right and down positive).
Event_Kind :: enum u8 {
	Key_Press,
	Key_Release,
	Mouse_Press,
	Mouse_Release,
	Text,
	Scroll,
}
Event :: struct {
	kind:      Event_Kind,
	key:       Key,
	button:    Mouse_Button,
	repeat:    bool,
	modifiers: Modifiers,
	position:  [2]f32, // pixels
	delta:     [2]f32, // Scroll
	character: rune, // Text
	// Text the key press just before it typed, where an input method's
	// commit (or a dead key's composition) comes on its own (oui's and
	// onib's rule).
	from_press: bool,
}
// RAD's wheel units a notch (WHEEL_DELTA).
WHEEL_NOTCH :: 120

Input :: struct {
	key_down:      [Key]bool, // level state, from events
	mb_down:       [Mouse_Button]bool,
	mouse:         [2]f32, // pixels
	mouse_prev:    [2]f32,
	mouse_delta:   [2]f32,
	events:        [dynamic]Event, // this frame's, in order
	// The modifiers held, as the last key event carried them, seeded when
	// focus arrives.
	mods:          Modifiers,
	// Whether the window has the keyboard's focus; unfocused, the pointer
	// is away (at -100, -100, as RAD's) half a second after it last moved.
	focused:       bool,
	// The last event was a mapped key press: text now is its text
	// (`from_press`), unless an input method composed it.
	after_press:   bool,
	moved_ns:      u64,
	dropped_files: [dynamic]string, // dropped on the window this frame (owned)
	primed:        bool, // first tick has established button state
	user_seen:     bool, // a real motion, button, or key event has arrived
}

// The Key of each of window/'s keys (.None for those the set doesn't
// name); the keypad's Enter is Return (RAD's window layer maps both to it).
// Control is ⌘ on macOS.
KEY_OF :: #partial [win.Key]Key {
	.A             = .A,
	.B             = .B,
	.C             = .C,
	.D             = .D,
	.E             = .E,
	.F             = .F,
	.G             = .G,
	.H             = .H,
	.I             = .I,
	.J             = .J,
	.K             = .K,
	.L             = .L,
	.M             = .M,
	.N             = .N,
	.O             = .O,
	.P             = .P,
	.Q             = .Q,
	.R             = .R,
	.S             = .S,
	.T             = .T,
	.U             = .U,
	.V             = .V,
	.W             = .W,
	.X             = .X,
	.Y             = .Y,
	.Z             = .Z,
	.Num_0         = .Zero,
	.Num_1         = .One,
	.Num_2         = .Two,
	.Num_3         = .Three,
	.Num_4         = .Four,
	.Num_5         = .Five,
	.Num_6         = .Six,
	.Num_7         = .Seven,
	.Num_8         = .Eight,
	.Num_9         = .Nine,
	.F1            = .F1,
	.F2            = .F2,
	.F3            = .F3,
	.F4            = .F4,
	.F5            = .F5,
	.F6            = .F6,
	.F7            = .F7,
	.F8            = .F8,
	.F9            = .F9,
	.F10           = .F10,
	.F11           = .F11,
	.F12           = .F12,
	.Space         = .Space,
	.Enter         = .Enter,
	.Numpad_Enter  = .Enter,
	.Escape        = .Escape,
	.Backspace     = .Backspace,
	.Delete        = .Delete,
	.Tab           = .Tab,
	.Home          = .Home,
	.End           = .End,
	.Page_Up       = .Page_Up,
	.Page_Down     = .Page_Down,
	.Insert        = .Insert,
	.Left          = .Left,
	.Right         = .Right,
	.Up            = .Up,
	.Down          = .Down,
	.Grave         = .Grave,
	.Minus         = .Minus,
	.Equal         = .Equal,
	.Left_Bracket  = .Left_Bracket,
	.Right_Bracket = .Right_Bracket,
	.Backslash     = .Backslash,
	.Semicolon     = .Semicolon,
	.Apostrophe    = .Apostrophe,
	.Comma         = .Comma,
	.Period        = .Period,
	.Slash         = .Slash,
	.Caps_Lock     = .Caps_Lock,
	.Scroll_Lock   = .Scroll_Lock,
	.Num_Lock      = .Num_Lock,
	.Print_Screen  = .Print_Screen,
	.Pause         = .Pause,
	.Menu          = .Menu,
	.Numpad_0      = .Num_0,
	.Numpad_1      = .Num_1,
	.Numpad_2      = .Num_2,
	.Numpad_3      = .Num_3,
	.Numpad_4      = .Num_4,
	.Numpad_5      = .Num_5,
	.Numpad_6      = .Num_6,
	.Numpad_7      = .Num_7,
	.Numpad_8      = .Num_8,
	.Numpad_9      = .Num_9,
	.Numpad_Divide = .Num_Slash,
	.Numpad_Multiply = .Num_Star,
	.Numpad_Minus  = .Num_Minus,
	.Numpad_Plus   = .Num_Plus,
	.Numpad_Decimal = .Num_Period,
	.Left_Shift    = .LShift,
	.Right_Shift   = .RShift,
	.Left_Ctrl     = .None when ODIN_OS == .Darwin else .LCtrl,
	.Right_Ctrl    = .None when ODIN_OS == .Darwin else .RCtrl,
	.Left_Super    = .LCtrl when ODIN_OS == .Darwin else .None,
	.Right_Super   = .RCtrl when ODIN_OS == .Darwin else .None,
	.Left_Alt      = .LAlt,
	.Right_Alt     = .RAlt,
}

// ---- per-frame queries ----
// Edges are the events themselves (`events`), in order, not a diff of
// level state between ticks: a press and release that land in the same
// pump (a fast tap) are both there, each where it happened.
key_down :: proc(p: ^Platform, k: Key) -> bool {return p.input.key_down[k]}
mouse_down :: proc(p: ^Platform, b: Mouse_Button) -> bool {return p.input.mb_down[b]}
mouse_pos :: proc(p: ^Platform) -> [2]f32 {return p.input.mouse}
mouse_delta :: proc(p: ^Platform) -> [2]f32 {return p.input.mouse_delta}
events :: proc(p: ^Platform) -> []Event {return p.input.events[:]}
dropped_files :: proc(p: ^Platform) -> []string {return p.input.dropped_files[:]}

any_input_down :: proc(p: ^Platform) -> bool {
	for down in p.input.key_down do if down do return true
	for down in p.input.mb_down do if down do return true
	return false
}

// Events are transport; only changed input data invalidates presentation. The
// window may deliver events that have no visible consequence, so the
// viewer must not turn the broad `had_event` bit into a permanent render clock.
frame_input_changed :: proc(p: ^Platform) -> bool {
	inp := &p.input
	return len(inp.events) > 0 || inp.mouse != inp.mouse_prev || len(inp.dropped_files) > 0
}

// The modifiers an event carries (window/'s, at the event).
modifiers_of :: proc(mods: win.Modifiers) -> (out: Modifiers) {
	if (.Super when ODIN_OS == .Darwin else .Ctrl) in mods do out += {.Control}
	if .Shift in mods do out += {.Shift}
	if .Alt in mods do out += {.Alt}
	return
}

// Whether a character typed with `mods` held is text: as RAD's window
// layer keeps WM_CHAR whatever the modifiers (AltGr's characters, Control
// and Alt together on Windows, among them) and drops WM_SYSCHAR, a
// character with Alt and no Control. On macOS Option (Alt) types
// characters, and there is no WM_SYSCHAR to drop.
text_typed :: proc(mods: Modifiers) -> bool {
	when ODIN_OS == .Darwin do return true
	return .Alt not_in mods || .Control in mods
}

// The window loses the keyboard's focus: what is held is let go as level
// state, with no release (RAD's window layer sends none, and its UI keeps
// the box a press made active).
input_focus_lost :: proc(inp: ^Input) {
	inp.focused = false
	inp.mb_down = {}
	inp.key_down = {}
	inp.mods = {}
}

input_dropped_files_clear :: proc(inp: ^Input) {
	for path in inp.dropped_files {
		delete(path)
	}
	clear(&inp.dropped_files)
}

// A mouse button's event at `at` (pixels): its level state and its press
// or release, in order.
input_button :: proc(p: ^Platform, button: win.Mouse_Button, down: bool, at: [2]f32) {
	inp := &p.input
	b: Mouse_Button
	#partial switch button {
	case .Left:
		b = .Left
	case .Middle:
		b = .Middle
	case .Right:
		b = .Right
	case:
		return
	}
	inp.mb_down[b] = down
	append(&inp.events, Event{kind = .Mouse_Press if down else .Mouse_Release, button = b, modifiers = inp.mods, position = at})
}

_pump :: proc(p: ^Platform) {
	inp := &p.input
	inp.mouse_prev = inp.mouse
	clear(&inp.events)
	input_dropped_files_clear(inp)
	p.resized = false
	p.had_event = false

	buf: [64]win.Event
	// What idle_wait woke for first, then what has come since.
	for &ev in p.waited do input_event(p, &ev)
	clear(&p.waited)
	if p.window != 0 {
		for {
			got := win.poll(buf[:])
			for &ev in got do input_event(p, &ev)
			if len(got) < len(buf) do break
		}
	}

	// Unfocused and not moved for half a second, the pointer is away (RAD's).
	if !inp.focused && now_ns() - inp.moved_ns > 500_000_000 do inp.mouse = {-100, -100}
	inp.mouse_delta = inp.mouse - inp.mouse_prev
	// A button already held when the window appears is state, not an edge:
	// without this the first tick reports a press wherever the cursor sits
	// and the matching release becomes a click on that widget.
	if !inp.primed {
		clear(&inp.events)
		inp.mouse_prev = inp.mouse
		inp.mouse_delta = {}
		inp.primed = true
	}
}

// One of window/'s events into the frame's input. Key and button state comes
// from the events, never from polled level state, but on focus.
input_event :: proc(p: ^Platform, ev: ^win.Event) {
	inp := &p.input
	p.had_event = true
	// (a mapped key press: the text right after it is its text)
	pressed := false
	defer inp.after_press = pressed
	at := [2]f32{ev.x, ev.y} * p.pixel_density
	key_of := KEY_OF
	#partial switch ev.kind {
	case .Close:
		p.should_close = true
	case .Resize, .Scale_Change:
		_update_size(p)
		p.resized = true
	case .Scroll:
		// RAD's units: a notch is 120, down and right positive.
		append(&inp.events, Event{kind = .Scroll, modifiers = modifiers_of(ev.mods), position = inp.mouse, delta = {ev.dx, ev.dy} * WHEEL_NOTCH})
	case .Key_Down:
		inp.user_seen = true
		if k := key_of[ev.key]; k != .None {
			mods := modifiers_of(ev.mods)
			inp.mods = mods
			// A repeat is flagged, or arrives as a second press of a key
			// still down; both count as typed again.
			append(&inp.events, Event{kind = .Key_Press, key = k, repeat = ev.repeat || inp.key_down[k], modifiers = mods, position = inp.mouse})
			inp.key_down[k] = true
			pressed = true
		}
	case .Key_Up:
		inp.mods = modifiers_of(ev.mods)
		if k := key_of[ev.key]; k != .None {
			inp.key_down[k] = false
			append(&inp.events, Event{kind = .Key_Release, key = k, modifiers = inp.mods, position = inp.mouse})
		}
	case .Mouse_Move:
		inp.user_seen = true
		inp.mouse = at
		inp.moved_ns = now_ns()
	case .Mouse_Down:
		inp.user_seen = true
		inp.mouse = at
		input_button(p, ev.button, true, at)
	case .Mouse_Up:
		inp.mouse = at
		input_button(p, ev.button, false, at)
	case .Mouse_Leave:
		// Buttons held across the pointer leaving are let go here as state,
		// with no release (RAD's): the compositor will not tell us later.
		inp.mb_down = {}
	case .Focus:
		if !ev.focused {
			input_focus_lost(inp)
		} else {
			// Keys already held when focus arrives send no press; they are
			// seeded from the level state once, as state, not edges.
			inp.focused = true
			inp.mods = modifiers_of(ev.mods)
			inp.key_down = {}
			held: [32]win.Key
			for k in win.held_keys(p.window, held[:]) {
				if mapped := key_of[k]; mapped != .None do inp.key_down[mapped] = true
			}
		}
	case .Text:
		// A character an event, as RAD's, whatever the modifiers but Alt
		// alone (text_typed); Enter types '\n' (window/ sends it).
		mods := modifiers_of(ev.mods)
		if text_typed(mods) {
			for r in win.event_text(ev) do append(&inp.events, Event{kind = .Text, modifiers = mods, position = inp.mouse, character = r, from_press = inp.after_press && !ev.composed})
		}
	case .Drop:
		for path in win.event_drop_paths(ev) do append(&inp.dropped_files, strings.clone(path))
	}
}
