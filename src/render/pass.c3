<*
 The mesh pass: update the scene, upload the instance table, bind, push, draw.

 ## One instanced draw per bucket, and no other path

 scene.update      world matrices, cull, sort, write Instance records
 upload            the frame block and the instance array, this slot's copies
 per bucket        bind the material's pipeline if it changed, push the
 texture, push the block, vkCmdDrawIndexed(N)

 There is no single-instance shortcut. A lone mesh is a bucket of one, drawn by
 the same call with an instance count of one, reading its transform out of the
 same array — which is what makes every scene the API can express optimised *by
 construction* rather than aspirationally. There is nothing to notice and nothing
 to fall out of.

 ## The instance buffer is per frame slot

 Anything the GPU may still be reading must be double-buffered, and this is the
 file that has to obey it. Each slot owns its own array and is only written after
 its fence has been waited on. Growth frees and reallocates *that slot's* buffer
 only, which is safe for the same reason writing it is.
*>
module three;

import std::io;
import std::math;
import std::math::vector;
import std::math::matrix;
import std::collections::list;
import vk;
import collision;

// The instance array starts here and doubles. Small enough that a triangle costs
// nothing, large enough that a normal scene never reallocates.
const sz INITIAL_INSTANCES = 64;

<*
 Every light in one world, and the two terms underneath them: the floor a face
 keeps where nothing reaches it, and the world's own colour added under all of it.

 One struct because there is one moment they all change — `activate()` — and
 because adding a light and raising the floor are the same kind of statement:
 how this world is lit. `SceneLook` keeps one per scene; `MeshPass` keeps the live
 copy the frame is drawn from.

 The array is always `MAX_LIGHTS` long and `count` says how much of it means
 anything. A slot past the count holds whatever it last held, which is invisible
 because the shader's loop stops at the count as well, and is what makes removing
 a light and adding another one cost nothing.
*>
struct Lighting
{
	// How many lights are lit, 1 to `MAX_LIGHTS`.
	// 
	// Never zero. Light zero is `three.light` — the one the shadow map is fitted
	// around — so "no direct light" is that light set to black rather than a count
	// of none, and every reader is spared the empty case.
	uint count;
	// Monotonic within the scene. Array indices may move; this identity does not.
	uint next_light_id;
	// How much of its own colour a surface keeps where no light reaches it, 0 to 1.
	// 
	// Frame-wide rather than per light, because it is not a light: it is the term
	// standing in for every bounce this renderer does not simulate, and four of
	// them summed would be four times the same fudge.
	float ambient;
	Light[MAX_LIGHTS] lights;
	<*
	 The world itself as a light — `three.light.world`, rgb linear, w unused.

	 **Added under everything rather than lerped into it**, which is the whole
	 difference between this and `ambient`. Blender's world colour is a uniform
	 light arriving from every direction at once, so it raises a shadowed face
	 without taking anything away from a lit one; `ambient` is a floor the direct
	 term is faded against, and a scene written to one of them is not a scene
	 written to the other. Both are here so neither has to change meaning.

	 Black by default, so a scene that never mentions it renders exactly as it did.
	 `occlusion` multiplies it for the reason the comment above `lambert` gives: it
	 is the term that arrives from everywhere, which is the one an occlusion map
	 records.
	*>
	float[4] world;
}

<*
 The lighting a renderer starts on: one white light, down and to the right, from
 slightly in front, with a quarter of the surface's colour reaching the shadowed
 side.

 Named rather than written twice for `DEFAULT_CLEAR`'s reason — it is something a
 script can ask to be restored to, and two spellings of a default drift.

 The direction is not normalized here. The shaders normalize on read, so its
 magnitude has never meant anything, and normalizing at the door would make
 `three.light.direction` answer with numbers a script did not write.
*>
const Lighting DEFAULT_LIGHTING = {
	.count = 1,
	.next_light_id = 2,
	.ambient = 0.25, // The three unlit slots are zero, which is the value they hold until something
	// fills them and is never read while `count` is one.
	.lights = {
		[0] = { .direction = { 0.35, 0.80, 0.45, 0 }, .color = { 1, 1, 1, 1 }, .meta = { 1, 0xffffffff, 0, 0 } },
	},
	// Black: a renderer with no world light is the renderer every scene so far was
	// written against.
	.world = { 0, 0, 0, 0 },
};

<*
 The debug views `three.debug.view` selects, as `shaders/material.shady` reads them
 out of `FrameBlock.debug.x`.

 Numbers and not an enum because they cross into a shader as a float, and the one
 place that maps a name to one of them is `src/js/prelude/api.js`.
*>
const uint DEBUG_VIEW_OFF        = 0;
// `shadow_factor` as greyscale: white lit, black fully shadowed.
const uint DEBUG_VIEW_SHADOW     = 1;
// What the shadow lookup would read, with magenta for "outside the fitted box"
// and dark purple for "no shadow pass ran".
const uint DEBUG_VIEW_SHADOW_MAP = 2;
// Which shader features the pipeline drawing a surface kept - see `unused_features`.
const uint DEBUG_VIEW_FEATURES = 3;
// The highest view there is, so the binding can range-check without listing them.
const uint DEBUG_VIEW_MAX        = DEBUG_VIEW_FEATURES;

<*
 One additional view of the active scene.

 The main view remains `MeshPass.camera` plus `view_rect`; these are the views a
 host composites beside it. Geometry, materials, poses and lights stay shared.
*>
struct SceneView
{
	Camera camera;
	float[4] rect;
}

struct PreparedSceneView
{
	vk::Rect2D rect;
	Camera camera;
	Matrix4f view_projection;
	ulong frame_address;
}

struct MeshPass
{
	// What the last colour recording drew: draw calls, copies and triangles, all
	// views together. Counted where the draws are recorded, so nothing walks the
	// buckets again to report them; the headset's frame report averages these.
	uint drawn_calls;
	uint drawn_instances;
	ulong drawn_triangles;
	// Compiled on demand and kept by content hash. `pipeline` is borrowed from it
	// — the cache owns every pipeline it hands out and frees them all.
	PipelineCache pipelines;
	MeshPipeline* pipeline;
	// The same shader over `LINE_STATE` and `LINE_DEPTH_STATE`. `LINE_MATERIAL`
	// and `LINE_MATERIAL_DEPTH` are the indices that reach them.
	MeshPipeline* line_pipeline;
	MeshPipeline* line_depth_pipeline;
	// The same shader again, over `ALPHA_STATE` and `ADDITIVE_STATE`. These are
	// what a `three.MeshLambertMaterial` with `transparent: true` draws with.
	// 
	// Held here rather than acquired when one is asked for, and that is a design
	// decision rather than an optimisation: `create_texture_material` promises
	// that putting a picture on a box needs no device, no compile and no new
	// pipeline, and a lazily-acquired variant would break all three the first time
	// a script wrote `transparent: true`. Building them here costs one
	// `VkPipeline` each — about a millisecond, no compile at all, since `acquire`
	// keys the compile on the source and this is the same `mesh.shady` byte for
	// byte — and it happens once at startup.
	MeshPipeline* alpha_pipeline;
	MeshPipeline* additive_pipeline;
	// The same four pipelines over the numeric area integration - `mesh_def`
	// with `reference` on - which `area_reference` frames draw with. Built on
	// the first frame that asks, so a process that never integrates numerically
	// pays neither the compile nor the module with no fit table in it.
	MeshPipeline* reference_pipeline;
	MeshPipeline* reference_line_pipeline;
	MeshPipeline* reference_line_depth_pipeline;
	MeshPipeline* reference_alpha_pipeline;
	MeshPipeline* reference_additive_pipeline;
	bool reference_ready;
	// `shaders/sky.shady` — a different module and so a second compile, not a
	// fourth state over the mesh one. Null until `init` has run, and recorded only
	// for a scene that has a background image. See `render/sky.c3`.
	MeshPipeline* sky_pipeline;
	// Every material any node can name. Index 0 is `DEFAULT_MATERIAL`, built in
	// `init` from `pipeline`, so a scene that never mentions a material still has
	// one. Lives here rather than on `JsRuntime` for the same reason `assets` does:
	// `new three.Scene()` resets the graph, and a material an agent compiled should
	// survive that exactly as a loaded `.glb` does.
	List{Material} materials;
	// This frame's mesh shader features nothing uses, as `SKIP_*` bits, and the
	// pipeline each material draws with for them - see `resolve_lit_pipelines`.
	uint skip_features;
	List{LitPipeline} lit_pipelines;
	// What this frame's scene writes: linear light for the post chain, or a
	// headset's eye image toned as it is written. Set by the renderer before
	// `prepare`, with the exposure the tone applies.
	SceneTone scene_tone;
	float tone_exposure;
	// The sky's pipeline for this frame's tone.
	MeshPipeline* sky_drawn;
	// This frame's cut-outs draw their alpha test as sample coverage, because
	// the target is multisampled (`PipelineState.coverage`).
	bool cutout_coverage;
	// Shadows read with one hardware-filtered tap and no receiver plane,
	// `SKIP_RECEIVER_PLANE`. The headset's setting (`android/entry.c3`).
	bool one_tap_shadows;
	// Policy for auto-routing skinned buckets through compute skinning.
	ComputeSkinMode compute_skin;
	// For tests: every draw keeps every light feature, as before there were variants.
	bool feature_variants_disabled;
	Assets assets;
	<*
	 The scene being rendered, and every scene that exists.

	 One is drawn, culled, queried and stepped; the rest are worlds a script has
	 built and is holding on to — the next level, a sandbox. `new three.Scene()`
	 makes one and activates it and does *not* free the one it replaced, which is
	 Three.js's meaning and is why `SceneStats.scenes` and `note_scene_created`
	 exist: the cost of the ones nobody is looking at has to be visible.

	 Pointers, and each scene is its own allocation, because `NodeRef.from_js` hands a
	 `Scene*` to every verb that names a node and a `List` that reallocated on its
	 next push would leave those pointing into freed memory.
	*>
	Scene* scene;
	List{Scene*} scenes;
	// The scene `init` built, until a script's first `new three.Scene()` takes it
	// over — see `claim_scene`. Null afterwards, and null in a process where the
	// command line put something in it.
	Scene* bootstrap;
	Camera camera;
	// What the camera is tracking, if anything — `scene/camera.c3`. Beside the
	// camera rather than on the runtime, because it names a `NodeId` and the scene
	// those are indices into is the one on this struct; a follow held somewhere
	// else would be a handle into a graph it could not see get reset.
	CameraFollow follow;
	// The game clock — `scene/clock.c3`. Here rather than on the runtime for the
	// reason the follow is: the runtime advances it, and the *renderer* reads it
	// while recording a post chain, with no runtime to ask.
	GameClock clock;
	// The render target's width over its height, kept current by `record`.
	// `frame_camera` needs it and has no target to ask — it is reached from a
	// script, between frames — and fitting a 16:9 frame as though it were square is
	// most of why `frameAll` would otherwise leave the subject at a third of the
	// width. Seeded in `init` so the very first fit is already right.
	float aspect;
	<*
	 The part of the attachment the scene draws into, as fractions of it: x, y,
	 width, height, with y measured down from the top like every other rect in the
	 interface. `{ 0, 0, 1, 1 }` — the whole target — until something sets it.

	 Fractions rather than pixels because the two ends measure in different units.
	 A host setting this has a rect from a laid-out interface, in *logical* points;
	 the attachment is in physical ones, and the factor between them is the
	 window's backing scale, which changes when a window is dragged between
	 displays. A fraction survives that, and survives a resize between the frame
	 that set it and the frame that draws.

	 It moves both the scissor and the aspect — `set_viewport_rect` has why both
	 and not just the scissor. Culling, the shadow fit and `frame_camera` all read
	 `aspect`, so they follow the pane rather than the window without knowing this
	 field exists.
	*>
	float[4] view_rect;
	List{SceneView} extra_views;
	List{PreparedSceneView} prepared_views;
	// `view_rect` in physical pixels, as `prepare` resolved it against the target,
	// and whether it is anything other than the whole of it. `record` has no
	// target to measure and runs immediately after `prepare`, so this is the one
	// place the resolution happens.
	vk::Rect2D scene_rect;
	bool scene_rect_partial;
	// The target draws every view at once through a view mask, each into its own
	// layer: the main camera into layer 0, the extra views after it. Set by
	// `prepare` from the target.
	bool multiview;
	// The lights this frame is drawn with, and the floor and world under them. The
	// active scene's own — `SceneLook` is where a script's writes land, and
	// `activate_scene` is the only thing that copies one here.
	Lighting lighting;
	// How many materials have had their handle given back and are still named by a
	// node. Nonzero is the only thing that makes `record` walk the scene for
	// collectible materials, so the sweep costs nothing in the common case.
	uint pending_materials;
	// How many slots in the table above are live, not counting the two built-in
	// ones, which are nobody's to dispose. What `stats().materials` reports and
	// what `MATERIAL_WARN_AT` watches.
	uint live_materials;
	// The count the next warning is waiting for, doubling each time one fires —
	// see `note_material_claimed`.
	uint material_warn_at;
	// The same again for scenes — see `note_scene_created`.
	uint scene_warn_at;

	// Per frame in flight — see the header.
	// The main view's frame block, then each extra view's, one after another.
	vk::Memory[MAX_FRAMES_IN_FLIGHT] frame_blocks;
	sz[MAX_FRAMES_IN_FLIGHT] frame_block_capacity;
	// Variable-length GPU light registry. The frame block carries its address.
	vk::Memory[MAX_FRAMES_IN_FLIGHT] light_buffers;
	sz[MAX_FRAMES_IN_FLIGHT] light_capacity;
	vk::Memory[MAX_FRAMES_IN_FLIGHT] shadow_view_buffers;
	ShadowViewSet shadow_view_set;
	ShadowManager shadow_manager;
	// One grid per view, side by side; the capacities count views.
	vk::Memory[MAX_FRAMES_IN_FLIGHT] cluster_counts;
	vk::Memory[MAX_FRAMES_IN_FLIGHT] cluster_indices;
	sz[MAX_FRAMES_IN_FLIGHT] cluster_count_views;
	sz[MAX_FRAMES_IN_FLIGHT] cluster_index_views;
	vk::Memory[MAX_FRAMES_IN_FLIGHT] cluster_overflow;
	uint cluster_overflow_last;
	// Binning depends on bounds and the camera. Each slot keeps its result
	// until either changes; the slot fence has been waited before it is reused.
	ulong[MAX_FRAMES_IN_FLIGHT] cluster_keys;
	bool[MAX_FRAMES_IN_FLIGHT] cluster_cached;
	// Kept beside the test oracle so cluster regressions can distinguish a reused
	// list from a dispatch that happened to produce the same picture.
	uint cluster_dispatches;
	// Test oracle: bypass lists and shade every local light.
	bool cluster_bruteforce;
	SkinPipeline cluster_pipeline;
	vk::Memory[MAX_FRAMES_IN_FLIGHT] instance_buffers;
	sz[MAX_FRAMES_IN_FLIGHT] instance_capacity;
	// One `DrawRecord` per bucket, for the same reason and with the same lifetime
	// as the instance array beside it: written by the CPU during recording, read by
	// the GPU when the frame runs, and safe to overwrite only once this slot's
	// fence has been waited on.
	vk::Memory[MAX_FRAMES_IN_FLIGHT] draw_buffers;
	sz[MAX_FRAMES_IN_FLIGHT] draw_capacity;
	// Every spilled material's uniform table, end to end, for one frame in flight —
	// see `Material.table` and `write_tables`. Per slot for the instance array's
	// reason: a script writing a uniform between frames must not reach a buffer the
	// GPU is still reading.
	// 
	// Zero bytes for a scene with no spilled material, which is every scene until
	// one declares more uniforms than the push block holds.
	vk::Memory[MAX_FRAMES_IN_FLIGHT] table_buffers;
	sz[MAX_FRAMES_IN_FLIGHT] table_capacity;
	// This frame's joint matrices for the characters posed from their bone nodes
	// rather than from a baked clip — `skeleton: true`. Per frame in flight for the
	// same reason as the two above, and this is the one the rule was written about:
	// a host-visible palette rewritten while the GPU is still reading it tears.
	// 
	// Empty in every scene with no live character in it.
	vk::Memory[MAX_FRAMES_IN_FLIGHT] pose_buffers;
	sz[MAX_FRAMES_IN_FLIGHT] pose_capacity;

	// This frame's morph weights, one float per target per morphing copy —
	// `write_morph_weights`. Per frame in flight for the palette's reason and under
	// the same rule; empty in every scene where nothing morphs, which is most.
	vk::Memory[MAX_FRAMES_IN_FLIGHT] morph_buffers;
	sz[MAX_FRAMES_IN_FLIGHT] morph_capacity;

	// This frame's per-instance animated material overrides — `write_material_anims`.
	// Empty in scenes with no active `KHR_animation_pointer` material channels.
	vk::Memory[MAX_FRAMES_IN_FLIGHT] material_anim_buffers;
	sz[MAX_FRAMES_IN_FLIGHT] material_anim_capacity;

	// ---- Compute skinning, which is opt-in per character ---------------------
	// 
	// Built on the first frame that has a compute-routed character in it, and not
	// at all in a project that never asks for one — the shader is compiled at that
	// moment, like every other shader here.

	SkinPipeline skin_pipeline;
	// One posed copy of the mesh per instance, per frame in flight. The memory the
	// compute path costs and the vertex path does not, and the reason routing a
	// crowd through it would be the wrong trade: it is `vertices * copies * 24`
	// bytes times the frames in flight.
	vk::Memory[MAX_FRAMES_IN_FLIGHT] posed_buffers;
	sz[MAX_FRAMES_IN_FLIGHT] posed_capacity;
	// Where each bucket's posed vertices start, in vertices, filled by `prepare`
	// and read by `record`. Parallel to `Scene.buckets`; `NOT_PRESKINNED` for every
	// bucket the dispatch did not cover, which is most of them.
	List{uint} posed_offsets;
	// Total instances compute-skinned (explicit or AUTO) on the last prepared frame.
	uint preskinned_instances;

	// ---- Soft bodies, which are opt-in per object ----------------------------
	// 
	// Nothing is allocated in a scene with no soft body in it, and nearly every
	// scene has none.

	<*
	 This frame's deformed vertices — positions and then normals, one block per
	 soft body — written by `write_soft_vertices`.

	 Per frame in flight for the palette's reason, and this is the case the rule
	 bites hardest on: it is host-visible and rewritten every frame, so a single
	 shared buffer would be overwritten while the GPU was still rasterising the
	 last frame out of it.
	*>
	vk::Memory[MAX_FRAMES_IN_FLIGHT] soft_buffers;
	sz[MAX_FRAMES_IN_FLIGHT] soft_capacity;
	// Where each bucket's soft vertices start, in `Vec3`s from the base of the
	// buffer above. Parallel to `Scene.buckets`; `NOT_SOFT` for every bucket that
	// draws the mesh it was given, which is all of them in most scenes.
	List{uint} soft_offsets;

	// ---- The shadow pass, which is opt-in for the same reason -----------------
	// 
	// No image, no shader and no pipeline until a script sets
	// `three.light.shadow.enabled`. `render/shadow.c3` is the whole of it; what
	// lives here is the two lines of the frame that reach it.
	ShadowMap shadows;
	PointShadowMap point_shadows;
	AmbientOcclusion ambient_occlusion;
	// The area-light fit, uploaded once on the first prepared frame — see
	// `render/ltc.c3`.
	LtcTable ltc;
	// The static light cache — `three.lights.bake()`. No image and no pipeline
	// until a script asks for one; `render/lightmap.c3` is the whole of it.
	Lightmap lightmap;
	// Reusable buffers for GPU-direct `mesh.bakeTexture()` calls (`render/bake.c3`).
	TextureBaker texture_baker;
	// GPU compute cluster/instance culling (`render/gpu_cull.c3`).
	GpuCull gpu_cull;
	uint prepared_slot;
	<*
	 Integrate area lights numerically instead of through the fit.

	 The reference the fit is measured against, and the answer the bake wants: it
	 is the sixteen-sample loop the shader still carries, chosen per frame rather
	 than per compile so one build can render both.
	*>
	bool area_reference;
	// The opaque and cut-out buckets drawn depth-only before the scene pass, so
	// the lighting runs once per pixel. `render/prepass.c3` is the whole of it.
	DepthPrepass prepass;
	// CPU mirror of the instance slice used for conservative point-face tests.
	Instance* shadow_instances;
	<*
	 Which draw record each bucket got, or `NOT_DRAWN`.

	 Parallel to `Scene.buckets`, and it exists because the records have two
	 readers. A record is exactly what a bucket resolves to, so building it inside
	 `record`'s own loop would cost nothing extra — but the shadow pass reads the
	 same records and runs *before* that loop, so the resolution lives in `prepare`
	 and this is what both passes index it by. A second resolution in the shadow
	 pass would be a second place for "which mesh, which material, is this bucket
	 skinned" to be answered.
	*>
	List{uint} draw_indices;

	<*
	 What `prepare` resolved and `record` needs, for the one frame between them.

	 A compute dispatch cannot be recorded inside a render pass, so the work that
	 would otherwise sit at the top of `record` — updating the scene, writing the
	 frame's buffers, skinning — happens before `begin_render`, and `record` is the
	 commands that draw. These are the handful of numbers that cross between them.
	*>
	Matrix4f frame_view_projection;
	ulong frame_address;
	// The shader-visible frame state with transient buffer addresses and time
	// normalized. The scene cache uses this exact state as its global key.
	FrameBlock scene_cache_frame;
	ulong instance_address;
	ulong draw_address;
	// Where this frame's spilled uniform tables are, or 0 when no material spilled
	// — `write_tables`.
	ulong table_address;
	ulong live_address;
	// Where this frame's morph weights are, or 0 when nothing morphed —
	// `write_morph_weights`.
	ulong morph_address;
	// Where this frame's animated material overrides are, or 0 when none are active —
	// `write_material_anims`.
	ulong material_anim_address;
	// Where this frame's deformed vertices are, or 0 when no soft body drew —
	// `write_soft_vertices`.
	ulong soft_address;
	// Content keys for buffers whose device addresses stay stable while bytes move.
	ulong pose_content_key;
	ulong morph_content_key;
	ulong material_anim_content_key;
	ulong soft_content_key;

	<*
	 Everything `prepare` wrote for the GPU this frame, folded into one number.

	 Rebuilt from nothing at the top of `prepare` and mixed at each write site, so
	 the fold covers exactly the bytes the frame uploads — the frame block, the
	 lights, the shadow views, the instance array, the draw records, the material
	 tables and the poses — rather than a list of dirty flags somebody has to keep
	 in step with them. `Renderer.picture_key` adds what lives outside the pass.

	 A picture cannot change without one of those bytes changing, which is what
	 lets a frame identical to the last one be skipped.
	*>
	ulong frame_key;
	bool frame_key_enabled;
	// False when `prepare` found nothing to draw, which is what `record` returns on
	// rather than repeating the emptiness checks.
	bool prepared;
	// A cached frame replays the ordinary draw list through this tighter scissor.
	vk::Rect2D cache_rect;
	bool cache_partial;
	// Drawn over passthrough this frame: no sky, so the room shows behind.
	bool see_through;

	<*
	 Which debug view the shading pass draws, or `DEBUG_VIEW_OFF`.

	 Not scene state, and so not reset by `new three.Scene()`. It belongs with the
	 camera and `three.controls.enabled` on the other side of that line: a script
	 rebuilding the world is not a reason to put a diagnostic somebody is reading
	 back to normal, and a view that switched itself off every time a scene was
	 rebuilt would be unusable from the one place it is most needed.
	*>
	uint debug_view;

	bool ready;
}

// A bucket the compute pass did not skin. Not zero, because zero is a legitimate
// offset for the first bucket that it did.
const uint NOT_PRESKINNED = uint::max;

// A bucket drawing the vertices its mesh was uploaded with, rather than ones a
// soft body wrote this frame. Not zero for `NOT_PRESKINNED`'s reason.
const uint NOT_SOFT = uint::max;

// A bucket that resolved to nothing and is drawn by neither pass — see
// `MeshPass.build_draw_records`. Not zero for `NOT_PRESKINNED`'s reason.
const uint NOT_DRAWN = uint::max;

<*
 Compiles the mesh shader and builds the pipeline from it.

 The `.shady` sources are read and compiled at startup, which is why editing
 `shaders/mesh.shady` and re-running shows the change with no build step in
 between.

 The source is `load_source`'s — the search path when there is a checkout, the
 copy embedded in the binary when there is not. A `--shader <path>` parameter
 could only ever name *this* def: the material, post, shadow and skin defs are
 looked up the same way from their own places, so a run that pointed one of them
 somewhere else got as far as the first `ShaderMaterial` and then failed with
 `SHADER_NOT_FOUND`.
