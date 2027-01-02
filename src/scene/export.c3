<*
 Getting the scene back out: a `.glb` writer over the scene graph.

 One `mesh` per unique asset and one `node` per instance, with materials and
 textures deduplicated by content hash across every source file.

 ## The dedup is the asset system's, not a second one

 The content-hash dedup needs no hashing here at all. `GpuMesh.texture` is
 already an index into `Assets.textures`, which is deduplicated by a hash of the
 *decoded* image across every loaded file — so two kit packs that share an atlas
 already point at one slot, and keying the exported image on that index is that
 dedup, reused. A second hash over the encoded bytes would be a second answer to
 a question already settled, and the two could disagree.

 Geometry is deduplicated the same way, on `(asset, mesh)`, which is the pair the
 renderer buckets on. A thousand walls placed from one kit are a thousand nodes
 over one mesh in the file exactly as they are one draw call in the frame.

 ## Where the vertices come from, and why not from the GPU

 Nothing is read back off the device. Four sources, in this order:

 1. A mesh out of a file is re-read from the file, which is still open —
 `Assets.load` parses the JSON and keeps the stream, so the accessors are
 right there. This is exact: the normals and uvs written out are the bytes
 that were read in.
 2. A generated shape is tessellated again from the `Primitive` the asset kept.
 Thirty-two bytes per asset, against the twenty per vertex that keeping the
 streams would cost every scene whether or not it ever exported.
 3. A terrain is rebuilt from the `Heightfield` on its slot, which the asset keeps
 anyway because `heightAt` is the whole point of the shape. Without this it
 fell through to the hull below and was written with *projected* uvs — a
 terrain has a picking tree like everything else, so the fallback was reached
 and produced coordinates in world units instead of the field's own 0..1.
 4. A convex hull is rebuilt from `hull_positions`/`hull_triangles`, the CPU copy
 the picking tree already holds. Its normals are per face and its vertices are
 split per face, so recomputing them from the triangles gives back exactly
 what `build_convex` produced — including its uvs, which are a per-face planar
 projection and so are recomputed from the face rather than stored.

 ## The rig, recovered from the file rather than from the frame

 A character goes out as a character: JOINTS_0 and WEIGHTS_0 on the vertices, a
 skeleton of nodes, a skin naming them, and the asset's clips as glTF animations
 driving it.

 **None of that can come from the frame**, which is the same exception
 `CUSTOM_materials_layers` makes below and for a stronger version of its reason.
 What the renderer holds at draw time is a table of sampled matrices keyed by one
 integer per copy — `scene/skin.c3` — and there is no way back from a table of
 matrices to a hierarchy, a name or a curve. So the rig is re-read from the source
 document, exactly as the vertices are.

 The consequence is that **the skeleton written is the bind pose, not the pose the
 copy is standing in**. A character mid-stride exports standing, with the stride in
 the file beside it as a clip a viewer can play. That is the one thing this gives
 up, and it is what lets a crowd share one set of keyframes.

 What is per copy and what is shared is decided by glTF and not by preference.
 **A skeleton is per copy**: a reader ignores a skinned mesh node's own transform,
 so a copy is placed by where its joints are, and two copies standing in two places
 cannot share a set of them. The mesh, the inverse bind matrices and the keyframes
 are shared — a clip is written once and given a channel onto each skeleton, so
 a hundred characters cost a hundred channels a bone and not a hundred curves.

 A rig is refused rather than half-written. Vertices with no JOINTS_0, a skin the
 asset does not have, a joint pointing past the node list: each leaves the mesh
 going out in its bind pose exactly as it did before any of this existed, which is
 a character standing still rather than a character inside out.

 ## Blend shapes, and the one channel that carries them per copy

 Morph targets are the geometry's and are written with it — displacements a
 hundred copies share, like the positions they displace. The weights are not:
 `node.weights` is the only per-copy channel glTF has for a morph, since a mesh's
 own weights belong to the shape and so to everything drawing it. Twelve plants at
 twelve growth stages are twelve nodes over one mesh, which is how the frame drew
 them.

 No `mesh.weights` is written at all. glTF's are the shape's defaults and this
 renderer does not read them — `MorphWeights` seeds every copy to zero whatever the
 file said — so writing them back would put a number in the file that the frame
 was not drawn with.

 **A skinned or morphing copy is never batched.** `EXT_mesh_gpu_instancing` has an
 attribute for a transform and one for a colour and none for a pose or a weight,
 and a skinned node's transform is ignored anyway — so a batch of characters would
 be every character in one place wearing one expression. They are written as
 themselves, which costs a node apiece and never a wrong picture.

 ## What is deliberately not in the file

 The export is what the frame shows. Helpers and hidden subtrees are not in it —
 a `.glb` with the debug boxes baked in is a file nobody wants, and a node whose
 subtree is switched off is not part of the picture being exported.

 A `ShaderMaterial` is not exported, and cannot be: it is a shader program, and
 glTF describes surfaces rather than programs. A mesh drawn under one exports
 with the base colour and texture its geometry carries. Nothing is silently
 dropped that a script cannot see — the report names the count.

 A morph *animation* is not in it. A WEIGHTS channel drives a mesh's blend shapes
 through the node the mesh hangs on, and that node is not a joint and so is not in
 any skeleton's map — so what each copy's weights *are* goes into the file and the
 curve that would move them does not.

 Lines are not in it yet. A line mesh has no CPU copy of its vertices
 (`upload_built` skips `build_bvh`, and `build_bvh` is what keeps the copy) and a
 script's `three.lines()` is indistinguishable from a helper, since both draw
 with `LINE_MATERIAL`. Both are fixable and neither is fixed; the format has
 `mode: LINES` waiting.

 ## The scene around the meshes

 A file holding the right geometry still opens wrong if it opens pointing
 somewhere else, unlit. So the camera and the light go in too, as one glTF camera
 and one `KHR_lights_punctual` directional light, each on a node of its own.

 The materials carry `doubleSided` from `material.side`, `KHR_texture_transform`
 from `material.repeat` and `material.offset` — a tiling floor is the most
 ordinary thing a script builds, and its texture would otherwise arrive stretched
 once across the whole surface — and the normal, occlusion, emissive and
 metallic-roughness maps of the material or of its source.

 The metallic-roughness factors go across beside their map, because the specular
 term reads both: the map varies the pair per texel and the factors scale it.

 A material out of a file keeps the file's name for it, and an image the file's
 name for that, both read from the source document.

 ## Material layers, recovered from the file rather than the frame

 `CUSTOM_materials_layers` is the exception to "the export is what the frame
 shows", and it has to be. A layer stack reaches the frame as a *generated*
 `ShaderMaterial`, so under that rule it would be lost like any other program and
 a terrain would come back as a flat quad in its base colour.

 It is written from the source document instead: `Assets.load` keeps the stream
 open, so the material's parsed `layers_ext` is still there, complete and in the
 file's own arrangement. That is lossless where the renderer's own copy is not —
 `GpuLayers` drops the PBR half and the height data, rearranges the masks through
 `hoist_shared_mask`, and exists only after an upload this path never performs.

 A `LayeredMaterial` a script built goes back too, by the other door.
 `js/prelude/layers.js` sends the description across at construction beside the
 shader it generates (`Material.script_layers`), because a shader cannot be read
 back: "this layer multiplies" is a choice of expression by the time the shader
 exists. That path is lossless for its own reason — a script stack has no PBR
 half and no height data to lose, because the JS API refuses both by name. Its
 images have no file behind them, so they are read off the device and encoded.

 The script's stack wins when a node has both, and either kind leaves the
 material counted in `shaded`, because it is still a program glTF cannot hold.
 `layers` is what says the stack itself survived.

 One consequence for the vertices: a layer may take its mask from a vertex colour
 rather than an image, so `COLOR_0` is written whenever the source mesh carried
 one. Without it such a layer would come back naming an attribute the file does
 not have — a mask reading zero, which is a layer that silently vanishes.

 ## Per-copy colour, and the instanced nodes that carry it

 `mesh.color` is per instance and free in the frame — it rides in the `Instance`
 record and is read by `SV_InstanceID`, so a thousand colours are one draw call.
 Core glTF has no per-instance channel at all: a material belongs to a primitive,
 a primitive to a mesh, and a node points at a mesh. Written that way a thousand
 colours are a thousand materials, a thousand `mesh` entries and — on reload — a
 thousand draw calls.

 `EXT_mesh_gpu_instancing` is the channel. One node carries an array of
 transforms and draws its mesh once per entry, and the extension's `attributes`
 dictionary takes application-specific names beside `TRANSLATION`/`ROTATION`/
 `SCALE`, underscore-prefixed by convention. `_COLOR_0` is that: a fourth
 accessor, read by the same instance index, holding what `mesh.color` was.

 A reader that does not know `_COLOR_0` skips the key and gets the transforms and
 the material's own colour — a scene in one colour rather than a scene in the
 wrong place. That is why the tint is not folded into the material here: the
 untinted material *is* the fallback.

 ## What gets collapsed, and what keeps its name

 Sibling nodes drawing the same `(asset, mesh, material)` — the frame's own
 bucket key — are written as one instanced node, but only when there are two or
 more of them. A batch of one is one draw call whichever way it is written, so a
 lone node keeps its name, its place in the tree and its own tinted material.
 What collapses is the mass-produced copy, whose name is `crate.012`.

 The material is in that key and the tint is not, and the two look alike from a
 distance. A tint is `mesh.color`, one `Vec4` per copy, riding in the instance
 array. A material is a blend mode, a cull mode, a UV transform, a map and a
 layer stack, none of which the extension has a channel for and none of which can
 be averaged — so copies that disagree about it are different buckets in the
 frame and different nodes here.

 A node with children of its own is never collapsed: instancing replicates a
 node's mesh, not its subtree. Groups are therefore untouched, and what flattens
 is a run of leaves under one parent, into one node beneath that same parent.

 Instance transforms are relative to the node that carries them, so the instanced
 node sits at identity under the shared parent and each copy's own local TRS goes
 in unchanged. Nothing is baked into world space.

 ## What a mesh is called

 A `mesh` entry drawn by exactly one node is named after that node; one drawn by
 more than one keeps its geometry's name, and what the shape was goes to
 `mesh.extras.geometryName` either way. `name_meshes` is the whole of it, and the
 reasoning — why a shared mesh may not take one owner's name, and why naming
 cannot be allowed to cost a `mesh` entry — is there.

 ## `flatten`, and the case the sibling rule cannot reach

 Copies placed with `asset.instantiate()` are not siblings. Each arrives wrapped
 in a group of its own — that is what an instantiated subtree *is* — so a hundred
 crates from one kit are a hundred groups holding one crate each, and no two
 share a parent.

 Untinted that costs nothing: geometry is deduplicated on `(asset, mesh)` across
 the whole scene regardless of parentage. What it costs is the *tint*, the one
 thing that has to travel per copy: six colours become six materials, six `mesh`
 entries and six buckets.

 `flatten` is the way out, and a parameter rather than the default because it
 trades something real. It abandons the hierarchy: every drawing node is taken in
 *world space*, batched by shape and material wherever it sits, and written as a
 handful of instanced nodes under one root. The groups go, and so do the names of
 the copies inside them. What comes back is the same picture in the same number
 of draw calls, and no longer a scene anybody can navigate in a viewer.

 So: leave it off for a file a person will open, turn it on for a file that is a
 payload.

 ## A world written back: extras, markers and colliders

 A level edited here goes back out as the region file the game reads, so what
 the game reads has to survive. Three things did not.

 **Extras.** A script's `object.extras` lives on the JavaScript object, so the
 prelude hands them over (`ExportExtras`) and each goes on its node verbatim.
 They join the batch key (`ExportTag`): an instanced node holds one extras
 object, so copies that disagree are separate nodes.

 **Markers.** A childless empty is a place — a spawn, an area, a placed piece —
 and is written whether or not it has extras (`is_marker`). Flattened, a group
 with extras leaves a marker at its world placement while its meshes batch.

 **Colliders.** A level with nothing moving has no solver bodies, so the file's
 own colliders are recorded on the nodes placed from them (`Node.file_body`) and
 written as the file stated them (`write_file_collider`). Collider identity is in
 the batch key too, and an instanced node carries one.
*>
module three;

import std::io::file;
import std::math;
import std::math::vector;
import std::collections::list;
import std::collections::map;
import gltf;
import image;
import image::png;
import collision;

excuse EXPORT_HAS_NOTHING_TO_WRITE, EXPORT_PATH_IS_EMPTY;

<*
 What an export encodes its *generated* pictures as.

 Only the generated ones. A texture that came out of a source file is copied
 byte for byte whichever of these is asked for — re-encoding what an artist
 already compressed is the one thing this option must never do — so what this
 chooses between is what happens to a bake, a `DataTexture` and a device
 readback.

 The three are a real trade and not three qualities of the same thing:

 - `PNG` is exact, universal and large, and it is the default because a file
 written by a game is a file that game reloads. Nothing about it can surprise
 a reader.
 - `KTX2_BC7` is what *this* engine wants back: `decode_ktx2_blocks` hands those
 blocks to the device untouched, which is the whole saving. Nobody
 else reads them, because `CUSTOM_texture_ktx2` is our own name.
 - `KTX2_BASIS` is what a stranger reads. ETC1S under `KHR_texture_basisu`,
 which every glTF toolchain implements, at a fifth of BC7's size — and visibly
 lossy, and slow to load back here, since there is no GPU-side transcode. For a
 file leaving the engine rather than one returning to it.
 - `KTX2_UASTC` is the same extension at near-BC7 quality: UASTC 4x4 blocks,
 Zstd supercompressed, which the loader transcodes to BC7 or ASTC without a
 decode. Larger than ETC1S, and the one to pick for a mask, whose values are
 weights and should not move.

 Every compressed kind is written in the texture's own colourspace, so a mask
 (`srgb-linear`) goes out as a linear KTX2 rather than as a picture.
*>
enum ExportTextureFormat
{
	PNG,
	KTX2_BC7,
	KTX2_BASIS,
	KTX2_UASTC,
}


<*
 What one export wrote.

 Reported rather than merely done, for `UnloadReport`'s reason: an agent that
 cannot see the numbers has no way to tell a working export from one that wrote
 an empty scene, and "it produced a file" is not the same claim as "it produced
 the scene".
*>
struct ExportReport
{
	// Distinct `(asset, mesh)` pairs whose vertices were written. The number that
	// should match `stats().uniqueMeshes` for a scene using no per-copy colour.
	uint meshes;
	// `mesh` entries in the document, which is one per `(geometry, material)` pair
	// — the same as `meshes` until two copies of one shape disagree about their
	// colour. See the header.
	uint entries;
	uint materials;
	uint images;
	// Every node written, groups and instanced nodes included. Not one per copy: a
	// batch of a thousand is one entry here and a thousand in `instances`.
	uint nodes;
	// Every copy that draws, counted whether it got a node of its own or a slot in
	// an instanced node's arrays. The number to compare against `stats().instances`.
	uint instances;
	// How many of `nodes` are instanced nodes. Zero for a scene with no two
	// siblings sharing a shape *and* a material, which is how a script tells
	// "instancing did not apply here" from "instancing is not working".
	uint batches;
	// Nodes left out because they were helpers or were switched off.
	uint skipped;
	// Copies drawn under a ShaderMaterial whose shading the file did not keep.
	// 
	// **Narrowed by baking.** Without `bake` this is every copy under a
	// ShaderMaterial, as it has always been. With it, a copy whose body was run and
	// read back is counted in one of the two numbers below instead, and this is
	// what was left: a mesh with no uvs to rasterise into, a body that would not
	// compile as a bake, a submission that did not run.
	uint shaded;
	// Copies whose ShaderMaterial became a `baseColorTexture` — the body was run
	// over the mesh's uv layout and the picture went into the file.
	uint baked_images;
	// Copies whose ShaderMaterial became a `baseColorFactor`. The body was run and
	// its answer over that whole surface was one colour, so an image would have
	// been a megabyte of the same texel. This is also every copy that would have
	// been a flat grey before baking existed.
	uint baked_colors;
	// `CUSTOM_materials_layers` records written, summed over every material that
	// carried a stack. Zero for a scene whose materials are all plain, which is how
	// a script tells "this file had no layers" from "the layers were lost" — the
	// distinction `shaded` alone cannot make, since a layered material reaches the
	// frame as a generated `ShaderMaterial` and is counted there too.
	uint layers;
	// Skeletons written — one per skinned copy, which is what glTF forces rather
	// than what would be tidy. `ExportSkeleton` has the argument.
	uint skins;
	// Joint nodes written, summed over those skeletons. Counted in `nodes` too, so
	// this is how a script tells a scene's own nodes from its rigs'.
	uint bones;
	// Animation clips written. Zero for a file with rigs and no clips, which is a
	// character a script poses itself.
	uint clips;
	// Copies whose morph weights went into the file on their own node. Not how many
	// meshes carry blend shapes — how many copies were wearing one.
	uint morphed;
	// Images written as a compressed KTX2 rather than PNG — BC7 blocks or Basis,
	// whichever the export asked for, because the question it answers is the same
	// for both: how many pictures cost the encode. Which family they are is not in
	// doubt, since one export asks for one of them. Only ever non-zero for an
	// export that asked. Counted apart from `images` because the two answer
	// different questions: how many pictures the file holds, and how many of them
	// were compressed.
	uint compressed_images;
	// Nodes written that draw nothing and stand for a place: a script's empty, a
	// placed piece `flatten` dissolved, a collider with no mesh. Counted in `nodes`.
	uint markers;
	// `KHR_physics_rigid_bodies` colliders written, the file's own and the solver's.
	uint colliders;
	usz bytes;
}

<*
 What a script knows about its scene that the scene graph does not hold, handed
 to an export by whoever calls it.

 `object.extras` lives on the JavaScript object, not on the host node, so the
 prelude collects it at `scene.export` and hands it over as JSON text, written
 verbatim. Everything here is owned.
*>
struct ExportExternalRef
{
	String uri;
	bool instanced;
}

struct ExportExtras
{
	Allocator allocator;
	// A node's `extras` object, keyed by `NodeId.key`.
	HashMap{ulong, String} nodes;
	// A node's glTF 2.1 external asset URI (e.g. "../packs/nature.glb#pine_a"),
	// keyed by `NodeId.key`. When set, the node exports as a `file` reference
	// rather than copying its subtree's meshes and textures.
	HashMap{ulong, ExportExternalRef} external_refs;
	// The file's own root `extras`, one entry per key.
	List{ExportExtra} file;
	// Nodes that held a camera or a light the export writes on a node of its own.
	// One left as a bare marker would add a second `sun` every round trip.
	List{NodeId} stand_ins;
}

// One root `extras` key and its value as JSON text.
struct ExportExtra
{
	String key;
	String json;
}

<*
 @param [&inout] allocator : "Where the copies live"
*>
fn void ExportExtras.init(&self, Allocator allocator)
{
	self.allocator = allocator;
	self.nodes.init(allocator);
	self.external_refs.init(allocator);
	self.file.init(allocator);
	self.stand_ins.init(allocator);
}

fn void ExportExtras.free(&self)
{
	self.nodes.@each(; ulong key, String json)
	{
		json.free(self.allocator);
	};
	self.nodes.free();
	self.external_refs.@each(; ulong key, ExportExternalRef ext)
	{
		ext.uri.free(self.allocator);
	};
	self.external_refs.free();
	foreach (extra : self.file)
	{
		extra.key.free(self.allocator);
		extra.json.free(self.allocator);
	}
	self.file.free();
	self.stand_ins.free();
}

<*
 Give a node its `extras`. Setting it again replaces it.

 @param json : "A JSON object, copied. Empty is none"
 @require json.len == 0 || json[0] == '{' : "extras must be a JSON object"
*>
fn void ExportExtras.set(&self, NodeId id, String json)
{
	if (try old = self.nodes.get(id.key())) old.free(self.allocator);
	if (json.len == 0)
	{
		self.nodes.remove(id.key());
		return;
	}
	self.nodes.set(id.key(), json.copy(self.allocator));
}

<*
 One key of the file's root `extras`.

 @param json : "One JSON value, copied"
 @require key.len > 0 && json.len > 0 : "A key and a value"
*>
fn void ExportExtras.add_file(&self, String key, String json)
{
	self.file.push({ .key = key.copy(self.allocator), .json = json.copy(self.allocator) });
}

<*
 @return "The node's extras as JSON text, or empty. Borrowed"
*>
fn String ExportExtras.of(&self, NodeId id) => self.nodes.get(id.key()) ?? "";

fn void ExportExtras.set_external_ref(&self, NodeId id, String uri, bool instanced = false)
{
	if (try old = self.external_refs.get(id.key())) old.uri.free(self.allocator);
	if (uri.len == 0)
	{
		self.external_refs.remove(id.key());
		return;
	}
	self.external_refs.set(id.key(), { .uri = uri.copy(self.allocator), .instanced = instanced });
}

fn ExportExternalRef ExportExtras.external_ref_entry(&self, NodeId id) => self.external_refs.get(id.key()) ?? {};
fn String ExportExtras.external_ref_of(&self, NodeId id) => self.external_ref_entry(id).uri;

