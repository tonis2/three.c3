<*
 Loaded glTF files: meshes uploaded once, textures deduplicated across all of
 them.

 Three decisions here are cheap now and expensive later:

 - One uploaded mesh per glTF primitive, never a soup. An instance is an
 immutable asset reference plus a transform, so `Scene` has to be able to name
 a mesh and place N copies of it — the exact opposite of welding a scene into a
 single triangle soup, which is what a rigging tool wants.

 - Textures deduplicated by content hash across every asset already loaded, not
 merely within one file. Two kit pieces exported from the same source share
 their images, and a scene built out of a kit uploads each image once. That is
 why the texture list and the 1x1 white stand-in live on `Assets` rather than
 on `Asset`.

 - A `TriBVH` per unique mesh, built at upload. It is not read until
 `scene/pick.c3` needs it, but it is per *mesh* rather than per instance — a
 thousand copies of a wall cost one tree — and building it here is what makes
 that true without a second pass over the file. The cost is honest: the
 positions and a triangle index array stay resident on the CPU for the life of
 the asset, because the tree points at them.

 ## There are no descriptor pools

 `VK_KHR_push_descriptor` lets the draw loop specify the image and sampler inline
 in the command buffer, so there is no set to allocate, no pool to size, and no
 lifetime to keep in step with the texture list.

 What that buys is not deleted code but deleted *coupling*: allocating sets means
 `Assets.load` needs a `MeshPipeline*`, which means the asset table knows what a
 pipeline is and every texture set is bound to one particular layout. Materials
 make that actively uncomfortable — a set baked against the mesh pipeline's
 layout, bound into a material pipeline's, is legal only by an argument about
 layout compatibility that a future shader could quietly break.

 The extension is required rather than probed-and-worked-around, exactly as
 `VK_KHR_dynamic_rendering` is: `Gpu.limits.push_descriptor` is queried and a
 device without it is refused with a sentence. Both are baseline on every driver
 this targets.
*>
module three;

import ktx::basis;
import std::io;
import std::io::file;
import std::collections::list;
import std::thread;
import std::os; // num_cpu: std::thread::cpu answers 1 on Android
import std::time;
import std::math;
import std::math::vector;
import std::math::matrix;
import std::math::quaternion;
import vk;
import gltf;
import image;
import image::png;
import image::jpeg;
import collision;

excuse
	ASSET_HAS_NO_MESHES, UNSUPPORTED_IMAGE, TEXTURE_UNREADABLE, TEXTURE_FORMAT_UNKNOWN, TEXTURE_BIT_DEPTH,
	TEXTURE_LAYER_OUT_OF_RANGE;

<*
 A handle to a loaded asset: which slot, and which occupant of it.

 The same two fields as `NodeId`, for the same reason. Without unloading, an
 asset index is a promise the table never breaks — nothing is ever freed, so slot
 7 means one file forever. Unloading breaks that promise: slot 7 is handed to the
 next load, and a script still holding the old index would place somebody else's
 mesh with nothing anywhere reporting an error.

 The generation turns that silence into a sentence. `free_slot` climbs it, so
 `Assets.slot` can tell "the asset that is there now" from "the asset that was
 there when you asked".

 Nothing in the renderer compares generations in a hot loop: `bucket_key` packs
 the index alone, because two *live* nodes naming the same slot necessarily agree
 about its generation — an asset with a live node has a non-zero refcount and is
 never swept.
*>
struct AssetId
{
	uint index;
	uint generation;
}

const AssetId NO_ASSET = { uint::max, 0 };

fn bool AssetId.is_set(self) => self.index != uint::max;
fn bool AssetId.equals(
	self,
	AssetId other
) @operator(==) => self.index == other.index && self.generation == other.generation;

<*
 One layer of `CUSTOM_materials_layers`, resolved to texture slots.

 The texture fields are indices into `Assets.textures`, or -1, and each holds one
 reference for as long as this record does — released by `GpuMesh.release_layers`
 beside the base colour map's own release. `mask_texture` is -1 when the layer
 reads a channel of the material's shared mask instead of carrying one of its own.
*>
struct GpuLayer
{
	String name; // owned
	float[4] base_color;
	float[3] emissive_factor;
	int texture;
	int normal_texture;
	int emissive_texture;
	int mask_texture;
	// Packed glTF's way — green is roughness, blue is metalness — and multiplied
	// by the two factors below, exactly as a core material's is.
	int metallic_roughness_texture;
	// The relief, read by `parallax_uv` in the generated body.
	int height_texture;
	// Optional linear grayscale detail breakup map (`detailTexture`).
	int detail_texture;
	float metallic;
	float roughness;
	// The extension's own bump pair, kept apart rather than multiplied together
	// here: the JS side wants both, because a stack exported again has to write
	// the two numbers the file had.
	float bump_strength;
	float bump_distance;
	float height_blend;
	float height_offset;
	float detail_strength;
	float[2] detail_uv_scale;
	float[2] detail_uv_offset;
	// This layer's `KHR_texture_transform`, **relative to the base material's** —
	// `relative_uv` has why, and it is the whole of why a layer tiles right on a
	// material that already tiles. Scale 1 offset 0 for a layer that states none.
	float[2] uv_scale;
	float[2] uv_offset;
	// Optional KHR_texture_transform on `mask.texture` (scale 1, offset 0 when absent).
	float[2] mask_uv_scale;
	float[2] mask_uv_offset;
	// Optional vertex-color attribute name when `mask_source == VERTEX_COLOR` (owned; empty = COLOR_0).
	String mask_attribute;
	// The extension's `LayerBlendMode` and `LayerMaskChannel` ordinals, passed
	// through to the JS side as numbers and turned into names there. Kept as the
	// enum's own numbering rather than re-spelled, so the two ends cannot drift.
	uint blend_mode;
	uint mask_channel;
	// `LayerMaskSource.NONE` for a layer with no mask, which is visible everywhere.
	// A `VERTEX_COLOR` mask survives to here as itself rather than being dropped:
	// the JS side refuses it by name, and it can only do that if it is told.
	uint mask_source;
	float opacity;
	bool invert;
	bool enabled;
}

<*
 A material's whole layer stack, as one mesh resolved it.

 `present` is false for the overwhelming majority of meshes — every primitive
 whose material never carried the extension — and everything else is then empty.

 Resolved per `GpuMesh` rather than per glTF material. Several primitives may
 share one material, and resolving once per material would be fewer walks; it
 would also mean a stack outliving the meshes that named it, a second refcount to
 say when it may go, and a lifetime that is not the one `GpuMesh.texture` already
 has. Per mesh, each primitive holds its own references to the same slots exactly
 as it does for the base colour map, and `ImageMemo` still collapses the
 *uploads* — which is where the cost actually was.
*>
struct GpuLayers
{
	bool present;
	// The material's shared mask, sampled once and read by channel. -1 when every
	// layer carries its own or none of them has one. Holds a reference like the
	// per-layer textures do.
	int mask_texture;
	// The *base* material's height map and its bump pair — the extension's own
	// `base` object, which is where a height map has to live because core glTF has
	// no slot for one. -1 for a material with no relief under its stack.
	int height_texture;
	float bump_strength;
	float bump_distance;
	List{GpuLayer} layers;
}

<*
 What the primitive's glTF material said, beyond the base colour and its map.

 ## Why this is a record and not a Material

 A `Material` here would be a *modelling* decision — what a glTF material becomes
 on this side — before it is a loading one. So this is not a material: it is what
 the file said, with the images uploaded and their colourspaces right, handed to
 the script through `ref.material` the way `ref.layers` hands over a layer stack.
 The script decides what to build from it, through the same constructors a
 hand-written material goes through.

 That closes an asymmetry: a normal map is reachable from a script and would
 otherwise be unreachable from a `.glb`.

 ## The five maps

 Normal, occlusion, metallic-roughness, emissive and height are each one of
 `MeshLambertMaterial`'s own maps, so the built-in shader draws all five. The
 height map is the extension's, on a material with no stack: core glTF has no
 slot for one.

 ## The colourspaces are the load-bearing part

 `load_material_texture`'s header has the argument. Four of these five are data
 rather than pictures — a direction, a weight, two weights, a distance — and go
 in `LINEAR`; emissive is a colour somebody looked at and goes in `SRGB`. The
 decode memo is keyed on `(image, space)`, so a file using one image as both a
 colour map and a data map gets two uploads rather than one wrong one.

 ## Alpha

 `alpha_mode` and `alpha_cutoff` are carried and nothing here acts on them, for
 the reason above: blending is a property of a *pipeline*, so it is a property of
 the material a script builds, and this is the file talking.
 `asset.instantiate({ materials: true })` is the door that acts on it.
*>
struct GpuMaterial
{
	// False for a primitive that names no material at all, which is a real glTF and
	// means "the default material" — `bool` rather than a sentinel index for
	// `GpuLayers.present`'s reason: the zero fill is then the right answer.
	bool present;
	// The glTF material's name, owned by this record (empty when unnamed).
	String name;
	// `gltf::AlphaMode.ordinal` — OPAQUE, MASK or BLEND.
	uint alpha_mode;
	float alpha_cutoff;
	bool double_sided;

	// -1 for every one of these when the file named no image, which is what
	// `NO_TEXTURE` means everywhere else here. Each holds a reference for as long
	// as this record does — `GpuMesh.release_material` gives them back.
	int normal_texture;
	int occlusion_texture;
	int emissive_texture;
	int metallic_roughness_texture;
	// The relief of a material whose `CUSTOM_materials_layers` carries only its
	// `base` object: a Principled BSDF with a height map in its Bump node. A stack
	// keeps its own in `GpuLayers.height_texture`, so this is -1 under one.
	int height_texture;
	// Metres, top to bottom: the extension's bump strength times its distance.
	float height_scale;

	float[3] emissive_factor;
	float emissive_strength;
	float metallic;
	float roughness;

	// The one `KHR_texture_transform` every map of this material shares, as
	// `material.repeat` and `material.offset`. `material_uv_transform` has why
	// there is one rather than five; scale 1 offset 0 is the identity either
	// setter would take, and is what a file that wrote none arrives with.
	float[2] uv_scale;
	float[2] uv_offset;
	// Optional KHR_texture_transform on `mask.texture` (scale 1, offset 0 when absent).
	float[2] mask_uv_scale;
	float[2] mask_uv_offset;
}

<*
 One glTF primitive, uploaded.

 A glTF *mesh* is a list of primitives, each with its own material, and the
 renderer's unit of work is the primitive rather than the mesh — so this is what
 the instance table keys on. The mesh's name is carried on every primitive it
 produced so a mesh can still be found by name.
*>
struct GpuMesh
{
	// Owned. `gltf::Mesh.name` is freed by `GltfStream.close`, so keeping the
	// pointer would leave every mesh named by freed memory — invisible until
	// something actually reads a name, which is what `Assets.find_mesh` does.
	String name;

	// Streams, tightly packed. `positions` is the only one that must exist.
	vk::Memory positions;
	vk::Memory normals;
	vk::Memory uvs;
	// A generated, non-tiling coordinate stream used only by the static light
	// cache. Material maps continue to read `uvs`.
	vk::Memory lightmap_uvs;
	// glTF's COLOR_0, as float4 per vertex whatever width the file stored it at.
	// Uploaded only for a file that carries the attribute, which is a small
	// minority of them — and read only by a material body, since no built-in
	// shading here has a use for it. `layers.js` is what asked for it: the
	// extension lets a layer take its mask from a colour attribute.
	vk::Memory colors;
	// glTF's COLOR_1 dedicated vertex-mask stream (`FLAG_HAS_MASK_COLORS`).
	vk::Memory mask_colors;
	// glTF's TANGENT, as float4 per vertex (xyz direction, w handedness) whatever
	// width the file stored it at. Uploaded only for a file that carries the
	// attribute; `FLAG_HAS_TANGENTS` is what tells the shader it is there.
	vk::Memory tangents;
	// glTF's JOINTS_0 and WEIGHTS_0: four influences per vertex, naming joints by
	// their position in the skin's own array. Uploaded as `uint[4]` and `float[4]`
	// whatever width the file stored them at — 32 bytes a vertex, on geometry every
	// copy of the character shares, which is why widening is cheaper than the
	// 16-bit device features reading them narrow would require.
	vk::Memory joints;
	vk::Memory weights;
	// glTF morph targets: `morph_targets` blocks of `vertex_count` `MorphDelta`
	// each, target-major, so target t's displacements are contiguous and the
	// shader's inner loop walks one block per target. Empty on the overwhelming
	// majority of files, which carry none.
	vk::Memory morph;
	vk::Memory indices;
	// Spatial 64-triangle clusters for GPU compute sub-object culling (empty below MESH_CLUSTER_MIN_TRIS).
	vk::Memory clusters;
	uint cluster_count;
	// Local bounding sphere `{ cx, cy, cz, r }` for GPU compute instance culling.
	float[4] bounding_sphere;
	uint vertex_count;
	uint index_count;
	// True when `indices` holds `ushort` values instead of `uint`.
	bool short_indices;
	bool has_normals;
	bool has_uvs;
	bool has_colors;
	bool has_mask_colors;
	bool has_tangents;
	// The uvs are a glTF's, whose v runs down the image, rather than a generated
	// shape's, whose v runs up — `FLAG_UV_V_DOWN`, read by the derivative normal-map
	// frame. Set where a mesh is read out of a file and nowhere else.
	bool uv_v_down;
	// The COLOR_0 above is a layer mask rather than a tint, so the built-in shader
	// must not multiply it into the albedo — `FLAG_COLORS_ARE_MASK`, which is where
	// the argument is. True when this primitive's material carries
	// `CUSTOM_materials_layers` at all, empty stack included.
	bool colors_are_mask;
	// Both skin streams are present and cover every vertex. The skin *itself* is on
	// the node rather than here (`AssetNode.skin`), because that is where glTF puts
	// it; this only says the geometry can be posed at all.
	bool has_skin;
	// How many blocks `morph` holds. Zero is "this mesh does not morph" and is
	// what every mesh in every file without the attribute carries.
	uint morph_targets;
	float[4] base_color;
	// Index into `Assets.textures`, or -1 for "no texture": the material samples
	// the shared 1x1 white image instead.
	int texture;
	// `CUSTOM_materials_layers`, if this primitive's material carried it. Empty and
	// `present == false` otherwise, which is every mesh in every file that was not
	// authored with the extension.
	// 
	// Unlike `texture`, the zero fill is correct here, because the field that
	// decides whether anything is read is a bool rather than an index: a
	// construction site that forgets this gets `present == false` and a mesh with
	// no stack, which is exactly what a mesh with no stack should be.
	GpuLayers layers;
	// What the glTF material said beyond the base colour — see `GpuMaterial`.
	GpuMaterial material;
	collision::Aabb3 bounds;

	<*
	 Whether this mesh's own TEXCOORD_0 can carry a lightmap tile.

	 Three questions, measured once when the geometry is uploaded and never again:
	 the mesh has uvs, they stay inside [0,1], and they do not overlap themselves —
	 the summed area of the triangles in uv against the area of the region they
	 actually cover, rasterised. Over 1.05 is two pieces of surface sharing texels,
	 which is exactly what a trim sheet and a tiled ground do on purpose and what a
	 light map cannot survive.

	 It is the contract rather than a list: a mesh unwrapped in Blender and
	 re-exported becomes eligible the moment its uvs pass, with nothing here to
	 update. `three.lights.bake()` is the only reader.
	*>
	bool lightmap_eligible;
	// True when `lightmap_uvs` is a conservative axis projection rather than
	// the material's TEXCOORD_0.
	bool lightmap_generated;
	// The two areas that measurement produced, kept because the tile size needs
	// them: metres of surface per unit of uv is `sqrt(local_area / uv_area)`, and
	// a texel density in metres becomes a tile size from that. Zero on a mesh that
	// was never measured.
	float lightmap_uv_area;
	float lightmap_local_area;

	// Picking, in mesh-local space. The tree holds raw pointers into the two arrays
	// beside it, so all three live and die together.
	Vec3[] hull_positions;
	collision::Triangle[] hull_triangles;
	collision::TriBVH* bvh;
	// The triangles close a convex solid, wound outwards: a collider proxy, for an
	// implicit shape or a convex hull. A point behind every face is inside it, which
	// is how `Scene.overlap_capsule` finds a capsule no surface is near. Every
	// other mesh is a surface with no inside.
	bool solid;

	// ---- Lazily uploaded ------------------------------------------------
	// 
	// `Assets.load` describes a file rather than uploading it, so a mesh slot
	// exists from the moment the JSON is parsed and everything above this line
	// except `name`, `bounds` and `vertex_count` is empty until something draws
	// it. Those three come out of the JSON: a POSITION accessor's `count` and its
	// required `min`/`max`, the same reading `inventory.c3` does.

	// How many live nodes name this mesh. Per mesh rather than per file, which is
	// what lets one unused piece of a kit go while its neighbours stay —
	// `Scene.create_slot` and `Scene.kill` maintain it, the same two places that
	// maintain `Asset.refs`, which is the sum of these.
	uint refs;

	// Whether the streams above are on the device. A mesh with `refs > 0` and
	// `uploaded == false` is one whose upload failed; it draws nothing and does not
	// pick, which is the same answer a material whose texture would not decode gets.
	bool uploaded;

	// Where to read it from when that happens: indices into the file's own `meshes`
	// and that mesh's `primitives`. Meaningless for a generated shape, which has no
	// file and is uploaded at the moment it is built.
	int gltf_mesh;
	int gltf_primitive;
	// Index into the file's `materials`, or -1 when the primitive names none.
	// Read from JSON in `describe_primitive` so `KHR_animation_pointer` can bind
	// material channels before any mesh uploads.
	int gltf_material;
}

<*
 Vulkan index format matching this mesh's uploaded index buffer.

 @return "INDEX_TYPE_UINT16 when indices were narrowed, otherwise INDEX_TYPE_UINT32"
*>
fn vk::IndexType GpuMesh.index_type(&self) => self.short_indices ? INDEX_TYPE_UINT16 : INDEX_TYPE_UINT32;

<*
 One copy placed by `EXT_mesh_gpu_instancing`: where it sits relative to the node
 carrying it, and the tint it draws with.

 The tint is the extension's `_COLOR_0`, an application-specific attribute read
 by the same instance index as the transforms — see `scene/export.c3` for the
 half that writes it. A file that has transforms and no colours leaves this white
 for every copy, which is the identity `Node.color` already multiplies by, so
 nothing downstream has to know which kind of file it came from.
*>
struct AssetInstance
{
	Vec3 position;
	Quaternionf rotation;
	Vec3 scale;
	float[4] color;
}

<*
 One glTF node: a local transform, the meshes it draws, and its children.

 Without this the loader produces a flat list of primitives and every one of them
 is dropped at the origin — correct for a file that bakes its transforms into the
 vertices and silently wrong for one that does not, so a kit exported with each
 piece positioned by its node renders as a heap. Two fixtures with identity nodes
 catch nothing.

 Two other things need it: `asset.instantiate()` wants a hierarchy to
 instantiate, and a glTF animation channel addresses a *node index*, so without
 the tree there is nothing to animate.

 Transforms are stored decomposed rather than as the matrix, because that is what
 a `three::Node` holds and what an animation channel writes into. glTF lets a
 node state either a matrix or a TRS triple; `local_matrix` resolves that, and
 this decomposes the result — one path rather than two, at the cost of a
 round-trip through a matrix for the TRS case that is exact to float precision.
*>
struct AssetNode
{
	String name; // owned
	String uid;  // owned, glTF 2.1 node uid or ""

	Vec3 position;
	Quaternionf rotation;
	Vec3 scale;

	// The copies `EXT_mesh_gpu_instancing` placed on this node, or empty for the
	// ordinary node that draws once. Owned. `flatten` turns each of these into an
	// entry of its own, so nothing past that walk has to know the difference
	// between a file that instanced its crates and one that listed them.
	List{AssetInstance} instances;

	// The half-open range of `Asset.meshes` this node draws. A glTF *mesh* is a
	// list of primitives and every primitive became its own `GpuMesh`, so a node
	// naming one glTF mesh can draw several — which is why this is a range and not
	// an index. `mesh_count == 0` is a group.
	uint first_mesh;
	uint mesh_count;

	// Which of `Asset.skins` poses this node's mesh, or -1 for the ordinary node
	// that is placed by its own transform.
	// 
	// On the node and not on the mesh, because that is where glTF puts it: the
	// vertex attributes name joints by position in *this* skin's array, so the same
	// primitive under two nodes with two skins is two different poses of one piece
	// of geometry. Nothing downstream has to resolve that — the pose offset is per
	// instance, so two skins can share a bucket and still draw correctly.
	int skin;

	// Which of `Asset.bodies` this node's `KHR_physics_rigid_bodies` block became,
	// or -1 for the ordinary node the file said nothing about. Filled by
	// `record_physics`, which runs after this list is built.
	int body;

	// Index into `Asset.external_files` for a glTF 2.1 external asset reference,
	// or -1 for an ordinary node.
	int external_file;

	// Indices into `Asset.nodes`. Owned.
	List{uint} children;

	// The node's glTF `extras` — Blender's custom properties — as JSON text, or
	// "" for none. Owned. Every entry `flatten` makes from this node carries it.
	String extras;
}

<*
 One `KHR_lights_punctual` light, on the node that placed it, in world space.

 Kept as a description rather than turned into one of the renderer's four light
 slots, because the two questions are separate: what the file says, and which of
 its lights a scene has room for. `three.lights` holds four and a level may
 author twenty, so the choosing belongs to whoever is building the scene —
 `asset.lights` is what they choose from.

 **World, not local.** A directional light shines down its node's -Z and a point
 light stands at its node's translation, and both of those are answers about the
 node's *world* transform: a lantern parented to a boat is where the boat is. The
 node chain is walked once here rather than by every reader.

 `direction` is the way the light travels — the node's -Z — and is the negation of
 the surface-to-light vector `three.light.direction` holds. Naming it after what
 the file means rather than after what this renderer wants is what keeps the one
 negation in the importer instead of in every script.
*>
struct AssetLight
{
	// The *node's* name, not the light's: gltf.c3l parses the extension's lights
	// without their names, and an exporter names the node and the light the same
	// thing anyway. Owned.
	String name;

	// `gltf::LightType`'s ordinal — 0 directional, 1 point, 2 spot — passed
	// through untranslated, exactly as the layer stack's blend modes are.
	uint kind;

	float[3] color;
	float intensity;

	// The extension's `range`, in metres, or 0 when the file named none. See
	// `GLTF_RANGE_UNSET`.
	float range;

	// Radians, and meaningful only for a spot.
	float inner_cone;
	float outer_cone;

	Vec3 position;
	Vec3 direction;
	Vec3 right;
	Vec3 up;
	uint area_shape;
	float width;
	float height;
	float spread;

	// The glTF node this light hangs on, so a script can find the same node in an
	// instantiated tree.
	int gltf_node;
}

<*
 One glTF camera, on the node that placed it, in world space.

 Same bargain as `AssetLight`: the file's answer, not this renderer's camera. A
 glTF camera is an eye and a heading; the turntable here is a target, a boom and
 two angles, and turning one into the other needs a distance the file does not
 carry — so `distance` is derived here, once, rather than guessed by each script.

 **The distance is where the view ray passes the middle of the file.** The
 picture does not depend on it at all — any positive distance along -Z puts the
 eye in the same place looking the same way — but the orbit *point* does, and it
 is what a drag turns around and what the near and far planes are derived from.
 The middle of the asset's bounds is the point a camera composed in Blender was
 almost certainly composed around.
*>
struct AssetCamera
{
	// The node's name, for `AssetLight.name`'s reason and one more: gltf.c3l's
	// `Camera.name` borrows from the JSON tree, which is freed after the parse.
	String name;

	Vec3 position;
	// The node's -Z and +Y in world space, both unit length.
	Vec3 forward;
	Vec3 up;

	// How far down `forward` the orbit point sits. See the struct's note.
	float distance;

	// Radians, as the file states it, and vertical — which is what
	// `Camera.projection` wants and why no conversion happens here.
	float yfov;
	float znear;
	float zfar;
	// The file's `aspectRatio`, or 0 when it named none — which glTF says means
	// "use the viewport's", and which is what this renderer does regardless.
	float aspect;

	int gltf_node;
}

<*
 What gltf.c3l puts in a point light's `range` when the file names none.

 glTF's own answer for an absent range is "infinite", which a windowed falloff
 cannot use, so the library substitutes fifty metres — and having done so there is
 no way left to tell that file apart from one that authored exactly fifty. This
 reports the substitution as 0, "the file said nothing", and lets the importer
 pick its own default; a file that really did write fifty loses the difference,
 which is the smaller of the two wrong answers.
*>
const float GLTF_RANGE_UNSET = 50.0f;

<*
 One glTF skin: which nodes are its joints, and how each one gets from the mesh's
 bind pose into its own space.

 Read at `Assets.load` from the JSON chunk, except for the matrices. The joint
 list is JSON and costs nothing; `inverse_bind` is an accessor and has to be paged
 in, which `Assets.ensure_poses` does at the same moment it bakes — so a file that
 describes a skeleton and never draws it reads no matrices.

 `bind` is the inverse of `inverse_bind`, kept to recover a bone's world
 transform out of a baked pose (`pose * bind`), used by bone sockets.
*>
struct AssetSkin
{
	// glTF node indices, in the skin's own order — which is what a vertex's
	// JOINTS_0 indexes, and why this may not be sorted or contiguous.
	List{uint} joints;
	List{Matrix4f} inverse_bind;
	List{Matrix4f} bind;

	// Where this skin's rest pose sits in `Asset.poses`, in matrices. Valid from
	// the moment the buffer is baked, and what a skinned node's `pose` starts at so
	// a character that has never played draws its bind pose.
	uint rest_offset;

	// Whether `inverse_bind` and `bind` have been read. False until the bake.
	bool loaded;
}

struct AssetNavigationProfile
{
	String name;
	String source_hash;
	NavSettings settings;
	Vec3 origin;
	int nx, ny, nz;
	int[] cells;
	uint components;
	uint largest_component;
	uint solid_cells;
	uint floor_cells;
}

fn void free_navigation(Asset* asset)
{
	foreach (&profile : asset.nav_profiles)
	{
		profile.name.free(mem);
		profile.source_hash.free(mem);
		if (profile.cells.len > 0) mem::free(profile.cells);
	}
	asset.nav_profiles.free();
	asset.nav_profiles = { };
}

