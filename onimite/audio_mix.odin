package onimite

import "core:math"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"
import obase "deps:odawg/base"
import odevice "deps:odawg/device"
import odsp "deps:odawg/dsp"
import orender "deps:odawg/render"
import osong "deps:odawg/song"
import work "deps:oplat/work"

// The mix: every track placed on the video timeline, as one odawg song
// (odawg's song/mix.odin) that odawg's engine streams: a clip is a Clip node
// playing its samples (gain, balance, offset, fades, mono, ducking under
// the voice tracks), a song or sound its own tracks moved to where it
// starts, let through its track's window. Then `master_gain_db` and the
// master limiter (its ceiling -2 dBTP by default: the render's AAC encode
// overshoots the mix's peak, and -1 dBTP is the bar for the file, not the
// mix). The render is that
// stream cut into time segments on every core; the preview plays the same
// stream.

// The master limiter's ceiling when the script sets none (dBTP), a dB under
// the file's -1 bar for the AAC encode's overshoot: oicut v0.0.13's AAC at
// 192 kbps lands mixes limited to -2.0 at -1.5 to -1.9 dBTP (FFmpeg's
// ebur128 on the saga, why_onimite, data_story, disco, motion_poster).
LIMITER_CEILING :: -2

Mix_Options :: struct {
	master_gain_db: f32,
	// Limiter ceiling; 0 means LIMITER_CEILING.
	ceiling_db:     f32,
	no_limiter:     bool,
}

// A track resolved to sample positions on the video timeline.
Placed_Track :: struct {
	track:      Audio_Track,
	// What it plays: a decoded clip, or a song (`song{}`, `sound{}`).
	clip:       ^Audio_Clip,
	song:       ^Song_Clip,
	// `[start, end)` in mix samples (per channel) from the video start.
	start, end: int,
	// First clip sample played (a song: its sample at `start`).
	file_start: int,
	// The name of the scene that places it, or "" for the video's own.
	scene:      string,
	// Left out of the mix but still a voice for ducking (one track heard
	// alone, as it sounds in the mix).
	muted:      bool,
	// A song's part heard alone ("bass" for `--track score/bass`; "" all).
	part:       string,
	// Its bus's kind (`None` on no bus).
	kind:       Bus_Kind,
}

Mix_Stats :: struct {
	// Samples beyond full scale before the limiter.
	clipped_before_limiter: int,
	peak_before_limiter:    f32,
	// Deepest gain reduction the limiter applied.
	max_reduction_db:       f32,
}

seconds_to_samples :: #force_inline proc "contextless" (s: f32) -> int {
	return int(math.round(f64(s) * MIX_RATE))
}

// A track's speed: file seconds per second (0, unset, is 1).
track_speed :: #force_inline proc "contextless" (tr: Audio_Track) -> f32 {
	return tr.speed if tr.speed != 0 else 1
}

// Where in its file placed track `p` is at video sample `s` (file samples;
// a song's: its render's).
placed_file_sample :: #force_inline proc "contextless" (p: Placed_Track, s: int) -> int {
	return p.file_start + int(math.round(f64(s - p.start) * f64(track_speed(p.track))))
}

// When placed track `p` plays its file's second `seconds` (video seconds),
// false when it never does (before where it starts, or behind it played
// backwards).
placed_file_time :: proc "contextless" (p: Placed_Track, seconds: f64) -> (t: f64, ok: bool) {
	from := f64(p.file_start) / MIX_RATE
	speed := f64(track_speed(p.track))
	t = f64(p.start) / MIX_RATE + (seconds - from) / speed
	return t, t >= f64(p.start) / MIX_RATE - 0.002 && t < f64(p.end) / MIX_RATE
}

// Where track `tr`'s clock starts on timeline `t`, in mix samples: its
// scene's first frame, or the video start.
track_origin :: proc(tr: Audio_Track, t: Timeline, fps: int) -> int {
	if scene, in_scene := tr.scene.?; in_scene {
		return frames_to_samples(t.scenes[scene].start_frame, fps)
	}
	return 0
}