*>
fn MeshPass? MeshPass.init(&self, Gpu* gpu, Target* target)
{
	self.pipelines.init();
	self.extra_views.init(mem);
	self.prepared_views.init(mem);
	// Nothing built yet; `ensure_reference_pipelines` sets this once a frame
	// asks for the numeric draw path.
	self.reference_ready = false;
	// One entry per bucket, rewritten every frame. Sized like the instance array
	// and for the same reason.
	self.posed_offsets.init(mem, INITIAL_INSTANCES);
	self.soft_offsets.init(mem, INITIAL_INSTANCES);
	// Beside it, sized the same and rewritten every frame for the same reason.
	self.draw_indices.init(mem, INITIAL_INSTANCES);
	self.gpu_cull.init();
	// Off, at the default size, with the default bias and intensity. A function
	// rather than four assignments here, because `new three.Scene()` restores the
	// same four and two spellings of a default drift.
	self.shadows.defaults();
	self.point_shadows.settings = DEFAULT_POINT_SHADOW;
	self.ambient_occlusion.apply(DEFAULT_AMBIENT_OCCLUSION);
	// On by default: it is a saving on every scene with overdraw in it and costs a
	// depth-only pass on the ones without.
	self.prepass.enabled = true;
	// Running, at ordinary speed. The zero value of a `GameClock` is a stopped one
	// — see `GameClock.defaults`.
	self.clock.defaults();

	@pool()
	{
		self.pipeline = self.pipelines.acquire(gpu, target, SOLID_STATE, ShaderPass.MESH)!;

		// The line pipeline is the same def over a different fixed-function state
		// — `LINE_STATE` has the argument — so this is a second `VkPipeline` and
		// *not* a second compile: `acquire` keys the module on the def's inputs,
		// which are identical.
		// 
		// It draws nothing until a script asks for a helper. Built here anyway,
		// because building it on demand would put a 1 ms pipeline creation inside
		// whichever frame first added a box helper, and the whole point of a debug
		// tool is that reaching for it is free.
		self.line_pipeline = self.pipelines.acquire(gpu, target, LINE_STATE, ShaderPass.MESH)!;
		self.line_depth_pipeline = self.pipelines.acquire(gpu, target, LINE_DEPTH_STATE, ShaderPass.MESH)!;

		// And the two blended variants, for the same reason and at the same price.
		// Neither is claimed by a built-in material, so unlike the two above they
		// take no second reference here: what `acquire` handed back is the pass's
		// own, and `create_texture_material` retains per material on top of it.
		self.alpha_pipeline = self.pipelines.acquire(gpu, target, ALPHA_STATE, ShaderPass.MESH)!;
		self.additive_pipeline = self.pipelines.acquire(gpu, target, ADDITIVE_STATE, ShaderPass.MESH)!;

		// The sky is a different def and therefore a second compile, unlike the
		// three above. Built here for their reason: a scene that assigns a
		// background should not pay a pipeline creation inside the frame that did
		// it, and a scene that never assigns one records nothing.
		self.sky_pipeline = self.pipelines.acquire(
			gpu,
			target,
			SKY_STATE,
			ShaderPass.SKY,
			contract: SKY_PUSH_FIELDS[..]
		)!;
	};

	// `DEFAULT_MATERIAL` is index 0 and is built here, before anything can ask for
	// a material, so `Node.material` never has to mean "none". Its uniform block is
	// empty: the built-in def declares no agent uniforms.
	// 
	// `LINE_MATERIAL` is index 1 and is built beside it for the same reason: a
	// node's material is a `uint`, so the pass has to be able to hand out an index
	// that means "draw this as lines" before any script has asked for one.
	// 
	// Both name `NO_TEXTURE` explicitly. Leaving it out would zero-fill the field
	// to texture 0, so every untextured node in the scene would draw with the first
	// image any asset happened to upload — see `Material.texture`.
	// 
	// Both take a reference on the pipeline they draw with, on top of the one
	// `acquire` gave the field above. Every stored `MeshPipeline*` in this file is
	// a counted borrow without exception — the alternative, "the pass's own two are
	// special", is a rule that has to be remembered at every future release.
	self.materials.init(mem, 4);
	self.lit_pipelines.init(mem, 4);
	// Before the two claims below and not after them, because `claim_slot` counts
	// through `note_material_claimed` and a threshold still at its zero fill is a
	// threshold every claim is already past: the built-ins warned about themselves.
	self.material_warn_at = MATERIAL_WARN_AT;
	self.pipelines.retain(self.pipeline);
	self.claim_slot({ .pipeline = self.pipeline, .cull = CULL_MODE_BACK_BIT, .fragment = "", .texture = NO_TEXTURE });
	// No culling for lines: a segment has no facing, and `CULL_MODE_NONE` is what
	// keeps a wireframe from losing half its edges to a rule about triangles.
	self.pipelines.retain(self.line_pipeline);
	self.claim_slot({ .pipeline = self.line_pipeline, .cull = CULL_MODE_NONE, .fragment = "", .texture = NO_TEXTURE });
	// `LINE_MATERIAL_DEPTH` is index 2: same unculled line shader with depth test enabled.
	self.pipelines.retain(self.line_depth_pipeline);
	self.claim_slot({ .pipeline = self.line_depth_pipeline, .cull = CULL_MODE_NONE, .fragment = "", .texture = NO_TEXTURE });
	// After the built-ins above rather than before them, which is what makes
	// `live_materials` mean "materials a script made and could dispose". The
	// built-in slots are refused by `editable` and are never collected, so
	// counting them would put a permanent 3 into the number a script watches and
	// into every sentence `note_material_claimed` prints.
	self.live_materials = 0;

	self.assets.init(gpu);
	self.init_scenes();
	self.camera = default_camera();
	self.lighting = DEFAULT_LIGHTING;
	// The first `frame_camera` can run before any frame has been recorded — the CLI
	// loads a file and fits the camera to it during startup — so the aspect starts
	// from the target rather than from zero. A zero-height target would make this a
	// NaN that `frame_bounds` reads as "no aspect given"; it is guarded there
	// rather than here, because the same is true of every later resize and one
	// guard at the point of use is the one that cannot be missed.
	self.aspect = (float)target.extent.width / (float)target.extent.height;
	// The whole of it, which is what every host that never asks for a pane gets.
	self.view_rect = { 0, 0, 1, 1 };

	// Set here rather than by the loaders, which is where it used to be and was a
	// bug: `ready` guards `record` against running without a *pipeline*, and the
	// pipeline exists as of this function. Gating it on a load instead meant the
	// three CLI entry points switched rendering on and the JS path — which calls
	// `Assets.load` directly — did not, so `three.render()` from a script drew
	// nothing at all. Nothing caught it because no JS test asserted on pixels, and
	// a blank PNG comes back fine.
	// 
	// An empty scene is already handled a few lines into `record`, where zero
	// buckets returns, so this is not a weaker guard than what it replaces.
	self.ready = true;
	return *self;
}

<*
 A new, empty scene, counted and attached to this pass's asset table.

 Does *not* activate it — `js_scene_activate` is the only thing that moves
 `self.scene`, so that the switch and everything it resets live in one place.

 @return `The scene. Owned by this pass, and freed by dispose_scene or by free.`
*>
fn Scene* MeshPass.new_scene(&self)
{
	Scene* fresh = mem::new(Scene);
	fresh.init();
	// The scene counts references against this table from here on — see
	// `Scene.attach_assets`. Wired at construction rather than at first load,
	// because a node created before the wiring would never be counted and the asset
	// it named could then be swept out from under it.
	fresh.attach_assets(&self.assets);
	self.scenes.push(fresh);
	self.note_scene_created();
	return fresh;
}

<*
 The scene list, with one empty scene in it.

 Split out of `init` because the test harnesses build a `MeshPass` by hand — a
 pipeline wants a GPU and the scene layer does not — and a second spelling of
 "how a pass gets its first scene" is how one of the two ends up not counting.

 `Assets.init` first, so that the scene attaches to a table that exists.
*>
fn Scene* MeshPass.init_scenes(&self)
{
	self.scenes.init(mem, 4);
	self.scene_warn_at = SCENE_WARN_AT;
	self.scene = self.new_scene();
	self.bootstrap = self.scene;
	return self.scene;
}

// Every scene, not just the active one: a scene a script never disposed still
// owns a node pool, a physics world and a nav bake.
fn void MeshPass.free_scenes(&self)
{
	foreach (each : self.scenes)
	{
		self.release_sky(each);
		each.free();
		mem::free(each);
	}
	self.scenes.free();
	self.scene = null;
	self.bootstrap = null;
}

<*
 The scene a `new three.Scene()` gets.

 A pass has a scene before any script runs — a run with no script at all shows a
 triangle in it — so a run that never claimed it would report two scenes for a
 script holding one, and would warn about a leak that is the pass's own
 bootstrap. The first `new three.Scene()` takes it over instead.

 Only while it is empty. The built-in triangle is a scene somebody is looking
 at, and `new three.Scene()` does not empty a scene any more — so that case gets
 a fresh one and the triangle stays exactly where it is.

 Once, whatever happens. A second `new three.Scene()` is always a second scene,
 because two empty scenes a script asked for separately have to be separate: the
 alternative is `a.add(...)` landing in `b`.
*>
fn Scene* MeshPass.claim_scene(&self)
{
	Scene* first = self.bootstrap;
	self.bootstrap = null;
	if (first == null) return self.new_scene();

	Node* root = first.node(first.root);
	if (root == null || root.children.len() > 0) return self.new_scene();
	// Handed out as a brand-new Scene, so it starts on a brand-new Scene's look
	// rather than on whatever the lines above `new three.Scene()` painted. The sky
	// goes back through `release_sky` rather than being overwritten with the
	// default: the look holds two counted references, and assigning over them
	// would leave two images resident with nothing naming them.
	self.release_sky(first);
	first.look = DEFAULT_LOOK;
	return first;
}

fn Scene* MeshPass.scene_by_id(&self, uint id)
{
	foreach (each : self.scenes)
	{
		if (each.id == id) return each;
	}
	return null;
}

<*
 Frees a scene and everything it owns.

 Refuses the active one. A frame with no scene to draw is a black window, which
 reads as the renderer being broken rather than as the script having freed the
 world it was looking at — so the answer is no, and the caller is told to
 activate another first.

 The asset references its nodes held are given back by `Scene.free` through
 `kill`, so a sweep afterwards is what actually reclaims memory. Two scenes over
 one kit means disposing either frees nothing, which is the right answer.

 @return `false if the id names nothing, or names the active scene.`
*>
fn bool MeshPass.dispose_scene(&self, uint id)
{
	if (self.scene != null && self.scene.id == id) return false;
	foreach (i, each : self.scenes)
	{
		if (each.id != id) continue;
		// Before `free`, which zeroes the look along with everything else.
		self.release_sky(each);
		each.free();
		mem::free(each);
		self.scenes.remove_at(i);
		return true;
	}
	return false;
}

const uint SCENE_WARN_AT = 4;

<*
 Says something the first time the number of live scenes looks like a leak.

 `new three.Scene()` no longer frees the scene it replaced — that is what makes
 building the next level while the current one is on screen possible, and it is
 also what makes a game that transitions eight times hold eight worlds. Nothing
 else would say so: the old scene is not drawn, not stepped and not queried, so
 it costs frame time nothing and memory everything.

 Doubling, advised rather than raised, and never reset downwards —
 `note_material_claimed` has the argument for all three. `@advise` puts it in
 front of both readers: the terminal, and the `warnings` array a `run_script`
 answers with, which is the one that provoked it.
*>
fn void MeshPass.note_scene_created(&self)
{
	if (self.scenes.len() < self.scene_warn_at) return;

	@advise(
		"three: %d live scenes. new three.Scene() no longer empties the one before "
			"it — each keeps its nodes, its bodies and its asset references until "
			"scene.dispose(). stats().scenes is the number to watch.",
		self.scenes.len()
	);
	self.scene_warn_at *= 2;
}

<*
 Puts a material in the table and answers the index that names it.

 The one place a material becomes live. `alive` is never written at a
 construction site, so C3's zero fill cannot produce a material that is dead the
 moment it is built — the mirror of the hazard `Material.texture` describes.

 A collected slot is reused before the list grows. That keeps an agent building a
 material per run from growing this table for the life of the process, and it is
 safe for the same reason the collection was: a slot is only free once no node
 names it and the script's handle has been given back.
*>
fn uint MeshPass.claim_slot(&self, Material material)
{
	material.alive = true;
	self.note_material_claimed();

	foreach (i, &existing : self.materials)
	{
		if (existing.alive) continue;
		*existing = material;
		if (i < self.lit_pipelines.len()) self.lit_pipelines[i] = { };
		// After the copy, and on the stored one. `bind_table` allocates, and a table
		// allocated on the by-value parameter would be freed with it. This is the
		// only choke point where a material becomes live, which is why it is also
		// the only place that has to remember.
		existing.bind_table();
		return (uint)i;
	}

	uint index = (uint)self.materials.len();
	self.materials.push(material);
	self.materials[index].bind_table();
	return index;
}

<*
 How many live materials it takes before the first word about disposing them.

 A material an agent compiled holds a `VkPipeline` until `material.dispose()`
 gives it back, and `PipelineCache`'s eviction cannot help: an entry with a live
 material on it has a reference and is never unused. So a script that builds a
 material and drops the handle leaks one pipeline per distinct shader source for
 the life of the process.

 The answer is a warning and not a `FinalizationRegistry`, and that was decided
 before it was written: a collector-driven free makes device memory depend on
 when the script engine felt like collecting, which is the property `three.unloadUnused()`
 exists to avoid for assets and would be no better here.

 Sixty-four because it is comfortably above every legitimate scene anybody has
 written here — `examples/village.js` is under ten, and a kit imported with
 `{ materials: true }` is one per distinct glTF material — and comfortably below
 the count at which a per-frame build has done real damage.
*>
const uint MATERIAL_WARN_AT = 64;

<*
 Counts a material into the table, and says something the first time the count
 looks like a leak.

 Doubling rather than warning per creation, because the script this is aimed at
 builds materials in a loop and a line per creation would bury the one that
 mattered. Nothing resets it downwards: a count that fell back under the
 threshold and warned again at the same number would say the same sentence
 forever to a script that is cycling materials correctly.

 Advised rather than raised. It is a diagnostic about a shape, not a fault —
 every one of those materials draws correctly — and a throw would break the one
 script that legitimately holds a hundred. `advice.c3` is where it goes and why
 it now reaches the script as well as the terminal.
*>
fn void MeshPass.note_material_claimed(&self)
{
	self.live_materials++;
	if (self.live_materials < self.material_warn_at) return;

	@advise(
		"three: %d live materials, and each one holds its pipeline until "
			"material.dispose() gives it back — %d distinct pipelines so far. "
			"stats().materials is the number to watch.",
		self.live_materials,
		self.pipelines.entries.len()
	);
	self.material_warn_at *= 2;
}

<*
 Resolves a material index.

 @return `The material, or null if the index names nothing — which the draw loop treats as "skip this bucket" rather than as a fault.`
*>
fn Material* MeshPass.material(&self, uint index)
{
	if (index >= self.materials.len()) return null;
	Material* material = &self.materials[index];
	// A collected slot names nothing. It answers null rather than handing back the
	// zeroed struct, which would resolve to a null pipeline and crash the draw loop
	// instead of skipping the bucket the way an unknown index does.
	if (!material.alive) return null;
	return material;
}

fn bool MeshPass.is_line_pipeline(&self, MeshPipeline* pipeline)
{
	return pipeline == self.line_pipeline || pipeline == self.line_depth_pipeline;
}

<*
 The material an agent is allowed to change, or a fault saying why not.

 The built-in materials are refused. `DEFAULT_MATERIAL` is shared by every node
 that was never given one of its own and `LINE_MATERIAL` / `LINE_MATERIAL_DEPTH`
 by debug lines, so editing any of them would reach across every node at once
 through a handle that reads like it names one thing. Every setter below goes
 through here, which keeps that rule in one place rather than in each of them.

 @return ? MATERIAL_UNKNOWN : `No such material, or one of the built-in ones, which are shared.`
*>
fn Material*? MeshPass.editable(&self, uint index)
{
	if (is_builtin_material(index)) return MATERIAL_UNKNOWN~;
	Material* material = self.material(index);
	if (material == null) return MATERIAL_UNKNOWN~;
	return material;
}

<*
 Loads a `.glb` and puts one node on screen for each mesh in it.

 A fixture loader, and the flat placement is what says so: no hierarchy and no
 handle back. Nothing on the command line reaches it — a script loads through
 `three.load`, which uploads and then answers with the object — so what is left
 is the tests, which want a file on screen in one line.
*>
fn void? MeshPass.load(&self, Gpu* gpu, String path)
{
	AssetId asset = self.assets.load(gpu, path)!;
	self.place(asset, NO_NODE);
	self.frame_camera();
}

<*
 Loads the built-in triangle — what `three` shows when given no file.

 It exists to prove the geometry path on its own: a hardcoded triangle rendering
 through a buffer device address, separate from the glTF loader, so a blank
 window after loading a `.glb` is unambiguous about which half broke.
*>
fn void? MeshPass.load_triangle(&self, Gpu* gpu)
{
	AssetId asset = self.assets.load_triangle(gpu)!;
	self.place(asset, NO_NODE);
	self.frame_camera();
}

<*
 An asset's node hierarchy, under `parent`.

 `Scene.instantiate` is where the hierarchy is built and where the reasons are
 written down; this stays as the verb `load` and `load_triangle` reach for.

 @return `The group the asset was instantiated into, or the parent it was given if the handle names nothing.`
*>
fn NodeId MeshPass.place(&self, AssetId asset, NodeId parent)
{
	NodeId group = self.scene.instantiate(asset, parent);
	return group.is_set() ? group : parent;
}

<*
 Aims the camera at everything in the scene.

 Refitted here rather than left where it was because the caller has no idea how
 big the scene's contents are — see `Camera.frame_bounds`.
*>
fn void MeshPass.frame_camera(&self)
{
	collision::Aabb3 bounds = self.scene.bounds(&self.assets);
	self.camera.frame_bounds(bounds.min, bounds.max, self.aspect);
}

fn collision::Aabb3 MeshPass.bounds(&self) => self.scene.bounds(&self.assets);

<*
 Re-derives the camera's near and far planes against what the scene actually
 holds.

 `Camera.derive_planes` on its own only knows the orbit distance, and the far
 plane it picks from that is a guess that fails silently. This is the caller that
 has a scene to measure, so it measures: the eye's distance to the far side of
 the bounding sphere is exactly how far the camera can need to see, and the
 multiple-of-distance floor stays underneath it.

 The bounding *sphere* rather than the box's furthest corner, for
 `frame_bounds`'s reason: it is orientation independent, so the answer does not
 change as the turntable turns and the far plane does not breathe during a drag.

 Costs nothing in a frame where nothing moved. `Scene.bounds` is exact rather
 than conservative — every vertex of every drawable mesh through a matrix — and a
 follow camera calls this every tick, so a followed scene would otherwise pay
 that per frame on top of the walk `MeshPass.prepare` already does for the shadow
 fit. It is cached behind `Scene.bounds_current`, and the invalidation that is
 the whole of the risk is `Scene.invalidate`.

 An empty scene answers with a unit box, whose reach is under the floor, so
 nothing special-cases it.
*>
fn void MeshPass.derive_camera_planes(&self)
{
	collision::Aabb3 bounds = self.scene.bounds(&self.assets);
	self.camera.derive_planes((self.camera.eye() - bounds.center()).length() + bounds.extent().length());
}

<*
 `view_rect` against this frame's attachment, in pixels.

 Clamped into the attachment and floored at one pixel each way. Vulkan requires a
 scissor inside the render area and rejects a zero-extent viewport, and a pane
 can legitimately be both — an area dragged shut, a tab in the middle of a split,
 a window collapsed to nothing. A one-pixel scene is a frame nobody can see,
 which is the right picture for a pane nobody can see; a validation error is not.

 `scene_rect_partial` is what `record` branches on, and it answers false for a
 rect that resolved to the whole attachment however it was written — so a host
 that sets `{ 0, 0, 1, 1 }` explicitly costs the same as one that never set it.
*>
fn void MeshPass.resolve_view_rect(&self, vk::Extent2D extent)
{
	self.scene_rect = resolved_view_rect(self.view_rect, extent);
	self.scene_rect_partial = view_rect_partial(self.scene_rect, extent);
}

fn vk::Rect2D resolved_view_rect(float[4] rect, vk::Extent2D extent) @local
{
	float width  = (float)extent.width;
	float height = (float)extent.height;

	float x = math::clamp(rect[0], 0.0f, 1.0f) * width;
	float y = math::clamp(rect[1], 0.0f, 1.0f) * height;
	// Against what is left rather than against the whole, so a rect running off
	// the right edge is trimmed rather than wrapped back to the origin.
	float w = math::clamp(rect[2], 0.0f, 1.0f) * width;
	float h = math::clamp(rect[3], 0.0f, 1.0f) * height;
	if (x + w > width) w = width - x;
	if (y + h > height) h = height - y;

	uint rx = (uint)x;
	uint ry = (uint)y;
	uint rw = w >= 1.0f ? (uint)w : 1;
	uint rh = h >= 1.0f ? (uint)h : 1;
	if (rx + rw > extent.width) rx = extent.width - rw;
	if (ry + rh > extent.height) ry = extent.height - rh;

	return { .offset = { (int)rx, (int)ry }, .extent = { .width = rw, .height = rh } };
}

fn bool view_rect_partial(vk::Rect2D rect, vk::Extent2D extent) @local =>
	rect.offset.x != 0 || rect.offset.y != 0
		|| rect.extent.width != extent.width || rect.extent.height != extent.height;

<*
 Replaces the additional views drawn beside the main camera this frame.
*>
fn void MeshPass.set_extra_views(&self, SceneView[] views)
{
	self.extra_views.clear();
	foreach (view : views) self.extra_views.push(view);
}

<*
 Every view this frame draws, the main one first: its index, pixel rect and
 view-projection.
*>
macro void MeshPass.@each_view(&self; @body(uint index, vk::Rect2D rect, Matrix4f view_projection))
{
	@body(0, self.scene_rect, self.frame_view_projection);
	foreach (i, view : self.prepared_views) @body((uint)i + 1, view.rect, view.view_projection);
}

fn float[4] rect_floats(vk::Rect2D rect) => {
	(float)rect.offset.x, (float)rect.offset.y, (float)rect.extent.width, (float)rect.extent.height
};

<*
 Resolves the extra views against the target. A multiview target draws exactly
 its own views, each over the whole of its layer: views it has no extra view for
 see through the main camera, and extra views past its count are not drawn.
*>
fn void MeshPass.prepare_extra_views(&self, vk::Extent2D extent, uint views)
{
	self.prepared_views.clear();
	if (views > 1)
	{
		float aspect = (float)extent.width / (float)extent.height;
		for (uint i = 1; i < views; i++)
		{
			Camera camera = (sz)i <= self.extra_views.len() ? self.extra_views[(sz)i - 1].camera : self.camera;
			self.prepared_views.push({
				.rect = { .extent = extent },
				.camera = camera,
				.view_projection = camera.view_projection(aspect),
			});
		}
		return;
	}
	foreach (view : self.extra_views)
	{
		vk::Rect2D rect = resolved_view_rect(view.rect, extent);
		float aspect = (float)rect.extent.width / (float)rect.extent.height;
		self.prepared_views.push({
			.rect = rect,
			.camera = view.camera,
			.view_projection = view.camera.view_projection(aspect),
		});
	}
}

<*
 Every view's view-projection, the main one first: what the sky draws a
 multiview pass with.
*>
fn Matrix4f[MAX_VIEWS] MeshPass.view_projections(&self, uint* count)
{
	Matrix4f[MAX_VIEWS] all;
	all[0] = self.frame_view_projection;
	*count = 1;
	foreach (view : self.prepared_views)
	{
		if (*count == MAX_VIEWS) break;
		all[(*count)++] = view.view_projection;
	}
	return all;
}

<*
 Builds the numeric-reference draw pipelines the first frame that asks for one.

 `area_reference` is the built-in draw path's own switch, so what it needs is
 the same four states over `mesh_def`'s reference variant. The pass itself is
 the cache key: the fitted build of the same files would answer for this one if
 the two shared it.

 A build that fails is a fault rather than a fallback to the fit: an
 `area_reference` frame that silently drew the fitted path would make the
 comparison it exists for a comparison of one picture with itself.
*>
fn void? MeshPass.ensure_reference_pipelines(&self, Gpu* gpu, Target* target)
{
	@pool()
	{
		self.reference_pipeline = self.pipelines.acquire(gpu, target, SOLID_STATE, ShaderPass.MESH_REFERENCE)!;
		self.reference_line_pipeline = self.pipelines.acquire(gpu, target, LINE_STATE, ShaderPass.MESH_REFERENCE)!;
		self.reference_line_depth_pipeline = self.pipelines.acquire(gpu, target, LINE_DEPTH_STATE, ShaderPass.MESH_REFERENCE)!;
		self.reference_alpha_pipeline = self.pipelines.acquire(gpu, target, ALPHA_STATE, ShaderPass.MESH_REFERENCE)!;
		self.reference_additive_pipeline = self.pipelines.acquire(
			gpu, target, ADDITIVE_STATE, ShaderPass.MESH_REFERENCE)!;
	};
	self.reference_ready = true;
}

<*
 Records the draws.

 @param slot : `Which frame in flight this is. Selects the instance array and the draw records to write, and must be one whose fence has already been waited on.`