<*
 One resolved entry from glTF 2.1's top-level `files` array.
 `path` is the referenced file path (relative URI resolved against the parent
 asset's directory, with any `#id` fragment stripped into `node`). `asset` is
 populated once the parent asset is adopted into `Assets`.
*>
struct AssetExternalFile
{
	String name; // owned
	String uri;  // owned
	String path; // owned
	String node; // owned (#fragment target uid/name, or "" for whole file)
	AssetId asset;
}

struct Asset
{
	String path; // owned
	List{GpuMesh} meshes;
	collision::Aabb3 bounds;
	List{AssetExternalFile} external_files;

	// The file's skins, or empty for the overwhelming majority of files that have
	// none. `AssetNode.skin` indexes this.
	List{AssetSkin} skins;

	// ---- The baked poses -----------------------------------------------------
	// 
	// Every clip of every skin, sampled at a fixed rate and folded through the
	// inverse bind pose. Device-local and immutable, which is the whole reason a
	// crowd is affordable: a hundred characters at a hundred phases read a hundred
	// different offsets of this and nothing is written per frame. See
	// `scene/skin.c3`.

	vk::Memory poses;
	List{BakedPose} baked;

	// A CPU copy of `poses`, and empty until something asks where a bone is —
	// `Assets.ensure_pose_mirror`, which is the only thing that fills it and has
	// the argument for why it re-bakes rather than keeping the array the bake
	// already built. A file nothing is socketed to never allocates it.
	Matrix4f[] pose_mirror;
	// How many `Matrix4f` the buffer holds, which `stats()` reports as bytes and
	// which bounds every offset written into an instance.
	uint pose_matrices;

	// The union, over every baked frame and joint, of the asset's bind-pose box
	// transformed by that joint's matrix. What a skinned node is culled against,
	// because a character with its arms up does not fit the box its bind pose drew
	// — and computing it here costs a walk of numbers the bake already has, where
	// computing it per frame would cost a pass over every vertex.
	collision::Aabb3 skinned_bounds;

	// The file's node hierarchy, and the indices into it that nothing is a child
	// of. Empty for an asset with no nodes at all — a generated primitive, or a
	// glTF that declares meshes and no scene — and `Assets.flatten` falls back to
	// listing the meshes flat when it is.
	List{AssetNode} nodes;
	List{uint} roots;

	// The file's `KHR_lights_punctual` lights and its cameras, placed in world
	// space at load. Both are JSON and cost nothing, and both are empty for the
	// overwhelming majority of files that carry neither. `asset.lights` and
	// `asset.cameras` are what a script reads them through.
	List{AssetLight} lights;
	List{AssetCamera} cameras;
	List{AssetNavigationProfile} nav_profiles;

	// What the file said collides — `scene/collider.c3`. Empty, and `has_physics`
	// false, for every file that does not carry `KHR_physics_rigid_bodies`, which
	// is what keeps `instantiate({ physics: true })` a no-op on one.
	List{AssetBody} bodies;
	List{AssetJoint} joints;
	bool has_physics;

	// The file's own glTF `extras` as JSON text, or "" for none — `asset.extras`.
	// Owned.
	String extras;

	// How a generated shape was described, for the exporter and for nothing else.
	// `Primitive.build` regenerates its positions, normals and uvs from these eight
	// numbers, which is why they are kept and the CPU streams are not — thirty-two
	// bytes per asset against twenty per vertex. `has_primitive` is false for a
	// file, a convex hull and a line shape.
	Primitive primitive;
	bool has_primitive;

	// The grid behind a `TerrainGeometry`, kept where `primitive` is kept: both are
	// how a generated shape was described. The difference is what reads them —
	// `primitive` exists for the exporter, and this exists because `heightAt` is
	// the whole point of the shape. Owned, and freed by `free_slot` with the
	// meshes.
	Heightfield terrain;
	bool has_terrain;

	// The concatenated streams behind a `MergedGeometry`, kept where `terrain`
	// is kept: both are a generated asset holding more than `upload_built`'s
	// picking tree can give back to the exporter. `read_geometry` copies it out
	// exactly rather than falling back to the hull path's averaged normals and
	// projected uvs, which is the whole reason a merge is worth doing rather
	// than a script tessellating the same triangles by hand. Owned, and freed
	// by `free_slot` with the meshes. See `scene/merge.c3`.
	GeometryBuilder merged;
	bool has_merged;

	// The file, still open. `Assets.load` parses the JSON and stops, so the document
	// and its mmapped buffer have to stay until the last mesh in them is uploaded
	// or the asset is freed. `has_stream` is false for a generated shape.
	gltf::GltfStream stream;
	bool has_stream;

	// The decode memo and the pre-pass's blocks, which outlive one `load` for the
	// same reason the stream does: two meshes sharing a material may be uploaded
	// an hour apart.
	AssetImages images;

	// The file's animation clips, named and measured at load and with their curves
	// read on first play — `scene/animation.c3`. On the asset because keyframes are
	// immutable data a hundred copies of a character share; the *player* is per
	// instance and lives on `Scene`.
	List{AnimationClip} clips;

	// Rest values of each glTF material in `stream.gltf.materials`, read once at
	// load from JSON for `KHR_animation_pointer` material channel evaluation.
	List{AssetMaterialRest} material_rests;

	// The number of live `Mesh` nodes pointing here, maintained by
	// `Scene.create_slot` and `Scene.kill` — the two places a node can start or
	// stop naming an asset — so there is one implementation of it rather than one
	// per caller.
	// 
	// Zero means unloadable, and it means it completely. In Three.js you need an
	// explicit `.dispose()` because anything can hold a hidden reference to a
	// buffer; here nothing can, because there is no accessor from an asset to its
	// data. That is the same refusal that made every expressible scene one draw
	// call per mesh, paying for a second thing.
	uint refs;

	// Slot bookkeeping, mirroring `Node`. `generation` climbs when the slot is
	// freed, which is what makes every outstanding `AssetId` to it stale.
	uint generation;
	bool alive;
	// True after `Assets.reload` replaced this path while live nodes still
	// hold references to this occupant.
	bool superseded;
}

<*
 Rest values of one glTF material from JSON, used by `KHR_animation_pointer`
 blending and partial overrides (e.g. animating only UV offset while keeping
 static UV scale from `KHR_texture_transform`).
*>
struct AssetMaterialRest
{
	float[4] base_color;
	float[3] emissive_factor;
	float emissive_strength;
	float[2] uv_scale;
	float[2] uv_offset;
	// Optional KHR_texture_transform on `mask.texture` (scale 1, offset 0 when absent).
	float[2] mask_uv_scale;
	float[2] mask_uv_offset;
	float uv_rotation;
	float roughness;
	float metallic;
}

<*
 A deduplicated texture, and how many `GpuMesh`es name it.

 The count is what lets an image outlive the file that first uploaded it and die
 with the last file that uses it — the case that actually happens, because the
 dedup is across *files*: two kit pieces share an image, one of them unloads, and
 the image has to stay for the other.

 Wrapped rather than counted in a second list beside `textures`. There is nothing
 parallel to the texture list any more, and a refcount array running alongside it
 would put that back — the exact shape the descriptor-set list had, and the exact
 way it went wrong.
*>
struct SharedTexture
{
	Texture texture;
	uint refs;
	bool alive;
	// `Assets.revision` as this slot's texture went in: different for every
	// install, and the same for as long as that texture stays. What a cache keyed
	// on one slot compares, so another slot's texture coming or going is not a
	// change to it.
	uint installed;
	// The file this texture was loaded from by path, or "". Owned. What an export
	// copies instead of reading the pixels back: a KTX2 cannot be read back at all,
	// and a PNG read back would be re-encoded. The first path in wins, which is any
	// of them, since they all hold this picture.
	String source;
	// Array layer inside `source` when loaded from a multi-layer `.ktx2` (0 otherwise).
	uint source_layer;
}

<*
 One open file's decoded images: a glTF image index, and the `Assets.textures`
 slot it ended up in.

 `load_material_texture` is called once per *primitive*, and the content-hash
 dedup that stops a duplicate upload only runs after the PNG has been decoded,
 converted to RGBA and hashed. So a kit atlased into one image and cut into two
 hundred pieces decodes that image two hundred times and uploads it once —
 correct output, and all of the work. This is the index consulted before the
 decoder rather than after it.

 It does not replace the hash, which answers a question this cannot see: two
 *different* images, in the same file or in different files, that happen to hold
 the same picture. This one only knows about a file's own indices, which is
 exactly why it is cheap enough to check first.

 `texture` is -1 for an image the decoder refused, and that is worth memoising
 too — a file whose ninety materials all name one KTX2 image should attempt the
 decode once, not ninety times.

 ## The colourspace is part of the key, and it has to be

 The same PNG asked for as `SRGB` and as `LINEAR` is two images in two Vulkan
 formats, because the space is the format rather than a setting on it. So the
 same glTF image used as a base colour map by one material and as a layer's
 *mask* by another is genuinely two uploads.

 A memo keyed on the image index alone would answer the second caller with the
 first one's slot — and the picture would be right, so nothing would look wrong
 until a weight read 0.21 where the file stored 0.5 and every layer came out
 faint.
*>
struct ImageMemo
{
	int image;
	ColorSpace space;
	int texture;
}

<*
 One of the file's Basis images, already BC7 — what `pretranscode_basis_images`
 leaves behind for the material that eventually asks for it.

 Keyed on the image index alone and not on the colourspace, unlike `ImageMemo`.
 `BC7_SRGB` and `BC7_UNORM` are the same sixteen bytes a block read two ways, so
 one transcode serves either; the space is written onto `blocks.format` when the
 image is handed over.

 `image` goes to -1 the moment it is: the levels are the claimer's to upload and
 then to free, and an entry that is still holding them is one nothing has asked
 for yet.
*>
struct PreBlocks
{
	int image;
	BlockImage blocks;
}

<*
 One open file's images: what has been uploaded, and what has been transcoded
 but not yet claimed.

 Two lists that live and die together, so they cross as one parameter rather
 than as two. Everything from `upload_primitive` down to `decode_material_texture`
 takes this, which is what lets a material's texture ask "did the load already
 do this image" without any of them having to be handed the asset.
*>
struct AssetImages
{
	List{ImageMemo} memo;
	List{PreBlocks} blocks;
}

<*
 Give back every level the pre-pass transcoded and nothing claimed.

 The other end of `pretranscode_basis_images`. A file whose materials name only
 half its images leaves the other half here, and it is megabytes: `free_stream`
 calls this on every path that closes a file, which is `free_slot`,
 `Assets.free` and `load`'s own failure path.
*>
fn void AssetImages.free_blocks(&self)
{
	foreach (&pre : self.blocks)
	{
		if (pre.image >= 0) pre.blocks.free();
		pre.image = -1;
	}
}

fn void AssetImages.free(&self)
{
	self.free_blocks();
	self.memo.free();
	self.blocks.free();
	*self = { };
}

<*
 What one call to `unload_unused` gave back.

 Reported rather than merely done, because an agent that cannot watch the number
 go down has no way to believe any of this works. The bytes are texture bytes,
 which is the half that actually moves the device's memory number;
 `texture_bytes` computes it the same way `stats()` does, so the two agree.
*>
struct UnloadReport
{
	uint assets;
	// Meshes given back *without* their file going with them — the per-mesh half of
	// the sweep, which is what a refcount per mesh buys. A file whose every mesh
	// went is counted in `assets` instead, not twice.
	uint meshes;
	uint textures;
	// TEXTURE bytes, which is what `texture_bytes` on either side of the sweep can
	// be differenced for. The geometry that went with them is not in here — it is
	// spread across per-mesh allocations that are already gone by the time this is
	// filled in — so a caller who wants that half reads `geometry_bytes` before and
	// after instead. `stats().geometryBytes` is the same number.
	usz bytes;
}

<*
 An asset's node tree, flattened into creation order: one entry per node that
 should exist, each naming its parent by position in the same list.

 Where the "what does a glTF node become" policy lives, once. Two things build a
 scene out of an asset — `Scene.instantiate` on the host and `asset.instantiate()`
 in JavaScript, which builds `Object3D`s and lets the normal `add` path
 materialize them — and the two producing different trees for one file would be a
 bug nobody would look for. So neither decides anything: `Assets.flatten` decides,
 and they both walk its answer.

 Parents always precede their children, because the walk is depth-first from the
 roots. That is what lets a consumer create nodes in one pass with no fixups.
*>
struct PlacedNode
{
	// Borrowed from the asset, valid until the asset is unloaded. Copy it if it
	// needs to outlive the walk.
	String name;
	// The glTF node's `extras` as JSON text, "" for none, borrowed like `name`.
	// A synthesized entry — a primitive, an instanced copy, a collider proxy —
	// carries the extras of the node it came from.
	String extras;
	// Default `extras` from an external asset's root node (merged underneath
	// `extras` by the instantiator), borrowed or "".
	String base_extras;
	// Which loaded asset owns `mesh` and `file_body` (differs from the flattened
	// asset for nodes expanded from glTF 2.1 external file references).
	AssetId asset;

	// Index into the flattened list, or -1 for a root.
	int parent;
	// Where the file hangs it: `parent`, except for a skinned mesh, which the
	// walk lifts to the root (see `flatten_node`) and which still belongs with
	// the node above it. `asset.node(name)` keeps a character's mesh by this.
	int owner;
	// Index into `Asset.meshes`, or -1 for a group.
	int mesh;
	// The glTF node this came from, or -1 for an entry the walk *synthesized* — the
	// per-primitive children of a node whose mesh has several. An animation channel
	// targets a glTF node index, so this is what lets `Scene.instantiate` build the
	// map a player needs, and the -1s are exactly the nodes no channel can name.
	int gltf_node;

	Vec3 position;
	Quaternionf rotation;
	Vec3 scale;

	// Straight into `Node.color`. `NO_TINT` for every entry that came from a plain
	// glTF node — only `EXT_mesh_gpu_instancing`'s `_COLOR_0` puts anything else
	// here, which is how a per-copy colour survives a round trip without becoming a
	// material per copy.
	float[4] color;

	// Which of the asset's skins poses this entry, or -1. Carried so the two
	// consumers can seed `Node.pose` with the skin's rest offset without either of
	// them having to look the node back up in the file.
	int skin;

	// Whether this entry is collision geometry, and whether it is *only* that.
	//
	// True and false for every entry of every file flattened without
	// `physics: true`, which is the engine's default and the reason no existing
	// scene changes. With the option on, the file's colliders decide the first
	// and the implicit shapes' proxies are the second — see `scene/collider.c3`.
	bool collides;
	bool collision_only;

	// Which of `Asset.bodies` this entry carries into the scene, or -1 — straight
	// into `Node.file_body`. Only with `physics: true`. A collider over the drawing
	// is carried by what draws: the node, or each copy and primitive of a node that
	// draws through children. A shape or a motion is carried by the node itself.
	// A proxy carries nothing, because its owner writes the collider.
	int file_body;
}

<*
 Every loaded asset, and everything shared between them.

 A `GpuMesh*` or `Asset*` handed out from here is valid only until the next
 `load` — the pools are `List`s and growing one moves its contents.

 Both pools keep a free list and hand dead slots back out, so a game that cycles
 through a hundred levels holds as many slots as its largest level rather than as
 many as it ever loaded. For assets that reuse is visible to JavaScript, so an
 `AssetId` carries a generation and a stale one is refused. For textures it is
 not: the only thing that can name a texture is a `GpuMesh`, a `GpuMesh` holds a
 reference for as long as it exists, and a slot is therefore only ever freed when
 nothing at all points at it. A generation there would be a field nothing could
 ever observe.
*>
struct Assets
{
	List{Asset} assets;
	List{uint} free_slots;

	// Shared across every asset. There is nothing parallel to this: the image and
	// its sampler are pushed straight into the command buffer at draw time, so a
	// texture is a texture and not also a descriptor set.
	List{SharedTexture} textures;
	List{uint} free_textures;

	Texture white;
	bool has_white;
	// The same white as a one-layer array, for a binding a shader samples as one.
	vk::ImageView white_layers;

	// Bumped whenever a texture's contents or its slot changed. Nothing about a
	// texture appears in the buffers a frame uploads — a re-decoded image keeps
	// its index — so this is what tells `Renderer.picture_key` the picture may
	// have moved without anything else saying so.
	uint revision;

	// How many times encoded image bytes have been handed to the decoder, over the
	// life of this table. Kept because `ImageMemo` is otherwise invisible: texture
	// counts, draw calls and pixels are all identical with the memo and without it,
	// so a test asserting on any of those passes just as happily when the memo is
	// deleted. This is the one number that moves.
	uint decodes;

	// The device, for the one path that cannot be handed one: `Assets.retain` is
	// called from `Scene.create_slot`, which has no `Gpu*` and should not grow one
	// — a scene is not a renderer — and retaining a mesh is what uploads it.
	// 
	// Only the lazy-upload path reads this. Every other method still takes the
	// device as a parameter, which keeps "who owns the device" a question with one
	// answer. Null in a scene-math runtime, where there is nothing to upload to.
	Gpu* gpu;

	// Set once an image the decoder does not handle has been reported, so a file
	// with ninety KTX2 textures says so once rather than ninety times.
	bool warned_unsupported_image;
	// The same, for a primitive whose upload failed.
	bool warned_upload_failed;
	bool started;
}

<*
 Gives every list the heap before anything is pushed into it.

 A List left zero-initialised has a null allocator, and `list_ensure_capacity`
 resolves null to `tmem`: the first push would back the list with temp-arena
 memory, and any `@pool()` open up the stack would free it on the way out.
 Nothing faults there — the entries turn into garbage and the crash lands
 wherever the list is next walked, which for an asset is at draw time or at
 teardown, a long way from the cause.
*>
fn Assets* Assets.init(&self, Gpu* gpu = null)
{
	self.gpu = gpu;
	self.assets.init(mem, 4);
	self.free_slots.init(mem, 4);
	self.textures.init(mem, 8);
	self.free_textures.init(mem, 4);
	self.started = true;
	return self;
}

<*
 The asset a handle names, or null if it names none.

 Three ways to get null and they are deliberately one answer: out of range, a
 slot nothing occupies, and a slot occupied by a *later* asset than the one the
 handle was taken from. All three mean "this handle is not a loaded asset", and
 every caller does the same thing about it.
*>
fn Asset* Assets.slot(&self, AssetId id)
{
	if (id.index >= self.assets.len()) return null;
	Asset* asset = &self.assets[id.index];
	if (!asset.alive || asset.generation != id.generation) return null;
	return asset;
}

<*
 A mesh by asset and index, or null.

 Bounds-checked rather than asserted because the handles reaching here come out
 of `Scene`, and a node holding a stale asset handle should draw nothing rather
 than read a freed list.
*>
fn GpuMesh* Assets.mesh(&self, AssetId asset, uint mesh)
{
	Asset* owner = self.slot(asset);
	if (owner == null) return null;
	if (mesh >= owner.meshes.len()) return null;
	return &owner.meshes[mesh];
}

// The index of the clip called `name`, or -1.
fn int Asset.find_clip(&self, String name)
{
	foreach (i, &clip : self.clips)
	{
		if (clip.name == name) return (int)i;
	}
	return -1;
}

<*
 The first node called `name` below `from`, depth first, or anywhere in the file
 when `from` is negative. -1 when there is none.
*>
fn int Asset.node_named(&self, String name, int from = -1)
{
	if (from < 0)
	{
		foreach (i, &node : self.nodes)
		{
			if (node.name == name) return (int)i;
		}
		return -1;
	}
	if (from >= self.nodes.len()) return -1;
	foreach (child : self.nodes[from].children)
	{
		if (child >= self.nodes.len()) continue;
		if (self.nodes[child].name == name) return (int)child;
		int deeper = self.node_named(name, (int)child);
		if (deeper >= 0) return deeper;
	}
	return -1;
}

<*
 Puts a clip whose curves the caller read on a loaded asset, after the file's own.

 The asset owns it from here: `remove_clip` frees it, and so does the asset going.
 It is marked `added`, which keeps it out of the bake and out of an export.

 @param clip : "Named, with its channels' nodes already this asset's"
 @return "Its index, or -1 when the asset is gone (and the clip freed)"
*>
fn int Assets.add_clip(&self, AssetId id, AnimationClip clip)
{
	Asset* owner = self.slot(id);
	if (owner == null)
	{
		clip.free();
		return -1;
	}
	// A file with no animations never initialised the list, and one left to
	// itself would take the temp allocator of whatever pool this runs in.
	if (owner.clips.allocator == null) owner.clips.init(mem, 1);
	clip.added = true;
	clip.loaded = true;
	owner.clips.push(clip);
	return (int)owner.clips.len() - 1;
}

<*
 Takes a clip `add_clip` put on an asset off it again and frees it. A file's own
 clip is refused. Players must let go of it first — `AnimationPlayer.forget_clip`.

 @return "Whether it was there to take off"
*>
fn bool Assets.remove_clip(&self, AssetId id, uint clip)
{
	Asset* owner = self.slot(id);
	if (owner == null || clip >= owner.clips.len() || !owner.clips[clip].added) return false;
	owner.clips[clip].free();
	owner.clips.remove_at(clip);
	return true;
}

<*
 Finds a mesh inside an asset by its glTF name — `kit.mesh("wall_corner_02")`.

 A glTF mesh with several primitives produced several `GpuMesh` entries sharing
 one name; this returns the first, which is the one a caller naming a mesh means.

 @return `An index into the asset's meshes, or -1.`
*>
fn int Assets.find_mesh(&self, AssetId asset, String name)
{
	Asset* owner = self.slot(asset);
	if (owner == null) return -1;
	foreach (i, &mesh : owner.meshes)
	{
		if (mesh.name == name) return (int)i;
	}
	return -1;
}

<*
 One more live node draws this mesh — and the moment the mesh is put on the
 device.

 Retaining is what uploads. `Assets.load` describes a file and stops, so a mesh
 slot has a name, a vertex count and bounds and nothing else until something
 starts drawing it. `Scene.create_slot` is the one place a node can begin naming
 a mesh, it calls this, and this is therefore the one place "first use" is
 defined. The symmetry with `release` is the point: uploaded when something
 begins drawing it, freed when nothing does.

 The count is per mesh and `Asset.refs` is their sum, kept here so
 `unload_unused`'s "is this whole file unused" test stays one comparison.

 @param mesh : `An index into the asset's meshes, or NO_MESH for a group — which retains nothing, because a group draws nothing.`
*>
fn void Assets.retain(&self, AssetId asset, uint mesh)
{
	Asset* owner = self.slot(asset);
	if (owner == null || mesh >= owner.meshes.len()) return;

	owner.meshes[mesh].refs++;
	owner.refs++;
	self.ensure_uploaded(asset, mesh);
}

<*
 One fewer. The mesh's buffers are not freed here — `unload_unused` is the only
 thing that frees: a collector-driven free would make the resident number depend
 on when nodes happened to die, and a level boundary is an explicit moment.
*>
fn void Assets.release(&self, AssetId asset, uint mesh)
{
	Asset* owner = self.slot(asset);
	if (owner == null || mesh >= owner.meshes.len()) return;

	if (owner.meshes[mesh].refs > 0) owner.meshes[mesh].refs--;
	if (owner.refs > 0) owner.refs--;
}

<*
 How many assets are resident — what `stats()` reports and what a load-unload
 cycle has to return to.

 Counted rather than stored, because `assets.len()` is the number of *slots* the
 table has ever needed and this is the number a game watches. They differ by
 exactly the free list, and conflating them would make a working unload look like
 a leak.
*>
fn uint Assets.resident(&self)
{
	uint live = 0;
	foreach (&asset : self.assets)
	{
		if (asset.alive) live++;
	}
	return live;
}

<*
 How many unique textures are resident. `resident`'s argument, one level down.
*>
fn uint Assets.texture_count(&self)
{
	uint live = 0;
	foreach (&shared : self.textures)
	{
		if (shared.alive) live++;
	}
	return live;
}

<*
 How much device memory the baked poses hold, across every resident asset.

 The one number a rigged file costs that an unrigged one does not, and the trade
 the whole design is: a character's clips are sampled once into this and nothing
 is uploaded per frame afterwards, so what would have been ~192 KB every frame
 for fifty characters is instead a fixed number here, shared by every copy in the
 scene.

 Exact rather than estimated: a segment's extent is decided by `plan_segments`
 and `pose_matrices` is what was allocated.
*>
fn usz Assets.pose_bytes(&self)
{
	usz total = 0;
	foreach (&asset : self.assets)
	{
		if (!asset.alive) continue;
		total += (usz)asset.pose_matrices * SkinJoint::size;
	}
	return total;
}

<*
 What every unique texture costs on the device, as `stats()` reports it.

 Counted off the deduplicated list, so two kit pieces sharing an image are
 counted once — the number worth showing an agent, because it is the one that
 changes when the sharing breaks.

 The mip chain is counted too, by summing the levels rather than multiplying the
 top one by four thirds. The closed form is only right for a square power of two:
 a 1024x16 has eleven levels of which seven are 16 pixels tall or less, and the
 ratio is nothing like 1.33. Reporting a texture budget a third smaller than it
 is would only show up as an out-of-memory on someone else's device.
*>
fn usz Assets.texture_bytes(&self)
{
	usz total = 0;
	foreach (&shared : self.textures)
	{
		if (shared.alive) total += shared.texture.device_bytes();
	}
	return total;
}

<*
 How much of `texture_bytes` is block-compressed, so the caller can subtract.

 A KTX2 arrives as BC7 blocks and stays that way; a PNG or a JPEG is decoded and
 held as RGBA8, which is four times the bytes and four times the bandwidth for
 the same picture. `textureBytes` alone cannot tell those apart, and the answer
 decides whether there is anything to do about a texture budget — an
 uncompressed share worth megabytes is fixed in the exporter, not here.

 The same sum over the same list as `texture_bytes`, with the RGBA8 textures
 skipped, so the two cannot disagree about a texture's levels.
*>
fn usz Assets.texture_compressed_bytes(&self)
{
	usz total = 0;
	foreach (&shared : self.textures)
	{
		if (shared.alive && shared.texture.format.is_block()) total += shared.texture.device_bytes();
	}
	return total;
}

<*
 What the geometry costs, on the device and on the CPU, across every resident
 asset.

 Read off the allocations rather than recomputed from vertex counts and stream
 widths, so it cannot drift from what was actually asked of the device: a mesh
 that carries colours, joints and weights costs four times a mesh that carries
 positions alone, and the flags saying which of those exist are exactly the
 flags this would have had to read anyway.

 **Both halves, because there are two.** The header's third bullet is the reason:
 a `TriBVH` points into a positions array and a triangle index array, so those
 stay resident on the CPU for the life of the asset. On a scene of a few hundred
 thousand vertices that is tens of megabytes standing beside the device copy, and
 a number that reported only the device half would be answering a question about
 memory with two thirds of the memory.

 The tree itself is not counted. `collision::create_tri_bvh` allocates
 its own nodes and does not answer with how many, so counting it would mean
 guessing — and a guess inside a number an agent reads as measured is worse than
 a stated omission. It is bounded by the triangle count, which is here.
*>
fn usz Assets.geometry_bytes(&self)
{
	usz total = 0;
	foreach (&asset : self.assets)
	{
		if (!asset.alive) continue;
		foreach (&mesh : asset.meshes)
		{
			total += (usz)(mesh.positions.size + mesh.normals.size + mesh.uvs.size);
			total += (usz)(mesh.colors.size + mesh.mask_colors.size + mesh.tangents.size + mesh.joints.size + mesh.weights.size);
			total += (usz)mesh.indices.size;
			total += (usz)mesh.clusters.size;
			total += Vec3::size * mesh.hull_positions.len;
			total += collision::Triangle::size * mesh.hull_triangles.len;
		}
	}
	return total;
}

<*
 The texture a mesh draws with: its own, or the white stand-in.

 Answers with the `Texture` rather than a descriptor set because there are no
 descriptor sets — `MeshPass.record` pushes the image and sampler into the
 command buffer directly. The white fallback does the same job it always did: the
 binding is always occupied, so a textured mesh and an untextured one are the
 same pipeline and there is no shader permutation to manage.
*>
fn Texture* Assets.texture_for(&self, GpuMesh* mesh) => self.texture_at(mesh.texture);

<*
 A texture by index, or the white stand-in when there is not one.

 `texture_for`'s body, lifted out when a *material* became able to name a texture
 as well as a mesh. Both callers want the same two things — the image, and
 something valid when there is no image.

 An out-of-range index and a dead slot both answer white. From a live mesh
 neither is reachable, because a texture is only freed when nothing names it, so
 that is the backstop for a bug in the refcount rather than a case anything
 relies on. White is what it degrades to: a visibly wrong colour, rather than a
 sampled freed image, which is a picture that is right until it is not.
*>
fn Texture* Assets.texture_at(&self, int index)
{
	if (index < 0 || index >= self.textures.len()) return &self.white;
	SharedTexture* shared = &self.textures[index];
	if (!shared.alive) return &self.white;
	return &shared.texture;
}

<*
 Whether an index names a texture that is actually there.

 Separate from `texture_at` because the two questions want different answers to
 the same input: drawing wants a picture and will take white, while *accepting*
 an index from a script wants to refuse it — a material silently bound to white
 is a texture that did not load and did not say so.
*>
fn bool Assets.texture_alive(&self, int index)
{
	if (index < 0 || index >= self.textures.len()) return false;
	return self.textures[index].alive;
}

<*
 How many things name this texture. Zero for an index that names nothing.

 Exposed because the callers that *release* a texture need to know whether their
 release is the last one: freeing an image the GPU may still be sampling is the
 hazard `unload_unused` waits for the device over, and waiting on every release
 instead would put a device stall inside an ordinary `material.map = ...`.
*>
fn uint Assets.texture_refs(&self, int index)
{
	if (!self.texture_alive(index)) return 0;
	return self.textures[index].refs;
}

// ============================================================================
// Slots
// ============================================================================

<*
 File a finished asset in the table and answer with a handle to it.

 Reuses a freed slot when there is one, exactly as `Scene.create_slot` does. The
 generation it hands back is the one the slot already carried — `free_slot`
 climbed it on the way out — so a handle to the new occupant can never compare
 equal to a handle to the old one.

 @param asset : `Fully built. Ownership of its path and its meshes passes to the table.`
*>
fn AssetId Assets.claim_slot(&self, Asset asset)
{
	uint index;
	if (self.free_slots.len() > 0)
	{
		index = self.free_slots.pop()!!;
		// The generation is the slot's, not the incoming asset's: it is the one
		// piece of a dead slot that has to survive being overwritten.
		uint generation = self.assets[index].generation;
		self.assets[index] = asset;
		self.assets[index].generation = generation;
	}
	else
	{
		index = (uint)self.assets.len();
		self.assets.push(asset);
	}

	Asset* filed = &self.assets[index];
	filed.alive = true;
	filed.superseded = false;
	filed.refs = 0;
	return { .index = index, .generation = filed.generation };
}

<*
 Everything an asset owns outright: its meshes' buffers, its node tree, bodies,
 navigation, file stream, terrain grid, merged copy and path. Leaves the fields
 dangling; the caller zeroes or discards the slot.
*>
fn void free_asset_memory(Gpu* gpu, Asset* asset)
{
	foreach (&mesh : asset.meshes) mesh.free_buffers(gpu);
	asset.meshes.free();
	free_navigation(asset);
	free_nodes(gpu, asset);
	free_physics(asset);
	free_stream(asset);
	asset.material_rests.free();
	asset.material_rests = { };
	if (asset.has_terrain)
	{
		asset.terrain.heights.free();
		asset.terrain.colors.free();
	}
	if (asset.has_merged) asset.merged.free();
	foreach (&ef : asset.external_files)
	{
		if (ef.name.len > 0) ef.name.free(mem);
		if (ef.uri.len > 0) ef.uri.free(mem);
		if (ef.path.len > 0) ef.path.free(mem);
		if (ef.node.len > 0) ef.node.free(mem);
	}
	asset.external_files.free();
	asset.external_files = { };
	if (asset.extras.len > 0) asset.extras.free(mem);
	if (asset.path.len > 0) asset.path.free(mem);
}

<*
 Give a slot's memory back, host and device, and mark every handle to it stale.

 Called only from `unload_unused`, and only for a slot at zero references — the
 caller owns that decision, because "is anything still using this" is a question
 about the scene and not about the asset table.

 **The device must already be idle.** A buffer freed while a frame in flight is
 still reading it is a use-after-free the validation layer reports two frames
 later, somewhere else. `unload_unused` waits once for the whole sweep rather
 than making this function wait per asset.
*>
fn void Assets.free_slot(&self, Gpu* gpu, uint index)
{
	if (index >= self.assets.len()) return;
	Asset* asset = &self.assets[index];
	if (!asset.alive) return;

	foreach (&mesh : asset.meshes)
	{
		// Before the buffers, because after `free_buffers` the mesh no longer
		// says which texture it was holding. The layer stack holds references of
		// its own and goes the same way, for the same reason.
		self.release_texture(gpu, mesh.texture);
		mesh.release_layers(self, gpu);
		mesh.release_material(self, gpu);
	}
	free_asset_memory(gpu, asset);
	// Zeroed rather than left dangling: `claim_slot` overwrites the whole struct
	// and `Assets.free` walks every slot, so a freed `List` must not look
	// initialised to either of them.
	asset.meshes = { };
	asset.terrain = { };
	asset.has_terrain = false;
	asset.merged = { };
	asset.has_merged = false;
	asset.path = "";
	asset.extras = "";
	asset.bounds = { };
	asset.refs = 0;
	asset.alive = false;
	asset.superseded = false;
	// The climb is what makes every outstanding `AssetId` to this slot stale.
	asset.generation++;
	self.free_slots.push(index);
}

<*
 Walk an asset's node tree into `out` in creation order.

 ## What a glTF node becomes

 One entry, carrying the node's TRS, always. If it draws exactly one primitive it
 draws it itself; if it draws several — a glTF mesh is a *list* of primitives —
 it becomes a group with one entry per primitive under it, which is what
 Three.js's `GLTFLoader` does for the same reason. If it draws none it is a
 group, which is what it already was.

 The single-primitive case is almost every node in almost every file, and a
 group wrapping one mesh would double the node count of a kit for nothing.

 ## An asset with no tree

 Generated primitives, convex hulls, and any glTF that declares meshes without
 nodes have no hierarchy. They flatten to one entry per mesh, all roots — which
 is what `MeshPass.place` did for every asset before G3, and is the right answer
 when there is no transform to honour.

 `out` is appended to and is not cleared.
*>
fn void Assets.flatten(&self, AssetId asset, List{PlacedNode}* out, bool skeleton = false, bool physics = false)
{
	Asset* loaded = self.slot(asset);
	if (loaded == null) return;

	// The option is asked of a file that has nothing to say about physics on
	// every kit and every prop, so it costs one bool and the walk below is the
	// one it always was.
	if (loaded.nodes.len() == 0)
	{
		foreach (i, &mesh : loaded.meshes)
		{
			out.push(
				{
					.name = mesh.name,
					.asset = asset,
					.parent = -1,
					.owner = -1,
					.mesh = (int)i,
					.gltf_node = -1,
					.position = { 0, 0, 0 },
					.rotation = NO_ROTATION,
					.scale = { 1, 1, 1 },
					.color = NO_TINT, // No nodes means no skins to name one: a file that declares meshes
					// and no scene cannot have said which skin poses them.
					.skin = -1,
					// A file with no node tree has no collider either: a collider is a
					// node's, and there are none.
					.collides = true,
					.file_body = -1,
				}
			);
		}
		return;
	}

	// Which nodes the walk below is allowed to drop. Empty for a file with no
	// skins, which is every file that is not a character, and the walk then does
	// exactly what it always did.
	bool[] prunable;
	@pool()
	{
		prunable = skeleton ? (bool[]) { } : prunable_joints(loaded);
		foreach (root : loaded.roots)
		{
			self.flatten_node(asset, root, -1, out, prunable, physics);
		}
	};
}

<*
 Which joint nodes an instantiation may leave out, when nobody asked to keep the
 skeleton.

 A node is prunable when it is **named in some skin's joint list, draws no mesh,
 and every one of its descendants is prunable too**. All three clauses earn their
 place:

 - *Named in a joint list*, because an ordinary node is the thing the scene graph
 is for; only a bone is redundant, and only because the pose it would carry is
 already baked into the buffer the shader reads.
 - *Draws no mesh*, because a glTF may hang geometry off a bone directly.
 - *Every descendant too*, because a prop parented into a hand — `skinned.glb` has
 one, for this rule — needs the chain above it to exist or it is orphaned at the
 character's root and follows nothing.

 The payoff is the whole point of the baked design: a sixty-bone character
 instantiates as **two nodes** rather than sixty-two, so a hundred of them is two
 hundred nodes and a hundred `uint`s per frame rather than six thousand nodes and
 six thousand channel samples.

 Off the temp arena — the caller pools it, and it lives exactly as long as the
 walk.
*>
fn bool[] prunable_joints(Asset* loaded) @local
{
	if (loaded.skins.len() == 0) return { };

	sz count     = loaded.nodes.len();
	bool[] joint = alloc::new_array(tmem, bool, count);
	foreach (&skin : loaded.skins)
	{
		foreach (node : skin.joints)
		{
			if (node < count) joint[node] = true;
		}
	}

	bool[] prunable = alloc::new_array(tmem, bool, count);
	foreach (root : loaded.roots) mark_prunable(loaded, root, joint, prunable);
	return prunable;
}

<*
 Whether this node and everything under it can go, marking as it descends.

 Returns the answer for `index` so the parent can fold it into its own — one pass,
 no second walk, and a subtree that keeps one prop keeps exactly the spine that
 holds it and nothing else.
*>
fn bool mark_prunable(Asset* loaded, uint index, bool[] joint, bool[] prunable) @local
{
	if (index >= prunable.len) return false;
	AssetNode* node = &loaded.nodes[index];

	bool children_go = true;
	foreach (child : node.children)
	{
		if (!mark_prunable(loaded, child, joint, prunable)) children_go = false;
	}

	prunable[index] = joint[index] && node.mesh_count == 0 && children_go;
	return prunable[index];
}

<*
 One asset node and everything under it.

 Recursive rather than iterative because a glTF hierarchy is a prop's rig, not a
 data structure with an adversary — the depth is single digits in every file that
 exists. A cycle would not terminate; a cycle is also not expressible, because
 `record_nodes` derives roots from "nothing claims it" and a cycle claims all of
 its own members, so a cyclic subtree has no root and is never reached.
*>
fn void Assets.flatten_node(
	&self,
	AssetId asset,
	uint index,
	int parent,
	List{PlacedNode}* out,
	bool[] prunable = { },
	bool physics = false,
	int depth = 0,
	bool zero_translation = false,
	bool strip_group_extras = false
)
{
	Asset* loaded = self.slot(asset);
	if (loaded == null || index >= loaded.nodes.len()) return;
	if (index < prunable.len && prunable[index]) return;
	AssetNode* source = &loaded.nodes[index];

	// glTF 2.1 external file reference: emit this node as the placement root and
	// expand the referenced external asset (or `#id` target node) underneath it.
	if (source.external_file >= 0 && source.external_file < (int)loaded.external_files.len())
	{
		int here = (int)out.len();
		out.push(
			{
				.name = source.name,
				.extras = strip_group_extras ? "" : source.extras,
				.asset = asset,
				.parent = parent,
				.owner = parent,
				.mesh = -1,
				.gltf_node = depth == 0 ? (int)index : -1,
				.position = zero_translation ? (Vec3) { 0, 0, 0 } : source.position,
				.rotation = source.rotation,
				.scale = source.scale,
				.color = NO_TINT,
				.skin = -1,
				.collides = false,
				.file_body = -1,
			}
		);
		AssetExternalFile* ef = &loaded.external_files[(sz)source.external_file];
		if (ef.asset.is_set() && depth < 8)
		{
			if (source.instances.len() > 0)
			{
				foreach (&copy : source.instances)
				{
					self.flatten_external_copy(ef.asset, ef.node, here, copy, out, physics, depth + 1);
				}
			}
			else
			{
				self.flatten_external_into(ef.asset, ef.node, here, out, physics, depth + 1);
			}
		}
		sz ext_children = self.slot(asset).nodes[index].children.len();
		for (sz i = 0; i < ext_children; i++)
		{
			self.flatten_node(asset, self.slot(asset).nodes[index].children[i], here, out, prunable, physics, depth);
		}
		return;
	}

	bool authored = physics && loaded.has_physics;

	// **The file says what collides.** With the option on, a node is in the
	// spatial index exactly when the file gave it a collider whose geometry *is*
	// the drawn mesh, and every other mesh node of the file is out. A collider
	// with a proxy — an implicit shape, or a convex hull — is swept as the proxy
	// child below and its drawing is out with the rest.
	AssetBody* body = authored && source.body >= 0 ? &loaded.bodies[(sz)source.body] : null;
	bool draws_collide = !authored
		|| (body != null && body.has_collider && !body.trigger && body.proxy < 0 && body.geometry_node == (int)index);
	// A proxy is placed only where there is one to place: a file loaded with no
	// device has none, and a mesh collider never had one.
	int proxy = body != null && body.has_collider && body.proxy >= 0 ? body.proxy : -1;

	// An instanced node is a group over its copies, for the same reason a node
	// whose glTF mesh has several primitives is: the transform being placed is
	// not the node's own. The copies are children of it, so the node's own TRS
	// still applies to all of them and each copy's is relative to that — which is
	// what the extension says instance transforms are.
	bool instanced    = source.instances.len() > 0 && source.mesh_count > 0;
	bool draws_itself = source.mesh_count == 1 && !instanced;
	int here          = (int)out.len();

	// Who carries the body into the scene. The drawing does, for a collider over
	// it: a group over copies or primitives draws through its children, so they
	// carry it and the group does not. Only the node the body belongs to — a
	// `geometry.node` collider files the body on the geometry's node as well.
	bool owned       = body != null && body.gltf_node == (int)index;
	bool over_mesh   = owned && body.has_collider && (body.shape == AssetShape.MESH || body.shape == AssetShape.HULL);
	bool by_children = owned && body.has_collider && (instanced || (over_mesh && !draws_itself && source.mesh_count > 0));
	int carried      = owned && !by_children ? source.body : -1;
	int copies_carry = by_children ? source.body : -1;
	// A hull is of the whole mesh, so one primitive of each copy carries it and the
	// export writes the hull itself; a mesh collider is the same triangles split.
	bool one_carries = by_children && body.shape == AssetShape.HULL;

	// **A skinned mesh does not inherit its own node's transform, and glTF says
	// so**: the joint matrices are already in the skin's space, so the node the
	// mesh hangs off is a placeholder rather than a placement. Saying that in the
	// scene graph — the entry becomes a child of the instantiation root with an
	// identity transform — is worth more than saying it in the draw loop, because
	// it makes `Node.world` the matrix the palette is actually relative to and
	// leaves `Instance.model` with no special case in it at all.
	// 
	// It also gives the character one node you can move: dragging it moves the
	// whole posed mesh, which is the reading anybody would expect.
	bool skinned = source.skin >= 0 && source.mesh_count > 0;
	Vec3 pos = (skinned || zero_translation) ? (Vec3) { 0, 0, 0 } : source.position;

	out.push(
		{
			.name = source.name,
			.extras = (strip_group_extras && !draws_itself) ? "" : source.extras,
			.asset = asset,
			.parent = skinned ? -1 : parent,
			.owner = parent,
			.mesh = draws_itself ? (int)source.first_mesh : -1,
			.gltf_node = depth == 0 ? (int)index : -1,
			.position = pos,
			.rotation = skinned ? NO_ROTATION : source.rotation,
			.scale = skinned ? (Vec3) { 1, 1, 1 } : source.scale,
			.color = NO_TINT,
			.skin = source.skin,
			.collides = draws_collide,
			.file_body = carried,
		}
	);

	// The implicit shape's proxy, at identity under the node — so the node's own
	// world transform, scale included, is what places it, which is exactly how
	// `Gltf.collider_world_shape` composes one. An instanced node places one per
	// copy instead; see below.
	if (proxy >= 0 && !instanced) out.push(collider_proxy(asset, body, source, proxy, here, { 0, 0, 0 }, NO_ROTATION, { 1, 1, 1 }));

	if (instanced)
	{
		// Every primitive of the mesh, once per copy. A glTF mesh of two
		// primitives instanced a hundred times is two hundred entries and two
		// `GpuMesh`es, which is two draw calls of a hundred — the same answer the
		// renderer would have reached from a hundred hand-written nodes.
		foreach (&copy : source.instances)
		{
			for (uint i = 0; i < source.mesh_count; i++)
			{
				PlacedNode child = primitive_child(asset, loaded, source, i, here, draws_collide, one_carries && i > 0 ? -1 : copies_carry);
				child.position = copy.position;
				child.rotation = copy.rotation;
				child.scale = copy.scale;
				child.color = copy.color;
				// A copy placed by transform is the one thing a skin cannot be: the
				// extension positions each copy and a skin ignores the position. A
				// file doing both is malformed and gets the copies.
				child.skin = -1;
				out.push(child);
			}
			// One proxy per copy, carrying the copy's own transform. The copies are
			// siblings under the node group, so the proxy is too.
			if (proxy >= 0) out.push(collider_proxy(asset, body, source, proxy, here, copy.position, copy.rotation, copy.scale));
		}
	}
	else if (!draws_itself)
	{
		for (uint i = 0; i < source.mesh_count; i++)
		{
			out.push(primitive_child(asset, loaded, source, i, here, draws_collide, one_carries && i > 0 ? -1 : copies_carry));
		}
	}

	// Re-read: `out.push` cannot move the asset pool, but the recursion below
	// takes `&self`, and a pointer held across one is the habit worth not having.
	sz children = self.slot(asset).nodes[index].children.len();
	for (sz i = 0; i < children; i++)
	{
		self.flatten_node(asset, self.slot(asset).nodes[index].children[i], here, out, prunable, physics, depth);
	}
}

fn int find_target_node(Asset* target, String target_id) @local
{
	foreach (i, &n : target.nodes)
	{
		if (n.uid.len > 0 && n.uid == target_id) return (int)i;
	}
	foreach (i, &n : target.nodes)
	{
		if (n.name == target_id) return (int)i;
	}
	return -1;
}

fn void Assets.flatten_external_into(
	&self,
	AssetId target_id,
	String node_name,
	int parent_row,
	List{PlacedNode}* out,
	bool physics,
	int depth
)
{
	Asset* target = self.slot(target_id);
	if (target == null) return;

	if (node_name.len > 0)
	{
		int found = find_target_node(target, node_name);
		if (found < 0) return;
		AssetNode* tn = &target.nodes[(sz)found];
		if (tn.extras.len > 0) out.get_ref((usz)parent_row).base_extras = tn.extras;

		if (tn.mesh_count == 0 && tn.instances.len() == 0 && tn.external_file < 0)
		{
			// Assembly/group target (e.g. house_stone): hoist its children directly under
			// parent_row, stripping its gallery translation and preserving any root scale/rot.
			int attach = parent_row;
			bool has_rs = tn.rotation.i != 0 || tn.rotation.j != 0 || tn.rotation.k != 0 || tn.rotation.l != 1
				|| tn.scale.x != 1 || tn.scale.y != 1 || tn.scale.z != 1;
			if (has_rs)
			{
				attach = (int)out.len();
				out.push({
					.name = tn.name,
					.asset = target_id,
					.parent = parent_row,
					.owner = parent_row,
					.mesh = -1,
					.gltf_node = -1,
					.position = { 0, 0, 0 },
					.rotation = tn.rotation,
					.scale = tn.scale,
					.color = NO_TINT,
					.skin = -1,
					.collides = false,
					.file_body = -1,
				});
			}
			bool authored = physics && target.has_physics;
			AssetBody* body = authored && tn.body >= 0 ? &target.bodies[(sz)tn.body] : null;
			if (body != null && body.has_collider && body.proxy >= 0)
			{
				out.push(collider_proxy(target_id, body, tn, body.proxy, attach, { 0, 0, 0 }, NO_ROTATION, { 1, 1, 1 }));
			}
			sz kids = tn.children.len();
			for (sz i = 0; i < kids; i++)
			{
				self.flatten_node(target_id, self.slot(target_id).nodes[(sz)found].children[i], attach, out, {}, physics, depth);
			}
			return;
		}
		self.flatten_node(target_id, (uint)found, parent_row, out, {}, physics, depth, zero_translation: true, strip_group_extras: true);
		return;
	}

	if (target.nodes.len() == 0)
	{
		foreach (i, &mesh : target.meshes)
		{
			out.push({
				.name = mesh.name,
				.asset = target_id,
				.parent = parent_row,
				.owner = parent_row,
				.mesh = (int)i,
				.gltf_node = -1,
				.position = { 0, 0, 0 },
				.rotation = NO_ROTATION,
				.scale = { 1, 1, 1 },
				.color = NO_TINT,
				.skin = -1,
				.collides = true,
				.file_body = -1,
			});
		}
		return;
	}

	if (target.roots.len() == 1)
	{
		uint r = target.roots[0];
		AssetNode* rn = &target.nodes[r];
		if (rn.extras.len > 0) out.get_ref((usz)parent_row).base_extras = rn.extras;
		bool id_trs = rn.position.x == 0 && rn.position.y == 0 && rn.position.z == 0
			&& rn.rotation.i == 0 && rn.rotation.j == 0 && rn.rotation.k == 0 && rn.rotation.l == 1
			&& rn.scale.x == 1 && rn.scale.y == 1 && rn.scale.z == 1;
		if (rn.mesh_count == 0 && rn.instances.len() == 0 && rn.external_file < 0 && id_trs)
		{
			sz kids = rn.children.len();
			for (sz i = 0; i < kids; i++)
			{
				self.flatten_node(target_id, self.slot(target_id).nodes[r].children[i], parent_row, out, {}, physics, depth);
			}
			return;
		}
		self.flatten_node(target_id, r, parent_row, out, {}, physics, depth, zero_translation: false, strip_group_extras: true);
		return;
	}

	sz roots = target.roots.len();
	for (sz i = 0; i < roots; i++)
	{
		self.flatten_node(target_id, self.slot(target_id).roots[i], parent_row, out, {}, physics, depth);
	}
}

fn void Assets.flatten_external_copy(
	&self,
	AssetId target_id,
	String node_name,
	int parent_row,
	AssetInstance* copy,
	List{PlacedNode}* out,
	bool physics,
	int depth
)
{
	Asset* target = self.slot(target_id);
	if (target == null) return;

	// Fast path for instanced single-mesh cover (grass, wheat): emit the mesh
	// node directly at the instance TRS with zero wrapper group overhead.
	int single_idx = -1;
	if (node_name.len > 0)
	{
		single_idx = find_target_node(target, node_name);
	}
	else if (target.roots.len() == 1)
	{
		single_idx = (int)target.roots[0];
	}
	if (single_idx >= 0)
	{
		AssetNode* tn = &target.nodes[(sz)single_idx];
		if (tn.mesh_count == 1 && tn.children.len() == 0 && tn.instances.len() == 0 && tn.external_file < 0)
		{
			bool authored = physics && target.has_physics;
			AssetBody* body = authored && tn.body >= 0 ? &target.bodies[(sz)tn.body] : null;
			bool draws_collide = !authored
				|| (body != null && body.has_collider && !body.trigger && body.proxy < 0 && body.geometry_node == single_idx);
			int carried = (body != null && body.gltf_node == single_idx && body.proxy < 0) ? tn.body : -1;
			out.push({
				.name = tn.name,
				.extras = tn.extras,
				.asset = target_id,
				.parent = parent_row,
				.owner = parent_row,
				.mesh = (int)tn.first_mesh,
				.gltf_node = -1,
				.position = copy.position,
				.rotation = copy.rotation,
				.scale = copy.scale,
				.color = copy.color,
				.skin = -1,
				.collides = draws_collide,
				.file_body = carried,
			});
			if (body != null && body.has_collider && body.proxy >= 0)
			{
				out.push(collider_proxy(target_id, body, tn, body.proxy, parent_row, copy.position, copy.rotation, copy.scale));
			}
			return;
		}
	}

	int copy_row = (int)out.len();
	out.push({
		.name = node_name,
		.asset = target_id,
		.parent = parent_row,
		.owner = parent_row,
		.mesh = -1,
		.gltf_node = -1,
		.position = copy.position,
		.rotation = copy.rotation,
		.scale = copy.scale,
		.color = copy.color,
		.skin = -1,
		.collides = false,
		.file_body = -1,
	});
	self.flatten_external_into(target_id, node_name, copy_row, out, physics, depth);
}

<*
 One primitive of a group node, at identity under it.

 The primitives of a skinned mesh are each skinned. Their parent is already
 sitting at the root with an identity transform, so they inherit the right space.
 Every child is its own node, so the file's statement about what collides applies
 to each separately — which keeps a thousand instanced weeds out of the index
 rather than merely rejected a thousand times.
*>
fn PlacedNode primitive_child(AssetId asset, Asset* loaded, AssetNode* source, uint i, int parent, bool collides, int body) @local
{
	return {
		.name = loaded.meshes[(sz)(source.first_mesh + i)].name,
		.extras = source.extras,
		.asset = asset,
		.parent = parent,
		.owner = parent,
		.mesh = (int)(source.first_mesh + i),
		.gltf_node = -1,
		.position = { 0, 0, 0 },
		.rotation = NO_ROTATION,
		.scale = { 1, 1, 1 },
		.color = NO_TINT,
		.skin = source.skin,
		.collides = collides,
		.file_body = body,
	};
}

<*
 One implicit shape's placement: the proxy mesh, on a node that draws nothing.

 `collision_only` is what makes it work — `build_draw_list` steps over the node
 and `rebuild_query_index` files it, so the shape is swept against and never
 seen. Without the flag a node that draws nothing is in no query at all, which
 is why a box collider had no way to exist here before.
*>
fn PlacedNode collider_proxy(AssetId asset, AssetBody* body, AssetNode* source, int mesh, int parent, Vec3 position, Quaternionf rotation, Vec3 scale) @local
{
	return {
		.name = body.name,
		.extras = source.extras,
		.asset = asset,
		.parent = parent,
		.owner = parent,
		.mesh = mesh,
		.gltf_node = -1,
		.position = position,
		.rotation = rotation,
		.scale = scale,
		.color = NO_TINT,
		.skin = -1,
		.collides = !body.trigger,
		.collision_only = true,
		.file_body = -1,
	};
}

<*
 One more `GpuMesh` names this texture.

 Called at upload, once per mesh that resolves to the image — including the
 second and third primitive of a file that all share one material, because each
 of them will release it separately.
*>
fn void Assets.retain_texture(&self, int index)
{
	if (index < 0 || index >= self.textures.len()) return;
	// **A dead slot is refused, not counted.** An index can outlive the image it
	// named — `release_texture` frees the slot and `free_textures` hands it to the
	// next upload — and a retain on one of those would put a live count on an
	// entry holding a destroyed `VkImage`. Nothing would notice until the slot was
	// reused, at which point the new occupant would start life one reference too
	// high and never be freed. `release_texture` makes the same check on the way
	// out; this is the half that was missing.
	if (!self.textures[index].alive) return;
	self.textures[index].refs++;
}

<*
 One fewer, and the image goes when the last one does.

 The device must already be idle — see `free_slot`.
*>
fn void Assets.release_texture(&self, Gpu* gpu, int index)
{
	if (index < 0 || index >= self.textures.len()) return;
	SharedTexture* shared = &self.textures[index];
	if (!shared.alive || shared.refs == 0) return;

	shared.refs--;
	if (shared.refs > 0) return;

	// `Texture.free` zeroes the struct on its way out, which is what leaves a
	// dead slot inspectable: an image handle still sitting here would mean the
	// destroy did not happen, and a test can say so. Deliberately not zeroed
	// here as well — doing that would hide the one bug worth catching.
	if (gpu != null)
	{
		// Back to white before the image goes, so a material still carrying this
		// index samples the fallback rather than a destroyed view.
		gpu.texture_table.release(gpu, (uint)index);
		shared.texture.free(gpu);
	}
	if (shared.source.len > 0) shared.source.free(mem);
	shared.source = "";
	shared.source_layer = 0;
	shared.alive = false;
	self.revision++;
	self.free_textures.push((uint)index);
}

<*
 Free every asset nothing points at, and every texture that goes with them.

 `game.md` G2/S3: **not a finalizer.** A collector-driven free would make the
 resident number depend on when the interpreter felt like collecting, which is
 nondeterminism in the one number a game watches. A level boundary is an explicit
 moment; this is what happens at it.

 One pass, not a fixed point. An asset's references come from scene nodes and
 nothing else — no asset holds another — so there is nothing for a second pass to
 discover.

 @param gpu : `Null only in a scene-math runtime, which has nothing on a device to free.`
 @return `What went, for stats() and for whoever asked.`
*>
fn UnloadReport Assets.unload_unused(&self, Gpu* gpu)
{
	UnloadReport report;

	usz bytes_before     = self.texture_bytes();
	uint textures_before = self.texture_count();

	foreach (i, &asset : self.assets)
	{
		if (!asset.alive) continue;
		if (asset.refs == 0)
		{
			self.free_slot(gpu, (uint)i);
			report.assets++;
			continue;
		}

		// The file stays; the pieces of it nothing draws do not. A freed mesh
		// keeps its slot, its name, its bounds and its glTF indices so the next
		// node that names it uploads it again.
		foreach (m, &mesh : asset.meshes)
		{
			if (!mesh.uploaded || mesh.refs > 0) continue;
			if (mesh.gltf_mesh < 0) continue;
			self.release_texture(gpu, mesh.texture);
			mesh.release_layers(self, gpu);
			mesh.release_material(self, gpu);
			mesh.release_device(gpu);
			mesh.uploaded = false;
			mesh.texture = -1;
			mesh.has_normals = false;
			mesh.has_uvs = false;
			mesh.has_colors = false;
			mesh.has_mask_colors = false;
			mesh.has_tangents = false;
			mesh.has_skin = false;
			mesh.colors_are_mask = false;
			mesh.uv_v_down = false;
			mesh.lightmap_eligible = false;
			mesh.lightmap_uv_area = 0;
			mesh.lightmap_local_area = 0;
			mesh.index_count = 0;
			mesh.base_color = { 1, 1, 1, 1 };
			report.meshes++;
		}
	}

	report.textures = textures_before - self.texture_count();
	report.bytes = bytes_before - self.texture_bytes();
	return report;
}

// ============================================================================
// Loading
// ============================================================================

<*
 One image on its way through the pre-pass — what to read, what came back, and
 how long it took.

 The duration is carried rather than printed. Sixteen threads writing the
 `--debug` line into one stream would interleave them; `pretranscode_basis_images`
 prints them after the join, in the order the queue ran — biggest image first —
 which is the order two runs can be compared in.
*>
struct TranscodeSlot @local
{
	char[] encoded;
	// `BasisTargets.family_for` this image, in sRGB: the space is the claim's to
	// write on, as the blocks are the same bytes either way.
	TextureFormat format;
	BlockImage blocks;
	int image;
	// Texels, from `basis_image_cost`. The queue is ordered by it.
	ulong cost;
	long ms;
	bool ok;
	// The file shipped no chain, so this image took the encode branch. Read from
	// the file rather than from the result, because a built chain and a file's
	// own look the same once they are blocks.
	bool generated;
	// Which of the pre-pass's threads runs it, and what its encoder may spawn.
	// See `pretranscode_basis_images`.
	uint shard;
	uint encode_threads;
}

<*
 What every worker in the pre-pass shares. Read-only except for its own slot.
*>
struct TranscodeJob @local
{
	TranscodeSlot[] slots;
	// Captured on the calling thread rather than left to `mem` inside a worker.
	// A spawned thread's `mem` is libc's directly, and the levels are freed back
	// on the calling side — which under `c3c test` is the leak tracker, and being
	// handed a pointer it never saw is a panic rather than a miscount.
	alloc::Allocator allocator;
	// The thread that started the pool. Its own share runs inline, and it is the
	// one thread here that already has a temp allocator.
	Thread owner;
	// What each image's block mapper gets. See `pretranscode_basis_images`.
	uint threads;
}

// A worker's temp arena, matching the main thread's default. The transcoder
// spends it on an ETC1S file's codebooks or a UASTC container's inflated
// levels, both of which grow it on demand rather than needing it reserved.
const sz TRANSCODE_POOL_BYTES = 256 * 1024;

// The ceiling on the pre-pass's own threads, `ktx::parallel`'s number for the
// same reason: the shards are stack arrays and a machine with more cores than
// this would be spending the saving on scheduling.
const uint MAX_TRANSCODE_THREADS = 64;

fn void transcode_slot(TranscodeJob* job, TranscodeSlot* slot) @local
{
	Clock started = clock::now();
	BlockImage? made = transcode_ktx2_blocks(
		slot.encoded, slot.format, job.allocator, job.threads, true, slot.encode_threads
	);
	if (try made)
	{
		slot.blocks = made;
		slot.ok = true;
	}
	slot.ms = (long)started.to_now() / 1_000_000;
}

<*
 One thread's share of the images: the ones the queue gave it.

 A scan of the whole list rather than a slice of it, because the shares are not
 contiguous — `pretranscode_basis_images` balances them by cost — and sixty-one
 comparisons a thread is not worth an index array to avoid.
*>
struct TranscodeShard @local
{
	TranscodeJob* job;
	uint mine;
}

fn void transcode_range(TranscodeShard* shard) @local
{
	TranscodeJob* job = shard.job;
	foreach (&slot : job.slots)
	{
		if (slot.shard == shard.mine) transcode_slot(job, slot);
	}
}

fn int transcode_shard(void* arg) @local
{
	TranscodeShard* shard = (TranscodeShard*)arg;

	// The calling thread's own share, and a share whose thread would not spawn,
	// run here — and this thread has a temp allocator already.
	if (thread::current().equals(shard.job.owner))
	{
		transcode_range(shard);
		return 0;
	}

	// A spawned thread has none, and the standard library refuses to create one
	// implicitly off the load thread: the transcoder's `@pool()` aborts rather
	// than allocating. One arena for the whole share rather than one per image,
	// which is where it would be if this wrapped the work item instead.
	@pool_init(mem, TRANSCODE_POOL_BYTES)
	{
		transcode_range(shard);
	};
	return 0;
}

<*
 Every Basis image in the file, transcoded at once to the blocks this device
 samples (BC7, ASTC 4x4 or ETC2), before any material asks for one.

 **The load was one image at a time.** `decode_material_texture` reaches
 `transcode_ktx2_blocks` when a mesh is uploaded, so `evil_forest.glb`'s
 sixty-one 1024x1024 ETC1S images were sixty-one transcodes in a row. The block
 mapper inside each is already spread across the cores, but the slice decode in
 front of it is not and cannot be — one BasisLZ Huffman bitstream an image, with
 cross-block prediction, nothing to split — and it is the larger half. So the
 cores sat idle through most of a 39 ms image, sixty-one times.

 Here the *images* are what runs concurrently, which has no such serial part.

 ## Both dimensions, not one

 The obvious budget — one image per hardware thread, one thread per image — is
 the worst of the measured ones: 1940 ms against 790 for the UASTC export. Two
 reasons, and they are the same two the split has to answer.

 The first is the tail. A mip chain is mostly small levels, and `parallel::shares`
 correctly refuses to spread a 32x32 level over sixteen threads, so an image
 cannot keep the machine busy for its whole life however many threads it is
 given. The second is one image: `evil_forest.glb` is sixty 1024x1024s and one
 4096x4096 that costs sixteen times as much, so a pool that starts it last waits
 for it alone — which is why the queue is ordered by `basis_image_cost` and why
 the mapper still gets threads of its own.

 So both: as many images at once as the machine has hardware threads, and half
 the machine to each image's mapper. They overlap rather than add, because most
 of each image's life is in the parts that do not fan out. Measured on the
 RX 7800 XT box (8 cores, 16 threads), sixty-one images: 790 ms for the UASTC
 export and 1060 ms for the ETC1S one, against 1940 and 1700 for one thread an
 image and 6300 and 8000 for one image at a time.

 ## And a file with no chain, where an image is an encode

 An image whose file shipped no mips is a chain built and encoded rather than
 blocks rewritten, which is five times the work and none of it serial — so the
 two numbers above are the wrong ones twice over.

 The encoder's share is per image. One thread for an image the other fifteen
 hide, because sixteen images asking for eight threads each is the machine
 spending the difference on scheduling; the mapper's share for an image larger
 than its own slice of the queue, because nothing hides that one — this file's
 4096x4096 is a fifth of the work and the last thing still running.

 And the images go to the threads by cost rather than every sixteenth to each,
 which is what the sort above was always for: interleaved, the 4096x4096 and
 three 1024s landed on one thread and that thread was the whole tail. Measured
 on the same box, `evil_forest.glb` exported with mips off: 2.8 s for the
 pre-pass and 4.0 s to the first frame, against 28.8 s and 30.1 s when level 0
 was encoded too, and 1.0 s and 2.3 s for the same scene with its chains.

 ## What it costs to hold

 A 1024x1024 BC7 chain is 1.4 MiB, so `evil_forest.glb`'s sixty-one images —
 with the 4096x4096 among them — peak at about 105 MiB held between this and the
 last mesh that names one, against the 373 MiB of RGBA8 the same file used to
 put on the device. Nothing is decoded to pixels on the way, and each chain goes
 back as it is claimed, so the peak is at the end of this function and falls
 from there; `AssetImages.free_blocks` covers whatever no material ever asked
 for.

 Only images a `texture` names are transcoded. An image nothing points at is
 dead weight in the file and would be dead weight here.

 @param targets : `basis_targets' answer. The device decides, and is asked on the main thread so this can run on a worker.`
*>
fn void pretranscode_basis_images(Asset* asset, BasisTargets targets) @local
{
	if ((char)targets == 0) return;

	sz image_count = (sz)asset.stream.gltf.images.len();
	if (image_count == 0 || asset.stream.gltf.textures.len() == 0) return;

	bool[] named = mem::new_array(bool, image_count);
	defer free(named);
	foreach (texture : asset.stream.gltf.textures)
	{
		if (texture.source >= 0 && texture.source < image_count) named[texture.source] = true;
	}

	List{TranscodeSlot} slots;
	slots.init(mem, 8);
	defer slots.free();

	foreach (index, wanted : named)
	{
		if (!wanted) continue;
		char[]? encoded = asset.stream.get_image_data((uint)index);
		if (catch encoded) continue;
		if (!is_ktx2(encoded)) continue;
		basis::Info? info = basis::info(encoded);
		if (catch info) continue;
		// An image this device samples none of the mappings for takes the RGBA8 path.
		TextureFamily family = targets.family_for_info(info);
		if (family == TextureFamily.RGBA8) continue;
		slots.push({
			.encoded = encoded,
			.format = { family, ColorSpace.SRGB },
			.image = (int)index,
			.cost = (ulong)info.width * info.height,
			.generated = basis_info_needs_chain(info),
		});
	}

	if (slots.len() == 0) return;

	// Biggest first. `evil_forest.glb` is sixty 1024x1024 images and one
	// 4096x4096 that costs sixteen times as much, and a pool that reaches it
	// last spends the tail of every load on one thread finishing it alone.
	// Insertion sort because the list is one entry per image in one file.
	for (sz i = 1; i < slots.len(); i++)
	{
		TranscodeSlot moving = slots[i];
		sz j = i;
		while (j > 0 && slots[j - 1].cost < moving.cost)
		{
			slots[j] = slots[j - 1];
			j--;
		}
		slots[j] = moving;
	}

	int detected = os::num_cpu();
	uint cores = detected < 1 ? 1 : (uint)detected;

	uint outer = (sz)cores > slots.len() ? (uint)slots.len() : cores;
	if (outer > MAX_TRANSCODE_THREADS) outer = MAX_TRANSCODE_THREADS;

	// Half the machine to each image's mapper — see the header.
	uint mapper = cores > 1 ? cores / 2 : 1;

	// Each image to the thread with the least work in front of it, biggest first,
	// which is what the sort above was for. Every `outer`th image instead put the
	// 4096x4096 and three 1024s on one thread and left another with three, and a
	// file with no chain — where an image is a mip chain built and encoded rather
	// than blocks rewritten — is slow enough for that to be the whole tail.
	ulong total = 0;
	foreach (&slot : slots) total += slot.cost;

	ulong[MAX_TRANSCODE_THREADS] load;
	foreach (&slot : slots)
	{
		uint pick = 0;
		for (uint t = 1; t < outer; t++)
		{
			if (load[t] < load[pick]) pick = t;
		}
		slot.shard = pick;
		load[pick] += slot.cost;
		// An encode has no part that does not fan out — block after block over a
		// whole level — so sixteen images asking for eight threads each is the
		// machine spending the difference on scheduling. One thread, then, for an
		// image the other fifteen hide. Two images cannot hide anything and are
		// given the mapper's share for the same reason it has it; and an image
		// larger than its own slice of the queue is hidden by nothing however
		// many there are — `evil_forest.glb`'s 4096x4096 is a fifth of the work
		// and the last thing still running.
		bool alone = outer < cores || slot.cost * outer > total;
		slot.encode_threads = alone ? mapper : 1;
	}

	TranscodeJob job = {
		.slots = slots.array_view(),
		.allocator = mem,
		.owner = thread::current(),
		.threads = mapper,
	};

	Clock started = clock::now();
	TranscodeShard[MAX_TRANSCODE_THREADS] shards;
	Thread[MAX_TRANSCODE_THREADS] workers;
	bool[MAX_TRANSCODE_THREADS] live;
	for (uint t = 1; t < outer; t++)
	{
		shards[t] = { .job = &job, .mine = t };
		live[t] = true;
		if (@catch(workers[t].create(&transcode_shard, &shards[t]))) live[t] = false;
	}

	TranscodeShard own = { .job = &job, .mine = 0 };
	transcode_range(&own);

	// A thread that would not spawn has its share run here rather than dropped,
	// so the pre-pass is a speed-up and never a missing image.
	for (uint t = 1; t < outer; t++)
	{
		if (live[t])
		{
			workers[t].join();
			continue;
		}
		transcode_shard(&shards[t]);
	}

	// The two branches are printed apart, because which one an image took is the
	// one thing this log can tell a user about their own export: a line that says
	// "encoded" says the file was written with mips off, and that the encode is
	// what the load is waiting for.
	uint made_chain = 0;
	foreach (&slot : slots)
	{
		if (!slot.ok) continue;
		asset.images.blocks.push({ .image = slot.image, .blocks = slot.blocks });
		if (slot.generated) made_chain++;
		int levels = (int)slot.blocks.levels.len;
		if (slot.generated)
		{
			@debug_log("basis: %dx%d, level 0 mapped and %d levels encoded to %s in %d ms (no chain in the file)",
				slot.blocks.width, slot.blocks.height, levels - 1, block_family_name(slot.format.family), slot.ms);
			continue;
		}
		@debug_log("basis: %dx%d, %d levels mapped to %s in %d ms",
			slot.blocks.width, slot.blocks.height, levels, block_family_name(slot.format.family), slot.ms);
	}
	if (made_chain > 0)
	{
		@debug_log("basis: %d images on %d threads (%d each) in %d ms — %d shipped no chain and had one built and encoded",
			slots.len(), outer, job.threads, (long)started.to_now() / 1_000_000, made_chain);
		return;
	}
	@debug_log("basis: %d images on %d threads (%d each) in %d ms",
		slots.len(), outer, job.threads, (long)started.to_now() / 1_000_000);
}

<*
 A pre-transcoded image, if the pre-pass left one for this index.

 Handed over rather than lent: the entry stops holding the levels the moment
 this returns true, and the caller uploads them and frees them. A second ask for
 the same image — the one file in a hundred whose image is both a colour map and
 a mask — transcodes again, which is the right price for not holding several
 megabytes against a case that mostly does not happen.
*>
fn bool take_pretranscoded(AssetImages* images, int image_index, BlockImage* out) @local
{
	if (images == null || image_index < 0) return false;
	foreach (&pre : images.blocks)
	{
		if (pre.image != image_index) continue;
		*out = pre.blocks;
		pre.image = -1;
		pre.blocks = { };
		return true;
	}
	return false;
}

fn void record_navigation(Asset* asset, gltf::GltfStream* stream) @local
{
	foreach (source : stream.gltf.navigation_profiles)
	{
		if (source.cells >= stream.gltf.accessors.len()
			|| !(source.cell_size > 0.0f) || !(source.agent_height > 0.0f)
			|| source.agent_radius < 0.0f || source.step_height < 0.0f
			|| source.step_height > source.agent_height
			|| source.slope_limit < 0.0f || source.slope_limit >= 90.0f
			|| !math::is_finite(source.cell_size) || !math::is_finite(source.agent_radius)
			|| !math::is_finite(source.agent_height) || !math::is_finite(source.step_height)
			|| !math::is_finite(source.slope_limit)
			|| !math::is_finite(source.origin.x) || !math::is_finite(source.origin.y)
			|| !math::is_finite(source.origin.z)) continue;
		long nx = source.dimensions[0];
		long ny = source.dimensions[1];
		long nz = source.dimensions[2];
		if (nx < 2 * NAV_PAD + 1 || ny < 2 * NAV_PAD + 1 || nz < 2 * NAV_PAD + 1
			|| nx > NAV_MAX_VOXELS || ny > NAV_MAX_VOXELS / nx
			|| nz > NAV_MAX_VOXELS / (nx * ny))
		{
			continue;
		}
		long total = nx * ny * nz;
		gltf::Accessor accessor = stream.gltf.accessors[source.cells];
		if (accessor.type != gltf::AccessorType.SCALAR || accessor.data_type != gltf::DataType.UINT
			|| accessor.count == 0 || accessor.count > (usz)total || accessor.count > NAV_MAX_VOXELS
			|| source.components == 0 || source.largest_component == 0
			|| source.largest_component > accessor.count || source.components > accessor.count
			|| source.solid_cells > (uint)total || source.floor_cells > source.solid_cells) continue;
		int[] cells = mem::new_array(int, accessor.count);
		bool valid = true;
		uint previous = 0;
		for (usz i = 0; i < accessor.count; i++)
		{
			uint voxel = stream.@cast_buffer(accessor, (sz)i, uint);
			if (voxel >= (uint)total || (i > 0 && voxel <= previous)) { valid = false; break; }
			int x = (int)(voxel % source.dimensions[0]);
			int y = (int)((voxel / source.dimensions[0]) % source.dimensions[1]);
			int z = (int)(voxel / (source.dimensions[0] * source.dimensions[1]));
			if (x < NAV_PAD || y < NAV_PAD || z < NAV_PAD
				|| x >= (int)source.dimensions[0] - NAV_PAD
				|| y >= (int)source.dimensions[1] - NAV_PAD
				|| z >= (int)source.dimensions[2] - NAV_PAD) { valid = false; break; }
			cells[i] = (int)voxel;
			previous = voxel;
		}
		if (!valid)
		{
			mem::free(cells);
			continue;
		}
		asset.nav_profiles.push({
			.name = source.name.copy(mem), .source_hash = source.source_hash.copy(mem),
			.settings = { .cell = source.cell_size, .agent_radius = source.agent_radius,
				.agent_height = source.agent_height, .step_height = source.step_height,
				.slope_limit = source.slope_limit },
			.origin = source.origin, .nx = (int)source.dimensions[0], .ny = (int)source.dimensions[1],
			.nz = (int)source.dimensions[2], .cells = cells, .components = source.components,
			.largest_component = source.largest_component, .solid_cells = source.solid_cells,
			.floor_cells = source.floor_cells,
		});
	}
}

<*
 Load a `.glb` or `.gltf`: parse it, describe every mesh, and file it in the
 table. Nothing is uploaded; a mesh goes to the device when something draws it.

 Loading the same path twice returns the first load. That is the coarse half of
 "linked, not duplicated" — the fine half is the content-hash texture dedup
 below, which catches two *different* files sharing an image.

 Two halves, so `three.loadAsync` can run the first on a worker thread:
 `read_asset` touches nothing shared, and `adopt` is what has to stay here.

 @param path : `A .glb or a .gltf; gltf.c3l reads both.`
*>
fn AssetId? Assets.load(&self, Gpu* gpu, String path)
{
	if (!self.started) self.init();

	AssetId loaded = self.find_loaded(path);
	if (loaded.is_set()) return loaded;

	return self.adopt(gpu, read_asset(path, basis_targets(gpu))!);
}

<*
 Reload a `.glb` or `.gltf` from disk, replacing its cached entry.

 Reads and parses before touching the live cache so a failed reload leaves the
 existing asset intact. Unreferenced previous occupants are freed immediately
 (retiring device resources through `DeletionQueue`); referenced ones are marked
 `superseded` so live nodes keep drawing until removed and swept by
 `unload_unused`. Cached `<wireframe <path>#...>` entries are handled the same
 way.

 @param gpu : "GPU device for basis targets and retiring freed resources, or null"
 @param path : "Path to the `.glb` or `.gltf` to reload"
 @return "The newly loaded asset handle"
 @return? ASSET_HAS_NO_MESHES, gltf::open!
*>
fn AssetId? Assets.reload(&self, Gpu* gpu, String path)
{
	if (!self.started) self.init();

	Asset fresh = read_asset(path, basis_targets(gpu))!;

	@pool()
	{
		String wire_prefix = string::tformat("<wireframe %s#", path);
		AssetId existing = self.find_loaded(path);
		if (existing.is_set())
		{
			Asset* old = &self.assets[existing.index];
			if (old.refs == 0)
			{
				self.free_slot(gpu, existing.index);
			}
			else
			{
				old.superseded = true;
			}
		}

		foreach (i, &slot : self.assets)
		{
			if (!slot.alive || slot.superseded || !slot.path.starts_with(wire_prefix)) continue;
			if (slot.refs == 0)
			{
				self.free_slot(gpu, (uint)i);
			}
			else
			{
				slot.superseded = true;
			}
		}
	};

	return self.adopt(gpu, fresh);
}

<*
 The live asset loaded from this path, or `NO_ASSET`.
*>
fn AssetId Assets.find_loaded(&self, String path)
{
	foreach (i, &existing : self.assets)
	{
		// Dead slots keep their path until they are overwritten, so the liveness
		// test is what stops an unloaded file being handed back as loaded.
		if (existing.alive && !existing.superseded && existing.path == path)
		{
			return { .index = (uint)i, .generation = existing.generation };
		}
	}
	return NO_ASSET;
}

<*
 File an asset `read_asset` made, and answer with its handle.

 The physics proxies are built here rather than in `read_asset` because they
 upload, and the device is the main thread's.

 @param asset : `From read_asset. Ownership passes to the table.`
*>
fn AssetId Assets.adopt(&self, Gpu* gpu, Asset asset)
{
	// After the nodes, which it writes `AssetNode.body` into, and after the mesh
	// loop, because an implicit shape's proxy is pushed onto the end of
	// `asset.meshes` and would otherwise shift the ranges the nodes just took.
	self.record_physics(gpu, &asset, &asset.stream);
	AssetId id = self.claim_slot(asset);

	// Resolve glTF 2.1 external file references into cached AssetIds. Re-fetch
	// the slot on every step because `self.load` can grow `self.assets`.
	sz ext_count = self.slot(id).external_files.len();
	for (sz i = 0; i < ext_count; i++)
	{
		Asset* owner = self.slot(id);
		if (owner == null || i >= owner.external_files.len()) break;
		if (owner.external_files[i].path.len == 0) continue;
		@pool()
		{
			String sub_path = owner.external_files[i].path.tcopy();
			AssetId? loaded = self.load(gpu, sub_path);
			owner = self.slot(id);
			if (owner == null || i >= owner.external_files.len()) return id;
			if (try loaded)
			{
				owner.external_files[i].asset = loaded;
			}
			else if (catch err = loaded)
			{
				io::printfn("three: could not load external asset '%s' (referenced by '%s'): %s",
					owner.external_files[i].uri, owner.path, err);
			}
		};
	}
	return id;
}

<*
 What Basis images can become on this device: BC7 on desktop, ASTC 4x4 and ETC2
 on a mobile GPU, which samples no BC format, and nothing on one with none.

 Asked on the main thread and handed to `read_asset`, so a worker never reaches
 for the device. `claim_blocks_if_possible` asks it too, and both pick an image's
 family with `family_for`, so the pre-pass and the claim cannot disagree.
*>
fn BasisTargets basis_targets(Gpu* gpu)
{
	if (gpu == null) return {};
	return {
		.bc7 = gpu.supports({ TextureFamily.BC7, ColorSpace.SRGB }),
		.astc = gpu.supports({ TextureFamily.ASTC4, ColorSpace.SRGB }),
		.etc2 = gpu.supports({ TextureFamily.ETC2_RGB, ColorSpace.SRGB })
			&& gpu.supports({ TextureFamily.ETC2_RGBA, ColorSpace.SRGB }),
	};
}

<*
 Every page of the file's mapped buffers read once, so the bytes are in memory
 before anything uploads from them.

 A `.glb`'s binary chunk is mapped rather than read, and a mapping is read
 lazily: without this the file read happens as page faults inside each mesh
 upload, on the main thread `three.loadAsync` moved the load off.
*>
fn void read_ahead(gltf::GltfStream* stream) @local
{
	foreach (&slot : stream.buffer_slots)
	{
		if (slot.state != gltf::LoadState.MMAP || slot.ptr == null) continue;
		// 4 KiB is the smallest page there is, so this touches every one.
		for (sz at = 0; at < slot.len; at += 4096) @volatile_load(slot.ptr[at]);
	}
}

// Whether the main thread has asked a load to stop. See `AssetLoad.drop`.
fn bool stop_asked(int* cancelled) @local @inline => cancelled != null && @atomic_load(*cancelled) != 0;

<*
 Open a file, parse it and describe it, ready for `Assets.adopt` to file.

 Touches nothing on `Assets` and nothing on the device, which is what lets
 `three.loadAsync` run it on a worker thread — `scene/asset_load.c3`.

 @param targets : `basis_targets' answer for the device the asset is for.`
 @param ahead : `Read the mapped buffers in here too — see read_ahead.`
 @param cancelled : `Polled between steps; non-zero stops the load with ASSET_LOAD_CANCELLED. Null for a load that cannot be stopped.`
 @return? ASSET_HAS_NO_MESHES, ASSET_LOAD_CANCELLED, gltf::open!
*>
fn Asset? read_asset(String path, BasisTargets targets, bool ahead = false, int* cancelled = null)
{
	// Opened before anything is allocated, because a `defer catch` covers the
	// statements below it and not the one that registers it. A path copied
	// ahead of this line leaks on every path that does not open — which is the
	// common case for the bad-path branch, not a rare one.
	gltf::GltfStream stream = gltf::open(path)!;

	Asset asset = { .path = path.copy(mem), .stream = stream, .has_stream = true };
	// Everything below this point can fail, and the asset is not on
	// `self.assets` yet — so the file it opened is its own to close.
	defer catch
	{
		asset.stream.close();
		asset.meshes.free();
		asset.images.free();
		free_navigation(&asset);
		foreach (&ef : asset.external_files)
		{
			if (ef.name.len > 0) ef.name.free(mem);
			if (ef.uri.len > 0) ef.uri.free(mem);
			if (ef.path.len > 0) ef.path.free(mem);
			if (ef.node.len > 0) ef.node.free(mem);
		}
		asset.external_files.free();
		asset.path.free(mem);
	}

	// Both are mmap-and-slice for a `.glb`, which is the format that matters:
	// one buffer, mapped, with the OS paging in only what is touched. On a
	// `.gltf` with external files they are real reads, and `load_mesh_buffers`
	// and `load_material_images` are the verbs that would narrow them. Left
	// blunt because the cost this step exists to remove is three.c3's own —
	// the per-primitive walk, the upload and the BVH — not the file I/O.
	asset.stream.load_all_buffers()!;
	asset.stream.load_all_images()!;

	if (asset.stream.gltf.meshes.len() == 0 && asset.stream.gltf.files.len() == 0) return ASSET_HAS_NO_MESHES~;

	asset.meshes.init(mem, 8);
	asset.images.memo.init(mem, 4);
	asset.images.blocks.init(mem, 4);
	asset.nav_profiles.init(mem, 1);

	if (stop_asked(cancelled)) return ASSET_LOAD_CANCELLED~;
	if (ahead) read_ahead(&asset.stream);
	if (stop_asked(cancelled)) return ASSET_LOAD_CANCELLED~;

	// Every `KHR_texture_basisu` image at once, before a material asks for one.
	// After the mesh check because a file with nothing to draw has nothing to
	// draw with either, and before the primitive walk because the walk is where
	// the first upload could otherwise reach the transcoder one image at a time.
	pretranscode_basis_images(&asset, targets);

	// The last place a stop is honoured: past here the meshes own names, which
	// the cleanup above does not free, and the rest is quick anyway.
	if (stop_asked(cancelled)) return ASSET_LOAD_CANCELLED~;

	bool first_bounds = true;

	// Where each glTF mesh's primitives landed in `asset.meshes`, so the node
	// pass below can turn a node's mesh index into a range. Built here rather
	// than recomputed because a primitive with no vertices is skipped, so the
	// mapping is not arithmetic.
	List{uint} mesh_first;
	List{uint} mesh_count;
	mesh_first.init(mem, 8);
	mesh_count.init(mem, 8);
	defer mesh_first.free();
	defer mesh_count.free();

	foreach (mesh_index, mesh : asset.stream.gltf.meshes)
	{
		uint first = (uint)asset.meshes.len();

		foreach (primitive_index, primitive : mesh.primitives)
		{
			GpuMesh described = describe_primitive(&asset.stream, mesh, primitive);
			if (described.vertex_count == 0) continue;
			described.gltf_mesh = (int)mesh_index;
			described.gltf_primitive = (int)primitive_index;

			if (first_bounds)
			{
				asset.bounds = described.bounds;
				first_bounds = false;
			}
			else
			{
				asset.bounds.expand_by_aabb(described.bounds);
			}
			asset.meshes.push(described);
		}

		mesh_first.push(first);
		mesh_count.push((uint)asset.meshes.len() - first);
	}

	if (asset.meshes.len() == 0) return ASSET_HAS_NO_MESHES~;

	if (asset.stream.gltf.extras_json.len > 0) asset.extras = asset.stream.gltf.extras_json.copy(mem);
	record_skins(&asset, &asset.stream);
	record_external_files(&asset, &asset.stream);
	record_nodes(&asset, &asset.stream, mesh_first.array_view(), mesh_count.array_view());
	record_lights(&asset, &asset.stream);
	record_navigation(&asset, &asset.stream);
	record_material_rests(&asset, &asset.stream);
	record_clips(&asset);
	return asset;
}

<*
 One primitive as far as the JSON describes it: a name, a vertex count, and
 bounds. Nothing on the device.

 **This is `Assets.load`'s whole job since G3/S3.** A 200-mesh kit costs 200 of
 these — three accessor lookups each — instead of 200 stream walks, 600 buffer
 uploads and 200 BVH builds, and a level that places twelve pays for twelve.

 All three fields come out of the JSON because the glTF spec puts them there: a
 POSITION accessor carries its `count`, and its `min`/`max` are *required*, which
 is the same reading `inventory.c3` relies on and the reason bounds are free
 before anything is loaded. `Asset.bounds` is therefore correct on a file that
 has never uploaded a byte — which `camera.frameAll()` depends on.

 A vertex count of zero is the caller's signal to skip the slot entirely: it
 means the primitive names no POSITION accessor, which is a primitive that could
 never draw.
*>
fn GpuMesh describe_primitive(gltf::GltfStream* stream, gltf::Mesh mesh, gltf::Primitive primitive) @local
{
	GpuMesh out = {
		.texture = -1,
		.base_color = { 1, 1, 1, 1 },
		.gltf_mesh = -1,
		.gltf_primitive = -1,
		.gltf_material = -1,
	};

	sz? position_accessor = primitive.attributes.get("POSITION");
	if (catch position_accessor) return out;
	if (position_accessor < 0 || position_accessor >= stream.gltf.accessors.len()) return out;

	out.name = mesh.name.len > 0 ? mesh.name.copy(mem) : "";
	out.vertex_count = stream.gltf.accessors[position_accessor].count;

	sz? material_index = primitive.attributes.get("material");
	if (try material_index && material_index < stream.gltf.materials.len())
	{
		out.gltf_material = (int)material_index;
	}

	gltf::Aabb box = stream.gltf.primitive_aabb(primitive);
	out.bounds = { .min = box.min, .max = box.max };

	return out;
}

<*
 Put a described mesh on the device, if it is not there already.

 The moment "first use" means, and the only place a lazily loaded mesh becomes a
 drawable one. Called from `Assets.retain` — so **the trigger is a node starting
 to draw the mesh**, not a script naming it. That is one choke point rather than
 one per JavaScript verb, and it is exactly symmetric with `release`: a mesh is
 uploaded when something begins drawing it and freed when nothing does.

 A failure is reported once and then swallowed. The alternative is that one
 unreadable primitive in a ninety-mesh kit fails the `add` that happened to touch
 it, which is a failure in a place that has nothing to do with the cause; a mesh
 that did not upload draws nothing and picks nothing, which is what a material
 whose texture would not decode already does.

 @param mesh : `An index into the asset's meshes. Out of range is a no-op.`
*>
fn void Assets.ensure_uploaded(&self, AssetId asset, uint mesh)
{
	if (self.gpu == null) return;

	Asset* owner = self.slot(asset);
	if (owner == null || mesh >= owner.meshes.len()) return;
	if (owner.meshes[mesh].uploaded) return;
	// A generated shape was uploaded when it was built and has no file to go
	// back to; reaching here for one would mean its `uploaded` flag was lost.
	if (!owner.has_stream) return;

	int gltf_mesh      = owner.meshes[mesh].gltf_mesh;
	int gltf_primitive = owner.meshes[mesh].gltf_primitive;
	if (gltf_mesh < 0 || gltf_mesh >= owner.stream.gltf.meshes.len()) return;

	gltf::Mesh source = owner.stream.gltf.meshes[gltf_mesh];
	if (gltf_primitive < 0 || gltf_primitive >= source.primitives.len()) return;

	if (catch self.ensure_white(self.gpu)) return;

	GpuMesh? built = self.upload_primitive(self.gpu, &self.slot(asset)
		.stream, &self.slot(asset).images, source, source.primitives[gltf_primitive]);
	if (catch err = built)
	{
		if (!self.warned_upload_failed)
		{
			io::printfn("three: a mesh could not be uploaded (%s); it will draw nothing", err);
			self.warned_upload_failed = true;
		}
		return;
	}

	// The poses, if this primitive is the first skinned one of the file to reach
	// the device. Here rather than at load for G3/S3's reason, and here rather
	// than at `play` because a skinned mesh needs its rest pose to draw at all —
	// `Node.pose` points into this before anything has been played.
	// 
	// Swallowed like the upload above: a bake that fails leaves every skinned node
	// pointing at offset zero of a buffer that is not there, which the draw loop
	// reads as "no skin" and renders as the bind pose.
	if (built.has_skin)
	{
		if (catch self.ensure_poses(self.gpu, asset))
		{
			if (!self.warned_upload_failed)
			{
				io::printfn("three: a skeleton could not be baked; it will draw its bind pose");
				self.warned_upload_failed = true;
			}
		}
	}

	// Re-read: `upload_primitive` takes `&self` and may have grown the texture
	// table, and the asset pool is a `List` like any other.
	Asset* filed = self.slot(asset);
	if (filed == null) return;

	// The described slot already holds the name, the bounds and the count, and
	// `describe_primitive` and `upload_primitive` agree on all three. Keeping
	// the described name is what makes the two paths not need to: the name is
	// allocated once, at describe time, and freeing the uploaded copy here means
	// there is still exactly one.
	GpuMesh fresh = built;
	if (fresh.name.len > 0) fresh.name.free(mem);
	fresh.name = filed.meshes[mesh].name;
	fresh.refs = filed.meshes[mesh].refs;
	fresh.gltf_mesh = gltf_mesh;
	fresh.gltf_primitive = gltf_primitive;
	fresh.gltf_material = filed.meshes[mesh].gltf_material;
	fresh.uploaded = true;

	filed.meshes[mesh] = fresh;
}


<*
 Name the file's skins and their joints, without reading a matrix.

 The joint list is in the JSON chunk, so this is the same bargain `record_clips`
 strikes one line below it: a file says what it contains for the cost of walking
 what is already parsed, and pays for the contents when something draws them.
 `inverse_bind` is an accessor, so it waits for `Assets.ensure_poses`.

 Runs **before** `record_nodes`, because a node validates its own `skin` index
 against this list.
*>
fn void record_skins(Asset* asset, gltf::GltfStream* stream) @local
{
	sz count = stream.gltf.skins.len();
	if (count == 0) return;

	asset.skins.init(mem, count);
	foreach (&source : stream.gltf.skins)
	{
		AssetSkin skin;
		skin.joints.init(mem, source.joints.len());
		foreach (joint : source.joints) skin.joints.push(joint);
		asset.skins.push(skin);
	}
}

<*
 Copy the glTF node hierarchy onto the asset.

 Separate from the upload loop because it touches nothing on the device and
 nothing can fail in it — a file with a broken node index gets a group where it
 asked for geometry, which is visibly wrong in the right place rather than a
 failed load.

 **Roots are computed rather than read from `scenes`.** A glTF names its roots in
 `scenes[n].nodes`, but `scenes` is optional, a file may declare several, and
 gltf.c3l does not parse the default-scene index. "Nothing lists it as a child"
 answers the question for every one of those cases with one pass, and is the same
 answer for a well-formed file.
*>
// Resolve a relative glTF URI against the parent asset's file path, normalizing
// `.` and `..` segments so desktop paths and Android AssetManager paths both
// produce canonical cache keys.
fn String resolve_external_path(String base_file, String rel_uri) @local
{
	if (rel_uri.len == 0) return "";
	@pool()
	{
		bool abs = rel_uri[0] == '/';
		String combined;
		if (abs)
		{
			combined = rel_uri;
		}
		else
		{
			sz last_slash = -1;
			for (sz i = 0; i < base_file.len; i++)
			{
				if (base_file[i] == '/' || base_file[i] == '\\') last_slash = i;
			}
			if (last_slash >= 0)
			{
				abs = base_file[0] == '/';
				combined = string::tformat("%s/%s", base_file[0:last_slash], rel_uri);
			}
			else
			{
				combined = rel_uri;
			}
		}

		List{String} parts;
		parts.tinit(16);
		sz start = 0;
		for (sz i = 0; i <= combined.len; i++)
		{
			if (i == combined.len || combined[i] == '/' || combined[i] == '\\')
			{
				String seg = combined[start:i - start];
				start = i + 1;
				if (seg.len == 0 || seg == ".") continue;
				if (seg == "..")
				{
					if (parts.len() > 0 && parts[^1] != "..")
					{
						(void)parts.pop();
					}
					else if (!abs)
					{
						parts.push(seg);
					}
				}
				else
				{
					parts.push(seg);
				}
			}
		}

		DString out;
		out.tinit(combined.len + 2);
		if (abs) out.append_char('/');
		foreach (i, seg : parts)
		{
			if (i > 0) out.append_char('/');
			out.append_string(seg);
		}
		return out.copy_str(mem);
	};
}

fn void record_external_files(Asset* asset, gltf::GltfStream* stream) @local
{
	sz count = stream.gltf.files.len();
	if (count == 0) return;

	asset.external_files.init(mem, count);
	foreach (&ef : stream.gltf.files)
	{
		AssetExternalFile rec = { .asset = NO_ASSET };
		if (ef.name.len > 0) rec.name = ef.name.copy(mem);
		if (ef.uri.len > 0)
		{
			rec.uri = ef.uri.copy(mem);
			sz hash = -1;
			for (sz i = 0; i < ef.uri.len; i++)
			{
				if (ef.uri[i] == '#') { hash = i; break; }
			}
			String file_part = hash >= 0 ? ef.uri[0:hash] : ef.uri;
			String node_part = hash >= 0 && hash + 1 < ef.uri.len ? ef.uri[hash + 1..] : "";
			rec.path = resolve_external_path(asset.path, file_part);
			if (node_part.len > 0) rec.node = node_part.copy(mem);
		}
		asset.external_files.push(rec);
	}
}

fn void record_nodes(Asset* asset, gltf::GltfStream* stream, uint[] mesh_first, uint[] mesh_count) @local
{
	sz count = stream.gltf.nodes.len();
	if (count == 0) return;

	asset.nodes.init(mem, count);
	asset.roots.init(mem, 4);

	bool[] claimed = mem::new_array(bool, (usz)count);
	defer free(claimed);

	foreach (&source : stream.gltf.nodes)
	{
		AssetNode node = { .scale = { 1, 1, 1 }, .rotation = NO_ROTATION, .skin = -1, .body = -1, .external_file = -1 };
		if (source.name.len > 0) node.name = source.name.copy(mem);
		if (source.uid.len > 0) node.uid = source.uid.copy(mem);
		if (source.extras_json.len > 0) node.extras = source.extras_json.copy(mem);
		if (source.file >= 0 && source.file < (int)asset.external_files.len()) node.external_file = source.file;

		decompose(source.local_matrix(), &node.position, &node.rotation, &node.scale);

		// -1 in the file and -1 here, so the "no skin" case needs no translation.
		if (source.skin >= 0 && source.skin < (int)asset.skins.len()) node.skin = source.skin;

		if (source.mesh >= 0 && source.mesh < mesh_first.len)
		{
			node.first_mesh = mesh_first[source.mesh];
			node.mesh_count = mesh_count[source.mesh];
		}

		read_instances(&node, stream, source);

		node.children.init(mem, source.children.len());
		foreach (child : source.children)
		{
			if (child >= (uint)count) continue;
			node.children.push(child);
			claimed[child] = true;
		}

		asset.nodes.push(node);
	}

	foreach (i, taken : claimed)
	{
		if (!taken) asset.roots.push((uint)i);
	}
}

<*
 Copy the file's lights and cameras onto the asset, each placed in world space.

 Separate from `record_nodes` for the same reason that one is separate from the
 upload loop: nothing here touches the device and nothing in it can fail. A file
 with neither pays for one walk of its node list and allocates nothing.

 **The node chain is walked per light rather than once for the whole tree.** A
 file has a handful of lights and a cathedral of nodes, so a table of world
 matrices for every node would be the expensive way round; `Node.global_matrix`
 climbs the parents of the few that matter.

 The camera's orbit distance comes from `asset.bounds`, which by this point is the
 union of every primitive's own box. That is the file's extent as the rest of the
 engine already measures it, and it is only ever used to choose *where along the
 view ray* the turntable's pivot sits — never the picture, which is the same at
 any positive distance.
*>
fn void record_lights(Asset* asset, gltf::GltfStream* stream) @local
{
	sz lights = stream.gltf.lights.len();
	sz area_lights = stream.gltf.area_lights.len();
	sz cameras = stream.gltf.cameras.len();
	if (lights == 0 && area_lights == 0 && cameras == 0) return;

	if (lights + area_lights > 0) asset.lights.init(mem, lights + area_lights);
	if (cameras > 0) asset.cameras.init(mem, cameras);

	Vec3 middle = (asset.bounds.min + asset.bounds.max) * 0.5f;

	foreach (&source : stream.gltf.nodes)
	{
		bool has_light = source.has_light() && source.light < (int)lights;
		bool has_area_light = source.area_light >= 0 && source.area_light < (int)area_lights;
		bool has_camera = source.camera >= 0 && source.camera < (int)cameras;
		if (!has_light && !has_area_light && !has_camera) continue;

		Matrix4f world = source.global_matrix();
		Vec3 place = translation_of(world);
		// The node's own axes, scale divided out. A light or a camera on a scaled
		// node is a heading, not a size.
		Vec3 forward = unit((Vec3) { -world.m[8], -world.m[9], -world.m[10] }, (Vec3) { 0, 0, -1 });
		Vec3 upward = unit((Vec3) { world.m[4], world.m[5], world.m[6] }, (Vec3) { 0, 1, 0 });
		Vec3 right = unit((Vec3) { world.m[0], world.m[1], world.m[2] }, (Vec3) { 1, 0, 0 });

		if (has_light)
		{
			gltf::Light* lamp = &stream.gltf.lights[source.light];
			AssetLight light = {
				.kind = lamp.type.ordinal,
				.color = lamp.color,
				.intensity = lamp.intensity,
				.range = lamp.type == POINT && lamp.range == GLTF_RANGE_UNSET ? 0.0f : lamp.range,
				.inner_cone = lamp.inner_cone_angle,
				.outer_cone = lamp.outer_cone_angle,
				.position = place,
				.direction = forward,
				.gltf_node = (int)source.index,
			};
			if (source.name.len > 0) light.name = source.name.copy(mem);
			asset.lights.push(light);
		}
		if (has_area_light)
		{
			gltf::AreaLight* lamp = &stream.gltf.area_lights[source.area_light];
			float sx = ((Vec3) { world.m[0], world.m[1], world.m[2] }).length();
			float sy = ((Vec3) { world.m[4], world.m[5], world.m[6] }).length();
			AssetLight light = {
				.kind = 3u + (uint)lamp.shape.ordinal,
				.color = lamp.color,
				.intensity = lamp.power_watts,
				.position = place,
				.direction = forward,
				.right = right,
				.up = upward,
				.area_shape = (uint)lamp.shape.ordinal,
				.width = lamp.width * sx,
				.height = lamp.height * sy,
				.spread = lamp.spread,
				.range = lamp.range,
				.gltf_node = (int)source.index,
			};
			if (source.name.len > 0) light.name = source.name.copy(mem);
			asset.lights.push(light);
		}

		if (has_camera)
		{
			gltf::Camera* lens = &stream.gltf.cameras[source.camera];
			// How far along the view ray the middle of the file lies. A middle
			// behind the eye — a camera aimed away from what it was given — falls
			// back to the straight-line distance, which is at least a length the
			// file justifies.
			Vec3 toward = middle - place;
			float along = toward.dot(forward);
			AssetCamera camera = {
				.position = place,
				.forward = forward,
				.up = upward,
				.distance = along > 0.001f ? along : math::max(toward.length(), 1.0f),
				.gltf_node = (int)source.index,
			};
			// Orthographic cameras have no `yfov` and this renderer has no
			// projection for one, so they arrive with zeroes and the importer
			// leaves the field of view alone.
			if (lens.type == PERSPECTIVE)
			{
				camera.yfov = lens.perspective.yfov;
				camera.znear = lens.perspective.znear;
				camera.zfar = lens.perspective.zfar;
				camera.aspect = lens.perspective.aspectRatio;
			}
			if (source.name.len > 0) camera.name = source.name.copy(mem);
			asset.cameras.push(camera);
		}
	}
}

// A vector normalized, or `fallback` when it has no length to normalize. A node
// scaled flat in one axis is the case, and a NaN heading would reach a script as
// a light that lights nothing anywhere.
fn Vec3 unit(Vec3 v, Vec3 fallback) @local
{
	float length = v.length();
	return length > 1e-8f ? v * (1.0f / length) : fallback;
}

<*
 Read one node's `EXT_mesh_gpu_instancing` block into `AssetNode.instances`.

 gltf.c3l has already parsed the extension — `Node.attributes` is its attribute
 dictionary, accessor indices by name — so what is left is reading the accessors
 and filling in the identity for whichever of the four are absent. All four are
 optional: a batch that never rotates writes no `ROTATION`, and a batch of
 default-coloured copies writes no `_COLOR_0`.

 **The count comes from the accessors, and the shortest of them wins.** The
 extension has no length field: every attribute holds one entry per copy, so any
 of them answers for a well-formed file. Taking the shortest is what a
 malformed one gets, and it is the only answer that cannot read off the end of
 a buffer — a file whose `SCALE` is short would otherwise place its last copies
 from whatever follows it in the blob.

 Nothing here can fail loudly. `record_nodes` runs where a broken index gets a
 group instead of geometry, and this keeps that bargain: an unreadable
 instancing block leaves the node drawing once, in the right place, which is
 visibly less than the file promised rather than a crash.
*>
fn void read_instances(AssetNode* node, gltf::GltfStream* stream, gltf::Node* source) @local
{
	if (source.attributes.len() == 0) return;

	sz? translation = source.attributes.get("TRANSLATION");
	sz? rotation    = source.attributes.get("ROTATION");
	sz? scale       = source.attributes.get("SCALE");
	sz? tint        = source.attributes.get("_COLOR_0");

	sz count = -1;
	if (try translation) count = shortest(count, stream, translation);
	if (try rotation) count = shortest(count, stream, rotation);
	if (try scale) count = shortest(count, stream, scale);
	if (try tint) count = shortest(count, stream, tint);
	if (count <= 0) return;

	node.instances.init(mem, count);
	for (sz i = 0; i < count; i++)
	{
		AssetInstance copy = {
			.position = { 0, 0, 0 },
			.rotation = NO_ROTATION,
			.scale = { 1, 1, 1 },
			.color = NO_TINT,
		};

		if (try translation) copy.position = stream.@cast_buffer(stream.gltf.accessors[translation], i, Vec3);
		if (try scale) copy.scale = stream.@cast_buffer(stream.gltf.accessors[scale], i, Vec3);
		if (try rotation)
		{
			Vec4 turned = stream.@cast_buffer(stream.gltf.accessors[rotation], i, Vec4);
			copy.rotation = { turned[0], turned[1], turned[2], turned[3] };
		}
		if (try tint)
		{
			Vec4 colored = stream.@cast_buffer(stream.gltf.accessors[tint], i, Vec4);
			copy.color = { colored[0], colored[1], colored[2], colored[3] };
		}

		node.instances.push(copy);
	}
}

// How many copies an attribute accounts for, against however few the ones
// already read did. `have` is -1 before anything has answered.
fn sz shortest(sz have, gltf::GltfStream* stream, sz accessor) @local
{
	if (accessor < 0 || accessor >= stream.gltf.accessors.len()) return have;
	sz count = (sz)stream.gltf.accessors[accessor].count;
	return have < 0 || count < have ? count : have;
}

<*
 Give back the node tree: every name, every child list, and the two lists
 themselves.

 One helper rather than inline in both places that free an asset. `free_slot`
 runs on a live slot being recycled and `Assets.free` runs at teardown, and a
 tree freed in one and not the other is a leak that only a hundred-cycle test
 finds.
*>
fn void free_nodes(Gpu* gpu, Asset* asset) @local
{
	foreach (&node : asset.nodes)
	{
		if (node.name.len > 0) node.name.free(mem);
		if (node.uid.len > 0) node.uid.free(mem);
		if (node.extras.len > 0) node.extras.free(mem);
		node.children.free();
		node.instances.free();
	}
	asset.nodes.free();
	asset.roots.free();
	asset.nodes = { };
	asset.roots = { };

	foreach (&light : asset.lights) if (light.name.len > 0) light.name.free(mem);
	foreach (&camera : asset.cameras) if (camera.name.len > 0) camera.name.free(mem);
	asset.lights.free();
	asset.cameras.free();
	asset.lights = { };
	asset.cameras = { };

	foreach (&skin : asset.skins)
	{
		skin.joints.free();
		skin.inverse_bind.free();
		skin.bind.free();
	}
	asset.skins.free();
	asset.skins = { };

	if (asset.poses.buffer != null)
	{
		if (gpu != null)
		{
			gpu.retire_memory(asset.poses);
		}
		else
		{
			asset.poses.free();
		}
	}
	asset.poses = { };
	asset.baked.free();
	asset.baked = { };
	if (asset.pose_mirror.len > 0) mem::free(asset.pose_mirror);
	asset.pose_mirror = { };
	asset.pose_matrices = 0;
}

<*
 Name and measure the file's animation clips, without reading a keyframe.

 Everything here is in the JSON chunk. `gltf.c3l` parses the channels and
 samplers at `open`, and a clip's extent comes from the *time accessor's*
 `min`/`max` — required fields, the same ones `describe_primitive` reads bounds
 out of. So `mesh.animations` can answer with names and durations on a file that
 has uploaded nothing, which is what `three.inventory()` already promised one
 level up and what makes "does this character have a walk cycle" a free question.

 `Assets.ensure_clip` is what reads the curves, on the first `play`.
*>
fn void record_material_rests(Asset* asset, gltf::GltfStream* stream) @local
{
	if (stream.gltf.materials.len() == 0) return;
	asset.material_rests.init(mem, stream.gltf.materials.len());
	foreach (material : stream.gltf.materials)
	{
		UvTransform uv = material_uv_transform(material);
		asset.material_rests.push(
			{
				.base_color = {
					material.baseColorFactor[0],
					material.baseColorFactor[1],
					material.baseColorFactor[2],
					material.baseColorFactor[3],
				},
				.emissive_factor = {
					material.emissiveFactor[0],
					material.emissiveFactor[1],
					material.emissiveFactor[2],
				},
				.emissive_strength = material.emissiveStrength,
				.uv_scale = uv.scale,
				.uv_offset = uv.offset,
				.uv_rotation = uv.rotation,
				.roughness = material.roughnessFactor,
				.metallic = material.metallicFactor,
			}
		);
	}
}

fn void record_clips(Asset* asset) @local
{
	if (asset.stream.gltf.animations.len() == 0) return;
	asset.clips.init(mem, asset.stream.gltf.animations.len());

	foreach (i, &source : asset.stream.gltf.animations)
	{
		AnimationClip clip = {
			.start = source.min_time,
			.duration = source.duration(),
			.source = (uint)i,
		};
		// An unnamed clip is legal and useless to a script, so it gets the index
		// it would otherwise be addressed by anyway.
		clip.name = source.name.len > 0 ? source.name.copy(mem) : string::format(mem, "animation_%d", i);
		asset.clips.push(clip);
	}
}

<*
 Read one clip's curves off the still-open file.

 The lazy half, and the reason `Asset` holds its stream: a character with eleven
 clips reads the one that plays. Everything a channel needs is copied into
 three.c3's own arrays — see `AnimationChannel` for why not a view.

 Channels three.c3 cannot apply are dropped here rather than carried: `WEIGHTS`
 has no morph targets to drive and `POINTER` can address anything at all. A file
 with nothing but those produces a clip with no channels, which plays and does
 nothing, which is the honest outcome.

 Idempotent: `loaded` is set even for a clip that turned out to have no usable
 channels, so a `play` in an animation callback does not re-read the file every
 frame looking for curves that are not there.
*>
fn void Assets.ensure_clip(&self, AssetId asset, uint clip)
{
	Asset* owner = self.slot(asset);
	if (owner == null || clip >= owner.clips.len()) return;
	if (owner.clips[clip].loaded) return;
	owner.clips[clip].loaded = true;
	if (!owner.has_stream) return;

	uint source_index = owner.clips[clip].source;
	if (source_index >= owner.stream.gltf.animations.len()) return;

	// The buffers the samplers read from. For a `.glb` this is the same mmap
	// everything else uses; for a `.gltf` with an external `.bin` it is the verb
	// that reads only what this clip needs.
	if (catch owner.stream.load_animation_buffers(source_index)) return;

	owner.clips[clip].channels.init(mem, 8);
	read_channels(&owner.stream, source_index, &owner.clips[clip].channels);
	foreach (&ch : owner.clips[clip].channels)
	{
		if (ch.path.is_material())
		{
			owner.clips[clip].has_material_channels = true;
			break;
		}
	}
}

struct ResolvedPointer @local
{
	bool valid;
	bool is_base_color_uv;
	uint target;
	AnimatedPath path;
}

fn ResolvedPointer parse_animation_pointer(String ptr) @local
{
	ResolvedPointer out;
	if (ptr.len < 4 || ptr[0] != '/') return out;

	sz? slash1 = ptr.index_of_char_from('/', 1);
	if (catch slash1) return out;
	sz? slash2 = ptr.index_of_char_from('/', slash1 + 1);
	if (catch slash2) return out;
	if (slash1 <= 1 || slash2 <= slash1 + 1 || slash2 + 1 >= ptr.len) return out;

	String kind = ptr[1 .. slash1 - 1];
	uint? idx = ptr[slash1 + 1 .. slash2 - 1].to_uint();
	if (catch idx) return out;
	String prop = ptr[slash2 + 1 ..];

	out.target = idx;
	if (kind == "nodes")
	{
		switch (prop)
		{
			case "translation":
				out.path = AnimatedPath.TRANSLATION;
				out.valid = true;
			case "rotation":
				out.path = AnimatedPath.ROTATION;
				out.valid = true;
			case "scale":
				out.path = AnimatedPath.SCALE;
				out.valid = true;
			case "weights":
				out.path = AnimatedPath.WEIGHTS;
				out.valid = true;
			default:
				break;
		}
		return out;
	}

	if (kind == "materials")
	{
		switch (prop)
		{
			case "pbrMetallicRoughness/baseColorFactor":
				out.path = AnimatedPath.MATERIAL_BASE_COLOR;
				out.valid = true;
			case "emissiveFactor":
				out.path = AnimatedPath.MATERIAL_EMISSIVE;
				out.valid = true;
			case "extensions/KHR_materials_emissive_strength/emissiveStrength":
				out.path = AnimatedPath.MATERIAL_EMISSIVE_STRENGTH;
				out.valid = true;
			case "pbrMetallicRoughness/roughnessFactor":
				out.path = AnimatedPath.MATERIAL_ROUGHNESS;
				out.valid = true;
			case "pbrMetallicRoughness/metallicFactor":
				out.path = AnimatedPath.MATERIAL_METALLIC;
				out.valid = true;
			case "pbrMetallicRoughness/baseColorTexture/extensions/KHR_texture_transform/offset":
				out.path = AnimatedPath.MATERIAL_UV_OFFSET;
				out.is_base_color_uv = true;
				out.valid = true;
			case "pbrMetallicRoughness/baseColorTexture/extensions/KHR_texture_transform/scale":
				out.path = AnimatedPath.MATERIAL_UV_SCALE;
				out.is_base_color_uv = true;
				out.valid = true;
			case "pbrMetallicRoughness/baseColorTexture/extensions/KHR_texture_transform/rotation":
				out.path = AnimatedPath.MATERIAL_UV_ROTATION;
				out.is_base_color_uv = true;
				out.valid = true;
			case "emissiveTexture/extensions/KHR_texture_transform/offset":
			case "normalTexture/extensions/KHR_texture_transform/offset":
			case "occlusionTexture/extensions/KHR_texture_transform/offset":
			case "pbrMetallicRoughness/metallicRoughnessTexture/extensions/KHR_texture_transform/offset":
				out.path = AnimatedPath.MATERIAL_UV_OFFSET;
				out.valid = true;
			case "emissiveTexture/extensions/KHR_texture_transform/scale":
			case "normalTexture/extensions/KHR_texture_transform/scale":
			case "occlusionTexture/extensions/KHR_texture_transform/scale":
			case "pbrMetallicRoughness/metallicRoughnessTexture/extensions/KHR_texture_transform/scale":
				out.path = AnimatedPath.MATERIAL_UV_SCALE;
				out.valid = true;
			case "emissiveTexture/extensions/KHR_texture_transform/rotation":
			case "normalTexture/extensions/KHR_texture_transform/rotation":
			case "occlusionTexture/extensions/KHR_texture_transform/rotation":
			case "pbrMetallicRoughness/metallicRoughnessTexture/extensions/KHR_texture_transform/rotation":
				out.path = AnimatedPath.MATERIAL_UV_ROTATION;
				out.valid = true;
			default:
				break;
		}
	}
	return out;
}

fn gltf::AccessorType expected_accessor_type(uint stride) @local
{
	switch (stride)
	{
		case 1: return gltf::AccessorType.SCALAR;
		case 2: return gltf::AccessorType.VEC2;
		case 3: return gltf::AccessorType.VEC3;
		default: return gltf::AccessorType.VEC4;
	}
}

fn uint channel_stride(AnimatedPath path) @local
{
	switch (path)
	{
		case AnimatedPath.TRANSLATION:
		case AnimatedPath.SCALE:
		case AnimatedPath.MATERIAL_EMISSIVE:
			return 3;
		case AnimatedPath.ROTATION:
		case AnimatedPath.MATERIAL_BASE_COLOR:
			return 4;
		case AnimatedPath.MATERIAL_UV_OFFSET:
		case AnimatedPath.MATERIAL_UV_SCALE:
			return 2;
		case AnimatedPath.MATERIAL_UV_ROTATION:
		case AnimatedPath.MATERIAL_EMISSIVE_STRENGTH:
		case AnimatedPath.MATERIAL_ROUGHNESS:
		case AnimatedPath.MATERIAL_METALLIC:
			return 1;
		case AnimatedPath.WEIGHTS:
			return 0;
	}
}

<*
 One glTF animation's curves, copied into three.c3's own channels — the body of
 `ensure_clip`, and what a cutscene reads its one-off clips with.

 Channels three.c3 cannot apply, or whose accessors disagree with their own
 interpolation, are left out.

 @param [&inout] stream : "Its animation buffers already loaded"
 @param [&inout] out : "Appended to, and initialised by the caller"
 @require source_index < stream.gltf.animations.len() : "No such animation"
*>
fn void read_channels(gltf::GltfStream* stream, uint source_index, List{AnimationChannel}* out)
{
	gltf::Animation source = stream.gltf.animations[source_index];
	foreach (&channel : source.channels)
	{
		AnimatedPath path;
		uint target_index = channel.target.node;
		bool is_base_color_uv = false;
		switch (channel.target.path)
		{
			case gltf::AnimationProperty.TRANSLATION: path = AnimatedPath.TRANSLATION;
			case gltf::AnimationProperty.ROTATION: path = AnimatedPath.ROTATION;
			case gltf::AnimationProperty.SCALE: path = AnimatedPath.SCALE;
			case gltf::AnimationProperty.WEIGHTS: path = AnimatedPath.WEIGHTS;
			case gltf::AnimationProperty.POINTER:
				ResolvedPointer resolved = parse_animation_pointer(channel.target.pointer);
				if (!resolved.valid) continue;
				path = resolved.path;
				target_index = resolved.target;
				is_base_color_uv = resolved.is_base_color_uv;
			default: continue;
		}

		if (path.is_material() && target_index >= stream.gltf.materials.len()) continue;

		if (channel.sampler >= source.samplers.len()) continue;
		gltf::AnimationSampler sampler = source.samplers[channel.sampler];
		if (sampler.input >= stream.gltf.accessors.len()) continue;
		if (sampler.output >= stream.gltf.accessors.len()) continue;

		gltf::Accessor times  = stream.gltf.accessors[sampler.input];
		gltf::Accessor values = stream.gltf.accessors[sampler.output];
		if (times.count == 0 || values.count == 0) continue;

		// LINEAR and STEP store one value per key; CUBICSPLINE stores three.
		// A file whose counts disagree with its own interpolation is malformed,
		// and reading it would run off the end of the buffer.
		uint per_key = sampler.interpolation == gltf::Interpolation.CUBICSPLINE ? 3 : 1;

		// A transform or material channel's element *is* the value — SCALAR, VEC2,
		// VEC3 or VEC4 per key. A WEIGHTS channel's elements are scalars, one per
		// target per key, so its stride is inferred from `values.count`.
		bool weights_array = path == AnimatedPath.WEIGHTS;
		uint stride;
		if (weights_array)
		{
			if (values.type != gltf::AccessorType.SCALAR) continue;
			uint per_frame = (uint)times.count * per_key;
			if (per_frame == 0 || values.count % per_frame != 0) continue;
			stride = (uint)(values.count / per_frame);
			if (stride == 0) continue;
		}
		else
		{
			stride = channel_stride(path);
			if (values.type != expected_accessor_type(stride)) continue;
			if (values.count != times.count * per_key) continue;
		}

		// When a glTF clip animates the same UV property on several texture slots of
		// one material, deduplicate to a single channel (preferring baseColorTexture)
		// because three.c3 applies one UV transform per material.
		sz replace_slot = -1;
		if (path == AnimatedPath.MATERIAL_UV_OFFSET
			|| path == AnimatedPath.MATERIAL_UV_SCALE
			|| path == AnimatedPath.MATERIAL_UV_ROTATION)
		{
			bool skip_dup = false;
			foreach (i, &existing : *out)
			{
				if (existing.node != target_index || existing.path != path) continue;
				if (is_base_color_uv)
				{
					replace_slot = (sz)i;
				}
				else
				{
					skip_dup = true;
				}
				break;
			}
			if (skip_dup) continue;
		}

		AnimationChannel built = {
			.node = target_index,
			.path = path,
			.interp = sampler.interpolation,
			.stride = stride,
			.times = mem::new_array(float, times.count),
			.values = mem::new_array(float, (weights_array || stride == 1) ? (sz)values.count : (sz)values.count * stride),
		};

		for (sz k = 0; k < times.count; k++)
		{
			built.times[k] = stream.@cast_buffer(times, k, float);
		}
		if (weights_array || stride == 1)
		{
			for (sz k = 0; k < values.count; k++)
			{
				built.values[k] = stream.@cast_buffer(values, k, float);
			}
		}
		else if (stride == 2)
		{
			for (sz k = 0; k < values.count; k++)
			{
				Vec2 value = stream.@cast_buffer(values, k, Vec2);
				built.values[(usz)k * 2] = value[0];
				built.values[(usz)k * 2 + 1] = value[1];
			}
		}
		else if (stride == 4)
		{
			for (sz k = 0; k < values.count; k++)
			{
				Vec4 value = stream.@cast_buffer(values, k, Vec4);
				for (uint c = 0; c < 4; c++) built.values[(usz)k * 4 + c] = value[c];
			}
		}
		else
		{
			for (sz k = 0; k < values.count; k++)
			{
				Vec3 value = stream.@cast_buffer(values, k, Vec3);
				for (uint c = 0; c < 3; c++) built.values[(usz)k * 3 + c] = value[c];
			}
		}

		if (replace_slot >= 0)
		{
			if ((*out)[replace_slot].times.len > 0) free((*out)[replace_slot].times.ptr);
			if ((*out)[replace_slot].values.len > 0) free((*out)[replace_slot].values.ptr);
			(*out)[replace_slot] = built;
		}
		else
		{
			out.push(built);
		}
	}
}

<*
 Close the file an asset has been holding open since it was described, and give
 back the decode memo that went with it.

 The lifetime `game.md` G3/S3 calls the real work in the step. `Assets.load`
 parses the JSON and stops, so the document, its mmapped buffer and the memo have
 to survive until the last mesh in the file has been uploaded — which is a moment
 nobody can name in advance, so the answer is "until the asset goes".

 Idempotent, because `free_slot` runs on a recycled slot and `Assets.free` runs
 at teardown and an asset that has been through one must not have its file closed
 twice.
*>
fn void free_stream(Asset* asset) @local
{
	foreach (&clip : asset.clips) clip.free();
	asset.clips.free();
	asset.clips = { };

	if (asset.has_stream)
	{
		asset.stream.close();
		asset.has_stream = false;
	}
	asset.images.free();
}

<*
 A transform matrix back into the translation, rotation and scale a node holds.

 Column lengths are the scale, the columns divided by them are the rotation
 basis, and the last column is the translation — which is exact for anything
 built as T·R·S, and every glTF node matrix is supposed to be.

 A negative determinant means the matrix mirrors, which no combination of
 positive scales can express. The sign goes onto X, which is what Three.js's
 `Matrix4.decompose` does; putting it anywhere is arbitrary and putting it
 nowhere renders the mesh inside out.

 Module-visible rather than file-local because `scene/export.c3` needs the same
 answer for the same reason: a flattened export writes world transforms, and a
 glTF node states a TRS triple.
*>
fn void decompose(Matrix4f m, Vec3* position, Quaternionf* rotation, Vec3* scale)
{
	*position = translation_of(m);

	Vec3 axis_x = { m.m[0], m.m[1], m.m[2] };
	Vec3 axis_y = { m.m[4], m.m[5], m.m[6] };
	Vec3 axis_z = { m.m[8], m.m[9], m.m[10] };

	float sx  = axis_x.length();
	float sy  = axis_y.length();
	float sz_ = axis_z.length();

	Matrix3f linear = linear_part(m);
	if (linear.determinant() < 0) sx = -sx;

	*scale = { sx, sy, sz_ };

	// A zero-scaled axis has no direction to recover, and dividing by it would
	// put NaNs into the rotation — which propagate into the world matrix and
	// from there into every descendant. Identity is the honest answer: the node
	// is flat, and no rotation of nothing is distinguishable from another.
	if (math::abs(sx) < 1e-8f || math::abs(sy) < 1e-8f || math::abs(sz_) < 1e-8f)
	{
		*rotation = NO_ROTATION;
		return;
	}

	axis_x = axis_x * (1.0f / sx);
	axis_y = axis_y * (1.0f / sy);
	axis_z = axis_z * (1.0f / sz_);

	*rotation = quat_from_basis(axis_x, axis_y, axis_z);
}

<*
 An orthonormal basis as a quaternion, by Shepperd's method: pick the largest of
 the four possible denominators and divide by that one.

 Module-visible rather than file-local for `decompose`'s reason, one function up:
 `scene/export.c3` builds a basis of its own when it aims the camera and the
 light, and there is one right way to turn one into a quaternion.

 The naive form takes `w = sqrt(1 + trace) / 2` and divides by it, which is
 fine until the trace approaches -1 — a rotation near 180° — where the
 denominator goes to zero and the result is noise. Choosing among the four
 keeps the divisor above 0.5 for every possible input.
*>
fn Quaternionf quat_from_basis(Vec3 x, Vec3 y, Vec3 z)
{
	float trace = x[0] + y[1] + z[2];

	if (trace > 0)
	{
		float root = math::sqrt(trace + 1.0f) * 2.0f;
		return { (y[2] - z[1]) / root, (z[0] - x[2]) / root, (x[1] - y[0]) / root, root * 0.25f };
	}
	if (x[0] > y[1] && x[0] > z[2])
	{
		float root = math::sqrt(1.0f + x[0] - y[1] - z[2]) * 2.0f;
		return { root * 0.25f, (y[0] + x[1]) / root, (z[0] + x[2]) / root, (y[2] - z[1]) / root };
	}
	if (y[1] > z[2])
	{
		float root = math::sqrt(1.0f + y[1] - x[0] - z[2]) * 2.0f;
		return { (y[0] + x[1]) / root, root * 0.25f, (z[1] + y[2]) / root, (z[0] - x[2]) / root };
	}
	float root = math::sqrt(1.0f + z[2] - x[0] - y[1]) * 2.0f;
	return { (z[0] + x[2]) / root, (z[1] + y[2]) / root, root * 0.25f, (x[1] - y[0]) / root };
}

<*
 Reads a primitive's morph targets and uploads them as one buffer.

 glTF stores a target as *displacements* from the base mesh, one accessor per
 attribute per target, and this packs them target-major into
 `morph_targets * vertex_count` `MorphDelta`. Target-major because the shader's
 loop is over targets and the vertex is fixed, so each iteration reads one
 contiguous block.

 **A target with no POSITION accessor ends the read.** The specification requires
 one, a target without it displaces nothing, and carrying it as a hole would make
 the block index the shader computes disagree with the array — so the honest
 answer to a malformed file is fewer targets, not misaligned ones.

 NORMAL is optional and absent from plenty of files. It comes through as zeroes
 rather than as a flag: the sum is a displacement either way, and a branch per
 target per vertex would cost more than adding zero.

 The buffers behind the target accessors are paged in here. `load_mesh_buffers`
 walks `primitive.attributes` and morph accessors are not in it, so without this
 the read would be against a buffer nobody opened.
*>
fn void? read_morph_targets(Gpu* gpu, gltf::GltfStream* stream, gltf::Primitive primitive, GpuMesh* out) @local
{
	if (primitive.targets.len() == 0 || out.vertex_count == 0) return;

	uint count = 0;
	foreach (&target : primitive.targets)
	{
		sz? position = target.get("POSITION");
		if (catch position) break;
		if (position >= stream.gltf.accessors.len()) break;

		gltf::Accessor accessor = stream.gltf.accessors[position];
		gltf::BufferView view   = stream.gltf.bufferViews[accessor.view];
		if (catch stream.load_buffer(view.buffer)) break;

		sz? normal = target.get("NORMAL");
		if (try normal && normal < stream.gltf.accessors.len())
		{
			gltf::BufferView normal_view = stream.gltf.bufferViews[stream.gltf.accessors[normal].view];
			if (catch stream.load_buffer(normal_view.buffer)) break;
		}
		count++;
	}
	if (count == 0) return;

	usz total           = (usz)count * (usz)out.vertex_count;
	MorphDelta[] deltas = mem::new_array(MorphDelta, (sz)total);
	defer free(deltas);

	for (uint t = 0; t < count; t++)
	{
		gltf::AttributeMap target = primitive.targets[t];
		gltf::Accessor position   = stream.gltf.accessors[target.get("POSITION")!!];

		sz? normal_index = target.get("NORMAL");
		bool has_normal  = false;
		gltf::Accessor normal;
		if (try normal_index && normal_index < stream.gltf.accessors.len())
		{
			normal = stream.gltf.accessors[normal_index];
			has_normal = normal.count >= position.count;
		}

		usz base = (usz)t * (usz)out.vertex_count;
		for (uint i = 0; i < out.vertex_count; i++)
		{
			// A target accessor shorter than the mesh displaces the vertices it
			// covers and leaves the rest where they are, which is visible and local
			// rather than a read past the buffer.
			if (i >= position.count) break;
			deltas[base + i].position = stream.read_vec3(position, i);
			if (has_normal) deltas[base + i].normal = stream.read_vec3(normal, i);
		}
	}

	out.morph = gpu.upload_stream(deltas.ptr, MorphDelta::size * (sz)total)!;
	out.morph_targets = count;
	grow_bounds_by_morph(stream, primitive, count, out);
}

<*
 The mesh's box, opened up by as much as a morph target can move it.

 Read out of the target POSITION accessors' `min`/`max`, which glTF requires, so
 this costs no vertex pass. **The componentwise maximum over targets, not the
 sum**: a normalized morph set — the usual thing, a face where the expressions
 add up to one — never displaces a vertex further than its largest single target,
 and summing fifty of those would draw a box the size of the room and cull
 nothing. A script that drives many targets to 1 at once can still push a vertex
 outside this, and the cost of that is a character clipped at the edge of the
 screen rather than anything worse.
*>
fn void grow_bounds_by_morph(gltf::GltfStream* stream, gltf::Primitive primitive, uint count, GpuMesh* out) @local
{
	Vec3 reach = { 0, 0, 0 };

	for (uint t = 0; t < count; t++)
	{
		gltf::Accessor position = stream.gltf.accessors[primitive.targets[t].get("POSITION")!!];
		if (position.min.len < 3 || position.max.len < 3) continue;

		for (uint axis = 0; axis < 3; axis++)
		{
			float low  = math::abs(position.dequantize_component((float)position.min[axis]));
			float high = math::abs(position.dequantize_component((float)position.max[axis]));
			float most = low > high ? low : high;
			if (most > reach[axis]) reach[axis] = most;
		}
	}

	out.bounds.min = out.bounds.min - reach;
	out.bounds.max = out.bounds.max + reach;
}

<*
 Read one primitive's streams into tightly packed arrays and upload them.

 The `@each_*` macros are used rather than a memcpy of the accessor's range
 because a glTF buffer view may be strided — interleaved attributes are legal
 and common — and `@cast_buffer` is what knows the stride. What lands on the
 GPU is always tightly packed, which is what the shader's scalar-layout
 `float3*` reads expect.
*>
fn GpuMesh? Assets.upload_primitive(
	&self,
	Gpu* gpu,
	gltf::GltfStream* stream,
	AssetImages* images,
	gltf::Mesh mesh,
	gltf::Primitive primitive
)
{
	GpuMesh out = { .texture = -1, .base_color = { 1, 1, 1, 1 } };

	// A primitive that fails halfway has already put buffers on the device, and
	// nothing else knows about them yet — the mesh is only handed to `meshes`
	// on the way out. Without this the failure is a leak that surfaces as
	// "child objects not destroyed" when the device goes away, several layers
	// from the cause.
	defer catch
	{
		self.release_texture(gpu, out.texture);
		out.release_layers(self, gpu);
		out.release_material(self, gpu);
		out.free_buffers(gpu);
	};

	GeometryBuilder geometry;
	geometry.init();
	defer geometry.free();
	if (!read_primitive_streams(stream, primitive, &geometry)) return out;
	List{Vec3}* positions = &geometry.positions;
	List{Vec2}* uvs = &geometry.uvs;
	List{uint}* indices = &geometry.indices;

	out.name = mesh.name.len > 0 ? mesh.name.copy(mem) : "";
	gltf::Aabb box = stream.gltf.primitive_aabb(primitive);
	out.bounds = { .min = box.min, .max = box.max };
	out.upload_streams(gpu, &geometry)!;
	out.uv_v_down = true;

	read_morph_targets(gpu, stream, primitive, &out)!;

	out.build_bvh(positions.array_view(), indices.array_view());
	// Beside the tree for its reason: the uvs, the positions and the indices are
	// all in hand exactly here and nowhere later. `GpuMesh.lightmap_eligible` is
	// what it leaves behind.
	if (out.has_uvs) out.measure_lightmap(uvs.array_view(), positions.array_view(), indices.array_view());
	if (!out.lightmap_eligible)
	{
		List{Vec2} generated;
		generated.init(mem, positions.len());
		defer generated.free();
		for (uint axis = 0; axis < 3 && !out.lightmap_eligible; axis++)
		{
			generated.clear();
			if (generate_projected_lightmap(positions.array_view(), indices.array_view(), axis, &generated))
			{
				out.measure_lightmap(generated.array_view(), positions.array_view(), indices.array_view());
				if (out.lightmap_eligible)
				{
					out.lightmap_uvs = gpu.upload_stream(generated.entries, Vec2::size * generated.len())!;
					out.lightmap_generated = true;
				}
			}
		}
	}

	// The material, if the primitive names one.
	sz? material_index = primitive.attributes.get("material");
	if (try material_index)
	{
		if (material_index < stream.gltf.materials.len())
		{
			gltf::Material material = stream.gltf.materials[material_index];
			// Straight across, no transfer function: glTF defines
			// `baseColorFactor` linear and the shaders use `base_color` linear.
			// The one colour in this project that is *not* in a script's units.
			out.base_color = {
				material.baseColorFactor[0],
				material.baseColorFactor[1],
				material.baseColorFactor[2],
				material.baseColorFactor[3],
			};
			// **Not gated on uvs and not gated on the stack having layers in it**,
			// unlike the resolve below. The question this answers is what the paint
			// on the mesh *means*, and the file answered it by masking layers with
			// the attribute; a stack whose layers are all gone still had them when
			// the artist painted, and drawing that mesh's mask as a tint is the
			// rainbow `FLAG_COLORS_ARE_MASK` exists to stop.
			bool any_layer_color0 = false;
			bool any_layer_color1 = false;
			if (material.layers_ext.present)
			{
				foreach (l : material.layers_ext.layers)
				{
					if (l.mask.source != gltf::LayerMaskSource.VERTEX_COLOR) continue;
					if (l.mask.attribute == "COLOR_1") { any_layer_color1 = true; }
					else { any_layer_color0 = true; }
				}
			}
			out.colors_are_mask = material.layers_ext.present && (!(out.has_mask_colors || any_layer_color1) || any_layer_color0);
			if (out.has_uvs)
			{
				out.texture = self.load_material_texture(gpu, stream, images, material.baseColorTexture)!;
				// **Gated on uvs for the same reason the base colour map is.** Every
				// image in a stack is sampled by uv, so a mesh without them would
				// hold references to pictures nothing can read.
				self.load_material_layers(gpu, stream, images, material, mesh.name, &out.layers)!;
			}
			// **Not gated on uvs**, unlike the maps: the factors and the alpha mode
			// are numbers, and a mesh with no uvs still has an alpha mode. The
			// images inside it are, and `load_material_maps` is where that happens.
			self.load_material_record(gpu, stream, images, material, out.has_uvs, mesh.name, &out.material)!;
		}
	}

	return out;
}

<*
 Build the picking tree, and keep the geometry it points at.

 `collision::TriBVH` stores raw pointers to the vertex and triangle arrays
 rather than copying them, so these two allocations are part of the tree and are
 freed with it. That is the memory cost named in the header: roughly 24 bytes per
 vertex-and-triangle pair, resident for as long as the asset is loaded.

 A degenerate primitive — fewer than three indices — gets no tree rather than a
 tree of nothing, because `create_tri_bvh` requires a positive triangle
 count.
*>
fn void GpuMesh.build_bvh(&self, Vec3[] positions, uint[] indices)
{
	usz triangle_count = indices.len / 3;
	if (triangle_count == 0 || positions.len == 0) return;

	self.hull_positions = mem::new_array(Vec3, (sz)positions.len);
	self.hull_positions[..] = positions[..];

	self.hull_triangles = mem::new_array(collision::Triangle, (sz)triangle_count);
	for (usz i = 0; i < triangle_count; i++)
	{
		self.hull_triangles[i] = { indices[i * 3], indices[i * 3 + 1], indices[i * 3 + 2] };
	}

	self.bvh = collision::create_tri_bvh(self.hull_positions.ptr, self.hull_triangles.ptr, (sz)triangle_count);
}

// Over this the uvs overlap themselves and a light map baked into them would put
// two pieces of surface in one texel. 1.0 is a perfect layout; the slack is for
// the rasterised union being a texel generous at every island edge.
const float LIGHTMAP_MAX_MULTIPLICITY = 1.05f;
// Outside [0, 1] the layout tiles, which is the same collision seen from the
// other side. The slack is a float32 uv that was authored at exactly 1.
const float LIGHTMAP_UV_SLACK = 0.002f;

<*
 Make a second coordinate set from an axis projection.

 This deliberately does not attempt a general unwrap. Height-field terrain and
 simple walls project without seams; a box, foliage or folded mesh overlaps and
 is refused by `measure_lightmap`. Trying all three axes lets that overlap test,
 rather than a guessed scene orientation, decide. One scale on both axes keeps
 projected area useful for choosing a tile size.
*>
fn bool generate_projected_lightmap(Vec3[] positions, uint[] indices, uint drop, List{Vec2}* out) @local
{
	usz triangles = indices.len / 3;
	if (triangles == 0 || positions.len == 0) return false;
	for (usz t = 0; t < triangles; t++)
	{
		uint ia = indices[t * 3];
		uint ib = indices[t * 3 + 1];
		uint ic = indices[t * 3 + 2];
		if (ia >= positions.len || ib >= positions.len || ic >= positions.len) return false;
	}
	Vec2 uv_low = { float::max, float::max };
	Vec2 uv_high = { -float::max, -float::max };
	foreach (p : positions)
	{
		Vec2 uv = drop == 0 ? (Vec2){ p.y, p.z } : (drop == 1 ? (Vec2){ p.x, p.z } : (Vec2){ p.x, p.y });
		uv_low = math::min(uv_low, uv);
		uv_high = math::max(uv_high, uv);
	}
	float span = math::max(uv_high.x - uv_low.x, uv_high.y - uv_low.y);
	if (span <= 1e-8f) return false;
	foreach (p : positions)
	{
		Vec2 uv = drop == 0 ? (Vec2){ p.y, p.z } : (drop == 1 ? (Vec2){ p.x, p.z } : (Vec2){ p.x, p.y });
		out.push((uv - uv_low) / span);
	}
	return out.len() == positions.len;
}

<*
 Measures whether this mesh's uvs could hold a light map, and how much surface
 they carry.

 The overlap test is a rasterised union: the triangles are drawn into a grid over
 the uv bounding box at about sixteen cells a triangle, and the covered cells are
 the area the layout really occupies. Summed triangle area over that is how many
 times the layout uses each piece of itself — 1 for an unwrap, 2 for a mirrored
 half, and a large number for a ground whose uv is a repeating tile.

 A grid rather than an exact overlap test because exact is a polygon
 intersection per pair, and this has to run over every mesh of a file at load.
 The grid is sized by the mesh's own triangle count, so the whole of a 800 000
 triangle scene costs about thirteen million cells rather than one big image per
 mesh.
*>
fn void GpuMesh.measure_lightmap(&self, Vec2[] uvs, Vec3[] positions, uint[] indices)
{
	self.lightmap_eligible = false;
	self.lightmap_uv_area = 0;
	self.lightmap_local_area = 0;
	usz triangles = indices.len / 3;
	if (triangles == 0 || uvs.len != positions.len || uvs.len == 0) return;

	float min_u = uvs[0].x;
	float max_u = uvs[0].x;
	float min_v = uvs[0].y;
	float max_v = uvs[0].y;
	foreach (uv : uvs)
	{
		if (uv.x < min_u) min_u = uv.x;
		if (uv.x > max_u) max_u = uv.x;
		if (uv.y < min_v) min_v = uv.y;
		if (uv.y > max_v) max_v = uv.y;
	}
	bool tiled = min_u < -LIGHTMAP_UV_SLACK || max_u > 1 + LIGHTMAP_UV_SLACK
		|| min_v < -LIGHTMAP_UV_SLACK || max_v > 1 + LIGHTMAP_UV_SLACK;

	double uv_area = 0;
	double local_area = 0;
	for (usz t = 0; t < triangles; t++)
	{
		uint ia = indices[t * 3];
		uint ib = indices[t * 3 + 1];
		uint ic = indices[t * 3 + 2];
		if (ia >= uvs.len || ib >= uvs.len || ic >= uvs.len) return;
		Vec2 a = uvs[ia];
		Vec2 b = uvs[ib];
		Vec2 c = uvs[ic];
		uv_area += (double)math::abs((b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y)) * 0.5;
		Vec3 pa = positions[ia];
		Vec3 pb = positions[ib];
		Vec3 pc = positions[ic];
		local_area += (double)(pb - pa).cross(pc - pa).length() * 0.5;
	}
	self.lightmap_uv_area = (float)uv_area;
	self.lightmap_local_area = (float)local_area;
	if (tiled || uv_area <= 0) return;

	float span_u = math::max(max_u - min_u, 1e-9f);
	float span_v = math::max(max_v - min_v, 1e-9f);
	uint resolution = (uint)math::sqrt((double)triangles * 16.0);
	if (resolution < 128) resolution = 128;
	if (resolution > 2048) resolution = 2048;

	char[] covered = mem::new_array(char, (sz)resolution * (sz)resolution);
	defer mem::free(covered);

	float scale_x = (float)resolution / span_u;
	float scale_y = (float)resolution / span_v;
	for (usz t = 0; t < triangles; t++)
	{
		Vec2 a = uvs[indices[t * 3]];
		Vec2 b = uvs[indices[t * 3 + 1]];
		Vec2 c = uvs[indices[t * 3 + 2]];
		float ax = (a.x - min_u) * scale_x;
		float ay = (a.y - min_v) * scale_y;
		float bx = (b.x - min_u) * scale_x;
		float by = (b.y - min_v) * scale_y;
		float cx = (c.x - min_u) * scale_x;
		float cy = (c.y - min_v) * scale_y;
		float det = (by - ay) * (cx - ax) - (bx - ax) * (cy - ay);
		if (math::abs(det) < 1e-12f) continue;
		int x0 = (int)math::floor(math::min(ax, math::min(bx, cx)));
		int x1 = (int)math::ceil(math::max(ax, math::max(bx, cx)));
		int y0 = (int)math::floor(math::min(ay, math::min(by, cy)));
		int y1 = (int)math::ceil(math::max(ay, math::max(by, cy)));
		if (x0 < 0) x0 = 0;
		if (y0 < 0) y0 = 0;
		if (x1 > (int)resolution) x1 = (int)resolution;
		if (y1 > (int)resolution) y1 = (int)resolution;
		for (int y = y0; y < y1; y++)
		{
			for (int x = x0; x < x1; x++)
			{
				float px = (float)x + 0.5f;
				float py = (float)y + 0.5f;
				float w0 = ((by - ay) * (px - ax) - (bx - ax) * (py - ay)) / det;
				float w1 = ((cy - ay) * (px - ax) - (cx - ax) * (py - ay)) / -det;
				if (w0 < 0 || w1 < 0 || w0 + w1 > 1) continue;
				covered[(sz)y * (sz)resolution + (sz)x] = 1;
			}
		}
	}

	sz cells = 0;
	foreach (cell : covered) if (cell != 0) cells++;
	if (cells == 0) return;

	double cell_area = ((double)span_u / resolution) * ((double)span_v / resolution);
	double union_area = (double)cells * cell_area;
	self.lightmap_eligible = uv_area / union_area <= (double)LIGHTMAP_MAX_MULTIPLICITY;
}

<*
 One primitive's vertex streams and indices, read at whatever width the file
 stored them and widened to what the shader reads.

 Only JOINTS_0/WEIGHTS_0: a second set is 8 influences a vertex, and nothing here
 blends more than four. `@each_joint` already folds the ubyte and ushort
 encodings into one; the weights and colours go through readers of their own.

 A primitive with no index accessor is a plain vertex list, and gets the trivial
 index list rather than a second draw path.

 @return `False for a primitive with no positions.`
*>
fn bool read_primitive_streams(gltf::GltfStream* stream, gltf::Primitive primitive, GeometryBuilder* out)
{
	stream.@each_position(primitive ; Vec3 position, sz i)
	{
		out.positions.push(position);
	};
	if (out.positions.len() == 0) return false;

	stream.@each_normal(primitive ; Vec3 normal, sz i)
	{
		out.normals.push(normal);
	};
	stream.@each_texcoord(primitive, 0 ; Vec2 uv, sz i)
	{
		out.uvs.push(uv);
	};
	read_color_attribute(stream, primitive, "COLOR_0", &out.colors);
	read_color_attribute(stream, primitive, "COLOR_1", &out.mask_colors);
	read_tangents(stream, primitive, &out.tangents);
	stream.@each_joint(primitive, 0 ; ushort[<4>] j, sz i)
	{
		out.joints.push({ (uint)j[0], (uint)j[1], (uint)j[2], (uint)j[3] });
	};
	read_weights(stream, primitive, &out.weights);
	normalize_weights(&out.weights);
	if (out.joints.len() == out.weights.len() && out.joints.len() > 0)
	{
		sort_influences(out.joints.array_view(), out.weights.array_view());
	}

	read_indices(stream, primitive, &out.indices);
	if (out.indices.len() == 0)
	{
		for (uint i = 0; i < out.positions.len(); i++) out.indices.push(i);
	}
	return true;
}

<*
 TANGENT, widened to float4 whatever the file stored it at.

 Float is the core encoding. A file written with `KHR_mesh_quantization` stores
 the same vector as normalized signed bytes or shorts, and `@cast_buffer` would
 read those as the bytes of a float; so the width is read off the accessor and
 the integers are scaled back to [-1, 1] by glTF's own rule (`max(c / 127, -1)`
 and `max(c / 32767, -1)`).

 An accessor that is not VEC4 is skipped: xyz with no handedness cannot say which
 way the bitangent points, and a half-right frame is worse than the derivative one
 that stands in for an absent stream. The list is left empty, which is how
 `upload_streams` knows there are none — a stream shorter than the mesh is absent.