// Where track `tr` starts and (`has_stop`) stops on timeline `t`, in mix
// samples from the video start; false when a time term names a clip the
// media lacks (a load diagnostic).
track_times :: proc(tr: Audio_Track, t: Timeline, fps: int, m: ^Media) -> (start, stop: int, has_stop, ok: bool) {
	start_s, stop_s := f64(tr.start), f64(tr.stop)
	if len(tr.start_terms) > 0 {
		start_s, _ = terms_seconds(tr.start_terms, fps, m) or_return
	}
	has_stop = tr.stop > tr.start
	if len(tr.stop_terms) > 0 {
		stop_s, _ = terms_seconds(tr.stop_terms, fps, m) or_return
		has_stop = true
	}
	origin := track_origin(tr, t, fps)
	start = origin + int(math.round(start_s * MIX_RATE))
	stop = origin + int(math.round(stop_s * MIX_RATE))
	return start, stop, has_stop, true
}

// The frames scene `i` shares with the scene before it (`enter`) and the
// scene after it (`leave`) on timeline `t`.
scene_overlaps :: proc(t: Timeline, i: int) -> (enter, leave: int) {
	s := t.scenes[i]
	if i > 0 {
		enter = clamp(t.scenes[i - 1].end_frame - s.start_frame, 0, scene_info_frames(s))
	}
	if i + 1 < len(t.scenes) {
		leave = clamp(s.end_frame - t.scenes[i + 1].start_frame, 0, scene_info_frames(s))
	}
	return
}

// A context's tracks placed on its timeline (`placed_audio`): placed once,
// and again only when the media's clips change (the tracks point at them).
// The preview's worker keeps its own (`placed_audio_update`).
Placed_Audio :: struct {
	tracks: [dynamic]Placed_Track,
	// Indices into `tracks` by start time (stable): show's `track/N` is
	// `tracks[order[N]]`.
	order:  [dynamic]int,
	// `Media.audio_gen + 1` when placed (0: not placed).
	gen:    u64,
}

placed_audio_destroy :: proc(p: ^Placed_Audio) {
	delete(p.tracks)
	delete(p.order)
	p^ = {}
}

// The video's tracks placed on the context's timeline.
placed_audio :: proc(ctx: ^Context) -> ^Placed_Audio {
	p := &ctx.placed
	if p.gen != ctx.media.audio_gen + 1 {
		placed_audio_update(p, ctx.video, ctx.timeline^, ctx.media)
	}
	return p
}

// Places the video's tracks on timeline `t` into `p`. Tracks whose sound
// the media lacks are left out (the load reports them). A song lasts to
// its end and its tail.
placed_audio_update :: proc(p: ^Placed_Audio, v: ^Video, t: Timeline, m: ^Media) {
	clear(&p.tracks)
	total := frames_to_samples(t.duration_frames, v.fps)
	for tr in v.audio {
		if m.cache != nil do sync.lock(&m.cache.lock)
		clip, has := &m.audio[tr.src]
		if m.cache != nil do sync.unlock(&m.cache.lock)
		song: ^Song_Clip
		length := 0
		if has {
			length = clip.frames
		} else {
			clip = nil
			song = media_song(m, tr.src)
			if song == nil || !song.ok {
				continue
			}
			length = int(math.ceil((f64(song.song.duration) + song.tail) * MIX_RATE))
		}
		start, stop, has_stop, ok := track_times(tr, t, v.fps, m)
		if !ok {
			continue
		}
		file_start := seconds_to_samples(tr.offset)
		speed := f64(track_speed(tr))
		if start < 0 && clip != nil {
			// starts before the video: what plays at the video's start
			file_start += int(math.round(f64(-start) * speed))
			start = 0
		}
		// how long the file lasts from file_start at this speed, either way
		left := length - file_start if speed > 0 else file_start
		end := start + max(int(f64(left) / abs(speed)), 0)
		if has_stop {
			end = min(end, stop)
		}
		end = min(end, total)
		if end <= start || start >= total {
			continue
		}
		scene := ""
		tr := tr
		if i, in_scene := tr.scene.?; in_scene {
			scene = v.scenes[i].name
			if tr.crossfade {
				enter, leave := scene_overlaps(t, i)
				tr.fade_in += f32(enter) / f32(v.fps)
				tr.fade_out += f32(leave) / f32(v.fps)
				if enter > 0 || leave > 0 {
					tr.curve = .Equal_Power
				}
			}
		}
		append(&p.tracks, Placed_Track{track = tr, clip = clip, song = song, start = start, end = end, file_start = file_start, scene = scene})
	}
	// A bus's gain adds to its tracks' (placed tracks carry the sum), and
	// its kind is theirs: a voice bus's tracks are voices (they duck).
	for &pt in p.tracks {
		for b in v.buses {
			if b.name == pt.track.bus && b.name != "" {
				pt.track.gain_db += b.gain_db
				pt.kind = b.kind
				pt.track.voice ||= b.kind == .Voice
			}
		}
	}
	resize(&p.order, len(p.tracks))
	for &o, i in p.order {
		o = i
	}
	context.user_ptr = raw_data(p.tracks)
	slice.stable_sort_by(p.order[:], proc(a, b: int) -> bool {
		t := ([^]Placed_Track)(context.user_ptr)
		return t[a].start < t[b].start
	})
	p.gen = m.audio_gen + 1
}

