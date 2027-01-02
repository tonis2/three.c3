<*
 The mesh pipeline: one pipeline, one descriptor layout, one push block — and
 none of the three declared by hand.

 The permutation explosion a material system usually brings is avoided by one
 trick: the texture binding is *always* present and carries a 1x1 opaque white
 image when the material has none, so an untextured mesh and a textured one are
 the same pipeline.

 ## The push block

 Mirrors the built-in shader's flat block exactly:

 frame        0     8      -> FrameBlock, one per frame in flight
 instances    8     8      -> Instance[], already offset to this bucket
 draw        16     8      -> DrawRecord*, this bucket's own = 24 bytes

 That table is `MESH_PUSH_FIELDS` below, and it is checked against the shader on
 every pipeline build. As a comment it would be exactly as good as a compiler
 invocation in a manifest. The compiler's reflection reports the real offsets out
 of the module that is about to run, so a field added to one side and not the
 other is a sentence at startup instead of geometry read at the wrong address.

 128 bytes is the budget and it is not a coincidence — it is the push constant
 size every Vulkan implementation is required to offer, so this pass can never be
 refused by a device. When something new wants to ride in here, it goes in a
 buffer instead.

 That rule has been obeyed twice. First, the old block spent 64 of its 128 bytes
 on a per-draw `mvp`, which left no room for the instance-array pointer
 instancing needs — so the view-projection and the lighting moved into a
 `FrameBlock` written once a frame and reached through one pointer. That is also
 what makes a *list* of lights free: four more of them is 128 bytes of a buffer
 rather than 128 bytes of a budget every material is competing for.

 Second, `DrawRecord`. The mesh contract had grown to 76 bytes across eight
 fields, every one per-draw and none able to move to a per-*frame* block, which
 left material uniforms 52 bytes and made every future vertex stream an argument
 about who pays for it. So the whole contract moved into a buffer and the push
 block carries its address: what is pushed is 24 bytes that never grow again, and
 what a stream costs is 8 bytes of a buffer sized by the frame's bucket count.

 ## The descriptor set layout is derived

 `shader/reflect.c3` reads the bindings out of the compiled module and this file
 hands them to `vkCreateDescriptorSetLayout` unchanged. Nothing here names
 `base_color_map` or knows it is a combined image sampler, which is what makes an
 agent-written `ShaderMaterial` possible: a shader that declares a different
 binding gets a layout for the binding it declared.
*>
module three;

import std::io;
import std::math;
import std::math::matrix;
import std::collections::list;
import vk;

excuse
	NO_SCALAR_BLOCK_LAYOUT,
	PUSH_BLOCK_TOO_LARGE,
	PUSH_BLOCK_MISMATCH,
	SHADER_BINDING_UNSUPPORTED,
	SHADER_TOO_MANY_SETS,
	SHADER_MISSING_ENTRY_POINT,
	SHADER_WORKGROUP_TOO_LARGE,
	SHADER_SUBGROUP_SIZE_UNSUPPORTED;

const uint FLAG_HAS_NORMALS = 1;
const uint FLAG_HAS_UVS     = 2;
const uint FLAG_HAS_COLORS  = 4;
// The bucket carries joints and weights, and the vertex shader poses it.
const uint FLAG_HAS_SKIN    = 8;
// The compute pass posed it before the render pass began, so the vertex shader
// reads `DrawRecord.posed` and blends nothing. Set by `render/pass.c3`, and never
// together with `FLAG_HAS_SKIN` — the two are the two skinning paths, not two
// halves of one.
const uint FLAG_PRESKINNED  = 16;

<*
 The three maps the built-in material carries past its base colour, as
 `shaders/material.shady` reads them.

 Set by `MeshPass.build_draw_records` from the material's own texture slots, one
 bit per slot, and read only by the built-in look: a scripted body numbers its
 samplers at the same bindings and decides for itself what to do with them, so
 these bits mean nothing to a `ShaderMaterial`.

 A bit rather than a comparison against the bound image, because every declared
 binding is written every draw and an empty one carries 1x1 white — which is the
 identity for occlusion and is a tilt and a mirror for the other two. The shader
 header has the long form.
*>
const uint FLAG_HAS_NORMAL_MAP              = 32;
const uint FLAG_HAS_METALNESS_ROUGHNESS_MAP = 64;
const uint FLAG_HAS_OCCLUSION_MAP           = 128;

<*
 `material.stochastic` — sample this material's maps through `stochastic_sample`
 rather than straight, so a tiled surface stops having a period.

 The one bit above that is *not* only the built-in look's: `material.shady` reads
 it for a body's base map too, which is why `map_flags` sets it before its own
 test for whether the built-in shader is drawing.
*>
const uint FLAG_STOCHASTIC                  = 256;
// Whether the material carries an emissive map of its own — the built-in
// look's `FLAG_HAS_EMISSIVE_MAP`. Zero on a material that glows a flat colour
// and on one that does not glow at all.
const uint FLAG_HAS_EMISSIVE_MAP            = 512;

<*
 This mesh's COLOR_0 is a layer mask rather than a tint, so the built-in look
 leaves it out of the albedo.

 Off the *mesh* and not off the material, like `FLAG_HAS_COLORS` beside it and
 unlike the four map bits: what the attribute means was decided by whoever painted
 it, and `Assets.upload_primitive` reads that off the glTF material the primitive
 names — a material carrying `CUSTOM_materials_layers` masks its layers with
 channels of this stream. A stack with no layers left in it counts too, because
 the paint is on the mesh either way and the alternative is a rainbow.
*>
const uint FLAG_COLORS_ARE_MASK             = 1024;
// Whether the material carries a height map — `material.heightMap`, which the
// built-in look ray-marches for parallax occlusion. `DrawRecord.relief` holds
// how deep and how many steps.
const uint FLAG_HAS_HEIGHT_MAP              = 2048;

<*
 This bucket's mesh carries a TANGENT stream the vertex stage can use, so the
 normal map's frame is the one the file was baked in rather than one rebuilt per
 pixel from derivatives.

 Off the *mesh*, like `FLAG_HAS_COLORS`. Clear on a pre-skinned bucket and on a
 soft body: the compute pass poses positions and normals only, so there is no
 tangent to read there and the fragment stage falls back to the derivative frame.
*>
const uint FLAG_HAS_TANGENTS                = 4096;

<*
 This mesh's v runs *down* the image, which is glTF's convention and the one a
 mesh read out of a file has. A generated shape and anything a script builds are
 three.js's, where v runs up.

 Only the derivative normal-map frame reads it: that frame is built from the uv's
 own gradients, so which way v points decides which way the map's green channel
 does. A mesh with TANGENT has the answer baked and never asks.
*>
const uint FLAG_UV_V_DOWN                   = 8192;

<*
 Drawn with blending, so the alpha the shader works out is coverage. Without it
 the mesh writes alpha 1: an opaque mesh covers what is behind it, which
 passthrough reads from the scene image's alpha.
*>
const uint FLAG_BLENDED                     = 16384;

<*
 The mesh carries a dedicated `COLOR_1` vertex-mask stream in `draw.mask_colors`.
*>
const uint FLAG_HAS_MASK_COLORS             = 32768;

<*
 `Instance.pose` is an offset in matrices with a selector in its top bit.

 Set means this frame's live palette — a character posed from its bone nodes, so
 a script can drive a look-at or an IK chain. Clear means the asset's baked table,
 which is every character that is just playing a clip.

 One bit rather than a second field or a second bucket. A palette pointer per
 bucket would force a live character and a baked one that share a mesh and a
 material into two draw calls — and the whole reason the pose is a buffer is that
 they should not be.
*>
const uint POSE_LIVE = 0x80000000;

// The size every implementation must offer. Treated as a budget, not a limit to
// grow into.
const uint PUSH_BUDGET = 128;

// The entry points `shaders/mesh.shady` is required to contain, and the stages
// compiled for. Named rather than discovered — see `compile_shader`.
const ShaderEntry[*] MESH_ENTRIES = {
	{ "vertexMain", STAGE_VERTEX },
	{ "fragmentMain", STAGE_FRAGMENT },
};

// `shaders/skin.shady`'s one entry point. A compute module has no fragment stage
// and no attachment formats, which is most of why it gets its own pipeline type
// rather than a flag on the mesh one.
const ShaderEntry[*] SKIN_ENTRIES = {
	{ "computeMain", STAGE_COMPUTE },
};
const ShaderEntry[*] CLUSTER_ENTRIES = { { "computeMain", STAGE_COMPUTE } };
const uint CLUSTER_X = 16;
const uint CLUSTER_Y = 9;
const uint CLUSTER_Z = 24;
const uint CLUSTER_LIGHT_CAPACITY = 64;

<*
 `shaders/shadow.shady`'s one entry point.

 One, and a vertex one. A depth-only pipeline needs no fragment stage — there is
 nothing to write but the depth the rasteriser already produced — so this list
 has a single element and `MeshPipeline.init_shadow` builds a pipeline with one
 `VkPipelineShaderStageCreateInfo`. That is also why the entry list is a
 parameter of `build_layouts` rather than a constant inside it: `MESH_ENTRIES`
 would fail this module for missing a `fragmentMain` it is right not to have.
*>
const ShaderEntry[*] SHADOW_ENTRIES = {
	{ "vertexMain", STAGE_VERTEX },
};

<*
 The cut-out module's own entry names, for the shady side.

 The vertex entry is spelled differently because the shady module carries
 `shaders/shadow.shady` whole: its depth-only `vertexMain` is in the module too,
 and two entry points of one stage cannot share a name. Entry names are how the
 host tells the stages apart, so the pipeline is held to and linked under the
 names `shaders/shadow_cutout.shady` declares and never picks up the shared
 depth-only entry by mistake.
*>
const ShaderEntry[*] SHADOW_CUTOUT_SHADY_ENTRIES = {
	{ "cutoutVertexMain", STAGE_VERTEX },
	{ "fragmentMain", STAGE_FRAGMENT },
};

// The workgroup size `skin.shady` declares. Here so the dispatch and the shader
// cannot drift: one thread per (instance, vertex), rounded up to whole groups,
// and the shader drops the tail itself.
const uint SKIN_WORKGROUP = 64;

<*
 The CPU registry's explicit safety ceiling. GPU storage is variable-length.
*>
// CPU-side safety ceiling. Lights are uploaded through a device-address buffer;
// this is not part of the shader ABI and no longer controls shader loop storage.
const uint MAX_LIGHTS = 256;

<*
 One light, as the three shading shaders declare it.

 **Light zero is the sun.** `render/shadow.c3` fits the directional map around
 it. Point lights use the separate opt-in six-face array in that file.
*>
struct Light
{
	// xyz surface-to-light in world space, w the range. Not normalized: the shaders
	// normalize on read, so a script's magnitude has never meant anything, and
	// normalizing at the door would answer `three.light.direction` with numbers
	// nobody wrote.
	// 
	// **`w` is what kind of light this is, and 0 is directional** — the value every
	// light carried when this field was unused, so nothing in the wire format moved
	// to make room and a scene written against four suns is the scene it was. Above
	// zero, `xyz` is a world *position* and `w` is how far the light reaches, in
	// metres. `light_toward` in `shaders/lighting.shady` is the one function that
	// unpacks it.
	float[4] direction;
	// rgb the light's colour, linear. w its intensity, which the shader multiplies
	// in — so a colour stays a colour a picker can produce and a light can still be
	// brighter than white.
	float[4] color;
	// Area-light axes and half extents. Zero for punctual lights.
	float[4] area_right;
	float[4] area_up;
	// x stable registry id, y shadow-view index, z kind, w flags.
	// Kind 0 is directional, 1 point, 2 rectangle and 3 disk. In w the low 16 bits
	// are the requested shadow size, bits 16-17 the shadow mode and bit 18
	// `light.baked` — see `render/shadow.c3`.
	uint[4] meta;
}

<*
 Light zero and the shadow view it casts through, copied out of `lights` and
 `shadow_views` into `FrameBlock`. Every lit fragment reads both, and there each
 is one load from the push block rather than the end of a chain of pointers,
 which cost the Quest table 0.3 ms a frame.

 The fields themselves rather than a `Light` and a `ShadowGpuView`: those are
 address blocks, and a block can't hold another by value.
*>
struct FrameSun
{
	float[4] direction; // as `Light`
	float[4] color;
	uint[4] meta;
	// As `ShadowGpuView`, and all zero for a sun that casts no shadow: `params.w`
	// zero reads as fully lit.
	Matrix4f view_projection;
	float[4] atlas;
	float[4] params;
	float[4] plane_x;
	float[4] plane_y;
	float[4] plane_z;
}

<*
 One joint's rigid transform plus uniform scale, pre-decomposed on the CPU.

 Two `float4`s (32 bytes, 16-byte aligned), giving identical scalar and std430
 layout on mobile tilers and halving palette bandwidth vs 4x4 matrices.
*>
struct SkinJoint
{
	float[4] rot;       // unit quaternion (x, y, z, w)
	float[4] pos_scale; // xyz translation, w uniform scale (0 hides bone)
}

<*
 Per-instance animated material overrides driven by `KHR_animation_pointer`.

 Written per animated node per frame by `MeshPass.write_material_anims` and
 pointed at by `FrameBlock.material_anims`. An instance names its entry with
 `Instance.mat_anim` (plus one; zero means no override), so two copies of one
 mesh animating at different phases stay in one instanced draw call.
*>
const uint MAT_ANIM_UV         = 1;
const uint MAT_ANIM_BASE_COLOR = 2;
const uint MAT_ANIM_EMISSIVE   = 4;
const uint MAT_ANIM_ROUGHNESS  = 8;
const uint MAT_ANIM_METALLIC   = 16;

struct MaterialAnim
{
	// Precomposed 2x3 affine KHR_texture_transform matrix (scale, rotation, offset):
	// u' = uv.x * uv_row0.x + uv.y * uv_row0.y + uv_row0.z
	// v' = uv.x * uv_row1.x + uv.y * uv_row1.y + uv_row1.z
	float[4] uv_row0;
	float[4] uv_row1;
	float[4] base_color; // linear RGBA when `flags & MAT_ANIM_BASE_COLOR`
	float[4] emissive;   // linear RGB * strength (w unused) when `flags & MAT_ANIM_EMISSIVE`
	float[4] surface;    // x roughness, y metallic, zw unused
	uint flags;
}

<*
 What every draw in a frame shares. One per frame in flight, written before
 recording and read through `MeshPush.frame`.
*>
struct FrameBlock
{
	Matrix4f view_projection;
	// x the ambient floor, y how many of `lights` are lit this frame,
	// z game clock seconds (`s.time` / `v.time`), w unused.
	float[4] lighting;
	// This frame's live joint poses — `MeshPass.write_live_poses`. Zero in a
	// frame with no live character.
	// 
	// Here rather than in the draw record, and that is the field's whole argument:
	// the record is per bucket, and a single palette pointer there would split a
	// live character away from the baked copies it shares a mesh and a material
	// with. One buffer per frame keeps them in one draw.
	SkinJoint* live_poses;
	<*
	 The light's own view-projection, as `render/shadow.c3` fitted it this frame.

