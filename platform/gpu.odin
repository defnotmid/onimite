package platform

import "core:sync"
import gpu "deps:oplat/gpu"

// The GPU device onimite draws with, a render's and the window's: oplat's
// gpu/ on Vulkan 1.3, or Metal 3 on macOS. gpu/ allows one Device per
// process, so every renderer, the encoder and the preview share this one,
// opened the first time any of them asks. A CPU implementation of the API
// (lavapipe, SwiftShader) is no device here: onimite's own CPU renderer
// draws several times faster than one.
@(private = "file")
g_gpu: struct {
	lock:   sync.Mutex,
	tried:  bool,
	device: gpu.Device,
	// Why none opened (its words, static).
	why:    string,
}

// The process's device, nil when none opens (`why` says what failed).
gpu_device :: proc(debug := false) -> (d: ^gpu.Device, why: string) {
	sync.guard(&g_gpu.lock)
	if !g_gpu.tried {
		g_gpu.tried = true
		if err := gpu.device_init(&g_gpu.device, {debug = debug}); err != .None {
			g_gpu.why = "no Vulkan 1.3 device" when ODIN_OS != .Darwin else "no Metal 3 device"
		} else if g_gpu.device.software {
			gpu.device_destroy(&g_gpu.device)
			g_gpu.why = "the only device is a CPU implementation of the API"
		}
	}
	if g_gpu.why != "" do return nil, g_gpu.why
	return &g_gpu.device, ""
}

// Closes the process's device, once everything drawing on it is gone.
gpu_device_shutdown :: proc() {
	sync.guard(&g_gpu.lock)
	if g_gpu.tried && g_gpu.why == "" {
		gpu.device_destroy(&g_gpu.device)
	}
	g_gpu = {}
}