frames_to_samples :: #force_inline proc "contextless" (frames, fps: int) -> int {
	return int(i64(frames) * MIX_RATE / i64(max(fps, 1)))
}

// ---- the mix as an odawg song ---------------------------------------------------------

// The placed tracks as one song: `song` streams the mix; `bank` holds what
// its Clip nodes and Samplers play: the video's sample sets first (a view of
// its bank, at the indices its songs were composed with: rows copied, no
// audio), then a set per clip (lent by the media, not copied). `tracks[i]`
// is placed track i's tracks in the song (first, count). All in `arena`.
Mix :: struct {
	arena:  virtual.Arena,
	// Its sample sets are its own view (song.bank: clips' and renders'
	// samples lent to it, then the songs' sets as the video's bank has
	// them), so nothing another thread loads moves what it plays.
	song:   osong.Song,
	tracks: [][2]i32,
	// Per placed track, its song's placement in the mix (-1: a clip, or a
	// song played as its render).
	placements: []i32,
	// The master gain and limiter (Mix_Options), odawg's to run.
	mastering: orender.Mastering,
}

// The master limiter's release (fframes' 80 ms).
LIMITER_RELEASE :: 0.08

// Builds the mix of `placed`; `samples = false` leaves the samples out (a
// mix asked only where things are and how loud they are set: `audio at`).
// `load = false` takes the songs' sample sets as the bank has them now
// (the preview: what isn't loaded yet joins when it lands) instead of
// loading them first. `renders` plays a song whose kept render is whole
// from it (16-bit, the preview's) instead of its engine, unless the song
// makes room under a bus (its parts dip apart, in the mix).
mix_init :: proc(mx: ^Mix, placed: []Placed_Track, opts: Mix_Options, samples := true, load := true, renders := false) {
	_ = virtual.arena_init_growing(&mx.arena)
	context.allocator = virtual.arena_allocator(&mx.arena)
	osong.mix_init(&mx.song)
	mx.tracks = make([][2]i32, len(placed))
	mx.placements = make([]i32, len(placed))
	slice.fill(mx.placements, -1)
	// the sample sets the songs play, loaded into the video's bank (viewed
	// below, once the mix knows every set it names)
	if samples && load {
		for p in placed {
			if p.song != nil {
				song_clip_load(p.song)
			}
		}
	}
	sets := make(map[rawptr]odevice.Set_Id, len(placed), context.temp_allocator)
	for p, i in placed {
		tr := p.track
		first := i32(len(mx.song.tracks))
		if p.song != nil && renders && samples && p.part == "" && p.song.song.room_from == "" && song_render_whole(p.song) {
			// its render as a clip: song time 0 at the track's file start
			set, known := sets[p.song]
			if !known {
				set = odevice.bank_borrow(&mx.song.bank, tr.src, p.song.render.samples)
				sets[p.song] = set
			}
			c := osong.Clip {
				name     = tr.src,
				set      = set,
				start    = obase.Seconds(f64(p.start) / MIX_RATE),
				stop     = obase.Seconds(f64(p.end) / MIX_RATE),
				offset   = obase.Seconds(f64(p.file_start) / MIX_RATE),
				gain     = obase.db_to_gain(obase.Db(tr.gain_db)),
				fade_in  = obase.Seconds(f64(tr.fade_in)),
				fade_out = obase.Seconds(f64(tr.fade_out)),
				curve    = odevice.Curve(tr.curve),
				ducked   = tr.ducked,
			}
			c.duck.floor, c.duck.attack, c.duck.hold, c.duck.release, c.duck.merge = ducking_set(tr.duck)
			ti := osong.append_clip(&mx.song, c)
			mx.song.tracks[ti].muted = p.muted
		} else if p.song != nil {
			// song time 0 on the video, let through the track's span
			at := f64(p.start - p.file_start) / MIX_RATE
			window := osong.Window{obase.Seconds(f64(p.start) / MIX_RATE), obase.Seconds(f64(p.end) / MIX_RATE), obase.Seconds(f64(tr.fade_in)), obase.Seconds(f64(tr.fade_out)), odevice.Curve(tr.curve)}
			duck := tr.ducked ? ducking_sidechain(tr.duck) : osong.Sidechain{}
			mx.placements[i] = osong.append_song(&mx.song, &p.song.song, obase.Seconds(at), tr.src, obase.db_to_gain(obase.Db(tr.gain_db)), window, duck)
			heard := strings.concatenate({tr.src, "/", p.part}, context.temp_allocator)
			for &t in mx.song.tracks[first:] {
				t.muted = p.muted || (p.part != "" && mx.song.parts[t.part] != heard)
			}
		} else {
			set: odevice.Set_Id
			if samples {
				known: bool
				if set, known = sets[p.clip]; !known {
					set = odevice.bank_borrow(&mx.song.bank, tr.src, p.clip.samples[:p.clip.frames * 2])
					sets[p.clip] = set
				}
			}
			c := osong.Clip {
				name     = tr.src,
				set      = set,
				start    = obase.Seconds(f64(p.start) / MIX_RATE),
				stop     = obase.Seconds(f64(p.end) / MIX_RATE),
				offset   = obase.Seconds(f64(p.file_start) / MIX_RATE),
				rate     = f64(track_speed(tr)),
				gain     = obase.db_to_gain(obase.Db(tr.gain_db)),
				pan      = f64(tr.pan),
				fade_in  = obase.Seconds(f64(tr.fade_in)),
				fade_out = obase.Seconds(f64(tr.fade_out)),
				curve    = odevice.Curve(tr.curve),
				// a mono file plays as is
				mono     = tr.mono && p.clip.source_channels >= 2,
				voice    = tr.voice,
				ducked   = tr.ducked,
				effects  = tr.effects,
			}
			c.duck.floor, c.duck.attack, c.duck.hold, c.duck.release, c.duck.merge = ducking_set(tr.duck)
			ti := osong.append_clip(&mx.song, c)
			mx.song.tracks[ti].muted = p.muted
		}
		mx.tracks[i] = {first, i32(len(mx.song.tracks)) - first}
	}
	// a song that makes room under a bus ("voice"): that bus's spans
	for p, i in placed {
		if p.song == nil || p.song.song.room_from == "" || mx.placements[i] < 0 {
			continue
		}
		for q in placed {
			if q.track.bus == p.song.song.room_from {
				append(&mx.song.room, osong.Room_Span{mx.placements[i], obase.Seconds(f64(q.start) / MIX_RATE), obase.Seconds(f64(q.end) / MIX_RATE)})
			}
		}
	}
	mx.mastering = {
		on         = true,
		gain       = obase.db_to_gain(obase.Db(opts.master_gain_db)),
		limit      = !opts.no_limiter,
		ceiling_db = obase.Db(opts.ceiling_db if opts.ceiling_db != 0 else LIMITER_CEILING),
		release    = LIMITER_RELEASE,
	}
	osong.mix_end(&mx.song)
	// the songs' sets as the video's bank has them now, each once, after the
	// clips' lent above: the mix's one view (odawg's song_bank_view)
	if samples {
		for p in placed {
			if p.song != nil && p.song.music != nil {
				mu := p.song.music
				sync.guard(&mu.bank_lock)
				osong.song_bank_view(&mx.song, &mu.bank)
				break
			}
		}
	}
}