fn bool ExportExtras.stands_in(&self, NodeId id)
{
	foreach (held : self.stand_ins)
	{
		if (held == id) return true;
	}
	return false;
}

<*
 What a copy carries that instancing cannot vary per copy: its `extras` and the
 collider the file gave it.

 Part of the batch key for that reason. One instanced node holds one extras object
 and one collider, so copies that disagree about either are separate batches — a
 walkable floor and an unwalkable one cut from one mesh stay two things.
*>
struct ExportTag @local
{
	// Borrowed from `ExportExtras`.
	String extras;
	// The file body the node carries, or null. Borrowed from its asset.
	AssetBody* body;
	AssetId body_asset;
	// Index into that asset's `bodies`, or -1.
	int body_index;
}

fn bool ExportTag.equals(self, ExportTag other)
{
	if (self.extras != other.extras) return false;
	if (self.body == null || other.body == null) return self.body == other.body;
	if (self.body_asset == other.body_asset && self.body_index == other.body_index) return true;
	return same_collider(self.body, other.body);
}

<*
 Whether two file bodies say the same collider, so copies carrying them can share
 one instanced node.

 By what they state rather than by which body they are: a kit realizes each copy
 of a part as a node of its own, each with its own body, and those still batch. A
 collider whose geometry is another node's is only ever the same as itself.
*>
fn bool same_collider(AssetBody* a, AssetBody* b) @local
{
	if (a.geometry_node != a.gltf_node || b.geometry_node != b.gltf_node) return false;
	if (a.shape != b.shape || a.has_collider != b.has_collider || a.trigger != b.trigger) return false;
	if (a.has_motion || b.has_motion) return false;
	if (a.has_material != b.has_material) return false;
	if (a.has_material && (a.friction != b.friction || a.restitution != b.restitution)) return false;
	if (a.size != b.size || a.radius != b.radius || a.height != b.height) return false;
	if (a.radius_top != b.radius_top || a.radius_bottom != b.radius_bottom) return false;
	if (a.filtered != b.filtered) return false;
	if (!a.filtered) return true;
	return same_names(&a.filter.systems, &b.filter.systems)
		&& same_names(&a.filter.not_colliding, &b.filter.not_colliding)
		&& same_names(&a.filter.colliding_with, &b.filter.colliding_with);
}

fn bool same_names(List{String}* a, List{String}* b) @local
{
	if (a.len() != b.len()) return false;
	foreach (i, name : *a)
	{
		if (name != (*b)[i]) return false;
	}
	return true;
}

// Where a mesh's vertices ended up in the document, so a second node naming the
// same `(asset, mesh)` references them rather than writing them again.
struct ExportGeometry @local
{
	AssetId asset;
	uint mesh;
	int positions;
	int normals;
	int uvs;
	// COLOR_0, or -1. Only a mesh re-read out of a file can have one.
	int colors;
	// COLOR_1 dedicated layer-mask stream, or -1.
	int mask_colors;
	int indices;
	// JOINTS_0 and WEIGHTS_0, or -1 apiece. A rig is only reachable on the stream
	// path — a generated shape has no joints and a hull lost them — and both have
	// to be there or neither is written: a skin over vertices that name no joints
	// is a claim the geometry does not back.
	int joints;
	int skin_weights;
	// The primitive's morph targets, in the file's own order. Written here with the
	// rest of the geometry because that is what they are: displacements a hundred
	// copies share, exactly like the positions they displace. Owned.
	List{ExportMorphTarget} targets;
}

// One morph target's accessors. The order of these inside `ExportGeometry.targets`
// is the addressing — a weight names a target by index and by nothing else.
struct ExportMorphTarget @local
{
	int positions;
	// NORMAL, or -1 for a target that leaves the base mesh's normals alone. Which
	// is a real choice an author makes, not a gap: `scene/morph.c3` has why nothing
	// recomputes them.
	int normals;
}

<*
 One skinned copy's own skeleton, and the map from the asset's nodes to it.

 **One per copy, and that is forced rather than chosen.** glTF says a skinned
 mesh node's own transform is ignored — a copy is placed by where its joints are —
 so two copies standing in two places cannot share one set of joint nodes the way
 they share one set of vertices. The mesh, the accessors and the inverse bind
 matrices are still written once between them; it is the nodes that multiply.

 The map outlives the walk because the clips are written through it: a channel
 names an asset node, and every skeleton wearing that rig answers with a
 different document node.
*>
struct ExportSkeleton @local
{
	AssetId asset;
	uint skin;
	// Asset node index to document node index, or -1 for a node this skeleton had
	// no reason to write. Owned.
	int[] map;
}

// One skin's inverse bind matrices, written once however many copies wear it.
// They belong to the rig and not to the copy, which is the half of a skeleton
// that *can* be shared — see `ExportSkeleton` for the half that cannot.
struct ExportBind @local
{
	AssetId asset;
	uint skin;
	uint accessor;
}

<*
 Everything about a node that decides which glTF material it needs.

 The whole of it is the dedup key, which is why it is one struct rather than
 eight arguments to `material_for`. Every field here is something two nodes can
 disagree about while agreeing on all the others, and each one left out of the
 key would collapse two materials into one and give both whichever was walked
 first. `transparent` is the oldest example — an opaque wall that comes back
 see-through, or glass that comes back solid, depending on walk order — and
 `double_sided`, `uv_transform` and the two stack identities fail the same way.

 The identities are indices rather than resolved contents deliberately: two nodes
 naming one material of one asset have the same maps and the same layers by
 construction, so comparing them field by field would be a deep compare to answer
 a question two integers already answer.
*>
struct ExportSurface @local
{
	// The source document's material name, or empty for a material no file
	// named. Borrowed from the asset's document. In the key, so two of a file's
	// materials stay two however alike they are, while every copy of one material
	// still shares one name and so one entry.
	String name;
	float[4] base_color;
	// The document's texture index, or -1. Named for what it identifies rather
	// than for the array it indexes, because the image and the texture are
	// one-to-one here — see `ExportImage`.
	int texture;
	// `material.repeat` and `material.offset`, as `Material.uv_transform` holds
	// them: xy is the repeat, zw the offset. `UV_IDENTITY` for a material that
	// never set one, which writes no `KHR_texture_transform` at all.
	float[4] uv_transform;
	// `Material.surface` — x roughness, y metalness, z reflectance, w unused.
	// 
	// glTF carries the first two directly and has no word for the third, so the
	// reflectance is here for the dedup key rather than for the writer: two
	// materials that differ only in it are two materials here and would otherwise
	// collapse into one on the way out.
	float[4] surface;
	bool transparent;
	// Whether the base colour map has texels the body discarded, which makes this
	// material `MASK` rather than `OPAQUE`. Only a bake sets it: the alpha of an
	// imported image is the artist's and glTF already carried it.
	bool cutout;
	// `material.side` — `DoubleSide` is the only one glTF has a word for, and the
	// two single-sided values differ in which face they keep, which glTF cannot say
	// at all. `FrontSide` and `BackSide` therefore both write `false`.
	bool double_sided;
	// The four core maps, already resolved to this document's texture indices
	// rather than named by where they came from.
	//
	// That is the difference between a key that dedups and one that does not. Two
	// source materials of two different files can name two different images whose
	// bytes are identical; `ExportImage` collapses those to one exported texture,
	// and a key holding the source material's *index* would then keep two glTF
	// materials that are byte-for-byte the same.
	gltf::WriteTextureRef normal;
	gltf::WriteTextureRef occlusion;
	gltf::WriteTextureRef emissive;
	gltf::WriteTextureRef metallic_roughness;
	float[3] emissive_factor;
	// The `CUSTOM_materials_layers` stack, named by where it was read from: the
	// asset, and the index of the material inside that asset's own document.
	// `NO_ASSET`/-1 for a material whose file carried no stack, not even a `base`.
	// 
	// An identity rather than a resolved value, because a stack is a list of
	// eighteen-field records and two nodes naming one material of one asset have
	// the same layers by construction.
	AssetId layers_asset;
	int layers_material;
	// The `MeshPass.materials` index of the `three.LayeredMaterial` this draws
	// with, or -1. Its stack and its base normal map win over the source
	// document's — `script_material_index` argues why.
	int script_material;
}

fn bool ExportSurface.equals(self, ExportSurface other)
{
	if (self.texture != other.texture || self.name != other.name) return false;
	if (self.transparent != other.transparent || self.double_sided != other.double_sided) return false;
	if (self.cutout != other.cutout) return false;
	if (!self.normal.same_as(other.normal)) return false;
	if (!self.occlusion.same_as(other.occlusion)) return false;
	if (!self.emissive.same_as(other.emissive)) return false;
	if (!self.metallic_roughness.same_as(other.metallic_roughness)) return false;
	if (self.layers_material != other.layers_material) return false;
	if (self.script_material != other.script_material) return false;
	if (self.layers_material >= 0 && !(self.layers_asset == other.layers_asset)) return false;
	for (usz i = 0; i < 3; i++)
	{
		if (self.emissive_factor[i] != other.emissive_factor[i]) return false;
	}
	for (usz i = 0; i < 4; i++)
	{
		if (self.base_color[i] != other.base_color[i]) return false;
		if (self.uv_transform[i] != other.uv_transform[i]) return false;
		if (self.surface[i] != other.surface[i]) return false;
	}
	return true;
}

// One written material, and the surface it was written for.
struct ExportMaterial @local
{
	ExportSurface key;
	uint material;
}

<*
 A run of sibling nodes drawing one shape with one material, to be written as a
 single instanced node.

 Keyed on `(asset, mesh, material)`, which is `Scene.Bucket`'s key. That is the
 point: a batch is the file's word for what the frame calls a bucket, so a run
 that is one draw call in the frame is one instanced node in the document and one
 bucket again when the file is read back.

 Keying on `(asset, mesh)` alone — on the argument that the material follows from
 the mesh — is wrong the moment a node can name a material of its own:
 `surface_for` reads the *node's* material for its opacity, blend mode, cull
 mode, UV transform, layer stack and map, and every one of those is a thing two
 siblings can disagree about while drawing one mesh. The batch would be written
 with `members[0]`'s material and the rest would inherit it: a wall and a window
 cut from one pane mesh export as two copies of whichever was added first —
 right in the count, right in the instance total, and wrong in the viewer.

 A run that splits here is not a run that lost anything: two materials over one
 mesh are two buckets in the frame already, and writing them as two instanced
 nodes sharing one set of geometry accessors is the same two draw calls back.
*>
struct ExportBatch @local
{
	AssetId asset;
	uint mesh;
	// `Node.material` — the `MeshPass.materials` index, not the document's. A
	// resolved surface would dedup two identical materials into one batch and this
	// does not, which is a split that costs a node and never a wrong colour.
	// `surface_for` is a `.glb` read and an image encode deep; running it during
	// batching to save a node is the wrong trade.
	uint material;
	// Whether this batch refuses company. A skinned or morphing copy is written as
	// itself — `collapsible` says why — and in the flattened walk, where there is no
	// `collapsible` to consult, that refusal is this flag: `batch_of` never matches
	// one, so nothing accumulates into it and it stays a batch of one.
	bool solo;
	ExportTag tag;
	List{NodeId} members;
}

// A mesh written for a collider alone, and its `mesh` entry.
struct ExportCollisionMesh @local
{
	AssetId asset;
	uint mesh;
	uint entry;
}

// One `(geometry, material)` pair, and the `mesh` entry that is that pair.
struct ExportEntry @local
{
	uint geometry;
	int material;
	uint entry;
	// Who draws it, for `name_meshes`. `owner` is the first node to reach this
	// entry and `alone` says it is still the only one — cleared by a second
	// node arriving and by the batch that stands for many at once.
	NodeId owner;
	bool alone;
}

// The device texture slot an exported image came from. `GpuMesh.texture` is
// already content-deduplicated across every loaded file, so this key *is* the
// content hash — see the header.
struct ExportImage @local
{
	int device;
	// The document's *texture* index rather than its image index, because that is
	// what a material references. glTF splits the two so one image can be sampled
	// two ways; nothing here samples anything two ways, so the image and the
	// texture are one-to-one and one memo covers both.
	uint texture;
}

<*
 An image a material *layer* named, keyed on where it sits in the source document
 rather than on a device slot.

 A second key beside `ExportImage.device`, and it has to be. A layer's images are
 read straight out of the file the layer was read out of, so on this path there
 is no device slot to key on: a layer that was never uploaded has none, and one
 that was has a slot the exporter cannot walk back to an image index.

 The consequence is that an image named both as a mesh's base colour map and as a
 layer's mask is written into the file twice. That is the answer the renderer
 gives too — `Assets` uploads it twice, once as `SRGB` and once as `LINEAR`,
 because a picture and a weight are not the same image even when they are the
 same bytes.
*>
struct ExportLayerImage @local
{
	AssetId asset;
	int image;
	uint texture;
}

<*
 What running one material's body over one mesh came back with.

 Keyed on `(asset, mesh, material)` and, for a body whose answer depends on where
 the surface is, on the placement as well — `Exporter.bake_for` decides which, and
 `render/bake.c3` has why the shared case is not optional.

 Three outcomes, and the memo holds all three so that a bake which came to
 nothing is not attempted again for every copy: an image, one colour, or nothing
 at all.
*>
struct ExportBake @local
{
	AssetId asset;
	uint mesh;
	uint material;
	// The placement, or `NO_NODE` when one answer serves every copy.
	NodeId node;
	// The document's texture index, or -1 for the other two outcomes.
	int texture;
	// The average of what was baked, linear, which is the answer when `texture` is
	// -1 and `baked` is true. White otherwise, so a caller that multiplies by it
	// unconditionally is multiplying by the identity.
	float[3] color;
	// Whether the body ran and anything came back. False is a material the file
	// still loses, and `ExportReport.shaded` is where it is counted.
	bool baked;
	// Whether some texel came back transparent — a triangle the layout does not
	// cover, or a `discard`. `ExportSurface.cutout` is what it becomes.
	bool cutout;
}

// How close every texel of a bake has to be to their mean before the answer is
// written as a colour rather than as an image, in 0..255 per channel.
// 
// Not zero, because a body that is one colour in the arithmetic is not always one
// colour after a filtered texture sample and a round trip through eight bits. Not
// large either: at 4 the whole point is to catch the flat case, and a gradient
// worth exporting is worth an image.
const int BAKE_FLAT_TOLERANCE @local = 4;

// A light's intensity as the file states it, in Watts, per unit of this
// renderer's: the inverse of the importer's division. See `write_light`.
const float WATTS_PER_DIRECTIONAL @local = (float)math::PI;
const float WATTS_PER_POINT @local = (float)(4.0 * math::PI * math::PI);

// Everything one export is part-way through, so the walk can be a plain
// recursive function rather than a closure over nine locals.
struct Exporter @local
{
	MeshPass* pass;
	// The scene being written, which need not be the one on screen.
	Scene* scene;
	gltf::GltfBuilder* out;
	List{ExportGeometry} geometry;
	List{ExportMaterial} materials;
	List{ExportEntry} entries;
	List{ExportImage} images;
	List{ExportLayerImage} layer_images;
	// The rigs, filled during the walk and read after it: the clips cannot be
	// written until every copy that wears them has been placed.
	List{ExportSkeleton} skeletons;
	List{ExportBind} binds;
	// The bake, when one was asked for and a device answered. False for every
	// export that did not ask, and then nothing on the bake path costs anything.
	bool baking;
	MaterialBaker baker;
	List{ExportBake} bakes;
	// The collider-only meshes written so far — see `collision_mesh`.
	List{ExportCollisionMesh} collision_meshes;
	// One bake's pixels, allocated once and reused: they are `size * size * 4`
	// bytes and every bake fills all of them.
	char[] texels;
	// What to encode generated textures as. A source file's own bytes are copied
	// whatever this says — re-encoding what an artist already compressed is the
	// one thing this option must not do.
	ExportTextureFormat textures;
	// What is being exported: the scene root, or the subtree `root` named.
	NodeId top;
	// The caller's extras, or null for an export that has none.
	ExportExtras* extras;
	ExportReport report;
}

<*
 Writes a scene to a `.glb`.

 @param [&inout] scene : `The scene to write, active or not. Its lights go in with it; the camera is the renderer's, which every scene shares.`
 @param path : `Where to write. The extension is not inspected; the bytes are always a binary glTF.`
 @param flatten : `Collapse every copy of a shape into one instanced node in world space, giving up the hierarchy and the copies' names to do it. See the header.`
 @param bake : `Texels a side to run each ShaderMaterial's body into, or 0 to write the file the way it always was. Needs a device; without one the export still happens and the report says so through shaded. See render/bake.c3.`
 @param textures : `What to encode generated textures as. Minutes rather than seconds for a large scene either way it compresses — a build step. Source files are copied unchanged whichever is chosen. See ExportTextureFormat.`
 @param root : `The subtree to write, at its world transform, or NO_NODE for the whole scene.`
 @param camera : `Whether the scene's camera goes in.`
 @param light : `Whether the scene's lights go in.`
 @param [in] extras : `The script's extras, per node and for the file, or null.`
 @return ? EXPORT_PATH_IS_EMPTY : `No path was given.`
 @return ? EXPORT_HAS_NOTHING_TO_WRITE : `Nothing in the scene draws or marks a place — an empty scene, or one holding only helpers and hidden subtrees.`
*>
fn ExportReport? MeshPass.export_scene(
	&self,
	Scene* scene,
	String path,
	bool flatten = false,
	uint bake = 0,
	ExportTextureFormat textures = ExportTextureFormat.PNG,
	NodeId root = NO_NODE,
	bool camera = true,
	bool light = true,
	ExportExtras* extras = null
)
{
	if (path.len == 0) return EXPORT_PATH_IS_EMPTY~;
	// The root is written at its world transform, and an export is not a frame.
	scene.update_world_matrices();

	gltf::GltfBuilder builder = gltf::builder(mem);
	defer builder.free();
	builder.generator = "three.c3";

	Exporter state = {
		.pass = self,
		.scene = scene,
		.out = &builder,
		.textures = textures,
		.top = root.is_set() && scene.node(root) != null ? root : scene.root,
		.extras = extras,
	};
	state.geometry.init(mem, 16);
	state.materials.init(mem, 8);
	state.entries.init(mem, 16);
	state.images.init(mem, 8);
	state.layer_images.init(mem, 8);
	state.bakes.init(mem, 4);
	state.collision_meshes.init(mem, 4);
	state.skeletons.init(mem, 2);
	state.binds.init(mem, 2);
	defer
	{
		foreach (&written : state.geometry) written.targets.free();
		foreach (&skeleton : state.skeletons) free(skeleton.map);
		state.skeletons.free();
		state.binds.free();
		state.geometry.free();
		state.materials.free();
		state.entries.free();
		state.images.free();
		state.layer_images.free();
		state.bakes.free();
		state.collision_meshes.free();
		if (state.baking)
		{
			state.baker.free();
			free(state.texels);
		}
	}

	if (bake > 0)
	{
		if (bake < BAKE_SIZE_MIN) bake = BAKE_SIZE_MIN;
		if (bake > BAKE_SIZE_MAX) bake = BAKE_SIZE_MAX;
		// A bake reads `Node.world`, and an export is not a frame: a script that
		// built a scene and never rendered has never run the walk that fills them.
		// `flatten_scene` makes the same call a moment later and it costs nothing the
		// second time — `Scene.matrices_current` turns the traversal into a compare.
		scene.update_world_matrices();
		// A runtime with no device writes the file without baking rather than
		// refusing to write it. That is the same call every other optional stage
		// here makes: a feature that could not run is a file without it, never a
		// file that does not happen. `ExportReport.shaded` is what says so.
		MaterialBaker? opened = self.open_baker(bake);
		if (try opened)
		{
			state.baker = opened;
			state.baking = true;
			state.texels = mem::new_array(char, state.baker.bytes());
		}
	}

	// The root goes in as a node of its own rather than having its children
	// hoisted, because a Scene is an Object3D here — moving it moves everything,
	// and hoisting would drop that transform on the floor. Flattened, that
	// transform is already inside every world matrix, so the root written there is
	// at identity instead.
	int written = flatten ? state.flatten_scene()! : state.walk(state.top)!;
	if (written < 0) return EXPORT_HAS_NOTHING_TO_WRITE~;
	builder.add_root((uint)written);

	if (state.report.instances == 0 && state.report.markers == 0) return EXPORT_HAS_NOTHING_TO_WRITE~;
	if (extras != null)
	{
		foreach (extra : extras.file) builder.set_extra_json(extra.key, extra.json);
	}

	// After the walk, for the same reason the animations are: what a mesh should
	// be called depends on how many nodes turned out to draw it.
	state.name_meshes();

	// After the walk, because a clip is written once and given a channel per copy
	// wearing it — so it has to know every copy first.
	state.write_animations();

	// After the scene and only when there was one to write: a file with nothing in
	// it should be refused above rather than come back holding a camera and a light
	// pointed at nothing.
	if (camera) state.write_camera();
	if (light) state.write_light();

	builder.save_glb(path)!;
	// The file's size rather than the blob's, so the number reported is the one a
	// script sees on disk — the JSON chunk and the header are most of a small
	// export and none of a large one.
	state.report.bytes = (usz)file::get_size(path)!;
	return state.report;
}