	 Identity in a frame with no shadow pass, and unread in one — `shadow[3]` is
	 what says which. Written here rather than pushed because both ends need it and
	 they are different pipelines: `shaders/shadow.shady` rasterises the map with
	 it and both shading shaders read the map back with it, so one fit reaching one
	 buffer is what keeps the two from disagreeing.
	*>
	Matrix4f light_view_projection;
	<*
	 x texel size in uv, y depth bias in ndc, z normal offset in world units,
	 w intensity — and w is zero when no shadow pass ran this frame.

	 One number for "off" and for "as dark as the shadows are" because the shader
	 cannot tell the two apart and should not have to: an intensity of zero and a
	 white 1x1 map are both "nothing is occluded".
	*>
	float[4] shadow;
	<*
	 The debug view, as `three.debug.view` set it. x is the mode — 0 draws the
	 scene, 1 the shadow factor, 2 what the shadow lookup would read — and yzw are
	 room for a view that needs an argument.

	 A whole float4 for one number, because the block is already aligned to one: a
	 scalar here costs the same sixteen bytes and would have to be repacked the
	 first time a second view wanted a parameter.
	*>
	float[4] debug;
	<*
	 Where the camera is, in world space, and in w the exposure a display
	 variant's tone curve applies (`SceneTone`).

	 The position is read by the specular term and by nothing else — a highlight
	 is the one thing in a shading body that depends on which way the surface is
	 being looked at, and inverting `view_projection` per fragment to recover it
	 would be work for a value the CPU already has.
	*>
	float[4] camera;
	<*
	 The sky, as the surfaces that reflect it need it.

	 x  intensity, and **zero means there is no environment** — the one number
	 the shading branches on, so a scene with no sky and a scene whose sky
	 is turned all the way down are the same frame.
	 y  rotation about world Y in radians, the same angle `shaders/sky.shady`
	 turns the background by. One number in one place, or a metal would
	 reflect a sky pointing somewhere else than the one on screen.
	 z  the highest mip level of the environment image, which is what turns
	 `roughness` into a blur.
	 w  unused.

	 Beside `camera` rather than folded into its spare `w`, for the reason the
	 debug view is a whole `float4`: the block is aligned to sixteen bytes
	 already, so this costs nothing a scalar would not, and packing two unrelated
	 things into one vector is how the second one ends up in the wrong shader.
	*>
	float[4] environment;
	<*
	 The frame's lights, `lighting[1]` of them, light zero first. The rest of the
	 array is whatever was there last frame and no loop reaches it.

	 **At the end of the block deliberately.** Every field above kept the offset it
	 had when there was one light, and `shaders/shadow.shady` reads
	 `light_view_projection` at 88 by that offset rather than by name.
	*>
	Light* lights;
	<*
	 This frame's morph weights — `MeshPass.write_morph_weights`. Zero in a frame
	 where nothing morphs, which is almost every frame of almost every project.

	 Here rather than in the draw record for `live_poses`' reason exactly: the
	 record is per bucket, and a weight pointer there would split a morphing copy
	 of a mesh away from the copies of it that are not morphing. One buffer per
	 frame keeps them in one draw.

	 **After `lights` rather than beside `live_poses`**, which is the rule the
	 comment above states: every field keeps the offset it had, so
	 `shaders/shadow.shady` goes on reading `light_view_projection` at 88 by that
	 offset and nothing had to be recompiled to agree.
	*>
	float* morph_weights;
	<*
	 The world itself as a light — `three.light.world`. xyz linear rgb, w unused.

	 Added under the shading rather than lerped into it, which is what makes it
	 Blender's world colour and not a second `lighting.x` — `Lighting.world` in
	 `render/pass.c3` carries the argument.

	 **After `lights` and after `morph_weights`**, for the rule the two comments
	 above state: every field keeps the offset it had, so `shaders/shadow.shady`
	 goes on reading `light_view_projection` at 88 by that offset.
	*>
	float[4] world;
	<*
	 Point-light cube-shadow parameters. x is one texel in a cube face, y is the
	 depth bias, z is shadow intensity and w is nonzero when the cube array is
	 live. Kept after the established block so every older field retains its
	 offset.
	*>
	float[4] point_shadow;
	Matrix4f inverse_view_projection;
	float[4] ambient_occlusion;
	// Device address of the unified shadow-view table, or zero when none cast.
	ShadowGpuView* shadow_views;
	uint* cluster_counts; // one count per cluster
	uint* cluster_indices; // fixed-stride lists
	uint[4] cluster_grid; // xyz dimensions, w per-cluster capacity
	float[4] cluster_screen; // target width and height, then near and far
	float[4] view_rect; // this view's x, y, width and height in target pixels
	// The directional lights besides light zero, so the light loop need not scan
	// `lights` for them: x is one more than how many of yzw hold one. 0, which a
	// frame block that never filled it reads, scans every light instead.
	uint[4] directional_lights;
	FrameSun sun;
	// This frame's per-instance animated material overrides — `MeshPass.write_material_anims`.
	// Zero when no node has an active material pointer animation.
	MaterialAnim* material_anims;
}

<*
 One vertex as the compute pass leaves it: posed, in the character's own space.

 Interleaved, unlike the geometry streams, because one thread writes both halves
 and one thread reads them — see the declaration `abi.c3` emits from this struct.
*>
struct SkinnedVertex
{
	Vec3 position;
	Vec3 normal;
}

<*
 One vertex's displacement for one morph target, as `shaders/skinning.shady`
 reads it.

 **Displacements and not positions**, which is what glTF stores and the only form
 that composes: a face with a smile target and a blink target has to be able to do
 both at once, and adding two absolute positions is not a face.

 Interleaved for `SkinnedVertex`'s reason and the same 24 bytes: one lane reads
 both halves. A target with no NORMAL accessor gets zeroes here rather than a
 second flag — the sum is a displacement either way, and adding zero is cheaper
 than branching per target per vertex.
*>
struct MorphDelta
{
	Vec3 position;
	Vec3 normal;
}

<*
 One row of a material's per-copy uv table, as `variant_uv` in
 `shaders/mesh.shady` reads it.

 A `float4` on the wire because that is what a table of anything is on this side
 of it, and the last two are small integers carried as floats rather than a
 second array of a second type for four bits' worth of meaning.
*>
struct UvVariant
{
	// Slides the map, in the mesh's own uv units — one whole face per unit, which
	// `uv_transform` then scales into however many tiles that is.
	float offset_u;
	float offset_v;
	// Quarter turns about the middle of the face, 0 to 3, masked in the shader so
	// a fourth turn is the identity rather than a read off the end of anything.
	float turns;
	// 1 mirrors u, 2 mirrors v, 3 both.
	float flip;
}

// How many rows a material's uv variant table may have.
//
// Eight because a wall wants more than four and a record that is mostly table has
// stopped being a record — the whole table is 128 bytes per bucket per frame,
// which is what the number is really trading. A script wanting a thousand
// variations wants `s.variant` and a body, or a different feature.
const uint UV_VARIANTS = 8;

<*
 One bucket's geometry and surface, as `DrawRecord` is declared to the shader.

 Written per bucket per frame into a host-visible buffer, which is the difference
 between this and everything above it: `FrameBlock` is one per frame and
 `Instance` is one per copy, and this is one per *draw*. `MeshPass.record` fills
 it as it walks the buckets and pushes the address of the one it just filled.

 Scalar layout, so it packs the way the C3 struct does — 8-byte pointers, then
 two float4s at 4-byte alignment, then the flags:

 positions       0     8
 normals         8     8
 uvs            16     8
 colors         24     8
 joints         32     8
 weights        40     8
 palette        48     8
 posed          56     8
 morph          64     8
 base_color     72    16
 flags          88     4
 skin_stride    92     4
 morph_targets  96     4
 uv_transform  100    16
 surface       116    16
 uv_variant_count
               132     4
 uv_variants   136   128    = 264, which is already the struct's own eight-byte
 alignment and so has no tail padding left to spend

 The stride between records is this struct's size, decided on the C3 side alone:
 the shader is handed a pointer to one record and never indexes past it, so no
 reflected array stride for `DrawRecord` is part of the wire format the way the
 field offsets are.
*>
// How many bindings a draw carries a texture index for. Covers every binding
// either template can declare (`MAX_SAMPLED_BINDINGS`) with room over it, so
// raising `MATERIAL_TEXTURE_LIMIT` does not move the wire format.
const uint DRAW_TEXTURE_INDICES = 24;

struct DrawRecord
{
	Vec3* positions;
	Vec3* normals;
	Vec2* uvs;
	Vec2* lightmap_uvs;
	// glTF's COLOR_0, read only by a material body — see `shaders/mesh.shady`. The
	// first field added since the record replaced the push block, and the whole of
	// what it cost is this line and 8 bytes per bucket per frame.
	Vec4* colors;
	// glTF's JOINTS_0 and WEIGHTS_0, and the asset's baked joint matrices — the
	// three fields this record exists to make possible. They cost 24 bytes of a
	// buffer sized by the frame's bucket count, and nothing at all from the 128 the
	// material uniforms are still spending.
	uint[<4>]* joints;
	Vec4* weights;
	SkinJoint* palette;
	// Where the compute pass wrote this bucket's posed vertices, or zero.
	// One copy of the mesh per instance.
	SkinnedVertex* posed;
	// This mesh's morph target displacements, or zero — `morph_targets` blocks of
	// `vertex_count` each. Per bucket because the geometry is: which targets exist
	// is a property of the mesh, and how much of each is applied is a property of
	// the copy and lives on the instance.
	MorphDelta* morph;
	float[4] base_color; // rgb albedo factor, a material alpha
	uint flags;
	// The mesh's vertex count, and the stride two readers need: between one
	// instance's posed copy and the next under `FLAG_PRESKINNED`, and between one
	// morph target's block of displacements and the next under `morph_targets`.
	// Zero when neither is running.
	uint skin_stride;
	// How many blocks `morph` holds, and so how many weights this bucket's
	// instances index. Zero on every mesh without targets, which is the shader's
	// whole test for whether to run the loop at all.
	uint morph_targets;
	// xy repeat, zw offset — `material.repeat` and `material.offset`, applied to
	// the uv before the sample. Added when it turned out that a surface mapping its
	// texture exactly once makes texel density a function of how big the mesh is:
	// `examples/village` covered its ground with 484 separate plane meshes purely
	// so one 128px grass texture would not stretch across 132 units.
	float[4] uv_transform;
	// x roughness, y metalness, z reflectance, w unused — `material.roughness`,
	// `.metalness` and `.reflectance`, which is everything the specular term reads
	// off a material.
	// 
	// Here rather than in a material's uniforms for `uv_transform`'s reason: only a
	// ShaderMaterial has uniforms, and the surface most likely to want a highlight
	// is a `MeshLambertMaterial` on a floor.
	float[4] surface;
	// How many of `uv_variants` this material declared. **Zero is the whole test**:
	// a material nobody asked for one, and every material written before there were
	// any, arrives here as zero and neither shader looks at the table.
	uint uv_variant_count;
	// `material.uvVariants` — one uv transform per copy, picked by
	// `Instance.variant`, applied to the mesh's own uv before `uv_transform`
	// scales it. `variant_uv` in `shaders/mesh.shady` is what a row means.
	// 
	// Here for `uv_transform`'s reason once more, and the reason has not worn out:
	// the surface most likely to be a row of one shape wearing one picture is a
	// kit piece on the built-in pipeline, and only a ShaderMaterial has uniforms
	// to put a table in.
	UvVariant[UV_VARIANTS] uv_variants;
	// rgb what this surface gives off regardless of any light — `material.emissive`
	// times `material.emissiveIntensity`, linear. w unused.
	// 
	// Here for `surface`'s reason: a glowing lamp, a screen and a rune are wearing
	// the built-in material far more often than a ShaderMaterial, and only a
	// ShaderMaterial has uniforms to put a colour in.
	float[4] emissive;
	<*
	 One slot of the device-wide texture array per binding — see `TextureTable`.

	 **Indexed by the binding itself**, exactly as `TextureSlots` is and for the
	 same argument: a binding is the same number to everybody, so nothing has to
	 carry a base around and no call site can pass the wrong one. Binding 0 is the
	 material's map or the mesh's, and 5..16 are whatever the body declared.

	 A `uint` each rather than u16 pairs. The row is per *bucket* — 788 of them in
	 the Evil Forest against 3406 instances — so this is 76 KB a frame, and a
	 direct `uint` load avoids a shift and mask per texture fetch.

	 Every entry a material did not fill is the white fallback's own slot, so a
	 shader never tests for "no texture". Nothing samples through this yet.
	*>
	uint[DRAW_TEXTURE_INDICES] texture_index;

	// The tallest uniform table column this material declared, and **carried
	// rather than compiled in**: the uv table's height arrives the same way
	// (`uv_variant_count` above) and there is no reason for two tables that mean
	// the same thing to be clamped by two different mechanisms. A body indexing
	// `s.uniforms.palette[s.variant]` is in range because `fragmentMain` clamped
	// the row against this.
	//
	// At least one, so the clamp's subtraction cannot wrap on a material with no
	// tables at all.
	uint material_rows;
	// x the height map's depth in metres, y the most march steps, z the sun
	// self-shadow strength, w unused — `material.heightScale`, `.parallaxSteps`
	// and `.parallaxShadow`. Read only under `FLAG_HAS_HEIGHT_MAP`.
	float[4] relief;
	// glTF's TANGENT — xyz the direction along +u, w the handedness (+1 or -1) —
	// or zero. Read under `FLAG_HAS_TANGENTS` only. Last in the record so that no
	// offset a hand-written shader may have counted on has moved.
	Vec4* tangents;
	// glTF's COLOR_1 vertex-mask stream, or zero. Read under `FLAG_HAS_MASK_COLORS`
	// so `COLOR_0` can carry an albedo tint simultaneously.
	Vec4* mask_colors;
}

struct MeshPush
{
	FrameBlock* frame;
	Instance* instances; // already offset to this bucket's first
	DrawRecord* draw; // this bucket's own
}

struct ShadowPush
{
	FrameBlock* frame;
	Instance* instances;
	DrawRecord* draw;
	// Nonzero draws each view with its own frame block's camera rather than
	// `projection`: a multiview depth pass, where one push serves both eyes.
	uint view_cameras;
	uint padding;
	Matrix4f projection;
}

<*
 What one compute-skinning dispatch is handed, as `shaders/skin.shady` reads it.

 Its own 128 bytes. A compute pass has no material and no uniforms appended to
 the tail, so this can be eleven fields where the draw path had to move its
 geometry contract into a buffer to make room.
*>
struct SkinPush
{
	Vec3* positions;
	Vec3* normals;
	uint[<4>]* joints;
	Vec4* weights;
	Instance* instances; // already offset to this bucket's first
	SkinJoint* baked; // the asset's table
	SkinJoint* live; // this frame's live palette
	SkinnedVertex* output; // this bucket's slice
	// The same pair the draw path carries, for the same reason: a character routed
	// through the compute pass has to morph exactly as one left in the vertex
	// shader does, or turning `skinning: 'compute'` on changes how it looks.
	MorphDelta* morph; // or zero
	float* morph_weights; // this frame's, or zero
	uint vertex_count;
	uint instance_count;
	uint flags;
	uint morph_targets;
}

