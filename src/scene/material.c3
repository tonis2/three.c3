<*
 What a mesh is drawn *with*: a pipeline, and the uniform bytes that go with it.

 ## The uniforms ride in the push block, not in a uniform buffer

 The agent's uniforms are appended by the generator to the same push block the
 mesh contract already uses (`src/shader/uniforms.c3`). That is the whole storage
 story for *values*.

 Textures are not in it and never were. A sampler is a descriptor, so the ones a
 material declares cost the push block nothing and the budget below is only ever
 about floats.

 The alternative, a `ConstantBuffer<Params>` reached by descriptor, costs four
 things that do not exist here: reflection of uniform-block *members* (the
 compiler reports a constant buffer as one opaque binding, and nothing here
 walks into it), a `UNIFORM_BUFFER` usage bit on
 `Gpu.create_dynamic`, a descriptor pool sized for it, and a per-frame-slot ring
 so a buffer the GPU may still be reading is never overwritten. The push block
 costs none of them: reflection of push fields by name and byte offset is already
 built, already tested byte-for-byte, and already how `base_color` reaches the
 shader.

 What it refuses is a material with more uniforms than the block has room for —
 no long arrays, no matrices beyond a couple. `MATERIAL_UNIFORM_BUDGET` is where
 the conversation about widening it starts, and `MATERIAL_TABLE_BUDGET` is what
 already happened to the table half.

 ## A material is an index, and the default one is shared

 `Node.material` is a `uint` into `MeshPass.materials`, and every node starts on
 `DEFAULT_MATERIAL`. It has to be a shared index rather than a per-node value:
 a thousand instances stop being one draw call the moment two nodes drawing the
 same mesh disagree about their material, and handing every new node its own
 material id would keep every test's numbers green while quietly turning one draw
 call into a thousand.
*>
module three;

import std::collections::list;
import vk;

excuse
	MATERIAL_UNKNOWN,
	MATERIAL_TEXTURE_UNKNOWN, // A name that is not one of this material's samplers. Separate from
	// `MATERIAL_TEXTURE_UNKNOWN`, which is about the *image*: one says the picture
	// is not there and the other says the shader has nowhere to put it, and the
	// two are fixed in different files.
	MATERIAL_SAMPLER_UNKNOWN,
	MATERIAL_UNIFORM_UNKNOWN,
	MATERIAL_UNIFORM_WIDTH,
	MATERIAL_NEEDS_DEVICE,
	MATERIAL_REPEAT_IS_ZERO;

<*
 The material every node draws with until it is given another.

 Index 0 of `MeshPass.materials`, built in `MeshPass.init` from the same
 built-in draw pipeline the pass has always used, so a scene that never mentions
 a material renders exactly as it did before this file existed.
*>
const uint DEFAULT_MATERIAL = 0;

<*
 Which faces a material keeps, in Three.js's own numbering.

 `FrontSide` is 0 there, `BackSide` 1 and `DoubleSide` 2. Matching the numbers
 rather than only the names means a script that hardcoded `side: 2` from memory
 of Three.js gets what it meant.
*>
const int SIDE_FRONT  = 0;
const int SIDE_BACK   = 1;
const int SIDE_DOUBLE = 2;

<*
 The cull mode a side means.

 `cullMode` is core Vulkan with no capability bit behind it, so this needs no
 query and has no fallback path.

 The inversion is the thing to read twice: `BackSide` means *keep the back
 faces*, so it culls the front ones. Getting it the other way round renders a
 skydome that is invisible from inside — the exact bug this exists to fix, so it
 would look like nothing had changed.

 Anything unrecognised is `FrontSide`. The JS side refuses an unknown value by
 name before it reaches here; this is the floor under that, not the check.
*>
fn vk::CullModeFlags cull_for_side(int side)
{
	switch (side)
	{
		case SIDE_BACK: return CULL_MODE_FRONT_BIT;
		case SIDE_DOUBLE: return CULL_MODE_NONE;
		default: return CULL_MODE_BACK_BIT;
	}
}

<*
 How a material's colour combines with what is already on screen, in Three.js's
 own numbering.

 `NoBlending` is 0 there, `NormalBlending` 1 and `AdditiveBlending` 2 — matched
 for `SIDE_FRONT`'s reason. Three.js has `Subtractive` and `Multiply` at 3 and 4
 as well; they are not here, and leaving the numbers free lets them arrive later
 without renumbering anything a script may have hardcoded.

 The default is `NONE` and not `NORMAL`, which is the opposite of what "a
 material has an opacity" suggests. An opaque pipeline ignores the alpha it
 writes, so a material that never asked to blend renders exactly as every
 material did before this existed, whatever its opacity says. Three.js behaves
 the same way — `opacity` without `transparent` does nothing.
*>
const int BLENDING_NONE     = 0;
const int BLENDING_NORMAL   = 1;
const int BLENDING_ADDITIVE = 2;

<*
 The pipeline blend mode a `blending` number means.

 `cull_for_side`'s shape and its floor-not-check role: anything unrecognised is
 `NONE`, and the JS side refuses an unknown value *by name* before it reaches
 here. Two guards rather than one because they answer different questions — the
 boundary tells an agent what it typed wrong, and this makes sure a value that
 arrived any other way cannot select a pipeline nobody meant.
*>
fn BlendMode blend_for(int blending)
{
	switch (blending)
	{
		case BLENDING_NORMAL: return BlendMode.ALPHA;
		case BLENDING_ADDITIVE: return BlendMode.ADDITIVE;
		default: return BlendMode.NONE;
	}
}

<*
 The render state a blend mode is built over.

 One place rather than a switch at every `acquire`, because the *depth* half of
 the answer is the part that is easy to get wrong and impossible to see: an
 `ALPHA_STATE` written by hand with `depth_write: true` renders correctly in
 every scene where nothing overlaps itself.
*>
fn PipelineState state_for_blend(BlendMode blend)
{
	switch (blend)
	{
		case ALPHA: return ALPHA_STATE;
		case ADDITIVE: return ADDITIVE_STATE;
		case NONE: return SOLID_STATE;
	}
}

