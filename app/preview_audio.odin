package onimite_app

import "core:sync"
import "core:thread"
import "core:time"
import om "../onimite"
import orender "deps:odawg/render"
import oaudio "deps:oplat/audio"

// Preview sound, on a thread of ours: the feeder keeps the device's buffer
// filled (oplat's audio/ only plays what is pushed; no work runs in a
// callback),
// mixing block after block from the mix (odawg's engine over the placed
// tracks, onimite/audio_mix.odin) at the play position: no mix is made
// ahead, and the samples are the render's. The render worker builds the
// stream after a load and again whenever clips the script builds land, so
// sound joins in as it is made; the clock never waits for it.
//
// Nothing the UI thread does waits on the feeder. The UI writes its rows
// (play state, volume, a seek) as atomics, and the feeder drains them before
// each block; it writes back what is being heard, which the UI reads as the
// playback clock, so picture follows sound. The worker hands over a new mix
// under the feeder's lock (held while a block is mixed): only the worker ever
// waits, for one block.
//
// What it mixes is also analysed as it goes, for the controls' spectrum
// analyzer (preview_spectrum.odin): the mix hands odawg's engine's two sides,
// before the volume, to odawg's streaming Analyzer, which makes a .Bands row
// (the 31 third-octave levels) every ANALYZER_STEP samples on the clock it
// mixes on, into a ring of the last ANALYZER_ROWS rows the UI reads without
// waiting: the feeder publishes the next step it makes, and at a seek or a
// loop back to the start (a run that doesn't follow the last) the first step
// since, with a bump of the generation. The ring holds more than the feeder
// runs ahead of what is heard.

AUDIO_CHUNK :: 2048 // frames mixed per step at most
ANALYZER_STEP :: 1024 // samples from one band row to the next (21 ms)
ANALYZER_ROWS :: 64 // the rows its ring keeps (1.4 s)

Audio_State :: enum u32 {
	Playing,
	Muted,
	Looping,
}

Audio_Shared :: struct {
	// Held while a block is mixed and while the worker swaps the mix.
	lock:          sync.Mutex,
	// Under `lock` (set by the worker, read by the feeder): the mix it
	// streams, owned (nil: silence; it reads the media's clips and songs, so
	// the worker clears it before those change or go), and the video's
	// length in samples.
	stream:        ^om.Mix_Stream,
	total:         i64,
	// The UI's rows (atomics). A seek is `seek_to` published by bumping
	// `seek_gen`; `state` is a bit_set of Audio_State; `gain` the volume
	// as f32 bits.
	seek_to:       i64,
	seek_gen:      u32,
	state:         u32,
	gain:          u32,
	// The feeder's (atomics, read by the UI): the sample being heard as of
	// its last block (pushed to the device minus what waits to play and the
	// device's own latency),
	// whether it is advancing (it stops at the end when not looping), the
	// seek it applied last, and the samples pushed so far (diagnostics).
	heard:         i64,
	advancing:     bool,
	applied_gen:   u32,
	fed:           i64,
	// The feeder's own (under `lock`): the next sample pushed, the floor set
	// by the last seek, whether it last played, and scratch.
	position:      i64,
	seek_floor:    i64,
	was_playing:   bool,
	// The device took less than the last block (audio_step).
	refused:       bool,
	scratch:       [AUDIO_CHUNK * 2]f32,
	// The frames the feeder keeps queued (what audio_open asked the device
	// to buffer). The feeder's thread and its stop.
	device_frames: i64,
	feeder:        ^thread.Thread,
	quit:          bool,
	// The feeder's analyzer (the mix pushes into it, om.mix_block) and its
	// ring of rows (ANALYZER_ROWS of BAND_COUNT levels, dB; step k's in slot
	// k % ANALYZER_ROWS), which the UI reads as far as the counters below say
	// they are made.
	analyzer:      orender.Analyzer,
	analyzed:      []f32,
	// The feeder's (atomics, read by the UI): the next step it makes, the
	// first it made since the last seek, and that seek's generation.
	analyzed_next: i64,
	analyzed_from: i64,
	analyzed_gen:  u32,
}