*>
fn void read_tangents(gltf::GltfStream* stream, gltf::Primitive primitive, List{Vec4}* out)
{
	sz? attr = primitive.attributes.get("TANGENT");
	if (catch attr) return;
	if (attr < 0 || attr >= stream.gltf.accessors.len()) return;

	gltf::Accessor accessor = stream.gltf.accessors[attr];
	if (accessor.type != gltf::AccessorType.VEC4) return;

	switch (accessor.data_type)
	{
		case gltf::DataType.ICHAR:
			for (sz i = 0; i < accessor.count; i++)
			{
				ichar[<4>] c = stream.@cast_buffer(accessor, i, ichar[<4>]);
				out.push({
					math::max(c[0] / 127.0f, -1.0f), math::max(c[1] / 127.0f, -1.0f),
					math::max(c[2] / 127.0f, -1.0f), math::max(c[3] / 127.0f, -1.0f),
				});
			}
		case gltf::DataType.SHORT:
			for (sz i = 0; i < accessor.count; i++)
			{
				short[<4>] c = stream.@cast_buffer(accessor, i, short[<4>]);
				out.push({
					math::max(c[0] / 32767.0f, -1.0f), math::max(c[1] / 32767.0f, -1.0f),
					math::max(c[2] / 32767.0f, -1.0f), math::max(c[3] / 32767.0f, -1.0f),
				});
			}
		case gltf::DataType.FLOAT:
			for (sz i = 0; i < accessor.count; i++) out.push(stream.@cast_buffer(accessor, i, Vec4));
		default:
			return;
	}
}

