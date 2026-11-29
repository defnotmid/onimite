package onimite_encode

import "core:log"
import "core:sync"
import "core:testing"
import gpu "deps:oplat/gpu"

// The compute pass (SPIR-V on Vulkan, MSL on Metal) gives the same planes as
// the CPU conversion. Skipped without a GPU device.
@(test)
test_gpu_nv12_matches_cpu :: proc(t: ^testing.T) {
	// Odd widths exercise the luma row padding (y_stride rounds up to 8).
	W :: 70
	H :: 46
	d: gpu.Device
	sync.lock(&vulkan_start) // see video_decode_test.odin
	derr := gpu.device_init(&d, {})
	sync.unlock(&vulkan_start)
	if derr != .None {
		log.infof("no GPU device (%v): skipped", derr)
		return
	}
	defer gpu.device_destroy(&d)

	g: GPU_NV12
	if !testing.expect_value(t, gpu_nv12_init(&g, &d, W, H), Error.None) {
		return
	}
	defer gpu_nv12_destroy(&g)

	up, uerr := gpu.slab_create(&d, .Cpu_Write, W * H * 4)
	if !testing.expect_value(t, uerr, gpu.Error.None) {
		return
	}
	defer gpu.slab_destroy(&d, up)
	rgba := gpu.slab_cpu(&d, up)[:W * H * 4]
	seed: u32 = 12345
	for &b, i in rgba {
		seed = seed * 1664525 + 1013904223
		b = 255 if i % 4 == 3 else u8(seed >> 24)
	}
	// The frame "renders" by a copy into the slot's target, which the
	// conversion then reads.
	target, r := gpu_nv12_begin(&g)
	gpu.copy_buffer_to_texture(r, gpu.slab_gpu(&d, up), target)
	gpu.barrier(r, {.Copy}, {.Compute})
	testing.expect_value(t, gpu_nv12_submit(&g, 7), Error.None)
	data, frame, _ := gpu_nv12_wait(&g)
	defer gpu_nv12_release(&g)
	testing.expect_value(t, frame, 7)

	want := make([]u8, W * H * 3 / 2, context.temp_allocator)
	rgba_to_i420(rgba, W, H, want)
	// The GPU's Y and interleaved UV against the CPU's Y, U and V planes.
	cw, ch := W / 2, H / 2
	planes := [3]struct {
		w, h, stride, step, src, dst: int,
	}{{W, H, g.y_stride, 1, 0, 0}, {cw, ch, g.y_stride, 2, g.y_stride * H, W * H}, {cw, ch, g.y_stride, 2, g.y_stride * H + 1, W * H + cw * ch}}
	mismatches := 0
	for p, pi in planes {
		for y in 0 ..< p.h {
			for x in 0 ..< p.w {
				got, exp := data[p.src + y * p.stride + x * p.step], want[p.dst + y * p.w + x]
				if got != exp {
					if mismatches < 5 {
						log.errorf("plane %d (%d,%d): gpu %d, cpu %d", pi, x, y, got, exp)
					}
					mismatches += 1
				}
			}
		}
	}
	testing.expect_value(t, mismatches, 0)
	testing.expect_value(t, d.validation_errors, 0)
}