mix_destroy :: proc(mx: ^Mix) {
	virtual.arena_destroy(&mx.arena)
	mx^ = {}
}

// What a track's ducking sets, as odawg takes it: 0 is unset, which
// odawg's duck_under_voice fills with its defaults (the one place they are).
@(private)
ducking_set :: proc(d: Ducking) -> (floor: Maybe(obase.Gain), attack, hold, release, merge: obase.Seconds) {
	if d.depth_db != 0 {
		floor = obase.db_to_gain(obase.Db(d.depth_db))
	}
	return floor, obase.Seconds(f64(d.attack)), obase.Seconds(f64(d.hold)), obase.Seconds(f64(d.release)), obase.Seconds(f64(d.merge_gap))
}

// A ducked track's sidechain under the voice tracks' spans, its defaults
// resolved.
@(private)
ducking_sidechain :: proc(d: Ducking) -> osong.Sidechain {
	return osong.duck_under_voice(ducking_set(d))
}

// The master as odawg measures it, in onimite's terms.
@(private = "file")
mix_stats :: proc(s: orender.Master_Stats) -> Mix_Stats {
	return {clipped_before_limiter = s.clipped_before, peak_before_limiter = s.peak_before, max_reduction_db = s.reduction_db}
}

// Renders `[from, to)` (mix samples) of the mix into interleaved stereo:
// odawg's export (the mix as one stream, its nodes on `lanes` lanes; 1:
// the caller's thread alone), each chunk interleaved into `out` as it
// comes: the same samples at any lane count.
mix_render :: proc(mx: ^Mix, from, to: int, lanes := 1, allocator := context.allocator) -> (out: []f32, stats: Mix_Stats) {
	n := max(to - from, 0)
	out = make([]f32, n * 2, allocator)
	if n == 0 {
		return
	}
	Run :: struct {
		song: ^osong.Song,
		opts: orender.Options,
		out:  []f32,
		got:  orender.Master_Stats,
	}
	run := Run{&mx.song, {from = obase.Seconds(f64(from) / MIX_RATE), to = obase.Seconds(f64(to) / MIX_RATE), mastering = mx.mastering}, out, {}}
	work.run_lanes(lanes, proc(data: rawptr) {
		run := (^Run)(data)
		got := orender.export_song(run.song, run.opts, {&run.out, proc(data: rawptr, at: i64, l, r: []f32, stems: [][2][]f32) {
			out := (^[]f32)(data)^
			for i in 0 ..< len(l) {
				k := 2 * (int(at) + i)
				if k + 1 < len(out) {
					out[k], out[k + 1] = l[i], r[i]
				}
			}
		}})
		if lane, _ := work.lane_here(); lane == 0 {
			run.got = got
		}
	}, &run)
	if mx.mastering.limit || (mx.mastering.gain.? or_else 1) != 1 {
		stats = mix_stats(run.got)
	}
	return
}