<*
 The built-in map a script's number names.

 The prelude sends the row itself (`SLOT_*` in prelude/material.js), not a name,
 because the name would be the shader's. `the_prelude_sends_the_built_in_map_rows`
 holds the two sides together.

 @return? MATERIAL_SAMPLER_UNKNOWN
*>
fn MaterialBinding? built_in_map_from(int row)
{
	MaterialBinding map = (MaterialBinding)row;    // a negative row wraps far past HEIGHT_MAP
	if (!map.is_built_in_map()) return MATERIAL_SAMPLER_UNKNOWN~;
	return map;
}

// `material.renderOrder` bounds — explicit draw-order bands within the opaque pass.
const int RENDER_ORDER_MIN = -128;
const int RENDER_ORDER_MAX = 127;

// `material.heightScale` and `material.parallaxSteps` on a material nobody set
// them on: five centimetres of relief, and a march of at most sixteen steps.
const float DEFAULT_HEIGHT_SCALE = 0.05f;
const uint DEFAULT_PARALLAX_STEPS = 16;
// Past this a march stops buying detail and starts buying frame time.
const uint MAX_PARALLAX_STEPS = 64;

<*
 The material every debug line draws with.

 Index 1 of `MeshPass.materials`, built in `MeshPass.init` from the same
 built-in draw module the default material uses, over `LINE_STATE`.

 A *material* rather than a flag on the mesh because a bucket is
 `(asset, mesh, material)` and the material is what chooses the pipeline. Making
 topology a property of the geometry instead would mean every material needed a
 line variant of its pipeline, for a case in which nobody wants a custom shader:
 a debug line is a colour and a position, and `mesh.color` already carries the
 colour per copy for free.

 A script cannot name it. `three.AxesHelper` and its siblings set it themselves,
 and `MeshPass.set_material_side` refuses it — a line pipeline with a cull mode
 would be a pipeline built from a state nobody meant.
*>
const uint LINE_MATERIAL = 1;

<*
 Built-in depth-tested line material (index 2 of `MeshPass.materials`), over `LINE_DEPTH_STATE`.
*>
const uint LINE_MATERIAL_DEPTH = 2;

<*
 Whether a material index names one of the built-in line materials.
*>
fn bool is_line_material(uint material) => material == LINE_MATERIAL || material == LINE_MATERIAL_DEPTH;

<*
 Whether a material index names one of the immutable built-in materials.
*>
fn bool is_builtin_material(uint material) => material == DEFAULT_MATERIAL || is_line_material(material);

<*
 Where a material's uniforms begin in the push block.

 The mesh contract owns everything below this: `MESH_PUSH_FIELDS` ends with
 `draw` at 16+8, and the generator emits those fields first and in that order,
 then the material's own uniforms, so `check_push_block` passes on a generated
 module exactly as it does on the built-in one. The `$assert` is what makes this
 a derived number rather than a copied one, and it earned that twice: when
 `uv_transform` was added and this moved from 60 to 76, and when the whole mesh
 contract moved into `DrawRecord` and it fell to 24.
*>
const uint MATERIAL_PUSH_START = 24;

$assert MESH_PUSH_FIELDS[MESH_PUSH_FIELDS.len - 1].offset + MESH_PUSH_FIELDS[MESH_PUSH_FIELDS.len - 1].size
	== MATERIAL_PUSH_START : "the mesh push block moved; material uniforms no longer start where the template puts them";
$assert MATERIAL_PUSH_START + MATERIAL_UNIFORM_BUDGET
	== PUSH_BUDGET : "the material uniform budget and the push budget disagree";

// One `float4` — the width of an `animated` layer's tint-and-opacity uniform,
// which `Material.layer_params` reads out of the push block.
const uint LAYER_PARAMS_BYTES = 4 * (uint)float::size;

<*
 What `Material.table_pointer` holds when a material's uniforms fit the push
 block, which is almost every material.

 `uint::max` rather than zero, because zero is a real offset in a push block —
 the same hazard `NO_TEXTURE` is -1 for.
*>
const uint NO_TABLE_POINTER = uint::max;

<*
 One material: a pipeline to bind, and the bytes to push with it.

 `block` is laid out *as the push block itself* rather than as a list of values.
 Everything below `MATERIAL_PUSH_START` is overwritten per draw with the mesh's
 own push data; everything at or above it is the material's, written once when a
 uniform is set and memcpy'd straight out at record time. So setting a uniform
 costs a bounds check and a copy of at most 16 bytes, and drawing costs no
 per-uniform loop at all.

 `pipeline` is borrowed from `MeshPass.pipelines`, which hands out heap-boxed
 entries precisely so a live pointer survives the cache growing.

 ## Three fields are shaped around C3's zero fill

 A designated initializer leaves out what it does not name and C3 writes zero
 there, so every field here needs an answer to "what does a construction site
 that forgot me produce". There are three strategies in use, and which is right
 depends entirely on whether zero is a *legal value* of the field:

 - `texture` — zero is an ordinary texture index, so no encoding saves it.
 `NO_TEXTURE` is -1 and every construction site names the field, which makes
 forgetting possible on purpose: the mistake shows up as a wrong picture rather
 than being silently absorbed.
 - `uv_transform` — zero is a legal number but a meaningless *transform*, so the
 all-zero value is read as "unset" and the boundary refuses a script that tries
 to write one. Nobody has to remember anything.
 - `one_minus_opacity` — zero is both legal and meaningful (fully transparent),
 and the *common* case is the one that must be free. So the field stores the
 complement: zero fill spells opacity 1, and an opacity of exactly 0 is still
 representable rather than being stolen by a sentinel.

 The pattern: encode when zero is meaningful and the default is not zero; require
 naming when no encoding is honest.