struct ClusterPush
{
	Light* lights;
	uint* counts;
	uint* indices;
	uint* overflow;
	Matrix4f view_projection;
	uint light_count;
	float[4] camera_near; // xyz eye, w near
	float far_plane;
}

<*
 Frame-wide camera, cull-volume, and software occlusion pyramid state read by GPU
 compute culling passes (`shaders/cull_clusters.shady` and `shaders/cull_instances.shady`).
*>
struct CullFrame
{
	Vec4[6] planes0;
	Vec4[6] planes1;
	Matrix4f vp0;
	Matrix4f vp1;
	float[4] eye0;
	float[4] eye1;
	Vec4[MAX_CULL_VOLUMES] vol_center;
	Vec4[MAX_CULL_VOLUMES] vol_params;
	float* occ_pyramid;
	uint view_count;
	uint occ_view_count;
	uint _pad0;
	uint _pad1;
}

<*
 One `(bucket, instance)` cluster-culling job read by `shaders/cull_clusters.shady`
 in a single unified dispatch. 64 bytes, 8-byte aligned.
*>
struct CullClusterJob
{
	MeshCluster* clusters;
	uint* src_indices;
	uint* dst_indices;
	uint* indirect_cmd;
	Instance* instance;
	uint cluster_base;
	uint cluster_count;
	uint flags;
	uint vol_slot;
	float margin;
	uint _pad0;
}

$assert CullClusterJob::size == 64 : "CullClusterJob moved off its pinned 64-byte layout";

struct CullClusterPush
{
	CullFrame* frame;
	CullClusterJob* jobs;
	uint* culled_counter;
	uint job_count;
	uint total_clusters;
}

struct CullInstancePush
{
	CullFrame* frame;
	Instance* src_instances;
	Instance* dst_instances;
	uint* indirect_cmd;
	uint* culled_counter;
	float[4] local_sphere;
	float[4] density_params;
	float[4] map_turn;
	uint instance_count;
	uint flags;
	uint vol_slot;
	uint _pad0;
}

const PushFieldLayout[*] CLUSTER_PUSH_FIELDS = {
	{ "lights", 0, 8 }, { "counts", 8, 8 }, { "indices", 16, 8 }, { "overflow", 24, 8 },
	{ "view_projection", 32, 64 }, { "light_count", 96, 4 },
	{ "camera_near", 100, 16 }, { "far_plane", 116, 4 },
};

const PushFieldLayout[*] CULL_CLUSTER_PUSH_FIELDS = {
	{ "frame", 0, 8 }, { "jobs", 8, 8 }, { "culled_counter", 16, 8 },
	{ "job_count", 24, 4 }, { "total_clusters", 28, 4 },
};

const PushFieldLayout[*] CULL_INSTANCE_PUSH_FIELDS = {
	{ "frame", 0, 8 }, { "src_instances", 8, 8 }, { "dst_instances", 16, 8 },
	{ "indirect_cmd", 24, 8 }, { "culled_counter", 32, 8 },
	{ "local_sphere", 40, 16 }, { "density_params", 56, 16 }, { "map_turn", 72, 16 },
	{ "instance_count", 88, 4 }, { "flags", 92, 4 }, { "vol_slot", 96, 4 }, { "_pad0", 100, 4 },
};

$assert ClusterPush::size <= PUSH_BUDGET : "the cluster push block outgrew the 128 bytes every device must offer";
$assert @layout_matches(ClusterPush, CLUSTER_PUSH_FIELDS) : "ClusterPush no longer lays out the way CLUSTER_PUSH_FIELDS says";
$assert CullClusterPush::size <= PUSH_BUDGET : "CullClusterPush outgrew 128 bytes";
$assert @layout_matches(CullClusterPush, CULL_CLUSTER_PUSH_FIELDS) : "CullClusterPush layout mismatch";
$assert CullInstancePush::size <= PUSH_BUDGET : "CullInstancePush outgrew 128 bytes";
$assert @layout_matches(CullInstancePush, CULL_INSTANCE_PUSH_FIELDS) : "CullInstancePush layout mismatch";
$assert SkinPush::size <= PUSH_BUDGET : "the skinning push block outgrew the 128 bytes every device must offer";

const PushFieldLayout[*] SKIN_PUSH_FIELDS = {
	{ "positions", 0, 8 },
	{ "normals", 8, 8 },
	{ "joints", 16, 8 },
	{ "weights", 24, 8 },
	{ "instances", 32, 8 },
	{ "baked", 40, 8 },
	{ "live", 48, 8 },
	{ "output", 56, 8 },
	{ "morph", 64, 8 },
	{ "morph_weights", 72, 8 },
	{ "vertex_count", 80, 4 },
	{ "instance_count", 84, 4 },
	{ "flags", 88, 4 },
	{ "morph_targets", 92, 4 },
};

$assert MeshPush::size <= PUSH_BUDGET : "the mesh push block outgrew the 128 bytes every device must offer";

// The C3 structs against their tables, at compile time. `check_push_block` holds
// the *shader* to these; `@layout_matches` holds this side to them, so neither
// declaration is the definition of the other and a field added to one alone does
// not build. `POST_PUSH_FIELDS` has no counterpart here — a post pass pushes no
// struct this file declares.
$assert @layout_matches(MeshPush, MESH_PUSH_FIELDS) : "MeshPush no longer lays out the way MESH_PUSH_FIELDS says";
$assert @layout_matches(SkinPush, SKIN_PUSH_FIELDS) : "SkinPush no longer lays out the way SKIN_PUSH_FIELDS says";
$assert @layout_matches(
	DrawRecord,
	DRAW_RECORD_FIELDS
) : "DrawRecord no longer lays out the way DRAW_RECORD_FIELDS says";
$assert @layout_matches(
	FrameBlock,
	FRAME_BLOCK_FIELDS
) : "FrameBlock no longer lays out the way FRAME_BLOCK_FIELDS says";
// Not a bound but an equality, because these numbers are the wire format the
// shaders are generated from and the fixtures pin; a silent move would change
// every offset in the module rather than fail. `Instance` is in `scene/scene.c3`.
$assert MeshPush::size == 24 : "the push block no longer matches the layout documented above";
$assert ShadowPush::size == 96 : "the shadow push block moved off its pinned size";
// 424 bytes: `mask_colors` is appended after `tangents` (408..416) so no prior
// wire offset moved.
$assert DrawRecord::size == 424 : "DrawRecord moved off its pinned size";
$assert FrameBlock::size == 632 : "FrameBlock moved off its pinned size";
$assert Light::size == 80 : "Light moved off its pinned size";
$assert Instance::size == 184 : "Instance moved off its pinned size";
$assert MaterialAnim::size == 84 : "MaterialAnim moved off its pinned size";
$assert SkinnedVertex::size == 24 : "SkinnedVertex moved off its pinned size";
$assert MorphDelta::size == 24 : "MorphDelta moved off its pinned size";
$assert SkinJoint::size == 32 : "SkinJoint moved off its pinned size";

<*
 One field of the push block as this side lays it out.

 The `$assert`s above check the C3 struct against itself; this checks it against
 the *shader*, through reflection.
*>
struct PushFieldLayout
{
	String name;
	uint offset;
	uint size;
}

<*
 Does this C3 struct lay out exactly the way this table says it does?

 `Type::members` reports each member's name, offset and size at compile time, so
 the C3 side of a wire format is a `$assert` and not a test — strictly better
 than a check that has to be run: a struct that stopped matching its table no
 longer builds, and it names the field.

 Order matters and is part of the claim. The table is walked against the members
 in declaration order, so a field moved rather than resized still fails.

 @param $Type : `The struct — DrawRecord, FrameBlock, MeshPush, SkinPush.`
 @param $fields : `The table it must match, in declaration order.`
*>
macro bool @layout_matches($Type, $fields)
{
	$if $Type::members.len != $fields.len:
		return false;
	$endif
	$foreach $i, $m : $Type::members:
		$if $m.name != $fields[$i].name ||| $m.offset != $fields[$i].offset ||| $m.size != $fields[$i].size:
			return false;
		$endif
	$endforeach
	return true;
}

const PushFieldLayout[*] MESH_PUSH_FIELDS = {
	{ "frame", 0, 8 },
	{ "instances", 8, 8 },
	{ "draw", 16, 8 },
};

<*
 The frame block's own contract, in the same terms and for the same reason as
 `DRAW_RECORD_FIELDS`.

 The generator walks this struct into the shader's declaration, so the two
 cannot drift; the table is the host-side pin, checked at compile time by
 `@layout_matches`, so a field that gains or loses padding is a build failure
 rather than a shadow map read eight bytes off.

 view_projection          0    64
 lighting                64    16
 live_poses              80     8
 light_view_projection   88    64
 shadow                 152    16
 debug                  168    16
 camera                 184    16
 environment            200    16
 lights                 216   256
 morph_weights          472     8
 world                  480    16
 point_shadow           496    16    = 512, and no tail padding
*>
const PushFieldLayout[*] FRAME_BLOCK_FIELDS = {
	{ "view_projection", 0, 64 },
	{ "lighting", 64, 16 },
	{ "live_poses", 80, 8 },
	{ "light_view_projection", 88, 64 },
	{ "shadow", 152, 16 },
	{ "debug", 168, 16 },
	{ "camera", 184, 16 },
	{ "environment", 200, 16 },
	{ "lights", 216, 8 },
	{ "morph_weights", 224, 8 },
	{ "world", 232, 16 },
	{ "point_shadow", 248, 16 },
	{ "inverse_view_projection", 264, 64 },
	{ "ambient_occlusion", 328, 16 },
	{ "shadow_views", 344, 8 },
	{ "cluster_counts", 352, 8 },
	{ "cluster_indices", 360, 8 },
	{ "cluster_grid", 368, 16 },
	{ "cluster_screen", 384, 16 },
	{ "view_rect", 400, 16 },
	{ "directional_lights", 416, 16 },
	{ "sun", 432, 192 },
	{ "material_anims", 624, 8 },
};

<*
 The draw record's own contract, in the same terms and for the same reason.

 The declaration is generated from this struct, so `DrawRecord` and the shader's
 copy are one; the table is the host-side pin, checked against the struct at
 compile time by `@layout_matches`.

 The fixture test reads the offsets back against the C3 members as well, so the
 scalar-layout answer is checked from both sides: the generator's walk out and
 the captured fixture in.
*>
const PushFieldLayout[*] DRAW_RECORD_FIELDS = {
	{ "positions", 0, 8 },
	{ "normals", 8, 8 },
	{ "uvs", 16, 8 },
	{ "lightmap_uvs", 24, 8 },
	{ "colors", 32, 8 },
	{ "joints", 40, 8 },
	{ "weights", 48, 8 },
	{ "palette", 56, 8 },
	{ "posed", 64, 8 },
	{ "morph", 72, 8 },
	{ "base_color", 80, 16 },
	{ "flags", 96, 4 },
	{ "skin_stride", 100, 4 },
	{ "morph_targets", 104, 4 },
	{ "uv_transform", 108, 16 },
	{ "surface", 124, 16 },
	{ "uv_variant_count", 140, 4 },
	{ "uv_variants", 144, 128 },
	{ "emissive", 272, 16 },
	{ "texture_index", 288, 96 },
	{ "material_rows", 384, 4 },
	{ "relief", 388, 16 },
	{ "tangents", 408, 8 },
	{ "mask_colors", 416, 8 },
};

<*
 The whole of the post pass's push contract: one `float4` and nothing else.

 `shaders/post.shady` declares `info` first — xy the target's extent, z seconds
 since the shader was set, w reserved — then `planes`, the camera's near and far,
 and the agent's uniforms after those. So `POST_PUSH_START` is 24 and the budget
 is the other 104.

 It shares nothing with `MESH_PUSH_FIELDS` and that is deliberate: a post pass
 has no geometry, no instances and no frame block, so a contract requiring
 `positions` would be requiring a pointer nothing could supply. Which list a
 pipeline is checked against is the argument `check_push_block` takes, rather
 than a second copy of the check.
*>
const PushFieldLayout[*] POST_PUSH_FIELDS = {
	{ "info", 0, 16 },
	{ "planes", 16, 8 },
};

<*
 How a material's colour reaches the attachment: not at all, over what is there,
 or added to it.

 A field rather than a command, and that was measured rather than assumed.
 KosmicKrisp on this machine advertises `VK_EXT_extended_dynamic_state3` and
 reports every one of its colour-blend feature bits false — `ColorBlendEnable`,
 `ColorBlendEquation` and `ColorWriteMask` all zero — because Metal carries
 blending inside `MTLRenderPipelineColorAttachmentDescriptor`, in the compiled
 pipeline state, with no encoder command that can change it mid-pass. So
 `vkCmdSetColorBlendEnableEXT` is unusable here and a blend mode has to be baked
 in.

 That is the exact inverse of the topology case, where the bit says no and the
 driver honours the switch anyway — which is why neither direction is worth
 guessing at.

 The cost is small and bounded, unlike the cull mode's: this is a closed set of
 three values shared by every material that asks for one, so it is a handful of
 `VkPipeline` objects for the life of the process and no extra compile at all
 — `PipelineCache` keys the compile on the source and the pipeline on the state.
 `material.side`, by contrast, is an axis an agent varies freely.

 `NONE` is first so C3's zero fill spells "opaque".
*>
enum BlendMode : char
{
	NONE,
	ALPHA,
	ADDITIVE,
}

<*
 The fixed-function state a pipeline is *built* with — as opposed to the state it
 is *told* at record time.

 ## The cull mode is not in here, and that is the interesting part

 Four things vary across the pipelines this project needs: topology, cull mode,
 and the two depth flags. All four are settable dynamically on a Vulkan 1.3
 device, so in principle none of them needs a pipeline of its own.

 Topology is the exception, and it was measured rather than assumed. With
 `dynamicPrimitiveTopologyUnrestricted` false — which is what this machine's
 device reports — `vkCmdSetPrimitiveTopology` may only pick a topology in the
 same *class* as the one the pipeline was built with, and triangles and lines are
 different classes. The bundled KosmicKrisp honours the switch anyway, pixel for
 pixel, because Metal takes the primitive type at draw time. It is still
 undefined behaviour, and the validation layer names it on every draw:

 VUID-vkCmdDrawIndexed-dynamicPrimitiveTopologyUnrestricted-07500

 A validation error on every frame is how a real one gets missed, so the line
 pass gets a pipeline and topology stays here.

 The cull mode went dynamic, and that is where the saving was. It is the one of
 the four a *script* varies — `material.side` — so under a static cull mode every
 distinct side an agent asked for was another `VkPipeline`. It is now
 `vk::cmdSetCullMode` per bucket, which costs one command and no pipeline, and it
 puts the field where it belongs: topology and depth describe the pass, the cull
 mode describes the material.

 The depth flags could go the same way and deliberately have not. They would save
 nothing — the line pass differs in topology regardless — and a pipeline that no
 longer states its own depth behaviour is harder to read for no gain.

 Everything left in here is core Vulkan with no capability bit behind it. That is
 also why a wireframe is a line-list index buffer rather than `POLYGON_MODE_LINE`:
 `fillModeNonSolid` is false on the bundled KosmicKrisp, and so is `wideLines`.