<*
 One node and its subtree, depth first.

 @return `The document's node index, or -1 for a subtree that contributed nothing and should not be linked.`
*>
fn int? Exporter.walk(&self, NodeId id)
{
	Node* node = self.scene.node(id);
	if (node == null) return -1;

	// The two exclusions, and both are the same rule: the file is what the frame
	// shows. A helper is drawn over the scene rather than in it, and a subtree that
	// is switched off is not being looked at.
	if (is_line_material(node.material) || !node.visible)
	{
		self.report.skipped++;
		return -1;
	}

	String ext_uri = self.external_ref_of(id);
	if (ext_uri.len > 0)
	{
		Vec3 position        = node.position;
		Quaternionf rotation = node.rotation;
		Vec3 scale           = node.scale;
		if (id == self.top && id != self.scene.root) decompose(node.world, &position, &rotation, &scale);

		uint fidx    = self.out.add_file(ext_uri, external_ref_label(ext_uri));
		uint written = self.out.add_node(node.name, -1, -1, position, rotation, scale);
		self.out.set_node_file(written, fidx);
		self.write_extras(id, written);
		self.report.nodes++;
		self.report.instances++;
		return (int)written;
	}

	int entry = -1;
	// A collision proxy is a shape and not a picture — the file is what the frame
	// shows, and the frame does not show it. The *node* is still written, because
	// its collider and whatever hangs off it are worth keeping.
	if (node.asset.is_set() && !node.collision_only && self.pass.assets.mesh(node.asset, node.mesh) != null)
	{
		// Tinted: this node is written as itself, so its colour has nowhere to go
		// but its material. A copy that ends up in a batch takes the other path.
		entry = self.mesh_entry(id, node, node.color, false)!;
	}

	// A node's own children may all have dropped out; it is still written when it
	// draws, and dropped when it does not, so an exported document has no groups
	// standing over nothing. A marker is the exception — see `is_marker`.
	//
	// Heap-backed rather than `tmem`: this recurses, and a temp allocation per
	// level of a deep hierarchy is not freed until the enclosing pool exits —
	// which for a caller that opened none is never.
	List{uint} children;
	children.init(mem, node.children.len() > 0 ? node.children.len() : 1);
	defer children.free();
	self.place_children(node, &children)!;

	if (entry < 0 && children.len() == 0)
	{
		// Not counted as skipped: nothing was left out, there was nothing there.
		if (!self.has_body(id, node) && !self.is_marker(id, node)) return -1;
		self.report.markers++;
	}

	// The subtree being exported goes where it stands in the world: its parent is
	// not in the file to place it.
	Vec3 position        = node.position;
	Quaternionf rotation = node.rotation;
	Vec3 scale           = node.scale;
	if (id == self.top && id != self.scene.root) decompose(node.world, &position, &rotation, &scale);

	int written = self.draw_node(id, node, entry, position, rotation, scale, &children)!;

	if (entry >= 0)
	{
		self.report.instances++;
		self.count_shading(id, false);
	}
	return written;
}

<*
 Writes a node's children into `into`, as instanced nodes where they repeat.

 Two passes over the same list. The first sorts the collapsible children into
 batches by the shape they draw; the second walks the children in order and, at
 the position of a batch's *first* member, writes that batch instead. A batch is
 therefore emitted where its copies began rather than appended after everything
 else, so document order still tracks the order things were added to the scene.

 A batch of one is not a batch. It falls through to `walk` and is written as an
 ordinary node with its own name and its own tinted material, which costs no draw
 call.

 A shape whose vertices cannot be written never forms a batch at all, so its
 nodes go through `walk` and drop out there. That is what the `geometry_for` call
 in the first pass is for, and it is not wasted work: the accessors it writes are
 the ones the batch is about to reference.
*>
fn void? Exporter.place_children(&self, Node* node, List{uint}* into)
{
	// Heap-backed for `walk`'s reason: this is inside the recursion.
	List{ExportBatch} batches;
	batches.init(mem, 4);
	defer
	{
		foreach (&batch : batches) batch.members.free();
		batches.free();
	}

	foreach (child : node.children)
	{
		Node* copy = self.collapsible(child);
		if (copy == null) continue;

		ExportTag tag = self.tag_of(child, copy);
		int index = batch_of(&batches, copy.asset, copy.mesh, copy.material, tag);
		if (index < 0)
		{
			if (self.geometry_for(copy.asset, copy.mesh)! < 0) continue;
			ExportBatch fresh = { .asset = copy.asset, .mesh = copy.mesh, .material = copy.material, .tag = tag };
			fresh.members.init(mem, 8);
			batches.push(fresh);
			index = (int)batches.len() - 1;
		}
		batches.get_ref((usz)index).members.push(child);
	}

	foreach (child : node.children)
	{
		Node* copy = self.collapsible(child);
		int index  = copy == null ? -1 : batch_of(&batches, copy.asset, copy.mesh, copy.material, self.tag_of(child, copy));
		if (index >= 0)
		{
			ExportBatch* batch = batches.get_ref((usz)index);
			if (batch.members.len() > 1)
			{
				if (batch.members[0] != child) continue;
				int built = self.instanced_node(batch, false)!;
				if (built >= 0) into.push((uint)built);
				continue;
			}
		}

		int built = self.walk(child)!;
		if (built >= 0) into.push((uint)built);
	}
}

<*
 Whether this node is a copy that may be folded into an instanced node.

 Returns the node itself rather than a bool, because every caller wants it and
 looking it up twice is the kind of double lookup that goes out of step.

 The exclusions are `walk`'s two — a helper, and a subtree switched off — plus
 the two instancing adds: a node with children cannot collapse, because
 instancing replicates a mesh and not a subtree, and a node with no mesh has
 nothing to instance. `walk` still applies its own, so a hidden child reaching it
 by this returning null is counted as skipped exactly once.

 @return `The node, or null if it has to be written as itself.`
*>
fn Node* Exporter.collapsible(&self, NodeId id)
{
	Node* node = self.scene.node(id);
	if (node == null) return null;
	if (is_line_material(node.material) || !node.visible) return null;
	if (self.external_ref_of(id).len > 0) return null;
	if (node.children.len() > 0) return null;
	if (!node.asset.is_set()) return null;
	// A collision proxy is not drawn, so it is not a copy of anything; its owner
	// writes the collider. `walk` drops it.
	if (node.collision_only) return null;
	if (self.pass.assets.mesh(node.asset, node.mesh) == null) return null;
	// Two more the instancing block cannot hold. A skinned copy is placed by where
	// its joints are and not by its own transform — glTF says a skinned node's is
	// ignored — so folding a hundred characters into one node would draw them all
	// in one place. A morphing copy carries weights, and
	// `EXT_mesh_gpu_instancing` has an attribute for a transform and one for a
	// colour and none for those. Both are written as themselves, which costs a
	// node apiece and never a wrong picture.
	if (node.skin >= 0) return null;
	if (self.scene.morph_weights(id).len > 0) return null;
	// A solver body is one node's, with its own motion: the extension has no
	// per-copy channel for one.
	if (self.scene.physics.body_for(id) != null) return null;
	return node;
}

// The batch drawing this shape with this material and tag, or -1. A linear scan:
// the count is the number of *distinct buckets* among one node's children, which
// is single digits in a scene anybody wrote and stays single digits in one a
// script generated — a thousand crates in six colours are six.
fn int batch_of(List{ExportBatch}* batches, AssetId asset, uint mesh, uint material, ExportTag tag) @local
{
	foreach (i, &known : batches)
	{
		if (known.solo) continue;
		if (known.asset == asset && known.mesh == mesh && known.material == material && known.tag.equals(tag)) return (int)i;
	}
	return -1;
}

// The node's extras, or empty.
fn String Exporter.extras_of(&self, NodeId id) => self.extras == null ? "" : self.extras.of(id);

// The node's external glTF 2.1 URI, or empty.
fn String Exporter.external_ref_of(&self, NodeId id) => self.extras == null ? "" : self.extras.external_ref_of(id);

// A short human-readable label for a `files` entry: the `#fragment` if present,
// otherwise the filename without directory.
fn String external_ref_label(String uri) @local
{
	sz hash = -1;
	sz slash = -1;
	for (sz i = 0; i < uri.len; i++)
	{
		if (uri[i] == '#' && hash < 0) hash = i;
		if (hash < 0 && (uri[i] == '/' || uri[i] == '\\')) slash = i;
	}
	if (hash >= 0 && hash + 1 < uri.len) return uri[hash + 1..];
	return slash >= 0 && slash + 1 < uri.len ? uri[slash + 1..] : uri;
}

<*
 The body the file gave this node, or null.

 Checked against the asset rather than trusted, because a node outlives nothing
 it names here: an asset unloaded under a group that only carried its collider
 leaves an index into a slot somebody else now holds.
*>
fn AssetBody* Exporter.file_body(&self, Node* node)
{
	if (node.file_body < 0) return null;
	Asset* asset = self.pass.assets.slot(node.file_body_asset);
	if (asset == null || node.file_body >= asset.bodies.len()) return null;
	return &asset.bodies[(sz)node.file_body];
}

fn ExportTag Exporter.tag_of(&self, NodeId id, Node* node)
{
	AssetBody* body = self.file_body(node);
	return {
		.extras = self.extras_of(id),
		.body = body,
		.body_asset = body != null ? node.file_body_asset : NO_ASSET,
		.body_index = body != null ? node.file_body : -1,
	};
}

fn bool Exporter.has_body(&self, NodeId id, Node* node)
{
	return self.scene.physics.body_for(id) != null || self.file_body(node) != null;
}

<*
 Whether a node that draws nothing and holds nothing is still worth a node.

 **A childless empty is a marker**: a spawn point, a placed piece, an area whose
 scale is its size. It is a place in the world and nothing else, so it is kept
 whether or not it has extras — a spawn is found by name. A group whose children
 all dropped out is still dropped, unless it has extras to say.

 Three are not markers: the subtree being exported, which would be a file of
 nothing; a collision proxy, whose owner writes its collider; and a node that held
 a camera or light the export writes on a node of its own.
*>
fn bool Exporter.is_marker(&self, NodeId id, Node* node)
{
	if (id == self.top || node.collision_only || node.asset.is_set()) return false;
	bool said = self.extras_of(id).len > 0;
	if (node.children.len() > 0) return said;
	return said || self.extras == null || !self.extras.stands_in(id);
}

<*
 Writes a node's extras, when it has any.
*>
fn void Exporter.write_extras(&self, NodeId id, uint written)
{
	String json = self.extras_of(id);
	if (json.len > 0) self.out.set_node_extras(written, json);
}

<*
 Writes one batch as a single node drawing its mesh once per member.

 The node itself is at identity: instance transforms are relative to it, and it
 sits where the copies' shared parent already is, so each member's own local TRS
 goes into the arrays untouched.

 `TRANSLATION` is always written, even for the pathological batch whose copies
 are all in the same place. It is what carries the instance count — the extension
 has no length field of its own — and a reader that finds no attribute it
 recognises has been handed a node that draws an unknown number of times.
 `ROTATION`, `SCALE` and `_COLOR_0` are written only when some member differs
 from the identity, which keeps the ordinary case at twelve bytes each rather
 than forty-four.

 @param world : `Whether to take each copy's world transform rather than its local one. What a flattened export needs, because its copies no longer share a parent to be relative to.`
 @return `The document's node index, or -1 if the mesh entry could not be written.`
*>
fn int? Exporter.instanced_node(&self, ExportBatch* batch, bool world)
{
	Node* first = self.scene.node(batch.members[0]);
	// Untinted, deliberately: the material is what a reader without `_COLOR_0`
	// falls back to, so it has to be the shape's own colour rather than the first
	// copy's. The tints go in the array below.
	// 
	// Reading it off `members[0]` is exact rather than a sample, because the batch
	// key holds the material: every member resolves to the same surface.
	int entry   = self.mesh_entry(batch.members[0], first, NO_TINT, true)!;
	if (entry < 0) return -1;

	sz count = batch.members.len();
	List{Vec3} translations;
	List{Vec4} rotations;
	List{Vec3} scales;
	List{Vec4} colors;
	translations.init(mem, count);
	rotations.init(mem, count);
	scales.init(mem, count);
	colors.init(mem, count);
	defer
	{
		translations.free();
		rotations.free();
		scales.free();
		colors.free();
	}

	bool turned  = false;
	bool resized = false;
	bool tinted  = false;
	foreach (member : batch.members)
	{
		Node* copy = self.scene.node(member);

		Vec3 position        = copy.position;
		Quaternionf rotation = copy.rotation;
		Vec3 scale           = copy.scale;
		if (world) decompose(copy.world, &position, &rotation, &scale);

		translations.push(position);
		rotations.push({ rotation.v[0], rotation.v[1], rotation.v[2], rotation.v[3] });
		scales.push(scale);
		colors.push({ copy.color[0], copy.color[1], copy.color[2], copy.color[3] });

		if (rotation.v[0] != 0 || rotation.v[1] != 0 || rotation.v[2] != 0 || rotation.v[3] != 1) turned = true;
		if (scale.x != 1 || scale.y != 1 || scale.z != 1) resized = true;
		if (copy.color[0] != 1 || copy.color[1] != 1 || copy.color[2] != 1 || copy.color[3] != 1) tinted = true;
	}

	gltf::WriteAttribute[4] attributes;
	usz used = 0;
	attributes[used++] = { .name = "TRANSLATION", .accessor = self.out.add_vec3(translations.array_view()) };
	if (turned) attributes[used++] = { .name = "ROTATION", .accessor = self.out.add_vec4(rotations.array_view()) };
	if (resized) attributes[used++] = { .name = "SCALE", .accessor = self.out.add_vec3(scales.array_view()) };
	if (tinted) attributes[used++] = { .name = "_COLOR_0", .accessor = self.out.add_vec4(colors.array_view()) };

	GpuMesh* mesh = self.pass.assets.mesh(batch.asset, batch.mesh);
	uint written  = self.out.add_node(mesh.name, entry, -1);
	self.out.add_instancing(written, attributes[:used]);
	// Shared by every member, which is what the tag in the key guarantees. A reader
	// hands each copy the node's extras and one collider apiece.
	if (batch.tag.extras.len > 0) self.out.set_node_extras(written, batch.tag.extras);
	AssetBody* body = self.file_body(first);
	if (body != null) self.write_file_collider(first.file_body_asset, body, written, entry);

	self.report.nodes++;
	self.report.batches++;
	foreach (member : batch.members)
	{
		self.report.instances++;
		self.count_shading(member, true);
	}
	return (int)written;
}

<*
 The whole scene as a handful of instanced nodes in world space.

 `walk`'s alternative, and the header says when to want it. Everything that draws
 is gathered by shape, wherever it sits in the tree, and written under one root
 that is deliberately at *identity*: the scene root's own transform is already
 inside every world matrix, and writing it again would apply it twice.

 The world matrices are recomputed first. `Node.world` is only valid after the
 walk that fills it, and an export is not a frame — a script that builds a scene
 and exports it without ever rendering has never run that walk. This is the same
 call the renderer makes, so a scene that *was* up to date pays a traversal and
 changes by nothing.

 A shape with one copy is still written as an ordinary node rather than a batch
 of one, keeping its name and its tinted material. Its transform is the world one,
 because there is no longer a parent to be relative to.

 **A placed piece leaves a marker behind.** The groups go, and a group with
 extras is the one thing a group says that its meshes do not: what was placed
 there. So it becomes a node that draws nothing, at its world placement, carrying
 its extras, while its meshes batch with everything else. A childless empty is a
 marker the same way. The root carries the subtree's own extras.

 @return `The document's root node index, or -1 for a scene with nothing to write.`
*>
fn int? Exporter.flatten_scene(&self)
{
	List{ExportBatch} batches;
	batches.init(mem, 8);
	List{NodeId} markers;
	markers.init(mem, 8);
	List{NodeId} ext_singles;
	ext_singles.init(mem, 16);
	List{ExternalBatch} ext_batches;
	ext_batches.init(mem, 4);
	defer
	{
		foreach (&batch : batches) batch.members.free();
		batches.free();
		markers.free();
		ext_singles.free();
		foreach (&eb : ext_batches) eb.members.free();
		ext_batches.free();
	}
	self.gather(self.top, &batches, &markers, &ext_singles, &ext_batches)!;

	List{uint} children;
	children.init(mem, batches.len() + markers.len() + ext_singles.len() + ext_batches.len() + 1);
	defer children.free();

	foreach (&batch : batches)
	{
		int built = batch.members.len() > 1 ? self.instanced_node(batch, true)! : self.placed_node(batch.members[0])!;
		if (built >= 0) children.push((uint)built);
	}
	foreach (ext_id : ext_singles) children.push(self.placed_external(ext_id, self.external_ref_of(ext_id)));
	foreach (&eb : ext_batches)
	{
		if (eb.members.len() > 1)
		{
			children.push(self.instanced_external(eb));
		}
		else
		{
			children.push(self.placed_external(eb.members[0], eb.uri));
		}
	}
	foreach (marker : markers) children.push(self.placed_marker(marker));

	if (children.len() == 0) return -1;

	Node* root   = self.scene.node(self.top);
	uint written = self.out.add_node(root == null ? "" : root.name);
	self.write_extras(self.top, written);
	foreach (child : children) self.out.add_child(written, child);
	self.report.nodes++;
	return (int)written;
}

struct ExternalBatch
{
	String uri;
	List{NodeId} members;
}

fn int external_batch_of(List{ExternalBatch}* batches, String uri) @local
{
	foreach (i, &b : batches)
	{
		if (b.uri == uri) return (int)i;
	}
	return -1;
}

fn uint Exporter.placed_external(&self, NodeId id, String uri)
{
	Node* node = self.scene.node(id);
	Vec3 position;
	Quaternionf rotation;
	Vec3 scale;
	decompose(node.world, &position, &rotation, &scale);

	uint fidx    = self.out.add_file(uri, external_ref_label(uri));
	uint written = self.out.add_node(node.name, -1, -1, position, rotation, scale);
	self.out.set_node_file(written, fidx);
	self.write_extras(id, written);
	self.report.nodes++;
	self.report.instances++;
	return written;
}

fn uint Exporter.instanced_external(&self, ExternalBatch* batch)
{
	sz count = batch.members.len();
	List{Vec3} translations;
	List{Vec4} rotations;
	List{Vec3} scales;
	List{Vec4} colors;
	translations.init(mem, count);
	rotations.init(mem, count);
	scales.init(mem, count);
	colors.init(mem, count);
	defer
	{
		translations.free();
		rotations.free();
		scales.free();
		colors.free();
	}

	bool turned  = false;
	bool resized = false;
	bool tinted  = false;
	foreach (member : batch.members)
	{
		Node* copy = self.scene.node(member);
		Vec3 position;
		Quaternionf rotation;
		Vec3 scale;
		decompose(copy.world, &position, &rotation, &scale);

		translations.push(position);
		rotations.push({ rotation.v[0], rotation.v[1], rotation.v[2], rotation.v[3] });
		scales.push(scale);
		colors.push({ copy.color[0], copy.color[1], copy.color[2], copy.color[3] });

		if (rotation.v[0] != 0 || rotation.v[1] != 0 || rotation.v[2] != 0 || rotation.v[3] != 1) turned = true;
		if (scale.x != 1 || scale.y != 1 || scale.z != 1) resized = true;
		if (copy.color[0] != 1 || copy.color[1] != 1 || copy.color[2] != 1 || copy.color[3] != 1) tinted = true;
	}

	gltf::WriteAttribute[4] attributes;
	usz used = 0;
	attributes[used++] = { .name = "TRANSLATION", .accessor = self.out.add_vec3(translations.array_view()) };
	if (turned) attributes[used++] = { .name = "ROTATION", .accessor = self.out.add_vec4(rotations.array_view()) };
	if (resized) attributes[used++] = { .name = "SCALE", .accessor = self.out.add_vec3(scales.array_view()) };
	if (tinted) attributes[used++] = { .name = "_COLOR_0", .accessor = self.out.add_vec4(colors.array_view()) };

	String label = external_ref_label(batch.uri);
	uint fidx    = self.out.add_file(batch.uri, label);
	uint written = self.out.add_node(label, -1, -1);
	self.out.set_node_file(written, fidx);
	self.out.add_instancing(written, attributes[:used]);

	self.report.nodes++;
	self.report.batches++;
	self.report.instances += (uint)count;
	return written;
}

<*
 A node that draws nothing, written where it ended up: a marker, or a collider
 with no mesh of its own.
*>
fn uint Exporter.placed_marker(&self, NodeId id)
{
	Node* node = self.scene.node(id);
	Vec3 position;
	Quaternionf rotation;
	Vec3 scale;
	decompose(node.world, &position, &rotation, &scale);

	uint written = self.out.add_node(node.name, -1, -1, position, rotation, scale);
	self.report.nodes++;
	self.write_extras(id, written);
	self.write_node_physics(id, written, -1);
	self.report.markers++;
	return written;
}

