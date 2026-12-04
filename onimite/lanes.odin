package onimite

import "core:sync"
import "core:thread"
import work "deps:oplat/work"

// Lanes kept for a run of steps that are lane code (a render's frames, an
// encode's pictures), handed out one at a time by a thread that is no lane
// (the render loop, the encoder thread): each step runs on every lane of
// the team, and whatever else the owner does runs alone on its own thread,
// lane code or not. One run_lanes for the whole run, so a step costs two
// wakes, not a thread start per lane.
//
// A step's temp memory is its lanes' and lasts until the next step.
Lane_Team :: struct {
	lanes:  int,
	// The thread whose run_lanes holds the lanes (nil with one lane: steps
	// run on the owner's thread).
	thread: ^thread.Thread,
	step:   Lane_Step,
	// Posted by the owner for each step (and once more, with no task, to
	// end), and by lane 0 as each step is done.
	go:     sync.Sema,
	done:   sync.Sema,
}

Lane_Step :: struct {
	task: proc(data: rawptr),
	data: rawptr,
}

// Starts a team of `lanes` lanes; with one no thread starts.
lane_team_start :: proc(t: ^Lane_Team, lanes: int) {
	t^ = {lanes = max(lanes, 1)}
	if t.lanes == 1 {
		return
	}
	// (the thread's temp allocator goes with it; run_lanes gives each lane
	// its own)
	t.thread = thread.create_and_start_with_data(t, proc(data: rawptr) {
		t := (^Lane_Team)(data)
		work.run_lanes(t.lanes, lane_team_lane, t)
	})
}

// Runs `task(data)` on every lane of the team and returns once all are done
// (the team keeps no pointer to `data` after).
lane_team_run :: proc(t: ^Lane_Team, task: proc(data: rawptr), data: rawptr) {
	if t.thread == nil {
		work.lane_alone()
		task(data)
		return
	}
	t.step = {task, data}
	sync.sema_post(&t.go)
	sync.sema_wait(&t.done)
	t.step = {}
}

// Ends the team's lanes.
lane_team_stop :: proc(t: ^Lane_Team) {
	if t.thread == nil {
		return
	}
	t.step = {}
	sync.sema_post(&t.go)
	thread.join(t.thread)
	thread.destroy(t.thread)
	t.thread = nil
}

@(private = "file")
lane_team_lane :: proc(data: rawptr) {
	t := (^Lane_Team)(data)
	lane, _ := work.lane_here()
	for {
		step: Lane_Step
		if lane == 0 {
			sync.sema_wait(&t.go)
			step = t.step
		}
		work.lane_broadcast(&step)
		if step.task == nil {
			return
		}
		free_all(context.temp_allocator)
		step.task(step.data)
		work.lane_sync()
		if lane == 0 {
			sync.sema_post(&t.done)
		}
	}
}
