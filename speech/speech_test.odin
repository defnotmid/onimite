package onimite_speech

import "core:fmt"
import "core:os"
import "core:slice"
import "core:sync"
import "core:testing"
import "deps:ottis/assets"
import "deps:ottis/pocket"
import work "deps:oplat/work"

// The key changes with everything a line's samples depend on and nothing
// else.
@(test)
test_line_key :: proc(t: ^testing.T) {
	o := Options{voice = "alba", seed = 3, temperature = 0.3}
	k := line_key("The lamp was dark.", o)
	testing.expect(t, k == line_key("The lamp was dark.", o))
	testing.expect(t, k != line_key("The lamp was lit.", o))
	other := o
	other.voice = "marius"
	testing.expect(t, k != line_key("The lamp was dark.", other))
	other = o
	other.seed = 4
	testing.expect(t, k != line_key("The lamp was dark.", other))
	other = o
	other.temperature = 0.5
	testing.expect(t, k != line_key("The lamp was dark.", other))
}

// A kept line reads back as it was written; a missing or damaged file is
// no line.
@(test)
test_store_round_trip :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "onimite_speech_test_*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)

	l := placeholder("One two. Three four five!")
	defer line_destroy(&l)
	for &x, i in l.samples {
		x = f32(i % 7) * 0.01
	}
	l.words[3].estimated = false
	k := line_key("One two. Three four five!", {voice = "alba"})
	testing.expect_value(t, store_write(dir, k, l).code, Error.None)

	got, ok := store_read(dir, k)
	defer line_destroy(&got)
	testing.expect(t, ok)
	testing.expect(t, got.ready)
	testing.expect_value(t, got.rate, l.rate)
	testing.expect(t, slice.equal(got.samples, l.samples))
	testing.expect(t, slice.equal(got.words, l.words))
	testing.expect(t, slice.equal(got.chunks, l.chunks))
	testing.expect(t, slice.equal(got.text, l.text))

	_, missing := store_read(dir, line_key("never said", {voice = "alba"}))
	testing.expect(t, !missing)
	path := store_path(dir, k)
	data, _ := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, os.write_entire_file(path, data[:len(data) - 4]) == nil)
	_, damaged := store_read(dir, k)
	testing.expect(t, !damaged)
}

// A placeholder: a chunk per sentence, words in order with their texts,
// every time an estimate, silence as long as the words.
@(test)
test_placeholder :: proc(t: ^testing.T) {
	l := placeholder("The keeper climbed. Up top, the lamp was dark!")
	defer line_destroy(&l)
	testing.expect(t, !l.ready)
	testing.expect_value(t, len(l.words), 9)
	testing.expect_value(t, len(l.chunks), 2)
	testing.expect_value(t, word_text(l, 0), "The")
	testing.expect_value(t, word_text(l, 8), "dark")
	testing.expect_value(t, chunk_text(l, 0), "The keeper climbed")
	testing.expect_value(t, chunk_text(l, 1), "Up top, the lamp was dark")
	testing.expect_value(t, l.chunks[1].first, 3)
	testing.expect_value(t, l.words[3].chunk, 1)
	for w, i in l.words {
		testing.expect(t, bool(w.estimated))
		testing.expect(t, w.stop > w.start)
		if i > 0 {
			testing.expect(t, w.start >= l.words[i - 1].stop)
		}
	}
	testing.expect(t, l.duration >= l.words[8].stop)
	testing.expect(t, slice.all_of(l.samples, 0))
}