*>
struct Material
{
	MeshPipeline* pipeline;
	// Which faces survive, as `material.side` chose them. Set at record time with
	// `vk::cmdSetCullMode` rather than baked into `pipeline`, so two materials
	// that differ only in their side share one `VkPipeline` and changing a side
	// builds nothing at all. `PipelineState` has the argument.
	vk::CullModeFlags cull;
	// The body the agent wrote, owned. Kept for `toJSON` and for the error message
	// when a uniform name does not resolve — "that material has no uniform called
	// X" is only actionable next to the source that declared them.
	String fragment;
	// The vertex body, owned, or an empty slice for a material that has none.
	// Kept for `toJSON` and for the same reason `fragment` is.
	String vertex;
	// Whether `fragment` cuts its own shape. Decided once, where the body arrives,
	// because `MeshPass.prepassed` asks it per bucket per frame and the body can be
	// kilobytes.
	bool fragment_discards;
	// Whether either body reads `s.time` / `v.time`. Such a material draws a
	// different picture on every frame the clock moves, with nothing else changing
	// — so it is what keeps the idle-frame skip from freezing it.
	bool reads_time;
	<*
	 What the body was assembled *from*: the uniform and sampler declarations, with
	 their names owned here.

	 Kept so the exporter can assemble the same module a second time with
	 `THREE_BAKE` set — see `render/bake.c3`. Reflection gives the offsets back but
	 not the widths and row counts they were generated from, so a bake that guessed
	 at the layout would put a script's uniform bytes in the wrong fields: the same
	 material, the same push bytes, a different picture, and nothing anywhere
	 saying so.

	 Empty for every material that is not a `ShaderMaterial`, which costs those two
	 zero slices and no allocation.
	*>
	MaterialUniform[] declared_uniforms;
	MaterialTexture[] declared_textures;
	// How far this material's vertex body can move a vertex, in world units.
	// 
	// A cull margin and nothing else. `build_draw_list` tests a mesh's own bounds
	// against the frustum, and those bounds describe the geometry as it was
	// uploaded — a body that pushes a vertex two metres out is drawing something
	// the box does not contain, so the draw is dropped while the displaced part is
	// still on screen. That reads as geometry vanishing at the edge of the view
	// and coming back when the camera turns.
	// 
	// Zero for every material without a vertex body, which is exactly right for
	// them. Deliberately not derived: nothing can read a bound out of an arbitrary
	// shader body, and a conservative guess would either cost draw calls
	// everywhere or be wrong in the one case it mattered.
	float bounds;
	// `material.map` — an index into `Assets.textures`, or `NO_TEXTURE` for
	// "whatever the mesh brought". Holds one reference to that slot for as long as
	// it names it; `MeshPass.set_material_map` is the only thing that moves it, so
	// the retain and the release cannot get out of step.
	// 
	// This must be set explicitly at every site that builds a `Material`. C3
	// zero-fills what a designated initializer leaves out, and zero is a perfectly
	// ordinary texture index — so a forgotten `.texture` does not render
	// untextured, it renders whatever the *first* image the table uploaded happens
	// to be. `NO_TEXTURE` is -1 rather than 0 so the mistake is possible to make;
	// a biased index-plus-one makes it impossible and makes every read arithmetic.
	int texture;
	// Every image this material holds past its base colour, indexed by binding.
	// Binding 0 is `texture` above and is not in here.
	// 
	// Two kinds of material fill it and neither knows about the other. A
	// `ShaderMaterial` puts the samplers its body declared here, at the bindings
	// the def generated. A material drawn by the built-in look puts its normal,
	// metallic-roughness and occlusion maps here, at the three bindings that
	// shader reserves — which are the same numbers, and cannot be confused,
	// because a binding is only ever resolved against the pipeline that declared
	// it. See `TextureSlots` and `MeshPass.set_material_slot`.
	TextureSlots textures;
	// `material.repeat` and `material.offset` — xy is how many times the texture
	// repeats across the surface, zw is where it starts.
	// 
	// All zeros means unset, and is read as the identity. Zero would otherwise be
	// a repeat of zero, which collapses a whole surface onto one texel — a black
	// or single-colour shape, on a material nobody gave a transform to. Rather
	// than require every construction site to remember,
	// `uv_transform_or_identity` treats the zero value as "none", and a script
	// that writes a zero repeat is refused by name at the boundary.
	float[4] uv_transform;
	// Which blend mode the material's pipeline was built with — `material.blend`
	// and `material.transparent`, decided once, at construction.
	// 
	// A copy of what `PipelineState.blend` already says, kept here because the two
	// readers cannot get at that: `Scene`'s draw ordering needs to know which
	// buckets are transparent without reaching into a `MeshPipeline`, and the
	// exporter needs it to write `alphaMode`.
	// 
	// There is no setter, unlike `cull`. Blending is baked into the pipeline on
	// this device, so changing it would mean re-acquiring — a device, a target and
	// the assembled source read back out of the cache — to save a script one line.
	// Building a new material is that line.
	BlendMode blend;
	// `material.opacity`, stored as 1 - opacity so the zero fill is the common
	// case.
	// 
	// A plain `opacity` field would make every forgotten initializer produce an
	// invisible material — geometry that does not render, on a material nobody
	// said anything about. A sentinel would have cost the one value a fade-out has
	// to reach.
	// 
	// Never read directly outside `Material.opacity`.
	float one_minus_opacity;
	// `material.roughness`, stored as `1 - roughness` for the same reason opacity
	// is stored as its complement: C3 zero-fills what an initializer leaves out,
	// and a *zero* roughness is a mirror — every material nobody said anything
	// about would come out as one.
	// 
	// Never read directly outside `Material.surface`.
	float one_minus_roughness;
	// `material.cullDensity`, stored as `1 - density` so zero-init defaults to 1.0 (keep all).
	float one_minus_cull_density;
	// Optional sliding-map tile-space anchor for deterministic GPU density thinning.
	bool cull_density_anchored;
	float[4] cull_density_pos;
	float[4] cull_density_turn;
	// `material.metalness` and `material.reflectance`, both 0 by default, so the
	// zero fill is already the right answer and neither needs inverting.
	// 
	// ## Why reflectance is 0 rather than the 4% that real dielectrics reflect
	// 
	// **For a material a script wrote**, reflectance stays 0 by default because
	// existing scenes were authored against a Lambert renderer and turning on a 4%
	// highlight would relight all of them. The physical value is one line away —
	// `material.reflectance = 0.5` — and off until asked for, just as shadows are.
	// 
	// **An imported material gets 0.5, and the difference is that the file states
	// it.** This used to read as "glTF has no reflectance, so applying the file's
	// would mean inventing it", which had the specification backwards: glTF fixes a
	// dielectric's F0 at 0.04 and gives no slot to say otherwise, so every material
	// in every file *is* one — 0.5 being Filament's spelling of that 4%. Nothing is
	// invented; the number is read off the format. `js/prelude/asset.js` is where
	// the import applies it, beside `metallicFactor` and `roughnessFactor`, which
	// are numbers a file states in the same way. `scene.environment` closed the
	// other half: a metal now has something to reflect, so a file that says it is
	// metallic can be drawn as one.
	float metalness;
	float reflectance;

