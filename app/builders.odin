package onimite_app

import "base:runtime"
import "core:sync"
import "core:thread"
import vg "deps:ovg"
import om "../onimite"
import script "../script"

// Frame builders for `render`: frames are built on threads of their own,
// several at once, and the render loop takes them in frame order. Each
// builder owns a script state (the script loaded again: render procs are
// pure per frame; load-time data made with `shared` / `path_data` comes
// from the app's state instead of being made again), a renderer and two
// output slots (one being built, one handed over). A builder records the
// frame (ovg commands, vertices, image work); the loop plays it with the
// builder's `Frame_Player`, on the GPU or on one software backend whose
// bands run on the loop's lanes, so the working set of drawing (layer images,
// scratch, the shaders' shading) exists once, not once per builder. Clip
// frames are asked for in frame order: the loop plays in order, as the
// decoders serve one position per clip.
//
// Builders start one at a time: the set grows by one, up to one per thread
// beside the loop's, whenever the loop would wait for its next frame from a builder
// that has built one before, so a render bound by the GPU or the encoder
// keeps few script states while one bound by building uses every core. A
// builder loads its script in its first task; waiting on that says nothing
// about building (and growing then would start another load). With one
// thread there is one builder, run on the loop's thread: the same rows and
// kernels, one frame after another.
//
// Multipass shaders keep feedback buffers from frame to frame, which every
// builder's renderer would have to catch up with on its own (feedback.odin).
// Once the loop takes a frame that has them (or the range starts on one),
// the set stops growing and hands every next frame to that frame's builder
// (the lead), so the buffers advance once per frame; frames already handed
// to the others are still taken, in order.
//
// Media images decode on first use. With threads, a scout (one more script
// state) builds every SCOUT_STEP-th frame up to SCOUT_AHEAD frames past the
// ones being built and decodes the images they show, so builders rarely
// wait for a decode; the pixels are the same either way. Images count as
// used by the frame that asked, and the render loop's evictions spare
// frames not yet played, the scout's included.
SCOUT_AHEAD :: 90
SCOUT_STEP :: 6

Builder :: struct {
	worker:   Task_Thread,
	running:  bool,
	run:      ^Build_Run,
	script:   script.Script,
	renderer: om.Renderer,
	// Its canvas's owner in the loop's vg.Renderer (taken on the loop's
	// thread by builder_set_init).
	target:   vg.Target,
	// The frame being built and the slot it goes into.
	frame:    int,
	slot:     int,
	out:      [2]Built_Frame,
	ready:    bool,
	// Frames the loop has taken from it (the loop's own count).
	taken:    int,
	// Why setting up failed (strings of the builder's script).
	failure:  Failure,
}

Built_Frame :: struct {
	record: om.Frame_Record,
}

// What every builder of one render shares (read-only while they run).
Build_Run :: struct {
	script_path:  string,
	script_args:  []string,
	script_props: []string,
	// The app's script's load clock (its rows: none).
	clock:        script.Load_Clock,
	// Load-time data of the app's script state, which builders reuse
	// rather than make again (script/shared.odin).
	shared:       ^script.Shared,
	media:        ^om.Media,
	scale:        f32,
	software:     bool,
	// The GPU the player renders 3D layers on (nil: it renders them on the CPU).
	gpu3d:        ^om.View3d_Gpu,
	// What the loop draws every builder's frames with (one for the render,
	// on the loop's thread): each builder's canvas is a target of it.
	renderer:     ^vg.Renderer,
	hub:          ^om.Image_Hub,
}

Scout :: struct {
	worker:   Task_Thread,
	running:  bool,
	run:      ^Build_Run,
	script:   script.Script,
	renderer: om.Renderer,
	// (Its canvas is never taken: it records nothing that plays.)
	target:   vg.Target,
	ready:    bool,
	failed:   bool,
	frame:    int,
}

Builder_Set :: struct {
	// Builders (and the scout) run on threads of their own (false: one
	// builder, on the loop's thread).
	threaded: bool,
	run:      ^Build_Run,
	builders: []Builder,
	scout:    Scout,
	active:   int,
	// Builders in the order of the frames they build (a ring).
	order:    []int,
	head:     int,
	count:    int,
	// The next frame to hand out, and the end of the range.
	next:     int,
	end:      int,
	// Multipass shaders seen: only `lead` builds from now on.
	ordered:  bool,
	lead:     int,
}