<*
 Indices, read at whatever width the file stored them and widened to uint.
*>
fn void read_indices(gltf::GltfStream* stream, gltf::Primitive primitive, List{uint}* out)
{
	sz? attr = primitive.attributes.get("indices");
	if (catch attr) return;
	if (attr < 0 || attr >= stream.gltf.accessors.len()) return;

	gltf::Accessor accessor = stream.gltf.accessors[attr];
	switch (accessor.data_type)
	{
		case gltf::DataType.CHAR:
			for (sz i = 0; i < accessor.count; i++) out.push((uint)stream.@cast_buffer(accessor, i, char));
		case gltf::DataType.USHORT:
			for (sz i = 0; i < accessor.count; i++) out.push((uint)stream.@cast_buffer(accessor, i, ushort));
		case gltf::DataType.SHORT:
			for (sz i = 0; i < accessor.count; i++) out.push((uint)stream.@cast_buffer(accessor, i, short));
		default:
			for (sz i = 0; i < accessor.count; i++) out.push(stream.@cast_buffer(accessor, i, uint));
	}
}

<*
 Read a primitive's WEIGHTS_0 into four floats a vertex.
*>
fn void read_weights(gltf::GltfStream* stream, gltf::Primitive primitive, List{Vec4}* out)
{
	sz? attr = primitive.attributes.get("WEIGHTS_0");
	if (catch attr) return;
	if (attr < 0 || attr >= stream.gltf.accessors.len()) return;

	gltf::Accessor accessor = stream.gltf.accessors[attr];
	switch (accessor.data_type)
	{
		case gltf::DataType.CHAR:
			for (sz i = 0; i < accessor.count; i++)
			{
				char[<4>] w = stream.@cast_buffer(accessor, i, char[<4>]);
				out.push({ w[0] / 255.0f, w[1] / 255.0f, w[2] / 255.0f, w[3] / 255.0f });
			}
		case gltf::DataType.USHORT:
			for (sz i = 0; i < accessor.count; i++)
			{
				ushort[<4>] w = stream.@cast_buffer(accessor, i, ushort[<4>]);
				out.push({ w[0] / 65535.0f, w[1] / 65535.0f, w[2] / 65535.0f, w[3] / 65535.0f });
			}
		default:
			for (sz i = 0; i < accessor.count; i++) out.push(stream.@cast_buffer(accessor, i, Vec4));
	}
}