	<*
	 `material.alphaTest` — the alpha below which a fragment is not drawn at all.

	 **Zero is off**, which is the zero fill and the right default: a cut-out is a
	 thing a leaf card and a chain-link fence ask for, and every other surface would
	 rather have the compare not happen.

	 What it is *not* is `opacity`. A blended material writes no depth and is sorted
	 back to front, which is what glass wants and what a thousand overlapping leaf
	 quads cannot afford; a cut-out stays opaque, keeps the depth test, and simply
	 has holes in it. That is also why this is the property that reaches the shadow
	 pass and `opacity` is not — see `MeshPass.casts_shadow`, and
	 `render/shadow.c3` for the second pipeline it costs.

	 It rides `DrawRecord.surface.w` rather than a flag of its own, which is why
	 there is no `FLAG_ALPHA_TEST`: the shaders compare against it and a zero can
	 never discard anything, so "off" and "on" are one code path and one pipeline
	 in the colour pass.
	*>
	float alpha_test;
	// `material.emissive` — the colour this surface gives off, **sRGB as the script
	// wrote it**, and 0 on every material nobody set one on. Black is "does not
	// glow", which is what the zero fill already says and what glTF's own default
	// `emissiveFactor` is.
	// 
	// Stored as written rather than decoded so the getter answers the colour that
	// was set; `Material.emissive_value` is where it becomes what the shader adds.
	float[3] emissive;
	// `material.emissiveIntensity`, stored as its complement for the reason
	// `one_minus_roughness` is: C3 zero-fills what an initializer leaves out, and a
	// strength of *zero* would make every material given an emissive colour and
	// nothing else glow black — a property that reads back what was written and
	// changes no pixel.
	// 
	// Not clamped above 1. A colour is a colour and this is how a lamp goes
	// brighter than white, exactly as `Light.color.w` does.
	// 
	// Never read directly outside `Material.emissive_value`.
	float one_minus_emissive_intensity;
	// `material.heightScale` less its default, for the complement's reason: the
	// zero fill has to mean the default, and a zero *depth* is a height map that
	// does nothing. Never read directly outside `Material.height_scale`.
	float height_scale_over_default;
	// `material.parallaxSteps`, the most a march takes. Zero is the default.
	uint parallax_steps;
	// `material.parallaxShadow`, 0 to 1 — how dark the relief shades itself
	// toward the sun. Zero, the fill, is off: it costs a second march.
	float parallax_shadow;
	char[PUSH_BUDGET] block;
	// The uniform table, when it did not fit the block. Empty for every material
	// whose uniforms fit — almost all of them — and then nothing below this line
	// costs anything.
	// 
	// A CPU shadow rather than the device buffer itself. `set_uniform` writes
	// here, and `MeshPass.prepare` copies it into that frame slot's table buffer
	// once per frame, which is what makes writing a uniform safe while frames are
	// in flight: the GPU may still be reading last frame's copy.
	// 
	// Laid out as the shader lays the table out, so the copy is one memcpy with no
	// per-uniform loop, and every offset in it came from reflection.
	char[] table;
	// Where in the push block the pointer to that buffer goes — the reflected
	// offset of `material_table` — or `NO_TABLE_POINTER` for a material with no
	// table. Cached rather than looked up per draw: `record` binds a material per
	// bucket, and a name scan there would be a scan per bucket per frame.
	uint table_pointer;
	// Where this material's table sits inside the frame's shared table buffer.
	// Assigned by `MeshPass.prepare` every frame, because a material collected and
	// reused moves.
	uint table_offset;
	// Whether this slot holds a material at all. False for a slot whose material
	// was collected, which stays in the list so every index ever handed out keeps
	// meaning what it meant — and is handed to the next `create_material` rather
	// than growing the list forever.
	// 
	// Never set at a construction site: `MeshPass.claim_slot` is the only thing
	// that makes a material live, so C3's zero-fill cannot produce a material that
	// is dead the moment it is built.
	bool alive;
	// Whether the script's handle has been given back — `material.dispose()`.
	// 
	// Not the same as dead. A material is collected when this is true *and* no
	// node still names it, the rule `texture.dispose()` already follows: giving
	// back a handle is a statement about the handle, and a mesh that is still
	// drawing with the material is not wrong for doing so.
	bool released;
	// What a `three.LayeredMaterial` *is*, beside what it compiled to. Empty for
	// every other material, including a hand-written `ShaderMaterial`.
	ScriptLayers script_layers;
	// `material.uvVariants` — one uv transform per copy, picked by `mesh.variant`.
	// `gpu/pipeline.c3`'s `UvVariant` is a row, and `DrawRecord.uv_variants` is
	// where these are copied to.
	// 
	// Held here rather than in `block` because a built-in material has no block to
	// hold it in: this is a property of every material and not only of the ones
	// that compiled something.
	// 
	// Zero rows is the quiet default, and the zero fill is already the right
	// answer — which is what lets every material that predates the feature carry
	// the field and change nothing.
	uint uv_variant_count;
	UvVariant[UV_VARIANTS] uv_variants;
	// `material.stochastic` — sample this material's maps through
	// `stochastic_sample` rather than straight, so a tiled surface stops having a
	// period. `shaders/surface.shady` is what it does.
	// 
	// False by default and the zero fill is the right answer, which matters more
	// here than usual: it is three taps instead of one on every map, so a
	// material that never asked for it must never pay for it.
	bool stochastic;
	// `material.castShadow = false` — this material's geometry stays out of the
	// sun's and the lamps' shadow maps, and still receives. A material and not a
	// node, because every copy of a mesh shares its material: no bucket splits.
	// Stored as the refusal so the zero fill is "casts", which every material that
	// predates it did.
	bool cast_shadow_off;
	// Ignore the mesh's own `base_color` RGB factor and use white instead (e.g. for baked textures).
	bool replace_base_color;
	// Opaque pass draw-order band (`RENDER_ORDER_MIN..RENDER_ORDER_MAX`, default 0; lower draws earlier).
	int render_order;
}

