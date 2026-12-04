// Encodes rendered frames to MP4 or WebM with oicut's video writer: BT.709
// limited-range 4:2:0 frames encoded as H.264 or H.265 by the system's
// encoders (VideoToolbox on macOS, in hardware or Apple's software codecs;
// Vulkan Video on Linux and Windows; Media Foundation on Windows: H.264,
// H.265 with the HEVC Video Extensions; else the system's libavcodec,
// loaded at run time), or by oicut's native encoders in a build with
// -define:OICUT_PATENTED=true (`native_built_in`, `--native`); AV1 always by
// oicut's own encoder, in every build, its tiles on the encoder's lanes. Those go
// in an MP4 with the audio mix as an interleaved AAC track. VP9, also
// oicut's own in every build, goes in a WebM with the mix as Opus, and with
// `transparent` the frames' alpha as a second VP9 stream, which browsers
// composite.
//
// The work runs off the caller's thread so rendering never waits on
// encoding: `write_nv12` queues the caller's frame as it is (GPU_NV12's
// mapped download, no copy) and `write_i420` copies the frame (and its
// alpha, when transparent) into a ring slot; both return at once unless the
// ring is full. An encoder thread
// feeds the audio that accompanies the frame and encodes it.
// Only the encoder thread touches the video writer until `close`. GPU renders
// convert to NV12 on the GPU (gpu_nv12.odin), the layout Vulkan Video takes;
// software renders convert to I420 with `rgba_to_i420` on the thread that
// drew them; both use oicut's conversion coefficients and produce identical
// samples. A transparent video converts on that thread too, GPU or not,
// with `rgba_to_i420a`: oicut's straight-alpha conversion. The native
// encoder, where it is the one selected, codes each picture on lanes of the
// encoder's own (`Options.lanes`).
package onimite_encode

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "base:runtime"
import "deps:oicut/media"
import native "deps:oicut/media/native"
import video "deps:oicut/video"
import work "deps:oplat/work"
import om "../onimite"

// The video codec: H.264, H.265 and AV1 go in an MP4, VP9 in a WebM.
Codec :: enum u8 {
	H264,
	H265,
	AV1,
	VP9,
}

@(rodata)
CODEC_NAME := [Codec]string {
	.H264 = "H.264",
	.H265 = "H.265",
	.AV1  = "AV1",
	.VP9  = "VP9",
}

// What failed. Text is made at the edge (`error_message`) from ERROR_TEXT,
// where `{path}`, `{frame}`, `{width}`, `{height}`, `{movie}` and
// `{detail}` stand for the `Failure` fields.
Error :: enum u8 {
	None,
	Odd_Size,
	Create,
	Audio,
	Frame,
	Finish,
	// `software` in a build without the native encoder.
	Native_Missing,
	// No encoder on this machine admits the codec (H.264 / H.265).
	No_Encoder,
	// GPU conversion (gpu_nv12.odin).
	Gpu_Unsupported,
	Gpu_Submit,
	Gpu_Map,
	// probe.odin.
	Probe_Open,
}

// An encoder's first failure and its operands: oicut's error and its detail
// (a static string), the file, the frame or the size.
Failure :: struct {
	code:          Error,
	// Owned.
	path:          string,
	frame:         i64,
	width, height: int,
	movie:         video.Error,
	detail:        string,
	codec:         Codec,
}

@(rodata)
ERROR_TEXT := [Error]string {
	.None            = "",
	.Odd_Size        = "4:2:0 video needs even dimensions, got {width}x{height}",
	.Create          = "can not create {path}: {movie} {detail}",
	.Audio           = "audio: {movie} {detail}",
	.Frame           = "encode frame {frame}: {movie} {detail}",
	.Finish          = "finish: {movie} {detail}",
	.Native_Missing  = "the native {codec} encoder (--native, --slices) is not built in (-define:OICUT_PATENTED=true): {codec} encodes through VideoToolbox (macOS), Vulkan Video (Linux, Windows), Media Foundation (Windows) or the system's libavcodec",
	.No_Encoder      = "no {codec} encoder on this machine ({detail}): --codec av1 encodes on every machine (oicut's own encoder), or -o DIR writes PNG frames",
	.Gpu_Unsupported = "the GPU can not convert frames to I420",
	.Gpu_Submit      = "can not convert the frame on the GPU",
	.Gpu_Map         = "can not read the converted frame back",
	.Probe_Open      = "can not read {path}: {movie} {detail}",
}