// The analyzer and its ring, before the feeder starts.
audio_analyzer_init :: proc(a: ^Audio_Shared) {
	a.analyzed = make([]f32, ANALYZER_ROWS * om.BAND_COUNT)
	orender.analyzer_init(&a.analyzer, .Bands, ANALYZER_STEP, 1, ANALYZER_ROWS, 0, values = a.analyzed)
}

audio_shared_destroy :: proc(a: ^Audio_Shared) {
	if a.stream != nil {
		om.mix_stream_destroy(a.stream)
		free(a.stream)
		a.stream = nil
	}
	orender.analyzer_destroy(&a.analyzer)
	delete(a.analyzed)
	a.analyzed = nil
}

// The analyzer for a run of the mix from sample `at` (nil: none): it starts
// again there when the run doesn't follow the last, and that is published.
audio_analyzer_at :: proc(a: ^Audio_Shared, at: i64) -> ^orender.Analyzer {
	if a.analyzed == nil {
		return nil
	}
	if at != a.analyzer.pos {
		orender.analyzer_seek(&a.analyzer, at)
		sync.atomic_store_explicit(&a.analyzed_from, i64(a.analyzer.next), .Relaxed)
		sync.atomic_add_explicit(&a.analyzed_gen, 1, .Release)
	}
	return &a.analyzer
}

// The rows made so far, published once they are written.
audio_analyzer_publish :: proc(a: ^Audio_Shared) {
	sync.atomic_store_explicit(&a.analyzed_next, i64(a.analyzer.next), .Release)
}

// Builds the mix of `placed` (nil or none stops every sound: before the
// media they play from goes) and publishes it with the video's length.
// The mix is built before the swap, so the feeder waits for nothing; it
// never waits for songs' sample sets either (the music's builder loads
// them, and the worker publishes again when they land).
audio_set_tracks :: proc(a: ^Audio_Shared, placed: []om.Placed_Track, total: i64, opts: om.Mix_Options) {
	stream: ^om.Mix_Stream
	if len(placed) > 0 {
		stream = new(om.Mix_Stream)
		om.mix_stream_init(stream, placed, opts, load = false)
	}
	audio_swap(a, stream, total)
}

// Stops every sound until tracks are published again (before the samples
// they play from change or go).
audio_clear_tracks :: proc(a: ^Audio_Shared) {
	audio_swap(a, nil, -1)
}

// Puts `stream` (and `total`, unless negative) where the feeder reads
// them, then frees the one it replaces: after the swap the feeder can't
// be using it.
@(private = "file")
audio_swap :: proc(a: ^Audio_Shared, stream: ^om.Mix_Stream, total: i64) {
	sync.mutex_lock(&a.lock)
	old := a.stream
	a.stream = stream
	if total >= 0 {
		a.total = total
		a.position = clamp(a.position, 0, max(total - 1, 0))
		a.seek_floor = min(a.seek_floor, a.position)
	}
	sync.mutex_unlock(&a.lock)
	if old != nil {
		om.mix_stream_destroy(old)
		free(old)
	}
}

audio_set_state :: proc(a: ^Audio_Shared, playing, muted, looping: bool) {
	s: bit_set[Audio_State;u32]
	if playing {
		s += {.Playing}
	}
	if muted {
		s += {.Muted}
	}
	if looping {
		s += {.Looping}
	}
	sync.atomic_store_explicit(&a.state, transmute(u32)s, .Release)
}

audio_set_gain :: proc(a: ^Audio_Shared, gain: f32) {
	sync.atomic_store_explicit(&a.gain, transmute(u32)gain, .Relaxed)
}

// Asks for sample `sample` next (the feeder clamps it to the video once
// it knows its length: a start time given on the command line survives
// until the tracks arrive).
audio_seek :: proc(a: ^Audio_Shared, sample: i64) {
	sync.atomic_store_explicit(&a.seek_to, sample, .Relaxed)
	sync.atomic_add_explicit(&a.seek_gen, 1, .Release)
}