<*
 One layer of a stack a script described, as the host can still read it.

 `js/prelude/layers.js` turns a layer stack into a fragment body and a set of
 samplers, and that is all that would otherwise cross: `fragment` holds "the
 blend was a multiply" as shady text, and no reader on this side can get it back
 out. Without this record, a scene built with `new three.LayeredMaterial(...)`
 exports as a flat material while the *same stack loaded from a `.glb`* exports
 intact, because `scene/export.c3` can read that one out of the source document.

 ## Bindings and offsets rather than values

 A layer's images are named by sampler binding, not by device slot, and its
 animated tint by push offset, not by number. Both are live:
 `mat.layers[1].map = moss` writes through `setMaterialTexture` into
 `Material.textures`, and an animated tint writes through `setUniform` into
 `Material.block`. Storing the values here would mean a second copy every setter
 had to remember to update, and the one that forgot would export the image the
 material used to have.

 Nothing here retains anything. Every image a layer names is either
 `Material.texture` or one of `Material.textures`, both of which the material
 already holds a reference to for its whole life — which is what makes a binding
 safe to keep and a device slot not.

 A disabled layer never arrives: `LayeredMaterial` drops `enabled: false` before
 it generates anything.
*>
struct ScriptLayer
{
	// Owned. Empty for a layer the script did not name.
	String name;
	float[3] tint;
	float[3] emissive_factor;
	float opacity;
	// Bindings in this material's own pipeline, or 0 for "the layer has none".
	// Zero can mean that because binding 0 is the template's own `base_color_map`
	// and is never a declared sampler — `TextureSlots.at` refuses it for the same
	// reason.
	uint map_binding;
	uint normal_binding;
	uint emissive_binding;
	// The layer's *own* mask. Zero for a layer reading a channel of the stack's
	// shared mask, which is the ordinary case and the economy the extension's
	// per-layer channel field exists for.
	uint mask_binding;
	// The layer's metallic-roughness map and its height map, packed glTF's way and
	// read by `parallax_uv` respectively. Zero for a layer with neither, which is
	// most of them.
	uint mr_binding;
	uint height_binding;
	uint detail_binding;
	// Push-block offset of the `float4` holding this layer's tint and opacity for
	// a layer that asked to be `animated`, or -1 for one whose tint and opacity
	// were baked into the shader as literals. `Material.layer_params` reads it.
	int params_offset;
	// `gltf::LayerBlendMode`, `LayerMaskChannel` and `LayerMaskSource` ordinals,
	// passed through untranslated: naming them on both sides would be two tables
	// to keep in step with the extension's enum.
	uint blend_mode;
	uint mask_channel;
	uint mask_source;
	String mask_attribute; // owned; empty = COLOR_0
	bool invert;
	// What the layer said about how light behaves on it, as opposed to what colour
	// it is. Literals in the generated shader — there is no `animated` for these —
	// so unlike the tint they are what they were at construction and are read back
	// from here rather than from the push block.
	float metallic;
	float roughness;
	// The extension's own pair, kept apart. The shader carries their product and
	// nothing else; a file wants both, so this is where both survive.
	float bump_strength;
	float bump_distance;
	float height_blend;
	float height_offset;
	float detail_strength;
	float[2] detail_uv_scale;
	float[2] detail_uv_offset;
	float[2] uv_scale;
	float[2] uv_offset;
}

<*
 A script's whole layer stack.

 `present` is false for every material that is not a `LayeredMaterial`, so this
 costs a bool and an empty list on the rest.
*>
struct ScriptLayers
{
	bool present;
	// The mask several layers read a channel of, as a binding. Zero when no two
	// layers shared one — the mirror of `GpuLayers.mask_texture`, which the
	// importer arrives at by hoisting and the generator by declaring one sampler
	// for the whole stack.
	uint mask_binding;
	// The *base* material's normal map, as a binding, or zero.
	// 
	// Not a layer's — it is the one under all of them, and it is here rather than
	// on `Material` beside `texture` because a `LayeredMaterial` is the only thing
	// in this renderer that has one: the core materials have no normal map
	// property at all. `scene/export.c3` writes it as the glTF material's own
	// `normalTexture`.
	uint base_normal_binding;
	// The *base* material's height map and bump pair, which the extension puts
	// under its own `base` object because core glTF has no slot for either. Zero
	// and unread for a stack with no relief under it.
	uint base_height_binding;
	float base_bump_strength;
	float base_bump_distance;
	// The base material's metallic-roughness, occlusion and emissive maps, as
	// bindings, or zero. Written as the glTF material's own three maps.
	uint base_surface_binding;
	uint base_occlusion_binding;
	uint base_emissive_binding;
	List{ScriptLayer} layers;
}

<*
 The identity uv transform: repeat once, start at the corner.
*>
const float[4] UV_IDENTITY = { 1, 1, 0, 0 };

<*
 What to push for this material's uv transform.

 See `Material.uv_transform` for why an all-zero value is "unset" rather than a
 repeat of zero. Checked on the scale only: an offset with no scale is still a
 transform somebody asked for, and a zero *scale* is the only part that is never
 meaningful.