<*
 Whether a group's extras are already on every one of its children — the copies
 an instanced node placed, which each carry the node's extras. Such a group says
 nothing its batches do not, so it leaves no marker.
*>
fn bool Exporter.children_carry(&self, Node* node, String extras)
{
	foreach (child : node.children)
	{
		Node* each = self.scene.node(child);
		if (each == null) continue;
		if (each.children.len() > 0 || !each.asset.is_set() || self.extras_of(child) != extras) return false;
	}
	return true;
}

<*
 Collects everything that draws, by shape, wherever it is in the tree.

 `walk`'s two exclusions apply unchanged, including that a hidden subtree is one
 `skipped` rather than one per node in it: the recursion stops there.

 A node that draws *and* has children contributes itself and is still descended
 into. Nothing is lost by that here — every child ends up in world space too, so
 there is no parent relationship left to preserve or to break.
*>
fn void? Exporter.gather(
	&self,
	NodeId id,
	List{ExportBatch}* batches,
	List{NodeId}* markers,
	List{NodeId}* ext_singles,
	List{ExternalBatch}* ext_batches
)
{
	Node* node = self.scene.node(id);
	if (node == null) return;

	if (is_line_material(node.material) || !node.visible)
	{
		self.report.skipped++;
		return;
	}

	ExportExternalRef ext = self.extras == null ? (ExportExternalRef){} : self.extras.external_ref_entry(id);
	if (ext.uri.len > 0)
	{
		// Cover / scatter refs flagged `instanced` batch into one `EXT_mesh_gpu_instancing`
		// node referencing the external file. Named placements (buildings, props, trees,
		// fishing spots, stumps) always keep their own node and name.
		if (ext.instanced)
		{
			int idx = external_batch_of(ext_batches, ext.uri);
			if (idx < 0)
			{
				ExternalBatch fresh = { .uri = ext.uri };
				fresh.members.init(mem, 16);
				ext_batches.push(fresh);
				idx = (int)ext_batches.len() - 1;
			}
			ext_batches.get_ref((usz)idx).members.push(id);
		}
		else
		{
			ext_singles.push(id);
		}
		return;
	}

	if (node.asset.is_set() && !node.collision_only && self.pass.assets.mesh(node.asset, node.mesh) != null)
	{
		// `collapsible`'s refusals, in the walk that never consults it: here a copy
		// *is* a batch, so refusing to share one is how a skinned or morphing copy,
		// or one the solver holds, keeps a node of its own.
		bool solo = node.skin >= 0 || self.scene.morph_weights(id).len > 0
			|| self.scene.physics.body_for(id) != null;
		ExportTag tag = self.tag_of(id, node);
		int index = solo ? -1 : batch_of(batches, node.asset, node.mesh, node.material, tag);
		if (index < 0 && self.geometry_for(node.asset, node.mesh)! >= 0)
		{
			ExportBatch fresh = {
				.asset = node.asset, .mesh = node.mesh, .material = node.material, .solo = solo, .tag = tag
			};
			fresh.members.init(mem, 16);
			batches.push(fresh);
			index = (int)batches.len() - 1;
		}
		if (index >= 0) batches.get_ref((usz)index).members.push(id);
	}
	else if (id != self.top && !node.asset.is_set() && !node.collision_only)
	{
		String extras = self.extras_of(id);
		bool piece    = extras.len > 0 && !self.children_carry(node, extras);
		bool marker   = node.children.len() == 0 && self.is_marker(id, node);
		if (piece || marker || self.has_body(id, node)) markers.push(id);
	}

	foreach (child : node.children) self.gather(child, batches, markers, ext_singles, ext_batches)!;
}

<*
 One node, written where it ended up rather than where its parent put it.

 The flattened export's answer for a shape with a single copy, which is not worth
 an instancing block: one node, one name, one material carrying its tint, and the
 world transform decomposed into the TRS triple a glTF node states.

 @return `The document's node index, or -1 for a mesh whose vertices cannot be written.`
*>
fn int? Exporter.placed_node(&self, NodeId id)
{
	Node* node = self.scene.node(id);
	int entry  = self.mesh_entry(id, node, node.color, false)!;
	if (entry < 0) return -1;

	Vec3 position;
	Quaternionf rotation;
	Vec3 scale;
	decompose(node.world, &position, &rotation, &scale);

	int written = self.draw_node(id, node, entry, position, rotation, scale, null)!;
	self.report.instances++;
	self.count_shading(id, false);
	return written;
}

<*
 One drawing copy, written as itself or as the little tree a rigged one needs.

 Every copy that keeps a node of its own comes through here — the hierarchical
 walk and the flattened one both — so there is one place that knows what a
 skinned copy looks like in a file.

 Unrigged, it is the node it always was: one entry, this placement, these
 children.

 Rigged, it is three things instead. **The placement moves to a wrapper and the
 mesh node keeps none**, because a reader ignores a skinned node's own transform:
 a copy goes where its joints are, and its joints hang under the wrapper. The
 children go on the wrapper too, so anything parented to the character still
 rides it.

     copy            <- the placement, and the name a person looks for
     ├── hips        <- this copy's own skeleton, in the file's bind pose
     │   └── ...
     ├── Body        <- the mesh, its skin, and its morph weights
     └── ...         <- whatever the scene hung off the copy

 @param children : `The already-written children to hang under it, or null for the flattened walk, which has none.`
 @return `The document node index the caller links.`
*>
fn int? Exporter.draw_node(
	&self,
	NodeId id,
	Node* node,
	int entry,
	Vec3 position,
	Quaternionf rotation,
	Vec3 scale,
	List{uint}* children
)
{
	List{uint} bones;
	bones.init(mem, 4);
	defer bones.free();

	int skin = entry >= 0 && node.skin >= 0 ? self.write_skeleton(node, &bones)! : -1;

	if (skin < 0)
	{
		uint plain = self.out.add_node(node.name, entry, -1, position, rotation, scale);
		self.report.nodes++;
		self.write_extras(id, plain);
		self.write_node_weights(id, entry, plain);
		self.write_node_physics(id, plain, entry);
		if (children != null) foreach (child : *children) self.out.add_child(plain, child);
		return (int)plain;
	}

	uint wrapper = self.out.add_node(node.name, -1, -1, position, rotation, scale);
	self.report.nodes++;
	self.write_extras(id, wrapper);
	// On the wrapper, which is where the placement is: a body moves the copy, and
	// the mesh node under it deliberately has no transform of its own.
	self.write_node_physics(id, wrapper, -1);
	foreach (bone : bones) self.out.add_child(wrapper, bone);

	// Named after the mesh rather than after the copy, so a viewer's outline reads
	// "gardener > Body" instead of the same name twice with no way to tell which of
	// the two is the geometry.
	GpuMesh* drawn = self.pass.assets.mesh(node.asset, node.mesh);
	String name    = drawn == null || drawn.name.len == 0 ? node.name : drawn.name;
	uint posed     = self.out.add_node(name, entry, skin);
	self.report.nodes++;
	self.write_node_weights(id, entry, posed);
	self.out.add_child(wrapper, posed);

	if (children != null) foreach (child : *children) self.out.add_child(wrapper, child);
	return (int)wrapper;
}

<*
 This node's body, as `KHR_physics_rigid_bodies`.

 **Bodies somebody asked for, and nothing else.** What a scene *sweeps* against
 is `Node.collides`, which is on by default and true of nearly every node in
 nearly every scene — writing a collider for each of those would say the file is
 nothing but colliders, which is the opposite of what the extension is for. Two
 things are asked for by name: a solver body, through `three.physics.add`, and a
 collider the file itself stated, which `instantiate({ physics: true })` recorded
 on the node that carries it (`Node.file_body`).

 **The file's collider wins**, written the way the file stated it — a mesh, a
 hull, a box, a sphere, a capsule or a cylinder. The solver's version of the same
 collider is lossier: it holds a mesh as its hull, and a level placed with
 `physics: true` and nothing moving has no solver bodies at all, which is every
 level. The motion is the solver's when it has one, because that is what the
 body is doing now.

 A solver body with no file behind it is measured the way `Physics.build_collider`
 measured it — from the same mesh bounds — so the file states the collider the
 solver holds. A heightfield goes out as a mesh collider over its own mesh, which
 is the terrain's triangles, and reads back as one.

 @param entry : `The mesh this node draws in the document, or -1. A collider over the drawing names it, so a node with no mesh writes only an implicit shape.`
*>
fn void Exporter.write_node_physics(&self, NodeId id, uint written, int entry)
{
	Scene* scene = self.scene;
	Node* node   = scene.node(id);
	if (node == null) return;

	PhysicsBody* body = scene.physics.body_for(id);
	AssetBody* file   = self.file_body(node);
	if (file != null && file.has_collider)
	{
		self.write_file_collider(node.file_body_asset, file, written, entry);
	}
	else if (body != null)
	{
		self.write_solver_collider(id, node, body, written, entry);
	}

	collision::Rigidbody* rigid = body == null ? null : scene.physics.rigidbody_for(id);
	if (rigid != null && (body.kind == BodyKind.DYNAMIC || body.kind == BodyKind.KINEMATIC))
	{
		self.out.add_motion(
			written,
			{
				.is_kinematic = body.kind == BodyKind.KINEMATIC,
				.mass = rigid.mass,
				.gravity_factor = rigid.gravity_factor,
				.linear_dampening = rigid.linear_dampening,
				.angular_dampening = rigid.angular_dampening,
				.linear_velocity = rigid.linear_velocity,
				.angular_velocity = rigid.angular_velocity,
			}
		);
		return;
	}
	// A static body is a collider and nothing more — glTF says "this is a body"
	// with `motion`, and a wall is not one. The file's motion is what it said when
	// nothing in the solver took it over.
	if (file == null || !file.has_motion) return;
	self.out.add_motion(
		written,
		{
			.is_kinematic = file.kinematic,
			.mass = file.mass,
			.gravity_factor = file.gravity_factor,
			.linear_dampening = file.linear_damping,
			.angular_dampening = file.angular_damping,
			.linear_velocity = file.linear_velocity,
			.angular_velocity = file.angular_velocity,
		}
	);
}

// A collider with nothing named yet: -1 is absent, and a zeroed one names index 0.
fn gltf::Collider no_collider(bool trigger) @local
{
	return {
		.shape = -1,
		.node = -1,
		.mesh = -1,
		.material = -1,
		.collision_filter = -1,
		.base_node = -1,
		.is_trigger = trigger,
	};
}

<*
 A collider as the file stated it, on the node that carries it.

 A mesh collider names the node's own mesh entry — the one the reader takes
 either way — so a node that draws nothing here cannot carry one and writes none.
 A file's mesh of several primitives is several meshes here, each its own share
 of the same triangles, so a mesh collider over each is the collider it was.

 A hull is not shared out that way: the hull of three primitives is not three
 hulls. So a hull goes out as the hull the import built (`AssetBody.proxy`), a
 mesh no node draws, which is the shape the scene collided with and reads back
 as the same hull however many round trips it makes.

 The collision filter goes back as the file stated it. The solver has no layers
 to apply it, so it passes through untouched.
*>
fn void Exporter.write_file_collider(&self, AssetId asset, AssetBody* file, uint written, int entry)
{
	gltf::Collider collider = no_collider(file.trigger);
	switch (file.shape)
	{
		case MESH:
			if (entry < 0) return;
			collider.mesh = entry;
		case HULL:
			int hull = file.proxy >= 0 ? self.collision_mesh(asset, (uint)file.proxy) : entry;
			if (hull < 0) hull = entry;
			if (hull < 0) return;
			collider.mesh = hull;
			collider.convex_hull = true;
		case BOX:
			collider.shape = (int)self.shape_index({ .type = BOX, .size = file.size });
		case SPHERE:
			collider.shape = (int)self.shape_index({ .type = SPHERE, .radius = file.radius });
		case CAPSULE:
		case CYLINDER:
			collider.shape = (int)self.shape_index({
				.type = file.shape == AssetShape.CAPSULE ? gltf::ShapeType.CAPSULE : gltf::ShapeType.CYLINDER,
				.height = file.height,
				.radius_top = file.radius_top,
				.radius_bottom = file.radius_bottom,
			});
	}
	// One friction, because the importer keeps one: both coefficients are it.
	if (file.has_material) collider.material = (int)self.physics_material_index(file.friction, file.friction, file.restitution);
	if (file.filtered) collider.collision_filter = (int)self.collision_filter_index(&file.filter);
	self.out.add_collider(written, collider);
	self.report.colliders++;
}

fn void Exporter.write_solver_collider(&self, NodeId id, Node* node, PhysicsBody* body, uint written, int entry)
{
	GpuMesh* shape_mesh = self.pass.assets.mesh(node.asset, node.mesh);
	if (shape_mesh == null) return;
	Vec3 extent = (shape_mesh.bounds.max - shape_mesh.bounds.min) * 0.5f;

	gltf::Collider collider = no_collider(body.kind == BodyKind.TRIGGER);
	switch (body.shape)
	{
		case HULL:
			if (entry < 0) return;
			collider.mesh = entry;
			collider.convex_hull = true;
		case HEIGHTFIELD:
			// The terrain's own triangles: no shape and no hull, which the reader
			// takes as a mesh collider over the node's mesh.
			if (entry < 0) return;
			collider.mesh = entry;
		case BOX:
			collider.shape = (int)self.shape_index({ .type = BOX, .size = extent * 2.0f });
		case SPHERE:
			collider.shape = (int)self.shape_index({ .type = SPHERE, .radius = sphere_radius_for(extent) });
		case CAPSULE:
			collision::Capsule capsule = capsule_for(extent);
			collider.shape = (int)self.shape_index({ .type = CAPSULE, .height = capsule.height,
				.radius_top = capsule.radius_top, .radius_bottom = capsule.radius_bottom });
	}

	collision::Rigidbody* rigid = self.scene.physics.rigidbody_for(id);
	if (rigid != null)
	{
		collider.material = (int)self.physics_material_index(
			rigid.material.static_friction, rigid.material.dynamic_friction, rigid.material.restitution
		);
	}
	self.out.add_collider(written, collider);
	self.report.colliders++;
}

<*
 A mesh no node draws, holding a collider's own geometry — a hull the import
 built. Written once per `(asset, mesh)`.

 @return `The document's mesh index, or -1 for one with no vertices to write.`
*>
fn int Exporter.collision_mesh(&self, AssetId asset, uint mesh)
{
	foreach (known : self.collision_meshes)
	{
		if (known.asset == asset && known.mesh == mesh) return (int)known.entry;
	}
	int geometry = self.geometry_for(asset, mesh) ?? -1;
	if (geometry < 0) return -1;
	ExportGeometry* streams = &self.geometry[(usz)geometry];
	GpuMesh* shape = self.pass.assets.mesh(asset, mesh);
	uint written = self.out.add_mesh(shape == null ? "collider" : shape.name);
	gltf::WriteAttribute[2] attributes;
	usz count = 0;
	attributes[count++] = { .name = "POSITION", .accessor = (uint)streams.positions };
	if (streams.normals >= 0) attributes[count++] = { .name = "NORMAL", .accessor = (uint)streams.normals };
	self.out.add_primitive(written, attributes[:count], streams.indices);
	self.collision_meshes.push({ .asset = asset, .mesh = mesh, .entry = written });
	return (int)written;
}

// An implicit shape, written once however many colliders name it: forty barrels
// are one box.
fn uint Exporter.shape_index(&self, gltf::Shape shape)
{
	foreach (i, known : self.out.shapes)
	{
		if (known.type == shape.type && known.size.x == shape.size.x && known.size.y == shape.size.y
			&& known.size.z == shape.size.z && known.radius == shape.radius
			&& known.height == shape.height && known.radius_top == shape.radius_top
			&& known.radius_bottom == shape.radius_bottom) return (uint)i;
	}
	return self.out.add_shape(shape);
}

// A physics material, written once per distinct surface.
fn uint Exporter.physics_material_index(&self, float static_friction, float dynamic_friction, float restitution)
{
	foreach (i, known : self.out.physics_materials)
	{
		if (known.static_friction == static_friction && known.dynamic_friction == dynamic_friction
			&& known.restitution == restitution) return (uint)i;
	}
	return self.out.add_physics_material({
		.static_friction = static_friction,
		.dynamic_friction = dynamic_friction,
		.restitution = restitution,
	});
}

// A collision filter, written once per distinct set of systems.
fn uint Exporter.collision_filter_index(&self, gltf::CollisionFilter* filter)
{
	foreach (i, &known : self.out.collision_filters)
	{
		if (same_names(&known.systems, &filter.systems) && same_names(&known.colliding_with, &filter.colliding_with)
			&& same_names(&known.not_colliding, &filter.not_colliding)) return (uint)i;
	}
	return self.out.add_collision_filter(*filter);
}

<*
 What this copy's blend shapes are set to, on its own node.

 `node.weights` is the per-copy channel and the only one glTF has for a morph —
 the mesh's own weights belong to the shape and so to every copy of it. Twelve
 plants at twelve stages are therefore twelve nodes carrying twelve pairs of
 numbers over one mesh, which is exactly how the frame drew them.

 Nothing is written for a copy with no entry in the table: `set_morph_weights`
 deletes an entry that has gone all-zero, and all-zero is what glTF means by
 absent.
*>
fn void Exporter.write_node_weights(&self, NodeId id, int entry, uint written)
{
	if (entry < 0) return;
	float[] weights = self.scene.morph_weights(id);
	if (weights.len == 0) return;
	self.out.set_node_weights(written, weights);
	self.report.morphed++;
}

<*
 One copy's skeleton: a node per joint, and the skin naming them.

 **Recovered from the source document rather than from the frame**, which is the
 door `CUSTOM_materials_layers` already comes in through and for the same reason:
 a rig does not survive as far as a frame. What the renderer holds at draw time is
 a table of matrices keyed by one integer per copy — `scene/skin.c3` — and there
 is no way back from that to a hierarchy, a name or a curve.

 So the skeleton written here is the file's bind pose and not the pose the copy is
 standing in. A character mid-stride exports standing, with the stride in the file
 beside it as a clip. **That is the one thing this gives up**, and giving it up is
 what lets every copy of a character share one set of keyframes instead of
 carrying its own.

 A rig is refused rather than half-written. Vertices that name no joints, a skin
 the asset does not have, a joint pointing past the node list — each of those
 leaves the mesh going out in its bind pose exactly as it did before any of this,
 which is a character standing still rather than a character inside out.

 @param roots : `Filled with the document indices of the skeleton's own roots, for the caller to hang under the copy.`
 @return `The document's skin index, or -1 when there is no rig to write.`
*>
fn int? Exporter.write_skeleton(&self, Node* node, List{uint}* roots)
{
	Asset* asset = self.pass.assets.slot(node.asset);
	if (asset == null || node.skin < 0 || asset.nodes.len() == 0) return -1;

	uint index = (uint)node.skin;
	if (index >= asset.skins.len()) return -1;
	if (asset.skins[index].joints.len() == 0) return -1;

	// The vertices have to name the joints. A skin over a mesh with no JOINTS_0 is
	// a claim its geometry cannot back, and a reader handed one poses every vertex
	// by joint zero.
	int geometry = self.geometry_for(node.asset, node.mesh)!;
	if (geometry < 0) return -1;
	if (self.geometry[(usz)geometry].joints < 0) return -1;

	sz count     = asset.nodes.len();
	bool[] wants = mem::new_array(bool, count);
	defer free(wants);

	foreach (joint : asset.skins[index].joints)
	{
		if ((sz)joint >= count) return -1;
		wants[joint] = true;
	}
	// And everything between a joint and a root. A joint written without the chain
	// above it is a bone placed by whatever transform happened to be left over —
	// the arm without the shoulder that carries it.
	foreach (root : asset.roots) mark_bones(asset, root, wants);

	int[] map = mem::new_array(int, count);
	for (sz i = 0; i < count; i++) map[i] = -1;

	foreach (root : asset.roots)
	{
		int built = self.emit_bones(asset, root, wants, map);
		if (built >= 0) roots.push((uint)built);
	}

	List{uint} joints;
	joints.init(mem, asset.skins[index].joints.len());
	defer joints.free();
	foreach (joint : asset.skins[index].joints)
	{
		// Every joint was marked and every node is reachable from some root, so this
		// is unreachable rather than merely unlikely — and it is here because the
		// alternative to noticing is a skin naming node -1.
		if (map[joint] < 0)
		{
			free(map);
			roots.clear();
			return -1;
		}
		joints.push((uint)map[joint]);
	}

	// `skeleton` is glTF's hint at the common root, and it is only honest when
	// there is one: a rig arriving as two roots has no single node above both.
	int common  = roots.len() == 1 ? (int)(*roots)[0] : -1;
	int binds   = (int)self.bind_matrices(node.asset, index);
	uint skin   = self.out.add_skin(node.name, joints.array_view(), binds, common);

	self.skeletons.push({ .asset = node.asset, .skin = index, .map = map });
	self.report.skins++;
	return (int)skin;
}