// Up to one builder per thread beside the loop's (which plays and encodes),
// one with one thread; never more than frames. `ordered`: the first frame
// has multipass shaders, so one builder builds them all. Call on the thread
// of `run.renderer`: it takes each builder's and the scout's target.
builder_set_init :: proc(s: ^Builder_Set, run: ^Build_Run, threads, start, end: int, ordered := false) {
	n := clamp(threads - 1, 1, max(end - start, 1))
	s^ = {threaded = threads > 1, run = run, builders = make([]Builder, n), order = make([]int, n), next = start, end = end}
	for &b in s.builders {
		b.run = run
		b.target = vg.renderer_target(run.renderer)
	}
	s.scout = {run = run, frame = start, target = vg.renderer_target(run.renderer)}
	if ordered {
		builder_set_lead(s, 0)
		s.active = 1
		builder_set_spawn(s, 0)
		return
	}
	builder_set_grow(s)
}

// From now on only builder `k` builds.
@(private = "file")
builder_set_lead :: proc(s: ^Builder_Set, k: int) {
	s.ordered, s.lead = true, k
}

builder_set_destroy :: proc(s: ^Builder_Set) {
	task_thread_stop(&s.scout.worker)
	s.scout.running = false
	if s.scout.ready {
		om.renderer_destroy(&s.scout.renderer)
	}
	script.unload(&s.scout.script)
	for &b in s.builders {
		task_thread_stop(&b.worker)
		b.running = false
		if b.ready {
			om.renderer_destroy(&b.renderer)
		}
		script.unload(&b.script)
		for &o in b.out {
			// images a record never played let go of: no frame draws them now
			om.retired_images_destroy(s.run.renderer, &o.record.retired)
			om.frame_record_destroy(&o.record)
		}
	}
	delete(s.builders)
	delete(s.order)
	s^ = {}
}

// Starts another builder on the next frame, if one is left.
@(private = "file")
builder_set_grow :: proc(s: ^Builder_Set) {
	if s.ordered || s.active == len(s.builders) || s.next >= s.end {
		return
	}
	s.active += 1
	builder_set_spawn(s, s.active - 1)
}

@(private = "file")
builder_set_spawn :: proc(s: ^Builder_Set, k: int) {
	if s.next >= s.end {
		return
	}
	b := &s.builders[k]
	b.frame = s.next
	s.next += 1
	s.order[(s.head + s.count) % len(s.order)] = k
	s.count += 1
	if !s.threaded {
		builder_task(b)
		return
	}
	b.running = true
	task_thread_run(&b.worker, builder_task, b)
}

// The next frame in order: waits for it, gives its builder the next frame
// to build (adding a builder when this had to wait) and returns the frame's
// slot and its builder's index. The slot stays valid until that builder's
// next take. A builder that failed to set up returns its code (its
// `failure` says why).
builder_set_take :: proc(s: ^Builder_Set) -> (out: ^Built_Frame, k: int, err: Error) {
	assert(s.count > 0)
	k = s.order[s.head]
	s.head = (s.head + 1) % len(s.order)
	s.count -= 1
	b := &s.builders[k]
	if b.taken > 0 && b.running && !task_thread_idle(&b.worker) {
		builder_set_grow(s)
	}
	if b.running {
		task_thread_wait(&b.worker)
		b.running = false
	}
	b.taken += 1
	if b.failure.code != .None {
		return nil, k, b.failure.code
	}
	out = &b.out[b.slot]
	b.slot = 1 - b.slot
	if !s.ordered && out.record.feedback {
		builder_set_lead(s, k)
	}
	if !s.ordered || k == s.lead {
		builder_set_spawn(s, k)
	}
	scout_poke(s)
	return out, k, nil
}

// Sends the scout to its next frame if it is idle and not far enough ahead.
@(private = "file")
scout_poke :: proc(s: ^Builder_Set) {
	sc := &s.scout
	if !s.threaded || sc.failed || (sc.running && !task_thread_idle(&sc.worker)) {
		return
	}
	if sc.running {
		task_thread_wait(&sc.worker)
		sc.running = false
	}
	sc.frame = max(sc.frame + SCOUT_STEP, s.next)
	if sc.frame < min(s.next + SCOUT_AHEAD, s.end) {
		sc.running = true
		task_thread_run(&sc.worker, scout_task, sc, .Low)
	} else {
		sc.frame -= SCOUT_STEP
	}
}

@(private = "file")
scout_task :: proc(data: rawptr) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	sc := (^Scout)(data)
	run := sc.run
	if !sc.ready {
		if script.load(&sc.script, run.script_path, run.script_args, run.media, run.shared, run.script_props, clock = run.clock) != nil {
			sc.failed = true
			return
		}
		if om.renderer_init(&sc.renderer, &sc.script.video, run.media, run.scale, nil, target = sc.target, hub = run.hub) != nil {
			sc.failed = true
			return
		}
		sc.ready = true
	}
	om.prefetch_frame_images(&sc.renderer, sc.frame)
}