// The sample being heard now and whether it is still advancing (it stops
// at the end when not looping). A seek the feeder hasn't taken yet is
// what will be heard next.
audio_position :: proc(a: ^Audio_Shared) -> (sample: i64, playing: bool, fed: i64) {
	state := transmute(bit_set[Audio_State;u32])sync.atomic_load_explicit(&a.state, .Acquire)
	fed = sync.atomic_load_explicit(&a.fed, .Relaxed)
	if sync.atomic_load_explicit(&a.applied_gen, .Acquire) != sync.atomic_load_explicit(&a.seek_gen, .Acquire) {
		return max(sync.atomic_load_explicit(&a.seek_to, .Relaxed), 0), .Playing in state, fed
	}
	return sync.atomic_load_explicit(&a.heard, .Relaxed), sync.atomic_load_explicit(&a.advancing, .Relaxed), fed
}

// Where the feeder's blocks go: the default playback device's stream, or
// (tests) `queue`, interleaved stereo in memory that a test plays from as
// a device would.
Audio_Out :: struct {
	stream: oaudio.Stream,
	queue:  ^[dynamic]f32,
}

// Frames pushed and not played yet.
audio_out_queued :: proc(o: ^Audio_Out) -> int {
	if o.queue != nil do return len(o.queue) / 2
	return oaudio.queued_frames(o.stream)
}

// Frames from a pushed frame leaving the queue to the speaker: the device's
// and the sound server's latency, read each time (it changes with the
// output device). A test's queue plays at once.
audio_out_latency :: proc(o: ^Audio_Out) -> int {
	if o.queue != nil do return 0
	return oaudio.latency_frames(o.stream)
}

// Drops what is queued, so what comes next is heard at once.
audio_out_clear :: proc(o: ^Audio_Out) {
	if o.queue != nil {
		clear(o.queue)
		return
	}
	oaudio.clear(o.stream)
}

// Pushes `samples` and returns the frames taken. A device that takes fewer
// (its buffer full for now) is waited on, a block's time at most, for room
// for the rest (audio/'s back-pressure).
audio_out_push :: proc(o: ^Audio_Out, samples: []f32) -> int {
	if o.queue != nil {
		append(o.queue, ..samples)
		return len(samples) / 2
	}
	taken := 0
	for taken * 2 < len(samples) {
		n, err := oaudio.push(o.stream, samples[taken * 2:])
		taken += n
		if err != .None || (n == 0 && !oaudio.wait(o.stream, AUDIO_BUFFER_MS)) {
			break
		}
	}
	return taken
}