*>
struct PipelineState
{
	vk::PrimitiveTopology topology;
	bool depth_test;
	bool depth_write;
	// How the fragment's colour is combined with what is already there. In here
	// and not in a command because it cannot be a command on this device — see
	// `BlendMode`.
	BlendMode blend;
	// What the pipeline writes into. Zero — `FORMAT_UNDEFINED` — is the scene
	// image, `POST_CHAIN_FORMAT`, which is where every frame draw lands; only a
	// pass with a target of its own names another. Dynamic rendering checks it
	// against the attachment, and a mismatch is a draw Metal silently drops.
	vk::Format color;
	// Mesh shader features compiled out, as `SKIP_*` bits. Zero keeps every one,
	// which is what each pipeline but a frame's variant is built with - see
	// `PipelineCache.variant`.
	uint skip_features;
	// Linear light for the post chain, or a headset's eye image written directly.
	SceneTone tone;
	// The alpha test as sample coverage rather than a discard (alpha to coverage),
	// so a cut-out's edge is smoothed by MSAA like a triangle's. Only for an
	// opaque material on a multisampled target. Its alpha blends with MAX: the
	// coverage it writes along the edge never uncovers what is already drawn,
	// which is what passthrough reads from the scene image's alpha.
	bool coverage;
}

<*
 What a scene pipeline writes. `LINEAR` is the float scene image the post chain
 tones; the others write `TARGET_COLOR_FORMAT`, a headset's eye image, with the
 tone curve applied as each fragment is written, so no full-screen pass runs.
 The ordinal is `SCENE_TONE` in `shaders/scene_tone.shady`.

 A blended fragment is toned before it blends, so a translucent surface mixes
 display colours rather than light. Over passthrough that is what the tonemap
 did anyway: the scene there is one layer over nothing.
*>
enum SceneTone : char
{
	LINEAR,
	// The identity tone: the attachment clamps and encodes.
	DISPLAY,
	DISPLAY_AGX,
	DISPLAY_AGX_BLENDER,
}

<*
 The display tone that does what `mode` does in the post chain.
*>
fn SceneTone display_tone(ToneMap mode)
{
	switch (mode)
	{
		case NONE: return DISPLAY;
		case AGX: return DISPLAY_AGX;
		case AGX_BLENDER: return DISPLAY_AGX_BLENDER;
	}
}

// `SCENE_TONE`'s id, clear of the feature constants from `FEATURE_SPEC_ID` up.
const uint SCENE_TONE_SPEC_ID = 120;
// `SURFACE_ALPHA_COVERAGE`'s, from `PipelineState.coverage`.
const uint ALPHA_COVERAGE_SPEC_ID = 121;
// `SURFACE_MATERIAL_ANIM`'s, from `SKIP_MATERIAL_ANIM`.
const uint MATERIAL_ANIM_SPEC_ID = 122;
// `LINE_DEPTH_BIAS`'s, pulling depth-tested lines toward the eye in clip space.
const uint LINE_DEPTH_BIAS_SPEC_ID = 123;

// What a frame may leave out of the mesh shader. A mobile GPU pays in registers
// for every branch a shader has, taken or not, so a scene without any area
// light draws with a pipeline that has no area-light code at all.
const uint SKIP_AREA_LIGHTS        = 1;
const uint SKIP_SPOT_LIGHTS        = 2;
const uint SKIP_EXTRA_DIRECTIONALS = 4;
const uint SKIP_LOCAL_SHADOWS      = 8;
const uint SKIP_BAKED_LIGHTS       = 16;
const uint SKIP_ENVIRONMENT        = 32;
const uint SKIP_LIGHTMAPS          = 64;
const uint SKIP_OCCLUSION          = 128;
const uint SKIP_SUN_SHADOW         = 256;
// Every bit a *frame* decides. The alpha test and specular are per material,
// and the receiver plane is a setting.
const uint SKIP_ALL_FEATURES       = 511 | SKIP_LIGHT_LOOP | SKIP_DEBUG_VIEW;
// The alpha test, for a material whose `alpha_test` is zero and so can never
// discard. Compiled out rather than left untaken because a fragment shader that
// *contains* a discard loses early depth on a tiler: Adreno cannot write a
// fragment's depth before the shader has decided whether the fragment exists,
// so every draw through it tests depth late and writes no low-resolution depth
// (LRZ), and every layer of overdraw is shaded. That is what the depth prepass
// was standing in for.
const uint SKIP_ALPHA_TEST         = 512;
// A setting, not an unused feature: shadows read with one hardware-filtered tap
// instead of four taps against the receiver's plane (`MeshPass.one_tap_shadows`).
// The same 2x2 filter, without the per-tap depth that keeps a sloped receiver
// clean under coarse texels. On a Quest the four taps and the plane cost 2.2 ms of
// a 7.7 ms frame on the game's table, for no difference anyone could see.
const uint SKIP_RECEIVER_PLANE     = 1024;
// The loop over every light besides the sun, and the cluster lookup that feeds
// it: a log, divisions and a dependent read per fragment even where no light
// reaches. A frame lit by the sun alone paid 0.9 ms of a 5.3 ms Quest frame for it.
const uint SKIP_LIGHT_LOOP         = 2048;
// The vertex pose: morph targets and both skinning paths, for a mesh that has
// neither. A bucket's, not a frame's, so a material has a variant with it and one
// without (`LitPipeline`).
const uint SKIP_POSE               = 4096;
// Per-material specular: off for matte surfaces with no metallic-roughness map.
const uint SKIP_SPECULAR           = 8192;
// Frame-wide debug views: off whenever `three.debug.view` is off.
const uint SKIP_DEBUG_VIEW         = 16384;
// Per-bucket vertex skinning: off for compute-skinned draws (`FLAG_PRESKINNED`),
// dropping dual-quaternion blend and morph VGPRs while keeping the `draw.posed` read.
const uint SKIP_VERTEX_SKIN        = 32768;
// Per-material built-in fragment map paths: compiled out when the material does not use them.
const uint SKIP_RELIEF             = 65536;
const uint SKIP_STOCHASTIC         = 131072;
const uint SKIP_EXTRA_MAPS         = 262144;
const uint SKIP_BASE_MAP           = 524288;
// Per-material `KHR_animation_pointer` override path: compiled out on materials
// with no active animated nodes this frame.
const uint SKIP_MATERIAL_ANIM      = 1048576;
// The shaders' `LIGHTS_*`, `SURFACE_*`, `SHADOW_*`, `POSE_VERTICES`, and `VERTEX_SKIN`
// constants are `@spec(100)` onwards, in the order of the bits above.
const uint FEATURE_SPEC_ID         = 100;
const uint POSE_VERTICES_SPEC_ID   = FEATURE_SPEC_ID + 12;
const uint VERTEX_SKIN_SPEC_ID     = FEATURE_SPEC_ID + 15;
const uint SHADER_FEATURES         = 20;

<*
 What everything drew with before there was a choice: solid triangles, back faces
 culled, depth tested and written.
*>
const PipelineState SOLID_STATE = {
	.topology = PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
	.depth_test = true,
	.depth_write = true,
};

<*
 What debug geometry draws with: line segments, no culling, and no depth test at
 all.

 The depth part is the one worth defending, because Three.js's helpers are
 depth-tested and these are not.

 A debug line exists to answer "where is this thing", and the times that question
 is asked are exactly the times the thing is somewhere it should not be — inside
 a wall, behind the terrain, buried in the masonry. A box helper hidden by the
 same stone that swallowed the window it was drawn around would be no help at all.

 It also removes the one hard case for free. A wireframe drawn over its own mesh
 is exactly coplanar with it, and coplanar depth is a speckle rather than a line —
 which is the failure the helper is supposed to *diagnose*, appearing in the
 diagnostic. With no depth test there is nothing to fight.

 The cost is that debug geometry does not sort with the scene, so it has to be
 drawn after all of it. `Scene.build_draw_list` puts the line material last for
 that reason, and it is not an ordering that can be got right by luck.
*>
const PipelineState LINE_STATE = {
	.topology = PRIMITIVE_TOPOLOGY_LINE_LIST,
	.depth_test = false,
	.depth_write = false,
};

<*
 Depth-tested lines (grids, scene wireframes): hidden behind solid geometry,
 writing no depth so coplanar lines never occlude each other.
*>
const PipelineState LINE_DEPTH_STATE = {
	.topology = PRIMITIVE_TOPOLOGY_LINE_LIST,
	.depth_test = true,
	.depth_write = false,
};

<*
 What a transparent material draws with: solid triangles that blend over what is
 behind them, depth *tested* but not *written*.

 Reading depth is what keeps glass behind a wall behind the wall, so the test
 stays on. Writing it is the half that has to go, and the reason is this
 renderer's central claim rather than a convention borrowed from elsewhere.

 A bucket is `(asset, mesh, material)` drawn as one instanced call, and the
 copies inside it are not sortable against each other — they are one
 `vkCmdDrawIndexed` and the hardware picks the order. If such a draw wrote depth,
 two overlapping copies of one mesh would each occlude the other depending on
 which the rasteriser reached first: the picture would change between runs, or
 between drivers, with nothing in the scene having moved. Not writing depth makes
 the overlap *blend* instead, which is order-dependent in colour but never in
 visibility — the same answer Three.js's `depthWrite: false` default gives.

 What it costs is the case a depth write would have got right: a transparent
 surface behind another transparent surface of the *same* bucket is not hidden by
 it. `Scene.build_draw_list` sorts the buckets back to front, which fixes it
 between buckets and cannot fix it within one.
*>
const PipelineState ALPHA_STATE = {
	.topology = PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
	.depth_test = true,
	.depth_write = false,
	.blend = BlendMode.ALPHA,
};

<*
 `ALPHA_STATE` with the source added to the destination rather than replacing a
 share of it: fire, sparks, glows — anything that only ever brightens.

 Same depth behaviour and the same argument for it. The difference is entirely in
 the blend factors, and it is the one blend mode where ordering genuinely does not
 matter — addition is commutative. It is sorted with the rest anyway, because it
 still has to land *after* the opaque geometry it brightens.
*>
const PipelineState ADDITIVE_STATE = {
	.topology = PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
	.depth_test = true,
	.depth_write = false,
	.blend = BlendMode.ADDITIVE,
};

<*
 What a material bakes with: solid triangles, no depth at all, nothing blended.

 Not `SOLID_STATE` with a comment, because every difference is load-bearing. A
 bake rasterises the mesh in *uv* space, so depth is meaningless — every triangle
 sits at z = 0, and a depth test would let whichever one the rasteriser reached
 first hide the rest of the layout. Blending is off so the answer written is the
 body's own rather than the body's over whatever the last mesh left there.

 The cull mode is dynamic, as it is for everything here, and `MaterialBaker` sets
 it to none: a triangle's winding in uv space says nothing about which way it
 faces in the world.

 The colour format is the bake target's, not the scene image's: the baker reads
 the answer back as 8-bit texels, and a pipeline declared for the HDR scene
 format draws nothing into it.
*>
const PipelineState BAKE_STATE = {
	.topology = PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
	.depth_test = false,
	.depth_write = false,
	.color = TARGET_COLOR_FORMAT,
};

fn bool PipelineState.equals(self, PipelineState other)
{
	return self.topology == other.topology && self.depth_test == other.depth_test
		&& self.depth_write
			== other
				.depth_write // The line that makes a blended variant its own cache entry: one
				// compile, about a millisecond for the extra `VkPipeline`.
		&& self.blend == other.blend
		&& self.color == other.color
		&& self.skip_features == other.skip_features
		&& self.tone == other.tone
		&& self.coverage == other.coverage;
}

struct MeshPipeline
{
	vk::Pipeline handle;
	vk::PipelineLayout layout;
	vk::DescriptorSetLayout descriptor_layout;
	// What the shader said it wants: bindings by name, push fields by name. Owned
	// by the pipeline and freed with it — see `MeshPipeline.init`.
	ShaderLayout shader;
	// What `init` built it over, so a pass that sets the depth state dynamically
	// can put back what the pipeline would otherwise have baked in. Left zeroed by
	// the constructors that declare no dynamic depth.
	PipelineState state;
	// Where it binds. Zero is GRAPHICS, which is every constructor but
	// `init_post_compute` - so a pipeline nobody told otherwise is the kind it
	// always was, and `SampledBindings.push` pushes against the right point.
	vk::PipelineBindPoint bind_point;
	// The workgroup a compute pipeline was built over, out of the module's
	// `@threads`; what its dispatch divides the grid by. Zero on graphics.
	uint[3] local_size;
}

<*
 Checks the shader's push block against the contract a pipeline draws under.

 Every field the contract expects must be present at the same offset and the same
 size. Extra fields in the shader are not an error — a field this side never
 reads is harmless, and refusing it would mean a shader cannot carry anything the
 pass does not use. That is what makes a material's uniforms legal: they are
 exactly such extra fields.

 The contract is a parameter because there are two: `MESH_PUSH_FIELDS` for
 anything that draws geometry and `POST_PUSH_FIELDS` for the pass that draws one
 triangle over the frame. A second copy of this function would be a second place
 for the budget check to be forgotten.

 @param fields : `The push contract to hold the shader to — MESH_PUSH_FIELDS or POST_PUSH_FIELDS.`
 @return ? PUSH_BLOCK_MISMATCH : `The shader's push block does not lay out the way the contract does. The offending field is printed, because "they disagree" is not something anyone can act on.`
*>
fn void? check_push_block(ShaderLayout* layout, PushFieldLayout[] fields)
{
	// Against the budget, not against `MeshPush::size`. Extra fields are allowed —
	// capping the whole block at the mesh struct's size would leave four spare
	// bytes and make a material uniform impossible. What the cap is actually for
	// is that `MeshPass.record` pushes into a `PUSH_BUDGET`-sized staging block, so
	// the budget is the real bound and the device's own limit is checked separately
	// in `MeshPipeline.init`.
	if (layout.push_size > PUSH_BUDGET)
	{
		@advise("shader: the push block is %d bytes and the budget is %d", layout.push_size, PUSH_BUDGET);
		return PUSH_BLOCK_MISMATCH~;
	}

	foreach (expected : fields)
	{
		ShaderField* found = layout.walked_of(expected.name);
		if (found == null)
		{
			@advise("shader: the push block has no field '%s'", expected.name);
			return PUSH_BLOCK_MISMATCH~;
		}
		if (found.offset != expected.offset || found.size != expected.size)
		{
			@advise(
				"shader: push field '%s' is at %d+%d and the contract has it at %d+%d",
				expected.name,
				found.offset,
				found.size,
				expected.offset,
				expected.size
			);
			return PUSH_BLOCK_MISMATCH~;
		}
	}
}

<*
 Checks the module contains the entry points that will be named at pipeline
 creation.

 `spAddEntryPoint` already fails loudly for a name that is not in the source, so
 this catches the other direction: a module that compiled but emitted a stage
 under a different name — which is what happens without
 `-fvk-use-entrypoint-name`, where both entry points come out called `main`.

 @return ? SHADER_MISSING_ENTRY_POINT : `The compiled module does not contain an entry point the pipeline names.`