@(private = "file")
builder_task :: proc(data: rawptr) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	b := (^Builder)(data)
	if !b.ready && !builder_setup(b) {
		return
	}
	om.record_frame(&b.renderer, b.frame, &b.out[b.slot].record)
}

// Loads the script and prepares the renderer (a builder's first task).
@(private = "file")
builder_setup :: proc(b: ^Builder) -> bool {
	if b.failure.code != .None {
		return false
	}
	run := b.run
	if script.load(&b.script, run.script_path, run.script_args, run.media, run.shared, run.script_props, clock = run.clock) != nil {
		b.failure = {code = .Script, script = b.script.failure}
		return false
	}
	if err := om.renderer_init(&b.renderer, &b.script.video, run.media, run.scale, nil, target = b.target, hub = run.hub); err != nil {
		b.failure = {code = .Renderer, render = err}
		return false
	}
	b.renderer.plays_on_gpu = !run.software
	b.renderer.gpu3d = run.gpu3d
	b.ready = true
	return true
}

// ---- PNG writing ------------------------------------------------------------------

// A frame read back from the GPU, written as a PNG on a thread of its own.
Png_Job :: struct {
	worker:  Task_Thread,
	running: bool,
	pixels:  []u8,
	width:   u32,
	height:  u32,
	path:    string,
	failed:  bool,
}

png_job_join :: proc(j: ^Png_Job) {
	if j.running {
		task_thread_wait(&j.worker)
		j.running = false
	}
}

// Writes `pixels` (taken) to `path` (taken) on the job's thread (`threaded`
// false: here), once the job's previous file is written.
png_job_start :: proc(j: ^Png_Job, pixels: []u8, w, h: u32, path: string, threaded: bool) {
	png_job_join(j)
	delete(j.pixels)
	delete(j.path)
	j.pixels, j.width, j.height, j.path = pixels, w, h, path
	if !threaded {
		png_task(j)
		return
	}
	j.running = true
	task_thread_run(&j.worker, png_task, j, .Low)
}

@(private = "file")
png_task :: proc(data: rawptr) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	j := (^Png_Job)(data)
	j.failed = !write_png(j.path, j.pixels, j.width, j.height)
}

png_jobs_destroy :: proc(jobs: []Png_Job) {
	for &j in jobs {
		png_job_join(&j)
		task_thread_stop(&j.worker)
		delete(j.pixels)
		delete(j.path)
	}
}

// ---- task threads ------------------------------------------------------------------

// A thread of the render's own that runs one task at a time (a builder's
// frames, the scout's steps, a PNG job's writes): started on its first task
// and kept, waiting between tasks, until task_thread_stop.
Task_Thread :: struct {
	thread: ^thread.Thread,
	task:   proc(data: rawptr),
	data:   rawptr,
	// Posted for each task (and once more to stop), and by the thread as
	// each task is done.
	go:     sync.Sema,
	done:   sync.Sema,
	// A task runs (atomic): set as it is handed over, cleared once it is done.
	busy:   bool,
	// (atomic) the thread ends at its next wait
	quit:   bool,
}

// Hands `task(data)` to the thread (none may be running on it).
task_thread_run :: proc(t: ^Task_Thread, task: proc(data: rawptr), data: rawptr, priority := thread.Thread_Priority.Normal) {
	t.task, t.data = task, data
	sync.atomic_store(&t.busy, true)
	if t.thread == nil {
		// (its temp allocator goes with the thread)
		t.thread = thread.create_and_start_with_data(t, task_thread_loop, priority = priority)
	}
	sync.sema_post(&t.go)
}

// Whether the task handed over last is done.
task_thread_idle :: proc(t: ^Task_Thread) -> bool {
	return !sync.atomic_load(&t.busy)
}

// Waits for the task handed over last.
task_thread_wait :: proc(t: ^Task_Thread) {
	sync.sema_wait(&t.done)
}

// Ends the thread once the task handed over last is done.
task_thread_stop :: proc(t: ^Task_Thread) {
	if t.thread == nil {
		return
	}
	if sync.atomic_load(&t.busy) {
		sync.sema_wait(&t.done)
	}
	sync.atomic_store(&t.quit, true)
	sync.sema_post(&t.go)
	thread.join(t.thread)
	thread.destroy(t.thread)
	t^ = {}
}

@(private = "file")
task_thread_loop :: proc(data: rawptr) {
	t := (^Task_Thread)(data)
	for {
		sync.sema_wait(&t.go)
		if sync.atomic_load(&t.quit) {
			return
		}
		t.task(t.data)
		sync.atomic_store(&t.busy, false)
		sync.sema_post(&t.done)
	}
}