*>
fn float[4] Material.uv_transform_or_identity(&self)
{
	if (self.uv_transform[0] == 0 && self.uv_transform[1] == 0) return UV_IDENTITY;
	return self.uv_transform;
}

<*
 What `material.opacity` reads back as: `1 - one_minus_opacity`.

 The only reader of the stored field. Everything else asks through here, so the
 complement stays an implementation detail of the struct rather than something
 every call site has to remember to undo.
*>
fn float Material.opacity(&self)
{
	return 1.0f - self.one_minus_opacity;
}

fn float Material.cull_density(&self)
{
	return 1.0f - self.one_minus_cull_density;
}

<*
 The four numbers `DrawRecord.surface` carries, in its order: the three the
 specular term reads, and the cut-out threshold on the end.

 One accessor rather than four fields read directly, so the roughness complement
 is undone in exactly one place — `Material.opacity` is the same shape for the
 same reason.

 `alpha_test` is in here because it is in the *record*, not because it belongs
 with the specular term: `w` was the spare lane of a `float4` the record already
 carried, and a threshold that rides it costs no bytes and no second write.
*>
fn float[4] Material.surface(&self)
{
	return { 1.0f - self.one_minus_roughness, self.metalness, self.reflectance, self.alpha_test };
}

<*
 What this material gives off, in `DrawRecord.emissive`'s order — the colour
 times the intensity, which is the only form the shader wants.

 One accessor for `Material.surface`'s reason: the intensity complement is undone
 in exactly one place.
*>
fn float[4] Material.emissive_value(&self)
{
	float strength = 1.0f - self.one_minus_emissive_intensity;
	// **Decoded here and not in the shader**, unlike `mesh.color`, and the reason
	// is the intensity: the record carries one number per channel, so the colour
	// and the strength have to be multiplied together before they cross — and a
	// decode after that multiply would bend the strength as well as the colour.
	// `emissive` holds what the script wrote, which is what the getter answers.
	float[4] linear = srgb_to_linear_rgb({ self.emissive[0], self.emissive[1], self.emissive[2], 1 });
	return { linear[0] * strength, linear[1] * strength, linear[2] * strength, 0 };
}

<*
 `material.heightScale` — how deep the height map's relief is, in metres.
*>
fn float Material.height_scale(&self)
{
	return self.height_scale_over_default + DEFAULT_HEIGHT_SCALE;
}

fn uint Material.parallax_step_count(&self)
{
	return self.parallax_steps == 0 ? DEFAULT_PARALLAX_STEPS : self.parallax_steps;
}

<*
 The four numbers `DrawRecord.relief` carries: depth, most steps, self-shadow
 strength, and a spare.
*>
fn float[4] Material.relief(&self)
{
	return { self.height_scale(), (float)self.parallax_step_count(), self.parallax_shadow, 0 };
}

<*
 `material.emissiveIntensity` — how strongly the colour above is given off.
*>
fn float Material.emissive_intensity(&self)
{
	return 1.0f - self.one_minus_emissive_intensity;
}

<*
 `Material.texture` for a material that has none of its own.

 The mesh's texture is what such a material draws with, which is what every
 material did before `map` existed and is why a glTF's own materials still work
 unchanged: the file's image rides on the `GpuMesh`.
*>
const int NO_TEXTURE = -1;

<*
 The textures sitting in one shader's own sampler bindings.

 A struct rather than a field on `Material` because a post pass has exactly the
 same thing — samplers above the ones its template reserves, filled by name,
 bound every draw — and the bias below is not something two files should each
 know about.

 ## Indexed by the binding itself

 An array subscripted by `binding - <first>` is exact only while both kinds of
 shader reserve the same number of bindings, and they no longer do. Carrying the
 base into the accessors was the other option and is worse: it would have to be
 passed correctly at every call site, and a call site passing a material's base
 for a post pass would read a real texture out of the wrong slot rather than
 fault. Indexing by the absolute binding cannot be got wrong — a binding is the
 same number to everybody — at a cost of `MAX_SAMPLED_BINDINGS` ints per material
 instead of one.

 ## What is stored is the index plus one

 Zero is an ordinary texture index, and this is an *array*: requiring every
 construction site to spell it out, the way `Material.texture` is spelled out,
 would mean four entries at each of them, and the site that wrote three would
 bind whatever image the table uploaded first to the fourth. So this takes the
 third of `Material`'s three strategies — encode when zero is meaningful and the
 default is not zero. The zero fill means "nothing here", a real index `n` is
 stored as `n + 1`, and the arithmetic lives only in the two accessors below.
*>
struct TextureSlots
{
	int[MAX_SAMPLED_BINDINGS] stored;
}

<*
 Which texture is in one binding.

 The only reader of the bias, so nothing above this has to remember it was there.

 A binding outside the range answers `NO_TEXTURE` rather than faulting, which is
 the call `Assets.texture_at` makes about an unknown index and for the same
 reason: the caller is `record`, the answer picks an image, and white is a
 picture that is visibly wrong rather than a draw that does not happen.

 Binding 0 is refused in both kinds, which is what lets `sampler_binding_of`
 answer 0 for "no such sampler": it is the template's own in a material
 (`base_color_map`) and in a post pass (`prev`), reached through `material.map`
 and through the chain respectively, and never by name.

 @param binding : `The shader's own binding index, from its kind's first agent binding up.`
 @return `An index into Assets.textures, or NO_TEXTURE for a binding nothing was put in.`
*>
fn int TextureSlots.at(&self, uint binding)
{
	if (binding == 0 || binding >= MAX_SAMPLED_BINDINGS) return NO_TEXTURE;
	int stored = self.stored[binding];
	return stored == 0 ? NO_TEXTURE : stored - 1;
}

<*
 Puts a texture in one binding.

 The only writer of the bias. It takes no references and gives none back —
 retaining the new index and releasing the old one belongs to whoever has the
 `Assets` and a device to wait on, which is `MeshPass.set_material_texture` for a
 material and `PostPass.hold_textures` for a post pass. Writing through here
 directly leaks a reference.

 @param binding : `The shader's own binding index. Out of range is ignored.`
 @param texture : `An index into Assets.textures, or NO_TEXTURE to empty the binding.`