// Synthesis is deterministic and a store hit is the synthesized line:
// identical samples and words. Needs ottis's files (about 830 MB); skipped
// when they are not downloaded yet (`ottis fetch`).
@(test)
test_store_hit_is_synthesis :: proc(t: ^testing.T) {
	root, rerr := assets.data_dir(context.temp_allocator)
	if rerr != nil || !os.exists(assets.path_in(root, assets.ALIGNER.path)) || !os.exists(assets.path_in(root, assets.BUNDLE[4].path)) {
		fmt.eprintln("test_store_hit_is_synthesis: ottis's files are not downloaded, skipped")
		return
	}
	dir, derr := os.make_directory_temp("", "onimite_speech_test_*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)

	text := "Up top, the lamp was dark."
	o := Options{voice = "alba", seed = 3, temperature = DEFAULT_TEMPERATURE}
	lines: [1]Line
	fails: [1]Failure
	synthesize({{text, o}}, lines[:], fails[:])
	a := lines[0]
	defer line_destroy(&a)
	testing.expect_value(t, fails[0].code, Error.None)
	testing.expect(t, a.ready && len(a.samples) > 0 && len(a.words) == 6)
	testing.expect_value(t, word_text(a, 3), "lamp")

	// again, beside another line, the two on two lanes: the same samples
	both: [2]Line
	fails2: [2]Failure
	synthesize({{"Below, the sea was loud.", o}, {text, o}}, both[:], fails2[:], 2)
	defer for &l in both {
		line_destroy(&l)
	}
	testing.expect_value(t, fails2[1].code, Error.None)
	testing.expect(t, slice.equal(a.samples, both[1].samples))

	k := line_key(text, o)
	testing.expect_value(t, store_write(dir, k, a).code, Error.None)
	c, ok := store_read(dir, k)
	defer line_destroy(&c)
	testing.expect(t, ok)
	testing.expect(t, slice.equal(a.samples, c.samples))
	testing.expect(t, slice.equal(a.words, c.words))
	testing.expect(t, slice.equal(a.chunks, c.chunks))
	testing.expect(t, slice.equal(a.text, c.text))
}

// Inside stopped lanes (`work.run_lanes` with its stop set), synthesize marks unrun lines `.Stopped`
// without recording them in `tts.failed`, even when `ottis`'s
// `synthesize_batch` populates `res.err` for unrun lines, so the same line
// synthesizes on the next call (the final check needs ottis's model files).
@(test)
test_synthesize_stopped_job :: proc(t: ^testing.T) {
	text :: "The stopped line ran later."
	o := Options{voice = DEFAULT_VOICE, seed = 1, temperature = DEFAULT_TEMPERATURE}
	k := line_key(text, o)

	// 1. Pre-stopped synthesize call returns `.Stopped` and leaves no `tts.failed` entry.
	Ctx :: struct {
		opts: Options,
		line: [1]Line,
		fail: [1]Failure,
	}
	stop := true
	ctx := Ctx{opts = o}
	work.run_lanes(1, proc(data: rawptr) {
		c := (^Ctx)(data)
		synthesize({{text, c.opts}}, c.line[:], c.fail[:])
	}, &ctx, &stop)
	defer line_destroy(&ctx.line[0])
	testing.expect(t, !ctx.line[0].ready)
	testing.expect_value(t, len(ctx.line[0].samples), 0)
	testing.expect_value(t, ctx.fail[0].code, Error.Stopped)
	{
		sync.guard(&tts.lock)
		testing.expect(t, k not_in tts.failed)
	}

	// 2. Stopped `pocket.synthesize_batch` sets `res.err` without audio; `finish_batch`
	// still treats it as `.Stopped` and does not populate `tts.failed`.
	Batch_Ctx :: struct {
		opts:         Options,
		result:       [1]pocket.Result,
		had_err:      bool,
		had_no_audio: bool,
		line:         [1]Line,
		fail:         [1]Failure,
	}
	bctx := Batch_Ctx{opts = o}
	work.run_lanes(2, proc(data: rawptr) {
		c := (^Batch_Ctx)(data)
		pjobs := [1]pocket.Job{{text = text}}
		pocket.synthesize_batch(nil, pjobs[:], c.result[:], context.allocator)
		if lane, _ := work.lane_here(); lane != 0 {
			return
		}
		c.had_err = c.result[0].err != nil
		c.had_no_audio = len(c.result[0].audio) == 0
		reqs := [1]Request{{text, c.opts}}
		of := [1]int{0}
		sync.guard(&tts.lock)
		finish_batch(reqs[:], of[:], c.result[:], c.line[:], c.fail[:])
	}, &bctx, &stop)
	defer line_destroy(&bctx.line[0])
	testing.expect(t, bctx.had_err)
	testing.expect(t, bctx.had_no_audio)
	testing.expect(t, !bctx.line[0].ready)
	testing.expect_value(t, len(bctx.line[0].samples), 0)
	testing.expect_value(t, bctx.fail[0].code, Error.Stopped)
	{
		sync.guard(&tts.lock)
		testing.expect(t, k not_in tts.failed)
	}

	// 3. Same line synthesizes cleanly on the next call (needs ottis's model files).
	root, rerr := assets.data_dir(context.temp_allocator)
	if rerr != nil || !os.exists(assets.path_in(root, assets.ALIGNER.path)) || !os.exists(assets.path_in(root, assets.BUNDLE[4].path)) {
		fmt.eprintln("test_synthesize_stopped_job (retry): ottis's files are not downloaded, skipped")
		return
	}
	lines2: [1]Line
	fails2: [1]Failure
	synthesize({{text, o}}, lines2[:], fails2[:])
	defer line_destroy(&lines2[0])
	testing.expect_value(t, fails2[0].code, Error.None)
	testing.expect(t, lines2[0].ready && len(lines2[0].samples) > 0)
	{
		sync.guard(&tts.lock)
		testing.expect(t, k not_in tts.failed)
	}
}