*>
fn void? check_entry_points(ShaderModule* mod, ShaderEntry[] entries = MESH_ENTRIES[..])
{
	foreach (wanted : entries)
	{
		bool found = false;
		foreach (entry : mod.entries)
		{
			if (entry.name == wanted.name && entry.stage == wanted.stage) found = true;
		}
		if (!found)
		{
			@advise("shader: the module has no '%s' entry point", wanted.name);
			return SHADER_MISSING_ENTRY_POINT~;
		}
	}
}

<*
 Everything a pipeline needs before there is a `VkPipeline`: the checks, the
 descriptor set layout and the pipeline layout.

 Shared by `init` and `init_post` because it is the half that has nothing to do
 with how the pass rasterises — it is the module's own declarations turned into
 Vulkan objects, and a module is a module. What the two constructors differ by is
 entirely below: attachments, depth, blending and culling.

 The one thing that varies here is which push contract the shader is held to.

 @param fields : `MESH_PUSH_FIELDS or POST_PUSH_FIELDS — see check_push_block.`
 @param entries : `Which entry points the module must contain. Defaults to the two a shading pipeline has; the shadow pass passes one of the SHADOW_ENTRIES lists, which are a vertex stage alone or a cut-out's vertex and fragment pair.`
 @return ? NO_SCALAR_BLOCK_LAYOUT : `The shader reads tightly packed float3 streams, which is only legal with VK_EXT_scalar_block_layout.`
 @return ? PUSH_BLOCK_TOO_LARGE : `The device offers fewer push-constant bytes than the block needs.`
 @return ? SHADER_TOO_MANY_SETS : `The shader declares bindings in more than one descriptor set and this creates one.`
 @return ? SHADER_BINDING_UNSUPPORTED : `The shader declares something no Vulkan descriptor type covers.`
*>
fn void? MeshPipeline.build_layouts(
	&self,
	Gpu* gpu,
	ShaderModule* mod,
	PushFieldLayout[] fields,
	ShaderEntry[] entries = MESH_ENTRIES[..],
	bool texture_table = true
)
{
	if (!gpu.limits.scalar_block_layout) return NO_SCALAR_BLOCK_LAYOUT~;
	// The *shader's* block, not `MeshPush::size`. A material appends its uniforms
	// to the tail, so what gets pushed is not bounded by the C3 struct — checking
	// the struct would let a 128-byte material block through on a device offering
	// 64.
	if (mod.layout.push_size > gpu.limits.max_push_constants_size) return PUSH_BLOCK_TOO_LARGE~;

	check_entry_points(mod, entries)!;
	check_push_block(&mod.layout, fields)!;

	// Set 0 is this pass's own, and set 1 — when a shader declares it — is
	// `TextureTable`'s, which is created once for the device and is not this
	// pipeline's to build. Anything past those two is a set nothing would bind.
	if (mod.layout.set_count > TEXTURE_TABLE_SET + 1)
	{
		@advise("shader: %d descriptor sets declared and this pass has two", mod.layout.set_count);
		return SHADER_TOO_MANY_SETS~;
	}
	// A layout without the table has set 0 alone, so a module reaching for set 1
	// would read a set this pipeline cannot have bound.
	if (!texture_table && mod.layout.set_count > 1)
	{
		@advise("shader: %d descriptor sets declared and this pass has one", mod.layout.set_count);
		return SHADER_TOO_MANY_SETS~;
	}

	// Derived, not declared: every field of this array comes out of the module
	// that is about to be loaded.
	@pool()
	{
		List{vk::DescriptorSetLayoutBinding} bindings;
		bindings.tinit(4);
		foreach (binding : mod.layout.bindings)
		{
			// The texture array's own set is built by `TextureTable` and is the same
			// object on every pipeline; building a second layout for it here would
			// make each pipeline's set 1 a different layout and the one bound set
			// incompatible with all of them.
			if (binding.set != 0) continue;
			if (binding.type == DESCRIPTOR_TYPE_UNBINDABLE)
			{
				@advise("shader: cannot bind '%s' — no Vulkan descriptor type for it", binding.name);
				return SHADER_BINDING_UNSUPPORTED~;
			}
			bindings.push(
				{
					.binding = binding.binding,
					.descriptorType = binding.type,
					.descriptorCount = binding.count,
					.stageFlags = binding.stages,
				}
			);
		}

		// `PUSH_DESCRIPTOR_BIT` makes this a layout that is never allocated from.
		// Sets for it are specified inline by `cmdPushDescriptorSetKHR` at draw
		// time, which is why `Assets` has no pool, no set list and — the part that
		// mattered — no reason to know a pipeline exists.
		// 
		// A module with no bindings still gets a layout, and `setBindings` is what
		// has to be skipped rather than the layout: the builder takes the address of
		// the slice's first element, so an empty slice faults inside the binding
		// rather than producing the empty layout it looks like it would. An empty
		// descriptor set layout is legal and keeps the pipeline layout and `free` a
		// single shape for all three constructors.
		vk::DescriptorSetLayoutCreateInfo set_layout = vk::descriptorSetLayoutCreateInfo()
			.setFlags(DESCRIPTOR_SET_LAYOUT_CREATE_PUSH_DESCRIPTOR_BIT);
		if (bindings.len() > 0) set_layout = set_layout.setBindings(bindings.array_view());
		self.descriptor_layout = set_layout.build(gpu.handle)!;
	};

	vk::PushConstantRange push_range = {
		.stageFlags = mod.layout.stages,
		.offset = 0, // The shader's own size rather than `MeshPush::size`: reflection reports the
		// bytes that are used, not what the C3 struct occupies with its tail
		// padding, and a range longer than the block is a validation error on some
		// drivers. `check_push_block` has already proved they agree field for field.
		.size = mod.layout.push_size,
	};

	// The material's own set first, because every template numbers its bindings
	// into set 0 and reflection would have to be renumbered otherwise. The texture
	// table goes on the end as set 1, on every layout that samples anything, so a
	// shader that starts reading it needs no new pipeline plumbing. Nothing
	// declares it yet, and a set no shader statically uses need not even be bound.
	vk::DescriptorSetLayout[2] sets = { self.descriptor_layout, gpu.texture_table.layout };
	uint set_count = texture_table && gpu.texture_table.ready ? 2 : 1;

	self.layout = vk::pipelineLayoutCreateInfo().setSetLayouts(sets[:set_count])
		.setPushConstantRanges({ push_range })
		.build(gpu.handle)!;
}

<*
 What a graphics pipeline in this project looks like when nothing has asked for
 anything unusual, and the fields the three constructors below vary.

 Splatted the way `IMAGE_BARRIER` is — `{ ...GRAPHICS_PIPELINE, .stages = … }` —
 so each constructor names exactly the settings its own doc block enumerates and
 says nothing about the rest. A function taking these positionally would put four
 booleans and two enums in a row at the call site.

 Everything *not* here is the same for every pipeline in the project and lives in
 `build_graphics`: an empty vertex input state, no sample shading, one
 viewport and one scissor, and `POLYGON_MODE_FILL` with counter-clockwise front
 faces.
*>
struct GraphicsPipelineDesc
{
	// One entry is a depth-only pipeline; two is vertex plus fragment. There is no
	// third case here.
	vk::PipelineShaderStageCreateInfo[] stages;
	// The attachment formats the pass will actually begin with. Dynamic rendering
	// checks these against the real attachments, so a wrong one is a validation
	// error rather than a wrong picture.
	vk::PipelineRenderingCreateInfo* rendering;
	// One attachment for a pass that writes colour, zero for one that does not.
	vk::PipelineColorBlendStateCreateInfo* color_blend;
	vk::PrimitiveTopology topology;
	// Ignored when `dynamic_cull` is set — see the rasterization state below.
	vk::CullModeFlags cull;
	// Declare `DYNAMIC_STATE_CULL_MODE` and let `MeshPass.record` set the
	// material's own per bucket. Off for the post and shadow passes, deliberately:
	// each runs on a path where an inherited dynamic value would decide whether the
	// frame appears at all.
	bool dynamic_cull;
	bool depth_test;
	bool depth_write;
	// Declare the depth write and compare op dynamic and let the pass set them per
	// draw — what the depth prepass needs, since a prepassed bucket tests EQUAL and
	// writes nothing while the rest of the frame keeps the state it was built with.
	// Requires `dynamic_cull`: every pass that sets one sets the other.
	bool dynamic_depth;
	// Drawn inside a rendering with a fragment density map - the scene and the
	// depth prepass on a foveated target.
	bool density_map;
	// The rendering's samples per pixel: the target's for what draws in the
	// scene, one for every pass with images of its own.
	vk::SampleCountFlagBits samples;
	// The fragment's alpha decides which of the samples it covers.
	bool alpha_to_coverage;
}

<*
 A pipeline that draws opaque triangles, culls nothing, and neither tests nor
 writes depth. Every field is overridden by somebody; the point is that a
 constructor states its differences and not its agreements.
*>
const GraphicsPipelineDesc GRAPHICS_PIPELINE = {
	.topology = PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
	.cull = CULL_MODE_NONE,
	.dynamic_cull = false,
	.depth_test = false,
	.depth_write = false,
	.samples = SAMPLE_COUNT_1_BIT,
};

<*
 The half of a graphics pipeline that is the same whatever the pass rasterises.

 `build_layouts` is the other shared half — the module's declarations turned into
 Vulkan objects — and this is the fixed-function description that would otherwise
 be written out three times, once per constructor, agreeing in about forty lines
 and differing in the eight `GraphicsPipelineDesc` carries.

 Counter-clockwise, the same as glTF's own convention, and the negative viewport
 does not change that. It is tempting to reason that `gpu/target.c3`'s
 negative-height viewport mirrors the image and therefore reverses the winding.
 It does not, and getting this backwards culls exactly the faces that should be
 visible — which looks like a broken pipeline rather than a raster setting,
 because validation is perfectly happy and the screen is empty. The negative
 viewport exists to *undo* Vulkan's Y-down NDC; undoing a flip is not a flip.

 `POLYGON_MODE_FILL` only, whatever the topology: `fillModeNonSolid` is false on
 the bundled driver, which is why `LINE_STATE` reaches lines through
 `PRIMITIVE_TOPOLOGY_LINE_LIST` and an index buffer of pairs.

 The depth compare op is always `LESS_OR_EQUAL`. Vulkan ignores it when
 `depthTestEnable` is false, so the post pass carrying it costs nothing and the
 alternative is a branch that reads as though it mattered.

 @param mod : `Only its layout is read, and it is copied rather than moved — see the note at the end.`
*>
fn MeshPipeline? MeshPipeline.build_graphics(&self, Gpu* gpu, ShaderModule* mod, GraphicsPipelineDesc desc)
{
	// Empty, and that is the point: geometry arrives as buffer device addresses.
	// There is no attribute-binding layer in this project.
	vk::PipelineVertexInputStateCreateInfo vertex_input = vk::pipelineVertexInputStateCreateInfo();

	vk::PipelineInputAssemblyStateCreateInfo input_assembly = vk::pipelineInputAssemblyStateCreateInfo()
		.setTopology(desc.topology)
		.setPrimitiveRestartEnable(vk::FALSE);

	vk::PipelineRasterizationStateCreateInfo rasterization = vk::defaultRasterizationState().setCullMode(desc.cull)
		.setFrontFace(FRONT_FACE_COUNTER_CLOCKWISE)
		.setPolygonMode(POLYGON_MODE_FILL);

	vk::PipelineMultisampleStateCreateInfo multisample = vk::defaultMultisampleState()
		.setRasterizationSamples(desc.samples)
		.setAlphaToCoverageEnable(desc.alpha_to_coverage ? vk::TRUE : vk::FALSE);

	vk::PipelineDepthStencilStateCreateInfo depth = vk::defaultDepthStencilState()
		.setDepthTestEnable(desc.depth_test ? vk::TRUE : vk::FALSE)
		.setDepthWriteEnable(desc.depth_write ? vk::TRUE : vk::FALSE)
		.setDepthCompareOp(COMPARE_OP_LESS_OR_EQUAL);

	// `CULL_MODE` alongside the two the swapchain needs, and only when the pass
	// wants it. Core in Vulkan 1.3 with no feature bit, so there is nothing to
	// query and nothing to fall back to — see `PipelineState` for why topology is
	// not here beside it.
	vk::DynamicState[5] dynamic_states = {
		DYNAMIC_STATE_VIEWPORT,
		DYNAMIC_STATE_SCISSOR,
		DYNAMIC_STATE_CULL_MODE,
		DYNAMIC_STATE_DEPTH_WRITE_ENABLE,
		DYNAMIC_STATE_DEPTH_COMPARE_OP,
	};
	usz dynamic_used = desc.dynamic_cull ? (desc.dynamic_depth ? 5 : 3) : 2;
	vk::PipelineDynamicStateCreateInfo dynamic = vk::pipelineDynamicStateCreateInfo()
		.setDynamicStates(dynamic_states[:dynamic_used]);

	vk::PipelineViewportStateCreateInfo viewport = vk::pipelineViewportStateCreateInfo().setViewportCount(1)
		.setScissorCount(1);

	vk::PipelineCreateFlags flags = desc.density_map
		? PIPELINE_CREATE_RENDERING_FRAGMENT_DENSITY_MAP_ATTACHMENT_BIT_EXT : (vk::PipelineCreateFlags)0;
	// See `GpuLimits.multiview_cache_broken`.
	bool multiview = desc.rendering != null && desc.rendering.viewMask != 0;
	vk::PipelineCache cache = multiview && gpu.limits.multiview_cache_broken ? (vk::PipelineCache)null : gpu.driver_cache.handle;
	self.handle = vk::graphicsPipelineCreateInfo().setFlags(flags).setNext(desc.rendering).setStages(desc.stages)
		.setVertexInputState(&vertex_input)
		.setInputAssemblyState(&input_assembly)
		.setViewportState(&viewport)
		.setRasterizationState(&rasterization)
		.setMultisampleState(&multisample)
		.setColorBlendState(desc.color_blend)
		.setDepthStencilState(&depth)
		.setDynamicState(&dynamic)
		.setLayout(self.layout)
		.build(gpu.handle, cache)!;

	// A copy, not a move. A module now produces one pipeline per render state —
	// the line pass and the solid pass are one built-in module, and a material's
	// two sides are one source — so the module has to survive with its layout
	// intact.
	// 
	// Still owned by the pipeline and still freed with it. `ShaderLayout.copy` has
	// the argument against borrowing instead.
	self.shader = mod.layout.copy();

	return *self;
}

// Whether a kernel asking for `lanes` a subgroup can have them. Zero asks for nothing.
fn bool GpuLimits.offers_subgroup(&self, uint lanes)
{
	return lanes == 0 || (self.subgroup_size_control && lanes >= self.min_subgroup_size && lanes <= self.max_subgroup_size);
}

<*
 A compute pipeline over one entry point, held to exactly `lanes` a subgroup
 when that is not zero. Check `GpuLimits.offers_subgroup` first.