// The failure's text.
error_message :: proc(f: Failure, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	f := f
	om.template_write(&b, ERROR_TEXT[f.code], &f, proc(b: ^strings.Builder, field, mode: string, data: rawptr) -> bool {
		f := (^Failure)(data)
		switch field {
		case "path":
			om.template_string(b, f.path, mode)
		case "frame":
			fmt.sbprintf(b, "%d", f.frame)
		case "width":
			fmt.sbprintf(b, "%d", f.width)
		case "height":
			fmt.sbprintf(b, "%d", f.height)
		case "movie":
			fmt.sbprintf(b, "%v", f.movie)
		case "detail":
			strings.write_string(b, f.detail)
		case "codec":
			strings.write_string(b, CODEC_NAME[f.codec])
		case:
			return false
		}
		return true
	})
	return strings.to_string(b)
}

Options :: struct {
	codec:          Codec,
	// Constant quantizer, 1 (best) to 51; 0 selects oicut's 23.
	qp:             i32,
	// Frames between keyframes; 0 is about one second.
	gop:            int,
	// Skip the system's encoders for oicut's native one (only where it is
	// built in: `native_built_in`).
	software:       bool,
	// oicut's ultrafast preset: encode speed over size (`render --draft`).
	ultrafast:      bool,
	// Add a stereo track at onimite's mix rate (see `write_audio`): AAC in
	// an MP4, Opus in a WebM.
	audio:          bool,
	// The audio's bit rate; 0 is 192 kb/s.
	audio_bit_rate: int,
	// Keep the frames' alpha (VP9 only): frames then come through
	// `write_i420` with their alpha plane (`rgba_to_i420a`).
	transparent:    bool,
	// H.264 slices the native encoder codes in parallel; 0 is NATIVE_SLICES.
	// The bitstream's layout: the file depends on it, so it is never taken
	// from the machine's cores or --threads.
	slices:         int,
	// How many lanes the native encoder codes a picture on, the encoder
	// thread's own (0 or 1: that thread alone).
	lanes:          int,
	// Chapters the file carries (players list them): the first at 0, starts
	// rising, each before the end. Copied at `open`.
	chapters:       []Chapter,
}

// A chapter: where it starts (seconds) and its title.
Chapter :: video.Chapter

// The native encoder's H.264 slices by default (oicut's own default).
NATIVE_SLICES :: 4

// Whether this build has oicut's native encoder for `codec`: AV1 and VP9
// always, H.264 and H.265 only with -define:OICUT_PATENTED=true (or
// OICUT_NATIVE_H264 / OICUT_NATIVE_H265).
native_built_in :: proc "contextless" (codec: Codec) -> bool {
	switch codec {
	case .H264:
		return native.OICUT_NATIVE_H264
	case .H265:
		return native.OICUT_NATIVE_H265
	case .AV1, .VP9:
	}
	return true
}

@(rodata, private)
VIDEO_CODEC := [Codec]video.Video_Codec {
	.H264 = .H264,
	.H265 = .H265,
	.AV1  = .AV1,
	.VP9  = .VP9,
}

// Frames in flight between the renderer and the encoder thread.
RING_SLOTS :: 4

@(private)
Slot :: struct {
	// Y then the chroma: interleaved UV with `y_stride` per row (`nv12`), or
	// U and V planes with `y_stride / 2`, then, when transparent, alpha with
	// `y_stride`. The caller's bytes (`write_nv12`) or `own`'s.
	data:     []u8,
	// The slot's copy of a `write_i420` frame (made on the first one).
	own:      []u8,
	y_stride: int,
	nv12:     bool,
	frame:    i64,
	filled:   bool,
}

Encoder :: struct {
	writer:      video.Writer,
	width:       int,
	height:      int,
	fps:         int,
	audio:       bool,
	transparent: bool,
	// The encoder implementation oicut selected.
	backend:     string,
	// The first failure (complete after `close`).
	failure:     Failure,

	// Frame ring: the caller fills slots in order, the encoder thread
	// drains them in the same order.
	slots:       [RING_SLOTS]Slot,
	write_index: int,
	read_index:  int,
	next_frame:  i64,
	// Frames the encoder thread is done with (encoded, or dropped after a
	// failure), under `lock`: a `write_nv12` frame's bytes may change once
	// this passes it (`wait_frame`).
	done:        i64,
	closing:     bool,
	lock:        sync.Mutex,
	slot_free:   sync.Cond,
	slot_filled: sync.Cond,
	worker:      ^thread.Thread,
	// Set by any thread on the first failure; read with atomics.
	failed:      bool,

	// Encoder-thread state.
	native:      native.Options,
	// Where pictures are coded: lanes when the native encoder codes them.
	team:        om.Lane_Team,
	// The mix (interleaved stereo at the mix rate) and how much of it the
	// video writer has been given.
	mix:         []f32,
	mix_fed:     int,
}

