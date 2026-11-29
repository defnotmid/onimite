package onimite

import "core:slice"
import "deps:oksl"
import gpu "deps:oplat/gpu"

// A texture drawn over a whole colour target through a sampler: gpu/ has
// no blit, and copies only between textures of one format and size. A
// frame's motion blur converts between RGBA8 and o3d's light format with it.
Blit :: struct {
	device:    ^gpu.Device,
	vertex:    gpu.Shader,
	fragment:  gpu.Shader,
	// By target format, made the first time a target of that format is drawn.
	pipelines: [gpu.Format]gpu.Graphics_Pipeline,
}

// The blit shaders' push block, field for field.
@(private)
Blit_Push :: struct {
	source:  gpu.Texture,
	sampler: gpu.Sampler,
}

@(private)
BLIT_VERT :: `#version 300 es
push Blit {
	texture2D source;
	sampler smp;
} blit;
out vec2 v_uv;
// One triangle covering the target; uv (0, 0) at its top left.
void main() {
	float x = gl_VertexID == 1 ? 3.0 : -1.0;
	float y = gl_VertexID == 2 ? 3.0 : -1.0;
	gl_Position = vec4(x, y, 0.0, 1.0);
	v_uv = vec2((x + 1.0) * 0.5, (1.0 - y) * 0.5);
}
`

@(private)
BLIT_FRAG :: `#version 300 es
precision highp float;
push Blit {
	texture2D source;
	sampler smp;
} blit;
in vec2 v_uv;
out vec4 color;
void main() {
	color = texture(blit.source, blit.smp, v_uv);
}
`

blit_init :: proc(b: ^Blit, d: ^gpu.Device) -> bool {
	b^ = {device = d}
	p, _, ok := oksl.compile_pipeline({vertex = BLIT_VERT, fragment = BLIT_FRAG}, {layout = .Oplat, no_cpu = true, no_spirv = ODIN_OS == .Darwin, no_msl = ODIN_OS != .Darwin})
	defer oksl.destroy_pipeline(p)
	// The shaders are fixed, so failing to compile them is oksl's bug.
	assert(ok, "the blit's shaders don't compile")
	keep :: proc(m: ^oksl.Module) -> gpu.Shader {
		return {
			spirv = slice.clone(slice.to_bytes(m.spirv)),
			spirv_entry = oksl.SPIRV_ENTRY,
			msl = string(slice.clone(transmute([]u8)m.msl)),
			msl_entry = oksl.MSL_ENTRY,
		}
	}
	assert(p.fragment.push.size == size_of(Blit_Push))
	b.vertex, b.fragment = keep(p.vertex), keep(p.fragment)
	return true
}

blit_destroy :: proc(b: ^Blit) {
	if b.device == nil do return
	for p in b.pipelines {
		if p != 0 do gpu.pipeline_destroy(b.device, p)
	}
	delete(b.vertex.spirv)
	delete(b.vertex.msl)
	delete(b.fragment.spirv)
	delete(b.fragment.msl)
	b^ = {}
}

// Records `source` drawn over all of `target` (of `format`) in a pass of
// its own, outside any pass. The caller orders it with barriers: after what
// wrote `source` ({.Color_Output} or {.Copy} before {.Fragment}), and before
// what reads `target`.
blit :: proc(b: ^Blit, r: ^gpu.Recorder, source, target: gpu.Texture, format: gpu.Format, filter: gpu.Filter = .Linear) -> bool {
	p := b.pipelines[format]
	if p == 0 {
		err: gpu.Error
		p, err = gpu.pipeline_create(b.device, {vertex = b.vertex, fragment = b.fragment, colors = {0 = {format = format}}})
		if err != .None do return false
		b.pipelines[format] = p
	}
	pass: gpu.Pass
	pass.colors[0] = {texture = target, load = .Dont_Care, store = .Store}
	gpu.pass_begin(r, pass)
	push := Blit_Push{source, gpu.sampler({filter = filter})}
	gpu.draw(r, p, &push, 3)
	gpu.pass_end(r)
	return true
}