*>
fn void? MeshPass.prepare(&self, Gpu* gpu, vk::CommandBuffer cmd, Target* target, uint slot, bool compute_frame_key = true)
{
	self.prepared = false;
	self.pose_content_key = KEY_SEED;
	self.morph_content_key = KEY_SEED;
	self.material_anim_content_key = KEY_SEED;
	self.soft_content_key = KEY_SEED;
	// From nothing, every frame: the fold below has to describe this frame's
	// uploads and nothing carried over from the last one.
	self.frame_key = KEY_SEED;
	self.frame_key_enabled = compute_frame_key;
	if (!self.ready) return;
	if (self.area_reference && !self.reference_ready) self.ensure_reference_pipelines(gpu, target)!;

	// Before the draw list is built, so a material whose last node died in the same
	// breath as the dispose does not have its pipeline held for one more frame than
	// it needs to be. Costs nothing unless something is pending.
	self.collect_materials(gpu);

	// Before the shadow manager, because a re-bake reads the shadow atlas as the
	// last frame left it and the packed view table has to still describe those
	// texels — see `MeshPass.update_lightmap`.
	self.update_lightmap(gpu);

	// Here rather than with the materials' variants: a scene with nothing in it
	// still draws its sky.
	self.sky_drawn = self.sky_pipeline == null ? null
		: self.pipelines.variant(gpu, target, self.sky_pipeline, 0, self.scene_tone)!;

	self.multiview = target.views > 1;
	self.resolve_view_rect(target.view_extent);
	// Each view of a multiview target covers its whole layer.
	if (self.multiview)
	{
		self.scene_rect = { .extent = target.view_extent };
		self.scene_rect_partial = false;
	}
	if (catch self.ltc.ensure(gpu))
	{
		io::eprintn("three: the area-light table could not be uploaded — area lights are integrated numerically");
	}
	self.ambient_occlusion.live = false;
	if (self.ambient_occlusion.enabled)
	{
		bool cutouts = target.views > 1 && self.scene_has_cutouts();
		if (catch self.ambient_occlusion.ensure(gpu, target.view_extent, target.views, cutouts))
		{
			io::eprintn("three: the ambient-occlusion depth buffer could not be created — ambient occlusion is off");
			self.ambient_occlusion.enabled = false;
		}
		else
		{
			self.shadows.format = self.ambient_occlusion.format;
			if (catch self.shadows.build_pipeline(gpu)) { self.ambient_occlusion.enabled = false; }
			else { self.ambient_occlusion.live = true; }
		}
	}
	float aspect = (float)self.scene_rect.extent.width / (float)self.scene_rect.extent.height;
	// Remembered for `frame_camera`, which runs between frames and so has no target
	// of its own to measure. A resize therefore reaches the next fit.
	self.aspect = aspect;
	Matrix4f view_projection = self.camera.view_projection(aspect);
	// Kept here rather than beside the frame block below, because the sky reads it
	// and the sky draws for a scene with no geometry in it — which is exactly the
	// case the `buckets.len() == 0` return further down takes.
	self.frame_view_projection = view_projection;
	self.prepare_extra_views(target.view_extent, target.views);
	if (compute_frame_key)
	{
		self.frame_key = @hash_value(self.frame_key, self.prepared_views.len());
		foreach (view : self.prepared_views)
		{
			self.frame_key = @hash_value(self.frame_key, view.rect);
			self.frame_key = @hash_value(self.frame_key, view.view_projection);
		}
	}

	// The whole of what `Scene` is told about materials, and deliberately not a
	// pointer to them. The scene graph has no view of `MeshPass.materials`, and
	// giving it one would put the render pass inside the scene graph to save a
	// loop. Draw ordering needs exactly one bit per material index — does this one
	// blend — so one bit per index is what crosses: a flat `bool[]` off the temp
	// arena, built here, read only for the length of the call.
	// 
	// Indexed by material index and exactly as long as the table, so a node naming
	// a material past the end reads as opaque — the right answer for a bucket the
	// draw loop is going to skip anyway. `alive` is asked for the same reason
	// `MeshPass.material` asks it.
	// 
	// The bones settle before the draw list is built, and the order is
	// load-bearing: `write_live_poses` reads every bone's world matrix and writes
	// each live character's slice offset back into its node, and `build_draw_list`
	// then copies that offset into the instance array. Run the other way round and
	// a live character is drawn with last frame's offset — invisible while nothing
	// is moving and a frame of lag the moment something is.
	// 
	// `update_world_matrices` runs again inside `scene.update` below and costs
	// nothing the second time: `Scene.matrices_current` turns the traversal into a
	// compare.

	self.scene.update_world_matrices();
	ulong live_address  = self.write_live_poses(gpu, slot)!;
	// Before the draw list for `write_live_poses`' reason, and it is the same
	// reason: this writes each morphing copy's slice offset back into its node, and
	// `build_draw_list` copies that into the instance a moment later.
	ulong morph_address = self.write_morph_weights(gpu, slot)!;
	self.morph_address = morph_address;
	ulong material_anim_address = self.write_material_anims(gpu, slot)!;
	self.material_anim_address = material_anim_address;

	// Before the draw list, because the draw list depends on the answer. A caster
	// the camera cannot see still throws a shadow into the frame, so a frame with a
	// shadow pass builds its list against the light's box as well as the camera's.
	// Deciding this after `scene.update` would mean a shadow map missing exactly
	// the casters that matter, and nothing anywhere saying so.
	// 
	// The fit needs the image, because the texel size and the normal offset are
	// derived from the size it was actually created at; and it needs the world
	// bounds, which `update_world_matrices` above has just made current.
	self.prepare_shadow_manager(gpu, aspect)!;
	// Before the draw list, because the draw list copies each node's tile into its
	// instance and this is what says whether the tiles mean anything this frame.
	self.refresh_lightmap();

	// Where the coalescing loop puts the copies. It writes them into this slot's
	// mapped buffer directly — `Scene.build_draw_list` used to fill a
	// `List{Instance}` that only `write_instances` read, and then copy the whole of
	// it across, which on the reference village is 635 KB a frame of bytes nothing
	// else looks at. `InstanceReserve` is the one call between the loop that knows
	// the count and the pass that owns the memory.
	InstanceTarget copies = { .pass = self, .gpu = gpu, .slot = slot };

	@pool()
	{
		bool[] transparent = alloc::new_array(tmem, bool, self.materials.len());
		// Beside it and built in the same pass, because it answers a question of the
		// same shape — something the *material* knows that the *scene* needs while
		// it is culling. See `Material.bounds`.
		float[] margins    = alloc::new_array(tmem, float, self.materials.len());
		bool[] casting     = alloc::new_array(tmem, bool, self.materials.len());
		int[] render_orders = alloc::new_array(tmem, int, self.materials.len());
		foreach (i, &material : self.materials)
		{
			transparent[i] = material.alive && material.blend != BlendMode.NONE;
			margins[i] = material.alive ? material.bounds : 0;
			casting[i] = !material.alive || self.casts_shadow(material);
			render_orders[i] = material.alive ? material.render_order : 0;
		}
		// The fit above wrote `light_view_projection`, so the box the pass will
		// rasterise into and the box the cull is against are the same box by
		// construction rather than by two agreeing derivations. When the whole-scene
		// far sun cascade (`far_live`) or local point shadows are live, every caster
		// in the scene must stay in the draw list so off-camera tiles do not bake empty.
		Matrix4f[] extra_projections = alloc::new_array(tmem, Matrix4f, (sz)self.prepared_views.len());
		foreach (i, view : self.prepared_views) extra_projections[i] = view.view_projection;
		Vec3 eye = self.camera.eye();
		self.scene.update(
			&self.assets,
			view_projection,
			transparent,
			margins,
			self.shadows.live ? &self.shadows.light_view_projection : null,
			&reserve_instances,
			&copies,
			self.point_shadows.live || self.shadows.far_live,
			extra_projections,
			casting,
			camera_eye: &eye,
			render_orders: render_orders
		);
	};
	if (self.scene.buckets.len() == 0)
	{
		// Nothing to cast and nothing to receive, so there is no pass — and saying
		// so here rather than letting `record_shadow` discover it is what keeps the
		// frame block, the draw list and the pass agreeing about one field.
		self.shadows.live = false;
		self.shadows.far_live = false;
		self.shadows.draws = 0;
		self.prepass.live = false;
		self.prepass.draws = 0;
		// The sky still draws, so the key still has to move when it or the camera
		// does — `record` says why `record_sky` is above the `prepared` guard.
		self.frame_key = @hash_value(self.frame_key, view_projection);
		self.frame_key = @hash_value(self.frame_key, self.scene.look.sky);
		self.frame_key = @hash_value(self.frame_key, self.assets.revision);
		return;
	}

	Vec3 eye = self.camera.eye();
	ulong shadow_view_address = self.write_shadow_views(gpu, slot, compute_frame_key)!;
	ulong light_address = self.write_lights(gpu, slot, compute_frame_key)!;
	self.resolve_lit_pipelines(gpu, target)!;
	bool clusters_ready = self.record_clusters(gpu, cmd, slot, light_address)!;
	FrameBlock frame = {
		.view_projection = view_projection,
		.lighting = { self.lighting.ambient, (float)self.lighting.count, (float)self.clock.time,
			self.ltc.live && !self.area_reference ? 1.0f : 0.0f },
		.world = self.lighting.world,
		.live_poses = (SkinJoint*)live_address,
		.morph_weights = (float*)morph_address,
		.light_view_projection = self.shadows.light_view_projection,
		.shadow = self.shadows.params(),
		.debug = { (float)self.debug_view, 0, 0, 0 },
		.camera = { eye.x, eye.y, eye.z, self.tone_exposure },
		.environment = self.environment_params(),
		.lights = (Light*)light_address,
		.point_shadow = { self.point_shadows.created > 0 ? 1.0f / (float)self.point_shadows.created : 0.0f,
			self.point_shadows.bias, self.point_shadows.intensity, self.point_shadows.live ? 1.0f : 0.0f },
		.inverse_view_projection = invert(view_projection),
		.ambient_occlusion = { self.ambient_occlusion.live ? self.ambient_occlusion.intensity : 0.0f,
			self.ambient_occlusion.radius, self.ambient_occlusion.bias, 0 },
		.shadow_views = (ShadowGpuView*)shadow_view_address,
		.cluster_counts = clusters_ready ? self.view_cluster_counts(slot, 0) : null,
		.cluster_indices = clusters_ready ? self.view_cluster_indices(slot, 0) : null,
		.cluster_grid = { CLUSTER_X, CLUSTER_Y, CLUSTER_Z,
			(clusters_ready && !self.cluster_bruteforce) ? CLUSTER_LIGHT_CAPACITY : 0 },
		.cluster_screen = { (float)target.view_extent.width, (float)target.view_extent.height,
			self.camera.near_plane, self.camera.far_plane },
		.view_rect = rect_floats(self.scene_rect),
		.directional_lights = self.directional_lights(),
		.material_anims = (MaterialAnim*)material_anim_address,
	};
	self.live_address = live_address;
	// Already written, unless the growth inside the callback faulted — in which
	// case the copies went into `Scene.instances` and this is the retry that both
	// uploads them and produces the fault the callback could not return.
	self.instance_address = copies.failed ? self.write_instances(gpu, slot)!
		: self.instance_buffers[slot].address;
	self.shadow_instances = (Instance*)self.instance_buffers[slot].data();

	// Sized against every bucket, including the ones that resolve to nothing. Their
	// records are stale bytes nothing points at — `build_draw_records` only
	// advances the counter for a bucket that draws — and the alternative is a count
	// that has to predict which buckets those are.
	self.reserve_draws(gpu, slot, self.scene.buckets.len())!;
	self.draw_address = self.draw_buffers[slot].address;
	self.write_tables(gpu, slot)!;

	// Outside the render pass, which is the whole reason this phase exists.
	// `vkCmdDispatch` is illegal between `vkCmdBeginRendering` and
	// `vkCmdEndRendering`, so a compute-skinned bucket has to be posed here, one
	// barrier before the first draw reads the result.
	self.skin(gpu, cmd, slot)!;
	self.resolve_preskinned_pipelines(gpu, target)!;

	// Before the records for the same reason the dispatch is: this sizes and may
	// reallocate the buffer a soft bucket's record points into, and writes the
	// offsets that say where in it each one starts.
	self.soft_address = self.write_soft_vertices(gpu, slot)!;

	// After the dispatch, not before it. A pre-skinned bucket's record points into
	// the output buffer `skin` just sized and may have just reallocated, and the
	// offsets it writes are what `FLAG_PRESKINNED` means — so a record built first
	// would name last frame's buffer.
	self.build_draw_records(slot);
	self.prepared_slot = slot;
	self.record_gpu_cull(gpu, cmd, slot)!;

	// Last, because it is the only decision here that needs the finished draw
	// list: which shape the shadow pass takes follows from how many casters are
	// static and how many are not, and neither number exists until the buckets do.
	self.plan_shadow(gpu);
	self.finalize_lightmap();
	self.plan_prepass(gpu, target);

	// After `plan_shadow`, which can turn the sun's view off for this frame.
	frame.sun = self.frame_sun();
	self.frame_address = self.write_frame_blocks(gpu, slot, &frame)!;

	// Last, so the two plans above are in it. Skipped on XR/non-cached frames that
	// never skip or reuse pixels.
	if (compute_frame_key) self.fold_frame_key(slot, &frame);

	self.prepared = true;
}

<*
 Whether this material's geometry can be spoken for by the depth prepass.

 The prepass draws with `shaders/shadow.shady` against the camera, so it can
 reproduce exactly what a bucket's *vertices* do — the model matrix, the morph
 targets and both skinning paths — and exactly one thing its *fragments* do:
 `material.alphaTest`, which the cut-out variant cuts with the same line and the
 same texel the colour pass cuts with.

 Everything else is refused, and every refusal is a fragment the prepass would
 write depth for that the colour pass would not draw — which is a hole showing
 the background rather than a saving:

 - A blended material, which writes no depth in the colour pass either.
 - A line, for `casts_shadow`'s reason: `LINE_STATE` neither tests nor writes.
 - A `vertex:` body. It moves the surface in `shaders/material.shady` and this pass does
   not run it, so the two would disagree about where the vertex is. The same
   limitation the shadow pass states.
 - A `fragment:` body containing `discard`. A body may cut its own shape and
   nothing here can know what shape that is. Read off the body's text once, where
   it arrives; a body that discards through a function of its own is not
   reachable from a script, which cannot declare one.
 - A cut-out sampled stochastically. `material.stochastic` blends three taps in
   the colour pass and the depth shader takes one, so the two cut different
   shapes out of the same leaf.
 - A cut-out with a height map. The colour pass tests the alpha at the uv the
   parallax march found, and the depth shader at the flat one.
 - A cut-out at all, when the cut-out pipeline is not built.
 - A cut-out drawn as coverage (`cuts_as_coverage`). The depth shader's cut is
   all or nothing, and the colour pass's edge reaches past it.
*>
fn bool MeshPass.prepassed(&self, Material* material)
{
	if (!self.prepass.live) return false;
	if (material.blend != BlendMode.NONE) return false;
	if (self.is_line_pipeline(material.pipeline)) return false;
	if (material.vertex.len > 0) return false;
	if (material.fragment_discards) return false;
	if (material.alpha_test > 0.0f)
	{
		if (!self.prepass.cutout_ready || material.stochastic || self.cutout_coverage) return false;
		if ((self.map_flags(material) & FLAG_HAS_HEIGHT_MAP) != 0) return false;
	}
	return true;
}

<*
 Builds the prepass pipelines this frame's buckets need, and decides whether
 there is a prepass at all.

 A scene in which nothing is prepassable — every material blended, or every one a
 body that discards — draws no depth-only pass, because the pass would be a
 rendering that records nothing and a barrier nobody needs.
*>
fn void MeshPass.plan_prepass(&self, Gpu* gpu, Target* target)
{
	self.prepass.draws = 0;
	if (!self.prepass.enabled)
	{
		self.prepass.live = false;
		return;
	}
	// A multiview target draws its prepass inside the scene's rendering: carried
	// from a rendering of its own, Quest 3 loads the depth back wrong along the
	// edge of each foveation ring, and EQUAL leaves a band of holes there.
	// A one-view MSAA target has none: its samples never leave the scene's
	// rendering, and only a multiview prepass draws inside it.
	if (!self.multiview && target.samples != SAMPLE_COUNT_1_BIT)
	{
		self.prepass.live = false;
		return;
	}
	vk::Format inside = FORMAT_UNDEFINED;
	if (self.multiview) inside = self.scene_tone == LINEAR ? POST_CHAIN_FORMAT : TARGET_COLOR_FORMAT;
	self.prepass.ensure(gpu, target.depth_format, self.scene_has_cutouts() && !self.cutout_coverage, target.foveation.exists(),
		target.view_mask(), inside, target.samples);
	if (!self.prepass.live) return;

	bool found = false;
	foreach (bucket : self.scene.buckets)
	{
		Material* material = self.material(bucket.material);
		if (material != null && self.prepassed(material)) { found = true; break; }
	}
	if (!found) self.prepass.live = false;
}

fn bool MeshPass.scene_has_cutouts(&self)
{
	foreach (bucket : self.scene.buckets)
	{
		Material* material = self.material(bucket.material);
		if (material != null && material.alpha_test > 0.0f && material.blend == BlendMode.NONE) return true;
	}
	return false;
}

<*
 Decides which of the three shapes this frame's shadow pass takes.

 Counted off the buckets rather than off a flag on the scene, because the
 question is not "did a script mark anything static" but "is there anything
 static *that casts*": a static node under a blended material contributes nothing
 to the map, and a scene of nothing but glass walls would otherwise allocate a
 second 16 MB image to hold a picture of nothing.

 `SHADOW_PLAN_FULL` is the answer to everything that goes wrong, and it is the
 renderer exactly as it was before caching existed. A scene with nothing static,
 an image that would not allocate — each lands here and the frame draws the map
 the way it always did. That is the same choice `prepare` makes about the map as
 a whole: a feature that could not be built is a frame without it, never a frame
 that does not draw.
*>
fn void MeshPass.plan_shadow(&self, Gpu* gpu)
{
	self.plan_shadow_manager(gpu);
}

<*
 One draw's row of texture-array slots, one per binding.

 The same choice `record` used to make for binding 0 — the material's own map
 wins over the mesh's — and `TextureSlots` for everything above it. A binding
 nothing filled gets the reserved white slot, so a shader never tests the row.

 A free function rather than a method because three passes write a record: the
 scene, the material bake and the lightmap bake, and only the first has a
 `MeshPass` in hand.

 @param material : `Null for a pass that shades no material — every slot is then the fallback.`
 @param mesh : `Null where there is no mesh image to fall back to.`
*>
fn uint[DRAW_TEXTURE_INDICES] texture_index_row(Assets* assets, Material* material, GpuMesh* mesh)
{
	uint fallback = assets.texture_fallback_slot();
	uint[DRAW_TEXTURE_INDICES] row;
	for (uint i = 0; i < DRAW_TEXTURE_INDICES; i++) row[i] = fallback;
	if (material == null) return row;

	int base = material.texture == NO_TEXTURE ? (mesh == null ? NO_TEXTURE : mesh.texture) : material.texture;
	if (assets.texture_alive(base)) row[0] = (uint)base;

	for (uint binding = 1; binding < DRAW_TEXTURE_INDICES; binding++)
	{
		int slot = material.textures.at(binding);
		if (assets.texture_alive(slot)) row[binding] = (uint)slot;
	}
	return row;
}

<*
 One `DrawRecord` per bucket that draws, and the index of each in
 `self.draw_indices`.

 Its own pass over the buckets rather than part of `MeshPass.record`'s loop,
 because the shadow pass reads the same records — the same geometry, the same
 instances, the same skinning — and records *before* the render pass begins. With
 the records written inside the draw loop it would have to resolve every bucket
 itself, which is the second copy of the resolution the single-loop arrangement
 was avoiding, arrived at from the other side.

 The buffer is host-visible and coherent and the frame is not submitted until
 recording ends, so writing it here is the same thing as writing it during the
 draw.

 @param slot : `The frame in flight whose draw and posed buffers these records point into.`
*>
fn void MeshPass.build_draw_records(&self, uint slot)
{
	self.draw_indices.clear();

	DrawRecord* records = (DrawRecord*)self.draw_buffers[slot].data();
	uint recorded       = 0;

	foreach (i, bucket : self.scene.buckets)
	{
		GpuMesh* mesh = self.assets.mesh(bucket.asset, bucket.mesh);
		if (mesh == null)
		{
			self.draw_indices.push(NOT_DRAWN);
			continue;
		}

		// A bucket whose material does not resolve is skipped rather than drawn with
		// the default. Falling back would put the wrong shader on screen and look
		// like a shader bug; drawing nothing looks like what it is.
		Material* material = self.material(bucket.material);
		if (material == null)
		{
			self.draw_indices.push(NOT_DRAWN);
			continue;
		}

		// The mesh's own factor, faded by the material's opacity. Multiplied rather
		// than replaced so a glTF's own alpha and a script's `opacity` compose — the
		// file said what the surface is, the script says how much of it to show.
		// 
		// Costs nothing on an opaque material: `Material.opacity` is 1 unless
		// somebody set it, and the opaque pipeline discards the alpha regardless.
		float[4] base_color = material.replace_base_color
			? (float[4]){ 1, 1, 1, mesh.base_color[3] }
			: mesh.base_color;
		base_color[3] *= material.opacity();

		// Both halves or neither. A mesh carries influences and an asset carries the
		// table they index; either one without the other is a palette read through a
		// null pointer, which is a device-lost rather than a bad picture.
		AssetId pose_id = bucket.pose_asset.is_set() ? bucket.pose_asset : bucket.asset;
		Asset* pose_owner = self.assets.slot(pose_id);
		bool skinned = mesh.has_skin && pose_owner != null && pose_owner.poses.buffer != null;

		// The two skinning paths are exclusive, and the record says which one this
		// bucket took. A pre-skinned bucket's vertices were posed before the render
		// pass began, so the vertex shader must read them and blend nothing;
		// `skin_stride` is how it finds this copy's own posed vertices inside the
		// shared output buffer.
		uint posed_offset = i < self.posed_offsets.len() ? self.posed_offsets[i] : NOT_PRESKINNED;
		bool preskinned   = skinned && posed_offset != NOT_PRESKINNED;
		if (preskinned) skinned = false;

		// The one thing here that replaces the mesh's own geometry rather than
		// adding to it. A soft bucket reads the positions and normals
		// `write_soft_vertices` produced this frame; everything else — the uvs, the
		// colours, the index buffer — is still the asset's, because a soft body
		// moves its vertices and never renumbers them.
		uint soft_offset     = i < self.soft_offsets.len() ? self.soft_offsets[i] : NOT_SOFT;
		bool soft            = soft_offset != NOT_SOFT;
		ulong soft_positions = self.soft_address + (ulong)soft_offset * Vec3::size;
		ulong soft_normals   = soft_positions + (ulong)mesh.vertex_count * Vec3::size;

		// Three ways this bucket can have nothing to displace: the mesh carries no
		// targets, the compute pass already displaced it, or nothing in the frame
		// morphs so there is no weight buffer to index. A soft bucket is the fourth
		// — its positions are this frame's deformed ones, and a blend shape authored
		// against the rest mesh displacing those is two deformations fighting over
		// one vertex.
		bool morphing = mesh.morph_targets > 0 && !preskinned && !soft && self.morph_address != 0;

		// A tangent is read when there is one and nothing has replaced the geometry it
		// belongs to: the compute pass and the soft body write positions and normals
		// only, so those two buckets keep the fragment stage's derivative frame.
		bool tangents = mesh.has_tangents && !preskinned && !soft;

		records[recorded] = {
			.positions = (Vec3*)(soft ? soft_positions : mesh.positions.address),
			.normals = (Vec3*)(soft ? soft_normals : (mesh.has_normals ? mesh.normals.address : 0)),
			.uvs = (Vec2*)(mesh.has_uvs ? mesh.uvs.address : 0),
			.lightmap_uvs = (Vec2*)(mesh.lightmap_generated ? mesh.lightmap_uvs.address : mesh.uvs.address),
			.colors = (Vec4*)(mesh.has_colors ? mesh.colors.address : 0),
			.mask_colors = (Vec4*)(mesh.has_mask_colors ? mesh.mask_colors.address : 0),
			.tangents = (Vec4*)(tangents ? mesh.tangents.address : 0),
			.joints = (uint[<4>]*)(skinned ? mesh.joints.address : 0),
			.weights = (Vec4*)(skinned ? mesh.weights.address : 0),
			.palette = (SkinJoint*)(skinned ? pose_owner.poses.address
				: 0), // Not on a soft bucket: a soft body's positions are this frame's
				// deformed ones, and displacing them by a blend shape authored against
				// the rest mesh would be two deformations fighting over one vertex.
			.morph = (MorphDelta*)(morphing ? mesh.morph.address : 0),
			.posed = (SkinnedVertex*)(preskinned ? self.posed_buffers[slot].address + (ulong)posed_offset * SkinnedVertex::size : 0),
			.base_color = base_color,
			//TODO: Use bitstruct/masking ?
			.flags = ((mesh.has_normals || soft) ? FLAG_HAS_NORMALS
				: 0) | (mesh.has_uvs ? FLAG_HAS_UVS
					: 0) | (mesh.has_colors ? FLAG_HAS_COLORS
						: 0) | (mesh.has_mask_colors ? FLAG_HAS_MASK_COLORS
							: 0) | (tangents ? FLAG_HAS_TANGENTS
						: 0) | (mesh.uv_v_down ? FLAG_UV_V_DOWN
						: 0) // What the file said that stream means: a mask the artist painted, or a
						// material replacing the mesh's base colour (e.g. a baked albedo texture),
						// so the built-in shader leaves COLOR_0 out of the albedo.
						| ((mesh.colors_are_mask || material.replace_base_color) ? FLAG_COLORS_ARE_MASK
							: 0) | (skinned ? FLAG_HAS_SKIN
							: 0) | (preskinned ? FLAG_PRESKINNED
								: 0) // Which of the built-in material's three maps this bucket has. Off the
								// material rather than off the mesh, unlike every bit above it: the image is
								// the material's and the geometry only says whether there are uvs to lay it
								// on.
								| self.map_flags(material), // The mesh's vertex count, and two readers want it for the same reason:
								// both the compute pass's output and the morph target table hold one
								// block per copy or per target, so finding block `n` means multiplying by
								// this. Zero when neither reader is running, which is most buckets.
			.skin_stride = (preskinned || morphing) ? mesh.vertex_count : 0,
			.morph_targets = morphing ? mesh.morph_targets : 0,
			.uv_transform = material.uv_transform_or_identity(),
			.surface = material.surface(),
			// Copied rather than pointed at, for the reason the record itself
			// exists: it is written once per bucket per frame from a material that
			// a script may have rewritten since the last one, and a pointer into
			// the material list would be a pointer into a list that grows.
			.uv_variant_count = material.uv_variant_count,
			.uv_variants = material.uv_variants,
			.emissive = material.emissive_value(),
			.texture_index = texture_index_row(&self.assets, material, mesh),
			.material_rows = material_rows(material.declared_uniforms),
			.relief = material.relief(),
		};

		self.draw_indices.push(recorded);
		recorded++;
	}

	if (!self.frame_key_enabled) return;

	// From `base_color` on, skipping the nine buffer addresses at the head. Six of
	// them name a mesh, which `Bucket` already says; the other three name a slice
	// of a per-frame buffer whose address alternates with the frame slot, so a key
	// that read them would differ on every second frame of a still picture. What
	// they point *at* is folded in by the writers, and which slice by
	// `posed_offsets`, `soft_offsets` and `Instance.pose`.
	usz head = (usz)((char*)&records[0].base_color - (char*)&records[0]);
	for (uint i = 0; i < recorded; i++)
	{
		self.frame_key = hash_bytes(self.frame_key, &records[i].base_color, DrawRecord::size - head);
	}
	self.frame_key = hash_bytes(
		self.frame_key,
		self.draw_indices.entries,
		(usz)(self.draw_indices.len() * uint::size)
	);
	self.frame_key = hash_bytes(
		self.frame_key,
		self.posed_offsets.entries,
		(usz)(self.posed_offsets.len() * uint::size)
	);
	self.frame_key = hash_bytes(
		self.frame_key,
		self.soft_offsets.entries,
		(usz)(self.soft_offsets.len() * uint::size)
	);
}

<*
 The pipeline a material draws with.

 In an `area_reference` frame the four built-in pipelines are answered with
 their numeric-reference twins; everything else - a script's own module - is
 unchanged. A twin exists only once a frame has asked for one, which is why a
 missing one falls back rather than faulting: the flag can only be read after
 `prepare` built them.

 @param material : "A live material's index"
 @param rigid : "The bucket's mesh has no skin and no morph targets, so it draws without the vertex pose"
 @param preskinned : "The bucket was compute-skinned this frame, so it draws without vertex skinning"
 @require material < self.materials.len() : "No such material"