*>
fn vk::Pipeline? Gpu.create_compute_pipeline(&self, vk::ShaderModule module_handle, String entry,
	vk::PipelineLayout layout, uint lanes = 0)
{
	@pool()
	{
		vk::PipelineShaderStageRequiredSubgroupSizeCreateInfo required_lanes = {
			.sType = STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_REQUIRED_SUBGROUP_SIZE_CREATE_INFO,
			.requiredSubgroupSize = lanes,
		};
		vk::ComputePipelineCreateInfo info = vk::computePipelineCreateInfo()
			.setStage(vk::pipelineShaderStageCreateInfo()
				.setNext(lanes != 0 ? (void*)&required_lanes : null)
				.setStage(SHADER_STAGE_COMPUTE_BIT)
				.setMod(module_handle)
				.setName(entry.zstr_tcopy()))
			.setLayout(layout);
		vk::Pipeline handle;
		vk::createComputePipelines(self.handle, self.driver_cache.handle, 1, &info, null, &handle)!;
		return handle;
	};
}

// The vertex and fragment entries every drawing pipeline links under.
fn vk::PipelineShaderStageCreateInfo[2] draw_stages(vk::ShaderModule module_handle) @local
{
	return {
		vk::pipelineShaderStageCreateInfo().setStage(SHADER_STAGE_VERTEX_BIT).setMod(module_handle).setName("vertexMain"),
		vk::pipelineShaderStageCreateInfo().setStage(SHADER_STAGE_FRAGMENT_BIT).setMod(module_handle).setName("fragmentMain"),
	};
}

<*
 Builds the mesh pipeline from a compiled module.

 No vertex input state, no `VkRenderPass`, no `VkFramebuffer`: attachment formats
 are declared here through `PipelineRenderingCreateInfo` and the attachments
 themselves at record time.

 @param mod : `A module from compile_shader. Its layout is copied, not moved — the caller keeps the module and may build more pipelines from it.`
 @require !state.coverage || (state.blend == BlendMode.NONE && target.samples != SAMPLE_COUNT_1_BIT) : "Coverage needs an opaque material and MSAA"
 @return ? NO_SCALAR_BLOCK_LAYOUT : `The shader reads tightly packed float3 streams, which is only legal with VK_EXT_scalar_block_layout. Refusing here beats rendering geometry read at the wrong stride.`
 @return ? PUSH_BLOCK_TOO_LARGE : `The device offers fewer push-constant bytes than the block needs. Cannot happen on a conformant device — 128 is the required minimum — so this is a sentence rather than a fallback.`
 @return ? SHADER_TOO_MANY_SETS : `The shader declares bindings in more than one descriptor set and this pass creates one. Not a limitation of the reflection, which reads them all.`
 @return ? SHADER_BINDING_UNSUPPORTED : `The shader declares something this pass cannot bind — an acceleration structure, say. Named rather than guessed at.`
*>
fn MeshPipeline? MeshPipeline.init(
	&self,
	Gpu* gpu,
	Target* target,
	ShaderModule* mod,
	PipelineState state,
	PushFieldLayout[] contract = MESH_PUSH_FIELDS[..]
)
{
	self.build_layouts(gpu, mod, contract)!;

	vk::ShaderModule module_handle = vk::loadShaderModule(gpu.handle, mod.spirv)!;
	defer module_handle.free(gpu.handle);

	vk::PipelineShaderStageCreateInfo[2] stages = draw_stages(module_handle);
	// Each feature constant on unless its bit is set, then the tone, coverage,
	// per-instance material animation, and depth-tested line clip-space bias.
	// A module without them ignores the entries.
	bool line_depth_bias = state.topology == PRIMITIVE_TOPOLOGY_LINE_LIST && state.depth_test;
	uint[SHADER_FEATURES + 4] kept;
	vk::SpecializationMapEntry[SHADER_FEATURES + 4] entries;
	foreach (i, &entry : entries[:SHADER_FEATURES])
	{
		kept[i] = (state.skip_features & (1u << i)) == 0 ? 1 : 0;
		*entry = { .constantID = FEATURE_SPEC_ID + (uint)i, .offset = (uint)(i * uint::size), .size = uint::size };
	}
	kept[SHADER_FEATURES] = (uint)state.tone.ordinal;
	entries[SHADER_FEATURES] = { .constantID = SCENE_TONE_SPEC_ID, .offset = (uint)(SHADER_FEATURES * uint::size),
		.size = uint::size };
	kept[SHADER_FEATURES + 1] = state.coverage ? 1 : 0;
	entries[SHADER_FEATURES + 1] = { .constantID = ALPHA_COVERAGE_SPEC_ID,
		.offset = (uint)((SHADER_FEATURES + 1) * uint::size), .size = uint::size };
	kept[SHADER_FEATURES + 2] = (state.skip_features & SKIP_MATERIAL_ANIM) == 0 ? 1 : 0;
	entries[SHADER_FEATURES + 2] = { .constantID = MATERIAL_ANIM_SPEC_ID,
		.offset = (uint)((SHADER_FEATURES + 2) * uint::size), .size = uint::size };
	kept[SHADER_FEATURES + 3] = line_depth_bias ? 1 : 0;
	entries[SHADER_FEATURES + 3] = { .constantID = LINE_DEPTH_BIAS_SPEC_ID,
		.offset = (uint)((SHADER_FEATURES + 3) * uint::size), .size = uint::size };
	vk::SpecializationInfo lights = {
		.mapEntryCount = entries.len,
		.pMapEntries = &entries[0],
		.dataSize = kept.len * uint::size,
		.pData = &kept[0],
	};
	if (state.skip_features != 0 || state.tone != LINEAR || state.coverage || line_depth_bias)
	{
		stages[0].pSpecializationInfo = &lights;
		stages[1].pSpecializationInfo = &lights;
	}

	vk::Format color = state.color != FORMAT_UNDEFINED ? state.color : POST_CHAIN_FORMAT;
	if (state.tone != LINEAR) color = TARGET_COLOR_FORMAT;
	// Every view of the target in one draw, which is how the scene is drawn into
	// a multiview target.
	vk::PipelineRenderingCreateInfo rendering = vk::pipelineRenderingCreateInfo()
		.setViewMask(target.view_mask())
		.setColorAttachmentFormats((vk::Format[]) { color })
		.setDepthAttachmentFormat(target.depth_format);

	// Baked in, because it cannot be anything else on this device. Every
	// colour-blend bit of `VK_EXT_extended_dynamic_state3` is false on the
	// KosmicKrisp build this targets — Metal keeps blending inside the compiled
	// pipeline state — so unlike the cull mode, which `dynamic_cull` turns into a
	// command per bucket, this is a pipeline per mode. See `BlendMode`.
	// 
	// `vk::defaultColorBlendAttachment` is *already* standard alpha —
	// SRC_ALPHA / ONE_MINUS_SRC_ALPHA over ONE / ONE_MINUS_SRC_ALPHA — so the
	// `ALPHA` case is the helper unchanged and the opaque case is the one that has
	// to turn something off.
	vk::PipelineColorBlendAttachmentState blend = vk::defaultColorBlendAttachment();
	switch (state.blend)
	{
		case NONE:
			blend.blendEnable = vk::FALSE;
		case ALPHA:
			// The helper's own defaults are already this mode. Written as an
			// explicit `break` rather than left to fall off the end, because C3
			// refuses a case that is only a comment — and rightly: "nothing to do
			// here" and "somebody deleted a line" look identical otherwise.
			break;
		case ADDITIVE:
			// Source over destination with nothing taken away, and the coverage
			// left as it was: added light covers nothing, so over passthrough a
			// glow brightens the room instead of hiding it.
			blend.dstColorBlendFactor = BLEND_FACTOR_ONE;
			blend.srcAlphaBlendFactor = BLEND_FACTOR_ZERO;
			blend.dstAlphaBlendFactor = BLEND_FACTOR_ONE;
	}
	if (state.coverage)
	{
		// The colour replaces what is there, as an opaque fragment's does; the
		// alpha keeps the larger of the two (MAX ignores the factors).
		blend.blendEnable = vk::TRUE;
		blend.srcColorBlendFactor = BLEND_FACTOR_ONE;
		blend.dstColorBlendFactor = BLEND_FACTOR_ZERO;
		blend.colorBlendOp = BLEND_OP_ADD;
		blend.alphaBlendOp = BLEND_OP_MAX;
	}
	vk::PipelineColorBlendStateCreateInfo color_blend = vk::defaultColorBlendState(
		(vk::PipelineColorBlendAttachmentState[]) { blend }
	);

	self.state = state;

	return self.build_graphics(
		gpu,
		mod,
		{
			...GRAPHICS_PIPELINE,
			.density_map = target.foveation.exists(),
			.samples = target.samples,
			.alpha_to_coverage = state.coverage,
			.stages = stages[..],
			.rendering = &rendering,
			.color_blend = &color_blend,
			.topology = state
				.topology, // Ignored, because `dynamic_cull` is set just below and `MeshPass.record`
				// supplies the material's own per bucket. Written as the old default rather
				// than left as the struct's `CULL_MODE_NONE`, because a reader who missed
				// the dynamic state would take that zero for a choice.
			.cull = CULL_MODE_BACK_BIT,
			.dynamic_cull = true,
			.depth_test = state.depth_test,
			// Set per draw by everything that binds one of these — `MeshPass.record`
			// puts a prepassed bucket on EQUAL with no write and everything else back
			// on what `state` says.
			.depth_write = state.depth_write,
			.dynamic_depth = true,
		}
	);
}

<*
 Builds the post-processing pipeline from a compiled module.

 The same object as `init` produces, so `Gpu.retire_pipeline` and
 `MeshPipeline.free` cover it with no new machinery. Four things differ, and each
 would be a bug if it did not:

 - No depth attachment, no depth test and no depth write. Dynamic rendering
 matches the pipeline's declared depth format against the one the attachment
 actually carries, so declaring a depth format and then beginning a pass
 without one is a validation error rather than a wasted attachment.
 - No blending. A post pass writes every pixel of the frame from the image it
 just sampled; blending it over the previous contents would compose it with an
 attachment that is about to be cleared anyway.
 - `CULL_MODE_NONE`, statically. The fullscreen triangle is clockwise on screen,
 the opposite of everything else this project draws, and
 `DYNAMIC_STATE_CULL_MODE` is deliberately *not* declared: the post draw
 follows `MeshPass.record`, which sets the cull mode per bucket, so an
 inherited dynamic value would decide whether the frame appears. Getting this
 wrong is an empty frame with no validation message.
 - `POST_PUSH_FIELDS`, not the mesh contract. There is no geometry to point at,
 so a shader required to declare `positions` could not be written.

 ## The colour format is a parameter

 In a chain every pass a script writes reads float and writes float, and the
 engine's own tonemap is the only thing that writes `target.color` — so there are
 exactly two answers, `POST_CHAIN_FORMAT` and the target's, and which one a
 pipeline was built with is not something the pipeline can be asked afterwards.

 Passing it is what keeps it out of the cache key. Deriving it from the pass's
 position would make the same body at slot 3 and at slot N two `VkPipeline`s,
 put output format in the key, and turn reordering a chain into a recompile.

 @param mod : `A module from post_source + compile_shader. Its layout is copied, not moved.`
 @param color_format : `What this pass writes — POST_CHAIN_FORMAT for a chain pass, target.color_format for the tonemap. Dynamic rendering checks it against the attachment, so a wrong one is a validation error rather than a wrong colour.`
 @return ? PUSH_BLOCK_MISMATCH : `The module does not begin its push block with a 16-byte 'info'. Reachable from a hand-written shader, not from post_source.`
*>
fn MeshPipeline? MeshPipeline.init_post(&self, Gpu* gpu, ShaderModule* mod, vk::Format color_format,
	PushFieldLayout[] contract = POST_PUSH_FIELDS[..])
{
	self.build_layouts(gpu, mod, contract)!;

	vk::ShaderModule module_handle = vk::loadShaderModule(gpu.handle, mod.spirv)!;
	defer module_handle.free(gpu.handle);

	vk::PipelineShaderStageCreateInfo[2] stages = draw_stages(module_handle);

	// Colour only. `setDepthAttachmentFormat` is absent rather than set to
	// FORMAT_UNDEFINED for readability; the zero the struct starts with is
	// FORMAT_UNDEFINED, which is how "there is no depth attachment" is spelled.
	vk::PipelineRenderingCreateInfo rendering = vk::pipelineRenderingCreateInfo()
		.setColorAttachmentFormats((vk::Format[]) { color_format });

	vk::PipelineColorBlendAttachmentState blend = vk::defaultColorBlendAttachment();
	blend.blendEnable = vk::FALSE;
	vk::PipelineColorBlendStateCreateInfo color_blend = vk::defaultColorBlendState(
		(vk::PipelineColorBlendAttachmentState[]) { blend }
	);

	// No depth of any kind, and `CULL_MODE_NONE` statically — both are the header's
	// argument, and `dynamic_cull` staying false keeps an inherited cull mode from
	// deciding whether the frame appears.
	return self.build_graphics(
		gpu,
		mod,
		{
			...GRAPHICS_PIPELINE,
			.stages = stages[..],
			.rendering = &rendering,
			.color_blend = &color_blend,
		}
	);
}

<*
 Builds a compute post pass's pipeline: `init_post`'s contract, dispatched
 rather than drawn.

 The same object as the graphics constructors produce - a `MeshPipeline`, with
 a push-descriptor set 0 checked against `POST_PUSH_FIELDS` - so a compute stage
 and a fragment stage go through the same binding helpers, the same uniform
 writes and the same `Gpu.retire_pipeline`. What differs is that there is no
 attachment, no raster state and no vertex stage, and that `bind_point` says
 COMPUTE, which is what `SampledBindings.push` and the stage's own bind read.

 ## No texture table

 The layout is set 0 alone. Everything a compute post pass samples - the chain's
 images, the script's own textures - is pushed by name into set 0, the way a
 fragment post pass's own textures are, and the table's layout was created for
 the vertex and fragment stages: binding it to a compute pipeline would be a set
 whose stages exclude the one stage that runs.

 ## One entry, and its name

 The script writes the entry point, so its name is the script's: whichever one
 compute entry the module has. Two would be two pipelines, and a module with a
 vertex or fragment entry beside it is not a compute pass.

 @param mod : `A module from compile_shader(ShaderPass.POST_COMPUTE). Its layout is copied, not moved.`
 @return ? SHADER_MISSING_ENTRY_POINT : `The module has no compute entry point, or more than one entry point of any kind.`
 @return ? SHADER_WORKGROUP_TOO_LARGE : `The @threads the body declared exceed what this device runs in one workgroup.`
 @return ? SHADER_SUBGROUP_SIZE_UNSUPPORTED : `The body asked for a @subgroup_size this device cannot promise.`