// Creates the file and starts the encoder thread; on failure `e.failure`
// says why.
open :: proc(e: ^Encoder, path: string, width, height, fps: int, opts: Options = {}) -> Error {
	e^ = {width = width, height = height, fps = fps, audio = opts.audio, transparent = opts.transparent}
	if width % 2 != 0 || height % 2 != 0 {
		return set_error(e, {code = .Odd_Size, width = width, height = height})
	}
	cfg := video.default_writer_config(width, height, fps, 1)
	cfg.codec = VIDEO_CODEC[opts.codec]
	cfg.qp = int(opts.qp)
	cfg.gop = opts.gop
	cfg.preference = .Native if opts.software else .Automatic
	cfg.ultrafast = opts.ultrafast
	cfg.alpha = .Premultiplied
	if opts.transparent {
		// VP9's alpha is straight: oicut's rgba_to_i420a unmultiplies.
		cfg.transparency = .Straight
	}
	cfg.chapters = opts.chapters
	// A frame has at most one slice per macroblock row.
	slices := opts.slices if opts.slices > 0 else NATIVE_SLICES
	e.native = {h264_slice_count = min(slices, (height + 15) / 16)}
	cfg.native_options = &e.native
	if opts.audio {
		cfg.sample_rate = om.MIX_RATE
		cfg.channels = 2
		cfg.audio_bit_rate = opts.audio_bit_rate if opts.audio_bit_rate > 0 else 192_000
	}
	if err := video.create(&e.writer, path, cfg); err != .None {
		code: Error = .No_Encoder if err == .Unsupported && (opts.codec == .H264 || opts.codec == .H265) else .Create
		set_error(e, {code = code, path = path, movie = err, detail = e.writer.error_detail, codec = opts.codec})
		video.destroy(&e.writer)
		return code
	}
	kind: media.Backend
	kind, e.backend = video.video_backend(&e.writer)
	om.lane_team_start(&e.team, opts.lanes if kind == .Native else 1)
	e.worker = thread.create_and_start_with_poly_data(e, encode_loop, context)
	return nil
}

// Sets the audio mix (interleaved stereo at the mix rate; copied). Call it
// before the first frame so the file interleaves; later calls still work,
// with the audio stored after the video. Ignored without an audio track or
// once a mix is set; the failure's code once encoding has failed.
write_audio :: proc(e: ^Encoder, mix: []f32) -> Error {
	if sync.atomic_load(&e.failed) {
		return failure_code(e)
	}
	if !e.audio {
		return nil
	}
	sync.mutex_lock(&e.lock)
	defer sync.mutex_unlock(&e.lock)
	if e.mix != nil {
		return nil
	}
	e.mix = make([]f32, len(mix))
	copy(e.mix, mix)
	return nil
}

// Queues one NV12 frame as GPU_NV12 maps it: Y, then interleaved U and V,
// both with `y_stride` bytes per row, without copying it: `data` must stay
// as it is until `wait_frame(e, frame)`. Returns at once unless all ring
// slots are busy. The failure's code once encoding has failed.
write_nv12 :: proc(e: ^Encoder, data: []u8, y_stride: int) -> (frame: i64, err: Error) {
	return queue_frame(e, data, y_stride, true)
}

// Queues one I420 frame: Y with `y_stride` bytes per row, then U and V with
// `y_stride / 2`, then, when transparent, alpha with `y_stride`
// (`rgba_to_i420` and `rgba_to_i420a` pack it with `y_stride = width`).
// Copied: `data` is the caller's again on return.
write_i420 :: proc(e: ^Encoder, data: []u8, y_stride: int) -> Error {
	_, err := queue_frame(e, data, y_stride, false)
	return err
}

// Waits until the encoder thread is done with queued frame `frame` (a
// `write_nv12` frame's bytes are the caller's again). The failure's code
// once encoding has failed.
wait_frame :: proc(e: ^Encoder, frame: i64) -> Error {
	sync.mutex_lock(&e.lock)
	for e.done <= frame && !sync.atomic_load(&e.failed) {
		sync.cond_wait(&e.slot_free, &e.lock)
	}
	sync.mutex_unlock(&e.lock)
	if sync.atomic_load(&e.failed) {
		return failure_code(e)
	}
	return nil
}