<*
 Make each vertex's four weights sum to one, in place.

 **Not defensive and not optional.** glTF blends by weight without normalising, so
 a vertex whose weights sum to 0.8 lands at 80% of the way from the origin to
 where it belongs — the mesh deflates toward the origin wherever the sum is short,
 which reads as a torn or shrunken character rather than as a data problem.
 `gltf.c3l`'s own `sparsify_weights` argues the same point from the writing side.

 A vertex with no weight at all is pinned to its first joint, for that reason
 exactly: all-zero weights collapse it to the origin, and a vertex riding one bone
 is wrong in a way that is visible and fixable where a vertex at the origin looks
 like broken geometry.
*>
fn void normalize_weights(List{Vec4}* weights)
{
	foreach (&w : *weights)
	{
		float sum = w.x + w.y + w.z + w.w;
		if (sum > 1e-6f)
		{
			float inv = 1.0f / sum;
			*w = { w.x * inv, w.y * inv, w.z * inv, w.w * inv };
		}
		else
		{
			*w = { 1, 0, 0, 0 };
		}
	}
}

<*
 Sorts each vertex's four `(joint, weight)` influences descending by weight
 (`w.x >= w.y >= w.z >= w.w`) in place.

 Guarantees `joints.x` is the dominant influence for dual-quaternion pivoting
 and lets skinning shaders exit early on the first zero weight.

 @param [inout] joints : "Per-vertex joint indices, four per vertex"
 @param [inout] weights : "Per-vertex joint weights, four per vertex"
 @require joints.len == weights.len : "Joint and weight stream lengths must match"