*>
fn MeshPipeline* MeshPass.draw_pipeline(&self, uint material, bool rigid = false, bool preskinned = false)
{
	MeshPipeline* pipeline = self.materials[material].pipeline;
	if (!self.area_reference || !self.reference_ready)
	{
		if (material < self.lit_pipelines.len())
		{
			LitPipeline* resolved = &self.lit_pipelines[material];
			if (resolved.lit != null)
			{
				if (rigid) return resolved.rigid;
				if (preskinned && resolved.preskinned != null) return resolved.preskinned;
				return resolved.lit;
			}
		}
		return pipeline;
	}
	if (pipeline == self.pipeline) return self.reference_pipeline;
	if (pipeline == self.line_pipeline) return self.reference_line_pipeline;
	if (pipeline == self.line_depth_pipeline) return self.reference_line_depth_pipeline;
	if (pipeline == self.alpha_pipeline) return self.reference_alpha_pipeline;
	if (pipeline == self.additive_pipeline) return self.reference_additive_pipeline;
	return pipeline;
}

<*
 The draw commands, recorded inside the render pass.

 Everything this needs was resolved by `prepare` a moment ago and is on `self`.

 @param cmd : `A command buffer inside a render pass, on a frame prepare has run for.`
*>
fn void MeshPass.record(&self, vk::CommandBuffer cmd)
{
	self.drawn_calls = 0;
	self.drawn_instances = 0;
	self.drawn_triangles = 0;
	// Every view in one go: the pipelines carry the target's view mask, and each
	// view's shaders read its own frame block, which follows the main one.
	if (self.multiview)
	{
		// The prepass first, in this same rendering, so the draws below test
		// EQUAL against depth that never left the tile. Every view with one set
		// of draws; each takes its camera from its own block.
		self.prepass.draws = 0;
		if (self.prepared && self.prepass.live)
		{
			vk::Pipeline bound = (vk::Pipeline)null;
			self.prepass.draws = self.record_prepass_draws(cmd, self.frame_view_projection, &bound, view_cameras: true);
		}
		uint count;
		Matrix4f[MAX_VIEWS] skies = self.view_projections(&count);
		self.record_view(cmd, self.scene_rect, skies[:count], self.frame_address, true);
		return;
	}
	self.record_view(cmd, self.scene_rect, { self.frame_view_projection }, self.frame_address, true);
	foreach (view : self.prepared_views)
	{
		self.record_view(cmd, view.rect, { view.view_projection }, view.frame_address, true);
	}
}

<*
 The dynamic state one recording last sent, so a draw that changes none of it
 sends nothing.

 Worth keeping because of how a tiler runs a rendering: the commands are replayed
 once per bin, and a Quest eye pair is 18 bins, so a repeated set costs 18 times
 over rather than once. The bench (`examples/vr_bench.js`) measured about 25 µs
 of GPU per draw before this and the frame images were pushed per draw too.

 Starts unknown, so the first draw of a recording always sets everything: a
 recording cannot know what the one before it left.
*>
struct DrawState
{
	vk::CullModeFlags cull;
	vk::CompareOp compare;
	bool depth_write;
	bool cull_known;
	bool depth_known;
	vk::Buffer index_buffer;
	vk::IndexType index_type;
}

fn void DrawState.cull_mode(&self, vk::CommandBuffer cmd, vk::CullModeFlags cull)
{
	if (self.cull_known && self.cull == cull) return;
	vk::cmdSetCullMode(cmd, cull);
	self.cull = cull;
	self.cull_known = true;
}

fn void DrawState.depth(&self, vk::CommandBuffer cmd, bool write, vk::CompareOp compare)
{
	if (self.depth_known && self.depth_write == write && self.compare == compare) return;
	vk::cmdSetDepthWriteEnable(cmd, write ? vk::TRUE : vk::FALSE);
	vk::cmdSetDepthCompareOp(cmd, compare);
	self.depth_write = write;
	self.compare = compare;
	self.depth_known = true;
}

fn void DrawState.index_raw(&self, vk::CommandBuffer cmd, vk::Buffer buffer, vk::IndexType type)
{
	if (self.index_buffer == buffer && self.index_type == type) return;
	vk::cmdBindIndexBuffer(cmd, buffer, 0, type);
	self.index_buffer = buffer;
	self.index_type = type;
}

fn void DrawState.index(&self, vk::CommandBuffer cmd, GpuMesh* mesh)
{
	self.index_raw(cmd, mesh.indices.buffer, mesh.index_type());
}

<*
 Pushes the images the *frame* owns, for whichever of them this pipeline's
 shader kept: shadow maps, the sky, AO, the LTC table and the lightmap. They are
 the same for every draw in the frame, so the colour pass pushes them once per
 pipeline bind. A material's own maps are not here: they are slots of the
 device-wide texture array, written into each bucket's record by
 `texture_indices_of` and reached in the shader through `map_at`.
*>
fn void MeshPass.push_frame_images(&self, vk::CommandBuffer cmd, MeshPipeline* pipeline)
{
	SampledBindings samplers;
	vk::DescriptorImageInfo white = self.assets.texture_at(NO_TEXTURE).descriptor();
	bool shadowed = self.shadows.live || self.point_shadows.live;
	ShadowAtlas* atlas = &self.shadow_manager.atlas;
	vk::DescriptorImageInfo shadow = shadowed ? atlas.descriptor(self.shadow_manager.sample_static) : white;
	// The white 1x1 when there is no shadow pass, which is not a fallback but
	// the correct value: a depth of 1 is the far plane, nothing is in front of
	// anything, and `shadow_factor` comes out lit. So shadows on and shadows off
	// are the same pipeline and the same descriptor layout, differing by which
	// image is in one slot.
	samplers.add_if(pipeline, FrameBinding.SHADOW, shadow);
	// The sky when the scene has one and the white 1x1 when it does not. What
	// stops that white from putting a mirror finish on everything is
	// `FrameBlock.environment.x`, which is zero in a frame with no environment —
	// so shading with a sky and shading without one are one pipeline and one layout.
	int sky = self.scene != null ? self.scene.look.sky.environment : NO_TEXTURE;
	samplers.add_if(pipeline, FrameBinding.ENVIRONMENT, self.assets.texture_at(sky).descriptor());
	samplers.add_if(pipeline, FrameBinding.POINT_SHADOW, white);
	samplers.add_if(pipeline, FrameBinding.AMBIENT_OCCLUSION,
		self.ambient_occlusion.live ? self.ambient_occlusion.descriptor() : self.assets.white_layers_descriptor());
	samplers.add_if(pipeline, FrameBinding.SHADOW_ATLAS, shadow);
	samplers.add_if(pipeline, FrameBinding.SHADOW_ATLAS_COMPARE,
		atlas.compare_descriptor(self.shadow_manager.sample_static, shadowed));
	samplers.add_if(pipeline, FrameBinding.SHADOW_ATLAS_STATIC_COMPARE, atlas.compare_descriptor(true, shadowed));
	samplers.add_if(pipeline, FrameBinding.LTC_LUT, self.ltc.live ? self.ltc.descriptor() : white);
	// The shared white image until a bake has run, and unread then: a copy
	// with no tile carries a zero size, which the vertex stage turns into the
	// flag that stops the fragment stage sampling at all.
	samplers.add_if(pipeline, FrameBinding.LIGHTMAP, self.lightmap.live ? self.lightmap.descriptor() : white);
	samplers.push(cmd, pipeline);
}

<*
 @param skies : "The view-projection of each view the draws reach: one, or every eye of a multiview pass"
*>
fn void MeshPass.record_view(&self, vk::CommandBuffer cmd, vk::Rect2D rect,
	Matrix4f[] skies, ulong frame_address, bool use_prepass)
{
	// Before the sky, so the background lands in the pane too — a sky drawn over
	// the whole window behind an interface that only opens a hole for the pane
	// would show through every gap the interface has.
	// 
	// Only when it is a pane. `begin_render` has already set the full viewport, so
	// the ordinary full-target frame records nothing extra here and is unchanged.
	set_viewport_rect(cmd, rect, true);
	if (use_prepass && self.cache_partial) vk::cmdSetScissor(cmd, 0, 1, (vk::Rect2D[]) { self.cache_rect });

	// Drawn after opaque buckets (so Early-Z skips covered pixels) and before the
	// first blended or no-depth-write bucket (so glass and lines composite over it).
	// Still drawn when `!self.prepared` for an empty scene with a sky.
	bool sky_pending = self.has_sky_background();
	if (!self.prepared)
	{
		if (sky_pending) self.record_sky(cmd, skies);
		return;
	}

	ulong instance_address = self.instance_address;
	ulong draw_address     = self.draw_address;

	// Bound per bucket, because a bucket is `(asset, mesh, material)` and the
	// material chooses the pipeline. `build_draw_list` sorts material-major
	// precisely so this stays one bind per material rather than one per bucket —
	// `bound` is what turns that ordering into skipped calls.
	vk::Pipeline bound = (vk::Pipeline)null;
	DrawState state;

	foreach (i, bucket : self.scene.buckets)
	{
		// The one skip, and `build_draw_records` already made the decision. A bucket
		// with no mesh or no material got `NOT_DRAWN` there rather than being
		// skipped again here, so the two passes over the buckets cannot disagree
		// about which ones draw.
		uint at = i < self.draw_indices.len() ? self.draw_indices[i] : NOT_DRAWN;
		if (at == NOT_DRAWN) continue;
		// `visible`, not `count` — the tail of a bucket is the copies only the light
		// can see, and drawing them here would put geometry on screen the camera
		// frustum rejected. `Bucket.visible` has why they are a prefix.
		// 
		// Here rather than at the draw call, so a bucket the camera cannot see at
		// all costs nothing instead of a pipeline bind, a cull mode, a descriptor
		// collect and a push. With a shadow pass on, a caster behind the camera is
		// the ordinary case.
		if (bucket.visible == 0) continue;

		GpuMesh* mesh      = self.assets.mesh(bucket.asset, bucket.mesh);
		Material* material = self.material(bucket.material);
		if (mesh == null || material == null) continue;
		// Nothing for `pose_vertex` to do: no skin to blend and no target to morph by.
		bool rigid = !mesh.has_skin && mesh.morph_targets == 0;
		bool preskinned = !rigid && i < self.posed_offsets.len() && self.posed_offsets[i] != NOT_PRESKINNED;
		MeshPipeline* pipeline = self.draw_pipeline(bucket.material, rigid, preskinned);

		if (sky_pending && (material.blend != BlendMode.NONE || !pipeline.state.depth_write))
		{
			self.record_sky(cmd, skies);
			sky_pending = false;
			bound = (vk::Pipeline)null;
			state = {};
		}

		if (pipeline.handle != bound)
		{
			vk::cmdBindPipeline(cmd, PIPELINE_BIND_POINT_GRAPHICS, pipeline.handle);
			// Beside the pipeline bind, because set 0 differs per shader and a set
			// binding survives only while the layouts stay compatible up to its own
			// number. A no-op on a device without the table.
			self.assets.bind_texture_table(cmd, pipeline.layout);
			// Once per pipeline, not once per draw: these are the frame's own
			// images, the same for every draw the pipeline makes, and a push set
			// stays bound until the next one. A material's maps are not among them;
			// they are slots of the texture table, named by each bucket's record.
			self.push_frame_images(cmd, pipeline);
			bound = pipeline.handle;
		}

		// Dynamic, so `material.side` costs a command rather than a pipeline — see
		// `PipelineState`. Sent only when it changes: the draw list is
		// material-major, so most buckets repeat the last bucket's values.
		state.cull_mode(cmd, material.cull);

		// The depth prepass already wrote this bucket's depth, so the fragment
		// shader runs on the one layer that survived it and writes nothing back.
		// Everything else keeps the state its pipeline was built with.
		bool prepassed = use_prepass && self.prepassed(material);
		state.depth(cmd, !prepassed && pipeline.state.depth_write, prepassed ? COMPARE_OP_EQUAL : COMPARE_OP_LESS_OR_EQUAL);

		BucketCull bc = (self.gpu_cull.active && i < self.gpu_cull.buckets.len())
			? self.gpu_cull.buckets[i] : (BucketCull) { };
		ulong inst_addr = bc.kind == INSTANCES
			? bc.instance_address
			: self.instance_address + (ulong)bucket.first * Instance::size;

		// Offset on the CPU rather than passed as a base index: the shader reads
		// instance zero of its own slice, and `push.draw[0]` is always this
		// bucket's record whatever else is in the buffer.
		MeshPush push = {
			.frame = (FrameBlock*)frame_address,
			.instances = (Instance*)inst_addr,
			.draw = (DrawRecord*)(draw_address + (ulong)at * DrawRecord::size),
		};
		ulong table = material.table.len > 0 ? self.table_address + (ulong)material.table_offset : 0;
		push_mesh_constants(cmd, pipeline, push, material, table);

		// Index binding is independent of vertex bindings, which is why the pass can
		// have an index buffer and no vertex input state at all.
		if (bc.kind == CLUSTERS)
		{
			uint cslot = self.prepared_slot;
			state.index_raw(cmd, self.gpu_cull.index_buffers[cslot].buffer, INDEX_TYPE_UINT32);
			vk::cmdDrawIndexedIndirect(cmd, self.gpu_cull.indirect_buffers[cslot].buffer,
				(ulong)bc.indirect_index * vk::DrawIndexedIndirectCommand::size, bc.indirect_count,
				(uint)vk::DrawIndexedIndirectCommand::size);
		}
		else if (bc.kind == INSTANCES)
		{
			uint cslot = self.prepared_slot;
			state.index(cmd, mesh);
			vk::cmdDrawIndexedIndirect(cmd, self.gpu_cull.indirect_buffers[cslot].buffer,
				(ulong)bc.indirect_index * vk::DrawIndexedIndirectCommand::size, bc.indirect_count,
				(uint)vk::DrawIndexedIndirectCommand::size);
		}
		else
		{
			state.index(cmd, mesh);
			vk::cmdDrawIndexed(cmd, mesh.index_count, bucket.visible, 0, 0, 0);
		}
		self.drawn_calls++;
		self.drawn_instances += bucket.visible;
		self.drawn_triangles += (ulong)mesh.index_count / 3 * bucket.visible;
	}
	if (sky_pending) self.record_sky(cmd, skies);
}

<*
 Whether this material's geometry is written into the shadow map.

 Two refusals, and both are about a pipeline rather than about the surface:

 - A blended material casts nothing. A shadow map holds one depth per texel, so a
 half-transparent surface can only be recorded as fully opaque or not at all —
 and glass that throws a solid black shadow is a worse answer than glass that
 throws none. The same reason `ALPHA_STATE` writes no depth in the main pass.
 - A line casts nothing. `LINE_STATE` has no depth test and no depth write
 precisely so a debug helper is never hidden by the scene it was drawn to
 explain; a helper that cast a shadow onto that scene would be the same mistake
 from the other side. Asked by pipeline rather than by material index, because
 `PipelineCache.acquire` hands the same pointer back for the same source and
 state — so this covers any material drawn as lines.

 And one the script asked for: `material.castShadow = false`, for grass and other
 cover too small and too many to be worth a place in the map.

 A **cut-out** material is neither of those and does cast. `material.alphaTest`
 is opaque — it keeps the depth test and the depth write and simply has holes in
 it — so it is exactly the case a shadow map can record, and `record_casters`
 sends it to a second pipeline that discards below the threshold. That is the
 whole of why `alphaTest` is the property foliage wants and `opacity` is not.

 What is deliberately *not* here is a per-node `castShadow`: a third per-copy
 channel splits buckets, which is the trade the whole renderer exists to refuse.
*>
fn bool MeshPass.casts_shadow(&self, Material* material)
{
	if (material.cast_shadow_off) return false;
	if (material.blend != BlendMode.NONE) return false;
	if (self.is_line_pipeline(material.pipeline)) return false;
	return true;
}

<*
 The shadow map's draws — the frame's first pass, and the one that writes no
 colour.

 Between `prepare` and `begin_render`, the same window the compute skinning
 dispatch uses and for a related reason: this begins and ends a rendering of its
 own, and `vkCmdBeginRendering` cannot nest.

 It needs nothing `prepare` did not already resolve. The instance array, the draw
 records and the posed vertices are the *same buffers the main pass reads*, which
 is what makes a character's shadow the shadow of the pose it is actually in —
 and for a compute-skinned character it is where the blend having happened once,
 in a dispatch, finally pays: both passes read the result.

 Records nothing at all — no barrier, no clear, no transition — in a frame with
 no shadow pass.

 @param cmd : `A command buffer outside any rendering, on a frame prepare has run for.`
*>
fn void MeshPass.record_shadow(&self, vk::CommandBuffer cmd)
{
	self.record_shadow_manager(cmd);
}

fn void MeshPass.record_ambient_occlusion(&self, vk::CommandBuffer cmd)
{
	if (!self.prepared || !self.ambient_occlusion.live) return;
	AmbientOcclusion* ao = &self.ambient_occlusion;
	ao.begin(cmd);
	if (self.multiview)
	{
		// Both eyes' depth in one pass; each view takes its camera from its block.
		ao.depth_view(cmd, self.scene_rect);
		MeshPipeline* cutout = ao.eyes_cutout_pipeline.handle != null ? &ao.eyes_cutout_pipeline : null;
		MeshPipeline* cutout_rigid = ao.eyes_rigid_cutout_pipeline.handle != null
			? &ao.eyes_rigid_cutout_pipeline : null;
		self.record_casters(cmd, CASTERS_VISIBLE, plain: &ao.eyes_pipeline, cutout: cutout,
			plain_rigid: &ao.eyes_rigid_pipeline, cutout_rigid: cutout_rigid, view_cameras: true);
		ao.end(cmd);
		// Then each eye's layer on its own, followed by the separable blur.
		self.@each_view(; uint index, vk::Rect2D rect, Matrix4f view_projection)
		{
			ao.begin_result(cmd, index);
			ao.draw_view(cmd, rect, view_projection);
			ao.end_result(cmd);
		};
		ao.transition_blur(cmd, AoBlurAxis.HORIZONTAL);
		self.@each_view(; uint index, vk::Rect2D rect, Matrix4f view_projection)
		{
			ao.begin_blur(cmd, index, AoBlurAxis.HORIZONTAL);
			ao.draw_blur_view(cmd, rect, view_projection, AoBlurAxis.HORIZONTAL);
			ao.end_result(cmd);
		};
		ao.transition_blur(cmd, AoBlurAxis.VERTICAL);
		self.@each_view(; uint index, vk::Rect2D rect, Matrix4f view_projection)
		{
			ao.begin_blur(cmd, index, AoBlurAxis.VERTICAL);
			ao.draw_blur_view(cmd, rect, view_projection, AoBlurAxis.VERTICAL);
			ao.end_result(cmd);
		};
		ao.finish(cmd);
		return;
	}
	self.@each_view(; uint index, vk::Rect2D rect, Matrix4f view_projection)
	{
		ao.depth_view(cmd, rect);
		self.record_casters(cmd, CASTERS_VISIBLE, view_projection);
	};
	ao.end(cmd);
	ao.begin_result(cmd, 0);
	self.@each_view(; uint index, vk::Rect2D rect, Matrix4f view_projection)
	{
		ao.draw_view(cmd, rect, view_projection);
	};
	ao.end_result(cmd);
	ao.transition_blur(cmd, AoBlurAxis.HORIZONTAL);
	ao.begin_blur(cmd, 0, AoBlurAxis.HORIZONTAL);
	self.@each_view(; uint index, vk::Rect2D rect, Matrix4f view_projection)
	{
		ao.draw_blur_view(cmd, rect, view_projection, AoBlurAxis.HORIZONTAL);
	};
	ao.end_result(cmd);
	ao.transition_blur(cmd, AoBlurAxis.VERTICAL);
	ao.begin_blur(cmd, 0, AoBlurAxis.VERTICAL);
	self.@each_view(; uint index, vk::Rect2D rect, Matrix4f view_projection)
	{
		ao.draw_blur_view(cmd, rect, view_projection, AoBlurAxis.VERTICAL);
	};
	ao.end_result(cmd);
	ao.finish(cmd);
}

<*
 The depth prepass — the opaque and cut-out buckets drawn depth-only, into the
 target's own depth attachment, before the scene pass begins.

 Its own rendering, opened and closed here, for `record_shadow`'s reason and one
 more: the pipeline statistics query brackets the scene rendering, so a prepass
 inside it would count its own cut-out fragments in `stats().fragmentsShaded` and
 the number would stop meaning "how many times the scene pass shaded a pixel".

 `bucket.visible` and not `bucket.count`, and `material.cull` per bucket: this
 must draw the same triangles the scene pass draws and no others.

 @return `Whether anything was recorded — which is what tells the caller to keep the depth attachment rather than clear it.`
*>
fn bool MeshPass.record_depth_prepass(&self, vk::CommandBuffer cmd, Target* target,
	bool cached = false, bool sampled = false)
{
	// A multiview target's prepass is drawn by `record`, inside the scene's rendering.
	if (!self.prepared || !self.prepass.live || self.multiview) return false;

	if (cached) { target.begin_cached_depth(cmd, self.cache_rect, sampled); }
	else { target.begin_depth(cmd); }

	vk::Pipeline bound = (vk::Pipeline)null;
	uint recorded = 0;
	self.@each_view(; uint index, vk::Rect2D rect, Matrix4f view_projection)
	{
		if (self.scene_rect_partial || index > 0) set_viewport_rect(cmd, rect, true);
		if (cached) vk::cmdSetScissor(cmd, 0, 1, (vk::Rect2D[]) { self.cache_rect });
		recorded += self.record_prepass_draws(cmd, view_projection, &bound);
	};

	vk::cmdEndRendering(cmd);
	self.prepass.draws = recorded;
	return true;
}

<*
 One view's prepass draws, or every view's when `view_cameras` is set.

 @param [&inout] bound : "The pipeline bound last, so a run of one material binds once"
 @return "How many draws were recorded"
*>
fn uint MeshPass.record_prepass_draws(&self, vk::CommandBuffer cmd, Matrix4f view_projection, vk::Pipeline* bound,
	bool view_cameras = false)
{
	uint recorded = 0;
	DrawState state;
	foreach (i, bucket : self.scene.buckets)
	{
		uint at = i < self.draw_indices.len() ? self.draw_indices[i] : NOT_DRAWN;
		if (at == NOT_DRAWN || bucket.visible == 0) continue;

		GpuMesh* mesh      = self.assets.mesh(bucket.asset, bucket.mesh);
		Material* material = self.material(bucket.material);
		if (mesh == null || material == null) continue;
		if (!self.prepassed(material)) continue;

		bool rigid             = !mesh.has_skin && mesh.morph_targets == 0;
		bool cutout            = material.alpha_test > 0.0f;
		MeshPipeline* pipeline = cutout
			? (rigid ? &self.prepass.rigid_cutout_pipeline : &self.prepass.cutout_pipeline)
			: (rigid ? &self.prepass.rigid_pipeline : &self.prepass.pipeline);

		if (pipeline.handle != *bound)
		{
			vk::cmdBindPipeline(cmd, PIPELINE_BIND_POINT_GRAPHICS, pipeline.handle);
			// Beside the pipeline bind, because set 0 differs per shader and a set
			// binding survives only while the layouts stay compatible up to its own
			// number. A no-op on a device without the table.
			self.assets.bind_texture_table(cmd, pipeline.layout);
			*bound = pipeline.handle;
		}
		state.cull_mode(cmd, material.cull);

		BucketCull bc = (self.gpu_cull.active && i < self.gpu_cull.buckets.len())
			? self.gpu_cull.buckets[i] : (BucketCull) { };
		if (bc.kind != NONE)
		{
			uint cslot = self.prepared_slot;
			ulong inst_addr = bc.kind == INSTANCES
				? bc.instance_address
				: self.instance_address + (ulong)bucket.first * Instance::size;
			ShadowPush push = {
				.frame = (FrameBlock*)self.frame_address,
				.instances = (Instance*)inst_addr,
				.draw = (DrawRecord*)(self.draw_address + (ulong)at * DrawRecord::size),
				.view_cameras = view_cameras ? 1 : 0,
				.projection = view_projection,
			};
			vk::cmdPushConstants(cmd, pipeline.layout, pipeline.shader.stages, 0, pipeline.shader.push_size, &push);
			if (bc.kind == CLUSTERS)
			{
				state.index_raw(cmd, self.gpu_cull.index_buffers[cslot].buffer, INDEX_TYPE_UINT32);
			}
			else
			{
				state.index(cmd, mesh);
			}
			vk::cmdDrawIndexedIndirect(cmd, self.gpu_cull.indirect_buffers[cslot].buffer,
				(ulong)bc.indirect_index * vk::DrawIndexedIndirectCommand::size, bc.indirect_count,
				(uint)vk::DrawIndexedIndirectCommand::size);
			recorded++;
		}
		else
		{
			recorded += self.draw_casters(cmd, pipeline, mesh, bucket, at, 0, bucket.visible, view_projection,
				view_cameras: view_cameras, state: &state);
		}
	}
	return recorded;
}

fn uint point_hash(uint hash, uint value) @local @inline => (hash ^ value) * 16777619;

// Everything that can change a cached point depth without moving a static node.
fn uint MeshPass.point_shadow_signature(&self)
{
	uint hash = point_hash(2166136261, self.scene.id);
	uint node_states = 0;
	uint node_count = 0;
	foreach (&node : self.scene.nodes)
	{
		if (!node.static_caster || !node.world_visible) continue;
		Material* material = self.material(node.material);
		GpuMesh* mesh = self.assets.mesh(node.asset, node.mesh);
		if (material == null || mesh == null || !self.casts_shadow(material)) continue;
		uint state = point_hash(2166136261u, node.material);
		state = point_hash(state, bitcast(material.alpha_test, uint));
		state = point_hash(state, bitcast(material.texture, uint));
		state = point_hash(state, bitcast(mesh.texture, uint));
		for (uint k = 0; k < 4; k++)
		{
			state = point_hash(state, bitcast(material.uv_transform[k], uint));
			state = point_hash(state, bitcast(mesh.base_color[k], uint));
		}
		state = point_hash(state, material.uv_variant_count);
		for (uint row = 0; row < material.uv_variant_count; row++)
		{
			state = point_hash(state, bitcast(material.uv_variants[row].offset_u, uint));
			state = point_hash(state, bitcast(material.uv_variants[row].offset_v, uint));
			state = point_hash(state, bitcast(material.uv_variants[row].turns, uint));
			state = point_hash(state, bitcast(material.uv_variants[row].flip, uint));
		}
		for (uint k = 0; k < 4; k++) state = point_hash(state, bitcast(node.color[k], uint));
		state = point_hash(state, node.variant);
		node_states += state;
		node_count++;
	}
	hash = point_hash(hash, node_states);
	hash = point_hash(hash, node_count);
	return hash;
}

