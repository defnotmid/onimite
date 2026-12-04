package onimite_app

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import om "../onimite"
import enc "../encode"
import script "../script"
import work "deps:oplat/work"

// The clips a script's audio_add deferred (`audio_add(name, function)`),
// built as rows by jobs. A slot per clip is the promise: a job claims the
// next slot (an atomic cursor, slots in the order they are needed), builds
// the clip into it and publishes it `Done`; the owner drains finished
// slots on its own loop into its media and places the tracks again, so
// sound arrives as it is made and nobody waits for all of it. A job runs
// Lua, so it loads the script into a state of its own (with its own media,
// for the fonts a script measures with at load) and builds slot after slot
// in it. The jobs run on threads of their own (clip_builds_start) or on
// lanes the owner waits for (clip_builds_wait); with one lane there is one
// job, run on the owner's thread: every clip at once (clip_builds_wait) or
// one per clip_builds_step.

// Jobs (script states) building at once: a few run every core a score
// keeps busy, each costs a load of the script.
CLIP_JOBS :: 4

Clip_Slot_State :: enum u32 {
	Waiting,
	Done,
	Failed,
}

Clip_Slot :: struct {
	name:    string,
	// Published by the job (release) after `clip` / `failure` are written.
	state:   Clip_Slot_State,
	clip:    om.Audio_Clip,
	// Why it failed (owned): the build's, or the job's load's.
	failure: script.Failure,
	// The owner has drained it.
	drained: bool,
}

Clip_Builds :: struct {
	slots:       []Clip_Slot,
	// The next slot a job claims (atomic).
	next:        int,
	// The next job a lane of clip_builds_wait runs (atomic).
	started:     int,
	// Jobs still running (atomic); the owner frees the builds at 0.
	running:     int,
	cancel:      bool,
	jobs:        []Clip_Job,
	// The owner's lane count: with 1 the one job runs on the owner's thread.
	lanes:       int,
	// What a job loads, and the load-time data its state reuses (nil: it
	// makes its own; script/shared.odin).
	shared:      ^script.Shared,
	script_path: string,
	media_dir:   string,
	args, props: []string,
	// The loads' clock (their rows: none).
	clock:       script.Load_Clock,
	video:       ^enc.Video_Decoders,
	// Called by a job after each slot it fills (the preview wakes its worker).
	wake:        proc(data: rawptr),
	wake_data:   rawptr,
}

Clip_Job :: struct {
	builds:  ^Clip_Builds,
	// Its thread, once clip_builds_start starts it.
	thread:  ^thread.Thread,
	// Its script state and media, from its first clip until no slot is left.
	script:  ^script.Script,
	media:   om.Media,
	loaded:  bool,
}

// Builds for `names` (in the order they are needed), with a job for each of
// `lanes - 1` threads (up to CLIP_JOBS; one with one lane); nothing runs
// until clip_builds_start or clip_builds_wait. `shared` must outlive the
// builds.
clip_builds_make :: proc(names: []string, lanes: int, shared: ^script.Shared, script_path, media_dir: string, args, props: []string, clock: script.Load_Clock, video: ^enc.Video_Decoders) -> ^Clip_Builds {
	b := new(Clip_Builds)
	b.slots = make([]Clip_Slot, len(names))
	for n, i in names {
		b.slots[i].name = strings.clone(n)
	}
	b.lanes = max(lanes, 1)
	b.shared = shared
	n := clamp(min(b.lanes - 1, CLIP_JOBS), 1, max(len(names), 1))
	b.jobs = make([]Clip_Job, n)
	for &j in b.jobs {
		j.builds = b
	}
	b.script_path = strings.clone(script_path)
	b.media_dir = strings.clone(media_dir)
	b.args = clone_strings(args)
	b.props = clone_strings(props)
	b.clock = {start = clock.start, at = clock.at}
	b.video = video
	return b
}

// Starts each job on a thread of its own and returns (the owner drains
// slots as they land). With one lane the owner builds them:
// clip_builds_step.
clip_builds_start :: proc(b: ^Clip_Builds) {
	if b.lanes <= 1 {
		return
	}
	sync.atomic_store(&b.running, len(b.jobs))
	for &j in b.jobs {
		// (its temp allocator goes with the thread)
		j.thread = thread.create_and_start_with_data(&j, clip_job_proc)
	}
}

// With one lane, builds the next clip on the caller's thread (with more,
// the started jobs build them).
clip_builds_step :: proc(b: ^Clip_Builds) {
	if b.lanes <= 1 {
		clip_job_build(&b.jobs[0])
	}
}

// Runs the jobs on lanes, the caller's thread one of them (each job alone
// on its lane: its script's own work runs there), and returns when every
// slot is filled.
clip_builds_wait :: proc(b: ^Clip_Builds) {
	sync.atomic_store(&b.running, len(b.jobs))
	work.run_lanes(len(b.jobs), proc(data: rawptr) {
		b := (^Clip_Builds)(data)
		work.lane_alone()
		// A job builds slots until none is left; one claimed after that
		// closes at once.
		for {
			i := sync.atomic_add(&b.started, 1)
			if i >= len(b.jobs) {
				break
			}
			clip_job_proc(&b.jobs[i])
		}
	}, b)
}