*>
fn MeshPipeline? MeshPipeline.init_post_compute(&self, Gpu* gpu, ShaderModule* mod)
{
	if (mod.entries.len() != 1 || mod.entries[0].stage != STAGE_COMPUTE)
	{
		@advise("shader: a compute pass has one compute entry point and this module has %d entries", mod.entries.len());
		return SHADER_MISSING_ENTRY_POINT~;
	}
	ShaderEntry entry = mod.entries[0];

	GpuLimits* limits = &gpu.limits;
	uint[3] size = mod.local_size;
	ulong invocations = (ulong)size[0] * size[1] * size[2];
	if (invocations == 0 || invocations > limits.max_compute_workgroup_invocations
		|| size[0] > limits.max_compute_workgroup_size[0]
		|| size[1] > limits.max_compute_workgroup_size[1]
		|| size[2] > limits.max_compute_workgroup_size[2])
	{
		return SHADER_WORKGROUP_TOO_LARGE~;
	}
	uint lanes = mod.subgroup_size;
	if (!limits.offers_subgroup(lanes)) return SHADER_SUBGROUP_SIZE_UNSUPPORTED~;

	self.build_layouts(gpu, mod, POST_PUSH_FIELDS[..], { entry }, texture_table: false)!;
	defer catch
	{
		if (self.layout != null) self.layout.free(gpu.handle);
		if (self.descriptor_layout != null) self.descriptor_layout.free(gpu.handle);
		*self = { };
	};

	vk::ShaderModule module_handle = vk::loadShaderModule(gpu.handle, mod.spirv)!;
	defer module_handle.free(gpu.handle);

	self.handle = gpu.create_compute_pipeline(module_handle, entry.name, self.layout, lanes)!;
	self.shader = mod.layout.copy();
	self.bind_point = PIPELINE_BIND_POINT_COMPUTE;
	self.local_size = size;
	return *self;
}

<*
 Builds the shadow pass's pipeline from a compiled depth shader.

 The third constructor on this type, and the one that draws no colour at all. It
 shares `build_layouts` with the other two and differs in five places, each of
 which would be a validation error or a wrong picture if it did not:

 - One shader stage, or two. A depth-only pipeline is allowed to have no fragment
 shader, so the entry list passed in is what `build_layouts` is held to instead
 of `MESH_ENTRIES` and a module without a fragment entry is not refused.
 `material.alphaTest` needs somewhere to `discard`, so that variant's list
 carries both stages and the one sampler that goes with them.
 - No colour attachment, and a depth format that is not the target's. The shadow
 map is its own image at its own extent, and dynamic rendering checks the
 declared formats against the attachments the pass actually begins with.
 - `CULL_MODE_NONE`, statically. Two reasons pointing the same way: a closed mesh
 is unaffected — its back faces are further from the light and lose the depth
 test — while an open one, a plane or a leaf card, casts nothing at all with
 either face culled from *some* light direction. And
 `DYNAMIC_STATE_CULL_MODE` is absent for `init_post`'s reason.
 - Depth tested and written, which is the whole output. `SOLID_STATE`'s two
 trues, spelled out here rather than taken from it, because `PipelineState`
 also carries a topology and a blend mode and neither means anything to a pass
 with no colour attachment.
 - `MESH_PUSH_FIELDS`, the same contract the shading pipelines are held to. That
 is not a coincidence to be tidied away: the shadow pass reads the same
 instance array and the same draw record the main pass reads, out of the same
 buffers, which is what makes a skinned character's shadow the shadow of the
 pose it is actually in.

 @param mod : `A module from compile_shader containing the entry points the entries parameter names. Its layout is copied, not moved.`
 @param entries : `The stages the module must contain and the names it is linked under: the SHADOW_ENTRIES list alone for the depth-only path, the cut-out's pair when it carries a fragment stage. The two spellings of the cut-out vertex entry are the lists above.`
 @param depth_format : `The atlas format, chosen for both depth attachment and sampling.`
 @param samples : "The scene's, for a prepass drawn inside its rendering; one for a map of its own"
 @param rigid : "Compile out skinning and morph pose via POSE_VERTICES = false"
 @return ? SHADER_MISSING_ENTRY_POINT : `The module is missing one of the entries it was held to.`
 @return ? PUSH_BLOCK_MISMATCH : `The module does not lay its push block out the way the mesh contract does. Reachable by editing shaders/shadow.shady and nothing else.`
*>
fn MeshPipeline? MeshPipeline.init_shadow(&self, Gpu* gpu, ShaderModule* mod, vk::Format depth_format,
	ShaderEntry[] entries = SHADOW_ENTRIES[..], bool dynamic_cull = false, bool density_map = false,
	uint view_mask = 0, vk::Format color = FORMAT_UNDEFINED, vk::SampleCountFlagBits samples = SAMPLE_COUNT_1_BIT,
	bool rigid = false, bool preskinned = false)
{
	// The list is both the contract the module is held to and the names its
	// stages are created under: one place, so the pipeline cannot check for one
	// entry and link another.
	bool cutout = entries.len > 1;
	self.build_layouts(gpu, mod, MESH_PUSH_FIELDS[..], entries)!;

	vk::ShaderModule module_handle = vk::loadShaderModule(gpu.handle, mod.spirv)!;
	defer module_handle.free(gpu.handle);

	// One stage, or two for a cut-out. The array is two long either way and the
	// slice below is what decides.
	vk::PipelineShaderStageCreateInfo[2] stages = {
		vk::pipelineShaderStageCreateInfo()
		.setStage(SHADER_STAGE_VERTEX_BIT)
		.setMod(module_handle)
		.setName(entries[0].name),
		vk::pipelineShaderStageCreateInfo()
		.setStage(SHADER_STAGE_FRAGMENT_BIT)
		.setMod(module_handle)
		.setName(cutout ? entries[1].name : entries[0].name), };

	uint spec_off = 0;
	vk::SpecializationMapEntry spec_entry = {
		.constantID = rigid ? POSE_VERTICES_SPEC_ID : VERTEX_SKIN_SPEC_ID,
		.offset = 0,
		.size = uint::size,
	};
	vk::SpecializationInfo spec_info = {
		.mapEntryCount = 1,
		.pMapEntries = &spec_entry,
		.dataSize = uint::size,
		.pData = &spec_off,
	};
	if (rigid || preskinned) stages[0].pSpecializationInfo = &spec_info;

	// Depth alone. `setColorAttachmentFormats` is not called rather than being
	// called with an empty slice, for the reason `init_post` leaves the depth
	// format out: the zero the struct starts with already spells "there is none".
	vk::PipelineRenderingCreateInfo rendering = vk::pipelineRenderingCreateInfo()
		.setViewMask(view_mask)
		.setDepthAttachmentFormat(depth_format);

	// Zero attachments, which is legal precisely because the rendering info above
	// declares none. Passed rather than left null so nothing has to reason about
	// which of the two spellings a driver accepts.
	vk::PipelineColorBlendStateCreateInfo color_blend = vk::pipelineColorBlendStateCreateInfo();

	// Or a colour attachment it leaves alone, for a depth prepass drawn inside
	// the scene's own rendering.
	vk::Format[1] colors = { color };
	vk::PipelineColorBlendAttachmentState[1] untouched = { { .colorWriteMask = (vk::ColorComponentFlags)0 } };
	if (color != FORMAT_UNDEFINED)
	{
		rendering = rendering.setColorAttachmentFormats(colors[..]);
		color_blend = color_blend.setAttachments(untouched[..]);
	}

	// Depth tested and written is the whole output; `CULL_MODE_NONE` statically for
	// the two reasons in the header.
	return self.build_graphics(
		gpu,
		mod,
		{
			...GRAPHICS_PIPELINE,
			.stages = cutout ? stages[..] : stages[..0],
			.rendering = &rendering,
			.color_blend = &color_blend,
			// `CULL_MODE_NONE` for the shadow map, the material's own for the depth
			// prepass: a prepass that drew a face the colour pass culls would write
			// depth in front of geometry nothing then covers.
			.cull = CULL_MODE_NONE,
			.dynamic_cull = dynamic_cull,
			.depth_test = true,
			.depth_write = true,
			.density_map = density_map,
			.samples = samples,
		}
	);
}

fn void MeshPipeline.free(&self, Gpu* gpu)
{
	if (self.handle != null) self.handle.free(gpu.handle);
	if (self.layout != null) self.layout.free(gpu.handle);
	if (self.descriptor_layout != null) self.descriptor_layout.free(gpu.handle);
	self.shader.free();
	*self = { };
}

// ============================================================================
// Compute skinning
// ============================================================================

<*
 The pipeline `shaders/skin.shady` becomes.

 The only compute pipeline in the project, and the only thing it has in common
 with `MeshPipeline` is the push-block check: there is no vertex input state to
 leave empty, no attachment format to declare, no blend mode, no cull mode, and
 no `PipelineState` to key a cache on. One shader, one pipeline, built once when
 a character first asks to be skinned this way.

 No descriptor set layout either. The mesh path needs one for its texture; this
 reads nothing but buffer device addresses, so its pipeline layout is a push
 range and nothing else.
*>
struct SkinPipeline
{
	vk::Pipeline handle;
	vk::PipelineLayout layout;
	ShaderLayout shader;
	bool ready;
}

<*
 Compiles the skinning shader and builds the compute pipeline from it.

 The same runtime compile every other shader here goes through — `compile_shader`
 takes the entry points it wants by name and stage, and `STAGE_COMPUTE` is
 one of them.

 @param mod : `A module from compile_shader containing computeMain.`
 @return ? NO_SCALAR_BLOCK_LAYOUT : `The shader reads tightly packed float3 streams, and so does everything else here.`
 @return ? PUSH_BLOCK_TOO_LARGE : `The device offers fewer push bytes than the block needs.`
 @return ? SHADER_MISSING_ENTRY_POINT : `The module has no computeMain.`
 @return ? PUSH_BLOCK_MISMATCH : `The shader's push block is not the one SKIN_PUSH_FIELDS describes.`
*>
fn SkinPipeline? SkinPipeline.init(&self, Gpu* gpu, ShaderModule* mod)
{
	return self.init_compute(gpu, mod, SKIN_ENTRIES[..], SKIN_PUSH_FIELDS[..]);
}

fn SkinPipeline? SkinPipeline.init_cluster(&self, Gpu* gpu, ShaderModule* mod)
{
	return self.init_compute(gpu, mod, CLUSTER_ENTRIES[..], CLUSTER_PUSH_FIELDS[..]);
}

fn SkinPipeline? SkinPipeline.init_cull_clusters(&self, Gpu* gpu, ShaderModule* mod)
{
	return self.init_compute(gpu, mod, CLUSTER_ENTRIES[..], CULL_CLUSTER_PUSH_FIELDS[..]);
}

fn SkinPipeline? SkinPipeline.init_cull_instances(&self, Gpu* gpu, ShaderModule* mod)
{
	return self.init_compute(gpu, mod, CLUSTER_ENTRIES[..], CULL_INSTANCE_PUSH_FIELDS[..]);
}

fn SkinPipeline? SkinPipeline.init_compute(&self, Gpu* gpu, ShaderModule* mod,
	ShaderEntry[] entries, PushFieldLayout[] contract)
{
	if (!gpu.limits.scalar_block_layout) return NO_SCALAR_BLOCK_LAYOUT~;
	if (mod.layout.push_size > gpu.limits.max_push_constants_size) return PUSH_BLOCK_TOO_LARGE~;

	check_entry_points(mod, entries)!;
	check_push_block(&mod.layout, contract)!;

	vk::PushConstantRange push_range = {
		.stageFlags = SHADER_STAGE_COMPUTE_BIT,
		.offset = 0,
		.size = mod.layout.push_size,
	};

	// No set layouts at all: everything this shader reads it reaches by address.
	self.layout = vk::pipelineLayoutCreateInfo().setPushConstantRanges({ push_range }).build(gpu.handle)!;

	vk::ShaderModule module_handle = vk::loadShaderModule(gpu.handle, mod.spirv)!;
	defer module_handle.free(gpu.handle);

	self.handle = gpu.create_compute_pipeline(module_handle, "computeMain", self.layout)!;

	// Moved, exactly as `MeshPipeline.init` moves it: the pipeline outlives the
	// module it was built from.
	self.shader = mod.layout;
	mod.layout = { };
	self.ready = true;

	return *self;
}

fn void SkinPipeline.free(&self, Gpu* gpu)
{
	if (self.handle != null) self.handle.free(gpu.handle);
	if (self.layout != null) self.layout.free(gpu.handle);
	self.shader.free();
	*self = { };
}

// ============================================================================
// The cache
// ============================================================================

<*
 One compiled shader the cache is keeping, and the inputs that produced it.

 A pipeline is `(module, render state)`. A *compile* is the module's inputs
 alone — the compiler emits byte-identical SPIR-V for a line pipeline and a
 solid one, because topology, cull mode and the depth flags are
 `VkGraphicsPipelineCreateInfo` fields the shader never sees.

 Keying both levels together costs nothing until something asks for two states
 over one module. Debug lines and `material.side` both ask, and under a single
 key each called the compiler again on input it had already compiled: measured
 at `compiles=2, hits=0` for a `MeshPass.init` that builds one shader. Roughly
 17 ms for the compile against 1 ms for the pipeline, so splitting the levels is
 worth seventeen eighteenths of the cost.
*>
struct CachedModule
{
	ulong hash;
	// The inputs that produced it, kept so a hash *hit* can be confirmed rather
	// than trusted — the same rule `gpu/texture.c3` follows when it compares
	// dimensions before believing its content hash. A 64-bit collision here would
	// build a pipeline out of a different shader, which renders something plausible
	// and wrong.
	String key;
	ShaderModule mod;
	// How many `CachedPipeline` entries were built from it. Not how many callers
	// asked: two render states over one source are two entries and one module, and
	// the SPIR-V has to outlive both. At zero the module is freed outright rather
	// than kept warm, because a source with no pipeline left is exactly the
	// accumulation eviction exists to stop.
	uint refs;
}

<*
 One pipeline the cache is keeping: which module, and over which state.

 The module is a pointer rather than a copy because a `CachedModule` holds the
 SPIR-V. It is borrowed from `PipelineCache.modules`, whose entries are heap-boxed
 for the same reason the pipelines are — a later `acquire` that grows either list
 must not move something already in use.
*>
struct CachedPipeline
{
	CachedModule* compiled;
	PipelineState state;
	MeshPipeline pipeline;
	// How many live borrows there are. `acquire` hands one out, `retain` takes
	// another, `release` gives one back — and an entry at zero is not yet freed,
	// only evictable. See `PipelineCache.trim`.
	uint refs;
	// The cache's own ordinal at the moment `refs` last reached zero, which makes
	// the eviction order least-recently-released rather than whichever the scan
	// reached first. Meaningless while `refs > 0`.
	ulong released_at;
	// The push contract it was built against, so a variant is built the same way.
	// Owned: a caller's slice may be a temporary, as a defaulted const array is.
	PushFieldLayout[] contract;
	// The entry this is a lighting variant of, or null. A variant holds one borrow
	// for as long as that entry has any - see `PipelineCache.variant`.
	CachedPipeline* variant_of;
}

<*
 Pipelines by content hash.

 An agent iterating on a shader in a loop would otherwise create hundreds of
 `VkPipeline` objects in a session, and a hit must skip the compile entirely
 rather than just the pipeline creation, because compilation is the expensive
 half — about 17 ms per compile against roughly 1 ms for the pipeline.

 That ratio is why there are two levels rather than one key. A shader compiles
 once; a pipeline is built once per render state over it. See `CachedModule`.

 Entries in both lists are heap-allocated and handed out by pointer, so a later
 `acquire` that grows either one does not move a pipeline something is already
 drawing with, or a module a pipeline entry points at.