<*
 Marks every node on the way down to a joint.

 Post-order, so a node is kept when anything beneath it is: the answer for a
 subtree is the OR of its own mark and its children's. Recursive for
 `compose_from`'s reason — a glTF hierarchy is a rig, and its depth is single
 digits in every file that exists.

 @return `Whether this subtree holds a joint, which is what makes its parent one too.`
*>
fn bool mark_bones(Asset* asset, uint index, bool[] wants) @local
{
	if (index >= asset.nodes.len()) return false;
	bool keep = wants[index];
	foreach (child : asset.nodes[index].children)
	{
		if (mark_bones(asset, child, wants)) keep = true;
	}
	wants[index] = keep;
	return keep;
}

<*
 Writes the marked subtree as glTF nodes and records where each one landed.

 The transforms are the asset's own — the file's bind pose, node by node — so
 what comes out is the rig as it was authored. Nothing here draws: a bone is a
 node with a name and a place and no mesh.
*>
fn int Exporter.emit_bones(&self, Asset* asset, uint index, bool[] wants, int[] map)
{
	if (index >= asset.nodes.len() || !wants[index]) return -1;

	AssetNode* bone = &asset.nodes[index];
	uint written    = self.out.add_node(bone.name, -1, -1, bone.position, bone.rotation, bone.scale);
	map[index]      = (int)written;
	self.report.nodes++;
	self.report.bones++;

	foreach (child : bone.children)
	{
		int built = self.emit_bones(asset, child, wants, map);
		if (built >= 0) self.out.add_child(written, (uint)built);
	}
	return (int)written;
}

<*
 One skin's inverse bind matrices, written once however many copies wear it.

 The half of a skeleton that *is* shareable: these say how a vertex gets out of
 the mesh's bind pose and into a joint's space, which is a property of the rig and
 not of where a copy is standing. Sixteen floats a joint, so a crowd of sixty-bone
 characters saves four kilobytes a copy by asking here first.

 Read through `read_inverse_binds`, which is the same call the pose bake makes and
 is memoised on the asset — including its answer for a skin with no accessor at
 all, which glTF says is the identity.
*>
fn uint Exporter.bind_matrices(&self, AssetId id, uint skin)
{
	foreach (&known : self.binds)
	{
		if (known.asset == id && known.skin == skin) return known.accessor;
	}

	Asset* asset = self.pass.assets.slot(id);
	read_inverse_binds(asset, skin);
	uint accessor = self.out.add_matrices(asset.skins[skin].inverse_bind.array_view());
	self.binds.push({ .asset = id, .skin = skin, .accessor = accessor });
	return accessor;
}

// One clip's key times, and the accessor they were written to. Held while a clip
// is being written and thrown away with it — see `clip_times`.
struct ExportTimes @local
{
	// The clip's own array, borrowed. It outlives this list by the whole export.
	float[] times;
	uint accessor;
}

<*
 The rigs' clips, once each, with a channel per copy wearing them.

 The second thing here recovered from the source document rather than from the
 frame, and the argument is `write_skeleton`'s: a clip reaches the renderer as a
 table of sampled matrices, and a table of matrices is not a curve.

 **One set of keyframes however many copies play it.** A channel names one node,
 so a hundred characters need a hundred channels — but a channel is a pair of
 integers and the keyframes are the kilobytes, and those are written once and
 pointed at. That is the same trade the geometry makes one level up.

 Run after the walk and not during it, because a clip cannot be written until
 every copy that wears it has been placed.
*>
fn void Exporter.write_animations(&self)
{
	foreach (i, &skeleton : self.skeletons)
	{
		// Once per rig, not once per copy: the second character out of one file
		// finds its clips already written and adds channels to them.
		bool done = false;
		for (sz j = 0; j < i; j++)
		{
			if (self.skeletons[j].asset == skeleton.asset) done = true;
		}
		if (!done) self.write_clips(skeleton.asset);
	}
}

<*
 Every clip of one asset that has something in this file to drive.

 The curves are read here — `ensure_clip` is the same memo the first `play` of a
 clip goes through, so a character that has been animated pays nothing and one
 that has only stood there pays for the read once.
*>
fn void Exporter.write_clips(&self, AssetId id)
{
	Asset* asset = self.pass.assets.slot(id);
	if (asset == null) return;

	for (sz index = 0; index < asset.clips.len(); index++)
	{
		// A cutscene's one-off is the cutscene file's, not this character's.
		if (asset.clips[index].added) continue;
		self.pass.assets.ensure_clip(id, (uint)index);
		AnimationClip* clip = &asset.clips[index];
		if (!self.drives_a_bone(id, clip)) continue;
		self.write_clip(id, clip);
		self.report.clips++;
	}
}

<*
 Whether any of this clip's curves reaches a bone that was written.

 Asked before anything is emitted, so a clip that drives nothing in this file
 leaves neither an empty animation nor the accessors one would have referenced.
*>
fn bool Exporter.drives_a_bone(&self, AssetId id, AnimationClip* clip)
{
	foreach (&channel : clip.channels)
	{
		if (self.first_target(id, channel.node, channel.path) >= 0) return true;
	}
	return false;
}

<*
 The first document node this channel drives, or -1.

 Also the answer to "is this channel worth writing at all", which is why the two
 questions share a function rather than drifting apart.

 **A WEIGHTS channel is never one of them.** It drives a mesh's blend shapes
 through the node the mesh hangs on, and that node is not a joint and is not in a
 skeleton's map. What each copy's weights *are* went into the file on the copy's
 own node; the curve that would move them did not.
*>
fn int Exporter.first_target(&self, AssetId id, uint node, AnimatedPath path)
{
	if (path == AnimatedPath.WEIGHTS || path.is_material()) return -1;
	foreach (&skeleton : self.skeletons)
	{
		if (!(skeleton.asset == id)) continue;
		if (node >= skeleton.map.len) continue;
		if (skeleton.map[node] >= 0) return skeleton.map[node];
	}
	return -1;
}

// One clip: its samplers written once, and a channel onto every skeleton of this
// asset that has the node the curve names.
fn void Exporter.write_clip(&self, AssetId id, AnimationClip* clip)
{
	uint animation = self.out.add_animation(clip.name);

	List{ExportTimes} times;
	times.init(mem, 4);
	defer times.free();

	foreach (&channel : clip.channels)
	{
		if (self.first_target(id, channel.node, channel.path) < 0) continue;

		uint sampler = self.out.add_sampler(
			animation,
			self.clip_times(&times, channel.times),
			self.clip_values(channel),
			channel.interp
		);

		foreach (&skeleton : self.skeletons)
		{
			if (!(skeleton.asset == id)) continue;
			if (channel.node >= skeleton.map.len || skeleton.map[channel.node] < 0) continue;
			self.out.add_channel(animation, sampler, (uint)skeleton.map[channel.node], gltf_path(channel.path));
		}
	}
}

<*
 A channel's key times, deduplicated within the clip.

 Every joint of a rig is keyed on one timeline in every file an exporter wrote, so
 without this a sixty-bone walk cycle writes sixty identical copies of it. Matched
 on contents rather than on the array's address: `ensure_clip` gives each channel
 its own copy, so two channels sharing a glTF accessor arrive here as two arrays.
*>
fn uint Exporter.clip_times(&self, List{ExportTimes}* known, float[] times)
{
	foreach (&seen : known)
	{
		if (seen.times.len != times.len) continue;
		bool same = true;
		foreach (i, at : times)
		{
			if (seen.times[i] != at)
			{
				same = false;
				break;
			}
		}
		if (same) return seen.accessor;
	}

	uint accessor = self.out.add_times(times);
	known.push({ .times = times, .accessor = accessor });
	return accessor;
}

<*
 A channel's values, as the accessor its path wants.

 The count comes off the array rather than off the key count, which is what makes
 CUBICSPLINE come out right: it stores three values a key — an in-tangent, the
 value, an out-tangent — and the sampler's interpolation is what tells a reader
 that is what they are.
*>
fn uint Exporter.clip_values(&self, AnimationChannel* channel)
{
	if (channel.path == AnimatedPath.ROTATION)
	{
		sz keys             = (sz)(channel.values.len / 4);
		Quaternionf[] turns = mem::new_array(Quaternionf, keys);
		defer free(turns);
		for (sz i = 0; i < keys; i++)
		{
			turns[i] = {
				channel.values[i * 4],
				channel.values[i * 4 + 1],
				channel.values[i * 4 + 2],
				channel.values[i * 4 + 3],
			};
		}
		return self.out.add_rotations(turns);
	}

	sz keys      = (sz)(channel.values.len / 3);
	Vec3[] moves = mem::new_array(Vec3, keys);
	defer free(moves);
	for (sz i = 0; i < keys; i++)
	{
		moves[i] = { channel.values[i * 3], channel.values[i * 3 + 1], channel.values[i * 3 + 2] };
	}
	return self.out.add_vectors(moves);
}

// The two enums say the same four things and neither can import the other's, so
// this is the one place they are married.
fn gltf::AnimationProperty gltf_path(AnimatedPath path) @local
{
	switch (path)
	{
		case TRANSLATION: return gltf::AnimationProperty.TRANSLATION;
		case ROTATION: return gltf::AnimationProperty.ROTATION;
		case SCALE: return gltf::AnimationProperty.SCALE;
		case WEIGHTS: return gltf::AnimationProperty.WEIGHTS;
		default: return gltf::AnimationProperty.POINTER;
	}
}

<*
 The `mesh` entry this node draws: its geometry, and the material its colour and
 texture resolve to.

 @param tint : `What to multiply the mesh's base colour by — the node's own colour when it is written as itself, and white for a batch, whose copies are tinted per instance instead.`
 @param shared : `Whether this entry stands for more than one placement, which is what stops a batch from wanting an image per copy. True from instanced_node and from nowhere else.`
 @return `The document's mesh index, or -1 for a mesh whose vertices cannot be written.`
*>
fn int? Exporter.mesh_entry(&self, NodeId id, Node* node, float[4] tint, bool shared)
{
	GpuMesh* mesh = self.pass.assets.mesh(node.asset, node.mesh);

	int geometry = self.geometry_for(node.asset, node.mesh)!;
	if (geometry < 0) return -1;

	// `mesh.color` multiplies albedo in the shader, and glTF's baseColorFactor
	// multiplies the base colour texture the same way — so the product is exactly
	// what the pixel was.
	// 
	// The two halves are in different spaces and only one is converted.
	// `base_color` is already linear, because that is what glTF's
	// `baseColorFactor` is. The tint is `mesh.color`, a script's sRGB value, and it
	// goes through the same decode the shader applies to it. Multiplying them raw
	// means baking a stand-in colour is a choice between matching this engine and
	// matching a colour-managed viewer.
	// 
	// Opacity is the third factor, for the same reason: `MeshPass.record`
	// multiplies `material.opacity()` into `base_color.a` before the draw, so the
	// alpha the file states is only the alpha the frame had if it carries all
	// three.
	Material* material_of = self.pass.material(node.material);
	float opacity         = material_of == null ? 1.0f : material_of.opacity();
	float[4] linear_tint  = srgb_to_linear_rgb(tint);
	float[4] color = {
		mesh.base_color[0] * linear_tint[0],
		mesh.base_color[1] * linear_tint[1],
		mesh.base_color[2] * linear_tint[2],
		mesh.base_color[3] * linear_tint[3] * opacity,
	};

	// A baked material's colour is *in* what was baked: the body ran with the
	// mesh's own base colour as `s.albedo`, so keeping it in the factor as well
	// would apply it twice — and for a generated primitive that factor is the one
	// shared grey this whole feature exists to get rid of. What is left for the
	// factor is what the bake did not see: this copy's tint, and the alpha, which
	// the bake deliberately does not carry.
	// 
	// The tint moving from inside the body to after it is the one approximation
	// here, and it is the same one glTF instancing already forces: `_COLOR_0`
	// multiplies a material, and there is no per-copy channel that reaches a shader
	// body. It is exact for the body that reads `s.albedo` linearly, which is most
	// of them, and for every copy that is not tinted at all.
	ExportBake baked = self.bake_for(id, node, shared);
	if (baked.texture >= 0)
	{
		color = { linear_tint[0], linear_tint[1], linear_tint[2], color[3] };
	}
	else if (baked.baked)
	{
		color = {
			baked.color[0] * linear_tint[0],
			baked.color[1] * linear_tint[1],
			baked.color[2] * linear_tint[2],
			color[3],
		};
	}
	// A null material is one whose slot was collected while a node still named it,
	// which `MeshPass.record` draws as nothing at all. Every answer below has the
	// same shape for it: opaque, single-sided, the identity transform — which is
	// what every material meant before any of those existed.
	int material = self.material_for(self.surface_for(node, material_of, color, baked)!);

	foreach (&known : self.entries)
	{
		if (known.geometry != (uint)geometry || known.material != material) continue;
		// A second node on an entry that had one: whatever either of them is
		// called, the mesh is no longer either node's. See `name_meshes`.
		known.alone = false;
		return (int)known.entry;
	}

	uint written            = self.out.add_mesh(mesh.name);
	ExportGeometry* streams = &self.geometry[(usz)geometry];

	gltf::WriteAttribute[7] attributes;
	usz count = 0;
	attributes[count++] = { .name = "POSITION", .accessor = (uint)streams.positions };
	if (streams.normals >= 0) attributes[count++] = { .name = "NORMAL", .accessor = (uint)streams.normals };
	if (streams.uvs >= 0) attributes[count++] = { .name = "TEXCOORD_0", .accessor = (uint)streams.uvs };
	// Written whenever the source carried one, not only when a layer reads it. That
	// is the condition the renderer uploads it on, and it is the attribute a
	// `VERTEX_COLOR` mask names — without it such a layer would come back naming
	// something the file does not have.
	if (streams.colors >= 0) attributes[count++] = { .name = "COLOR_0", .accessor = (uint)streams.colors };
	if (streams.mask_colors >= 0) attributes[count++] = { .name = "COLOR_1", .accessor = (uint)streams.mask_colors };
	// The rig, on the geometry rather than on the node: a vertex names its four
	// joints by their position in whichever skin poses it, so the attribute is the
	// same for every copy and every skin over one mesh. Which joints those indices
	// *are* is the skin's business, and `write_skeleton` is where it is settled.
	if (streams.joints >= 0 && streams.skin_weights >= 0)
	{
		attributes[count++] = { .name = "JOINTS_0", .accessor = (uint)streams.joints };
		attributes[count++] = { .name = "WEIGHTS_0", .accessor = (uint)streams.skin_weights };
	}

	uint shape = self.out.add_primitive(written, attributes[:count], streams.indices, material);
	foreach (&target : streams.targets)
	{
		gltf::WriteAttribute[2] deltas;
		usz moved = 0;
		deltas[moved++] = { .name = "POSITION", .accessor = (uint)target.positions };
		if (target.normals >= 0) deltas[moved++] = { .name = "NORMAL", .accessor = (uint)target.normals };
		self.out.add_morph_target(written, shape, deltas[:moved]);
	}
	// No `mesh.weights`. glTF's are the shape's defaults and this renderer does not
	// use them — `MorphWeights` seeds every copy to zero whatever the file said — so
	// writing them back would put a number in the file that the frame was not
	// drawn with. What each copy is actually wearing goes out on its own node,
	// which is the channel that varies per copy anyway.
	self.entries.push({
		.geometry = (uint)geometry,
		.material = material,
		.entry = written,
		.owner = id,
		// A batch stands for every copy in it, so it is never alone even on the
		// first visit.
		.alone = !shared,
	});
	self.report.entries++;
	return (int)written;
}

<*
 Gives every mesh drawn by exactly one node that node's name.

 A `mesh` entry is created named after its *geometry* — "box", "convex", or
 whatever a source file called the primitive — because that is the only name
 `mesh_entry` has when it needs the index. It is also the wrong name to keep: a
 kit of thirty pieces built out of boxes reads back as thirty meshes called
 `box`, so `three.inventory()` cannot say what is in the file and
 `asset.mesh(name)` cannot reach a piece at all. The node names survive already,
 which is why `asset.node(name)` works and the other two doors do not.

 **A mesh drawn by one node takes that node's name; a mesh drawn by more than
 one keeps the geometry's.** The rule turns on how many nodes drew it and on
 nothing else, so it does not depend on the order the walk happened to reach
 them — two scenes built in different orders out of the same pieces export the
 same names.

 The second half is the one that matters. Naming is not allowed to cost a draw
 call: a wall placed two hundred times is one `(geometry, material)` and so one
 `mesh` entry, and it stays one however it is named. Giving that entry the name
 of whichever of the two hundred the walk reached first would keep the count and
 still be a lie — `mesh("wall.001")` would answer with the shape all two hundred
 draw. It is the same judgement `instanced_node` already makes about the node it
 writes: a mass-produced copy's name does not stand for the batch, so the batch
 is named after the shape instead.

 An unnamed node leaves the geometry name in place, which is what was there
 before any of this. So does a node whose name is already the geometry's, which
 is most of them — `new three.Mesh(new three.BoxGeometry(1, 1, 1))` is called
 `box` because a Mesh takes its name from its geometry.

 What the shape was does not go missing when a mesh is renamed: it moves to
 `mesh.extras.geometryName`, which is the only slot glTF has for it — the format
 names meshes and primitives and has no concept of a geometry inside one.
*>
fn void Exporter.name_meshes(&self)
{
	foreach (&known : self.entries)
	{
		if (!known.alone) continue;

		Node* node = self.scene.node(known.owner);
		if (node == null || node.name.len == 0) continue;

		ExportGeometry* streams = &self.geometry[(usz)known.geometry];
		GpuMesh* shape          = self.pass.assets.mesh(streams.asset, streams.mesh);
		String geometry_name    = shape == null ? "" : shape.name;
		if (node.name == geometry_name) continue;

		self.out.set_mesh_name(known.entry, node.name);
		self.out.set_geometry_name(known.entry, geometry_name);
	}
}

<*
 The accessors for one `(asset, mesh)`, written once however many nodes draw it.

 @return `A slot in the exporter's own geometry list, or -1 for a mesh with no vertices to write — a line helper's, whose indices are pairs.`
*>
fn int? Exporter.geometry_for(&self, AssetId asset, uint mesh)
{
	foreach (i, &known : self.geometry)
	{
		if (known.asset == asset && known.mesh == mesh) return (int)i;
	}

	GeometryBuilder streams;
	streams.init();
	defer streams.free();

	if (!self.pass.assets.read_geometry(asset, mesh, &streams)) return -1;
	if (streams.positions.len() == 0 || streams.indices.len() < 3) return -1;

	ExportGeometry written = {
		.asset = asset,
		.mesh = mesh,
		.positions = (int)self.out.add_positions(streams.positions.array_view()),
		.normals = -1,
		.uvs = -1,
		.colors = -1,
		.mask_colors = -1,
		.indices = (int)self.out.add_indices(streams.indices.array_view()),
		.joints = -1,
		.skin_weights = -1,
	};
	written.targets.init(mem, 0);
	// Short is absent, which is the same test `upload_primitive` applies: a normals
	// array that does not cover every vertex is one a consumer would read past the
	// end of.
	if (streams.normals.len() == streams.positions.len())
	{
		written.normals = (int)self.out.add_vec3(streams.normals.array_view());
	}
	if (streams.uvs.len() == streams.positions.len())
	{
		written.uvs = (int)self.out.add_vec2(streams.uvs.array_view());
	}
	// Float VEC4, whatever width the file stored it at. glTF allows COLOR_0 as
	// normalized bytes or shorts as well, and `read_colors` has already widened
	// whichever it was; narrowing it again to guess at the original spelling would
	// be a lossy step for the sake of a detail nothing reads back.
	if (streams.colors.len() == streams.positions.len())
	{
		written.colors = (int)self.out.add_vec4(streams.colors.array_view());
	}
	if (streams.mask_colors.len() == streams.positions.len())
	{
		written.mask_colors = (int)self.out.add_vec4(streams.mask_colors.array_view());
	}

	self.read_rig(asset, mesh, &written);
	self.geometry.push(written);
	self.report.meshes++;
	return (int)self.geometry.len() - 1;
}

<*
 The rig attributes and the blend shapes of a mesh that came out of a file.

 A second read of the same primitive rather than four more lists on
 `GeometryBuilder`. The builder is the shape of a mesh — `split.c3` and the upload
 path both fill one — and joints, weights and displacements are none of those
 things: widening it would put four lists on every caller to serve the one that
 re-reads a file, and the three other sources here have nothing to put in them.
 A generated shape has no joints, and a hull's vertices were rebuilt from the
 picking tree, which never held any.

 Silent about everything it cannot find, and that is the right shape for it: a
 mesh with no JOINTS_0 is the overwhelming majority of meshes, not a fault.