// Mixes `[from, to)` (mix samples) of the placed tracks into interleaved
// stereo, the whole range at once.
mix_tracks :: proc(placed: []Placed_Track, from, to: int, opts: Mix_Options = {}, lanes := 1, allocator := context.allocator) -> (out: []f32, stats: Mix_Stats) {
	mx: Mix
	mix_init(&mx, placed, opts)
	defer mix_destroy(&mx)
	return mix_render(&mx, from, to, lanes, allocator)
}

// The mix played block by block (the preview's audio feeder): one
// engine streaming it, put where a block asks when the position jumps (a
// seek: notes sounding there are picked up, effects start afresh), so
// consecutive blocks are the render's samples.
Mix_Stream :: struct {
	mix:    Mix,
	engine: orender.Engine,
	// Where the next block is expected.
	next:   int,
	ready:  bool,
}

mix_stream_init :: proc(st: ^Mix_Stream, placed: []Placed_Track, opts: Mix_Options, load := true) {
	mix_init(&st.mix, placed, opts, load = load, renders = true)
	st.ready = orender.engine_init(&st.engine, &st.mix.song, st.mix.mastering)
	st.next = 0
}

mix_stream_destroy :: proc(st: ^Mix_Stream) {
	if st.ready {
		orender.engine_destroy(&st.engine)
	}
	mix_destroy(&st.mix)
	st^ = {}
}