*>
fn void TextureSlots.set(&self, uint binding, int texture)
{
	if (binding == 0 || binding >= MAX_SAMPLED_BINDINGS) return;
	self.stored[binding] = texture == NO_TEXTURE ? 0 : texture + 1;
}

<*
 Which slot of the device-wide texture array a sampler name means.

 **Asked of the declaration list rather than of the reflected layout**, which is
 where this moved when a material's images stopped being descriptor bindings.
 `append_shady_textures` fills one `Textures` field per declared texture with
 `map_at(K)`, in declaration order from `MaterialBinding.FIRST_DECLARED` — and a table
 row leaves nothing in the module for reflection to find, so the list the def was
 handed is the only record of what K was. It is the same list, kept for the bake, and the same
 order the assembler read it in, so the two cannot disagree.

 One consequence worth stating: a texture a body declared and never sampled now
 resolves, where reflection used to drop it and this answered zero. A script that
 sets an image on a sampler its body ignores gets silence instead of a sentence —
 which is the better half of the trade, since the other case the sentence covered
 was a typo, and a typo is still a name this list does not hold.

 Zero means no, and can, because slot 0 is `material.map` and is reached through
 `MeshPass.set_material_map` rather than by name.

 A post pass is unchanged: its samplers are still bindings of its own set, and
 `sampler_binding_of` in `render/bind.c3` still reads them out of reflection.
*>
fn uint Material.binding_of_texture(&self, String name)
{
	foreach (i, texture : self.declared_textures)
	{
		if (texture.name != name) continue;
		return MaterialBinding.FIRST_DECLARED + (uint)i;
	}
	return 0;
}

<*
 Points a uniform at new values.

 The name is resolved through the pipeline's *reflected* push fields rather than
 through anything this side remembers, which makes the offsets right by
 construction. A name below `MATERIAL_PUSH_START` resolves — it is a real field —
 and is refused anyway, because writing `base_color` or `positions` through this
 door would corrupt a BDA pointer and crash in the driver rather than here.

 ## One row at a time, because a table is a column of them

 A uniform declared with rows is `float3 tint[4]` in the shader — one column of
 the material's table, selected per instance by `Surface.variant`. It is written
 a row at a time, so the caller needs no view of the whole column and
 `material.uniforms.tint[2] = [1, 0, 0]` is one crossing.

 The shape is stated rather than inferred, which is what keeps the width check
 exact: `field.size` alone cannot tell a `float4` from two `float2`s, so asking
 the caller for both numbers and requiring `width * rows` to be the reflected
 size refuses a caller that has the shape wrong instead of silently writing half
 a row.

 @param values : `One to four floats. Must match the width the shader declared.`
 @param row : `Which row of the column, 0 for a plain uniform.`
 @param rows : `How many rows the caller believes the column has. 1 for a plain uniform.`
 @return ? MATERIAL_UNIFORM_UNKNOWN : `No uniform of that name in this material.`
 @return ? MATERIAL_UNIFORM_WIDTH : `The shader declared a different number of components, a different number of rows, or the row is past the end.`
*>
fn void? Material.set_uniform(&self, String name, float[] values, uint row = 0, uint rows = 1)
{
	// A script's uniforms only, by tag rather than by offset: a uniform may share a
	// name with the mesh contract's own fields, and a table field's offset is
	// inside the table buffer, where zero is a real offset.
	ShaderField* field = self.pipeline.shader.uniform_of(name);
	if (field == null) return MATERIAL_UNIFORM_UNKNOWN~;

	uint width = (uint)(values.len * float::size);
	if (width == 0 || rows == 0 || row >= rows) return MATERIAL_UNIFORM_WIDTH~;
	if (field.size != width * rows) return MATERIAL_UNIFORM_WIDTH~;

	uint at = field.offset + row * width;
	if (field.indirect)
	{
		if ((sz)(at + width) > self.table.len) return MATERIAL_UNIFORM_WIDTH~;
		mem::copy(&self.table[at], values.ptr, width);
		return;
	}
	if (at + width > PUSH_BUDGET) return MATERIAL_UNIFORM_WIDTH~;

	mem::copy(&self.block[at], values.ptr, width);
}

<*
 Every uniform this material declared, in the order the shader laid them out.

 Reads the reflected push fields and drops the mesh contract's, the same cut
 `set_uniform` makes. Used by the JS side to build the accessors on
 `material.uniforms`: the uniforms are the shader's, so only the host knows them.
*>
fn void Material.uniform_fields(&self, List{ShaderField}* out)
{
	// Pushed and spilled alike: a table field is a uniform a script sets by name
	// exactly as a pushed one is. The pointer it hangs off is not a uniform.
	foreach (field : self.pipeline.shader.push_fields)
	{
		if (field.uniform) out.push(field);
	}
}

<*
 Gives this material somewhere to keep a uniform table, if its shader has one.

 Called once, wherever a material is built, and idempotent. Two things come out
 of the reflected layout and neither can be derived from the uniform list on this
 side — the pointer's offset in the push block, and how large the table is —
 because both are the compiler's answers rather than ours.

 A material whose uniforms fit the push block gets `NO_TABLE_POINTER`, an empty
 table and no allocation.
*>
fn void Material.bind_table(&self)
{
	self.table_pointer = NO_TABLE_POINTER;
	uint size = 0;
	foreach (field : self.pipeline.shader.push_fields)
	{
		if (field.indirect)
		{
			uint end = field.offset + field.size;
			if (end > size) size = end;
			continue;
		}
		if (!field.uniform && field.name == MATERIAL_TABLE_FIELD) self.table_pointer = field.offset;
	}

	if (self.table.len > 0) mem::free(self.table);
	self.table = { };
	if (size == 0) return;
	// Zero-filled, exactly as `block` is: a uniform nobody set reads zero, and
	// that is the same promise on both sides of the spill.
	self.table = mem::new_array(char, (sz)size);
}