fn bool MeshPass.shadow_range_big_enough(&self, GpuMesh* mesh, Bucket bucket, uint offset, uint count,
	float min_radius)
{
	if (count == 0) return false;
	if (min_radius <= 0.0f) return true;
	float local_r = mesh.bounding_sphere[3];
	if (local_r <= 0.0f) local_r = mesh.bounds.extent().length();
	if (local_r <= 0.0f) return true;
	float min_scale = min_radius / local_r;
	float min_scale_sq = min_scale * min_scale;
	for (uint n = 0; n < count; n++)
	{
		Instance* copy = &self.shadow_instances[bucket.first + offset + n];
		float sx2 = copy.model.m[0] * copy.model.m[0] + copy.model.m[1] * copy.model.m[1] + copy.model.m[2] * copy.model.m[2];
		float sy2 = copy.model.m[4] * copy.model.m[4] + copy.model.m[5] * copy.model.m[5] + copy.model.m[6] * copy.model.m[6];
		float sz2 = copy.model.m[8] * copy.model.m[8] + copy.model.m[9] * copy.model.m[9] + copy.model.m[10] * copy.model.m[10];
		if (math::max(sx2, math::max(sy2, sz2)) >= min_scale_sq) return true;
	}
	return false;
}

<*
 Draws one half of the casters, or both, into whatever depth attachment is open.

 @param which : `CASTERS_ALL, CASTERS_STATIC or CASTERS_DYNAMIC — see Bucket.static_first for the layout these select out of each bucket.`
 @param plain : "The pipeline to draw with instead of the shadow map's, or null"
 @param cutout : "The same for alpha-tested casters"
 @param view_cameras : "Each view draws with its own frame block's camera rather than projection"
 @param cull_frustum : "Cull caster ranges against the projection frustum"
 @param min_caster_world : "Minimum world bounding radius for rigid casters (0 disables)"
 @return `How many draw calls were recorded, which is what stats() reports.`
*>
fn uint MeshPass.record_casters(&self, vk::CommandBuffer cmd, uint which,
	Matrix4f projection = self.shadows.light_view_projection, Light* point = null, uint point_face = 0,
	MeshPipeline* plain = null, MeshPipeline* cutout = null,
	MeshPipeline* plain_rigid = null, MeshPipeline* cutout_rigid = null, bool view_cameras = false,
	bool cull_frustum = false, float min_caster_world = 0.0f)
{
	vk::Pipeline bound = (vk::Pipeline)null;
	DrawState state;
	uint recorded = 0;
	bool test_frustum = point != null || cull_frustum;
	Frustum shadow_frustum;
	if (test_frustum)
	{
		shadow_frustum = frustum_of(point != null ? point_shadow_matrix(*point, point_face) : projection);
	}

	foreach (i, bucket : self.scene.buckets)
	{
		uint at = i < self.draw_indices.len() ? self.draw_indices[i] : NOT_DRAWN;
		if (at == NOT_DRAWN) continue;

		GpuMesh* mesh      = self.assets.mesh(bucket.asset, bucket.mesh);
		Material* material = self.material(bucket.material);
		if (mesh == null || material == null) continue;
		if (!self.casts_shadow(material)) continue;
		if (which == CASTERS_VISIBLE && material.vertex.len > 0) continue;

		bool rigid = !mesh.has_skin && mesh.morph_targets == 0;
		bool preskinned = !rigid && i < self.posed_offsets.len() && self.posed_offsets[i] != NOT_PRESKINNED;
		bool size_check = min_caster_world > 0.0f && rigid && material.vertex.len == 0 && bucket.node == NO_NODE;
		MeshPipeline* solid = plain != null
			? (rigid && plain_rigid != null ? plain_rigid : plain)
			: (rigid ? &self.shadows.rigid_pipeline
				: (preskinned ? &self.shadows.preskinned_pipeline : &self.shadows.pipeline));
		MeshPipeline* cut = plain != null
			? (rigid && cutout_rigid != null ? cutout_rigid : cutout)
			: (self.shadows.cutout_ready
				? (rigid ? &self.shadows.rigid_cutout_pipeline
					: (preskinned ? &self.shadows.preskinned_cutout_pipeline : &self.shadows.cutout_pipeline)) : null);
		MeshPipeline* pipeline = cut != null && material.alpha_test > 0.0f ? cut : solid;

		if (pipeline.handle != bound)
		{
			vk::cmdBindPipeline(cmd, PIPELINE_BIND_POINT_GRAPHICS, pipeline.handle);
			self.assets.bind_texture_table(cmd, pipeline.layout);
			bound = pipeline.handle;
		}
		if (plain == null) state.cull_mode(cmd, material.cull);

		uint tail_at = bucket.static_first + bucket.static_count;
		switch (which)
		{
			case CASTERS_VISIBLE:
				recorded += self.draw_casters(cmd, pipeline, mesh, bucket, at, 0, bucket.visible, projection,
					view_cameras: view_cameras, state: &state);
			case CASTERS_ALL:
				if ((!size_check || self.shadow_range_big_enough(mesh, bucket, 0, bucket.count, min_caster_world))
					&& (!test_frustum || self.shadow_range_reaches(mesh, material, bucket, 0, bucket.count,
						&shadow_frustum, point)))
				{
					recorded += self.draw_casters(cmd, pipeline, mesh, bucket, at, 0, bucket.count, projection, state: &state);
				}
			case CASTERS_STATIC:
				if ((!size_check || self.shadow_range_big_enough(mesh, bucket, bucket.static_first, bucket.static_count,
						min_caster_world))
					&& (!test_frustum || self.shadow_range_reaches(mesh, material, bucket,
						bucket.static_first, bucket.static_count, &shadow_frustum, point)))
				{
					recorded += self.draw_casters(
						cmd, pipeline, mesh, bucket, at, bucket.static_first, bucket.static_count, projection, state: &state
					);
				}
			case CASTERS_DYNAMIC:
				if (bucket.static_count == 0)
				{
					if ((!size_check || self.shadow_range_big_enough(mesh, bucket, 0, bucket.count, min_caster_world))
						&& (!test_frustum || self.shadow_range_reaches(mesh, material, bucket, 0, bucket.count,
							&shadow_frustum, point)))
					{
						recorded += self.draw_casters(cmd, pipeline, mesh, bucket, at, 0, bucket.count, projection, state: &state);
					}
				}
				else
				{
					if ((!size_check || self.shadow_range_big_enough(mesh, bucket, 0, bucket.static_first, min_caster_world))
						&& (!test_frustum || self.shadow_range_reaches(mesh, material, bucket, 0, bucket.static_first,
							&shadow_frustum, point)))
					{
						recorded += self.draw_casters(cmd, pipeline, mesh, bucket, at, 0, bucket.static_first, projection, state: &state);
					}
					if ((!size_check || self.shadow_range_big_enough(mesh, bucket, tail_at, bucket.count - tail_at,
							min_caster_world))
						&& (!test_frustum || self.shadow_range_reaches(mesh, material, bucket, tail_at,
							bucket.count - tail_at, &shadow_frustum, point)))
					{
						recorded += self.draw_casters(cmd, pipeline, mesh, bucket, at, tail_at, bucket.count - tail_at, projection, state: &state);
					}
				}
			default:
				break;
		}
	}

	return recorded;
}

<*
 One range of one bucket's copies, pushed and drawn.

 @param pipeline : `Which of the shadow map's two this bucket draws with — see record_casters. Its layout is what the push goes against, and the cut-out one's declares a sampler.`
 @param offset : `Where in the bucket the run starts, counted from Bucket.first.`
 @return `1 if anything was drawn, 0 for an empty run — which is what makes the caller's sum a draw-call count.`
*>
fn uint MeshPass.draw_casters(
	&self,
	vk::CommandBuffer cmd,
	MeshPipeline* pipeline,
	GpuMesh* mesh,
	Bucket bucket,
	uint at,
	uint offset,
	uint count,
	Matrix4f projection,
	bool view_cameras = false,
	DrawState* state = null
)
{
	if (count == 0) return 0;

	// The mesh contract exactly as the main pass pushes it, and pointing at the
	// same three buffers. The only field that means something different is the one
	// that is not in here at all: `shaders/shadow.shady` reads
	// `light_view_projection` out of the frame block where `mesh.shady` reads
	// `view_projection`.
	// 
	// The instance address carries the run's own offset, for `record`'s reason: the
	// shader reads copy zero of its own slice. It is also what makes a sub-range
	// legal at all — `SV_InstanceID` is relative to what is pushed here.
	ShadowPush push = {
		.frame = (FrameBlock*)self.frame_address,
		.instances = (Instance*)(self.instance_address + (ulong)(bucket.first + offset) * Instance::size),
		.draw = (DrawRecord*)(self.draw_address + (ulong)at * DrawRecord::size),
		.view_cameras = view_cameras ? 1 : 0,
		.projection = projection,
	};

	// The reflected size, for the reason `record` gives at length: the range
	// declared at pipeline creation and the range pushed here read the same field,
	// so they cannot drift without an edit that hardcodes one of them.
	vk::cmdPushConstants(
		cmd,
		pipeline.layout,
		pipeline.shader.stages,
		0,
		pipeline.shader.push_size,
		&push
	);

	if (state != null) { state.index(cmd, mesh); }
	else { vk::cmdBindIndexBuffer(cmd, mesh.indices.buffer, 0, mesh.index_type()); }
	vk::cmdDrawIndexed(cmd, mesh.index_count, count, 0, 0, 0);
	return 1;
}

<*
 Whether anything on screen draws a different picture merely because the clock
 moved.

 `FrameBlock.lighting.z` is `three.clock.time`, so folding the clock in
 unconditionally would mean no frame is ever the same as the last one while the
 world is running. It is folded in only when a material body reads `s.time` or `v.time`.
 `Renderer.picture_key` asks the same question of the post chain.
*>
fn bool MeshPass.reads_clock_time(&self)
{
	foreach (&material : self.materials)
	{
		if (material.alive && material.reads_time) return true;
	}
	return false;
}

<*
 Folds what `prepare` decided, but did not upload, into `frame_key`.

 The uploads mix themselves in at each write site. What is left is the frame
 block (with the clock masked out — see `reads_clock_time`), the instance array
 and the buckets it is grouped by, the material table as the record loop reads
 it, the sky, and the handful of booleans that decide which passes run at all.
*>
fn void MeshPass.fold_frame_key(&self, uint slot, FrameBlock* frame)
{
	// A copy with the clock and the six buffer addresses taken out. The addresses
	// alternate with the frame slot on a picture that is standing still, and all
	// the shader reads off them is whether they are there at all.
	FrameBlock timeless = *frame;
	timeless.lighting[2] = 0;
	timeless.live_poses = frame.live_poses != null ? (SkinJoint*)1 : null;
	timeless.lights = frame.lights != null ? (Light*)1 : null;
	timeless.morph_weights = frame.morph_weights != null ? (float*)1 : null;
	timeless.material_anims = frame.material_anims != null ? (MaterialAnim*)1 : null;
	timeless.shadow_views = frame.shadow_views != null ? (ShadowGpuView*)1 : null;
	timeless.cluster_counts = frame.cluster_counts != null ? (uint*)1 : null;
	timeless.cluster_indices = frame.cluster_indices != null ? (uint*)1 : null;
	self.scene_cache_frame = timeless;
	ulong key = hash_bytes(self.frame_key, &timeless, FrameBlock::size);
	if (self.reads_clock_time()) key = @hash_value(key, self.clock.time);

	key = hash_bytes(
		key,
		self.instance_buffers[slot].data(),
		(usz)(self.scene.draws.len() * Instance::size)
	);
	key = hash_bytes(key, self.scene.buckets.entries, (usz)(self.scene.buckets.len() * Bucket::size));
	key = hash_bytes(key, self.materials.entries, (usz)(self.materials.len() * Material::size));
	key = @hash_value(key, self.scene.look.sky);
	key = @hash_value(key, self.assets.revision);
	key = @hash_value(key, self.scene_rect);
	// Which passes this frame has. Every one of them changes the picture and none
	// of them is in a buffer.
	key = @hash_value(key, self.shadows.live);
	key = @hash_value(key, self.shadows.draws);
	key = @hash_value(key, self.prepass.live);
	key = @hash_value(key, self.prepass.draws);
	key = @hash_value(key, self.scene.gpu_culling);
	key = @hash_value(key, self.scene.occlusion_culling);
	key = @hash_value(key, self.gpu_cull.active);
	key = @hash_value(key, self.ambient_occlusion.live);
	key = @hash_value(key, self.point_shadows.live);
	// A shadow view the atlas could not fit this frame is one still owing an
	// update, so the next frame has work whatever else it looks like.
	key = @hash_value(key, self.shadow_manager.deferred);
	// A repacked atlas is a different image under the same views.
	key = @hash_value(key, self.shadow_manager.atlas.generation);
	// A re-baked lightmap tile is a different picture out of the same buffers, and
	// the instance array carries the rectangle rather than what is inside it.
	key = @hash_value(key, self.lightmap.revision);

	self.frame_key = key;
}

<*
 Writes this frame's blocks into the slot's buffer: the main view's, then each
 extra view's right after it, so a multiview shader finds a view's block at
 `frame[view]`. Answers the main block's address.
*>
fn ulong? MeshPass.write_frame_blocks(&self, Gpu* gpu, uint slot, FrameBlock* main)
{
	sz count = (sz)self.prepared_views.len() + 1;
	gpu.grow_slot_buffer(&self.frame_blocks[slot], &self.frame_block_capacity[slot], count, 2, FrameBlock::size)!;
	ulong address = self.frame_blocks[slot].address;

	FrameBlock* blocks = (FrameBlock*)self.frame_blocks[slot].data();
	blocks[0] = *main;
	foreach (i, view : self.prepared_views)
	{
		FrameBlock* block = &blocks[i + 1];
		*block = *main;
		block.view_projection = view.view_projection;
		block.inverse_view_projection = invert(view.view_projection);
		Vec3 eye = view.camera.eye();
		block.camera = { eye.x, eye.y, eye.z, main.camera[3] };
		block.cluster_counts = main.cluster_counts != null ? self.view_cluster_counts(slot, (uint)i + 1) : null;
		block.cluster_indices = main.cluster_indices != null ? self.view_cluster_indices(slot, (uint)i + 1) : null;
		block.cluster_screen[2] = view.camera.near_plane;
		block.cluster_screen[3] = view.camera.far_plane;
		block.view_rect = rect_floats(view.rect);
		self.prepared_views[i].frame_address = address + (ulong)(i + 1) * FrameBlock::size;
	}
	return address;
}

// Cached resolved pipeline pair for one slot of `MeshPass.materials`.
// Indexed directly by material id so `draw_pipeline` is O(1) and unchanged
// frames skip `PipelineCache.variant` lookups.
struct LitPipeline
{
	MeshPipeline* base;
	MeshPipeline* lit;
	// `lit` without the vertex pose (`SKIP_POSE`), for a mesh with no skin and no
	// morph targets.
	MeshPipeline* rigid;
	// `lit` without vertex skinning (`SKIP_VERTEX_SKIN`), built lazily for
	// materials drawn by compute-skinned buckets.
	MeshPipeline* preskinned;
	uint skip;
	SceneTone tone;
	bool coverage;
	bool variants;
	bool custom_specular;
}