*>
fn void Exporter.read_rig(&self, AssetId id, uint index, ExportGeometry* into)
{
	Asset* asset = self.pass.assets.slot(id);
	if (asset == null || !asset.has_stream) return;
	GpuMesh* mesh = self.pass.assets.mesh(id, index);
	if (mesh == null || mesh.gltf_mesh < 0 || mesh.vertex_count == 0) return;
	if (mesh.gltf_mesh >= asset.stream.gltf.meshes.len()) return;

	gltf::Mesh source = asset.stream.gltf.meshes[mesh.gltf_mesh];
	if (mesh.gltf_primitive < 0 || mesh.gltf_primitive >= source.primitives.len()) return;
	gltf::Primitive primitive = source.primitives[mesh.gltf_primitive];

	sz vertices = (sz)mesh.vertex_count;
	self.read_influences(asset, primitive, vertices, into);
	self.read_targets(asset, primitive, vertices, into);
}

<*
 JOINTS_0 and WEIGHTS_0, written only when both cover every vertex.

 Both or neither, because either alone is unusable: joints without weights is
 four bones and no say in how much each one moves, and weights without joints is
 four numbers naming nothing. A reader given one of the two has to invent the
 other, and the invention is visible — a mesh that collapses to the origin, or
 one that ignores its rig.
*>
fn void Exporter.read_influences(&self, Asset* asset, gltf::Primitive primitive, sz vertices, ExportGeometry* into)
{
	List{ushort} joints;
	List{float} weights;
	joints.init(mem, vertices * 4);
	weights.init(mem, vertices * 4);
	defer
	{
		joints.free();
		weights.free();
	}

	asset.stream.@each_joint(primitive, 0 ; ushort[<4>] influence, sz i)
	{
		joints.push(influence[0]);
		joints.push(influence[1]);
		joints.push(influence[2]);
		joints.push(influence[3]);
	};
	// The import path's reader, which knows the normalised ubyte and ushort
	// encodings, and its normalisation, so the file gets the weights that drew.
	List{Vec4} influences;
	influences.init(mem, vertices);
	defer influences.free();
	read_weights(&asset.stream, primitive, &influences);
	normalize_weights(&influences);
	foreach (weight : influences)
	{
		weights.push(weight.x);
		weights.push(weight.y);
		weights.push(weight.z);
		weights.push(weight.w);
	}

	if (joints.len() != vertices * 4 || weights.len() != vertices * 4) return;
	// Narrowed back to bytes by the writer wherever the joint count allows it,
	// which is the width most files store them at and the one this reader widened
	// them from.
	into.joints = (int)self.out.add_joints(joints.array_view());
	into.skin_weights = (int)self.out.add_weights(weights.array_view());
}

<*
 The primitive's morph targets, in the file's own order.

 **All of them or none.** A target that will not read cannot be skipped, because
 the index is the addressing: dropping the middle of three would leave the third
 answering to the second's weight, which is a face wearing the wrong expression
 rather than a face missing one. So a short target abandons the whole set and the
 mesh goes out without blend shapes, which is what it did before any of this.

 A target's NORMAL is optional and independent — a target may move positions and
 leave lighting alone, and that is a choice rather than a gap.
*>
fn void Exporter.read_targets(&self, Asset* asset, gltf::Primitive primitive, sz vertices, ExportGeometry* into)
{
	if (primitive.targets.len() == 0) return;

	List{Vec3} deltas;
	deltas.init(mem, vertices);
	defer deltas.free();

	for (uint t = 0; t < primitive.targets.len(); t++)
	{
		deltas.clear();
		if (catch asset.stream.@each_morph_position(primitive, t ; Vec3 delta, sz i) { deltas.push(delta); })
		{
			into.targets.clear();
			return;
		}
		if (deltas.len() != vertices)
		{
			into.targets.clear();
			return;
		}
		ExportMorphTarget target = {
			.positions = (int)self.out.add_positions(deltas.array_view()),
			.normals = -1,
		};

		deltas.clear();
		if (catch asset.stream.@each_morph_normal(primitive, t ; Vec3 delta, sz i) { deltas.push(delta); })
		{
			deltas.clear();
		}
		if (deltas.len() == vertices) target.normals = (int)self.out.add_vec3(deltas.array_view());

		into.targets.push(target);
	}
}

<*
 Whether this material's answer depends on where the surface is.

 The rule the whole bake hangs on, and the reason is placement rather than
 coordinates. A body reading `s.position` gives a different answer at every copy,
 so a shape instanced across six hundred nodes would want six hundred images —
 and splitting the batch to give each one is the trade this renderer exists to
 refuse. So a body that names it is baked per *node*, and only for a node that was
 written as itself; a copy inside a batch shares the batch's one answer.

 The test is a substring search over the body the material already holds, which is
 crude and is meant to be read as crude. `s.position` is the only way a shading
 body can reach world space, but the word also matches a comment, a local variable
 and a vertex body's `v.position`. It is biased towards yes on purpose: a shared
 bake that becomes a per-node one is slower, and a per-node one that becomes
 shared is wrong.
*>
fn bool Exporter.world_space_body(&self, uint material)
{
	if (material >= self.pass.materials.len()) return true;
	return self.pass.materials[material].fragment.contains(
		"position"
	) || self.pass.materials[material].vertex.contains("position");
}

<*
 Whether this material's body cuts its own shape out of its geometry.

 The same crude test as `world_space_body` and biased the *other* way, because the
 two mistakes cost different things. A bake leaves the texels no triangle covered
 transparent, and a uv layout of islands has a great many of those — so treating
 every transparent texel as a `discard` would write `alphaMode: MASK` on a mesh
 whose gaps are seams, and a cliff would come back full of holes. Missing a real
 cutout costs the leaf its shape, which is what the file has always carried.

 So the word has to be in the body. A body that only mentions it in a comment
 covers its surface anyway, and a bake with nothing transparent in it is not a
 cutout whatever this answers.
*>
fn bool Exporter.body_discards(&self, uint material)
{
	if (material >= self.pass.materials.len()) return false;
	return self.pass.materials[material].fragment_discards;
}

<*
 What this node's material baked to, run once per key and remembered.

 Answers a record with `baked` false for every export that did not ask for a bake,
 for every material that is not a `ShaderMaterial`, and for every bake that came
 to nothing — so a caller can use the answer unconditionally and the three
 outcomes are one shape.

 @param shared : `Whether this entry stands for more than one placement. True from an instanced node, whose copies must not each get an image.`
*>
fn ExportBake Exporter.bake_for(&self, NodeId id, Node* node, bool shared)
{
	ExportBake key = {
		.asset = node.asset,
		.mesh = node.mesh,
		.material = node.material,
		.node = NO_NODE,
		.texture = -1,
		.color = { 1, 1, 1 },
	};
	if (!self.baking || !self.loses_its_shader(node.material)) return key;

	if (!shared && self.world_space_body(node.material)) key.node = id;

	foreach (known : self.bakes)
	{
		if (known.asset == key.asset && known.mesh == key.mesh && known.material == key.material
			&& known.node == key.node)
		{
			return known;
		}
	}

	ExportBake made = self.run_bake(key, node);
	self.bakes.push(made);
	return made;
}

<*
 Runs one bake and decides what the file should carry: an image, a colour, or
 nothing.

 The placement is the node's world transform rather than the identity, and that is
 not only for a body that reads `s.position`. `s.normal` is rotated by the
 instance, and a body reading it — most of them — baked at identity would shade a
 rotated mesh as though it were lying down.

 ## Why a flat answer is not written as an image

 A body that resolves to one colour over the whole surface is common: a tint, a
 palette lookup, a constant with the lighting taken out of it by `THREE_BAKE`. An
 image for one of those is a megabyte of the same texel, and a scene of thirteen
 such materials is thirteen megabytes of nothing. So every bake is measured
 against its own mean, and the ones that do not vary become a `baseColorFactor` —
 which is the number those materials should have had all along, instead of the
 one grey their geometry happened to carry.
*>
fn ExportBake Exporter.run_bake(&self, ExportBake key, Node* node)
{
	BakeRequest request = {
		.asset = key.asset,
		.mesh = key.mesh,
		.material = key.material,
		.model = node.world,
		.normal = node.normal,
		.variant = node.variant,
	};
	if (!self.baker.bake(request, self.texels)) return key;

	sz count = (sz)self.baker.size * (sz)self.baker.size;

	// A texel no triangle covered and a texel the body discarded are the same
	// transparent value — `MaterialBaker.record` clears to it — so one count is
	// both, which is exactly what `alphaMode: MASK` needs to know.
	double[3] sum;
	sz covered = 0;
	sz clear   = 0;
	for (sz i = 0; i < count; i++)
	{
		if (self.texels[i * 4 + 3] < 128)
		{
			clear++;
			continue;
		}
		covered++;
		for (sz c = 0; c < 3; c++) sum[c] += (double)self.texels[i * 4 + c];
	}
	// Nothing at all: a uv layout that collapses to a point, or a body that
	// discarded every fragment. Neither is an answer the file can use.
	if (covered == 0) return key;

	key.baked = true;
	key.cutout = clear > 0 && self.body_discards(key.material);

	char[3] mean;
	for (sz c = 0; c < 3; c++) mean[c] = (char)(sum[c] / (double)covered + 0.5);

	// Over the covered texels only, so a mesh whose uv layout has gaps in it can
	// still resolve to a colour — most props are laid out in islands, and an image
	// of one colour for each of them is where a bake turns into fifty megabytes.
	// 
	// A cutout never takes this path however flat it is: the shape it cut out is
	// the whole reason it was baked.
	bool flat = !key.cutout;
	for (sz i = 0; flat && i < count; i++)
	{
		if (self.texels[i * 4 + 3] < 128) continue;
		for (sz c = 0; c < 3; c++)
		{
			int delta = (int)self.texels[i * 4 + c] - (int)mean[c];
			if (delta < 0) delta = -delta;
			if (delta <= BAKE_FLAT_TOLERANCE) continue;
			flat = false;
			break;
		}
	}

	// The target stores sRGB and glTF's `baseColorFactor` is linear, so the mean
	// crosses that boundary here — the same decode the tint beside it goes through
	// in `mesh_entry`. The image does not: a PNG is defined to hold sRGB, which is
	// what the readback already is.
	float[4] linear = srgb_to_linear_rgb(
		{ (float)mean[0] / 255.0f, (float)mean[1] / 255.0f, (float)mean[2] / 255.0f, 1 }
	);
	key.color = { linear[0], linear[1], linear[2] };
	if (flat) return key;

	// Before the encode and only on the image path: the texels no triangle covered
	// are black until this runs, and a viewer filtering across a seam reads them.
	self.baker.dilate(self.texels);

	// And then the alpha goes away entirely unless it means something.
	// 
	// glTF says a viewer ignores the alpha of a base colour map under `OPAQUE`, and
	// that is true of the *material*. It is not true of the image: Blender's
	// importer premultiplies a PNG that has an alpha channel, so a texel this bake
	// left at zero comes back as black however good the colour under it is — which
	// is a rock covered in black wedges in the exact shape of the gaps in its uv
	// layout. Filling it in costs one pass and removes the whole class.
	if (!key.cutout)
	{
		for (sz i = 0; i < count; i++) self.texels[i * 4 + 3] = 0xff;
	}

	image::Image decoded = {
		.width = self.baker.size,
		.height = self.baker.size,
		.bit_depth = 8,
		.format = image::PixelFormat.RGBA,
		.pixels = self.texels,
		.allocator = mem,
	};
	gltf::ImageType mime = gltf::ImageType.IMAGE_PNG;
	char[]? encoded = self.encode_pixels(&decoded, ColorSpace.SRGB, &mime);
	// An encode that failed leaves the colour standing, which is still a better
	// file than the one grey it replaces.
	if (catch encoded) return key;
	defer free(encoded);

	// No memo entry: `ExportImage` is keyed on a device slot and a bake has none.
	// Two keys that baked the same picture write it twice, which is the honest
	// answer — they are two surfaces that agreed, not one image shared.
	key.texture = (int)self.add_image_texture("", encoded, mime);
	self.report.images++;
	return key;
}

<*
 Counts one copy's material against what the file kept of it.

 One place rather than three, because the three call sites — a node written as
 itself, a member of a batch, a node in a flattened export — have to agree about
 which of `shaded`, `baked_images` and `baked_colors` a copy lands in. The bake is
 already in the memo by the time this runs: `mesh_entry` put it there.
*>
fn void Exporter.count_shading(&self, NodeId id, bool shared)
{
	Node* node = self.scene.node(id);
	if (node == null || !self.loses_its_shader(node.material)) return;

	ExportBake baked = self.bake_for(id, node, shared);
	if (baked.texture >= 0)
	{
		self.report.baked_images++;
	}
	else if (baked.baked)
	{
		self.report.baked_colors++;
	}
	else
	{
		self.report.shaded++;
	}
}

<*
 Whether writing this node loses something the file cannot carry.

 A `ShaderMaterial` and nothing else. Testing `node.material != DEFAULT_MATERIAL`
 instead would count a `MeshLambertMaterial` too — and glTF describes one of
 those perfectly well: a base colour, a texture and a side are exactly what a
 glTF material is. That reported `shaded: 3025` of 3029 for `examples/village`, a
 number that says "almost everything lost its shading" about a file where almost
 nothing had.

 The distinction is the fragment body: a material with one is a shader program,
 and glTF describes surfaces rather than programs.
*>
fn bool Exporter.loses_its_shader(&self, uint material)
{
	if (material == DEFAULT_MATERIAL) return false;
	if (material >= self.pass.materials.len()) return false;
	return self.pass.materials[material].scripted();
}

<*
 Which device texture slot a node actually draws with.

 The material's map beats the mesh's own image, which is the rule
 `MeshPass.record` follows: reading `GpuMesh.texture` and never looking at the
 material means a script that put an image on a shape with
 `new three.MeshLambertMaterial({ map })` exports the shape untextured.
*>
fn int Exporter.texture_slot(&self, Node* node)
{
	if (node.material != DEFAULT_MATERIAL && node.material < self.pass.materials.len())
	{
		int mapped = self.pass.materials[node.material].texture;
		if (mapped != NO_TEXTURE) return mapped;
	}

	GpuMesh* mesh = self.pass.assets.mesh(node.asset, node.mesh);
	return mesh == null ? NO_TEXTURE : mesh.texture;
}

<*
 The exported texture this node samples, or -1.

 Keyed on the device slot — which is deduplicated by a hash of the decoded image
 across every loaded file, so two kit packs sharing an atlas write it once, and a
 `.png` on disk and the identical image inside a `.glb` are one entry in the
 written file as well as one upload on the device.

 ## Two ways to get the bytes

 From the source file, when there is one: a mesh that came from a `.glb` carries
 its image's encoded bytes in that file's buffer, and copying them across
 preserves whatever compression the artist chose — re-encoding a JPEG as a PNG
 would multiply the file size by five for no gain.

 Off the device, when there is not. A `DataTexture` has no file behind it, and
 neither does `three.texture(path)` once it is uploaded. Without this,
 `scene.export` reports `images: 0` on a scene whose entire character is eleven
 generated textures, and reloading it gives a village of flat colours. The pixels
 come back off the device and `png::save_bytes` encodes them.

 The readback is the expensive half — a queue idle per distinct texture — and it
 happens once per *device slot* rather than once per mesh, which is what the
 cache above it is for.

 An image copied out of a file keeps the name the file gave it. A generated one
 has none to keep.
*>
fn int? Exporter.texture_for(&self, Node* node)
{
	int slot = self.texture_slot(node);
	if (slot < 0) return -1;

	foreach (&known : self.images)
	{
		if (known.device == slot) return (int)known.texture;
	}

	// The source-file path, and only when the slot really is the one this mesh's
	// own glTF brought. A material's map is a different image entirely, and
	// reaching for the mesh's source bytes for it would write the wrong picture.
	GpuMesh* gpu_mesh = self.pass.assets.mesh(node.asset, node.mesh);
	Asset* asset      = self.pass.assets.slot(node.asset);
	if (gpu_mesh != null && slot == gpu_mesh.texture && asset != null && asset.has_stream && gpu_mesh.gltf_mesh >= 0)
	{
		int source = source_image_index(asset, gpu_mesh);
		if (source >= 0)
		{
			char[]? from_file = asset.stream.get_image_data((uint)source);
			gltf::Image* image = &asset.stream.gltf.images[source];
			if (try from_file) return self.add_device_image(slot, image.name, from_file, image.mimeType);
		}
	}
	return self.device_texture_for(slot);
}

// One image and its texture, remembered by the device slot it stands for.
fn int Exporter.add_device_image(&self, int slot, String name, char[] encoded, gltf::ImageType mime)
{
	uint texture = self.add_image_texture(name, encoded, mime);
	self.images.push({ .device = slot, .texture = texture });
	self.report.images++;
	return (int)texture;
}

<*
 Generated pixels to a file, in whichever format this export was asked for.

 The one place the `textures` option turns into bytes. Three call sites hand it
 pixels they made rather than pixels they read — a bake, a script-layer texture
 and a device readback — and none of them should be deciding a format alone.

 **PNG is the fallback rather than an error.** An encode that refuses leaves the
 picture standing in the format that always worked, which is a better file than
 no texture and a better outcome than failing a whole export over a codec.

 @param space : `The texture's own colourspace, which a KTX2 states: a mask stays linear.`
 @param mime : `Set to what was written, which is not always what was asked for.`
 @return `The encoded bytes, owned by the caller.`
*>
fn char[]? Exporter.encode_pixels(&self, image::Image* decoded, ColorSpace space, gltf::ImageType* mime)
{
	if (self.textures != ExportTextureFormat.PNG)
	{
		char[]? compressed;
		switch (self.textures)
		{
			case KTX2_BC7: compressed = encode_ktx2_bc7(decoded, space);
			case KTX2_BASIS: compressed = encode_ktx2_basis(decoded, space);
			case KTX2_UASTC: compressed = encode_ktx2_uastc(decoded, space);
			case PNG: unreachable();
		}
		if (try compressed)
		{
			*mime = gltf::ImageType.IMAGE_KTX2;
			self.report.compressed_images++;
			return compressed;
		}
	}

	*mime = gltf::ImageType.IMAGE_PNG;
	return png::save_bytes(decoded);
}

<*
 Adds one image and the texture sampling it, and returns the texture's index.

 A KTX2 is named under its extension rather than the core `source`, which glTF
 keeps for PNG and JPEG: a reader without the extension refuses the file instead
 of decoding a KTX2 it does not know.

 @param name : "The image's name, or empty"
 @param [in] encoded : "The image's bytes"
 @param mime : "What the bytes are, as the source said or the encoder chose"
*>
fn uint Exporter.add_image_texture(&self, String name, char[] encoded, gltf::ImageType mime)
{
	uint image = self.out.add_image(name, encoded, mime);
	String extension = self.declare_image(encoded, mime);
	// No sampler: a texture that names none takes the viewer's default, which is
	// repeat with mipmapped linear filtering — what `Assets` uploads with.
	return self.out.add_texture(image, -1, extension);
}

<*
 Declares whichever extension these image bytes actually need, and names it.

 **By the payload and never by the mime type**, which is the distinction that
 makes this a function rather than a line in the writer. `image/ktx2` covers two
 unrelated things — BCn blocks, which are ours, and Basis ETC1S or UASTC, which
 is `KHR_texture_basisu` — and only the bytes say which. A KTX2 copied verbatim
 out of an input `.glb` arrives here as often as one this export encoded, and
 declaring it by format would relabel a stranger's correct file as ours.

 Required rather than merely used, for both: a reader that skips the declaration
 gets an image it cannot decode and renders the material untextured with no
 indication why. Required makes it refuse the file instead.

 Called only by `add_image_texture`, which every image goes through, including
 the copy-through path, so there is no door an image can arrive by undeclared.

 @return `The extension's name, or "" for an image core glTF holds.`
*>
fn String Exporter.declare_image(&self, char[] encoded, gltf::ImageType mime)
{
	if (mime != gltf::ImageType.IMAGE_KTX2 && !is_ktx2(encoded)) return "";
	String extension = is_basis_ktx2(encoded) ? gltf::TEXTURE_BASISU_EXTENSION : gltf::TEXTURE_KTX2_EXTENSION;
	self.out.require_extension(extension);
	return extension;
}

<*
 A texture with no file behind it, read off the device and encoded.

 PNG rather than JPEG because the pixels are exact and should stay exact: a
 generated texture is often a pattern with hard edges — a checker, a brick
 course, a tile grid — and those are what JPEG is worst at.

 @return `The encoded bytes, owned by the caller.`
*>
fn char[]? Exporter.encode_from_device(&self, int slot, gltf::ImageType* mime)
{
	Gpu* gpu = self.pass.assets.gpu;
	if (gpu == null) return EXPORT_HAS_NOTHING_TO_WRITE~;
	if (!self.pass.assets.texture_alive(slot)) return EXPORT_HAS_NOTHING_TO_WRITE~;

	Texture* texture = self.pass.assets.texture_at(slot);
	sz size          = (sz)texture.width * (sz)texture.height * 4;

	char[] pixels = mem::new_array(char, size);
	defer free(pixels);
	texture.read_pixels(gpu, pixels)!;

	image::Image decoded = {
		.width = texture.width,
		.height = texture.height,
		.bit_depth = 8,
		.format = image::PixelFormat.RGBA,
		.pixels = pixels,
		.allocator = mem,
	};
	return self.encode_pixels(&decoded, texture.format.space, mime);
}