@(private)
queue_frame :: proc(e: ^Encoder, data: []u8, y_stride: int, borrow: bool) -> (frame: i64, err: Error) {
	if sync.atomic_load(&e.failed) {
		return 0, failure_code(e)
	}
	sync.mutex_lock(&e.lock)
	for e.slots[e.write_index].filled && !sync.atomic_load(&e.failed) {
		sync.cond_wait(&e.slot_free, &e.lock)
	}
	if sync.atomic_load(&e.failed) {
		sync.mutex_unlock(&e.lock)
		return 0, failure_code(e)
	}
	slot := &e.slots[e.write_index]
	sync.mutex_unlock(&e.lock)

	// The slot is ours until marked filled: copy outside the lock.
	if borrow {
		slot.data = data
	} else {
		if len(slot.own) < len(data) {
			delete(slot.own)
			slot.own = make([]u8, len(data))
		}
		copy(slot.own, data)
		slot.data = slot.own[:len(data)]
	}
	slot.y_stride = y_stride
	slot.nv12 = borrow
	slot.frame = e.next_frame
	frame = e.next_frame
	e.next_frame += 1

	sync.mutex_lock(&e.lock)
	slot.filled = true
	e.write_index = (e.write_index + 1) % RING_SLOTS
	sync.cond_signal(&e.slot_filled)
	sync.mutex_unlock(&e.lock)
	return
}

// Drains and finishes the file. An error if anything failed along the way
// (`e.failure` says what).
close :: proc(e: ^Encoder) -> Error {
	sync.mutex_lock(&e.lock)
	e.closing = true
	sync.cond_broadcast(&e.slot_filled)
	sync.mutex_unlock(&e.lock)
	thread.join(e.worker)
	thread.destroy(e.worker)

	ok := !sync.atomic_load(&e.failed)
	if ok && e.audio {
		ok = feed_audio(e, len(e.mix) / 2)
	}
	if ok {
		// (lane code: the native encoder codes the pictures it holds)
		Finish :: struct {
			e:   ^Encoder,
			err: video.Error,
		}
		fin := Finish{e = e}
		om.lane_team_run(&e.team, proc(data: rawptr) {
			fin := (^Finish)(data)
			err := video.finish(&fin.e.writer)
			if lane, _ := work.lane_here(); lane == 0 {
				fin.err = err
			}
		}, rawptr(&fin))
		if fin.err != .None {
			set_error(e, {code = .Finish, movie = fin.err, detail = e.writer.error_detail})
			ok = false
		}
	}
	om.lane_team_stop(&e.team)
	video.destroy(&e.writer)
	for s in e.slots {
		delete(s.own)
	}
	delete(e.mix)
	return nil if ok else failure_code(e)
}

destroy :: proc(e: ^Encoder) {
	om.lane_team_stop(&e.team)
	delete(e.failure.path)
	e^ = {}
}

// Keeps the first failure (its path cloned) and returns its code.
@(private)
set_error :: proc(e: ^Encoder, f: Failure) -> Error {
	sync.mutex_lock(&e.lock)
	defer sync.mutex_unlock(&e.lock)
	if e.failure.code == .None {
		e.failure = f
		e.failure.path = strings.clone(f.path)
	}
	return f.code
}

@(private)
failure_code :: proc(e: ^Encoder) -> Error {
	sync.mutex_lock(&e.lock)
	defer sync.mutex_unlock(&e.lock)
	return e.failure.code
}

@(private)
fail :: proc(e: ^Encoder, f: Failure) {
	set_error(e, f)
	sync.atomic_store(&e.failed, true)
	sync.mutex_lock(&e.lock)
	sync.cond_broadcast(&e.slot_free)
	sync.mutex_unlock(&e.lock)
}

// Gives the writer the mix up to sample `until` (per channel).
@(private)
feed_audio :: proc(e: ^Encoder, until: int) -> bool {
	sync.mutex_lock(&e.lock)
	mix := e.mix
	sync.mutex_unlock(&e.lock)
	end := min(until, len(mix) / 2)
	if end <= e.mix_fed {
		return true
	}
	if err := video.write_audio(&e.writer, mix[e.mix_fed * 2:end * 2]); err != .None {
		fail(e, {code = .Audio, movie = err, detail = e.writer.error_detail})
		return false
	}
	e.mix_fed = end
	return true
}

// ---- encoder thread ---------------------------------------------------------------