// One block of `frames` into `out`, with `lock` held: drains the UI's
// rows, then streams the mix at the play position, analysed before the
// volume. Silence while paused or muted; muted playback still advances, and
// is still mixed and analysed (the analyzer shows it). A seek, or playing
// stopping, drops what is still queued, so it is heard at once. Frames the
// device doesn't take after a wait are mixed again next time, from where it
// stopped (`refused` asks the feeder to wait a moment).
audio_step :: proc(a: ^Audio_Shared, out: ^Audio_Out, frames: int) {
	gen := sync.atomic_load_explicit(&a.seek_gen, .Acquire)
	state := transmute(bit_set[Audio_State;u32])sync.atomic_load_explicit(&a.state, .Acquire)
	gain := transmute(f32)sync.atomic_load_explicit(&a.gain, .Relaxed)
	playing := .Playing in state
	// applied_gen is only written here (under `lock`): a relaxed load reads it.
	if gen != sync.atomic_load_explicit(&a.applied_gen, .Relaxed) {
		to := sync.atomic_load_explicit(&a.seek_to, .Relaxed)
		a.position = clamp(to, 0, a.total - 1) if a.total > 0 else max(to, 0)
		a.seek_floor = a.position
		audio_out_clear(out)
	} else if a.was_playing && !playing {
		audio_out_clear(out)
	}
	frames := frames
	for frames > 0 {
		n := min(frames, AUDIO_CHUNK)
		buf := a.scratch[:n * 2]
		from := a.position
		for &x in buf {
			x = 0
		}
		// Up to the end, then (looping) on from the start.
		for k := 0; playing && a.total > 0 && k < n; {
			if a.position >= a.total {
				if .Looping not_in state {
					playing = false
					break
				}
				a.position = 0
				a.seek_floor = 0
			}
			run := min(n - k, int(a.total - a.position))
			if a.stream != nil {
				part := buf[k * 2:][:run * 2]
				om.mix_block(a.stream, int(a.position), part, audio_analyzer_at(a, a.position))
				audio_analyzer_publish(a)
				g := gain if .Muted not_in state else 0
				for &x in part {
					x *= g
				}
			}
			a.position += i64(run)
			k += run
		}
		taken := audio_out_push(out, buf)
		sync.atomic_add_explicit(&a.fed, i64(taken), .Relaxed)
		if taken < n {
			// Back to the first frame it didn't take (on from the start
			// when the block looped past the end).
			if a.position != from {
				a.position = from + i64(taken)
				if a.total > 0 && a.position >= a.total do a.position -= a.total
			}
			a.refused = true
			break
		}
		frames -= n
	}
	heard := a.position
	if playing {
		heard = max(a.position - i64(audio_out_queued(out) + audio_out_latency(out)), a.seek_floor, 0)
	}
	a.was_playing = playing
	sync.atomic_store_explicit(&a.heard, heard, .Relaxed)
	sync.atomic_store_explicit(&a.advancing, playing, .Relaxed)
	sync.atomic_store_explicit(&a.applied_gen, gen, .Release)
}

// The feeder's thread: keeps the device's buffer full, mixing whenever a
// block's room is free (at most AUDIO_CHUNK at a time), else sleeping until
// about half of it has played. Its temp memory is its own, freed after each
// block.
@(private)
audio_feed :: proc(a: ^Audio_Shared, out: ^Audio_Out) {
	target := int(a.device_frames)
	for !sync.atomic_load(&a.quit) {
		queued := audio_out_queued(out)
		if queued < target {
			sync.mutex_lock(&a.lock)
			audio_step(a, out, min(target - queued, AUDIO_CHUNK))
			refused := a.refused
			a.refused = false
			sync.mutex_unlock(&a.lock)
			free_all(context.temp_allocator)
			if refused do time.sleep(time.Millisecond)
			continue
		}
		ahead := time.Duration(i64(queued - target / 2) * i64(time.Second) / om.MIX_RATE)
		time.sleep(clamp(ahead, time.Millisecond, 10 * time.Millisecond))
	}
}

// The device's buffer the feeder asks for: what it keeps queued, so what
// is heard runs this far behind what is mixed.
AUDIO_BUFFER_MS :: 50

// Opens the default playback device and starts the feeder; nil when there
// is no audio device (the preview then runs on its own clock).
audio_open :: proc(a: ^Audio_Shared) -> ^Audio_Out {
	stream, err := oaudio.open({sample_rate = om.MIX_RATE, channels = 2, buffer_ms = AUDIO_BUFFER_MS})
	if err != .None {
		return nil
	}
	out := new(Audio_Out)
	out.stream = stream
	a.device_frames = i64(AUDIO_BUFFER_MS) * om.MIX_RATE / 1000
	audio_analyzer_init(a)
	// high, as the device's own thread is: a late block is a gap heard
	a.feeder = thread.create_and_start_with_poly_data2(a, out, audio_feed, priority = .High)
	return out
}

// Stops the feeder, then the device.
audio_close :: proc(a: ^Audio_Shared, out: ^Audio_Out) {
	if a.feeder != nil {
		sync.atomic_store(&a.quit, true)
		thread.join(a.feeder)
		thread.destroy(a.feeder)
		a.feeder = nil
	}
	if out != nil {
		if out.stream != 0 do oaudio.close(out.stream)
		free(out)
	}
}