// Mixes the `len(out) / 2` samples from `from` into `out` (interleaved
// stereo), continuing `st`; an `analyzer` (at `from`) takes the engine's two
// sides as they come out. Scratch comes from the temp allocator.
mix_block :: proc(st: ^Mix_Stream, from: int, out: []f32, analyzer: ^orender.Analyzer = nil) {
	n := len(out) / 2
	if n == 0 || !st.ready {
		return
	}
	if from != st.next {
		orender.engine_seek(&st.engine, i64(from), false)
	}
	buf := make([]f32, 2 * n, context.temp_allocator)
	l, r := buf[:n], buf[n:]
	orender.engine_process(&st.engine, l, r)
	if analyzer != nil {
		orender.analyzer_push(analyzer, l, r)
	}
	for i in 0 ..< n {
		out[i * 2], out[i * 2 + 1] = l[i], r[i]
	}
	st.next = from + n
}

// The ducking gain (0..1) of placed track `i` at mix sample `at`: how far
// the voice tracks dip it there (1: not ducked).
mix_duck_gain :: proc(mx: ^Mix, i: int, at: int) -> f32 {
	span := mx.tracks[i]
	return f32(orender.duck_gain_at(&mx.song, span[0], i64(at))) if span[1] > 0 else 1
}

// Placed track `p`'s fades in samples as the mix plays them: an edge that
// cuts into its sound (a start after its file's or song's first sample, an
// end short of a clip's last, or of its first played backwards; a song's
// end always: its tail's length is the engine's) fades at least
// dsp.DECLICK. odawg's rule for a clip and a song's window (dsp.span_edges).
track_edges :: proc "contextless" (p: Placed_Track) -> (fade_in, fade_out: int) {
	frames := i64(p.clip.frames) if p.clip != nil else -1
	fi, fo := odsp.span_edges(i64(seconds_to_samples(p.track.fade_in)), i64(seconds_to_samples(p.track.fade_out)), i64(p.file_start), i64(p.end - p.start), f64(track_speed(p.track)), frames)
	return int(fi), int(fo)
}

// A track's fade gain (0 to 1) `k` samples into its `length` samples, its
// edges' fades (track_edges) in samples: what the mix plays, for `audio
// at` and the preview's waveforms.
track_envelope :: #force_inline proc "contextless" (k, length, fade_in, fade_out: int, curve: Fade_Curve) -> f32 {
	return odsp.fade_envelope(i64(k), i64(length), i64(fade_in), i64(fade_out), odsp.Curve(curve))
}

// The loudest track_envelope over samples `[k0, k1)` of the track (a
// waveform's bucket or pixel): at the sample nearest its full level, which
// the fade in rises to and the fade out falls from.
track_envelope_peak :: proc "contextless" (k0, k1, length, fade_in, fade_out: int, curve: Fade_Curve) -> f32 {
	full := clamp(k0, fade_in, length - 1 - fade_out)
	return track_envelope(clamp(full, k0, max(k1 - 1, k0)), length, fade_in, fade_out, curve)
}