*>
struct PipelineCache
{
	// Two levels, keyed differently. See `CachedModule` for why they are not one.
	List{CachedModule*} modules;
	List{CachedPipeline*} entries;
	// How many times the compiler was actually invoked, and how many acquires
	// were answered without it. Not diagnostics: `the_pipeline_cache_skips_the_compile`
	// asserts on these, because "the same pointer came back" would also be true of
	// a cache that recompiled and threw the result away.
	uint compiles;
	uint hits;
	// How many modules came off `shader/disk_cache.c3` instead — a miss here and a
	// hit there, which is the case the disk cache exists for and the one the
	// in-memory counters above cannot see.
	// 
	// `compiles` keeps meaning "the compiler ran", which is why this is a counter
	// of its own. Every existing test that asserts on `compiles` is asserting
	// about a compile, and a disk hit that incremented it would turn all of them
	// into tests of the wrong cache.
	uint disk_hits;
	// How many `VkPipeline` objects were built. Separate from `compiles` because
	// they are no longer the same number, and the whole point of the split is that
	// the cheap one can happen without the expensive one — a test that only watched
	// `compiles` would pass on a cache that had stopped caching pipelines at all.
	uint builds;
	// How many entries have been evicted and their pipelines retired. Asserted on
	// for the same reason `compiles` is: "the cache did not grow" would also be
	// true of a cache that never cached anything.
	uint evictions;
	// Ticks once per release-to-zero. Only its order is read — see
	// `CachedPipeline.released_at`.
	ulong clock;
}

<*
 How many unreferenced entries the cache keeps before it starts evicting.

 Not zero, and that is the whole design. Dropping an entry the instant its last
 borrow goes would make this a refcounted allocator rather than a cache: a script
 that disposes a material and builds the same one again — what an agent iterating
 on a scene does every run — would pay to rebuild a pipeline it had just given
 back.

 Not unbounded either, which is where it started: an agent iterating on a shader
 accumulated one `VkPipeline` per distinct source for the life of the process.

 Eight is one bucket per material an interactive scene plausibly cycles through,
 and it is not a number anybody measured.
 `the_pipeline_cache_evicts_what_nothing_uses` pins the behaviour rather than the
 constant.
*>
const uint MAX_UNUSED_PIPELINES = 8;

fn void PipelineCache.init(&self)
{
	self.modules.init(mem, 2);
	self.entries.init(mem, 2);
}

<*
 The key a def compile is cached under: the pass and the scripted half's
 declarations, in one canonical string.

 The generated module text would be the exact key, but building it here would
 mean assembling every module twice — once to key it and once to compile it. The
 inputs decide the text, so keying on them is the same answer with half the
 work; `disk_cache.c3` still keys the stored file on the text itself.
*>
fn String module_key(
	ShaderPass pass,
	String body,
	MaterialUniform[] uniforms,
	MaterialTexture[] textures,
	String vertex,
	bool bake) @local
{
	DString out;
	out.tinit(256 + body.len + vertex.len);
	out.appendf("pass=%d;bake=%s;", (int)pass, bake ? "1" : "0");
	out.append_string(body);
	out.append_char('\x1f');
	foreach (uniform : uniforms)
	{
		out.appendf("%s:%d:%d;", uniform.name, uniform.components, uniform.rows);
	}
	out.append_char('\x1f');
	foreach (texture : textures) out.appendf("%s;", texture.name);
	out.append_char('\x1f');
	out.append_string(vertex);
	return out.str_view();
}

<*
 The compiled module for these inputs, compiling it if it is new.

 Split out of `acquire` because it is the level with the cost in it: the SPIR-V
 depends on the def and on nothing else, so two render states over one shader
 come through here once.

 @return `Borrowed from the cache, which owns it. Null is never returned — a failure is a fault.`
*>
fn CachedModule*? PipelineCache.module_for(
	&self,
	ShaderPass pass,
	String* diagnostic,
	String body = "",
	MaterialUniform[] uniforms = {},
	MaterialTexture[] textures = { },
	String vertex = "",
	bool bake = false)
{
	@pool()
	{
		String key = module_key(pass, body, uniforms, textures, vertex, bake);
		ulong hash = content_hash((char[])key);

		foreach (existing : self.modules)
		{
			if (existing.hash != hash || existing.key != key) continue;
			self.hits++;
			return existing;
		}

		// Through the disk cache, so the *first* compile in a process can be free too —
		// the one level the in-memory cache above cannot reach.
		bool ran = false;
		ShaderModule mod = compile_shader(
			pass, &ran,
			body: body, uniforms: uniforms, textures: textures, vertex: vertex, bake: bake
		)!;
		if (ran)
		{
			self.compiles++;
		}
		else
		{
			self.disk_hits++;
		}

		if (diagnostic != null && mod.diagnostic.len > 0) *diagnostic = mod.diagnostic.copy(mem);

		if (!mod.ok)
		{
			if (diagnostic == null) io::eprintn(mod.diagnostic);
			mod.free();
			return SHADER_COMPILE_FAILED~;
		}
		if (diagnostic == null && mod.diagnostic.len > 0) io::eprintn(mod.diagnostic);

		CachedModule* entry = mem::new(CachedModule);
		entry.hash = hash;
		entry.key = key.copy(mem);
		entry.mod = mod;
		self.modules.push(entry);
		return entry;
	};
}

<*
 The pipeline for this pass and this render state, compiling it if it is new.

 `diagnostic`, when non-null, receives the compiler's text — on failure and on
 success alike, since a warning arrives with `ok == true` and is worth surfacing.
 The caller owns the string. Passing null prints to stderr instead, which is what
 the CLI and the built-in mesh pipeline want.

 @param state : `Topology, cull mode and depth behaviour. Part of the key, so two states over one module are two pipelines and one compile.`
 @param [out] diagnostic : `Receives the compiler's output verbatim, or is left alone if null. Set on warnings as well as errors — check the fault, not this.`
 @return `A pointer owned by the cache. Valid until the cache is freed.`
*>
fn MeshPipeline*? PipelineCache.acquire(
	&self,
	Gpu* gpu,
	Target* target,
	PipelineState state,
	ShaderPass pass,
	String* diagnostic = null,
	PushFieldLayout[] contract = MESH_PUSH_FIELDS[..],
	// The script's half, for `MESH_MATERIAL`: the body to splice and the
	// declarations the def emits around it. Empty for every built-in pass.
	String body = "",
	MaterialUniform[] uniforms = {},
	MaterialTexture[] textures = { },
	String vertex = "",
	bool bake = false)
{
	// The module first, and by its inputs alone. A state this cache has not seen
	// before must not reach the compiler: `CachedModule` has the measurement.
	CachedModule* compiled = self.module_for(pass, diagnostic, body, uniforms, textures, vertex, bake)!;

	foreach (entry : self.entries)
	{
		// Pointer identity is exact here in a way a hash is not — both entries came
		// out of `module_for`, which has already confirmed the inputs.
		if (entry.compiled != compiled || !entry.state.equals(state)) continue;
		// A hit takes a borrow like a miss does, so the caller's `release` is the
		// same call either way and does not have to know which it got.
		entry.refs++;
		return &entry.pipeline;
	}

	// Built into a local first, so a pipeline that fails to build leaves nothing
	// half-allocated behind. Nothing here can fail after this line.
	MeshPipeline built;
	built.init(gpu, target, &compiled.mod, state, contract)!;
	self.builds++;

	CachedPipeline* entry = mem::new(CachedPipeline);
	entry.compiled = compiled;
	entry.state = state;
	entry.pipeline = built;
	entry.refs = 1;
	entry.contract = copy_contract(contract);
	// The module is kept alive by its pipelines and by nothing else. A build that
	// failed on the line above leaves a freshly compiled module at zero — cached,
	// so the retry is free, and released at `free` rather than by eviction, which
	// only ever runs off an entry.
	compiled.refs++;

	self.entries.push(entry);
	return &entry.pipeline;
}

<*
 The entry a handed-out pipeline belongs to, or null if it came from elsewhere.

 By pointer identity, which is what the cache promised: entries are heap-boxed
 precisely so the address it returned stays the address it owns.
*>
fn CachedPipeline* PipelineCache.entry_for(&self, MeshPipeline* pipeline)
{
	if (pipeline == null) return null;
	foreach (entry : self.entries)
	{
		if (&entry.pipeline == pipeline) return entry;
	}
	return null;
}

<*
 Takes another borrow of a pipeline `acquire` already handed out.

 For a second holder of one pointer that did not go through `acquire` to get it —
 `MeshPass.create_texture_material` copies `MeshPass.pipeline` rather than asking
 the cache for the built-in shader again, because it knows the answer.

 A pointer this cache never handed out is ignored rather than faulted on. There
 is exactly one caller and it cannot produce one; a fault path here would be an
 unreachable branch in every build.
*>
fn void PipelineCache.retain(&self, MeshPipeline* pipeline)
{
	CachedPipeline* entry = self.entry_for(pipeline);
	if (entry == null) return;
	entry.refs++;
}

fn PushFieldLayout[] copy_contract(PushFieldLayout[] contract) @local
{
	PushFieldLayout[] owned = mem::new_array(PushFieldLayout, contract.len);
	owned[..] = contract[..];
	return owned;
}

<*
 `base` built over the same module and state with some shader features
 compiled out, writing a headset's eye image, or cutting its alpha test as
 coverage, building it the first time it is asked for.

 The variant is kept alive by `base`: it holds one borrow while `base` has any,
 and gives it back when `base` is released for the last time. A pipeline this
 cache did not hand out comes back unchanged.

 @param [&in] base : "A pipeline `acquire` handed out"
 @param tone : "What the variant writes"
 @param coverage : "The alpha test as sample coverage: `PipelineState.coverage`"
 @require (skip_features & ~(SKIP_ALL_FEATURES | SKIP_ALPHA_TEST | SKIP_RECEIVER_PLANE | SKIP_POSE | SKIP_SPECULAR | SKIP_VERTEX_SKIN | SKIP_RELIEF | SKIP_STOCHASTIC | SKIP_EXTRA_MAPS | SKIP_BASE_MAP | SKIP_MATERIAL_ANIM)) == 0 : "Unknown feature bits"

 @return "`base` itself when it already leaves out exactly those features, writes that tone and cuts that way"
*>
fn MeshPipeline*? PipelineCache.variant(&self, Gpu* gpu, Target* target, MeshPipeline* base, uint skip_features,
	SceneTone tone = LINEAR, bool coverage = false)
{
	CachedPipeline* entry = self.entry_for(base);
	if (entry == null) return base;
	PipelineState state = entry.state;
	if (state.skip_features == skip_features && state.tone == tone && state.coverage == coverage) return base;

	state.skip_features = skip_features;
	state.tone = tone;
	state.coverage = coverage;
	foreach (other : self.entries)
	{
		if (other.compiled != entry.compiled || !other.state.equals(state)) continue;
		if (other.refs == 0) other.refs = 1;
		if (other.variant_of == null) other.variant_of = entry;
		return &other.pipeline;
	}

	MeshPipeline built;
	built.init(gpu, target, &entry.compiled.mod, state, entry.contract)!;
	self.builds++;

	CachedPipeline* variant = mem::new(CachedPipeline);
	*variant = {
		.compiled = entry.compiled,
		.state = state,
		.pipeline = built,
		.refs = 1,
		.contract = copy_contract(entry.contract),
		.variant_of = entry,
	};
	entry.compiled.refs++;
	self.entries.push(variant);
	return &variant.pipeline;
}

<*
 Gives a borrow back.

 Not a free. At zero the entry becomes *evictable*, the same distinction
 `texture.dispose()` draws and for the same reason: the thing goes when nothing
 wants it and the cache has run out of room to be generous, not the instant one
 holder lets go. `MAX_UNUSED_PIPELINES` is where that room is argued.

 @param gpu : `The device the pipeline was built on, for the retire. Null defers the trim to the next release that has one — a pipeline cannot be destroyed without the device that made it, and holding an extra entry is the cheaper half of that trade.`
*>
fn void PipelineCache.release(&self, Gpu* gpu, MeshPipeline* pipeline)
{
	CachedPipeline* entry = self.entry_for(pipeline);
	if (entry == null || entry.refs == 0) return;

	entry.refs--;
	if (entry.refs > 0) return;

	entry.released_at = ++self.clock;
	// Its lighting variants were alive on its account alone.
	foreach (other : self.entries)
	{
		if (other.variant_of != entry || other.refs == 0) continue;
		other.refs = 0;
		other.released_at = self.clock;
	}
	self.trim(gpu);
}

<*
 Evicts least-recently-released entries until the unused ones fit in the cap.

 Linear in the number of entries, per eviction, which is the right shape here:
 the list is bounded by the cap plus whatever is live, and the alternative — a
 second list threaded in release order — is a second thing to keep in step for a
 scan over a few dozen pointers.
*>
fn void PipelineCache.trim(&self, Gpu* gpu)
{
	if (gpu == null) return;

	while (true)
	{
		uint unused = 0;
		sz oldest   = 0;
		bool found  = false;
		foreach (i, entry : self.entries)
		{
			if (entry.refs > 0) continue;
			unused++;
			if (!found || entry.released_at < self.entries[oldest].released_at)
			{
				oldest = (sz)i;
				found = true;
			}
		}
		if (!found || unused <= MAX_UNUSED_PIPELINES) return;
		self.evict_at(gpu, oldest);
	}
}

<*
 Drops one entry: off the list, into the deletion queue, and its module with it
 if that was the last pipeline holding it.

 The pipeline is copied out before the entry is freed, and retired rather than
 destroyed — a command buffer submitted two frames ago may still bind it.
*>
fn void PipelineCache.evict_at(&self, Gpu* gpu, sz index)
{
	CachedPipeline* entry = self.entries[index];
	self.entries.remove_at(index);
	foreach (other : self.entries) if (other.variant_of == entry) other.variant_of = null;

	gpu.retire_pipeline(entry.pipeline);

	CachedModule* compiled = entry.compiled;
	if (compiled != null && compiled.refs > 0)
	{
		compiled.refs--;
		// Freed outright rather than kept warm. A module whose pipelines have all
		// been evicted is SPIR-V for a source nothing draws with, and holding it
		// would leave half of the accumulation still accumulating.
		if (compiled.refs == 0) self.drop_module(compiled);
	}

	free(entry.contract);
	mem::free(entry);
	self.evictions++;
}

<*
 Frees a module and takes it off the list. Its last pipeline is already gone.
*>
fn void PipelineCache.drop_module(&self, CachedModule* compiled)
{
	foreach (i, existing : self.modules)
	{
		if (existing != compiled) continue;
		self.modules.remove_at((sz)i);
		break;
	}
	compiled.mod.free();
	if (compiled.key.ptr != null) compiled.key.free(mem);
	mem::free(compiled);
}

fn void PipelineCache.free(&self, Gpu* gpu)
{
	// Pipelines before modules, because a pipeline borrows the module it was built
	// from. Nothing here reads it — the layout was copied, not borrowed — but the
	// order is the one the ownership says, so a future field that does borrow does
	// not become a use-after-free discovered at teardown.
	foreach (entry : self.entries)
	{
		entry.pipeline.free(gpu);
		free(entry.contract);
		mem::free(entry);
	}
	self.entries.free();

	foreach (compiled : self.modules)
	{
		compiled.mod.free();
		if (compiled.key.ptr != null) compiled.key.free(mem);
		mem::free(compiled);
	}
	self.modules.free();
	*self = { };
}