<*
 The bytes a device slot was loaded from, when it was loaded from anything.

 Copied rather than re-encoded, which is the rule for every source image: a KTX2
 stays the KTX2 it was, a PNG or a JPEG the file it was. Two doors lead back.
 `three.texture(path)` keeps its path on the slot, and a file's own image is the
 one its asset's memo maps to this slot — the reverse of the lookup
 `load_material_texture` makes, so a layer a script built from `meshMaterial` or
 `imageAt` copies the file's image too.

 @param [out] mime : `What the bytes are.`
 @param [out] own : `Whether the caller frees them.`
 @param [out] name : `The file's name for the image, or empty. Borrowed from the asset.`
 @return? EXPORT_HAS_NOTHING_TO_WRITE
*>
fn char[]? Exporter.source_bytes(&self, int slot, gltf::ImageType* mime, bool* own, String* name)
{
	*name = "";
	String path = self.pass.assets.texture_source(slot);
	if (path.len > 0)
	{
		char[]? loaded = file::load(mem, path);
		if (try loaded)
		{
			uint layer = self.pass.assets.texture_source_layer(slot);
			if (is_ktx2(loaded) && ktx2_layer_count(loaded) > 1)
			{
				char[]? sliced = extract_ktx2_layer(loaded, layer, mem);
				free(loaded);
				if (try sliced)
				{
					*mime = gltf::ImageType.IMAGE_KTX2;
					*own = true;
					return sliced;
				}
				return EXPORT_HAS_NOTHING_TO_WRITE~;
			}
			*mime = mime_of(loaded);
			*own = true;
			return loaded;
		}
	}
	foreach (&asset : self.pass.assets.assets)
	{
		if (!asset.alive || !asset.has_stream) continue;
		foreach (memo : asset.images.memo)
		{
			if (memo.texture != slot) continue;
			char[]? bytes = asset.stream.get_image_data((uint)memo.image);
			if (catch bytes) continue;
			*mime = asset.stream.gltf.images[memo.image].mimeType;
			*name = asset.stream.gltf.images[memo.image].name;
			*own = false;
			return bytes;
		}
	}
	return EXPORT_HAS_NOTHING_TO_WRITE~;
}

// An image's type by its first bytes, which is how the loader read it.
fn gltf::ImageType mime_of(char[] encoded) @local
{
	if (is_ktx2(encoded)) return gltf::ImageType.IMAGE_KTX2;
	if (encoded.len >= 2 && encoded[0] == 0xff && encoded[1] == 0xd8) return gltf::ImageType.IMAGE_JPEG;
	return gltf::ImageType.IMAGE_PNG;
}

<*
 Which material of the source file a mesh was drawn with, or -1.

 Walked from the primitive rather than remembered, because nothing the renderer
 keeps per mesh points back at the document: `GpuMesh.texture` is an index into
 the *shared* table and deliberately says nothing about which file or which
 material it came from — that is what makes it the dedup key.

 Two callers want this walk: the image lookup below, and the layer stack, which
 lives on the material and nowhere else.
*>
fn int source_material_index(Asset* asset, GpuMesh* mesh) @local
{
	if (mesh.gltf_mesh >= asset.stream.gltf.meshes.len()) return -1;
	gltf::Mesh source = asset.stream.gltf.meshes[mesh.gltf_mesh];
	if (mesh.gltf_primitive < 0 || mesh.gltf_primitive >= source.primitives.len()) return -1;

	sz? material_index = source.primitives[mesh.gltf_primitive].attributes.get("material");
	if (catch material_index) return -1;
	if (material_index >= asset.stream.gltf.materials.len()) return -1;
	return (int)material_index;
}

<*
 Which of the source file's images a mesh's base colour texture came from.
*>
fn int source_image_index(Asset* asset, GpuMesh* mesh) @local
{
	int material_index = source_material_index(asset, mesh);
	if (material_index < 0) return -1;

	int texture = asset.stream.gltf.materials[material_index].baseColorTexture.source;
	if (texture < 0 || texture >= asset.stream.gltf.textures.len()) return -1;

	int image = asset.stream.gltf.textures[texture].source;
	return image >= 0 && image < asset.stream.gltf.images.len() ? image : -1;
}

<*
 The material of the *source document* a node's mesh was drawn with, or -1.

 Where the normal, occlusion and emissive maps come from, and where an imported
 `CUSTOM_materials_layers` stack lives.

 `GpuMesh.layers` is the other candidate for the stack and is the wrong one,
 three times over. It is still lossy — `Assets.load_material_layers` drops
 `subsurface`, because nothing shades it — so writing it back would state a
 document the file never contained. It is rearranged: `hoist_shared_mask` moves a mask every layer reads into a slot of
 the stack's own, which is right for the bindings budget and wrong for a file. And
 it exists only after `ensure_uploaded`, which this path deliberately never calls
 — a mesh that has been added but not yet drawn would export as a mesh with no
 layers, a wrong answer that looks like a file without the extension.

 The parsed document has none of those problems. `Assets.load` keeps the stream
 open for as long as the asset lives, so the whole material is sitting there
 already parsed, complete, and in the file's own arrangement.

 @return `The index of the material inside the asset's own document, or -1 for a mesh with no file behind it. The index rather than the material, because it is also part of the dedup key — see ExportSurface.`
*>
fn int Exporter.source_material_of(&self, Node* node)
{
	Asset* asset = self.pass.assets.slot(node.asset);
	if (asset == null || !asset.has_stream) return -1;

	GpuMesh* mesh = self.pass.assets.mesh(node.asset, node.mesh);
	if (mesh == null || mesh.gltf_mesh < 0) return -1;

	return source_material_index(asset, mesh);
}

<*
 The exported texture for one image of one source document, or -1.

 The layer half of `texture_for`, and it has only that function's *first* source:
 the bytes come out of the file the layer was read out of. There is no fallback
 to a device readback, because there is nothing to read back — a layer's images
 reach the device through slots this path cannot walk back to.

 @param image : `Index into the source document's images array.`
*>
fn int Exporter.layer_texture_for(&self, AssetId id, int image)
{
	if (image < 0) return -1;

	foreach (&known : self.layer_images)
	{
		if (known.asset == id && known.image == image) return (int)known.texture;
	}

	Asset* asset = self.pass.assets.slot(id);
	if (asset == null || !asset.has_stream) return -1;
	if (image >= asset.stream.gltf.images.len()) return -1;

	char[]? encoded = asset.stream.get_image_data((uint)image);
	if (catch encoded) return -1;
	if (encoded.len == 0) return -1;

	gltf::Image* source = &asset.stream.gltf.images[image];
	uint texture = self.add_image_texture(source.name, encoded, source.mimeType);
	self.layer_images.push({ .asset = id, .image = image, .texture = texture });
	self.report.images++;
	return (int)texture;
}

<*
 Turns one parsed stack back into a written one, image indices and all.

 The one place the two vocabularies meet. A parsed `TextureInfo.source` is an
 *image* index — `layer_texture` resolved it through the textures array on the
 way in — while a written one is a *texture* index, so every slot goes through
 `layer_texture_for`, which is what allocates the texture in the output document.
 `gltf.c3l`'s writer has structs of its own precisely so this conversion cannot
 be skipped by accident.

 The transform rides along unchanged: it is `KHR_texture_transform`, which the
 parser reads off the same object and neither side interprets.
*>
fn void Exporter.write_layers(&self, uint material, AssetId id, gltf::MaterialLayers* source)
{
	uint stack = self.out.add_material_layers(
		material,
		self.write_layer_texture(id, source.heightTexture),
		source.bump
	);

	foreach (&layer : source.layers)
	{
		gltf::WriteMaterialLayer written = gltf::material_layer(layer.name);
		written.baseColorFactor = layer.baseColorFactor;
		written.metallicFactor = layer.metallicFactor;
		written.roughnessFactor = layer.roughnessFactor;
		written.baseColorTexture = self.write_layer_texture(id, layer.baseColorTexture);
		written.metallicRoughnessTexture = self.write_layer_texture(id, layer.metallicRoughnessTexture);
		written.normalTexture = self.write_layer_texture(id, layer.normalTexture);
		written.heightTexture = self.write_layer_texture(id, layer.heightTexture);
		written.bump = layer.bump;
		written.height_blend = layer.height_blend;
		written.height_offset = layer.height_offset;
		written.detailTexture = self.write_layer_texture(id, layer.detailTexture);
		written.detail_strength = layer.detail_strength;
		written.emissiveFactor = layer.emissiveFactor;
		written.emissiveTexture = self.write_layer_texture(id, layer.emissiveTexture);
		written.subsurface = layer.subsurface;
		written.mask = {
			.source = layer.mask.source,
			.channel = layer.mask.channel,
			.texture = self.write_layer_texture(id, layer.mask.texture),
			.attribute = layer.mask.attribute,
			.invert = layer.mask.invert,
		};
		written.blend_mode = layer.blend_mode;
		written.opacity = layer.opacity;
		written.enabled = layer.enabled;

		self.out.add_layer(stack, written);
		self.report.layers++;
	}
}

fn gltf::WriteTextureRef Exporter.write_layer_texture(&self, AssetId id, gltf::TextureInfo info)
{
	gltf::WriteTextureRef written = gltf::texture_ref(self.layer_texture_for(id, info.source));
	written.rotation = info.rotation;
	written.offset = info.offset;
	written.scale = info.scale;
	return written;
}

<*
 Whether the material this node draws with is a `three.LayeredMaterial`, and its
 index if it is.

 The other half of `source_material_of`. A stack a *script* wrote has no source
 document to be read out of, so it is read from `Material.script_layers`, the
 description `js/prelude/layers.js` sends across at construction.

 This beats an imported stack when a node has both, which is the rule
 `texture_slot` already follows one function up: the material is what the frame
 drew with. A script that loads a layered terrain and then puts its own
 `LayeredMaterial` on it has replaced the stack.

 @return `The index into MeshPass.materials, or -1. The index rather than the stack, because it is also the dedup key — see ExportMaterial.`
*>
fn int Exporter.script_material_index(&self, Node* node)
{
	Material* material = self.pass.material(node.material);
	if (material == null) return -1;
	return material.script_layers.present && material.script_layers.layers.len() > 0 ? (int)node.material : -1;
}

<*
 A script's stack, written out.

 The mirror of `write_layers`, and the differences are all consequences of where
 the description came from.

 Height, bump, roughness, metalness and the metallic-roughness map all cross,
 because a script can now state every one of them. That is what keeps this
 lossless where writing `GpuLayers` back would not be: the description is the
 whole of what the script said, not a reduction of a file.

 `subsurface` is the one thing left out, and it is left out because a script
 cannot say it either — there is no light transport for it to mean anything to,
 so a stack that round-trips through here never had one.

 The tint and the opacity are read now, not remembered. `Material.layer_params`
 answers with the shader's baked literals for a plain layer and with the live
 push block for one that asked to be `animated`, so a tint a script has been
 animating exports as whatever it is at the moment of the export.

 The tint goes into `baseColorFactor.rgb` with an alpha of 1 and the opacity into
 the extension's own `opacity` beside it. The importer multiplies the two, so
 that round-trips to the numbers that went in — putting the opacity in the alpha
 instead would come back the same in the product and wrong in both fields.

 Every layer here is enabled: `LayeredMaterial` drops `enabled: false` before it
 generates anything, so a disabled layer never reaches the host.
*>
fn void Exporter.write_script_layers(&self, uint material, Material* source)
{
	uint stack = self.out.add_material_layers(
		material,
		self.material_map(source, source.script_layers.base_height_binding, source.uv_transform_or_identity()),
		{
			.strength = source.script_layers.base_bump_strength,
			.distance = source.script_layers.base_bump_distance,
		}
	);
	int shared_mask = source.textures.at(source.script_layers.mask_binding);

	foreach (&layer : source.script_layers.layers)
	{
		float[4] params = source.layer_params(layer);
		float[4] base_uv = source.uv_transform_or_identity();
		gltf::WriteTextureRef layer_map = self.script_layer_texture(source, layer.map_binding);
		layer_map.scale = {
			base_uv[0] * layer.uv_scale[0], base_uv[1] * layer.uv_scale[1]
		};
		layer_map.offset = {
			base_uv[2] * layer.uv_scale[0] + layer.uv_offset[0],
			base_uv[3] * layer.uv_scale[1] + layer.uv_offset[1],
		};

		gltf::WriteMaterialLayer written = gltf::material_layer(layer.name);
		written.baseColorFactor = { params[0], params[1], params[2], 1.0 };
		written.opacity = params[3];
		written.baseColorTexture = layer_map;
		written.normalTexture = self.script_layer_texture(source, layer.normal_binding);
		written.emissiveTexture = self.script_layer_texture(source, layer.emissive_binding);
		written.metallicRoughnessTexture = self.script_layer_texture(source, layer.mr_binding);
		written.normalTexture.scale = layer_map.scale;
		written.normalTexture.offset = layer_map.offset;
		written.emissiveTexture.scale = layer_map.scale;
		written.emissiveTexture.offset = layer_map.offset;
		written.metallicRoughnessTexture.scale = layer_map.scale;
		written.metallicRoughnessTexture.offset = layer_map.offset;
		written.metallicFactor = layer.metallic;
		written.roughnessFactor = layer.roughness;
		written.heightTexture = self.script_layer_texture(source, layer.height_binding);
		written.heightTexture.scale = layer_map.scale;
		written.heightTexture.offset = layer_map.offset;
		written.bump = { .strength = layer.bump_strength, .distance = layer.bump_distance };
		written.height_blend = layer.height_blend;
		written.height_offset = layer.height_offset;
		gltf::WriteTextureRef detail_tex = self.script_layer_texture(source, layer.detail_binding);
		detail_tex.scale = { base_uv[0] * layer.detail_uv_scale[0], base_uv[1] * layer.detail_uv_scale[1] };
		detail_tex.offset = {
			base_uv[2] * layer.detail_uv_scale[0] + layer.detail_uv_offset[0],
			base_uv[3] * layer.detail_uv_scale[1] + layer.detail_uv_offset[1],
		};
		written.detailTexture = detail_tex;
		written.detail_strength = layer.detail_strength;
		written.emissiveFactor = { layer.emissive_factor[0], layer.emissive_factor[1], layer.emissive_factor[2] };
		written.blend_mode = (gltf::LayerBlendMode)layer.blend_mode;
		written.mask = {
			.source = (gltf::LayerMaskSource)layer.mask_source,
			.channel = (gltf::LayerMaskChannel)layer
				.mask_channel, // A layer with no mask sampler of its own reads a channel of the stack's
				// shared one, which is the arrangement the generator produces and the one
				// the extension's per-layer `channel` field exists for. Written per layer
				// because that is how the file spells the sharing — several layers naming
				// one textureInfo — which is what `hoist_shared_mask` undoes on the way
				// back in.
			.texture = layer.mask_binding != 0 ? self.script_layer_texture(source, layer.mask_binding)
				: gltf::texture_ref(self.device_texture_for(shared_mask)),
			.attribute = layer.mask_attribute,
			.invert = layer.invert,
		};
		written.enabled = true;

		self.out.add_layer(stack, written);
		self.report.layers++;
	}
}

fn gltf::WriteTextureRef Exporter.script_layer_texture(&self, Material* source, uint binding)
{
	return gltf::texture_ref(self.device_texture_for(source.textures.at(binding)));
}

<*
 The exported texture for a device slot: the file it was loaded from, or the
 device's own pixels when there is no file.

 `texture_for`'s second source on its own, and the only one a script's image has:
 a `LayeredMaterial`'s maps are `three.texture(path)`, `asset.imageAt()` and
 `DataTexture` handles. The first two have bytes on disk or in a file, and those
 are copied (`source_bytes`); only a generated picture is read back and encoded in
 the format the export asked for. A block-compressed texture cannot be read back,
 so one with no source is the only thing this drops.

 It shares `texture_for`'s memo rather than the layer one, and that is the point:
 the key is the device slot, which is already content-deduplicated, so a stack
 whose base map and whose first layer sample one image write it once. The layer
 memo exists for the *imported* path, where there is no device slot to key on.

 @return `The document's texture index, or -1 when there is no device, the slot is dead, or the readback failed.`
*>
fn int Exporter.device_texture_for(&self, int slot)
{
	if (slot < 0) return -1;

	foreach (&known : self.images)
	{
		if (known.device == slot) return (int)known.texture;
	}

	gltf::ImageType mime = gltf::ImageType.IMAGE_PNG;
	bool own = true;
	String name;
	char[]? encoded = self.source_bytes(slot, &mime, &own, &name);
	if (catch encoded)
	{
		own = true;
		encoded = self.encode_from_device(slot, &mime);
	}
	// Counted rather than dropped. A block-compressed texture with no source behind
	// it cannot be read back as pixels, and a glTF written without it is a material
	// that lost its picture — which the report has to say, because the file cannot.
	if (catch encoded)
	{
		self.report.skipped++;
		return -1;
	}
	defer if (own) free(encoded);
	return self.add_device_image(slot, name, encoded, mime);
}

<*
 The glTF material one surface needs, written once per distinct surface.

 `ExportSurface` is both the argument and the dedup key, and says why it is the
 whole of it.
*>
fn int Exporter.material_for(&self, ExportSurface surface)
{
	foreach (&known : self.materials)
	{
		if (known.key.equals(surface)) return (int)known.material;
	}

	// The material's own roughness and metalness, which is what the specular term
	// reads and so what the frame was drawn with. A material nobody set them on is
	// `roughness: 1, metallic: 0` — fully rough and not metallic — which is both
	// this renderer's default and the surface a glTF viewer draws closest to what
	// it saw here.
	// 
	// `reflectance` has no slot. `KHR_materials_specular` is where it would go, and
	// it is not written: this renderer's 0 is that extension's 1, so a file
	// carrying the extension would reload here as a material with no highlight and
	// a file without it would reload in a viewer as one that has always had one.
	// Neither direction round-trips, and the one that loses less is the one that
	// stays silent. The dedup key carries it anyway — see `ExportSurface`.
	// 
	// `BLEND` for a transparent material, because that is what this renderer does
	// with one: the alpha is a blend factor and not a cutoff. `MASK` is no longer
	// only a bake's answer — `material.alphaTest` is a threshold on the base
	// colour's alpha and nothing else, which is what `MASK` means, so it writes
	// the mode and the cutoff it was given. An opaque material stays `OPAQUE`
	// rather than being written as `BLEND` with an alpha of 1 — the two render the
	// same and only one of them tells a viewer it may skip the sort.
	uint written = self.out.add_material(
		surface.name,
		{ surface.base_color[0], surface.base_color[1], surface.base_color[2], surface.base_color[3] },
		metallic: surface.surface[1],
		roughness: surface.surface[0],
		base_color_texture: uv_texture_ref(surface.texture, surface.uv_transform),
		double_sided: surface
			.double_sided, // `MASK` is the third answer and only a bake produces it: the alpha of a
			// baked image is the body's `discard` and nothing else, so a leaf cut out of
			// a quad comes back as the leaf rather than as the quad. Blending still wins
			// where a material asked for it — the alpha does the cutting there too, and
			// with a soft edge.
		alpha_mode: surface.transparent ? gltf::AlphaMode.BLEND
			: (surface.cutout ? gltf::AlphaMode.MASK : gltf::AlphaMode.OPAQUE),
		// The material's own threshold where it stated one, and the format's own
		// default where the cut-out came from a bake instead — a `discard` has no
		// number behind it, and 0.5 is what a reader assumes when the field is
		// absent.
		alpha_cutoff: surface.surface[3] > 0 ? surface.surface[3] : 0.5,
	);
	self.out.set_material_maps(
		written,
		normal: surface.normal,
		occlusion: surface.occlusion,
		emissive: surface.emissive,
		emissive_factor: { surface.emissive_factor[0], surface.emissive_factor[1], surface.emissive_factor[2] },
		metallic_roughness: surface.metallic_roughness
	);

	// After `add_material`, because the stack hangs off the material that was just
	// added and `add_material_layers` takes its index.
	if (surface.script_material >= 0)
	{
		Material* source = self.pass.material((uint)surface.script_material);
		if (source != null) self.write_script_layers(written, source);
	}
	else if (surface.layers_material >= 0)
	{
		Asset* asset = self.pass.assets.slot(surface.layers_asset);
		if (asset != null && asset.has_stream && surface.layers_material < asset.stream.gltf.materials.len())
		{
			self.write_layers(
				written,
				surface.layers_asset,
				&asset.stream.gltf.materials.get_ref((usz)surface.layers_material)
				.layers_ext);
		}
	}

	self.materials.push({ .key = surface, .material = written });
	self.report.materials++;
	return (int)written;
}