*>
fn void sort_influences(uint[4][] joints, Vec4[] weights)
{
	foreach (i, w : weights)
	{
		uint[4] j = joints[i];
		// 4-element sorting network (5 compare-swaps), preserving order on ties.
		if (w[0] < w[1]) { float tw = w[0]; w[0] = w[1]; w[1] = tw; uint tj = j[0]; j[0] = j[1]; j[1] = tj; }
		if (w[2] < w[3]) { float tw = w[2]; w[2] = w[3]; w[3] = tw; uint tj = j[2]; j[2] = j[3]; j[3] = tj; }
		if (w[0] < w[2]) { float tw = w[0]; w[0] = w[2]; w[2] = tw; uint tj = j[0]; j[0] = j[2]; j[2] = tj; }
		if (w[1] < w[3]) { float tw = w[1]; w[1] = w[3]; w[3] = tw; uint tj = j[1]; j[1] = j[3]; j[3] = tj; }
		if (w[1] < w[2]) { float tw = w[1]; w[1] = w[2]; w[2] = tw; uint tj = j[1]; j[1] = j[2]; j[2] = tj; }
		weights[i] = w;
		joints[i] = j;
	}
}

<*
 COLOR_0, read at whatever width and shape the file stored it in.

 **Local rather than `GltfStream.@each_color`, for `read_indices`'s reason one
 attribute along.** That macro casts every element to `Vec4`, which is right for
 the one spelling glTF calls optional and wrong for the two it calls normal: a
 colour attribute may be `VEC3` or `VEC4`, and its components may be float,
 unsigned byte or unsigned short. Blender's exporter writes unsigned short, and
 read as four floats that is sixteen bytes taken from a record that holds eight —
 garbage colours for the first half of the mesh and a read past the end of the
 view for the second.

 So the accessor's own type decides, and everything is widened to a float4 on the
 way to the GPU: one stream type to bind, exactly as indices are widened to uint.
 An integer component is normalized on the way — 255 becomes 1.0 — which the
 specification requires of colour attributes and which is what makes the shader's
 `s.vertex_color` mean the same thing whatever the exporter chose. A `VEC3`
 accessor gets an opaque alpha, per the specification's own default.

 Set 0 only. glTF allows COLOR_1 and beyond and nothing here can name one: the
 extension's `LayerMask.attribute` defaults to COLOR_0, a material body reads one
 `s.vertex_color`, and a second stream would be another `DrawRecord` field and
 another flag bit for something no API here asks for.
*>
fn void read_colors(gltf::GltfStream* stream, gltf::Primitive primitive, List{Vec4}* out)
{
	read_color_attribute(stream, primitive, "COLOR_0", out);
}