fn bool is_ident_char(char c) @local @inline =>
	(c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';

// True when a fragment body assigns to `.roughness`, `.metalness`, or `.reflectance`.
fn bool writes_surface_field(String src, String field) @local
{
	sz pos = 0;
	while (pos + field.len < src.len)
	{
		sz? found = src[pos..].index_of(field);
		if (catch found) return false;
		sz at = pos + found + field.len;
		while (at < src.len && (src[at] == ' ' || src[at] == '\t')) at++;
		if (at < src.len && src[at] == '=' && (at + 1 >= src.len || src[at + 1] != '=')) return true;
		if (at + 1 < src.len && src[at + 1] == '='
			&& (src[at] == '+' || src[at] == '-' || src[at] == '*' || src[at] == '/')) return true;
		pos += found + 1;
	}
	return false;
}

// True when a fragment body calls a 5- or 6-argument `standard(...)` overload
// that overrides roughness and metalness directly.
fn bool calls_standard_with_surface(String src) @local
{
	const String CALL = "standard(";
	sz pos = 0;
	while (pos + CALL.len <= src.len)
	{
		sz? found = src[pos..].index_of(CALL);
		if (catch found) return false;
		sz start = pos + found;
		bool boundary = start == 0 || !is_ident_char(src[start - 1]);
		if (boundary)
		{
			uint depth = 1;
			uint commas = 0;
			sz at = start + CALL.len;
			while (at < src.len && depth > 0)
			{
				char c = src[at++];
				if (c == '(') { depth++; }
				else if (c == ')') { depth--; }
				else if (c == ',' && depth == 1) { commas++; }
			}
			if (commas >= 4) return true;
		}
		pos = start + 1;
	}
	return false;
}

fn bool fragment_overrides_specular(String fragment) @local
{
	if (fragment.len == 0) return false;
	if (fragment.contains("specular(")) return true;
	if (calls_standard_with_surface(fragment)) return true;
	return writes_surface_field(fragment, ".roughness")
		|| writes_surface_field(fragment, ".metalness")
		|| writes_surface_field(fragment, ".reflectance");
}

<*
 The mesh shader features nothing in this frame uses, as `SKIP_*` bits. Light
 zero is the sun, which has its own path through the shader, so among the lights
 it only counts towards baking.

 @return "Bits for `PipelineState.skip_features`"
*>
fn uint MeshPass.unused_features(&self)
{
	uint used;
	if (self.environment_params()[0] > 0) used |= SKIP_ENVIRONMENT;
	if (self.lightmap.live || (self.scene != null && self.scene.lightmap_live)) used |= SKIP_LIGHTMAPS;
	if (self.ambient_occlusion.live) used |= SKIP_OCCLUSION;
	if (self.shadows.live || self.lighting.lights[0].meta[1] != SHADOW_VIEW_NONE) used |= SKIP_SUN_SHADOW;
	if (self.debug_view != DEBUG_VIEW_OFF) used |= SKIP_DEBUG_VIEW;
	for (uint i = 0; i < self.lighting.count; i++)
	{
		Light* light = &self.lighting.lights[i];
		if ((light.meta[3] & LIGHT_BAKED) != 0) used |= SKIP_BAKED_LIGHTS;
		if (i == 0) continue;
		used |= SKIP_LIGHT_LOOP;
		switch (light.meta[2])
		{
			case 0: used |= SKIP_EXTRA_DIRECTIONALS;
			case 4: used |= SKIP_SPOT_LIGHTS;
			case 2:
			case 3: used |= SKIP_AREA_LIGHTS;
			default:
		}
		if (light.meta[1] != SHADOW_VIEW_NONE) used |= SKIP_LOCAL_SHADOWS;
	}
	return SKIP_ALL_FEATURES & ~used;
}

<*
 Picks, for every live material, the pipeline variant this frame's lights draw
 with, building any not built before. After `write_lights`, which settles the
 lights and their shadow views.
*>
fn void? MeshPass.resolve_lit_pipelines(&self, Gpu* gpu, Target* target)
{
	bool variants = !self.feature_variants_disabled;
	self.skip_features = variants ? self.unused_features() | (self.one_tap_shadows ? SKIP_RECEIVER_PLANE : 0) : 0;
	self.cutout_coverage = target.samples != SAMPLE_COUNT_1_BIT;
	if (!variants && self.scene_tone == LINEAR && !self.cutout_coverage)
	{
		self.lit_pipelines.clear();
		return;
	}
	while (self.lit_pipelines.len() < self.materials.len()) self.lit_pipelines.push({ });
	@pool()
	{
		bool[] mesh_base_map = alloc::new_array(tmem, bool, self.materials.len());
		bool[] mat_has_anim = alloc::new_array(tmem, bool, self.materials.len());
		bool[] mat_anim_specular = alloc::new_array(tmem, bool, self.materials.len());
		if (self.scene != null)
		{
			foreach (bucket : self.scene.buckets)
			{
				if (bucket.material >= self.materials.len() || mesh_base_map[bucket.material]) continue;
				GpuMesh* mesh = self.assets.mesh(bucket.asset, bucket.mesh);
				if (mesh != null && mesh.texture != NO_TEXTURE) mesh_base_map[bucket.material] = true;
			}
			if (self.material_anim_address != 0)
			{
				foreach (&anim : self.scene.material_anims)
				{
					Node* node = self.scene.node(anim.node);
					if (node == null || node.material >= self.materials.len()) continue;
					mat_has_anim[node.material] = true;
					if ((anim.flags & (MAT_ANIM_ROUGHNESS | MAT_ANIM_METALLIC)) != 0)
					{
						mat_anim_specular[node.material] = true;
					}
				}
			}
		}
		foreach (i, &material : self.materials)
		{
			LitPipeline* entry = &self.lit_pipelines[i];
			if (!material.alive || material.pipeline == null)
			{
				*entry = { };
				continue;
			}
			if (entry.base != material.pipeline)
			{
				entry.custom_specular = fragment_overrides_specular(material.fragment);
			}
			bool built_in = self.shades_built_in(material);
			bool has_mr = built_in
				&& material.textures.at(MaterialBinding.METALNESS_ROUGHNESS_MAP) != NO_TEXTURE;
			bool has_relief = built_in
				&& material.textures.at(MaterialBinding.HEIGHT_MAP) != NO_TEXTURE
				&& material.height_scale() > 0.0f;
			bool has_extra_maps = built_in && (
				has_mr
				|| material.textures.at(MaterialBinding.NORMAL_MAP) != NO_TEXTURE
				|| material.textures.at(MaterialBinding.OCCLUSION_MAP) != NO_TEXTURE
				|| material.textures.at(MaterialBinding.EMISSIVE_MAP) != NO_TEXTURE
			);
			bool has_base_map = material.texture != NO_TEXTURE
				|| mesh_base_map[i]
				|| material.alpha_test > 0.0f;
			float roughness = 1.0f - material.one_minus_roughness;
			bool skip_specular = !entry.custom_specular && !has_mr && !mat_anim_specular[i]
				&& material.metalness <= 0.0f
				&& (material.reflectance <= 0.0f || roughness >= 0.88f);
			// The frame's features, plus per-material alpha test, specular and map bits.
			uint skip = variants
				? self.skip_features
					| (material.alpha_test > 0.0f ? 0 : SKIP_ALPHA_TEST)
					| (skip_specular ? SKIP_SPECULAR : 0)
					| (has_relief ? 0 : SKIP_RELIEF)
					| (material.stochastic ? 0 : SKIP_STOCHASTIC)
					| (has_extra_maps ? 0 : SKIP_EXTRA_MAPS)
					| (has_base_map ? 0 : SKIP_BASE_MAP)
					| (mat_has_anim[i] ? 0 : SKIP_MATERIAL_ANIM)
				: 0;
			bool coverage = self.cuts_as_coverage(material);
			if (entry.base == material.pipeline && entry.skip == skip && entry.tone == self.scene_tone
				&& entry.coverage == coverage && entry.variants == variants && entry.lit != null)
			{
				continue;
			}
			MeshPipeline* lit = self.pipelines.variant(gpu, target, material.pipeline, skip, self.scene_tone, coverage)!;
			MeshPipeline* rigid = variants
				? self.pipelines.variant(gpu, target, material.pipeline, skip | SKIP_POSE, self.scene_tone, coverage)!
				: lit;
			entry.base = material.pipeline;
			entry.lit = lit;
			entry.rigid = rigid;
			entry.preskinned = null;
			entry.skip = skip;
			entry.tone = self.scene_tone;
			entry.coverage = coverage;
			entry.variants = variants;
		}
	};
}

<*
 Builds `SKIP_VERTEX_SKIN` pipeline variants lazily for materials drawn by
 compute-skinned buckets this frame.
*>
fn void? MeshPass.resolve_preskinned_pipelines(&self, Gpu* gpu, Target* target)
{
	if (self.feature_variants_disabled || self.lit_pipelines.len() == 0) return;
	foreach (i, bucket : self.scene.buckets)
	{
		if (i >= self.posed_offsets.len() || self.posed_offsets[i] == NOT_PRESKINNED) continue;
		if (bucket.material >= self.lit_pipelines.len()) continue;
		LitPipeline* entry = &self.lit_pipelines[bucket.material];
		if (entry.lit == null || entry.preskinned != null || entry.base == null) continue;
		entry.preskinned = self.pipelines.variant(
			gpu, target, entry.base, entry.skip | SKIP_VERTEX_SKIN, entry.tone, entry.coverage)!;
	}
}

<*
 Whether this material's alpha test draws as sample coverage this frame: an
 opaque cut-out on a multisampled target.
*>
fn bool MeshPass.cuts_as_coverage(&self, Material* material)
{
	return self.cutout_coverage && material.alpha_test > 0.0f && material.blend == BlendMode.NONE
		&& !self.is_line_pipeline(material.pipeline);
}

<*
 The directional lights besides light zero, which the shader's light loop
 visits before the cluster's: one more than their count, then up to three
 indices. More than three write 0, which scans every light.

 @return "FrameBlock.directional_lights"
*>
fn uint[4] MeshPass.directional_lights(&self)
{
	uint[4] out;
	uint found;
	for (uint i = 1; i < self.lighting.count; i++)
	{
		if (self.lighting.lights[i].meta[2] != 0) continue;
		if (found == 3) return { 0, 0, 0, 0 };
		out[1 + found++] = i;
	}
	out[0] = found + 1;
	return out;
}

fn ulong? MeshPass.write_lights(&self, Gpu* gpu, uint slot, bool compute_frame_key = true)
{
	sz needed = self.lighting.count;
	gpu.grow_slot_buffer(&self.light_buffers[slot], &self.light_capacity[slot], needed, 16, Light::size)!;
	self.light_buffers[slot].upload(&self.lighting.lights[0], needed * Light::size);
	if (compute_frame_key) self.frame_key = hash_bytes(self.frame_key, &self.lighting.lights[0], (usz)(needed * Light::size));
	return self.light_buffers[slot].address;
}

<*
 Light zero and its shadow view, as `FrameBlock.sun` carries them. After
 `write_shadow_views`, which packs the view.
*>
fn FrameSun MeshPass.frame_sun(&self)
{
	Light* light = &self.lighting.lights[0];
	FrameSun sun = { .direction = light.direction, .color = light.color, .meta = light.meta };
	if (light.meta[1] >= self.shadow_manager.packed_count) return sun;
	ShadowGpuView* view = &self.shadow_manager.packed[light.meta[1]];
	sun.view_projection = view.view_projection;
	sun.atlas = view.atlas;
	sun.params = view.params;
	sun.plane_x = view.plane_x;
	sun.plane_y = view.plane_y;
	sun.plane_z = view.plane_z;
	if (self.shadows.far_live && light.meta[1] + 1 < self.shadow_manager.packed_count
		&& self.shadow_manager.packed[light.meta[1] + 1].params[3] > 0.0f)
	{
		float blend = math::clamp(self.shadows.far_blend, 0.0f, SHADOW_MAX_FAR_BLEND);
		uint blend_u8 = (uint)math::round(blend * 255.0f);
		sun.meta[3] |= SUN_SHADOW_FAR | ((blend_u8 & 0xffu) << SUN_SHADOW_FAR_BLEND_SHIFT);
	}
	return sun;
}

fn ulong? MeshPass.write_shadow_views(&self, Gpu* gpu, uint slot, bool compute_frame_key = true)
{
	ulong address = self.write_shadow_manager(gpu, slot)!;
	if (compute_frame_key)
	{
		self.frame_key = hash_bytes(
			self.frame_key,
			&self.shadow_view_set.views[0],
			(usz)(self.shadow_view_set.count * ShadowView::size)
		);
	}
	return address;
}

<*
 Bins the lights for every view, one grid each, side by side in this slot's
 buffers: the main view's first, then the extras in order.
*>
fn bool? MeshPass.record_clusters(&self, Gpu* gpu, vk::CommandBuffer cmd, uint slot, ulong lights)
{
	// Sun-only frames compile out the light loop (`SKIP_LIGHT_LOOP`), so nothing
	// reads cluster lists; skip allocating and dispatching the compute shader.
	if ((self.skip_features & SKIP_LIGHT_LOOP) != 0 && !self.cluster_bruteforce && !self.area_reference) return false;
	// Cluster binning only handles non-directional local lights (meta[2] != 0).
	bool has_local = false;
	for (uint i = 1; i < self.lighting.count; i++)
	{
		if (self.lighting.lights[i].meta[2] != 0)
		{
			has_local = true;
			break;
		}
	}
	if (!has_local) return false;

	const sz CLUSTER_COUNT = CLUSTER_X * CLUSTER_Y * CLUSTER_Z;
	sz views = (sz)self.prepared_views.len() + 1;
	sz had_counts = self.cluster_count_views[slot];
	sz had_indices = self.cluster_index_views[slot];
	gpu.grow_slot_buffer(&self.cluster_counts[slot], &self.cluster_count_views[slot], views, 1,
		CLUSTER_COUNT * uint::size, device_local: true)!;
	gpu.grow_slot_buffer(&self.cluster_indices[slot], &self.cluster_index_views[slot], views, 1,
		CLUSTER_COUNT * CLUSTER_LIGHT_CAPACITY * uint::size, device_local: true)!;
	if (self.cluster_count_views[slot] != had_counts || self.cluster_index_views[slot] != had_indices)
	{
		self.cluster_cached[slot] = false;
	}
	if (self.cluster_overflow[slot].buffer == null)
	{
		self.cluster_overflow[slot] = gpu.create_dynamic(uint::size)!;
	}
	uint zero = 0;
	if (self.cluster_overflow[slot].data() != null)
	{
		self.cluster_overflow_last = *(uint*)self.cluster_overflow[slot].data();
	}
	ulong key = @hash_value(0, views);
	for (uint v = 0; v < views; v++)
	{
		ClusterPush view = self.cluster_view(v);
		key = hash_bytes(key, &view.view_projection, Matrix4f::size);
		key = @hash_value(key, view.camera_near);
		key = @hash_value(key, view.far_plane);
	}
	key = @hash_value(key, self.lighting.count);
	for (uint i = 1; i < self.lighting.count; i++)
	{
		Light* light = &self.lighting.lights[i];
		// The compute shader bins a sphere from position and range. Finite area
		// lights expand it by their two authored axes; colour, identity and all
		// shadow policy metadata only affect shading after the list is read.
		key = @hash_value(key, light.direction);
		key = @hash_value(key, light.meta[2]);
		if (light.meta[2] == 2 || light.meta[2] == 3)
		{
			key = @hash_value(key, light.area_right);
			key = @hash_value(key, light.area_up);
		}
	}
	if (self.cluster_cached[slot] && self.cluster_keys[slot] == key)
	{
		// The producer may be an older submission. Submission order puts it before
		// this barrier, and the slot fence makes the buffers safe to retain.
		compute_to_stage_barrier(cmd, PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT);
		return true;
	}
	self.cluster_overflow[slot].upload(&zero, uint::size);
	if (!self.cluster_pipeline.ready)
	{
		ShaderModule mod = compile_shader(ShaderPass.CLUSTER)!;
		defer mod.free();
		if (!mod.ok) { @advise("three: cluster shader: %s", mod.diagnostic); return SHADER_MISSING_ENTRY_POINT~; }
		self.cluster_pipeline.init_cluster(gpu, &mod)!;
	}
	vk::cmdBindPipeline(cmd, PIPELINE_BIND_POINT_COMPUTE, self.cluster_pipeline.handle);
	for (uint v = 0; v < views; v++)
	{
		ClusterPush push = self.cluster_view(v);
		push.lights = (Light*)lights;
		push.counts = self.view_cluster_counts(slot, v);
		push.indices = self.view_cluster_indices(slot, v);
		push.overflow = (uint*)self.cluster_overflow[slot].address;
		push.light_count = self.lighting.count;
		vk::cmdPushConstants(cmd, self.cluster_pipeline.layout, SHADER_STAGE_COMPUTE_BIT, 0,
			self.cluster_pipeline.shader.push_size, &push);
		vk::cmdDispatch(cmd, (CLUSTER_COUNT + 63) / 64, 1, 1);
	}
	self.cluster_keys[slot] = key;
	self.cluster_cached[slot] = true;
	self.cluster_dispatches++;
	compute_to_stage_barrier(cmd, PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT);
	return true;
}

<*
 One view's camera, as the cluster pass bins against it: 0 is the main view.
 @require view <= self.prepared_views.len() : "No such view"
*>
fn ClusterPush MeshPass.cluster_view(&self, uint view)
{
	sz extra = (sz)view - 1;
	Camera* camera = view == 0 ? &self.camera : &self.prepared_views[extra].camera;
	Vec3 eye = camera.eye();
	return {
		.view_projection = view == 0 ? self.frame_view_projection : self.prepared_views[extra].view_projection,
		.camera_near = { eye.x, eye.y, eye.z, camera.near_plane },
		.far_plane = camera.far_plane,
	};
}

fn uint* MeshPass.view_cluster_counts(&self, uint slot, uint view) @inline
{
	if (self.cluster_counts[slot].address == 0) return null;
	const ulong STRIDE = CLUSTER_X * CLUSTER_Y * CLUSTER_Z * uint::size;
	return (uint*)(self.cluster_counts[slot].address + view * STRIDE);
}

fn uint* MeshPass.view_cluster_indices(&self, uint slot, uint view) @inline
{
	if (self.cluster_indices[slot].address == 0) return null;
	const ulong STRIDE = CLUSTER_X * CLUSTER_Y * CLUSTER_Z * CLUSTER_LIGHT_CAPACITY * uint::size;
	return (uint*)(self.cluster_indices[slot].address + view * STRIDE);
}

<*
 Makes this slot's instance buffer big enough for `needed` copies and answers
 with where they go.

 Doubling rather than fitting exactly: a scene that adds one instance a frame
 would otherwise reallocate every frame, and the allocator's free-block reuse
 makes a discarded buffer cheap but not free.

 The pointer is into host-visible coherent memory and the frame is not submitted
 until recording ends, so writing through it during `prepare` is the same
 discipline `write_live_poses` and `build_draw_records` already follow — and this
 slot's fence has been waited on, which is what makes freeing the old buffer safe.

 @return `Where the copies go, or null for a frame with none.`
*>
fn Instance*? MeshPass.grow_instances(&self, Gpu* gpu, uint slot, sz needed)
{
	if (needed == 0) return null;

	// This slot's own buffer only: freeing the *other* slot's would be a
	// use-after-free the validation layers would not always see.
	gpu.grow_slot_buffer(&self.instance_buffers[slot], &self.instance_capacity[slot], needed, INITIAL_INSTANCES,
		Instance::size)!;

	return (Instance*)self.instance_buffers[slot].data();
}

<*
 Copies `Scene.instances` into this slot's buffer.

 The path a frame does **not** take any more. `Scene.build_draw_list` writes the
 copies straight into the mapped buffer through `grow_instances`, so this exists
 for the one case that leaves them in the list: a growth inside the reserve
 callback that failed. `prepare` retries the same growth here, where the fault has
 somewhere to go — see `reserve_instances`.
*>
fn ulong? MeshPass.write_instances(&self, Gpu* gpu, uint slot)
{
	sz needed = self.scene.instances.len();
	self.grow_instances(gpu, slot, needed)!;
	if (needed > 0)
	{
		self.instance_buffers[slot].upload(self.scene.instances.entries, (sz)(needed * Instance::size));
	}
	return self.instance_buffers[slot].address;
}

<*
 What `Scene.build_draw_list` is handed so it can put the instance array
 somewhere.

 A struct on `prepare`'s stack rather than fields on the pass, because it is alive
 for exactly one call and two of the three things in it — the device and the frame
 slot — are arguments to that call rather than properties of the renderer.
*>
struct InstanceTarget @local
{
	MeshPass* pass;
	Gpu* gpu;
	uint slot;
	// Set when the growth faulted. `InstanceReserve` answers with a pointer and has
	// nowhere to put an error, so this is how one gets back out — `prepare` reads
	// it and runs the same growth again, which faults again with something it can
	// return.
	bool failed;
}

fn Instance* reserve_instances(void* context, sz count) @local
{
	InstanceTarget* target = (InstanceTarget*)context;
	Instance*? into = target.pass.grow_instances(target.gpu, target.slot, count);
	if (catch into)
	{
		target.failed = true;
		return null;
	}
	return into;
}

<*
 Copies every spilled material's uniform table into this slot's buffer, and tells
 each one where it landed.

 The whole list rather than the buckets that draw: materials are tens and buckets
 are hundreds, a material can be in several buckets, and the same table would
 then be copied several times. Walking the list is one copy per material per
 frame and gives every material a *stable* offset that `record` can read without
 a second lookup.

 It is copied every frame because `Material.table` is a CPU shadow and this
 buffer is per frame in flight: a script writes a uniform between frames, and the
 GPU may still be executing a frame that reads the other slot's copy. Copying at
 prepare — after the fence wait that owns this slot — is the same discipline the
 instance array has.

 The cost is `sum(table bytes)` of memcpy per frame, which is why
 `MATERIAL_TABLE_BUDGET` bounds a single table.

 Nothing at all when no material spilled, which is the common case and is one
 comparison to find out.
*>
fn void? MeshPass.write_tables(&self, Gpu* gpu, uint slot)
{
	sz wanted = 0;
	foreach (&material : self.materials)
	{
		if (!material.alive) continue;
		material.table_offset = (uint)wanted;
		wanted += material.table.len;
	}
	self.table_address = 0;
	if (wanted == 0) return;

	gpu.grow_slot_buffer(&self.table_buffers[slot], &self.table_capacity[slot], wanted, 1024, 1)!;

	char* into = (char*)self.table_buffers[slot].data();
	foreach (&material : self.materials)
	{
		if (!material.alive || material.table.len == 0) continue;
		mem::copy(&into[material.table_offset], material.table.ptr, material.table.len);
	}
	if (self.frame_key_enabled) self.frame_key = hash_bytes(self.frame_key, into, (usz)wanted);
	self.table_address = self.table_buffers[slot].address;
}

<*
 Grows this slot's draw buffer to hold `count` records.
*>
fn void? MeshPass.reserve_draws(&self, Gpu* gpu, uint slot, sz count)
{
	gpu.grow_slot_buffer(&self.draw_buffers[slot], &self.draw_capacity[slot], count, INITIAL_INSTANCES,
		DrawRecord::size)!;
}

<*
 Computes this frame's joint matrices for every character posed from its bone
 nodes, and hands back the buffer's address.

 The third of the three pose paths and the expensive one, which is what
 `skeleton: true` buys: the palette is `inverse(mesh.world) * bone.world *
 inverse_bind` per joint — the joint in the mesh's own space, which is what the
 baked table holds and what the shader puts the instance's model matrix on top of
 — read off nodes a script may have written between frames, so a look-at, an aim
 offset or a foot planted on a slope moves the skin, none of which a baked table
 can express.

 The CPU computes it rather than a compute shader, and that is not an oversight.
 `Scene.update_world_matrices` has already produced every bone's world matrix by
 the time this runs, so the work here is one inverse per character and two 4x4
 multiplies per joint. Doing it on
 the GPU would mean uploading sixty matrices so the device could turn them into
 sixty matrices — strictly more traffic than uploading the sixty results, plus a
 dispatch and a barrier. `shaders/skin.shady` is where compute earns its place,
 and it is a different question: *where the vertex blend runs*, not *who writes
 the palette*.

 The same buffer carries the palettes an application wrote itself —
 `Scene.set_palette`, for a caller whose skeleton is not three's node graph.
 Those need no bone walk at all: the matrices arrive finished, and the only work
 left is the copy and the offset. They share the buffer rather than getting one
 of their own because the shader selects on one bit of `Instance.pose`, so a
 second live buffer would be a second `FrameBlock` pointer and a third case in
 `skin_pose` buying nothing.

 Returns zero when nothing is live, which leaves `FrameBlock.live_poses` null —
 and no instance points at it, because `POSE_LIVE` is only set here.
*>
fn ulong? MeshPass.write_live_poses(&self, Gpu* gpu, uint slot)
{
	// Entries whose node has gone, before either pass counts one. Here for
	// `sweep_morphs`' reason — a node's death has several paths and this is the one
	// place that walks the table anyway — and *first*, so the two passes below
	// agree about what is in it.
	if (self.scene.palettes.len() > 0) self.scene.sweep_palettes();
	if (self.scene.followers.len() > 0) self.scene.sweep_followers();

	// Two passes over the players: one to size the buffer, one to fill it. The
	// alternative is growing while writing, and the addresses handed to instances
	// would be into a buffer that then moved.
	sz needed = 0;
	foreach (&player : self.scene.players)
	{
		if (!player.live_skin && !player.composed) continue;
		Asset* owner = self.assets.slot(player.asset);
		if (owner == null) continue;

		foreach (&target : player.skinned)
		{
			if (target.skin >= owner.skins.len()) continue;
			needed += owner.skins[target.skin].joints.len();
		}
	}
	foreach (&entry : self.scene.palettes) needed += entry.matrices.len();
	foreach (&follower : self.scene.followers)
	{
		if (!follower.direct) needed += follower.joint_map.len();
	}
	if (needed == 0)
	{
		if (self.scene.followers.len() > 0) self.scene.update_followers();
		return 0;
	}

	gpu.grow_slot_buffer(&self.pose_buffers[slot], &self.pose_capacity[slot], needed, INITIAL_INSTANCES,
		SkinJoint::size)!;

	SkinJoint* palette = (SkinJoint*)self.pose_buffers[slot].data();
	uint at            = 0;

	foreach (&player : self.scene.players)
	{
		if (!player.live_skin && !player.composed) continue;
		Asset* owner = self.assets.slot(player.asset);
		if (owner == null) continue;

		// A baked character blending several clips, posed on the CPU by
		// `AnimationPlayer.blend_layers`: its joints arrive finished, in the mesh's
		// space, every target's in a row — packing and offsetting are the work.
		if (!player.live_skin)
		{
			sz from = 0;
			foreach (&target : player.skinned)
			{
				if (target.skin >= owner.skins.len()) continue;
				sz count = owner.skins[target.skin].joints.len();
				Node* mesh_node = self.scene.node(target.node);
				if (mesh_node != null && from + count <= player.palette.len())
				{
					for (sz j = 0; j < count; j++) palette[at + j] = pack_skin_joint(player.palette[from + j]);
					mesh_node.pose = POSE_LIVE | at;
					at += (uint)count;
				}
				from += count;
			}
			continue;
		}

		foreach (&target : player.skinned)
		{
			if (target.skin >= owner.skins.len()) continue;
			AssetSkin* skin = &owner.skins[target.skin];

			Node* mesh_node = self.scene.node(target.node);
			if (mesh_node == null) continue;

			// **In the mesh's space, not the world's.** The shader multiplies the
			// skinned vertex by the instance's own model matrix afterwards, as it
			// does for a baked frame, so a palette left in world space put a
			// character whose root had moved to x = 5 at x = 10 and turned a turned
			// one twice. glTF's joint matrix is exactly this: the inverse of the
			// mesh node's world, the joint's world, the inverse bind.
			Matrix4f to_mesh = invert(mesh_node.world);

			// The joints are glTF node indices and `targets` is the map from those
			// to this instance's own nodes — built at instantiation, which is the
			// only moment anything knows the correspondence.
			foreach (j, joint : skin.joints)
			{
				Matrix4f pose = matrix::IDENTITY4{float};
				if (joint < player.targets.len())
				{
					Node* bone = self.scene.node(player.targets[joint]);
					// A joint whose node was pruned poses nothing rather than reading
					// a stale matrix: the vertices riding it stay where the bind pose
					// left them, which is local and visible.
					if (bone != null) pose = to_mesh.mul(bone.world).mul(skin.inverse_bind[j]);
				}
				palette[at + j] = pack_skin_joint(pose);
			}

			// Live, and where. The top bit is what the shader selects the buffer on;
			// the rest is this character's slice. Written every frame because the
			// slice moves when the number of live characters does.
			mesh_node.pose = POSE_LIVE | at;
			at += (uint)skin.joints.len();
		}
	}

	// After the players, and the order is arbitrary as long as the two passes
	// agree — the slice an instance reads is named by the offset written back into
	// its node, not by where the table happens to put it.
	foreach (&entry : self.scene.palettes)
	{
		Node* mesh_node = self.scene.node(entry.node);
		// Swept above, so this cannot be a dead node; it can still be one whose
		// skin was taken away between `set_palette` and now, and pointing that at a
		// live slice would pose a mesh by matrices nothing sized.
		if (mesh_node == null || mesh_node.skin < 0) continue;

		foreach (j, pose : entry.matrices) palette[at + j] = pack_skin_joint(pose);
		mesh_node.pose = POSE_LIVE | at;
		at += (uint)entry.matrices.len();
	}

	// Rig followers run last so both direct sharing and remapped copies see every
	// base character's final `POSE_LIVE` slice for this frame.
	SkinJoint identity_joint = { .rot = { 0, 0, 0, 1 }, .pos_scale = { 0, 0, 0, 1 } };
	foreach (&follower : self.scene.followers)
	{
		Node* garment = self.scene.node(follower.node);
		Node* base = self.scene.node(follower.character);
		if (garment == null || base == null) continue;
		garment.pose_asset = base.asset;

		if (follower.direct)
		{
			garment.pose = base.pose;
			garment.pose_next = base.pose_next;
			garment.pose_t = base.pose_t;
			continue;
		}

		Asset* base_owner = self.assets.slot(base.asset);
		sz count = follower.joint_map.len();
		if ((base.pose & POSE_LIVE) != 0)
		{
			uint base_at = base.pose & ~POSE_LIVE;
			sz base_count = (base_owner != null && follower.source_skin < base_owner.skins.len())
				? base_owner.skins[follower.source_skin].joints.len()
				: 0;
			for (sz j = 0; j < count; j++)
			{
				int k = follower.joint_map[j];
				palette[at + j] = (k >= 0 && (sz)k < base_count && base_at + (uint)k < at)
					? palette[base_at + (uint)k]
					: identity_joint;
			}
		}
		else if (base_owner != null)
		{
			if (base_owner.pose_mirror.len == 0) self.assets.ensure_pose_mirror(base.asset);
			for (sz j = 0; j < count; j++)
			{
				int k = follower.joint_map[j];
				usz p0 = k >= 0 ? (usz)base.pose + (usz)k : usz::max;
				if (k >= 0 && p0 < base_owner.pose_mirror.len)
				{
					Matrix4f m = base_owner.pose_mirror[p0];
					usz p1 = (usz)base.pose_next + (usz)k;
					if (base.pose_t > 0.0f && p1 < base_owner.pose_mirror.len)
					{
						m = mix_rigid(m, base_owner.pose_mirror[p1], base.pose_t);
					}
					palette[at + j] = pack_skin_joint(m);
				}
				else
				{
					palette[at + j] = identity_joint;
				}
			}
		}
		else
		{
			for (sz j = 0; j < count; j++) palette[at + j] = identity_joint;
		}

		garment.pose = POSE_LIVE | at;
		garment.pose_next = 0;
		garment.pose_t = 0.0f;
		at += (uint)count;
	}

	if (self.frame_key_enabled)
	{
		self.frame_key = hash_bytes(self.frame_key, palette, (usz)((sz)at * SkinJoint::size));
		self.pose_content_key = hash_bytes(KEY_SEED, palette, (usz)((sz)at * SkinJoint::size));
	}
	return self.pose_buffers[slot].address;
}

<*
 This frame's morph weights, for every copy that is wearing any, and the buffer's
 address.

 The fourth of the per-frame writers and by far the cheapest: one float per target
 per morphing copy, so a face with twenty targets costs eighty bytes a frame. The
 expensive half of a morph — the displacements themselves — was uploaded with the
 geometry and is shared by every copy.

 Two passes over the table for `write_live_poses`' reason: the first sizes the
 buffer and the second fills it, because growing while writing would move the
 addresses already handed out.

 **The offset written back into the node is one more than the slice's**, so that
 zero can go on meaning "this copy does not morph". A copy whose weights were
 cleared, or whose entry was swept because its node died, keeps zero and the
 shader skips the loop for it.

 Returns zero when nothing morphs, which leaves `FrameBlock.morph_weights` null —
 and no bucket names a displacement buffer either, because `record` makes both
 decisions off this same address.
*>
fn ulong? MeshPass.write_morph_weights(&self, Gpu* gpu, uint slot)
{
	self.scene.sweep_morphs();
	if (self.scene.morphs.len() == 0) return 0;

	sz needed = 0;
	foreach (&entry : self.scene.morphs)
	{
		if (self.scene.morph_target_count(entry.node) == 0) continue;
		needed += entry.weights.len();
	}
	if (needed == 0) return 0;

	gpu.grow_slot_buffer(&self.morph_buffers[slot], &self.morph_capacity[slot], needed, 64, float::size)!;

	float* weights = (float*)self.morph_buffers[slot].data();
	uint at        = 0;

	foreach (&entry : self.scene.morphs)
	{
		Node* node = self.scene.node(entry.node);
		if (node == null) continue;
		if (self.scene.morph_target_count(entry.node) == 0)
		{
			node.morph = 0;
			continue;
		}

		foreach (i, weight : entry.weights) weights[at + i] = weight;
		node.morph = at + 1;
		at += (uint)entry.weights.len();
	}

	if (self.frame_key_enabled)
	{
		self.frame_key = hash_bytes(self.frame_key, weights, (usz)((sz)at * float::size));
		self.morph_content_key = hash_bytes(KEY_SEED, weights, (usz)((sz)at * float::size));
	}
	return self.morph_buffers[slot].address;
}

<*
 Upload this frame's per-instance animated material overrides and write each
 animated node's 1-based slot into `Node.mat_anim`.

 Precomposes `KHR_texture_transform` (scale, rotation, offset) into a 2x3 affine
 matrix on the CPU so the fragment shader runs no trig instructions.
*>
fn ulong? MeshPass.write_material_anims(&self, Gpu* gpu, uint slot)
{
	self.scene.sweep_material_anims();
	if (self.scene.material_anims.len() == 0) return 0;

	sz needed = self.scene.material_anims.len();
	gpu.grow_slot_buffer(
		&self.material_anim_buffers[slot],
		&self.material_anim_capacity[slot],
		needed,
		16,
		MaterialAnim::size
	)!;

	MaterialAnim* out = (MaterialAnim*)self.material_anim_buffers[slot].data();
	uint at = 0;

	foreach (&entry : self.scene.material_anims)
	{
		Node* node = self.scene.node(entry.node);
		if (node == null) continue;
		if (entry.flags == 0)
		{
			node.mat_anim = 0;
			continue;
		}

		float sx = entry.uv_scale[0];
		float sy = entry.uv_scale[1];
		float ox = entry.uv_offset[0];
		float oy = entry.uv_offset[1];
		float cos_r = entry.uv_rotation != 0.0f ? math::cos(entry.uv_rotation) : 1.0f;
		float sin_r = entry.uv_rotation != 0.0f ? math::sin(entry.uv_rotation) : 0.0f;

		out[at] = {
			.uv_row0 = { cos_r * sx, sin_r * sy, ox, 0.0f },
			.uv_row1 = { -sin_r * sx, cos_r * sy, oy, 0.0f },
			.base_color = entry.base_color,
			.emissive = {
				entry.emissive_factor[0] * entry.emissive_strength,
				entry.emissive_factor[1] * entry.emissive_strength,
				entry.emissive_factor[2] * entry.emissive_strength,
				0.0f,
			},
			.surface = {
				math::clamp(entry.roughness, 0.0f, 1.0f),
				math::clamp(entry.metallic, 0.0f, 1.0f),
				0.0f,
				0.0f,
			},
			.flags = entry.flags,
		};
		node.mat_anim = at + 1;
		at++;
	}

	if (at == 0) return 0;

	if (self.frame_key_enabled)
	{
		usz bytes = (usz)((sz)at * MaterialAnim::size);
		self.frame_key = hash_bytes(self.frame_key, out, bytes);
		self.material_anim_content_key = hash_bytes(KEY_SEED, out, bytes);
	}
	return self.material_anim_buffers[slot].address;
}

<*
 This frame's deformed vertices, for every soft body that is being drawn.

 Positions and then normals, one block per soft bucket, in one buffer — the same
 arrangement `write_live_poses` uses and for the same reason: a soft body's
 vertex count is known only at the moment it is drawn, so one growable buffer per
 frame in flight beats an allocation per body.

 The positions are written *relative to the node*, which `Physics.write_back_soft`
 has already put at the particles' average. World positions and an identity model
 matrix would draw the same picture and would leave `object.position` reading zero
 for every soft body in the scene, which is the number a script actually asks for.

 The normals are `SoftMesh.normals`, recomputed on the host after each step. They
 have to be written even for a mesh that had none — a deformed surface lit by the
 rest pose's normals is lit by a shape that is not there any more — which is why
 `FLAG_HAS_NORMALS` is forced on for a soft bucket.

 Returns zero when nothing soft is drawn, which is every frame of nearly every
 scene: the offsets are all `NOT_SOFT` and no record points here.
*>
fn ulong? MeshPass.write_soft_vertices(&self, Gpu* gpu, uint slot)
{
	self.soft_offsets.clear();
	if (self.scene.physics.softs.len() == 0) return 0;

	// Two passes over the buckets, for `write_live_poses`' reason: these offsets
	// are handed to draw records, so the buffer they index cannot be allowed to
	// move after they are decided.
	sz needed = 0;
	foreach (bucket : self.scene.buckets)
	{
		if (!bucket.node.is_set())
		{
			self.soft_offsets.push(NOT_SOFT);
			continue;
		}

		GpuMesh* mesh    = self.assets.mesh(bucket.asset, bucket.mesh);
		SoftMesh* record = self.scene.physics.soft_for(bucket.node);
		// The counts disagreeing would mean the node changed mesh under a live soft
		// body. Drawing the asset's own vertices is the answer that cannot read off
		// the end of either array.
		if (mesh == null || record == null || record.count != mesh.vertex_count || record.map.len == 0)
		{
			self.soft_offsets.push(NOT_SOFT);
			continue;
		}

		self.soft_offsets.push((uint)needed);
		needed += 2 * (sz)mesh.vertex_count;
	}
	if (needed == 0) return 0;

	gpu.grow_slot_buffer(&self.soft_buffers[slot], &self.soft_capacity[slot], needed, INITIAL_INSTANCES, Vec3::size)!;

	Vec3* vertices = (Vec3*)self.soft_buffers[slot].data();

	foreach (i, bucket : self.scene.buckets)
	{
		uint at = self.soft_offsets[i];
		if (at == NOT_SOFT) continue;

		SoftMesh* record = self.scene.physics.soft_for(bucket.node);
		if (record == null) continue;
		collision::SoftBody*? body = self.scene.physics.world.find_softbody(record.id);
		if (catch body) continue;

		// Through the weld map, so the twenty-four corners of a box read the eight
		// particles the solver actually moved. The vertex count is what the index
		// buffer expects, and it has not changed.
		Vec3 center = record.center;
		for (sz v = 0; v < record.count; v++)
		{
			uint particle = record.map[v];
			vertices[at + v] = body.positions[particle] - center;
			vertices[at + (sz)record.count + v] = record.normals[particle];
		}
	}

	if (self.frame_key_enabled)
	{
		self.frame_key = hash_bytes(self.frame_key, vertices, (usz)(needed * Vec3::size));
		self.soft_content_key = hash_bytes(KEY_SEED, vertices, (usz)(needed * Vec3::size));
	}
	return self.soft_buffers[slot].address;
}

<*
 Poses every compute-routed bucket into this frame's output buffer, and barriers
 the result so the vertex stage can read it.

 Recorded before the render pass begins — `MeshPass.prepare` is the phase that
 exists for this, because `vkCmdDispatch` between `vkCmdBeginRendering` and
 `vkCmdEndRendering` is illegal.

 One dispatch per bucket rather than one per character: a bucket already is
 "these copies of this mesh", which is exactly the unit the shader indexes with
 `iid * vertex_count + vid`. A bucket mixing baked and live copies is still one
 dispatch, because which palette a copy reads is decided per instance inside the
 shader.

 One barrier for the whole frame, not one per dispatch. Every dispatch writes a
 disjoint slice of one buffer and no dispatch reads another's, so there is
 nothing to order between them; what has to be ordered is all of them against the
 first vertex shader that reads the buffer, and that is one
 `COMPUTE_SHADER -> VERTEX_SHADER` barrier at the end.

 Does nothing at all — no pipeline compiled, no buffer allocated, no command
 recorded — in a frame with no compute-routed bucket in it.
*>
// Maximum posed-vertex buffer footprint (32 MB) for auto-routed compute skinning.
const sz AUTO_SKIN_BUDGET_BYTES = 32 * 1024 * 1024;
const sz AUTO_SKIN_BUDGET_VERTS = AUTO_SKIN_BUDGET_BYTES / SkinnedVertex::size;

fn void? MeshPass.skin(&self, Gpu* gpu, vk::CommandBuffer cmd, uint slot)
{
	self.posed_offsets.clear();
	self.preskinned_instances = 0;

	bool auto_compute = self.compute_skin == ALWAYS
		|| (self.compute_skin == AUTO
			&& (self.multiview || self.shadows.live || self.point_shadows.live
				|| self.prepass.live || self.prepass.enabled || self.ambient_occlusion.live));

	if (!auto_compute)
	{
		bool any_preskinned = false;
		foreach (bucket : self.scene.buckets)
		{
			if (bucket.preskinned)
			{
				any_preskinned = true;
				break;
			}
		}
		if (!any_preskinned) return;
	}

	// Sized first, so the buffer cannot move under an address already pushed.
	// `NOT_PRESKINNED` for every bucket that is not routed here, keeping this
	// list parallel to `Scene.buckets`.
	sz needed = 0;
	foreach (bucket : self.scene.buckets)
	{
		bool explicit_skin = bucket.preskinned;
		if (!explicit_skin && !auto_compute)
		{
			self.posed_offsets.push(NOT_PRESKINNED);
			continue;
		}
		GpuMesh* mesh = self.assets.mesh(bucket.asset, bucket.mesh);
		AssetId pose_id = bucket.pose_asset.is_set() ? bucket.pose_asset : bucket.asset;
		Asset* owner = self.assets.slot(pose_id);
		Material* mat = self.material(bucket.material);
		bool casts = mat == null || self.casts_shadow(mat);
		uint skin_count = casts ? bucket.count : bucket.visible;
		if (skin_count == 0 || skin_count > 65535
			|| mesh == null || !mesh.has_skin || mesh.vertex_count == 0
			|| owner == null || owner.poses.buffer == null)
		{
			self.posed_offsets.push(NOT_PRESKINNED);
			continue;
		}
		sz verts = (sz)mesh.vertex_count * (sz)skin_count;
		if (!explicit_skin)
		{
			// Preserve vertex tangents on normal-mapped meshes unless explicitly preskinned,
			// and keep auto-routed crowds within the 32 MB posed-vertex budget.
			if (mesh.has_tangents || needed + verts > AUTO_SKIN_BUDGET_VERTS)
			{
				self.posed_offsets.push(NOT_PRESKINNED);
				continue;
			}
		}
		self.posed_offsets.push((uint)needed);
		needed += verts;
		self.preskinned_instances += skin_count;
	}
	if (needed == 0) return;

	// Compiled the first time anything asks. A project that never routes a
	// character through compute never reads `shaders/skin.shady` off disk.
	if (!self.skin_pipeline.ready) self.build_skin_pipeline(gpu)!;

	// Device-local: written by the GPU and read by the GPU in the same frame, so
	// there is nothing for the CPU to map and no reason to pay for a
	// host-visible heap.
	gpu.grow_slot_buffer(&self.posed_buffers[slot], &self.posed_capacity[slot], needed, INITIAL_INSTANCES,
		SkinnedVertex::size, device_local: true)!;

	ulong output_address = self.posed_buffers[slot].address;
	vk::cmdBindPipeline(cmd, PIPELINE_BIND_POINT_COMPUTE, self.skin_pipeline.handle);

	foreach (i, bucket : self.scene.buckets)
	{
		if (self.posed_offsets[i] == NOT_PRESKINNED) continue;

		GpuMesh* mesh = self.assets.mesh(bucket.asset, bucket.mesh);
		if (mesh == null) continue;
		AssetId pose_id = bucket.pose_asset.is_set() ? bucket.pose_asset : bucket.asset;
		Asset* owner = self.assets.slot(pose_id);
		if (owner == null || owner.poses.buffer == null) continue;

		Material* mat = self.material(bucket.material);
		uint skin_count = (mat == null || self.casts_shadow(mat)) ? bucket.count : bucket.visible;
		SkinPush push = {
			.positions = (Vec3*)mesh.positions.address,
			.normals = (Vec3*)(mesh.has_normals ? mesh.normals.address : 0),
			.joints = (uint[<4>]*)mesh.joints.address,
			.weights = (Vec4*)mesh.weights
				.address, // Offset to this bucket's first copy, exactly as the draw path offsets
				// it, so `iid` starts at zero in the shader either way.
			.instances = (Instance*)(self.instance_address + (ulong)bucket.first * Instance::size),
			.baked = (SkinJoint*)owner.poses.address,
			.live = (SkinJoint*)self.live_address,
			.output = (SkinnedVertex*)(output_address
				+ (ulong)self.posed_offsets[i]
					* SkinnedVertex::size), // The morph happens before the blend here exactly as it does in the
					// vertex shader, or `skinning: 'compute'` would be a different face.
			.morph = (MorphDelta*)((mesh.morph_targets > 0 && self.morph_address != 0) ? mesh.morph.address : 0),
			.morph_weights = (float*)self.morph_address,
			.vertex_count = mesh.vertex_count,
			.instance_count = skin_count,
			.flags = mesh.has_normals ? FLAG_HAS_NORMALS : 0,
			.morph_targets = (mesh.morph_targets > 0 && self.morph_address != 0) ? mesh.morph_targets : 0,
		};

		vk::cmdPushConstants(
			cmd,
			self.skin_pipeline.layout,
			SHADER_STAGE_COMPUTE_BIT,
			0,
			self.skin_pipeline.shader.push_size,
			&push
		);

		uint groups_x = (mesh.vertex_count + SKIN_WORKGROUP - 1) / SKIN_WORKGROUP;
		vk::cmdDispatch(cmd, groups_x, skin_count, 1);
	}

	// Everything written above, against everything that reads it below.
	compute_to_stage_barrier(cmd, PIPELINE_STAGE_2_VERTEX_SHADER_BIT);
}

<*
 Compiles the skinning def and builds the compute pipeline, once.

 Late rather than in `init` for the reason the whole path is opt-in: this is a
 compile and a `VkPipeline` that a project which never asks for compute
 skinning should not pay for.
*>
fn void? MeshPass.build_skin_pipeline(&self, Gpu* gpu)
{
	ShaderModule mod = compile_shader(ShaderPass.SKIN)!;
	defer mod.free();
	if (!mod.ok)
	{
		@advise("three: the skinning shader would not compile: %s", mod.diagnostic);
		return SHADER_MISSING_ENTRY_POINT~;
	}

	self.skin_pipeline.init(gpu, &mod)!;
}

<*
 Numbers an agent can read its own cost off. Computed with culling off — see
 `Scene.stats`.

 @param scene : `Which scene to measure, or null for the one being rendered.`
*>
fn SceneStats MeshPass.stats(&self, Scene* scene = null)
{
	if (scene == null) scene = self.scene;
	SceneStats stats = scene.stats(&self.assets);
	// Filled in here rather than by `Scene`, because whether a bucket casts is a
	// property of its material and of the pass — see `casts_shadow`. It is last
	// frame's number, like `culled_last_frame` beside it, and for the same reason:
	// `stats()` is a query and does not record a pass to count.
	stats.shadow_draws = self.shadows.draws + self.point_shadows.draws;
	if (scene == self.scene && self.preskinned_instances > stats.preskinned_instances)
	{
		stats.preskinned_instances = self.preskinned_instances;
	}
	stats.prepass_draws = self.prepass.draws;
	stats.shadow_static_draws = self.shadows.static_draws + self.point_shadows.static_draws;
	foreach (tile : self.shadow_manager.tiles) if (tile.size > 0) stats.shadow_views++;
	stats.shadow_rejected = self.shadow_manager.rejected;
	stats.shadow_updates = self.shadow_manager.updates;
	stats.shadow_update_texels = self.shadow_manager.update_texels;
	stats.shadow_deferred = self.shadow_manager.deferred;
	// A fact about right now rather than about last frame, and it stays true once
	// it is: the pipeline is kept until the pass is freed, the way the ordinary
	// shadow pipeline is.
	stats.shadow_cutout = self.shadows.cutout_ready;
	stats.lightmap_receivers = self.lightmap.last.receivers;
	stats.lightmap_skipped = self.lightmap.last.skipped;
	stats.lightmap_bytes = self.lightmap.live ? self.lightmap.bytes() : 0;
	stats.lightmap_dirty = self.lightmap.live ? self.lightmap.dirty : 0;
	// For the same reason, and it is a fact about right now rather than about last
	// frame: the count is maintained at the two ends of a material's life rather
	// than swept for here.
	stats.materials = self.live_materials;
	// A fact about the pass and not about the scene being asked, which is the
	// point of it: the number exists so that a scene nobody replaced shows up.
	stats.scenes = (uint)self.scenes.len();
	// The two blocks of memory the pass can see. The target and the post chain
	// belong to the `Renderer` and are filled in a layer up — `SceneStats` has the
	// split. Both are process-wide rather than per scene, and say so: geometry is
	// shared across every scene holding it, and there is one shadow map.
	stats.shadow_bytes = self.shadow_manager.atlas.bytes();
	stats.occlusion_bytes = self.ambient_occlusion.bytes();
	stats.geometry_bytes = self.assets.geometry_bytes();
	stats.cluster_overflow = self.cluster_overflow_last;
	for (uint i = 0; i < MAX_FRAMES_IN_FLIGHT; i++)
	{
		stats.cluster_bytes += (usz)(self.light_buffers[i].size + self.cluster_counts[i].size
			+ self.cluster_indices[i].size + self.cluster_overflow[i].size);
	}
	return stats;
}

<*
 Compiles a material from an agent's fragment body.

 The pipeline comes from the same `PipelineCache` the built-in shader uses, keyed
 on the assembled source, so two `ShaderMaterial`s written with identical bodies
 share one `VkPipeline` and the second one skips the compile entirely. They
 are still two materials — uniform values are pushed per draw, so two materials
 over one pipeline are two buckets with different bytes.

 Its own pass row (`MESH_MATERIAL`) rather than the built-in draw path's: the
 body, the declared uniforms and the declared textures go to the row's def as the
 script's half, so the built-in body is never what a script's material compiles.
 Every script body, `layers.js` and the test fixtures alike, is written in
 shady's spelling against the helpers `material.shady` carries.

 The diagnostic is handed back rather than printed: a bad shader has to throw a
 JS error carrying the compiler's text. It is set on success too, because a
 warning arrives with `ok == true` and an agent that never sees its warnings
 writes the same mistake twice.

 The blend mode is part of the pipeline and so is decided here, once. It costs no
 extra compile: the cache keys the SPIR-V on the source and the pipeline on the
 render state, so a body written twice — once opaque, once transparent — is one
 compile and two `VkPipeline` objects. There is no setter for the same reason.

 @param side : `SIDE_FRONT, SIDE_BACK or SIDE_DOUBLE — which faces survive culling.`
 @param blending : `BLENDING_NONE, BLENDING_NORMAL or BLENDING_ADDITIVE. Baked into the pipeline, so it cannot change afterwards.`
 @param textures : `Samplers the body wants, in declaration order. Declared here and filled afterwards, one set_material_texture per name, because that is where the references are taken.`
 @param vertex : `A fn void displace(inout Vertex v) body, shady text, or empty for a material that does not move its geometry.`
 @param bounds : `How far that body can move a vertex, world units. Grows the box the frustum is tested against — see Material.bounds.`
 @param [out] diagnostic : `The compiler's output verbatim, on failure and on warnings alike. Owned by the caller.`
 @return `The material index, for Node.material.`
*>
fn uint? MeshPass.create_material(
	&self,
	Gpu* gpu,
	Target* target,
	String fragment,
	MaterialUniform[] uniforms,
	int side = SIDE_FRONT,
	int blending = BLENDING_NONE,
	MaterialTexture[] textures = { },
	String vertex = "",
	float bounds = 0,
	String* diagnostic = null
)
{
	uint index;
	BlendMode blend = blend_for(blending);
	@pool()
	{
		validate_material(fragment, uniforms, textures, vertex)!;
		MeshPipeline* pipeline = self.pipelines.acquire(
			gpu,
			target,
			state_for_blend(blend),
			ShaderPass.MESH_MATERIAL,
			diagnostic,
			body: fragment,
			uniforms: uniforms,
			textures: textures,
			vertex: vertex
		)!;

		// The reference `acquire` handed out is the material's from here — no
		// retain, because there is no second holder.
		index = self.claim_slot(
			{
				.pipeline = pipeline,
				.cull = cull_for_side(side),
				.blend = blend,
				// Copied only when there is one, for `vertex`'s reason below: a
				// vertex-only material has none, and `Material.free` frees only a
				// fragment it can see.
				.fragment = fragment.len > 0 ? fragment.copy(mem) : (String) { },
				// Nothing here can know what shape a body cuts, so a body that cuts one
				// is left out of the depth prepass — see `MeshPass.prepassed`.
				.fragment_discards = fragment.contains("discard"),
				// `.time` rather than `time`: what makes a body clock-driven is
				// `s.time` or `v.time`, and a uniform a script happens to have named
				// `time` is a value the material table already reports moving.
				.reads_time = fragment.contains(".time") || vertex.contains(".time"),
				// Copied only when there is one, so a material without a vertex body
				// carries a zero slice rather than a pointer into static memory that
				// `Material.free` would hand to the allocator.
				.vertex = vertex.len > 0 ? vertex.copy(mem)
					: (String) { }, // What the source above was generated from, so the exporter can generate
					// it again as a bake — `Material.declared_uniforms` has the argument.
				.declared_uniforms = copy_uniform_declarations(uniforms),
				.declared_textures = copy_texture_declarations(textures),
				.bounds = bounds, // A `ShaderMaterial` can be given a `map` afterwards like any other
				// material — `material.shady` declares the same binding 0 that
				// `mesh.shady` does, so `Surface.uv` samples it either way. It just does
				// not start with one.
				.texture = NO_TEXTURE,
			}
		);
	};
	return index;
}

<*
 `material.side = ...` — change which faces this material keeps.

 One field, and no pipeline. With the cull mode baked into `PipelineState` a new
 side would mean a new `VkPipeline` built from the material's own source, which
 would need a device, a target, the assembled source read back out of the
 pipeline cache, and a fault path for each of those going wrong.

 Making the cull mode dynamic deletes all of it. `MeshPass.record` sets it per
 bucket from this field, so two sides of one material are one pipeline and this
 is an assignment. See `PipelineState`.

 The built-in materials are refused. `DEFAULT_MATERIAL` is shared by every node
 that was never given a material of its own, so turning its faces round would
 turn every such node's faces round — a scene-wide change made through a handle
 that reads like it names one thing. `LINE_MATERIAL` is refused for a different
 reason: a debug line has no facing to cull, and offering the setting would be
 offering one that does nothing.

 @return ? MATERIAL_UNKNOWN : `No such material, or one of the two built-in ones, which are shared.`
*>
fn void? MeshPass.set_material_side(&self, uint index, int side)
{
	Material* material = self.editable(index)!;

	material.cull = cull_for_side(side);
}

<*
 `material.opacity = ...` — how much of what is behind this material shows
 through it.

 Settable, unlike the blend mode beside it, and the difference is the whole shape
 of this file: opacity is *push data*, multiplied into the alpha `record` sends
 with the draw, so changing it costs a float and reaches the next frame. Blending
 is pipeline state, so changing that would cost a pipeline. One is a setter, the
 other a constructor argument, and which is which is decided by the hardware
 rather than by taste.

 It does nothing on a material that is not transparent, and that is stated rather
 than enforced: an opaque pipeline discards the alpha it writes, so the number is
 stored, reported and simply never read. Refusing it would be refusing the order
 a script naturally writes things in, and Three.js behaves the same way.

 Stored as its complement — `Material.one_minus_opacity` has the argument.

 The built-in materials are refused, for `set_material_side`'s reason.

 The range is not checked here. The JS boundary refuses anything outside 0..1 by
 name, which is where a script's mistake can be reported against the line that
 made it; this is the floor under that.

 @return ? MATERIAL_UNKNOWN : `No such material, or one of the two built-in ones, which are shared.`
*>
fn void? MeshPass.set_material_opacity(&self, uint index, float opacity)
{
	Material* material = self.editable(index)!;

	material.one_minus_opacity = 1.0f - opacity;
}

<*
 What `material.opacity` reads back as.

 An index that names nothing answers 1.0 rather than faulting, which is
 `material_uv`'s rule: a getter on a disposed handle should say what a material
 that never asked for anything would say, and every material starts opaque.
*>
fn float MeshPass.material_opacity(&self, uint index)
{
	Material* material = self.material(index);
	if (material == null) return 1.0f;
	return material.opacity();
}

<*
 A material that is the built-in shader plus an image —
 `three.MeshLambertMaterial`.

 No compile, no device, no new pipeline. It borrows one of the pass's own pipelines
 — `self.pipeline` is the very one `DEFAULT_MATERIAL` draws with — so building
 one is a push onto a list and a retain. That is why it is its own verb rather
 than a `ShaderMaterial` with a one-line body: putting a picture on a box should
 not compile a shader, should not be able to fail with a compiler diagnostic, and
 has no compiler in it at all.

 That promise is what makes the blend variants prebuilt. A blend mode is a
 pipeline field on this device, so a transparent material needs a different
 `VkPipeline` from an opaque one — and building it here would need the `Gpu` and
 the `Target` this signature does not take, inside whichever frame first said
 `transparent: true`. `MeshPass.init` builds all three up front instead: same
 `mesh.shady` module, so no compile, about a millisecond each, once, at startup.

 It has no colour of its own, deliberately. `mesh.color` is the per-copy channel
 and `material.shady` multiplies it into the sampled texel, so a tinted textured mesh
 already works and a thousand of them are still one draw call. A colour on the
 material would be a second way to say the same thing that also splits the
 bucket.

 The texture is retained here and released by `MeshPass.free` or by
 `set_material_map` pointing this material somewhere else. The reference the
 script's own handle holds is a different one, and `dispose()` drops only that.

 `NO_TEXTURE` is allowed and is not a pointless material: it is the built-in
 shader with a `side` of its own, which is the cheapest possible skydome — a
 sphere seen from inside shows only back faces. A material that wants neither an
 image nor a side should still be `DEFAULT_MATERIAL`, which costs no slot at all.

 **One texture here and three more afterwards.** The built-in shader also reads a
 normal map, glTF's packed metallic-roughness pair and an occlusion map, and
 those go in through `set_material_slot` rather than through this signature: each
 takes a reference of its own, each is settable and clearable afterwards, and
 widening the constructor would have been a fourth way to say what that verb
 already says.

 @param texture : `An index into Assets.textures, or NO_TEXTURE for the mesh's own image.`
 @param side : `SIDE_FRONT, SIDE_BACK or SIDE_DOUBLE — which faces survive culling.`
 @param blending : `BLENDING_NONE, BLENDING_NORMAL or BLENDING_ADDITIVE. Selects one of the three pipelines built in init; nothing is compiled here whichever it is.`
 @return `The material index, for Node.material.`
 @return ? MATERIAL_TEXTURE_UNKNOWN : `No such texture: a disposed handle, or one from another context.`
*>
fn uint? MeshPass.create_texture_material(&self, int texture, int side = SIDE_FRONT, int blending = BLENDING_NONE)
{
	if (texture != NO_TEXTURE && !self.assets.texture_alive(texture)) return MATERIAL_TEXTURE_UNKNOWN~;

	// Retained before the push, so the count says the material names the slot from
	// the first instant it does. A no-op for `NO_TEXTURE`, which names none.
	self.assets.retain_texture(texture);

	BlendMode blend        = blend_for(blending);
	MeshPipeline* pipeline = self.pipeline;
	switch (blend)
	{
		case ALPHA: pipeline = self.alpha_pipeline;
		case ADDITIVE: pipeline = self.additive_pipeline;
		case NONE: break;
	}
	// Retained rather than acquired. This borrows a pipeline the pass already holds
	// instead of asking the cache for the built-in shader again — it knows the
	// answer — so the reference has to be taken by hand.
	self.pipelines.retain(pipeline);
	return self.claim_slot(
		{
			.pipeline = pipeline,
			.cull = cull_for_side(side),
			.blend = blend,
			.fragment = "",
			.texture = texture,
		}
	);
}

<*
 `material.repeat` / `material.offset` — how the texture is laid across a
 surface.

 ## Why this is on the material and not on the texture

 Three.js puts `repeat` and `offset` on the `Texture`, and it is a well-known
 trap there: two materials sharing a texture cannot disagree, so the answer is to
 clone the texture. Here it would be worse. Textures are deduplicated by a content
 hash across every file and every `DataTexture`, so a `.png` on disk and the
 identical image inside a `.glb` are deliberately *one* slot — putting a
 transform on that slot would make a brick wall's tiling change because something
 unrelated used the same brick image, with nothing in either script mentioning
 the other.

 On the material it costs nothing extra: `map` already lives there, a material is
 already one bucket, and two surfaces wanting the same image at different
 densities are two materials, which is what they already had to be.

 ## Zero is refused rather than accepted

 A repeat of zero maps every texel of a surface to one point of the texture, so
 it is never what anyone meant — and it is exactly what a struct field left unset
 looks like. `Material.uv_transform_or_identity` reads all-zero as "no
 transform"; this refuses to write one, so the two cannot be confused.

 @param repeat_u : `Times across. Must not be zero.`
 @return ? MATERIAL_UNKNOWN : `No such material in this context.`
 @return ? MATERIAL_REPEAT_IS_ZERO : `A repeat of zero collapses the surface onto one texel.`
*>
fn void? MeshPass.set_material_uv(&self, uint index, float repeat_u, float repeat_v, float offset_u, float offset_v)
{
	Material* material = self.editable(index)!;
	if (repeat_u == 0 || repeat_v == 0) return MATERIAL_REPEAT_IS_ZERO~;

	material.uv_transform = { repeat_u, repeat_v, offset_u, offset_v };
}

<*
 `material.roughness`, `.metalness`, `.reflectance` and `.alphaTest` — the whole
 of `DrawRecord.surface`.

 @return? MATERIAL_UNKNOWN : `No such material, or a built-in one every node shares.`
*>
fn void? MeshPass.set_material_surface(
	&self,
	uint index,
	float roughness,
	float metalness,
	float reflectance,
	float alpha_test = 0
)
{
	Material* material = self.editable(index)!;
	material.one_minus_roughness = 1.0f - roughness;
	material.metalness = metalness;
	material.reflectance = reflectance;
	material.alpha_test = alpha_test;
}

<*
 `material.emissive` and `material.emissiveIntensity` — what this surface gives
 off regardless of any light.

 @return? MATERIAL_UNKNOWN : `No such material, or a built-in one every node shares.`
*>
fn void? MeshPass.set_material_emissive(&self, uint index, float r, float g, float b, float intensity)
{
	Material* material = self.editable(index)!;
	material.emissive = { r, g, b };
	material.one_minus_emissive_intensity = 1.0f - intensity;
}

<*
 `material.heightScale`, `.parallaxSteps` and `.parallaxShadow` — how the
 built-in look marches its height map.

 @return? MATERIAL_UNKNOWN : `No such material, or a built-in one every node shares.`
*>
fn void? MeshPass.set_material_relief(&self, uint index, float scale, uint steps, float shadow)
{
	Material* material = self.editable(index)!;
	material.height_scale_over_default = max(scale, 0.0f) - DEFAULT_HEIGHT_SCALE;
	material.parallax_steps = min(steps, MAX_PARALLAX_STEPS);
	material.parallax_shadow = min(max(shadow, 0.0f), 1.0f);
}

<*
 Those three as `[scale, steps, shadow]`. A material that does not exist answers
 the defaults.
*>
fn float[3] MeshPass.material_relief(&self, uint index)
{
	Material* material = self.material(index);
	if (material == null) return { DEFAULT_HEIGHT_SCALE, (float)DEFAULT_PARALLAX_STEPS, 0 };
	return { material.height_scale(), (float)material.parallax_step_count(), material.parallax_shadow };
}

<*
 What those four read back as: the colour as it was written, and the strength
 beside it rather than folded in.
*>
fn float[4] MeshPass.material_emissive(&self, uint index)
{
	Material* material = self.material(index);
	if (material == null) return { 0, 0, 0, 1 };
	return {
		material.emissive[0], material.emissive[1], material.emissive[2], material.emissive_intensity()
	};
}

<*
 `material.stochastic` — sample this material's maps so they stop repeating.

 @return? MATERIAL_UNKNOWN : `No such material, or a built-in one every node shares.`
*>
fn void? MeshPass.set_material_stochastic(&self, uint index, bool on)
{
	Material* material = self.editable(index)!;
	material.stochastic = on;
}

<* What that reads back as. False for an index that names nothing. *>
fn bool MeshPass.material_stochastic(&self, uint index)
{
	Material* material = self.material(index);
	return material != null ? material.stochastic : false;
}

<*
 `material.castShadow` — whether this material's geometry goes into the shadow
 maps. Free to change between frames: the shadow pass asks `casts_shadow` as it
 records, and a change rebuilds the cached static maps.

 @return? MATERIAL_UNKNOWN : `No such material, or a built-in one every node shares.`
*>
fn void? MeshPass.set_material_cast_shadow(&self, uint index, bool on)
{
	Material* material = self.editable(index)!;
	if (material.cast_shadow_off == !on) return;
	material.cast_shadow_off = !on;
	// The cached static maps, the sun's and the lamps', hold this material's casters.
	self.scene.static_revision++;
}

<* What that reads back as. True for an index that names nothing. *>
fn bool MeshPass.material_cast_shadow(&self, uint index)
{
	Material* material = self.material(index);
	return material != null ? !material.cast_shadow_off : true;
}

<*
 `material.replaceBaseColor` — ignore the mesh's own baseColorFactor and use white so
 `material.map` supplies the full albedo (for example, a texture baked with `mesh.bakeTexture()`).

 @param index : "Material handle"
 @param on : "True to replace the mesh's base_color RGB with white"
 @return? MATERIAL_UNKNOWN : "No such material, or a built-in one every node shares"
*>
fn void? MeshPass.set_material_replace_base_color(&self, uint index, bool on)
{
	Material* material = self.editable(index)!;
	material.replace_base_color = on;
}

<* Whether `material` replaces the mesh's own base_color RGB with white. *>
fn bool MeshPass.material_replace_base_color(&self, uint index)
{
	Material* material = self.material(index);
	return material != null ? material.replace_base_color : false;
}

<*
 Sets the explicit opaque pass draw-order band (`RENDER_ORDER_MIN..RENDER_ORDER_MAX`, default 0).
 Lower values draw earlier within the opaque pass; transparent materials stay in the transparent pass.

 @param index : "Material index"
 @param order : "Opaque draw-order band, clamped to RENDER_ORDER_MIN..RENDER_ORDER_MAX"
 @return? MATERIAL_UNKNOWN : "No such material, or a built-in one every node shares"
*>
fn void? MeshPass.set_material_render_order(&self, uint index, int order)
{
	Material* material = self.editable(index)!;
	material.render_order = math::clamp(order, RENDER_ORDER_MIN, RENDER_ORDER_MAX);
}

<*
 Returns `material`'s opaque draw-order band (0 for default or unknown materials).

 @param index : "Material index"
 @return "Material render order in RENDER_ORDER_MIN..RENDER_ORDER_MAX"
*>
fn int MeshPass.material_render_order(&self, uint index)
{
	Material* material = self.material(index);
	return material != null ? material.render_order : 0;
}

<*
 Sets the deterministic GPU instance culling density (`0..1`, default `1.0`).
 Values below `1.0` drop instances in compute before vertex shading.

 @return? MATERIAL_UNKNOWN : "No such material, or a built-in one every node shares"
*>
fn void? MeshPass.set_material_cull_density(&self, uint index, float density)
{
	Material* material = self.editable(index)!;
	material.one_minus_cull_density = 1.0f - math::clamp(density, 0.0f, 1.0f);
}

<* Returns `material`'s GPU instance culling density in `[0, 1]`. *>
fn float MeshPass.material_cull_density(&self, uint index)
{
	Material* material = self.material(index);
	return material != null ? material.cull_density() : 1.0f;
}

<*
 Sets or clears the optional sliding-map tile-space anchor used by GPU density thinning
 (`pos = [x, y, z]`, `turn = [cos(a), sin(a), invScale]`).

 @return? MATERIAL_UNKNOWN : "No such material, or a built-in one every node shares"
*>
fn void? MeshPass.set_material_cull_density_transform(&self, uint index, bool anchored, float[3] pos = { }, float[3] turn = { 1, 0, 1 })
{
	Material* material = self.editable(index)!;
	material.cull_density_anchored = anchored;
	material.cull_density_pos = { pos[0], pos[1], pos[2], 0.0f };
	material.cull_density_turn = { turn[0], turn[1], turn[2], 0.0f };
}

<*
 Clears `material.uvVariants` before appending rows via `add_material_uv_variant`.

 @return? MATERIAL_UNKNOWN : `No such material, or a built-in one every node shares.`
*>
fn void? MeshPass.begin_material_uv_variants(&self, uint index)
{
	Material* material = self.editable(index)!;
	material.uv_variant_count = 0;
}

<*
 Appends one UV-variant row, ignoring rows beyond `UV_VARIANTS`.

 @return? MATERIAL_UNKNOWN : `No such material, or a built-in one every node shares.`
*>
fn void? MeshPass.add_material_uv_variant(&self, uint index, float offset_u, float offset_v, float turns, float flip)
{
	Material* material = self.editable(index)!;
	if (material.uv_variant_count >= UV_VARIANTS) return;

	material.uv_variants[material.uv_variant_count] = { offset_u, offset_v, turns, flip };
	material.uv_variant_count++;
}

<*
 What that table reads back as, flattened four numbers to a row, in `tmem`.
*>
fn float[] MeshPass.material_uv_variants(&self, uint index)
{
	Material* material = self.material(index);
	if (material == null) return {};

	float[] out = alloc::new_array(tmem, float, (sz)material.uv_variant_count * 4);
	for (uint i = 0; i < material.uv_variant_count; i++)
	{
		UvVariant row = material.uv_variants[i];
		out[i * 4] = row.offset_u;
		out[i * 4 + 1] = row.offset_v;
		out[i * 4 + 2] = row.turns;
		out[i * 4 + 3] = row.flip;
	}
	return out;
}

<* What surface parameters read back as. *>
fn float[4] MeshPass.material_surface(&self, uint index)
{
	Material* material = self.material(index);
	return material != null ? material.surface() : { 1, 0, 0, 0 };
}

<* What `material.repeat` and `material.offset` read back as. *>
fn float[4] MeshPass.material_uv(&self, uint index)
{
	Material* material = self.material(index);
	return material != null ? material.uv_transform_or_identity() : UV_IDENTITY;
}

<*
 `material.map = texture` — point a material at an image, or at `NO_TEXTURE`.

 The built-in materials are refused, for `set_material_side`'s reason and more
 sharply. `DEFAULT_MATERIAL` is what every node draws with until it is given
 something else, so a map set on it would texture the entire scene through a
 handle that reads like it names one material. `LINE_MATERIAL` is refused because
 a debug line carries no uvs, so the setting would silently do nothing.

 A mesh with no uvs is not refused and cannot be, which is the one surprise worth
 stating: `mesh.shady` reads the uv stream only under `FLAG_HAS_UVS`, so a map on a convex
 hull — which has no natural parameterisation and uploads no uv stream — renders
 exactly as it did without one. The material is not wrong and the texture is not
 missing; there is nowhere on that geometry to put it.

 @param gpu : `For the wait below. Null in a scene-math runtime, which has nothing in flight.`
 @return ? MATERIAL_UNKNOWN : `No such material, or one of the two built-in ones, which are shared.`
 @return ? MATERIAL_TEXTURE_UNKNOWN : `No such texture.`
*>
fn void? MeshPass.set_material_map(&self, Gpu* gpu, uint index, int texture)
{
	Material* material = self.editable(index)!;
	if (texture != NO_TEXTURE && !self.assets.texture_alive(texture)) return MATERIAL_TEXTURE_UNKNOWN~;
	if (material.texture == texture) return;

	// Retain before release, even though it reads redundant. The two indices can
	// name the same slot — a script can reach one texture through two handles, and
	// both resolve to one entry because the table deduplicates by content — and
	// releasing first would take that entry to zero, destroy the image, and retain
	// a slot that had just been freed.
	if (texture != NO_TEXTURE) self.assets.retain_texture(texture);

	// The old image goes only if nothing else names it, and a frame in flight may
	// still be sampling the one about to be destroyed. `Texture.free` retires it
	// through `gpu/retire.c3` rather than destroying it, which is why there is no
	// stall here: re-pointing a map inside a frame callback costs a list push and
	// two frames of patience.
	self.assets.release_texture(gpu, material.texture);

	material.texture = texture;
}

<*
 `material.textures.<name> = texture` — put an image in one of the sampler
 bindings the body declared.

 `set_material_map` for the bindings above zero, and the differences are all in
 the first line: the binding is found by name, through the shader's own
 reflection, so a script says `noise_map` and never says `1`. `map` keeps its own
 verb because binding 0 is the one binding no agent declared — it is the
 template's, it is what an untextured mesh falls back through, and reaching it by
 the name the template happens to use would make `base_color_map` part of the
 script-facing API.

 The two built-in materials are refused by `editable`, as everywhere else, and a
 material drawn by the *built-in shader* is refused here on its own account.
 `material.shady` declares `normal_map`, `metalness_roughness_map` and
 `occlusion_map`, so those names would otherwise resolve through this door — and
 that is exactly the thing `MaterialBinding.NORMAL_MAP` argues against, because it would
 make the shader's own spelling part of the script-facing API and leave two ways
 to write one slot. `set_material_slot` is the one way.

 The retain/release dance is `set_material_map`'s exactly.

 @param name : `The sampler as the body spells it.`
 @param texture : `An index into Assets.textures, or NO_TEXTURE to put white back.`
 @return ? MATERIAL_UNKNOWN : `No such material, or one of the two built-in ones.`
 @return ? MATERIAL_TEXTURE_UNKNOWN : `No such texture: a disposed handle, or one from another context.`
 @return ? MATERIAL_SAMPLER_UNKNOWN : `This material's shader has no sampler by that name, or it is drawn by the built-in shader, whose own samplers are reached through set_material_slot.`
*>
fn void? MeshPass.set_material_texture(&self, Gpu* gpu, uint index, String name, int texture)
{
	Material* material = self.editable(index)!;
	if (self.shades_built_in(material)) return MATERIAL_SAMPLER_UNKNOWN~;
	if (texture != NO_TEXTURE && !self.assets.texture_alive(texture)) return MATERIAL_TEXTURE_UNKNOWN~;

	uint binding = material.binding_of_texture(name);
	if (binding == 0) return MATERIAL_SAMPLER_UNKNOWN~;

	int held = material.textures.at(binding);
	if (held == texture) return;

	if (texture != NO_TEXTURE) self.assets.retain_texture(texture);
	self.assets.release_texture(gpu, held);

	material.textures.set(binding, texture);
}

<*
 `material.normalMap = texture`, and the two beside it — the built-in material's
 three maps past its base colour.

 `set_material_map` for the bindings `material.shady` reserves above zero, and the
 differences are two. The slot is a number rather than a name, because the name
 would be the shader's — `MaterialBinding.NORMAL_MAP` has the argument. And the material
 has to be one the *built-in* shader draws: a `ShaderMaterial` numbers its own
 samplers at exactly these bindings, so writing a normal map into one would put
 an image in whatever the body called its first texture and shade with it.

 A mesh with no uvs is not refused, for `set_material_map`'s reason: all four maps
 sample the uv stream, which `mesh.shady` reads only under `FLAG_HAS_UVS`, so a normal map on a convex
 hull is set, correct and invisible.

 The retain/release dance is `set_material_map`'s exactly.

 @param map : `Which of the built-in maps to set.`
 @require map.is_built_in_map() : "Not one of the built-in maps"
 @param texture : `An index into Assets.textures, or NO_TEXTURE to put white back and clear the flag.`
 @return ? MATERIAL_UNKNOWN : `No such material, or one of the two built-in ones, which are shared.`
 @return ? MATERIAL_TEXTURE_UNKNOWN : `No such texture: a disposed handle, or one from another context.`
 @return ? MATERIAL_SAMPLER_UNKNOWN : `A material whose shader is not the built-in one.`
*>
fn void? MeshPass.set_material_slot(&self, Gpu* gpu, uint index, MaterialBinding map, int texture)
{
	Material* material = self.editable(index)!;
	if (!self.shades_built_in(material)) return MATERIAL_SAMPLER_UNKNOWN~;

	if (texture != NO_TEXTURE && !self.assets.texture_alive(texture)) return MATERIAL_TEXTURE_UNKNOWN~;

	int held = material.textures.at(map);
	if (held == texture) return;

	// Retain before release, for `set_material_map`'s reason: the two indices can
	// name one slot, and releasing first would destroy the image about to be
	// retained.
	if (texture != NO_TEXTURE) self.assets.retain_texture(texture);
	self.assets.release_texture(gpu, held);

	material.textures.set(map, texture);
}

<*
 Which texture is in one of the built-in maps.

 `NO_TEXTURE` for a material that does not exist and a material whose shader is
 not the built-in one alike — `material_texture`'s
 rule, which is that a getter answers what a material that was never given
 anything would answer and the setter is where a mistake is reported.

 @require map.is_built_in_map() : "Not one of the built-in maps"
*>
fn int MeshPass.material_slot(&self, uint index, MaterialBinding map)
{
	Material* material = self.material(index);
	if (material == null || !self.shades_built_in(material)) return NO_TEXTURE;
	return material.textures.at(map);
}

<*
 Is this material drawn by the built-in look rather than by a body somebody wrote?

 Asked by pipeline rather than by how the material was built, because
 `PipelineCache.acquire` hands the same pointer back for the same source and
 state — so this is true of every material `create_texture_material` made and
 false of every one `create_material` compiled, whatever else changed in between.

 The line pipeline is deliberately not in the list. It is the same shader, but a
 debug line carries no uvs and `LINE_MATERIAL` is refused by `editable` before
 this is ever asked.
*>
fn bool MeshPass.shades_built_in(&self, Material* material)
{
	return material.pipeline == self.pipeline
		|| material.pipeline == self.alpha_pipeline
		|| material.pipeline == self.additive_pipeline;
}

<*
 Which of the built-in material's four maps this bucket carries, as the bits
 `shaders/material.shady` samples them under.

 Zero for anything a body shades: a `ShaderMaterial`'s own samplers sit at the
 same bindings, and a bit set from one of those would be this shader's answer to
 a question that material never asked.
*>
fn uint MeshPass.map_flags(&self, Material* material)
{
	// **Above the guard**, unlike the three below it: `material.stochastic` is a
	// property of every material and not only of the ones drawn by the built-in
	// shader — `material.shady` reads the same bit for a body's base map — and a
	// setting that silently did nothing on a `ShaderMaterial` would be worse than
	// one that is not offered.
	uint stochastic = material.stochastic ? FLAG_STOCHASTIC : 0;
	// Every material's, for the same reason: a body's alpha is coverage only
	// when it is blended.
	if (material.blend != BlendMode.NONE) stochastic |= FLAG_BLENDED;
	if (!self.shades_built_in(material)) return stochastic;

	uint flags = stochastic;
	if (material.textures.at(MaterialBinding.NORMAL_MAP) != NO_TEXTURE) flags |= FLAG_HAS_NORMAL_MAP;
	if (material.textures.at(MaterialBinding.METALNESS_ROUGHNESS_MAP) != NO_TEXTURE)
	{
		flags |= FLAG_HAS_METALNESS_ROUGHNESS_MAP;
	}
	if (material.textures.at(MaterialBinding.OCCLUSION_MAP) != NO_TEXTURE) flags |= FLAG_HAS_OCCLUSION_MAP;
	if (material.textures.at(MaterialBinding.EMISSIVE_MAP) != NO_TEXTURE) flags |= FLAG_HAS_EMISSIVE_MAP;
	if (material.textures.at(MaterialBinding.HEIGHT_MAP) != NO_TEXTURE && material.height_scale() > 0.0f)
	{
		flags |= FLAG_HAS_HEIGHT_MAP;
	}
	return flags;
}

<*
 Which texture is in one of a material's own sampler bindings.

 `NO_TEXTURE` for a material that does not exist and for a name that is not one
 of its samplers alike, which is `material_opacity`'s rule: a getter answers what
 a material that was never given anything would answer, and the *setter* is where
 a bad name is reported against the line that wrote it.
*>
fn int MeshPass.material_texture(&self, uint index, String name)
{
	Material* material = self.material(index);
	if (material == null) return NO_TEXTURE;
	return material.textures.at(material.binding_of_texture(name));
}

<*
 `material.dispose()` — give back the script's reference to a material.

 Not a free, and the wording is `texture.dispose()`'s on purpose because the rule
 is the same one. A material is collected when the handle has been given back
 *and* no node still names it. Disposing while a mesh is still drawing with it
 leaves that mesh correct and collects the material when the mesh goes — which is
 what makes this safe to call as soon as a script is done *referring* to the
 material.

 Refusing the call while a node still names it reads stricter and is worse:
 `new three.Scene()` followed by a rebuild is the shape an agent iterating
 actually writes, and under a refusal every one of those runs would have to
 dispose in an order nobody wants to think about.

 The built-in materials are refused, for `set_material_side`'s reason.

 Disposing twice is not an error — the second call has nothing to give back.

 @param gpu : `For the collection this may trigger. Null defers it to the next one that has a device.`
 @return ? MATERIAL_UNKNOWN : `No such material, or one of the two built-in ones, which are shared.`
*>
fn void? MeshPass.dispose_material(&self, Gpu* gpu, uint index)
{
	Material* material = self.editable(index)!;
	if (material.released) return;

	material.released = true;
	self.pending_materials++;
	self.collect_materials(gpu);
}

<*
 Frees every material whose handle is gone and which no node names.

 Run from `dispose_material`, which is when the first half becomes true, and from
 `record`, which is the only reliable point at which the *second* half changes:
 nodes die through `Scene.kill` and through `new three.Scene()`, and neither
 tells the pass anything. Guarded on `pending_materials`, so a scene nobody has
 disposed in never walks its nodes for this at all.

 One pass over the nodes rather than one per candidate. The candidates are
 usually one and the nodes are usually thousands.
*>
fn void MeshPass.collect_materials(&self, Gpu* gpu)
{
	if (self.pending_materials == 0) return;

	@pool()
	{
		bool[] named = alloc::new_array(tmem, bool, self.materials.len());
		foreach (scene : self.scenes)
		{
			foreach (&node : scene.nodes)
			{
				if (!node.alive) continue;
				if (node.material < named.len) named[node.material] = true;
			}
		}

		foreach (i, &material : self.materials)
		{
			if (!material.alive || !material.released || named[i]) continue;
			self.free_material(gpu, (uint)i);
			self.pending_materials--;
		}
	};
}

<*
 Gives back everything one material holds, and empties its slot.

 The texture first and the pipeline second, which is the order the two tables
 were built in. Both are releases rather than frees: an image several materials
 share outlives this one, and so does a pipeline.
*>
fn void MeshPass.free_material(&self, Gpu* gpu, uint index)
{
	Material* material = &self.materials[index];

	// The same wait `set_material_map` makes, and only when this release is the
	// last one: a frame in flight may still be sampling the image about to be
	// destroyed. The image goes through the deletion queue now, exactly as the
	// pipeline below does.
	// 
	// This can land inside a frame, since `record` collects, and that is no longer
	// a reason to be careful: nothing here waits for anything.
	self.assets.release_texture(gpu, material.texture);

	// The agent's own samplers, on the same terms. Walked by binding rather than by
	// the reflected layout, because this runs *after* a shader may have been
	// swapped out from under the material and the slots are the record of what is
	// actually held: a reference is released by whoever took it, not by whoever
	// still declares a name for it.
	for (MaterialBinding binding = FIRST_DECLARED; binding < MATERIAL_BINDINGS_END; binding++)
	{
		int held = material.textures.at(binding);
		if (held == NO_TEXTURE) continue;
		self.assets.release_texture(gpu, held);
	}

	self.pipelines.release(gpu, material.pipeline);
	if (index < self.lit_pipelines.len()) self.lit_pipelines[index] = { };
	material.free();
	// The mirror of `note_material_claimed`, and the only place the count goes
	// down: `dispose_material` is a *release*, and a material a node still names
	// is still live and still holding its pipeline. Counting it out at the dispose
	// would report a scene as having given back what it has not.
	self.live_materials--;
}

fn void MeshPass.free(&self, Gpu* gpu)
{
	for (uint i = 0; i < MAX_FRAMES_IN_FLIGHT; i++)
	{
		if (self.frame_blocks[i].buffer != null) self.frame_blocks[i].free();
		self.frame_block_capacity[i] = 0;
		if (self.light_buffers[i].buffer != null) self.light_buffers[i].free();
		if (self.shadow_view_buffers[i].buffer != null) self.shadow_view_buffers[i].free();
		if (self.cluster_counts[i].buffer != null) self.cluster_counts[i].free();
		if (self.cluster_indices[i].buffer != null) self.cluster_indices[i].free();
		if (self.cluster_overflow[i].buffer != null) self.cluster_overflow[i].free();
		self.cluster_cached[i] = false;
		self.cluster_keys[i] = 0;
		self.cluster_count_views[i] = 0;
		self.cluster_index_views[i] = 0;
		self.light_capacity[i] = 0;
		if (self.instance_buffers[i].buffer != null) self.instance_buffers[i].free();
		self.instance_capacity[i] = 0;
		if (self.draw_buffers[i].buffer != null) self.draw_buffers[i].free();
		if (self.table_buffers[i].buffer != null) self.table_buffers[i].free();
		self.table_capacity[i] = 0;
		if (self.morph_buffers[i].buffer != null) self.morph_buffers[i].free();
		self.morph_buffers[i] = { };
		self.morph_capacity[i] = 0;
		if (self.material_anim_buffers[i].buffer != null) self.material_anim_buffers[i].free();
		self.material_anim_buffers[i] = { };
		self.material_anim_capacity[i] = 0;
		if (self.pose_buffers[i].buffer != null) self.pose_buffers[i].free();
		if (self.posed_buffers[i].buffer != null) self.posed_buffers[i].free();
		if (self.soft_buffers[i].buffer != null) self.soft_buffers[i].free();
		self.draw_capacity[i] = 0;
		self.pose_capacity[i] = 0;
		self.posed_capacity[i] = 0;
		self.soft_capacity[i] = 0;
	}
	self.skin_pipeline.free(gpu);
	self.cluster_pipeline.free(gpu);
	// The device is idle by the time a pass is torn down, so the shadow map's
	// pipeline is destroyed outright rather than retired — see `ShadowMap.free`.
	self.shadows.free(gpu);
	self.point_shadows.free(gpu);
	self.shadow_manager.atlas.free(gpu);
	self.ambient_occlusion.free(gpu);
	self.ltc.free(gpu);
	self.lightmap.free(gpu);
	self.texture_baker.free();
	self.gpu_cull.free(gpu);
	self.prepass.free(gpu);
	self.posed_offsets.free();
	self.soft_offsets.free();
	self.draw_indices.free();
	self.extra_views.free();
	self.prepared_views.free();
	self.free_scenes();
	// Before `assets.free`, which frees every texture slot outright: releasing
	// afterwards would decrement counts in a freed list. The device is idle by the
	// time a pass is torn down, so no wait is needed here as it is in
	// `set_material_map`.
	// 
	// Live slots only. A collected one released its image when it was collected,
	// and `Material.free` leaves `texture` at `NO_TEXTURE` so a second pass here
	// would be a no-op even if this forgot to ask.
	foreach (&material : self.materials)
	{
		if (!material.alive) continue;
		self.assets.release_texture(gpu, material.texture);
		// And the agent's own samplers, on the same terms as `map`. The counts do
		// not survive the next line either way — `assets.free` destroys every slot
		// whatever it is holding — but a teardown that gave back one of a material's
		// five references and not the other four would read as a bug in whichever of
		// the two is looked at second.
		for (MaterialBinding b = FIRST_DECLARED; b < MATERIAL_BINDINGS_END; b++)
		{
			self.assets.release_texture(gpu, material.textures.at(b));
		}
	}
	self.assets.free(gpu);
	// Before the cache, which owns the pipelines these borrow. No release, unlike
	// `free_material`: `PipelineCache.free` destroys every entry whatever its count
	// says, and routing a teardown through the eviction path would push pipelines
	// into a deletion queue that is about to be drained anyway.
	foreach (&material : self.materials) material.free();
	self.materials.free();
	self.lit_pipelines.free();
	self.pipelines.free(gpu);
	self.pipeline = null;
	self.line_pipeline = null;
	self.line_depth_pipeline = null;
	// The same treatment and for the same reason: these are borrows into a cache
	// that has just destroyed every entry it owned, so there is nothing to give
	// back — only a pointer that must stop looking live.
	self.alpha_pipeline = null;
	self.additive_pipeline = null;
	self.sky_pipeline = null;
	self.reference_pipeline = null;
	self.reference_line_pipeline = null;
	self.reference_line_depth_pipeline = null;
	self.reference_alpha_pipeline = null;
	self.reference_additive_pipeline = null;
	self.reference_ready = false;
	self.ready = false;
}