<*
 Everything about a node that decides its glTF material, resolved.

 The maps are resolved here rather than in `material_for`, which is what lets the
 dedup key be what gets written. Resolving one writes its image into the document
 on the first call and answers from the memo afterwards, so doing it before the
 dedup check costs nothing: an image any material references has to be in the
 file, and two materials that turn out to be one reference the same one.

 The script's material wins over the source document's, map by map. A node drawing
 a file's mesh under its own `LayeredMaterial` shows the script's stack and the
 script's base normal; a node drawing it under a `MeshLambertMaterial` with a
 `normalMap` on it shows that one. Writing the file's would be a picture the frame
 did not draw. Where the script stated nothing the file's map crosses, which is
 the rule `emissive_factor` already followed and is now what all four follow.

 The metallic-roughness map is one of the four: the built-in material samples it
 per texel (`METALNESS_ROUGHNESS_MAP`) and multiplies the two factors by it, as
 glTF does. A built-in map carries the material's uv transform, because the frame
 sampled every map through it.

 What else of the source material crosses is read from the source document, as
 the layer stack is: its name, and its `CUSTOM_materials_layers` object even when
 that holds only a `base` height map and no layers.

 ## What a bake replaces

 Everything the body already looked at. `s.albedo` arrives multiplied by the
 mesh's own image, and a `LayeredMaterial` *is* a generated body — so a baked
 material writes neither the source image nor the layer stack beside its answer.
 Writing them would apply each of them twice: the moss once in the image and once
 in `CUSTOM_materials_layers`, the base map once inside the bake and once as the
 texture the factor multiplies.

 The normal map is the exception and stays. A bake carries colour and no surface
 detail — it is flat by construction, being unlit — so the one map that adds
 something the image cannot is the one glTF understands natively.

 @param baked : `What running this node's body came back with, or an empty record. A baked image is the base colour map, and a baked colour is the base colour factor; either way the mesh's own image is not written, because the body already sampled it.`
*>
fn ExportSurface? Exporter.surface_for(&self, Node* node, Material* material_of, float[4] color, ExportBake baked)
{
	int source_material    = self.source_material_of(node);
	gltf::Material* source = source_material < 0 ? null
		: self.pass.assets.slot(node.asset).stream.gltf.materials.get_ref((usz)source_material);
	ExportSurface surface = {
		.name = source == null ? "" : source.name,
		.base_color = color, // `texture_for` is skipped entirely when the body ran, not merely
		// overridden: it writes the image into the document on the way past, and an
		// image the bake already sampled has no reader left.
		.texture = baked.baked ? baked.texture : self.texture_for(node)!,
		.cutout = baked.cutout
			&& baked
				.texture >= 0, // A null material is one whose slot was collected while a node still named
				// it, which `MeshPass.record` draws as nothing at all. Every answer here has
				// the same shape for it — opaque, single-sided, the identity transform.
				// A baked image is indexed by the mesh's own TEXCOORD_0 with nothing applied
				// to it — `mesh.shady` rasterises the bake into the attribute as the file
				// carries it, and the body's own sampling already went through the transform
				// inside the bake. Writing the transform again would apply it twice.
		.uv_transform = baked.texture >= 0 || material_of == null ? UV_IDENTITY
			: material_of.uv_transform_or_identity(),
		.surface = material_of == null ? (float[4]) { 1, 0, 0, 0 } : material_of.surface(),
		.transparent = material_of != null && material_of.blend != BlendMode.NONE,
		// `material.emissive` times `material.emissiveIntensity`, which is exactly
		// what glTF's `emissiveFactor` is: linear, and multiplying the emissive
		// texture when there is one. Clamped, because the factor's range is 0..1 in
		// the format — a strength above 1 is this renderer's own and needs
		// `KHR_materials_emissive_strength` to survive, which is not written.
		.emissive_factor = material_of == null ? (float[3]) { 0, 0, 0 } : clamped_emissive(material_of),
		.double_sided = material_of != null && material_of.cull == CULL_MODE_NONE,
		.normal = gltf::NO_TEXTURE_REF,
		.occlusion = gltf::NO_TEXTURE_REF,
		.emissive = gltf::NO_TEXTURE_REF,
		.metallic_roughness = gltf::NO_TEXTURE_REF,
		.layers_asset = NO_ASSET,
		.layers_material = -1,
		.script_material = self.script_material_index(node),
	};

	// `material.alphaTest` is glTF's `MASK`, exactly — a threshold on the base
	// colour's alpha with nothing else about it — so it is the one alpha mode this
	// renderer has a lossless equivalent for, and it says so. The threshold rides
	// `surface[3]` because that is where the record carries it; see
	// `Material.surface`.
	//
	// It composes with a bake rather than fighting it: a baked image whose alpha
	// came from a `discard` is already `cutout`, and this can only turn the flag on.
	if (surface.surface[3] > 0) surface.cutout = true;

	if (surface.script_material >= 0)
	{
		Material* script = self.pass.material((uint)surface.script_material);
		if (script != null)
		{
			ScriptLayers* stack = &script.script_layers;
			float[4] uv = script.uv_transform_or_identity();
			surface.normal = self.material_map(script, stack.base_normal_binding, uv);
			surface.metallic_roughness = self.material_map(script, stack.base_surface_binding, uv);
			surface.occlusion = self.material_map(script, stack.base_occlusion_binding, uv);
			surface.emissive = self.material_map(script, stack.base_emissive_binding, uv);
		}
		// After the base maps, which a bake of albedo leaves alone, and before the
		// return: the stack does not survive one. See the header above.
		if (baked.baked) surface.script_material = -1;
		return surface;
	}

	// A built-in material's own maps — `MeshLambertMaterial`'s `normalMap`, `aoMap`,
	// `emissiveMap` and `metalnessRoughnessMap`, four sampler slots on the pipeline
	// every untextured mesh already uses.
	//
	// **Asked by pipeline**, through `shades_built_in`, and that is not a detail:
	// a `ShaderMaterial`'s own samplers sit at the *same bindings*, so reading them
	// here without the test would write an agent's noise texture out as a normal
	// map. It is the same guard `MeshPass.map_flags` puts on the same four slots.
	if (material_of != null && self.pass.shades_built_in(material_of))
	{
		float[4] uv = material_of.uv_transform_or_identity();
		surface.normal = self.material_map(material_of, MaterialBinding.NORMAL_MAP, uv);
		surface.occlusion = self.material_map(material_of, MaterialBinding.OCCLUSION_MAP, uv);
		surface.emissive = self.material_map(material_of, MaterialBinding.EMISSIVE_MAP, uv);
		surface.metallic_roughness = self.material_map(material_of, MaterialBinding.METALNESS_ROUGHNESS_MAP, uv);
	}

	if (source == null) return surface;
	// The file's maps, and only where the script did not state one — the rule the
	// emissive *factor* below already follows, applied to the images beside it. A
	// script that put its own normal map on a file's mesh drew with the script's,
	// and writing the file's would be a picture the frame did not show.
	if (surface.normal.texture < 0) surface.normal = self.write_layer_texture(node.asset, source.normalTexture);
	if (surface.occlusion.texture < 0)
	{
		surface.occlusion = self.write_layer_texture(node.asset, source.occlusionTexture);
	}
	if (surface.emissive.texture < 0)
	{
		surface.emissive = self.write_layer_texture(node.asset, source.emissiveTexture);
	}
	if (surface.metallic_roughness.texture < 0)
	{
		surface.metallic_roughness = self.write_layer_texture(node.asset, source.metallicRoughnessTexture);
	}
	// The file's factor, and only where the script did not state one. Every other
	// field here is read off the source material unconditionally because the script
	// has no way to say them; `material.emissive` is a way to say this one, and a
	// script that did should not be overwritten by the file it started from.
	if (surface.emissive_factor[0] == 0 && surface.emissive_factor[1] == 0 && surface.emissive_factor[2] == 0)
	{
		surface.emissive_factor = { source.emissiveFactor.x, source.emissiveFactor.y, source.emissiveFactor.z };
	}
	// The imported stack, on the same terms as the script's one above: a body that
	// baked has already applied it. A stack of no layers still has a `base` height
	// map to carry, which is the one place the extension gives a material's relief.
	if (source.layers_ext.present && !baked.baked)
	{
		surface.layers_asset = node.asset;
		surface.layers_material = source_material;
	}
	return surface;
}

// `material.emissive` times its intensity, in glTF's range.
//
// `Material.emissive_value` answers linear rgb with the strength folded in, which
// is what the format's `emissiveFactor` means — but the format bounds it at 1 and
// this renderer does not, so a lamp at intensity 4 is written as the brightest
// factor there is rather than as a number a validator refuses.
fn float[3] clamped_emissive(Material* material) @local
{
	float[4] value = material.emissive_value();
	return {
		math::clamp(value[0], 0.0f, 1.0f),
		math::clamp(value[1], 0.0f, 1.0f),
		math::clamp(value[2], 0.0f, 1.0f),
	};
}

// The map in one of a material's bindings, with the uv transform the frame
// sampled it through. None at all for an empty one, so no transform is written.
fn gltf::WriteTextureRef Exporter.material_map(&self, Material* material, uint binding, float[4] uv)
{
	int texture = self.device_texture_for(material.textures.at(binding));
	return texture < 0 ? gltf::NO_TEXTURE_REF : uv_texture_ref(texture, uv);
}

<*
 A base colour map carrying `material.repeat` and `material.offset`.

 The renderer applies these in the fragment stage before a material body runs, so
 they are part of what the frame showed and belong in the file.
 `KHR_texture_transform` is the only place core glTF has for them — without it a
 tiling floor exports with its texture stretched once across the whole surface.

 `Material.uv_transform_or_identity` has already turned the all-zero "unset" into
 the identity, and the identity writes no extension.
*>
fn gltf::WriteTextureRef uv_texture_ref(int texture, float[4] uv_transform) @local
{
	gltf::WriteTextureRef written = gltf::texture_ref(texture);
	written.scale = { uv_transform[0], uv_transform[1] };
	written.offset = { uv_transform[2], uv_transform[3] };
	return written;
}

<*
 One mesh's vertices, from wherever they can be had without touching the device.

 The three sources are the header's, in its order. Nothing here uploads, decodes
 or reads back.

 @return `False when there is nothing writable — a line mesh, whose indices are pairs rather than triangles.`
*>
fn bool Assets.read_geometry(&self, AssetId id, uint mesh, GeometryBuilder* out)
{
	Asset* asset = self.slot(id);
	if (asset == null) return false;
	GpuMesh* gpu_mesh = self.mesh(id, mesh);
	if (gpu_mesh == null) return false;

	if (asset.has_stream && gpu_mesh.gltf_mesh >= 0)
	{
		return read_stream_geometry(asset, gpu_mesh, out);
	}

	if (asset.has_primitive)
	{
		asset.primitive.build(out);
		return out.positions.len() > 0;
	}

	// Before the hull, and that order is the whole of it: a terrain has a picking
	// tree like every other shape, so without this branch it reached the fallback
	// below and was written with the hull's *projected* uvs — world units, tens or
	// hundreds of them across the field, where the shape's own uv runs 0..1. Any
	// texture on an exported terrain then tiled once per world unit.
	if (asset.has_terrain)
	{
		asset.terrain.build(out);
		return out.positions.len() > 0;
	}

	// Before the hull for the same reason: a merged asset carries a picking
	// tree like every other shape `upload_built` filed, so without this branch
	// it fell through to the fallback below and came back with normals
	// averaged from scratch and uvs projected face by face — exactly the
	// approximation a merge's flat normals and real uvs were baked to avoid.
	// `Assets.merge` copies the concatenated streams onto the slot for exactly
	// this read.
	if (asset.has_merged)
	{
		out.positions.add_all(&asset.merged.positions);
		out.normals.add_all(&asset.merged.normals);
		out.uvs.add_all(&asset.merged.uvs);
		out.colors.add_all(&asset.merged.colors);
		out.indices.add_all(&asset.merged.indices);
		return out.positions.len() > 0;
	}

	// A hull, and anything else built through `upload_built` that kept a picking
	// tree. Not a line mesh: `upload_built` skips the tree for those, which is
	// exactly why the arrays being empty is the test.
	if (gpu_mesh.hull_positions.len == 0 || gpu_mesh.hull_triangles.len == 0) return false;
	return read_hull_geometry(gpu_mesh, out);
}

<*
 Re-reads a primitive out of the file it was loaded from.

 The `@each_*` macros rather than a memcpy for `upload_primitive`'s reason: a
 glTF buffer view may be strided, and these are what know the stride. What comes
 out is tightly packed, which is what the writer's accessors want.
*>
fn bool read_stream_geometry(Asset* asset, GpuMesh* mesh, GeometryBuilder* out) @local
{
	if (mesh.gltf_mesh >= asset.stream.gltf.meshes.len()) return false;
	gltf::Mesh source = asset.stream.gltf.meshes[mesh.gltf_mesh];
	if (mesh.gltf_primitive < 0 || mesh.gltf_primitive >= source.primitives.len()) return false;

	return read_primitive_streams(&asset.stream, source.primitives[mesh.gltf_primitive], out);
}

<*
 A hull, out of the CPU copy the picking tree holds.

 Its normals and its uvs are recomputed rather than stored, and that is exact
 rather than approximate: `build_convex` splits a vertex per face, so every
 vertex here belongs to exactly one triangle. The accumulated normal is therefore
 that triangle's, and the uv is that triangle's own planar projection through the
 same `face_basis` the builder used.

 Two passes over the triangles rather than one, because the uv needs a *unit*
 normal and the normals are only unit after the accumulate. The cost is one more
 walk of a list that is already in cache; the alternative is normalising each
 face twice.
*>
fn bool read_hull_geometry(GpuMesh* mesh, GeometryBuilder* out) @local
{
	foreach (position : mesh.hull_positions) out.positions.push(position);
	foreach (position : mesh.hull_positions) out.normals.push({ 0, 0, 0 });
	// A vertex no triangle reached keeps a zero normal rather than a NaN one.
	// glTF requires unit normals, and zero is the lesser of the two lies.
	smooth_normals(mesh.hull_positions, mesh.hull_triangles, out.normals.array_view(), { 0, 0, 0 });
	foreach (triangle : mesh.hull_triangles)
	{
		if (triangle[0] >= out.positions.len() || triangle[1] >= out.positions.len()
			|| triangle[2] >= out.positions.len()) continue;
		foreach (corner : triangle) out.indices.push(corner);
	}

	// Now that the normals are unit, the projection. A vertex no triangle reached
	// keeps (0, 0) — it has no face and therefore no plane to be projected onto,
	// and it is also not in the index buffer, so nothing will sample it.
	foreach (position : mesh.hull_positions) out.uvs.push({ 0, 0 });
	foreach (triangle : mesh.hull_triangles)
	{
		foreach (corner : triangle)
		{
			if (corner >= out.positions.len()) continue;
			Vec3 normal = out.normals[corner];
			if (normal.length() < 0.5f) continue;
			Vec3 tangent;
			Vec3 bitangent;
			face_basis(normal, &tangent, &bitangent);
			Vec3 at = out.positions[corner];
			out.uvs[corner] = { at.dot(tangent), at.dot(bitangent) };
		}
	}
	return out.indices.len() >= 3;
}

<*
 The camera, as a glTF camera on a node of its own.

 Without this an exported scene opens wherever the viewer decides, which for most
 viewers is a framing of the bounding box — so a scene composed for a particular
 angle arrives pointing somewhere else.

 The orbit camera reduces to a placement cleanly: `Camera.eye` is where it is and
 `Camera.orbit_dir` is the direction from the target back to the eye, which is
 the node's +Z — because a glTF camera looks down *-Z*, and -Z is therefore the
 direction from the eye toward the target.

 `fov` is degrees here and radians in the file; `aspectRatio` is deliberately not
 written, which tells a viewer to use its own viewport rather than letterboxing
 to whatever the offscreen target happened to be.
*>
fn void Exporter.write_camera(&self)
{
	Camera* camera = &self.pass.camera;

	uint written = self.out.add_camera(
		"camera",
		math::deg_to_rad(camera.fov),
		camera.near_plane,
		zfar: camera.far_plane
	);
	uint node = self.out.add_node("camera", translation: camera.eye(), rotation: rotation_towards(camera.orbit_dir()));
	self.out.set_node_camera(node, written);
	self.out.add_root(node);
	self.report.nodes++;
}

<*
 Every light, as a `KHR_lights_punctual` on a node of its own — directional or
 point, whichever `Light.direction.w` says it is.

 `Light.direction` is the *surface-to-light* direction. A glTF directional light
 shines along its node's -Z, and the direction light *travels* is the negation of
 surface-to-light — so the node's +Z is the vector as stored, and no negation
 appears here at all. Getting that backwards lights the far side of everything,
 which reads as the exporter having the normals wrong.

 The colour goes straight across: both sides mean linear rgb, so
 `three.lights[1].color = 0x4060ff` reloads as the same blue. **The intensity is
 written in the importer's units**, which are Blender's Watts: the importer
 divides a sun by pi and a point lamp by 4 pi² (`DIRECTIONAL_FROM_WATTS` and
 `POINT_FROM_WATTS` in `js/prelude/asset.js`), so this multiplies by the same and
 a round trip is exact. An area light is already in Watts and goes across as is.

 **A point light is a place rather than a heading**, so it is written as a `POINT`
 with the range in the extension's own `range` field and the position on the
 node's translation, and it carries no rotation at all — a point light has nothing
 to aim. That is the one shape in here that round trips without a convention to
 get backwards.

 **The names say which one is the sun.** Light zero casts the scene's shadows and
 nothing in glTF records that, so it is written as `sun` and the rest as `light 1`
 and up. Reloading into this renderer puts them back in the same order, which is
 what makes the distinction survive.

 The ambient floor cannot be written. `KHR_lights_punctual` has no ambient light
 — it was removed from the extension before ratification — and there is no other
 standard slot for one. A scene with a high floor therefore reloads darker in a
 viewer than it looked here. Folding it into a directional light's intensity
 would be a different picture rather than the same one.
*>
fn void Exporter.write_light(&self)
{
	// The scene's own copy, which `set_lighting` keeps equal to the frame's while
	// the scene is on screen and which is the only copy while it is not.
	Lighting* lighting = &self.scene.look.lighting;
	for (uint i = 0; i < lighting.count; i++) @pool()
	{
		Light light   = lighting.lights[i];
		if (light.meta[2] >= 2)
		{
			Vec3 right = { light.area_right[0], light.area_right[1], light.area_right[2] };
			Vec3 up = { light.area_up[0], light.area_up[1], light.area_up[2] };
			Vec3 outward = right.cross(up).normalize();
			float width = light.area_right[3] * 2.0f;
			float height = light.area_up[3] * 2.0f;
			gltf::AreaLightShape shape = light.meta[2] == 3
				? (width == height ? gltf::AreaLightShape.DISK : gltf::AreaLightShape.ELLIPSE)
				: (width == height ? gltf::AreaLightShape.SQUARE : gltf::AreaLightShape.RECTANGLE);
			String name = string::tformat("area %d", i);
			uint written = self.out.add_area_light(name, shape, width, height,
				color: { light.color[0], light.color[1], light.color[2] }, power_watts: light.color[3],
				range: light.direction[3]);
			uint node = self.out.add_node(name,
				translation: { light.direction[0], light.direction[1], light.direction[2] },
				rotation: quat_from_basis(right.normalize(), up.normalize(), outward));
			self.out.set_node_area_light(node, written);
			self.out.add_root(node);
			self.report.nodes++;
			continue;
		}
		Vec3 where    = { light.direction[0], light.direction[1], light.direction[2] };
		float range   = light.direction[3];
		bool punctual = range > 0.0f;

		// A *direction* of zero length points nowhere, and normalising it would put
		// NaNs into the node's rotation. Nothing is written rather than something
		// wrong. A point light at the origin is a light at the origin.
		if (!punctual && where.length() < 1e-6f) continue;

		String name = i == 0 ? "sun" : string::tformat("light %d", i);
		uint written = self.out.add_light(
			name,
			punctual ? gltf::LightType.POINT : gltf::LightType.DIRECTIONAL,
			color: { light.color[0], light.color[1], light.color[2] },
			intensity: light.color[3] * (punctual ? WATTS_PER_POINT : WATTS_PER_DIRECTIONAL),
			range: punctual ? range : 0
		);
		uint node = punctual
			? self.out.add_node(name, translation: where)
			: self.out.add_node(name, rotation: rotation_towards(where.normalize()));
		self.out.set_node_light(node, written);
		self.out.add_root(node);
		self.report.nodes++;
	};
}

<*
 The rotation that puts a node's +Z along `forward`.

 Both callers want the same thing and neither wants a full look-at: a camera and
 a directional light are aimed by their -Z, so the vector handed in is already
 the +Z and the basis is completed around it.

 The up axis flips near the pole for `Camera.pitch`'s reason: with `up` parallel
 to `forward` the cross product is zero, the basis is degenerate and the
 quaternion comes back full of NaN. Nothing errors — the camera simply renders
 nothing — so the case is handled rather than asserted.
*>
fn Quaternionf rotation_towards(Vec3 forward) @local
{
	Vec3 up = math::abs(forward.y) > 0.999f ? (Vec3) { 0, 0, 1 } : (Vec3) { 0, 1, 0 };
	Vec3 x  = up.cross(forward).normalize();
	Vec3 y  = forward.cross(x);
	return quat_from_basis(x, y, forward);
}