// Whether no job of `b` runs any more (its memory may go).
clip_builds_idle :: proc(b: ^Clip_Builds) -> bool {
	return sync.atomic_load(&b.running) == 0
}

// Moves the clips finished since the last drain into `m`, marking them
// built in `s` (so it never runs their functions). Returns how many landed
// and the first failure not seen before (borrowed from `b`).
clip_builds_drain :: proc(b: ^Clip_Builds, m: ^om.Media, s: ^script.Script) -> (landed: int, failure: script.Failure) {
	for &slot in b.slots {
		if slot.drained {
			continue
		}
		switch sync.atomic_load_explicit(&slot.state, .Acquire) {
		case .Waiting:
			continue
		case .Done:
			if slot.clip.samples != nil {
				if om.media_add_clip(m, slot.name, slot.clip) {
					landed += 1
				}
				script.audio_mark_built(s, slot.name)
			}
			slot.clip = {}
		case .Failed:
			if failure.code == .None {
				failure = slot.failure
			}
		}
		slot.drained = true
	}
	return
}

// Whether every slot is drained.
clip_builds_finished :: proc(b: ^Clip_Builds) -> bool {
	for slot in b.slots {
		if !slot.drained {
			return false
		}
	}
	return true
}

// Frees `b` once clip_builds_idle; undrained clips go with it.
clip_builds_destroy :: proc(b: ^Clip_Builds) {
	for &j in b.jobs {
		if j.thread != nil {
			thread.join(j.thread)
			thread.destroy(j.thread)
			j.thread = nil
		}
		clip_job_close(&j)
	}
	for &slot in b.slots {
		delete(slot.name)
		script.failure_destroy(&slot.failure)
		if !slot.drained {
			om.audio_clip_destroy(&slot.clip)
		}
	}
	delete(b.slots)
	delete(b.jobs)
	delete(b.script_path)
	delete(b.media_dir)
	delete_strings(b.args)
	delete_strings(b.props)
	free(b)
}

// A job: clip after clip until none is left (or the owner cancels).
@(private = "file")
clip_job_proc :: proc(data: rawptr) {
	j := (^Clip_Job)(data)
	b := j.builds
	// The last wake comes after the count drops (the owner frees idle
	// builds then), so it can't read `b`.
	wake, wake_data := b.wake, b.wake_data
	defer if wake != nil {
		wake(wake_data)
	}
	defer sync.atomic_sub(&b.running, 1)
	for clip_job_build(j) {}
}

// Builds the next slot's clip in job `j`'s script state, loading it first.
// False when no slot is left (or the owner cancelled): the state is gone.
@(private = "file")
clip_job_build :: proc(j: ^Clip_Job) -> bool {
	// A waiting caller may run this on its own thread: temp memory is scoped.
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	b := j.builds
	i := len(b.slots)
	if !sync.atomic_load(&b.cancel) {
		i = sync.atomic_add(&b.next, 1)
	}
	if i >= len(b.slots) {
		clip_job_close(j)
		return false
	}
	if j.script == nil {
		// one lane: the jobs build side by side
		media_open(&j.media, om.IMAGE_BUDGET_DEFAULT, b.video, 1)
		if os.exists(b.media_dir) {
			om.media_load_dir(&j.media, b.media_dir)
		}
		j.script = new(script.Script)
		j.loaded = script.load(j.script, b.script_path, b.args, &j.media, b.shared, b.props, 1, b.clock) == nil
	}
	slot := &b.slots[i]
	if !j.loaded {
		slot.failure = script.failure_clone(j.script.failure)
		sync.atomic_store_explicit(&slot.state, .Failed, .Release)
	} else if clip, ok, failure := script.audio_build_clip(j.script, slot.name); failure.code != .None {
		slot.failure = script.failure_clone(failure)
		sync.atomic_store_explicit(&slot.state, .Failed, .Release)
	} else {
		// No clip: the script no longer defers it (nothing to add).
		slot.clip = clip if ok else {}
		sync.atomic_store_explicit(&slot.state, .Done, .Release)
	}
	if b.wake != nil {
		b.wake(b.wake_data)
	}
	return true
}

// Frees job `j`'s script state and media (if it has them).
@(private = "file")
clip_job_close :: proc(j: ^Clip_Job) {
	if j.script == nil {
		return
	}
	script.unload(j.script)
	free(j.script)
	om.media_destroy(&j.media)
	j.script = nil
}

@(private = "file")
clone_strings :: proc(list: []string) -> []string {
	out := make([]string, len(list))
	for s, i in list {
		out[i] = strings.clone(s)
	}
	return out
}

@(private = "file")
delete_strings :: proc(list: []string) {
	for s in list {
		delete(s)
	}
	delete(list)
}