fn void read_color_attribute(gltf::GltfStream* stream, gltf::Primitive primitive, String attr_name, List{Vec4}* out)
{
	sz? attr = primitive.attributes.get(attr_name);
	if (catch attr) return;
	if (attr < 0 || attr >= stream.gltf.accessors.len()) return;

	gltf::Accessor accessor = stream.gltf.accessors[attr];
	bool three              = accessor.type == gltf::AccessorType.VEC3;

	switch (accessor.data_type)
	{
		case gltf::DataType.CHAR:
			if (three)
			{
				for (sz i = 0; i < accessor.count; i++)
				{
					char[<3>] c = stream.@cast_buffer(accessor, i, char[<3>]);
					out.push({ c[0] / 255.0f, c[1] / 255.0f, c[2] / 255.0f, 1 });
				}
			}
			else
			{
				for (sz i = 0; i < accessor.count; i++)
				{
					char[<4>] c = stream.@cast_buffer(accessor, i, char[<4>]);
					out.push({ c[0] / 255.0f, c[1] / 255.0f, c[2] / 255.0f, c[3] / 255.0f });
				}
			}
		case gltf::DataType.USHORT:
			if (three)
			{
				for (sz i = 0; i < accessor.count; i++)
				{
					ushort[<3>] c = stream.@cast_buffer(accessor, i, ushort[<3>]);
					out.push({ c[0] / 65535.0f, c[1] / 65535.0f, c[2] / 65535.0f, 1 });
				}
			}
			else
			{
				for (sz i = 0; i < accessor.count; i++)
				{
					ushort[<4>] c = stream.@cast_buffer(accessor, i, ushort[<4>]);
					out.push({ c[0] / 65535.0f, c[1] / 65535.0f, c[2] / 65535.0f, c[3] / 65535.0f });
				}
			}
		default:
			if (three)
			{
				for (sz i = 0; i < accessor.count; i++)
				{
					Vec3 c = stream.@cast_buffer(accessor, i, Vec3);
					out.push({ c.x, c.y, c.z, 1 });
				}
			}
			else
			{
				for (sz i = 0; i < accessor.count; i++) out.push(stream.@cast_buffer(accessor, i, Vec4));
			}
	}
}

<*
 Resolve a material's base colour texture to a slot in `Assets.textures`.

 Two caches stand between a material and the decoder, in this order, and they
 answer different questions:

 - **The memo** (`ImageMemo`), keyed on this file's own image index. A material
 named by four primitives asks four times; the file's bytes are decoded once.
 - **The content hash**, keyed on the decoded pixels. Two *different* images,
 here or in a file loaded an hour ago, that hold the same picture.

 The order matters and only one way round is free: the memo costs a walk of a
 list one entry long per image in the file, and skips everything. The hash costs
 a decode, a `to_rgba` and a pass over the bytes before it can say anything at
 all — which is why it was doing all of that once per primitive until the memo
 went in front of it.

 ## It takes a `TextureInfo` rather than a `Material`

 It used to take the whole material and reach into `baseColorTexture` itself,
 which was exact while the base colour map was the only image this renderer read.
 A layer stack reads several — an albedo per layer, a packed mask, a normal map —
 and each of them is the same walk from a `textureInfo` to a slot, differing only
 in *which* info and in what colourspace it wants.

 So the info and the space are parameters. Passing the material and a "which
 field" selector was the other option and is the worse one: the selector would be
 a second vocabulary for something `TextureInfo` already names, and the caller
 that passed the wrong one would silently upload the wrong picture.

 @param info : `The glTF textureInfo to resolve. A source of -1 answers -1.`
 @param space : `SRGB for a colour map, LINEAR for one whose channels are numbers — a mask, a normal map.`
 @return `An index into Assets.textures, or -1 when there is no usable texture there.`
*>
fn int? Assets.load_material_texture(
	&self,
	Gpu* gpu,
	gltf::GltfStream* stream,
	AssetImages* images,
	gltf::TextureInfo info,
	ColorSpace space = ColorSpace.SRGB
)
{
	int texture_index = info.source;
	if (texture_index < 0) return -1;
	if (texture_index >= stream.gltf.textures.len()) return -1;

	int image_index = stream.gltf.textures[texture_index].source;
	if (image_index < 0 || image_index >= stream.gltf.images.len()) return -1;

	foreach (memo : images.memo)
	{
		if (memo.image != image_index || memo.space != space) continue;
		// The retain the decode path would have done, either by pushing a fresh
		// slot at one reference or by incrementing on a hash hit. Every
		// `GpuMesh` naming this texture has to count, or the first mesh to
		// unload takes the image out from under its neighbours.
		self.retain_texture(memo.texture);
		return memo.texture;
	}

	int resolved = self.decode_material_texture(gpu, stream, images, image_index, space)!;
	images.memo.push({ .image = image_index, .space = space, .texture = resolved });
	return resolved;
}

<*
 One `KHR_texture_transform`, as this renderer can put it on a uv.

 `rotation` and `mixed` are carried only as far as `warn_uv_transform` — neither
 has a slot on the far side, and a field the renderer stores and never evaluates
 is what `GpuLayer`'s header says is worse than an absence.
*>
struct UvTransform @local
{
	float[2] scale;
	float[2] offset;
	float rotation;
	// Two maps of one material, or of one layer, disagreed about their transform.
	bool mixed;
	// A map named an image and so had a transform to state, even if what it stated
	// was the identity. False means the file said nothing here, which is not the
	// same answer once a layer's transform is measured against its base's.
	bool stated;
}

<*
 The transform a set of maps is drawn at, and whether they agreed on it.

 **There is one uv per material here and one per layer**, and glTF puts a
 transform on every `textureInfo` separately — so the maps have to agree and this
 is where that is decided. The base colour map's is the answer, because it is the
 one map every material has; the rest are read only to notice that they differed.
 An exporter writes the Mapping node once per layer, so agreeing is what a file
 actually does.

 A slot naming no image states nothing. glTF's default is scale 1 offset 0, so an
 absent map would otherwise outvote the one map a material has.

 A scale of zero is read as no transform at all, for `Material.uv_transform`'s
 reason: it collapses the whole surface onto one texel, which is never what
 anybody meant and is exactly what an unset field looks like.
*>
fn UvTransform texture_transform(gltf::TextureInfo[] maps) @local
{
	UvTransform out = { .scale = { 1, 1 }, .offset = { 0, 0 } };
	bool found = false;
	foreach (map : maps)
	{
		if (map.source < 0) continue;
		if (map.scale.x == 0 || map.scale.y == 0) continue;
		if (!found)
		{
			found = true;
			out.stated = true;
			out.scale = { map.scale.x, map.scale.y };
			out.offset = { map.offset.x, map.offset.y };
			out.rotation = map.rotation;
			continue;
		}
		if (map.scale.x != out.scale[0] || map.scale.y != out.scale[1]) out.mixed = true;
		if (map.offset.x != out.offset[0] || map.offset.y != out.offset[1]) out.mixed = true;
		if (map.rotation != out.rotation) out.mixed = true;
	}
	return out;
}

// The core material's five maps plus the stack's base height map, which is the
// sixth: the extension puts it there because core glTF has nowhere for one, and
// it is sampled at the same uv as the other five.
fn UvTransform material_uv_transform(gltf::Material material) @local
{
	gltf::TextureInfo[6] maps;
	usz count = 0;
	maps[count++] = material.baseColorTexture;
	maps[count++] = material.normalTexture;
	maps[count++] = material.metallicRoughnessTexture;
	maps[count++] = material.occlusionTexture;
	maps[count++] = material.emissiveTexture;
	if (material.layers_ext.present) maps[count++] = material.layers_ext.heightTexture;
	return texture_transform(maps[0:count]);
}

// One layer's six. The mask is in here with the rest even though it is sampled at
// `s.mesh_uv` rather than at the layer's own uv — a mask that disagrees with the
// maps beside it is still a file saying two things, and the JS side is where the
// mask's uv is decided.
fn UvTransform layer_uv_transform(gltf::MaterialLayer layer) @local
{
	gltf::TextureInfo[6] maps = {
		layer.baseColorTexture,
		layer.normalTexture,
		layer.metallicRoughnessTexture,
		layer.emissiveTexture,
		layer.heightTexture,
		layer.mask.texture,
	};
	return texture_transform(maps[..]);
}

<*
 A layer's transform expressed as the step from the base material's.

 **The base's transform is already on the uv a layer starts from.** It crosses as
 `material.repeat` and `material.offset`, and the fragment stage applies those
 before the generated body runs (`shaders/material.shady`), so `layers.js` builds
 a layer's uv as `s.uv * uvScale + uvOffset` over a uv that is already
 `mesh_uv * base.scale + base.offset`. Handing a layer the file's own numbers
 there would tile it by the base's scale a second time — a ground whose base
 tiles at 3 and whose gravel says 7 would draw its gravel at 21.

 So what a layer needs is the difference, and it is the one that makes the two
 compositions equal: `scale / base.scale`, and the offset that lands on the same
 texel. A stack whose layers all match its base then states nothing, which is
 the same answer as before this existed.
*>
fn UvTransform relative_uv(UvTransform layer, UvTransform base) @local
{
	UvTransform out = layer;
	for (usz i = 0; i < 2; i++)
	{
		out.scale[i] = layer.scale[i] / base.scale[i];
		out.offset[i] = layer.offset[i] - base.offset[i] * out.scale[i];
	}
	out.rotation = layer.rotation - base.rotation;
	return out;
}

<*
 What the file asked for and this renderer will not draw, said once, by name.

 Both are silent failures otherwise. A rotation drops and the surface draws at
 the right size and the wrong angle; maps that disagree draw at the base colour
 map's size and light at somebody else's. Neither looks like a load error, and
 both are fixed in the file — which names the mesh and names the layer.
*>
fn void warn_uv_transform(UvTransform uv, String mesh, String layer) @local
{
	if (!uv.mixed && uv.rotation == 0) return;

	@pool()
	{
		String where = layer.len > 0
			? string::tformat(`"%s", layer "%s"`, mesh, layer)
			: string::tformat(`"%s"`, mesh);
		if (uv.mixed)
		{
			io::printfn(
				"three: %s gives its maps more than one KHR_texture_transform, and there is one uv "
					"per material here — they all draw at the base colour map's",
				where
			);
		}
		if (uv.rotation != 0)
		{
			io::printfn(
				"three: %s asks for a KHR_texture_transform rotation, which nothing here draws — "
					"its maps are scaled and offset but not turned",
				where
			);
		}
	};
}

<*
 Resolve a material's `CUSTOM_materials_layers` stack to texture slots.

 Does nothing at all — not even an allocation — for a material without the
 extension, which is every material in every file that was not authored for it.
 `gltf.c3l` has already parsed the JSON by the time this runs; what is left is the
 half it cannot do, which is turning texture indices into uploads.

 ## Which images get which colourspace, and why it is the whole point

 A base colour map is a picture somebody looked at, so it is `SRGB`. **A mask and a
 normal map are not pictures, they are numbers** — a weight and a direction — and
 loading either through an sRGB view puts every value through a transfer function
 it was never encoded with. `mapped_normal`'s header measures what that does to a
 normal map: the stored 0.5 meaning "no tilt" arrives as 0.21 and every surface
 leans the same way. A mask fares the same, and worse, because the result reads as
 the blend modes being wrong rather than as the image being misread.

 Getting this right is most of what this function is for. `ImageMemo` carrying the
 space is what makes it possible for one glTF image to be both.

 ## What is left behind

 `subsurface`, and nothing else. It needs a light transport this renderer does not
 have, so a field carried to the JS side would be an API surface that provably
 changes no pixel — and the image it would name is not uploaded either, which is
 the part that costs something.

 The rest of the PBR half crosses now. `metallicFactor` and `roughnessFactor` and
 the map that varies them per texel blend per layer, and `heightTexture` with the
 `bump` pair beside it becomes the parallax the generated body applies. Both were
 dropped here for years for one reason — nothing evaluated them — and both stopped
 being true at the same place: `js/prelude/layers.js` grew a second blend chain
 and a uv the height map moves.

 Fails with whatever an upload failed with. A material without the extension
 cannot fail, because it does nothing.

 ## The tiling

 Each layer carries its `KHR_texture_transform` as the step from the base
 material's — `relative_uv` has why the file's own numbers would tile twice — and
 it reaches `layers.js` as that layer's `uvScale` and `uvOffset`.

 @param named : `The mesh's name, read only by a warning about what the file asked for and this cannot draw.`
*>
fn void? Assets.load_material_layers(
	&self,
	Gpu* gpu,
	gltf::GltfStream* stream,
	AssetImages* images,
	gltf::Material material,
	String named,
	GpuLayers* out
)
{
	if (!material.has_layers()) return;

	// The uv every layer's own transform is measured against — see `relative_uv`.
	UvTransform base = material_uv_transform(material);

	out.present = true;
	out.mask_texture = -1;
	out.bump_strength = material.layers_ext.bump.strength;
	out.bump_distance = material.layers_ext.bump.distance;
	out.layers.init(mem, material.layers_ext.layers.len());

	// Linear, like the mask and the normal map beside it: a height is a distance
	// and not a picture, and an sRGB view would bend every one of them towards the
	// dark end — which reads as the relief being wrong rather than as the image
	// being misread. `load_material_texture`'s header measures it.
	out.height_texture = self.load_material_texture(
		gpu,
		stream,
		images,
		material.layers_ext.heightTexture,
		ColorSpace.LINEAR
	)!;

	foreach (source : material.layers_ext.layers)
	{
		// A layer that names no image at all states no transform, and the step from
		// the base's to nothing is not `1 / base` — it is nothing. The two draw the
		// same (a layer with no map samples nothing), and this is the one that reads
		// back as what the file said.
		UvTransform own = layer_uv_transform(source);
		UvTransform uv = { .scale = { 1, 1 } };
		if (own.stated) uv = relative_uv(own, base);
		warn_uv_transform(uv, named, source.name);

		GpuLayer layer = {
			.uv_scale = uv.scale,
			.uv_offset = uv.offset,
			.mask_uv_scale = { 1, 1 },
			.mask_uv_offset = { 0, 0 },
			.detail_uv_scale = { 1, 1 },
			.detail_uv_offset = { 0, 0 },
			.base_color = {
				source.baseColorFactor.x,
				source.baseColorFactor.y,
				source.baseColorFactor.z,
				source.baseColorFactor.w,
			},
			.emissive_factor = { source.emissiveFactor.x, source.emissiveFactor.y, source.emissiveFactor.z },
			.texture = -1,
			.normal_texture = -1,
			.emissive_texture = -1,
			.mask_texture = -1,
			.metallic_roughness_texture = -1,
			.height_texture = -1,
			.detail_texture = -1,
			.metallic = source.metallicFactor,
			.roughness = source.roughnessFactor,
			.bump_strength = source.bump.strength,
			.bump_distance = source.bump.distance,
			.height_blend = source.height_blend,
			.height_offset = source.height_offset,
			.detail_strength = source.detail_strength,
			.blend_mode = (uint)source.blend_mode.ordinal,
			.mask_channel = (uint)source.mask.channel.ordinal,
			.mask_source = (uint)source.mask.source.ordinal,
			.opacity = source.opacity,
			.invert = source.mask.invert,
			.enabled = source.enabled,
		};
		if (source.name.len > 0) layer.name = source.name.copy(mem);
		if (source.mask.attribute.len > 0) layer.mask_attribute = source.mask.attribute.copy(mem);
		out.layers.push(layer);
		GpuLayer* stored = &out.layers[out.layers.len() - 1];

		if (source.enabled)
		{
			stored.texture = self.load_material_texture(gpu, stream, images, source.baseColorTexture)!;
			stored.normal_texture = self.load_material_texture(
				gpu, stream, images, source.normalTexture, ColorSpace.LINEAR
			)!;
			stored.emissive_texture = self.load_material_texture(gpu, stream, images, source.emissiveTexture)!;
			stored.metallic_roughness_texture = self.load_material_texture(
				gpu, stream, images, source.metallicRoughnessTexture, ColorSpace.LINEAR
			)!;
			stored.height_texture = self.load_material_texture(
				gpu, stream, images, source.heightTexture, ColorSpace.LINEAR
			)!;
			stored.detail_texture = self.load_material_texture(
				gpu, stream, images, source.detailTexture, ColorSpace.LINEAR
			)!;
			if (stored.detail_texture >= 0)
			{
				if (source.detailTexture.scale.x != 0.0f || source.detailTexture.scale.y != 0.0f)
				{
					stored.detail_uv_scale = { source.detailTexture.scale.x, source.detailTexture.scale.y };
				}
				stored.detail_uv_offset = { source.detailTexture.offset.x, source.detailTexture.offset.y };
			}
			if (source.mask.source == gltf::LayerMaskSource.TEXTURE)
			{
				stored.mask_texture = self.load_material_texture(
					gpu, stream, images, source.mask.texture, ColorSpace.LINEAR
				)!;
				if (source.mask.texture.scale.x != 0.0f || source.mask.texture.scale.y != 0.0f)
				{
					stored.mask_uv_scale = { source.mask.texture.scale.x, source.mask.texture.scale.y };
				}
				stored.mask_uv_offset = { source.mask.texture.offset.x, source.mask.texture.offset.y };
			}
		}
	}

	self.hoist_shared_mask(gpu, out);
}

<*
 Move a mask every layer reads into the stack's own slot.

 **The extension has no "shared mask" object — the sharing is implicit**, and this
 is what makes it explicit. Each layer's mask names a `textureInfo` of its own, and
 a splat map authored the way the extension intends has all of them naming *one*
 RGBA image and differing only in `channel`. Left as it arrives, that is one
 sampler per layer holding the same picture: four bindings for a four-layer terrain
 where one would do, against a budget of twelve (`MATERIAL_TEXTURE_LIMIT`). Hoisted,
 the generated shader samples it once into a `float4` and reads a component per
 layer — which is the arrangement the per-layer `channel` field exists for.

 The references move with it. Every masked layer resolved the slot and so took a
 reference; the first becomes the stack's and the rest are given back, so the count
 matches the one slot that now names it.

 **All or nothing.** A file whose layers name two different mask images keeps them
 per layer rather than getting a partial hoist, because the budget arithmetic is
 the same either way and "some layers share and some do not" is a shape no exporter
 produces — Blender's writes one image. If one ever does, the worst case is that it
 spends the bindings it would have spent anyway.
*>
fn void Assets.hoist_shared_mask(&self, Gpu* gpu, GpuLayers* out)
{
	int shared = -1;
	foreach (layer : out.layers)
	{
		if (layer.mask_texture < 0) continue;
		if (math::abs(layer.mask_uv_scale[0] - 1.0f) > 1e-5f
			|| math::abs(layer.mask_uv_scale[1] - 1.0f) > 1e-5f
			|| math::abs(layer.mask_uv_offset[0]) > 1e-5f
			|| math::abs(layer.mask_uv_offset[1]) > 1e-5f)
		{
			return;
		}
		if (shared < 0)
		{
			shared = layer.mask_texture;
			continue;
		}
		if (layer.mask_texture != shared) return;
	}
	if (shared < 0) return;

	out.mask_texture = shared;
	bool kept = false;
	foreach (&layer : out.layers)
	{
		if (layer.mask_texture < 0) continue;
		// The first layer's reference is the one the stack keeps; every other is a
		// duplicate of it and is given back here. Releasing all of them and then
		// retaining once would be the same count and one more chance to get the
		// order wrong on a slot whose last reference had just gone.
		if (kept) self.release_texture(gpu, layer.mask_texture);
		kept = true;
		layer.mask_texture = -1;
	}
}

<*
 Free a layer stack's own memory: the layer names and the list holding them.

 **Host memory only, and split from `release_layers` for one reason** — the two
 jobs have different sets of callers. Every path that destroys a mesh has to free
 this, including `Assets.free` at teardown, which deliberately gives *no*
 references back because it destroys the whole texture table a few lines later.
 Only the paths that unload a mesh while the table lives have references to
 return.

 Folding the two together is what the first attempt did, and the leak it produced
 is instructive: `free_slot` and `unload_unused` both called it and both were
 right, `Assets.free` called neither, and every layer name in every fixture leaked
 at process teardown. `free_buffers` is where "this mesh's host memory goes away"
 already lives, so this belongs to it.

 Safe on a stack that was never present and on one already freed — which is what
 lets `release_layers` call it and `free_buffers` call it again after.
*>
fn void GpuMesh.free_layers(&self)
{
	if (!self.layers.present) return;
	foreach (layer : self.layers.layers)
	{
		if (layer.name.len > 0) layer.name.free(mem);
		if (layer.mask_attribute.len > 0) layer.mask_attribute.free(mem);
	}
	self.layers.layers.free();
	// Zeroed rather than left holding a freed list, so `present` is false and a
	// second call — which `free_buffers` makes on the `free_slot` path — does
	// nothing rather than freeing twice.
	self.layers = { };
}

<*
 Free the heap memory owned by a mesh's material record.
 Safe on a record that was never present or already freed.
*>
fn void GpuMesh.free_material(&self)
{
	if (!self.material.present) return;
	if (self.material.name.len > 0) self.material.name.free(mem);
	self.material = { };
}

<*
 Give back the five images the glTF material named.

 Beside `release_layers` and called from the same three places, for the same
 reason: a reference taken at load is a reference somebody has to give back, and
 the sweep that frees a mesh is where.
*>
fn void GpuMesh.release_material(&self, Assets* assets, Gpu* gpu)
{
	if (!self.material.present) return;

	assets.release_texture(gpu, self.material.normal_texture);
	assets.release_texture(gpu, self.material.occlusion_texture);
	assets.release_texture(gpu, self.material.emissive_texture);
	assets.release_texture(gpu, self.material.metallic_roughness_texture);
	assets.release_texture(gpu, self.material.height_texture);
	self.free_material();
}

<*
 Copy a glTF material's non-base-colour half onto the mesh, uploading what it
 names.

 `GpuMaterial`'s header has what each field is for and why the colourspaces are
 the load-bearing part.

 `KHR_texture_transform` crosses too, as `material.repeat` and `material.offset`
 — one per material rather than one per map, which is `texture_transform`'s rule.
 It crosses whether or not the mesh has uvs, being numbers.

 @param with_uvs : `False for a mesh with no texture coordinates. The factors still cross; the images do not, because nothing could sample them.`
 @param named : `The mesh's name, read only by a warning about what the file asked for and this cannot draw.`
*>
fn void? Assets.load_material_record(
	&self,
	Gpu* gpu,
	gltf::GltfStream* stream,
	AssetImages* images,
	gltf::Material material,
	bool with_uvs,
	String named,
	GpuMaterial* out
)
{
	UvTransform uv = material_uv_transform(material);
	warn_uv_transform(uv, named, "");

	*out = {
		.present = true,
		.name = material.name.len > 0 ? material.name.copy(mem) : "",
		.uv_scale = uv.scale,
		.uv_offset = uv.offset,
		.alpha_mode = (uint)material.alphaMode.ordinal,
		.alpha_cutoff = material.alphaCutOff,
		.double_sided = material.doubleSided,
		.normal_texture = -1,
		.occlusion_texture = -1,
		.emissive_texture = -1,
		.metallic_roughness_texture = -1,
		.height_texture = -1,
		.emissive_factor = {
			material.emissiveFactor[0],
			material.emissiveFactor[1],
			material.emissiveFactor[2],
		},
		.emissive_strength = material.emissiveStrength,
		.metallic = material.metallicFactor,
		.roughness = material.roughnessFactor,
	};

	if (!with_uvs) return;

	// **Three linear and one sRGB.** A normal is a direction, an occlusion value
	// is a weight and a metallic-roughness pair is two more; only the emissive map
	// is a colour somebody looked at. `load_material_texture`'s header measures
	// what getting this wrong does.
	out.normal_texture = self.load_material_texture(gpu, stream, images, material.normalTexture, ColorSpace.LINEAR)!;
	out.occlusion_texture = self.load_material_texture(
		gpu,
		stream,
		images,
		material.occlusionTexture,
		ColorSpace.LINEAR
	)!;
	out.metallic_roughness_texture = self.load_material_texture(
		gpu,
		stream,
		images,
		material.metallicRoughnessTexture,
		ColorSpace.LINEAR
	)!;
	out.emissive_texture = self.load_material_texture(gpu, stream, images, material.emissiveTexture)!;

	if (!material.layers_ext.present || material.has_layers()) return;
	gltf::LayerBump bump = material.layers_ext.bump;
	out.height_texture = self.load_material_texture(
		gpu,
		stream,
		images,
		material.layers_ext.heightTexture,
		ColorSpace.LINEAR
	)!;
	out.height_scale = bump.strength * bump.distance;
}

<*
 Give back every texture slot a layer stack holds, then free the stack.

 Called beside the release of `GpuMesh.texture` at each of the two sites that
 unload a mesh *while the texture table is still live*, because the references
 were taken beside that one. A stack that was never present gives nothing back
 and is safe to call on, which is what lets both call sites be unconditional.
*>
fn void GpuMesh.release_layers(&self, Assets* assets, Gpu* gpu)
{
	if (!self.layers.present) return;

	assets.release_texture(gpu, self.layers.mask_texture);
	assets.release_texture(gpu, self.layers.height_texture);
	foreach (layer : self.layers.layers)
	{
		assets.release_texture(gpu, layer.texture);
		assets.release_texture(gpu, layer.normal_texture);
		assets.release_texture(gpu, layer.emissive_texture);
		assets.release_texture(gpu, layer.mask_texture);
		assets.release_texture(gpu, layer.metallic_roughness_texture);
		assets.release_texture(gpu, layer.height_texture);
		assets.release_texture(gpu, layer.detail_texture);
	}
	self.free_layers();
}

<*
 The slow half: bytes to a decoded image to a texture slot, with the content
 hash deciding whether the upload is needed.

 The hash is over the decoded RGBA rather than the encoded file, so two images
 that differ only in how they were compressed still count as one. Dimensions are
 compared too — a hash match with different extents would be a collision, and
 sharing on one would corrupt both.

 Reached at most once per image per file **per colourspace** — see `ImageMemo`
 for why the space belongs in that sentence. Split out from the lookup above so
 that the memo has something whose cost is obvious to be standing in front of.

 @param images : `The file's image cache. The block path reads the pre-pass's transcode out of it rather than doing the image again.`
 @param space : `SRGB for a colour map, LINEAR for one whose channels are numbers.`
*>
fn int? Assets.decode_material_texture(
	&self,
	Gpu* gpu,
	gltf::GltfStream* stream,
	AssetImages* images,
	int image_index,
	ColorSpace space = ColorSpace.SRGB,
	bool mips = true
)
{
	char[]? encoded = stream.get_image_data((uint)image_index);
	if (catch encoded) return -1;

	// The same fast path a script's own `.ktx2` takes, asked in the same order.
	// A `.glb` carrying engine-ready BCn images gets them on the device as
	// blocks; `KHR_texture_basisu` is ETC1S or UASTC and is transcoded to BC7
	// there, keeping the file's mip chain. Only a device without BC7 falls
	// through to the RGBA8 decode below.
	//
	// No `nearest`: a glTF sampler's filter is the material's business and this
	// door has never taken one.
	int? claimed = self.claim_blocks_if_possible(gpu, encoded, space, mips, false, images, image_index);
	if (try claimed) return claimed;

	// A texture that will not decode costs that material its texture and
	// nothing else. Failing the whole load instead would mean one KTX2 image in
	// a ninety-mesh file renders nothing at all, which is strictly less useful
	// than the same file rendered with its base colour factors — and an agent
	// that can see the geometry can tell what it is looking at.
	gltf::ImageType mime = stream.gltf.images[image_index].mimeType;
	self.decodes++;
	image::Image? maybe = decode_image(mime, encoded);
	if (catch maybe)
	{
		if (!self.warned_unsupported_image)
		{
			io::printfn("three: %s textures are not decoded; those materials render untextured", image_type_name(mime));
			self.warned_unsupported_image = true;
		}
		return -1;
	}
	image::Image decoded = maybe;
	defer decoded.free();

	// **16-bit is refused rather than narrowed.** `Image.to_rgba` says in its own
	// comment that it does not handle a 16-bit source, and what it does instead
	// is index as though the source were 8-bit — so a 16-bit PNG that reaches it
	// does not come out darker or flatter, it comes out of the wrong bytes.
	// Garbled pixels look like a decoder bug; a material with no texture looks
	// like what this is, which is a format that is not supported yet.
	if (decoded.bit_depth == 16)
	{
		if (!self.warned_unsupported_image)
		{
			io::printfn(
				"three: 16-bit %s textures are not decoded; those materials render untextured",
				image_type_name(mime)
			);
			self.warned_unsupported_image = true;
		}
		return -1;
	}

	return self.claim_texture(gpu, decoded, space, mips);
}

<*
 One of a loaded file's own images, by its index in the glTF `images` array —
 the handle `asset.imageAt(i)` is.

 **A `.glb`'s pictures had no name a script could say.** A texture slot reached
 the device the moment a mesh naming it was uploaded and then existed only as an
 `int` inside a `GpuMesh`; there was no `Texture` to call `read()` on, so a
 script could place a kit and still not answer "what colour is that wall". Every
 other image in this API — a `.png`, a `DataTexture`, a layer's map — has a
 handle, and these are the ones that did not.

 Indexed by the *file's* image array rather than by anything this side invented,
 so the number matches what a glTF viewer shows and it means the same thing
 before and after any mesh has been drawn. The alternative — indexing the memo —
 would number the images in the order meshes happened to be placed, which is a
 different answer on the same file depending on what a script did first.

 **The memo is shared with the importer**, so asking for an image a mesh already
 uploaded costs a retain and nothing else, and the handle a script gets is the
 very slot the mesh is drawing with. That is the point: `read()` on it reads what
 is on screen.

 It skips the memo when `mips` is false, because the memo remembers the image and
 its colourspace and not its level count. Answering a request for an exact
 lookup table with the mipped copy the importer built would be the wrong picture
 for a caller who asked precisely to avoid it; `claim_texture` still dedupes the
 two by content, so the cost is one decode and one upload rather than a second
 copy of every image.

 The reference is the caller's, exactly as `three.texture()` of a file already in
 the table hands back one of its own.

 @param space : `SRGB for a colour map, LINEAR for one whose channels are numbers.`
 @return `An index into Assets.textures, or -1 when there is no such image or it would not decode.`