@(private)
encode_loop :: proc(e: ^Encoder) {
	for {
		sync.mutex_lock(&e.lock)
		for !e.slots[e.read_index].filled && !e.closing {
			sync.cond_wait(&e.slot_filled, &e.lock)
		}
		if !e.slots[e.read_index].filled {
			sync.mutex_unlock(&e.lock)
			return
		}
		slot := &e.slots[e.read_index]
		sync.mutex_unlock(&e.lock)

		if !sync.atomic_load(&e.failed) {
			encode_slot(e, slot)
		}

		sync.mutex_lock(&e.lock)
		slot.filled = false
		slot.data = nil
		e.read_index = (e.read_index + 1) % RING_SLOTS
		e.done += 1
		// Writers wait for a free slot, `wait_frame` for `done`.
		sync.cond_broadcast(&e.slot_free)
		sync.mutex_unlock(&e.lock)
	}
}

@(private)
encode_slot :: proc(e: ^Encoder, slot: ^Slot) {
	// The audio of this frame goes in first, so the file interleaves.
	if e.audio && !feed_audio(e, int((slot.frame + 1) * om.MIX_RATE / i64(e.fps))) {
		return
	}
	Write :: struct {
		e:    ^Encoder,
		slot: ^Slot,
		err:  video.Error,
	}
	w := Write{e = e, slot = slot}
	// (lane code: every lane writes the picture, lane 0's result counts)
	om.lane_team_run(&e.team, proc(data: rawptr) {
		w := (^Write)(data)
		e, slot := w.e, w.slot
		ys, cs := slot.y_stride, slot.y_stride / 2
		u := ys * e.height
		err: video.Error
		if slot.nv12 {
			err = video.write_nv12(&e.writer, {slot.data[:u], slot.data[u:u + ys * e.height / 2]}, {ys, ys})
		} else {
			v := u + cs * e.height / 2
			a := v + cs * e.height / 2
			alpha := slot.data[a:][:ys * e.height] if e.transparent else nil
			err = video.write_i420(&e.writer, {slot.data[:u], slot.data[u:v], slot.data[v:a]}, {ys, cs, cs}, alpha, ys)
		}
		if lane, _ := work.lane_here(); lane == 0 {
			w.err = err
		}
	}, rawptr(&w))
	if w.err != .None {
		fail(e, {code = .Frame, frame = slot.frame, movie = w.err, detail = e.writer.error_detail})
	}
}

// ---- RGB -> YUV ------------------------------------------------------------------

// Bytes of an I420 frame packed with `y_stride = width` (`rgba_to_i420`),
// with its alpha plane after it when `alpha` (`rgba_to_i420a`).
i420_size :: proc(width, height: int, alpha := false) -> int {
	return width * height * 3 / 2 + (width * height if alpha else 0)
}

// Converts a frame of premultiplied RGBA8 rows to I420 planes packed with
// `y_stride = width` in `out` (`i420_size` bytes): oicut's converter, the
// same planes the GPU pass writes. Even sizes.
rgba_to_i420 :: proc(pixels: []u8, width, height: int, out: []u8) {
	k := video.rgb_to_yuv_coefficients(.BT709, false)
	cw, ch := width / 2, height / 2
	y := width * height
	video.rgba_to_i420(pixels, width * 4, width, height, {out[:y], out[y:][:cw * ch], out[y + cw * ch:][:cw * ch]}, {width, cw, cw}, &k, .Opaque, {})
}

// The straight-alpha conversion's images, kept from frame to frame by the
// caller (`alpha_scratch_destroy`).
Alpha_Scratch :: video.Alpha_Scratch

alpha_scratch_destroy :: proc(s: ^Alpha_Scratch) {
	video.destroy_alpha_scratch(s)
}

// Converts a frame of premultiplied RGBA8 rows to I420 planes and a
// full-range alpha plane packed with `y_stride = width` in `out`
// (`i420_size(width, height, alpha = true)` bytes), colour straight as
// VP9's alpha needs it: oicut's converter, which smooths the colour hidden
// under low alpha so 4:2:0 and the encoder leave no fringes. Even sizes.
rgba_to_i420a :: proc(pixels: []u8, width, height: int, out: []u8, scratch: ^Alpha_Scratch) {
	k := video.rgb_to_yuv_coefficients(.BT709, false)
	cw, ch := width / 2, height / 2
	y := width * height
	planes := [3][]u8{out[:y], out[y:][:cw * ch], out[y + cw * ch:][:cw * ch]}
	video.rgba_to_i420a(pixels, width * 4, width, height, planes, {width, cw, cw}, out[y + 2 * cw * ch:][:y], width, &k, .Premultiplied, .Straight, scratch)
}