<*
 Starts a script's layer stack, discarding whatever it had.

 Called by `setMaterialLayers`, once, before the layers themselves — the shape
 `add_material_layers`/`add_layer` has on the writing side.

 @param mask_binding : `The sampler several layers read a channel of, or 0 for a stack where no two share one.`
 @param base_normal_binding : `The base material's normal map, or 0. Written as the glTF material's own normalTexture rather than as any layer's.`
 @param base_surface_binding : `The base metallic-roughness map, or 0. Like the normal map, the glTF material's own.`
 @param base_occlusion_binding : `The base occlusion map, or 0.`
 @param base_emissive_binding : `The base emissive map, or 0.`
*>
fn void Material.begin_script_layers(
	&self,
	uint mask_binding,
	uint base_normal_binding = 0,
	uint base_height_binding = 0,
	float bump_strength = 1.0,
	float bump_distance = 1.0,
	uint base_surface_binding = 0,
	uint base_occlusion_binding = 0,
	uint base_emissive_binding = 0
)
{
	self.free_script_layers();
	self.script_layers.present = true;
	self.script_layers.mask_binding = mask_binding;
	self.script_layers.base_normal_binding = base_normal_binding;
	self.script_layers.base_height_binding = base_height_binding;
	self.script_layers.base_bump_strength = bump_strength;
	self.script_layers.base_bump_distance = bump_distance;
	self.script_layers.base_surface_binding = base_surface_binding;
	self.script_layers.base_occlusion_binding = base_occlusion_binding;
	self.script_layers.base_emissive_binding = base_emissive_binding;
	self.script_layers.layers.init(mem, 4);
}

<*
 Appends one layer. `layer.name` is copied.
*>
fn void Material.add_script_layer(&self, ScriptLayer layer)
{
	if (!self.script_layers.present) return;
	ScriptLayer copy = layer;
	copy.name = layer.name.len > 0 ? layer.name.copy(mem) : "";
	copy.mask_attribute = layer.mask_attribute.len > 0 ? layer.mask_attribute.copy(mem) : "";
	self.script_layers.layers.push(copy);
}

fn void Material.free_script_layers(&self)
{
	if (!self.script_layers.present) return;
	foreach (layer : self.script_layers.layers)
	{
		if (layer.name.len > 0) layer.name.free(mem);
		if (layer.mask_attribute.len > 0) layer.mask_attribute.free(mem);
	}
	self.script_layers.layers.free();
	self.script_layers = { };
}

<*
 A layer's tint and opacity, as they are *now*.

 The literal ones the generator baked in for a plain layer, and the live contents
 of the push block for one that asked to be `animated` — `ScriptLayer` says why
 the second is read here rather than remembered when it was set.

 @return `[r, g, b, opacity].`
*>
fn float[4] Material.layer_params(&self, ScriptLayer* layer)
{
	float[4] baked = { layer.tint[0], layer.tint[1], layer.tint[2], layer.opacity };
	if (layer.params_offset < 0) return baked;

	uint at = (uint)layer.params_offset;
	if (at + LAYER_PARAMS_BYTES > PUSH_BUDGET) return baked;

	float[4] live;
	mem::copy(&live, &self.block[at], LAYER_PARAMS_BYTES);
	return live;
}

<*
 Where a uniform's bytes sit in the push block, or -1.

 The read half of the resolution `set_uniform` does on every write, split out
 because a layer resolves its `animated` float4 once at construction and reads it
 many times afterwards. The same two refusals apply.
*>
fn int Material.uniform_offset(&self, String name)
{
	ShaderField* field = self.pipeline.shader.uniform_of(name);
	if (field == null || field.indirect) return -1;
	if (field.size != LAYER_PARAMS_BYTES) return -1;
	return (int)field.offset;
}

<*
 The declarations a material has to keep, copied out of the caller's slices.

 `MaterialUniform.name` and `MaterialTexture.name` are borrowed from whoever
 described the material — for a script that is a script string that dies with
 the call — so the names are copied too. `free_declarations` is the other half.
*>
fn MaterialUniform[] copy_uniform_declarations(MaterialUniform[] from)
{
	if (from.len == 0) return { };
	MaterialUniform[] made = mem::new_array(MaterialUniform, from.len);
	foreach (i, uniform : from)
	{
		made[i] = {
			.name = uniform.name.len > 0 ? uniform.name.copy(mem) : "",
			.components = uniform.components,
			.rows = uniform.rows,
		};
	}
	return made;
}

fn MaterialTexture[] copy_texture_declarations(MaterialTexture[] from)
{
	if (from.len == 0) return { };
	MaterialTexture[] made = mem::new_array(MaterialTexture, from.len);
	foreach (i, texture : from) made[i] = { .name = texture.name.len > 0 ? texture.name.copy(mem) : "" };
	return made;
}

fn void Material.free_declarations(&self)
{
	foreach (uniform : self.declared_uniforms) if (uniform.name.len > 0) uniform.name.free(mem);
	foreach (texture : self.declared_textures) if (texture.name.len > 0) texture.name.free(mem);
	if (self.declared_uniforms.len > 0) mem::free(self.declared_uniforms);
	if (self.declared_textures.len > 0) mem::free(self.declared_textures);
	self.declared_uniforms = { };
	self.declared_textures = { };
}

<*
 Whether a script wrote this material's shader: a fragment body, a vertex body,
 or both. Either one makes it a `ShaderMaterial`, since each fills a hole of the
 template and a body left empty keeps the template's own answer.
*>
fn bool Material.scripted(&self) => self.fragment.len > 0 || self.vertex.len > 0;

fn void Material.free(&self)
{
	if (self.fragment.len > 0) self.fragment.free(mem);
	if (self.vertex.len > 0) self.vertex.free(mem);
	self.free_declarations();
	if (self.table.len > 0) mem::free(self.table);
	self.table = { };
	self.free_script_layers();
	*self = { };
	// Not left at the zero fill. Zero is a perfectly ordinary texture index, and a
	// collected slot that read as naming texture 0 would have that slot released a
	// second time by `MeshPass.free`'s sweep at teardown.
	self.texture = NO_TEXTURE;
}