*>
fn int? Assets.load_asset_image(
	&self,
	Gpu* gpu,
	AssetId id,
	int image_index,
	ColorSpace space = ColorSpace.SRGB,
	bool mips = true
)
{
	Asset* owner = self.slot(id);
	if (owner == null || !owner.has_stream) return -1;
	if (image_index < 0 || image_index >= owner.stream.gltf.images.len()) return -1;

	if (mips)
	{
		foreach (memo : owner.images.memo)
		{
			if (memo.image != image_index || memo.space != space) continue;
			self.retain_texture(memo.texture);
			return memo.texture;
		}
	}

	int resolved = self.decode_material_texture(gpu, &owner.stream, &owner.images, image_index, space, mips)!;
	// Re-read rather than reuse: the decode took `&self` and grew the texture
	// table, and the pointer above was taken before it.
	owner = self.slot(id);
	if (owner == null) return -1;
	// The fresh slot's one reference goes to the caller, and the memo holds
	// none — the same arrangement `load_material_texture` makes, where every
	// *consumer* counts and the memo only remembers where to find it.
	if (mips && resolved >= 0)
	{
		owner.images.memo.push({ .image = image_index, .space = space, .texture = resolved });
	}
	return resolved;
}

struct MaterialInfo
{
	String name; // borrowed from Asset.stream.gltf.materials
	uint alpha_mode;
	float alpha_cutoff;
	bool double_sided;
	float[4] base_color;
	float[3] emissive_factor;
	float emissive_strength;
	float metallic;
	float roughness;
	float height_scale;
	float[2] uv_scale;
	float[2] uv_offset;
	bool has_base_color_map;
	bool has_normal_map;
	bool has_occlusion_map;
	bool has_metallic_roughness_map;
	bool has_emissive_map;
	bool has_height_map;
	bool has_layers;
}

excuse NO_MATERIAL;

<*
 Read a primitive's glTF material metadata without uploading the mesh or
 retaining any GPU textures.

 @param id : "Asset handle returned by load()"
 @param mesh_index : "Flattened primitive index"
 @return "Borrowed metadata valid until the asset is freed"
 @return? NO_MATERIAL
*>
fn MaterialInfo? Assets.mesh_material_info(&self, AssetId id, uint mesh_index)
{
	Asset* owner = self.slot(id);
	if (owner == null || !owner.has_stream) return NO_MATERIAL~;
	if (mesh_index >= owner.meshes.len()) return NO_MATERIAL~;

	int mat_idx = owner.meshes[mesh_index].gltf_material;
	if (mat_idx < 0 || mat_idx >= owner.stream.gltf.materials.len()) return NO_MATERIAL~;

	gltf::Material material = owner.stream.gltf.materials[mat_idx];
	UvTransform uv = material_uv_transform(material);
	bool plain_layers = material.layers_ext.present && !material.has_layers();
	float height_scale = plain_layers ? (material.layers_ext.bump.strength * material.layers_ext.bump.distance) : 0.0f;
	return (MaterialInfo){
		.name = material.name,
		.alpha_mode = (uint)material.alphaMode.ordinal,
		.alpha_cutoff = material.alphaCutOff,
		.double_sided = material.doubleSided,
		.base_color = {
			material.baseColorFactor[0],
			material.baseColorFactor[1],
			material.baseColorFactor[2],
			material.baseColorFactor[3],
		},
		.emissive_factor = {
			material.emissiveFactor[0],
			material.emissiveFactor[1],
			material.emissiveFactor[2],
		},
		.emissive_strength = material.emissiveStrength,
		.metallic = material.metallicFactor,
		.roughness = material.roughnessFactor,
		.height_scale = height_scale,
		.uv_scale = uv.scale,
		.uv_offset = uv.offset,
		.has_base_color_map = material.baseColorTexture.source >= 0,
		.has_normal_map = material.normalTexture.source >= 0,
		.has_occlusion_map = material.occlusionTexture.source >= 0,
		.has_metallic_roughness_map = material.metallicRoughnessTexture.source >= 0,
		.has_emissive_map = material.emissiveTexture.source >= 0,
		.has_height_map = plain_layers && material.layers_ext.heightTexture.source >= 0,
		.has_layers = material.has_layers(),
	};
}

<*
 How many images the file carries, whether or not any of them has been decoded.

 Read out of the JSON, so it answers before a mesh has been placed — which is
 what lets `asset.imageAt(i)` range-check without uploading anything.
*>
fn uint Assets.asset_image_count(&self, AssetId id)
{
	Asset* owner = self.slot(id);
	if (owner == null || !owner.has_stream) return 0;
	return (uint)owner.stream.gltf.images.len();
}

<*
 The slot already holding this exact image, with one more reference taken, or
 -1. Every field is part of the key: the same picture with another chain, filter
 or format is a different texture on the device.
*>
fn int Assets.share_texture(&self, ulong hash, uint width, uint height, TextureFormat format, uint levels, bool nearest)
{
	foreach (i, &existing : self.textures)
	{
		if (!existing.alive) continue;
		// A computed or GPU-baked image is never deduplicated against uploads.
		if (existing.texture.storage != FORMAT_UNDEFINED || existing.texture.hash == 0) continue;
		Texture* t = &existing.texture;
		if (t.hash == hash && t.width == width && t.height == height && t.format.equals(format)
			&& t.levels == levels && t.nearest == nearest && !t.clamp)
		{
			existing.refs++;
			return (int)i;
		}
	}
	return -1;
}

<*
 A decoded image to a texture slot, deduplicated by content hash.

 The tail `decode_material_texture` used to own, lifted out when
 `load_texture_file` needed exactly the same thing. Sharing it is not tidiness:
 it is what makes `three.texture("brick.png")` and the identical image embedded
 in a `.glb` **one upload**, because they hash the same decoded bytes against
 the same table. Two implementations of this would have been two texture slots
 holding the same picture, which is the bug the hash exists to prevent.

 The new slot starts at one reference and it belongs to the caller.

 **The colourspace is part of a texture's identity, not a setting on it.** The
 same PNG asked for as `SRGB` and as `LINEAR` is two images in two formats, and
 sharing a slot between them would hand whichever caller came second the other
 one's format — silently, since the picture is right and only the decode is
 wrong. So it joins the hash and the extents in what has to match. A file used
 as a colour map in one material and as a height map in another costs two
 uploads, which is the honest price of it being two different things.

 @param decoded : `8-bit. A 16-bit source must be refused before here, since to_rgba cannot narrow one.`
 @param space : `SRGB for a colour map, LINEAR for one whose channels are numbers.`
 @param mips : `False for pixels meant to be indexed exactly rather than sampled at a distance.`
 @param nearest : `True for a nearest-filtered sampler — pixel art and shader-indexed tables.`
 @require decoded.bit_depth != 16
 @return `An index into Assets.textures.`
*>
fn int? Assets.claim_texture(
	&self,
	Gpu* gpu,
	image::Image decoded,
	ColorSpace space = ColorSpace.SRGB,
	bool mips = true,
	bool nearest = false
)
{
	char[] rgba = decoded.to_rgba();
	defer free(rgba);

	ulong hash  = content_hash(rgba);
	// Asked once, before the loop, and compared as a number: a chain the caller
	// declined and one it asked for are different images too, and the difference
	// is invisible in every other field. The filter is in the key for the same
	// reason — the sampler it decides is part of what "the same texture" means.
	// The format joins them both: this path decodes to RGBA8, and the same
	// picture uploaded as blocks is a different image on the device.
	TextureFormat layout = rgba8(space);
	uint levels = gpu.levels_for(decoded.width, decoded.height, layout, mips);
	int shared = self.share_texture(hash, decoded.width, decoded.height, layout, levels, nearest);
	if (shared >= 0) return shared;

	Texture uploaded = gpu.create_texture(rgba, decoded.width, decoded.height, space, mips, nearest)!;
	return self.install_texture(gpu, uploaded);
}

<*
 Puts an uploaded texture in a slot and hands back the index.

 A freed slot before a fresh one, for `Assets`'s reason: the table should be as
 large as the largest level, not as large as every level added up. Shared by both
 claim paths, because where a texture lands has nothing to do with how it was
 encoded.
*>
fn int Assets.install_texture(&self, Gpu* gpu, Texture uploaded, bool write_table = true)
{
	self.revision++;
	uint index;
	if (self.free_textures.len() > 0)
	{
		index = self.free_textures.pop()!!;
		self.textures[index] = { .texture = uploaded, .refs = 1, .alive = true, .installed = self.revision };
	}
	else
	{
		self.textures.push({ .texture = uploaded, .refs = 1, .alive = true, .installed = self.revision });
		index = (uint)self.textures.len() - 1;
	}

	// The slot the table already gave it is the bindless index too, so there is no
	// second free list and no second lifetime to keep in step.
	//
	// Not for an image no sampler may read - a compute image in an integer format,
	// or one the device cannot sample - whose view has no `SAMPLED` usage and is
	// not a legal descriptor in the table at all. Its row keeps the white
	// `release` put back, and nothing can index it: the script's handle refuses
	// to be a material's map.
	if (gpu != null)
	{
		if (write_table)
		{
			gpu.texture_table.write(gpu, index, uploaded.descriptor());
		}
		else
		{
			gpu.texture_table.reserve(gpu, index);
		}
	}
	return (int)index;
}

<*
 The same claim for an image that arrives already encoded.

 `claim_texture`'s twin, and it dedupes against the same table by the same key —
 hash, extents, format, levels, filter. The hash is over every level's blocks
 rather than over decoded pixels, which has one consequence worth stating: a
 picture loaded as a `.png` and the same picture loaded as a `.ktx2` no longer
 share a slot. They are two different images on the device, in two formats, and
 sharing one would hand whichever caller came second the other one's format.

 There is no `mips` argument because there is no choice to make. The chain is
 whatever the file shipped; a caller who wants one level out of a four-level file
 wants a different file.
*>
fn int? Assets.claim_texture_levels(&self, Gpu* gpu, BlockImage blocks, bool nearest = false)
{
	ulong hash  = content_hash_levels(blocks.levels);
	uint levels = (uint)blocks.levels.len;

	int shared = self.share_texture(hash, blocks.width, blocks.height, blocks.format, levels, nearest);
	if (shared >= 0) return shared;

	Texture uploaded = gpu.create_texture_levels(
		blocks.levels,
		blocks.width,
		blocks.height,
		blocks.format,
		nearest
	)!;
	return self.install_texture(gpu, uploaded);
}

<*
 PNG's eight-byte signature. Fixed, at offset zero, and the reason
 `decode_by_signature` needs no guessing.
*>
const char[8] PNG_SIGNATURE = { 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };

<*
 What these bytes are, by their first few rather than by the name of the file.

 PNG, JPEG and KTX2 — the three `decode_image` reads, and the same three every
 door on this side accepts.

 **A file named `.png` that holds a JPEG is a thing that happens** — an export
 step renamed it, or a browser download did — and dispatching on the extension
 would hand PNG bytes to the JPEG decoder, which reports a corrupt file. That
 message sends a person looking for a corruption that is not there. Reading the
 signature costs eight comparisons and is never wrong about it.

 The glTF path next door does not do this and should not: a `.glb` states its
 own mime type per image, which is a stronger claim than a file name and is
 already what `decode_image` switches on.

 @return ? TEXTURE_FORMAT_UNKNOWN : `Neither a PNG nor a JPEG. Named rather than attempted.`
*>
fn image::Image? decode_by_signature(char[] encoded)
{
	if (encoded.len >= PNG_SIGNATURE.len)
	{
		bool matches = true;
		foreach (i, byte : PNG_SIGNATURE)
		{
			if (encoded[i] != byte) matches = false;
		}
		if (matches) return png::load_bytes(encoded);
	}

	// SOI followed by any marker. Two bytes would be enough to be unambiguous
	// here, but every real JPEG has a third and requiring it costs nothing.
	if (encoded.len >= 3 && encoded[0] == 0xff && encoded[1] == 0xd8 && encoded[2] == 0xff)
	{
		return jpeg::load_bytes(encoded);
	}

	if (is_ktx2(encoded)) return decode_ktx2(encoded);

	return TEXTURE_FORMAT_UNKNOWN~;
}

<*
 A PNG, JPEG or KTX2 on disk to a texture slot — `three.texture(path)`'s half of it.

 Goes through `claim_texture`, so it shares the table, the content hash and the
 refcount with every texture a glTF brought in. The reference it starts at
 belongs to whoever called: for the JS path that is the `Texture` handle the
 script is holding, and it is released by `dispose()` and by nothing else.
 A material naming the texture takes a reference of its own.

 **`space` is what makes a normal or roughness map possible**, and it defaults to
 the wrong thing for one on purpose: a texture named by a path is overwhelmingly
 a picture, and `SRGB` is what every call meant before the argument existed. A
 map whose channels are numbers has to say so, and `ColorSpace` says what each
 mistake looks like on screen.

 @param space : `SRGB for a colour map, LINEAR for a normal, roughness, height or lookup map.`
 @param mips : `False for pixels meant to be indexed exactly. A full chain otherwise.`
 @param nearest : `True for a nearest-filtered sampler — pixel art and shader-indexed tables.`
 @return `An index into Assets.textures, at one reference.`
 @return ? TEXTURE_UNREADABLE : `Nothing at that path, or it could not be read.`
 @return ? TEXTURE_FORMAT_UNKNOWN : `Not a PNG, a JPEG or a KTX2, by its first bytes.`
 @return ? TEXTURE_BIT_DEPTH : `A 16-bit PNG. It decodes; it cannot be narrowed to RGBA8 here.`
 @return ? TEXTURE_LAYER_OUT_OF_RANGE : `Requested array layer is not present in this file.`
*>
fn int? Assets.load_texture_file(
	&self,
	Gpu* gpu,
	String path,
	ColorSpace space = ColorSpace.SRGB,
	bool mips = true,
	bool nearest = false,
	uint layer = 0
)
{
	if (!file::is_file(path)) return TEXTURE_UNREADABLE~;

	char[]? encoded = file::load(mem, path);
	if (catch encoded) return TEXTURE_UNREADABLE~;
	defer free(encoded);

	bool ktx = is_ktx2(encoded);
	if (layer > 0)
	{
		if (!ktx || layer >= ktx2_layer_count(encoded)) return TEXTURE_LAYER_OUT_OF_RANGE~;
	}

	// Blocks first, and only for a file that actually holds them. Everything
	// about this is a fast path rather than a different feature: the same
	// picture arrives either way, and what changes is whether it is decoded to
	// RGBA8 on the way — 86% of a texture's load time by measurement, and
	// four times its memory.
	//
	// Three ways to fall through, all of them ordinary: not a KTX2, a KTX2 whose
	// contents are Basis or uncompressed, or a device that cannot sample the
	// family the file is in. The last is why `supports` is asked here rather
	// than left to the upload — here there is still a decode to fall back on.
	int? claimed = self.claim_blocks_if_possible(gpu, encoded, space, mips, nearest, layer: layer);
	if (try claimed) return self.note_source(claimed, path, layer);

	// Counted with the glTF decodes rather than separately: `decodes` answers
	// "how much decoding has this table paid for", and a script that reloads the
	// same PNG in a loop is exactly the case that number exists to expose.
	self.decodes++;
	image::Image decoded = ktx ? decode_ktx2(encoded, mem, layer)! : decode_by_signature(encoded)!;
	defer decoded.free();

	if (decoded.bit_depth == 16) return TEXTURE_BIT_DEPTH~;
	return self.note_source(self.claim_texture(gpu, decoded, space, mips, nearest)!, path, layer);
}

<*
 Remember the file (and KTX2 array layer) a slot came from, unless it already has one.

 @param index : "A live slot"
 @param path : "The file it was loaded from, copied"
 @param layer : "Array layer index for multi-layer .ktx2 files (0 otherwise)"
 @return "The slot, for the caller to return"
*>
fn int Assets.note_source(&self, int index, String path, uint layer = 0)
{
	SharedTexture* shared = &self.textures[index];
	if (shared.source.len == 0)
	{
		shared.source = path.copy(mem);
		shared.source_layer = layer;
	}
	return index;
}

<*
 @param index : "A texture slot; a dead one has no source"
 @return "The file a texture slot was loaded from, or empty. Borrowed"
*>
fn String Assets.texture_source(&self, int index)
{
	if (!self.texture_alive(index)) return "";
	return self.textures[index].source;
}

<*
 @param index : "A texture slot; a dead one reports 0"
 @return "The KTX2 array layer this slot was loaded from, or 0."
*>
fn uint Assets.texture_source_layer(&self, int index)
{
	if (!self.texture_alive(index)) return 0;
	return self.textures[index].source_layer;
}

<*
 The block route, or a fault meaning "use the decoder".

 Split out so both doors — a path a script named and an image inside a `.glb` —
 ask the same question in the same order, and so the answer "no, decode it" is a
 fault rather than a flag every caller has to remember to check.

 Every fault here means exactly one thing: fall through. None of them is a
 failure worth reporting, because the RGBA8 path that follows renders the same
 picture.

 ## Two kinds of KTX2, two routes, one answer

 A file already holding BCn, ETC2 or ASTC lends its blocks and nothing is
 encoded. A Basis one — `KHR_texture_basisu`, ETC1S or UASTC — holds a format no
 device samples, so its levels are transcoded here: to BC7, or on a mobile GPU a
 UASTC file to ASTC 4x4 and an ETC1S one to ETC2. A quarter of the RGBA8 the
 decoder would have produced or less, with the file's own mip chain rather than
 a generated one.

 **The device and the file decide which.** `family_for` is asked before the
 transcode and not after, because the fallback is a decode that has not happened
 yet — a device that samples none of an image's mappings gets the RGBA8 it
 always got, and pays nothing for the question.

 @param images : `The file's image cache, when this is a glTF's own image. Null for a path a script named, which has no pre-pass behind it.`
 @param image_index : `Which of the file's images these bytes are, so the pre-pass's answer can be found. -1 for anything else.`
*>
fn int? Assets.claim_blocks_if_possible(
	&self,
	Gpu* gpu,
	char[] encoded,
	ColorSpace space,
	bool mips,
	bool nearest,
	AssetImages* images = null,
	int image_index = -1,
	uint layer = 0
)
{
	// A caller that asked for no chain is obeyed by decoding, because a block
	// file's levels are not this side's to decline — they are in the file, and
	// handing back four of them to somebody who asked for one would be ignoring
	// the argument rather than honouring the format. `mips: false` means pixels
	// meant to be indexed exactly, and that caller wants the decoder.
	if (!mips) return UNSUPPORTED_IMAGE~;
	if (!is_ktx2(encoded)) return UNSUPPORTED_IMAGE~;

	BlockImage blocks;
	if (is_basis_ktx2(encoded))
	{
		TextureFormat target = { basis_targets(gpu).family_for(encoded), space };
		if (target.family == TextureFamily.RGBA8) return UNSUPPORTED_IMAGE~;
		// The load's pre-pass has almost always been here first, and taking its
		// answer is the whole saving: sixty-one images transcoded across the
		// cores at load rather than one at a time as the meshes are uploaded.
		// The space is written on rather than compared, because the blocks are
		// the same bytes either way — see `PreBlocks`.
		if (layer != 0 || !take_pretranscoded(images, image_index, &blocks))
		{
			blocks = transcode_ktx2_blocks(encoded, target, layer: layer)!;
		}
		blocks.format = target;
	}
	else
	{
		blocks = decode_ktx2_blocks(encoded, space, layer: layer)!;
	}
	defer blocks.free();

	if (!gpu.supports(blocks.format)) return UNSUPPORTED_IMAGE~;
	return self.claim_texture_levels(gpu, blocks, nearest);
}

<*
 PNG, JPEG and KTX2 — `image.c3l` for the first two, `src/scene/ktx.c3` for the
 third.

 BMP and GIF are what is left, and neither is an error the load should die on —
 see `load_material_texture`.

 A file that states no mime type at all is read by its first bytes rather than
 refused. glTF only requires one for an embedded image, and a `.gltf` naming a
 `.ktx2` beside it is a URI with nothing to declare: `gltf.c3l` reports
 `IMAGE_UNKNOWN` for it, and the bytes are still perfectly identifiable.
*>
fn image::Image? decode_image(gltf::ImageType mime, char[] encoded)
{
	switch (mime)
	{
		case gltf::ImageType.IMAGE_PNG:
			return png::load_bytes(encoded);
		case gltf::ImageType.IMAGE_JPEG:
			return jpeg::load_bytes(encoded);
		case gltf::ImageType.IMAGE_KTX2:
			return decode_ktx2(encoded);
		default:
			return decode_by_signature(encoded) ?? UNSUPPORTED_IMAGE~;
	}
}

fn String image_type_name(gltf::ImageType mime)
{
	switch (mime)
	{
		case gltf::ImageType.IMAGE_PNG: return "PNG";
		case gltf::ImageType.IMAGE_JPEG: return "JPEG";
		case gltf::ImageType.IMAGE_BMP: return "BMP";
		case gltf::ImageType.IMAGE_GIF: return "GIF";
		case gltf::ImageType.IMAGE_KTX2: return "KTX2 (KHR_texture_basisu)";
		default: return "an unknown format";
	}
}

// ============================================================================
// Descriptors
// ============================================================================

<*
 The 1x1 white stand-in, created once for the whole table.

 It is what keeps this to a single pipeline: the sampler binding is always
 occupied, so an untextured mesh and a textured one are the same pipeline and
 there is no permutation to manage.

 Took a `MeshPipeline*` until M5, for the sole purpose of allocating a descriptor
 set against its layout. With push descriptors there is no set to allocate, and
 the asset table no longer needs to know that pipelines exist — which is the
 coupling this change was worth making for. A material with its own shader used
 to mean texture sets baked against a *different* pipeline's layout, legal only
 by an argument about layout compatibility that somebody had to keep true.
*>
fn void? Assets.ensure_white(&self, Gpu* gpu)
{
	if (self.has_white) return;

	self.white = gpu.create_white_texture()!;
	self.has_white = true;
	gpu.texture_table.set_fallback(gpu, self.white.descriptor());
	self.white_layers = gpu.create_layer_view(self.white.image, self.white.format.vk(), IMAGE_ASPECT_COLOR_BIT, 0, 1,
		array: true)!;
}

// The white stand-in for a binding sampled as an array of layers.
fn vk::DescriptorImageInfo Assets.white_layers_descriptor(&self) => {
	.sampler = self.white.sampler,
	.imageView = self.white_layers,
	.imageLayout = self.white.resting_layout(),
};

<*
 The descriptor write for a texture, ready to push.

 Built per draw rather than once per texture, which is the trade push descriptors
 make: no pool, no allocation, no lifetime, and the cost is re-specifying sixteen
 bytes of image info at each bucket. At this project's draw counts — the whole
 thesis is that a thousand instances are one draw — that is not a cost worth
 caching to avoid.
*>
// Slots of the device-wide texture array holding a live image, and how many the
// array holds. Both zero where there is no array.
fn uint Assets.texture_slots(&self) => self.gpu == null ? 0 : self.gpu.texture_table.used;
// Where "no texture" points in the device-wide array — the reserved white slot.
fn uint Assets.texture_fallback_slot(&self) => self.gpu == null ? 0 : self.gpu.texture_table.fallback_slot();
fn uint Assets.texture_slot_capacity(&self) => self.gpu == null ? 0 : self.gpu.texture_table.capacity;

<*
 Binds the device-wide texture array for one pipeline layout.

 Here rather than on the pass for `Assets.gpu`'s stated reason: the registry owns
 the indices and is the one thing at a record site that always has the device.
 A no-op with no device and on a device without the table.
*>
fn void Assets.bind_texture_table(&self, vk::CommandBuffer cmd, vk::PipelineLayout layout)
{
	if (self.gpu == null) return;
	self.gpu.texture_table.bind(cmd, layout);
}

fn vk::DescriptorImageInfo Texture.descriptor(&self)
{
	return {
		.sampler = self.sampler,
		.imageView = self.view,
		// `GENERAL` for an image a compute kernel writes - see `resting_layout`.
		.imageLayout = self.resting_layout(),
	};
}

// ============================================================================
// The built-in triangle
// ============================================================================

<*
 A hardcoded triangle, uploaded through exactly the same path as a glTF mesh.

 Exercises geometry reaching the shader through a buffer device address with no
 file involved. Keeping it separate from the glTF path means a blank window is
 never ambiguous — if the triangle draws and a `.glb` does not, the loader is at
 fault and not the pipeline.

 Wound counter-clockwise as seen from +Z, which is glTF's front-face
 convention, so it is culled by the same rule real geometry is.

 @return `The asset's handle, for Scene.add_mesh.`
*>
fn AssetId? Assets.load_triangle(&self, Gpu* gpu)
{
	if (!self.started) self.init();

	Vec3[3] positions = { { -0.5, -0.5, 0 }, { 0.5, -0.5, 0 }, { 0.0, 0.5, 0 } };
	Vec3[3] normals   = { { 0, 0, 1 }, { 0, 0, 1 }, { 0, 0, 1 } };
	uint[3] indices   = { 0, 1, 2 };

	self.ensure_white(gpu)!;

	Asset asset = { .path = "<triangle>".copy(mem) };
	asset.meshes.init(mem, 1);

	GpuMesh mesh = {
		.name = "triangle".copy(mem),
		.vertex_count = 3,
		.index_count = 3,
		.has_normals = true, // sRGB, converted here: `base_color` is a linear factor, because glTF's
		// `baseColorFactor` is one. Written as the orange it looks like.
		.base_color = srgb_to_linear_rgb({ 0.85, 0.55, 0.25, 1.0 }),
		.texture = -1,
		.bounds = { .min = { -0.5, -0.5, 0 }, .max = { 0.5, 0.5, 0 } },
	};
	defer catch
	{
		mesh.free_buffers(gpu);
		asset.meshes.free();
		asset.path.free(mem);
	}

	mesh.positions = gpu.upload_stream(&positions, Vec3::size * 3)!;
	mesh.normals = gpu.upload_stream(&normals, Vec3::size * 3)!;
	ushort[3] short_indices = { 0, 1, 2 };
	mesh.indices = gpu.upload_indices(&short_indices, ushort::size * 3)!;
	mesh.short_indices = true;
	mesh.build_bvh(positions[..], indices[..]);

	asset.bounds = mesh.bounds;
	mesh.uploaded = true;
	mesh.gltf_mesh = -1;
	mesh.gltf_primitive = -1;
	asset.meshes.push(mesh);

	return self.claim_slot(asset);
}

// ============================================================================
// Teardown
// ============================================================================

<*
 Give back everything the upload put on the device and the CPU-side picking tree
 that goes with it — **and nothing the description owns.**

 The split exists because since G3/S3 a mesh can be given back without ceasing to
 exist. `unload_unused` frees the pieces of a kit nothing draws while the file
 stays open, and what is left has to still be a valid *described* mesh: its name,
 its bounds, its vertex count and its glTF indices, ready to be uploaded again by
 the next node that names it.

 Handles are zeroed rather than merely freed, because "is this on the device"
 is asked by testing them and a freed-but-non-null handle would answer yes.
*>
fn void GpuMesh.release_device(&self, Gpu* gpu)
{
	// Through the deletion queue, so an unload during gameplay costs no stall —
	// `gpu/retire.c3` has the argument and `unload_unused` is the caller it was
	// built for. `retire_memory` answers a stream the mesh never had, so the
	// seven guards this used to carry are one, inside it.
	// 
	// A null `gpu` is a scene-math runtime, where every one of these is already
	// null: there is no device, so there was never an upload.
	if (gpu != null)
	{
		gpu.retire_memory(self.positions);
		gpu.retire_memory(self.indices);
		gpu.retire_memory(self.clusters);
		gpu.retire_memory(self.normals);
		gpu.retire_memory(self.uvs);
		gpu.retire_memory(self.lightmap_uvs);
		gpu.retire_memory(self.colors);
		gpu.retire_memory(self.mask_colors);
		gpu.retire_memory(self.tangents);
		gpu.retire_memory(self.joints);
		gpu.retire_memory(self.weights);
		gpu.retire_memory(self.morph);
	}
	self.positions = { };
	self.indices = { };
	self.clusters = { };
	self.cluster_count = 0;
	self.bounding_sphere = { 0, 0, 0, 0 };
	self.short_indices = false;
	self.normals = { };
	self.uvs = { };
	self.lightmap_uvs = { };
	self.lightmap_generated = false;
	self.colors = { };
	self.mask_colors = { };
	self.tangents = { };
	self.joints = { };
	self.weights = { };
	self.morph = { };
	self.morph_targets = 0;

	// The tree owns its nodes and triangle order, and frees itself.
	if (self.bvh != null)
	{
		self.bvh.free();
		self.bvh = null;
	}
	if (self.hull_positions.len > 0) mem::free(self.hull_positions);
	if (self.hull_triangles.len > 0) mem::free(self.hull_triangles);
	self.hull_positions = { };
	self.hull_triangles = { };
}

<*
 The above, plus the name — for when the slot itself is going away and there will
 be nothing left to describe.

 Separate from `Assets.free` because a primitive that fails partway through
 uploading has to undo its own work before anything else has heard of it.
*>
fn void GpuMesh.free_buffers(&self, Gpu* gpu)
{
	self.release_device(gpu);
	// The layer stack's names and list, which are this mesh's memory exactly as
	// `name` is. The references it held are given back by `release_layers` on the
	// paths that have a live texture table to give them back to; this is the half
	// every path owes, including `Assets.free`, which has already decided to
	// destroy the table wholesale.
	self.free_layers();
	self.free_material();
	if (self.name.len > 0) self.name.free(mem);
	self.name = "";
}

fn void Assets.free(&self, Gpu* gpu)
{
	foreach (&asset : self.assets)
	{
		// A slot already swept by `unload_unused` gave everything back and left
		// its lists zeroed; walking it again would free them twice.
		if (!asset.alive) continue;
		// No texture releases: the shared textures go wholesale below.
		free_asset_memory(gpu, asset);
	}
	self.assets.free();
	self.free_slots.free();

	foreach (&shared : self.textures)
	{
		if (shared.alive) shared.texture.free(gpu);
		if (shared.source.len > 0) shared.source.free(mem);
	}
	self.textures.free();
	self.free_textures.free();

	if (self.has_white)
	{
		// The table's fallback is this white's view; it must not outlive it.
		gpu.texture_table.clear_fallback();
		if (self.white_layers != null) gpu.retire_memory({}, self.white_layers);
		self.white.free(gpu);
		self.has_white = false;
	}

	*self = { };
}
