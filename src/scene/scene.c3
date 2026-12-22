<*
 The graph root, traversal, the instance table and `stats()`.

 ## The thesis, as code

 An instance is an immutable asset reference plus a transform, and that is what
 makes every scene the API can express optimised by construction.
 `build_draw_list` is where that stops being a claim: a traversal produces one
 `Instance` record per drawn node, records sharing an `(asset, mesh)` key land
 next to each other, and each run of them becomes one `vkCmdDrawIndexed` with an
 instance count. A thousand copies of a wall are a thousand 148-byte transforms
 and one draw. There is no fast path and no batching heuristic — there is no
 other path.

 ## Three passes, and why they are separate

 update_world_matrices   parent-relative TRS -> world matrix, dirty-driven
 build_draw_list         traverse, cull, sort by bucket key, write instances
 MeshPass.record         upload, bind, draw

 The first is the only one that touches the hierarchy, and the only one that can
 be skipped — a scene where nothing moved does not walk at all, which matters
 because a frame asks for it three to five times (see `Scene.matrices_current`).
 The second is rebuilt every frame because culling depends on the camera. The
 third is in `render/pass.c3` and knows nothing about nodes.

 ## Culling is on by default and it changes the numbers

 An instance outside the frustum is dropped from the draw list, so `stats()`
 deliberately does *not* read the last frame's list — it rebuilds with culling
 off, so that "1000 instances is 1 draw call" is a statement about the scene
 rather than about where the camera happened to be pointing.
*>
module three;

import std::collections::list;
import std::sort;
import std::math;
import std::math::vector;
import std::math::matrix;
import std::math::quaternion;
import collision;

<* Failures returned by `Scene.set_mesh_lods`. *>
excuse LOD_TOO_MANY, LOD_INVALID_MESH, LOD_SKIN_MISMATCH;

<* Maximum simultaneous subtree cull volumes on one scene. *>
const sz MAX_CULL_VOLUMES = 8;

<* Maximum fallback LOD tiers per mesh (excluding base LOD 0). *>
const sz MAX_LOD_LEVELS = 4;

<* Symmetric screen-height hysteresis (±8%) around LOD thresholds to prevent flicker. *>
const float LOD_HYSTERESIS = 0.08f;

<* Shape of a subtree spatial cull volume. *>
enum CullShape : char
{
	NONE,
	SPHERE,
	CYLINDER,
}

<*
 Subtree-scoped spatial volume that drops nodes whose world bounds leave it.
*>
struct CullVolume
{
	CullShape shape;
	NodeId root;
	bool local_space;
	bool cull_shadows;
	Vec3 center;
	float radius;
	float y_min;
	float y_max;
}

<*
 One fallback LOD tier. `mesh == NO_MESH` drops the instance (small-feature cull).
*>
struct LodEntry
{
	AssetId asset;
	uint mesh;
	float min_screen_h;
}

<*
 LOD fallback chain registered for one `(key_asset, key_mesh)` pair, sorted by
 descending `min_screen_h`.
*>
struct LodChain
{
	AssetId key_asset;
	uint key_mesh;
	LodEntry[MAX_LOD_LEVELS] levels;
	uint count;
}

<*
 One instance, exactly as the GPU reads it. Mirrored in `shaders/mesh.shady`.

 148 bytes: two `float4x4`, a `float4` and a `uint` under scalar layout, which is
 4-byte aligned, so an array of these is tightly packed and indexable by
 `SV_InstanceID` with no padding rules to get wrong. `normal` carries the inverse
 transpose in its upper 3x3 — see `normal_matrix` for why the model matrix will
 not do.

 ## Why `color` and `variant` are here rather than in the material

 This is the only per-copy channel a draw call has. Everything else a mesh draws
 with — the pipeline, the uniforms, the texture — is bucket state, pushed once for
 the whole `vkCmdDrawIndexed`, so two copies that disagree about any of it are two
 buckets and two draws. These two disagree for free: they are read out of this
 array by `SV_InstanceID`, so a thousand differently coloured copies of one mesh
 stay one draw call. The alternative is two materials, which is two pipelines'
 worth of bucket state.

 `variant` selects a row of the material's uniform table and is nothing at all to
 the default shader. `color` multiplies albedo in both.
*>
struct Instance
{
	Matrix4f model;
	Matrix4f normal;
	// Multiplies albedo. The alpha is carried for a `shade()` body to read; the
	// opaque pipeline does not blend with it.
	float[4] color;
	// Which row of the material's table. Clamped in the shader against the row
	// count the material declared, so a variant past the end is the last row rather
	// than a read off the end of the push block.
	uint variant;
	// Where this copy's joint matrices start, in matrices, with `POSE_LIVE` in the
	// top bit saying which buffer they are in.
	// 
	// The field a crowd is affordable because of. A hundred characters mid-stride
	// at a hundred different phases disagree about this one uint and about nothing
	// else, so they key a hundred different frames out of one baked table and stay
	// a single `vkCmdDrawIndexed`. Zero on a mesh with no skin.
	uint pose;

	// The baked frame after `pose`, and how far toward it this copy is — so a
	// clip sampled thirty times a second plays smoothly at any rate. Zero and
	// zero on a copy held on one frame, on a live or composed character (whose
	// palette is exact already) and on everything unskinned.
	// 
	// The pair is what keeps interpolation free of draw calls: two offsets and a
	// fraction still disagree per instance and nothing else does, so a crowd at a
	// hundred phases between frames is still one draw call. The mix is
	// `blend_frames` in `shaders/skin_math.shady`.
	uint pose_next;
	float pose_t;

	// Which slice of this frame's morph weights this copy reads, **plus one** — so
	// zero is "this copy does not morph", which is the quiet default and what
	// every copy of every mesh in every file without targets carries.
	// 
	// Per instance for `pose`'s reason: two faces built from one head mesh have to
	// be able to wear different expressions and still be one draw call.
	uint morph;

	<*
	 Where this copy's baked light sits in the lightmap atlas: xy the uv of its
	 tile's corner, zw the tile's size. **zw zero is "this copy has no tile"**, and
	 is what every copy carries until `three.lights.bake()` has run.

	 Per copy rather than per bucket, which is the whole of how an instanced mesh
	 is lightmapped at all: two copies of one crate stand in different light and
	 need different tiles, and `SV_InstanceID` is renumbered by culling every frame
	 — so the tile travels with the copy rather than being looked up by an index
	 the shader cannot trust. It costs 16 bytes an instance and no draw call.
	*>
	float[4] lightmap;
	// Index (+1) into `FrameBlock.material_anims`, or 0 for no animated material override.
	uint mat_anim;
}

<*
 One instanced draw.

 `first` and `count` index `Scene.instances`. The pass hands the shader
 `instances + first * sizeof(Instance)` rather than passing `first` as a push
 constant, so `SV_InstanceID` starts at zero in every bucket and the
 firstInstance-versus-InstanceIndex question never has to be answered.
*>
struct Bucket
{
	AssetId asset;
	AssetId pose_asset;
	uint mesh;
	uint material;
	uint first;
	uint count;

	<*
	 The one node in this bucket, when a soft body writes its vertices, and
	 `NO_NODE` otherwise.

	 The only place a bucket names a node, and it can only exist because a soft
	 bucket holds exactly one copy by construction. `MeshPass.write_soft_vertices`
	 is what reads it: the vertices it writes are per node, and every other field
	 here describes something shared.
	*>
	NodeId node;

	<*
	 How many of `count` the camera can see, and they are the first ones.

	 Two passes read one instance array, and this is the whole of how. The shadow
	 pass draws `[first, first + count)` — every copy that can throw a shadow into
	 the frame — and the colour pass draws `[first, first + visible)`. A copy the
	 camera cannot see but the light can sits in the tail and is rasterised into
	 the map only.

	 It is a prefix and not a mask because `vkCmdDrawIndexed` takes a first and a
	 count: two ranges out of one array means one of them is contiguous from
	 `first`, and the sort puts the visible ones there. See the comparator in
	 `build_draw_list` — the tiebreak sits *after* `preskinned`, so it orders
	 copies within a bucket rather than splitting one in two.

	 Equal to `count` in every frame with no shadow pass.
	*>
	uint visible;

	<*
	 Where this bucket's static casters start, counted from `first`, and how many
	 there are.

	 The second partition of one instance array, and the order is the whole trick.
	 `visible` needs a prefix and the static set needs a run, and two independent
	 halves cannot both be prefixes — so the sort lays a bucket out in four cells:

	 [ visible dynamic | visible static | hidden static | hidden dynamic ]
	 <----------- visible ----------->
	 <--- static_count --->
	 ^ static_first

	 Visible is still exactly the prefix `record` has always drawn. The static run
	 is contiguous and `record_shadow` draws it alone when rebuilding the cached
	 half of the map. The *dynamic* casters are the two ends, which is the one
	 thing this ordering gives up: a bucket holding both static and hidden dynamic
	 copies costs the dynamic shadow pass two `vkCmdDrawIndexed` instead of one.
	 Movers are the small half by construction, so the split is paid on a handful
	 of buckets — and the alternative was giving up the visible prefix, which every
	 colour draw depends on.

	 With nothing marked static the middle two cells are empty and the layout is
	 `[visible | hidden]`.

	 A pre-skinned bucket is never static: its vertices come out of a buffer the
	 compute pass wrote this frame, indexed from the bucket's own first copy, so
	 "it did not move" cannot be true of one and drawing a sub-range of it would
	 read another copy's posed vertices. `Scene.set_static_caster` refuses there.
	*>
	uint static_first;
	uint static_count;

	<*
	 Whether the compute pass poses these copies before the render pass reads them.

	 Part of what makes two draws two draws. Everything else a bucket keys on is
	 about *what* is drawn; this is about where the vertices are read from, and a
	 pre-skinned copy reads a buffer the compute pass wrote while its neighbour
	 reads the mesh's own stream. They cannot share a `DrawRecord`, so they cannot
	 share a bucket.

	 That is the honest cost of the flag: routing one character of a crowd through
	 compute splits it off into a draw call of its own. It is not a switch to flip
	 on a hundred copies of a zombie.
	*>
	// Metadata captured during bucket coalescing for opaque sorting and GPU compute culling.
	float min_depth;
	int render_order;
	bool preskinned;
	char cull_volume;
	bool has_occluder;
	bool flipped_winding;
	bool cull_intersect;
	bool may_be_occluded;
	bool is_transparent;
	char _pad;
}

<*
 What an agent reads its own cost off.

 `draw_calls` and `unique_meshes` are the same number until one mesh can be drawn
 under two materials. `draw_calls` is the bucket count; `unique_meshes` counts
 distinct (asset, mesh) pairs across those buckets, so one mesh drawn under two
 materials is two draws and one mesh.
*>
struct SceneStats
{
	uint draw_calls;
	uint unique_meshes;
	uint instances;
	uint nodes;
	uint triangles;
	uint vertices;
	// How many assets are resident, which is the number a level transition has to
	// bring back down — see `Assets.resident`. Not the size of the asset table: the
	// free list is the difference, and a working unload that grew the table would
	// otherwise read as a leak.
	uint assets;
	uint textures;
	usz texture_bytes;
	// Of those bytes, the block-compressed ones. `texture_bytes` less this is the
	// RGBA8 share — a PNG or JPEG map that could have been BC7.
	usz texture_compressed_bytes;
	// Slots of the device-wide texture array in use, and how many it holds. Zero
	// and zero on a device without descriptor indexing, where there is no array.
	uint texture_slots;
	uint texture_slot_capacity;
	<*
	 How many materials a script has built and not yet had collected.

	 Filled in by `MeshPass.stats` rather than here, for `shadow_draws`' reason:
	 materials live on the pass and the graph cannot see them. The two built-in
	 ones are not counted — they are shared, they cannot be disposed, and a floor
	 of 2 on the one number this exists to watch would be noise in front of it.

	 It is `assets` for the other resource that has to be given back by hand. A
	 material holds a `VkPipeline`, `material.dispose()` is what gives it back, and
	 this is how a script finds out whether it is doing that — the same job
	 `stats().assets` does for `unloadUnused`. It falls at the *collection*, not at
	 the dispose: a material a node still names is still holding everything it
	 held.
	*>
	uint materials;
	<*
	 How many nodes are collision geometry.

	 What `object.collides = false` is for, seen from the other side. Every mesh
	 counted here is a box in the spatial index and a box tested by every sweep and
	 every raycast; the ones that are not counted cost a query nothing at all,
	 because `rebuild_query_index` files them out rather than rejecting them.

	 Counted with the index's own predicate — alive, drawable, `collides`, and a
	 mesh with a BVH — rather than read off `QueryIndex.entries`, because the index
	 is built by the first query after an invalidation and a scene that has not
	 asked one yet has no entries. Reading the list would answer 0 for a scene full
	 of walls, which is the wrong kind of wrong for a number whose job is to say
	 "this is bigger than you think".

	 The number to watch when a sweep gets slow. Decoration defaults to collision
	 geometry, so a scene grows this without being asked to, and the gap between
	 this and `nodes` is what a level's author has said out loud.

	 A `KHR_implicit_shapes` proxy — the box a barrel collides as, placed by
	 `instantiate({ physics: true })` — is counted here and in `nodes`, and in
	 none of `drawCalls`, `instances` or `triangles`. It is a collider that is
	 not a drawing, which is exactly what those three numbers should say about
	 it.
	*>
	uint colliders;

	<*
	 How many scenes exist right now, including this one.

	 Filled in by `MeshPass.stats` rather than here, for `materials`' reason: the
	 list is on the pass and a scene cannot see it.

	 The number a level transition has to bring back down, and the only thing that
	 says so. `new three.Scene()` shows a new world without freeing the one before
	 it — that is what makes building the next level early possible — so a game
	 that never calls `scene.dispose()` reads as correct in every other number
	 here while holding a node pool, a physics world and a set of asset references
	 per level it has ever shown.
	*>
	uint scenes;
	// From the last `update`, not from this call — `stats()` rebuilds with culling
	// off, so there is nothing to count during it. Zero until the first `update`,
	// and zero again after any `update` made with `Scene.cull` false: nothing was
	// dropped, and reporting the frame before it would be a stale number wearing a
	// live one's name.
	// 
	// It means the camera in a shadowed frame too. A frame that built one unculled
	// list for both passes reported 0 here whenever the pass was on — honest, and
	// saying nothing.
	uint culled_last_frame;
	// What the light's box dropped, over the same frame. Copies rejected by *both*
	// frustums, so it is what neither pass drew rather than the difference between
	// the two lists — `Scene.shadow_culled` has why. Zero in a frame with no shadow
	// pass, where there is no second box to be outside of.
	uint shadow_culled_last_frame;
	// Copies dropped by a subtree `CullVolume` over the last frame.
	uint volume_culled_last_frame;
	// Drawables skipped in whole-subtree hierarchy prunes over the last frame.
	uint subtree_culled_last_frame;
	// Drawables dropped by software occluders over the last frame.
	uint occluded_last_frame;

	<*
	 What skinning costs, reported apart from everything else.

	 A design with a live palette would want this to warn about a per-frame upload.
	 This design has no per-frame upload for a baked character — the whole point of
	 it — so the lie would be the other way round, and hiding the cost would tell
	 an agent that a rigged file costs what an unrigged one does.

	 What it actually costs is here: how many draws are skinned, how many copies
	 those cover, and the pose memory that was uploaded once and is held for as
	 long as the assets are. `preskinned_instances` is called out separately
	 because it is the expensive one — a compute-routed copy holds a posed mesh of
	 its own, per frame in flight, and it is the only one of the three paths whose
	 cost grows with the vertex count rather than with the joint count.
	*>
	uint skinned_draws;
	uint skinned_instances;
	uint preskinned_instances;
	usz pose_bytes;

	<*
	 How many draw calls the last shadow pass made, and 0 in a frame that had none.

	 The one number in here that is about the frame rather than about the scene,
	 and it has to be: whether a bucket casts is a property of its material and of
	 the pass, not of the graph, so `Scene` cannot work it out and `MeshPass.stats`
	 fills it in afterwards. It is also the only way a script can see that turning
	 shadows on roughly doubled its draw calls — `draw_calls` counts the scene pass
	 alone.
	*>
	uint shadow_draws;

	<*
	 How many draw calls the depth prepass recorded, and 0 in a frame that had none
	 — `three.depthPrepass` off, or nothing in the scene the prepass can speak for.

	 `shadow_draws`' kind of number: about the frame rather than about the graph,
	 filled in by `MeshPass.stats`. It is what a script watches to see whether a
	 scene of custom bodies is actually getting the prepass, since a material whose
	 vertices or discards the prepass cannot reproduce is left out of it.
	*>
	uint prepass_draws;

	<*
	 How many draw calls went into the cached half of the shadow map, and 0 in a
	 frame that did not rebuild it — which is most frames, and is the number worth
	 watching.

	 `shadow_draws` beside it is what the frame paid; this is what the rebuild cost
	 on the frames there was one. A script that sees this stay at zero while a
	 character walks about is seeing the cache work. A script that sees it equal to
	 the caster count every frame has something invalidating it — a camera that has
	 not settled, most likely, or a node marked static that something is still
	 moving.

	 Zero in every frame with no static caster at all, which is a frame with no
	 cached map to rebuild rather than a cheap one.
	*>
	uint shadow_static_draws;
	uint shadow_views;
	uint shadow_rejected;
	uint shadow_updates;
	usz shadow_update_texels;
	uint shadow_deferred;

	<*
	 Whether the cut-out shadow pipeline exists.

	 One bool rather than a count, because there is at most one: `material.alphaTest`
	 needs a fragment stage on a pass that has none, so the whole of what a scene
	 with foliage in it costs the shadow map is a second `VkPipeline` and a bind per
	 run of cut-out buckets. False is what a project that never set `alphaTest`
	 reports, forever — see `ShadowMap.cutout_pipeline` for why it is built the
	 first frame something asks and not before.
	*>
	bool shadow_cutout;

	<*
	 The static light cache, as `three.lights.bake()` last left it.

	 `lightmap_receivers` is how many copies hold a tile and `lightmap_skipped` how
	 many static receivers were refused one — a mesh with no uvs, uvs that tile, or
	 uvs that overlap themselves. The gap between them is the whole of what a bake
	 covers, and is the number to look at before wondering why a scene got no
	 faster.

	 The first three are zero until the first bake and stay at the last one's
	 numbers afterwards. `lightmap_dirty` is the live one: how many tiles a light
	 or a receiver has moved out from under and the catch-up has not reached yet.
	 Those tiles are still displayed while they wait.
	*>
	uint lightmap_receivers;
	uint lightmap_skipped;
	usz lightmap_bytes;
	uint lightmap_dirty;

	<*
	 The four blocks of memory the renderer owns, in bytes.

	 `texture_bytes` and `pose_bytes` above were the only memory numbers here, and
	 between them they miss nearly all of it. A 1080p frame is a colour and a depth
	 image before a single mesh is loaded; a post chain is two or three more, at
	 eight bytes a pixel; one `three.light.shadow.size = 4096` is two D32 images
	 and is larger than every other number in this struct put together; and a
	 scene's geometry is on the device *and* kept on the CPU, because
	 `scene/asset.c3` holds the positions and the triangle index for picking.

	 Read off the allocations rather than recomputed from extents and formats, so
	 they cannot drift from what was actually asked of the device.

	 `shadow_bytes` and `geometry_bytes` are filled in by `MeshPass.stats`, which
	 can see the shadow map and the asset table. The other two need the `Renderer`
	 and are filled in by `JsRuntime.scene_stats`; they are zero in a runtime with
	 no device, along with everything else here that needs one.
	*>
	usz shadow_bytes;
	usz occlusion_bytes;
	usz target_bytes;
	usz post_bytes;
	usz geometry_bytes;
	usz cluster_bytes;
	uint cluster_overflow;

	<*
	 What the sweeps since the last host tick cost — `SweepCounters`.

	 The one block here that is about *work already done* rather than about the
	 scene as it stands, and it is here because the alternative was reading the
	 three ratios off mesh sizes and loop bounds. A slow `three.moveAndSlide` is
	 one of three things — too many triangles per sweep, too many advancement
	 steps per sweep, too many sweeps per call — and no other number in this
	 struct can tell them apart.

	 Zeroed by the tick, so a script reading it inside a frame is told about that
	 frame; a `--script` run with no frames in it accumulates over the script.
	*>
	SweepCounters sweep;

	// What the foot IK did since the last host tick — `FootIkCounters`.
	FootIkCounters foot_ik;
}

// A drawable node, flattened out of the hierarchy and waiting to be sorted into
// buckets. `key` packs (asset, mesh); `material` is kept beside it rather than
// folded in because `bucket_key` already spends all 64 bits on two full-range
// uints and narrowing either half to make room would be a silent wrap rather
// than an error. Two compares instead of one is the cheaper price.
// 
// `order` leads the sort and is the material index for everything that is not
// blended or a line, so consecutive buckets share a pipeline wherever they can —
// which is what keeps the per-bucket `cmdBindPipeline` from thrashing once a
// scene uses more than one material. See `draw_order`.
struct Draw @local
{
	AssetId asset;
	AssetId pose_asset;
	uint mesh;
	uint material;
	ulong key;
	uint slot;
	// Where this draw sits in the frame — `draw_order`'s answer, not the material
	// index. Computed at push time because the comparator cannot compute it:
	// `quicksort` takes a captureless function pointer, so the sort has no way to
	// reach a table saying which materials are transparent.
	uint order;
	// Signed distance from the near plane to the world-bounds centre. A
	// transparent draw sorts by it farthest first, across buckets, because the
	// blended pipelines write no depth and ordering is what stands in for the depth
	// buffer. An opaque one sorts by it nearest first, inside its bucket only, so
	// the early depth test has something in front to reject against. Zero in a
	// frame that computed no world boxes - no culling and nothing transparent.
	float depth;
	// Whether the camera can see this copy, as opposed to whether the light can. A
	// draw is in the list if *either* is true; this says which range of its bucket
	// it belongs in. Always true in a frame with no shadow pass.
	bool visible;
	// Whether the compute pass poses this copy. A field beside the key rather than
	// a bit inside it, for `material`'s reason: `bucket_key` spends all 64 bits on
	// two full-range uints, and stealing one would be a silent wrap. It is a
	// tiebreaker in the sort so that copies routed the same way stay adjacent and
	// coalesce.
	bool preskinned;
	// Whether this copy belongs to the half of the shadow map that is drawn once
	// and kept — `Node.static_caster`. Beside `visible` rather than in the key for
	// the same reason `visible` is: it decides where a copy sits inside its bucket,
	// not which bucket it lands in.
	bool is_static;
	// Whether a soft body is writing this copy's vertices. Not a sort key at all,
	// unlike `preskinned`: it does not group copies, it *separates* them — a soft
	// body's vertices are its own, so the coalescing loop opens a bucket for one
	// and closes it again immediately. See `Bucket.node`.
	bool soft;
	// Whether this draw straddled a frustum plane or CullVolume boundary rather than sitting wholly inside.
	bool cull_intersect;
	// Whether this draw's screen footprint overlaps any closer software occluder in every active view.
	bool may_be_occluded;
}

<*
 Where a copy sits inside its bucket: the last key of the sort, and the only one
 that is not about which bucket it lands in.

 Four cells, ordered so the camera-visible copies are a prefix and the static
 casters are a run — see `Bucket.static_first` for the diagram and for why both
 have to be true at once. Everything is cell 0 in a frame with no shadow pass and
 nothing marked static.
*>
fn uint draw_cell(bool visible, bool is_static) @local @inline
{
	if (visible) return is_static ? 1 : 0;
	return is_static ? 2 : 3;
}

struct Scene
{
	List{Node} nodes;
	List{uint} free_slots;
	NodeId root;

	// The asset table this scene's nodes count against, or null. See
	// `attach_assets`.
	Assets* assets;

	// One per instantiated subtree of an asset that has animation clips —
	// `scene/animation.c3`. The first per-instance state that is not a transform,
	// which is why it is a list beside the nodes rather than a field on one: a
	// `Node` is an asset reference plus a matrix, and paying a player's worth of
	// bytes on every node of every scene to animate a dozen of them is the wrong
	// trade.
	List{AnimationPlayer} players;

	// The nodes being kept on bones — `Scene.attach_socket`. Empty in every scene
	// that has not asked for one, which is almost all of them.
	List{Socket} sockets;

	// Skinned meshes borrowing another character's rig — `Scene.attach_follower`.
	List {RigFollower} followers;

	// The nodes kept on a hand controller — `Scene.track_hand`.
	List{TrackedNode} tracked;

	// The nodes carrying morph weights — `Scene.set_morph_weights`. A side table
	// rather than a field on `Node`, because a scene of ten thousand crates should
	// not carry ten thousand empty lists for a feature none of them use.
	List{MorphWeights} morphs;

	// The nodes carrying active `KHR_animation_pointer` material overrides —
	// `Scene.set_material_anim`. Side table beside `morphs` for the same reason.
	List{NodeMaterialAnim} material_anims;

	// The nodes an application poses by hand — `Scene.set_palette`. A side table
	// beside `morphs` and for its reason, and empty in every scene whose
	// characters are posed by a clip or by bone nodes, which is all of them until
	// something outside three.c3 owns a skeleton. See `scene/skin.c3`.
	List{LivePalette} palettes;

	// Rebuilt by `update`; read by `MeshPass.record`.
	List{Draw} draws;
	List{Instance} instances;
	List{Bucket} buckets;

	// Whether the copies may read their lightmap tiles this frame — `MeshPass.
	// refresh_lightmap` decides, from whether the atlas still holds the set of
	// lights that are marked baked. False puts every light back in the real-time
	// loop, which is what clearing `light.baked` has to do.
	bool lightmap_live;

	<*
	 What has happened to the static receivers since the lightmap last looked.

	 A counter for `static_revision`'s reason: the pass compares it against the
	 number it last resolved and walks the node pool only when the two differ. It
	 is bumped beside every one of those bumps that has a node in hand, and the
	 node is marked rather than the atlas dropped — a tile is per copy.

	 `lightmap_dirty_all` is the same signal for a change no node can be named for
	 — a removal, a re-parenting — where the conservative answer is every tile.
	*>
	uint lightmap_changes;
	bool lightmap_dirty_all;

	bool cull;
	// The working counter, zeroed at the top of every `build_draw_list`. It is zero
	// for the whole of a `stats()` call, because that call rebuilds with no frustum
	// on purpose — which is why the number `SceneStats` reports is the one below.
	uint culled;
	// What the last `update` culled. Two fields rather than one because the two
	// callers of `build_draw_list` ask different questions: a frame wants to know
	// what the camera dropped, and `stats()` deliberately rebuilds with culling off
	// so its instance count cannot depend on where the camera points. Sharing one
	// field means that rebuild erases the frame's answer on its way past, and the
	// reported number is then zero forever.
	uint culled_last_frame;
	// The same pair again for the *light's* box. Counted only in a frame that has a
	// shadow pass, because in every other frame there is no second frustum and zero
	// is the honest answer.
	// 
	// A drawable is in the shadow list unless *both* frustums rejected it, so this
	// counts the copies that are in neither pass — not the difference between the
	// two lists. `culled` above is still "what the camera dropped", and the two
	// overlap by exactly the copies the light kept for its own pass.
	uint shadow_culled;
	uint shadow_culled_last_frame;
	// Subtree-scoped spatial cull volumes and per-frame drop counters.
	CullVolume[MAX_CULL_VOLUMES] cull_volumes;
	uint cull_volume_count;
	uint volume_culled;
	uint volume_culled_last_frame;
	uint subtree_culled;
	uint subtree_culled_last_frame;
	// Stereo-safe software occluder culling state (buffer allocated lazily on first occluder).
	bool occlusion_culling;
	// GPU compute cluster/instance culling toggle (default true).
	bool gpu_culling;
	// Coarse front-to-back opaque bucket sorting toggle (default true).
	bool opaque_front_to_back;
	uint occluder_count;
	uint occluded;
	uint occluded_last_frame;
	OcclusionBuffer* occlusion;
	// Subtree conservative-bound cache state for hierarchical culling.
	bool subtree_bounds_dirty_all;
	ulong subtree_assets_revision;
	ulong subtree_margins_hash;
	ulong subtree_casting_hash;
	sz subtree_soft_count;
	// Per-mesh fallback LOD chains and global screen-size bias (default 1.0).
	List {LodChain} mesh_lods;
	float lod_bias;
	bool started;

	<*
	 Whether every node's `world` is the one its local transform implies.

	 The flag that makes the second and third `update_world_matrices` of a frame
	 free — three to five walks per frame: one for `Scene.bounds`, one for
	 `follow_camera`, one inside `Scene.update`, and more if a script asks for a
	 bounding box. `dirty` already saved the matrix arithmetic on the repeats; it
	 never saved the traversal, the per-node validation or the 64-byte
	 `parent_world` copy per recursion, which is what is left when a scene is
	 standing still.

	 Set in exactly one place and cleared in exactly one place.
	 `update_world_matrices` sets it; `invalidate` clears it, and every mutation
	 that sets a `Node.dirty` anywhere goes through `invalidate` — the setters here,
	 and the three writers outside this file that reach for `Node.dirty` directly
	 (`AnimationPlayer.apply`, `Physics.write_back`, `setTransform` at the JS
	 boundary). The cost of getting it wrong is a node drawn at its previous
	 transform, so `Scene.touch` is what makes a hand-written `node.position = ...`
	 land rather than a nicety.
	*>
	bool matrices_current;

	<*
	 `bounds`, as it last answered, and whether that answer is still good.

	 `Scene.bounds` is exact, not conservative — it transforms every vertex of
	 every drawable node, which measures at 100k–370k vertex transforms on the
	 reference village. It is called once per frame by the shadow fit and a second
	 time per frame by any attached follow camera, for a value that changes only
	 when the scene does.

	 The invalidation is the whole of the risk, and it is stated plainly because a
	 stale box is not a crash: it is a shadow fit around the wrong region and a
	 camera framed on the wrong thing, both of which look like a tuning problem. So
	 the flag is cleared by `invalidate` beside `matrices_current` and by nothing
	 else — the two are invalidated by exactly the same events, because a box over
	 world matrices cannot go stale without a world matrix going stale first.

	 The one thing outside this file that could move it is the asset table: a mesh
	 that finished uploading after the box was taken would have hull positions the
	 box was not fitted around. It cannot happen — `create_slot` retains the mesh it
	 names and retaining is what uploads, so every node in a scene is past that
	 point before the node exists. `Node.world_box` keys on the hull length anyway,
	 because the per-node cache below outlives a single call and is therefore
	 exposed to it in a way this flag is not.

	 This flag is the *whole-scene* short circuit and is all a still frame pays.
	 The frame where something did move falls through to a union over
	 `Node.world_box`, which refits only the nodes whose matrices were recomputed —
	 a character walking through a level is one box, not the level.
	*>
	collision::Aabb3 bounds_box;
	bool bounds_current;

	<*
	 How many per-node world boxes have been fitted since this scene was created.

	 A diagnostic rather than a number anything renders from. `Scene.bounds` is only
	 cheap because this stops counting when the nodes it unions stand still, and
	 that is not a property the box itself can be asked about — a correct box and a
	 box that cost a million vertex transforms to get look identical. `bounds_test`
	 asserts on it directly; nothing else reads it.
	*>
	uint bounds_fits;

	<*
	 Bumped whenever something a *static* caster contributes to the shadow map
	 could have changed.

	 `render/shadow.c3` keeps a depth image of everything marked
	 `Node.static_caster` and re-rasterises it only when this number moves — see
	 `ShadowMap.static_fit` for the rest of the key. It is deliberately separate
	 from `matrices_current`: a walking character moves every frame and must not
	 cost the village its cached map.

	 Two writers, and the interesting one is the walk. `update_branch` bumps this
	 whenever a static node's world matrix is recomputed, which is the only place
	 that knows a node *actually* moved — a static wall under a dynamic group moves
	 when the group does, and the setter that moved the group was never shown the
	 wall. `invalidate` bumps it for the changes that are not a movement: a node
	 added or removed, a subtree re-parented, a material swapped, a node joining or
	 leaving the static set.

	 Bumped conservatively in both. Over-bumping costs a re-render of the static
	 map and is invisible; under-bumping is a shadow of where a building used to
	 be, which looks like a lighting bug rather than a stale cache.
	*>
	uint static_revision;

	<*
	 The broad phase over drawable nodes — `scene/query.c3`.

	 Beside the two caches above and invalidated by the same call, for the same
	 reason: it is derived from the world matrices and cannot go stale without one
	 of them going stale first. It differs in *when* it is rebuilt — `Scene.bounds`
	 is refreshed by whoever asks and the shadow fit reads it every frame, where
	 this one is rebuilt only by a query. A frame that asks nothing spatial pays
	 nothing for it.
	*>
	QueryIndex query;

	// What the sweeps since the last host tick cost — `SweepCounters`, reported
	// as `three.stats().sweep`. Beside the index because it is the index's
	// consumers being counted, and zeroed by the tick rather than by a query, so
	// a script reading it inside a frame is told about that frame.
	SweepCounters sweep;

	// The characters whose feet are put on the ground every frame — `scene/foot_ik.c3`.
	// A handful at most: it is for heroes. Zeroed like `sweep`, and for its reason.
	List{FootIkRig} foot_rigs;
	uint foot_ik_serial;
	FootIkCounters foot_ik;

	// How many nodes are marked static right now. Maintained by the two writers of
	// `Node.static_caster` and by `kill`, and read by `MeshPass.prepare` to decide
	// whether the light's fit should hold still — see `ShadowMap.fit`'s `stable`. A
	// count rather than a bool because it has to go back down: a scene that marked
	// a wall static and then removed the wall has nothing to cache.
	uint static_nodes;

	<*
	 What names this scene from JavaScript, and it is never reused.

	 A `Scene` in a script is a host scene plus this number. It has to outlive the
	 scene itself: a disposed scene's id must keep answering "no such scene" rather
	 than coming back as somebody else, which is the same argument `NodeId` makes
	 for its generation and the reason this counts up rather than indexing
	 `MeshPass.scenes`.
	*>
	uint id;

	<*
	 This scene's physics world — `scene/physics.c3`.

	 Here rather than on the runtime because a body names a `NodeId`, and the node
	 pool those index into is on this struct. It is what makes a level's bodies
	 survive the switch to it: they are built while the scene is off screen, and
	 `activate` shows a world that is already standing up.

	 **Only the active scene is stepped.** `frame_loop.c3` advances one world per
	 frame, so bodies in a scene nobody is looking at are correct and motionless.
	 Stepping every world would charge a game for the levels it is not playing.
	*>
	Physics physics;

	<*
	 This scene's navigation bake and the flow fields over it — `scene/nav.c3`.

	 Beside `physics` and for its reason, with one difference worth knowing: a bake
	 is CPU voxelization over this scene's own triangles and needs no frame at all,
	 so a scene that is not active bakes exactly as well as one that is. That is
	 the larger half of what owning these buys — the next level's pathfinding can
	 be solved before anybody sees it.
	*>
	NavMesh nav;
	List{NavFieldSlot} nav_fields;

	<*
	 How this scene is lit and what it clears to — see `SceneLook`.

	 Kept here so that `activate()` brings a world back the way it was rather than
	 the way a fresh scene starts. The renderer holds one live copy of each of
	 these, because there is one frame; this is the copy that survives not being
	 the one on screen.
	*>
	SceneLook look;
}

<*
 The look of a scene: the colour it clears to, its light, and its shadows.

 One struct because there is one moment they all change — `activate()` — and a
 switch that carried two of the three would be a bug that only shows in the one
 it forgot.

 What is *not* here is the machine: the assets, the materials, the camera, the
 post chain and the shadow map's image and pipeline all belong to the renderer
 and are reused by whichever scene is on screen. The line is whether two scenes
 could sensibly disagree about it.
*>
struct SceneLook
{
	// `scene.background`, already clamped, with alpha pinned at one —
	// `js_background_set` has why there is no alpha to set.
	float[4] clear;
	// `three.light` and `three.lights`: every light this world is lit by, and the
	// ambient floor under them. The active scene's is the one that shades the
	// frame.
	Lighting lighting;
	// `three.light.shadow`, the five settings and none of the device objects.
	ShadowSettings shadow;
	// Shared opt-in cube-array settings for every point light in this scene.
	PointShadowSettings point_shadow;
	ShadowBudget shadow_budget;
	AmbientOcclusionSettings ambient_occlusion;
	// `scene.background` when it is an image, and `scene.environment` — see
	// `SkyLook`. Both are counted references and `Scene.free_sky` gives them back.
	SkyLook sky;
}

// What a scene starts on, and what `new three.Scene()` therefore shows: the
// renderer's own defaults, so a script that sets a background and a script that
// does not render the same first frame.
const SceneLook DEFAULT_LOOK = {
	.clear = DEFAULT_CLEAR,
	.lighting = DEFAULT_LIGHTING,
	.shadow = DEFAULT_SHADOW,
	.point_shadow = DEFAULT_POINT_SHADOW,
	.shadow_budget = DEFAULT_SHADOW_BUDGET,
	.ambient_occlusion = DEFAULT_AMBIENT_OCCLUSION,
	.sky = DEFAULT_SKY,
};

<*
 Where every node generation in the process comes from.

 Global rather than per-slot, and that is what makes more than one scene safe.
 `Scene.node` rejects a handle whose generation disagrees with the slot's — but
 two scenes both starting at zero would have a node 5 generation 0 each, and a
 handle from one would resolve to the other's node with nothing to say so. Drawn
 from here, no two live nodes anywhere share a `(index, generation)` pair, so a
 handle used against the wrong scene fails the check that already exists and
 raises the stale-handle error that is already written.

 Wraps after 2^32 node creations. At that point a handle held across the wrap
 could collide — and only if the same slot index comes back with the same number
 on it, so the wrap is the precondition rather than the failure. It is roughly
 four billion `scene.add()` calls.

 **Widening it is not the cheap fix it looks like.** A handle is two `int`s at
 the JavaScript boundary and the bulk paths hand a script the raw pair as an
 `Int32Array` — `query.handles`, `cast.handles` — which is documented surface a
 script indexes into. A 53-bit generation would fit a double exactly and would
 break every one of those, so the trade is a documented limit against a
 documented format.
*>
uint next_node_generation @local = 1;

// Scene ids, from the same kind of counter and for `Scene.id`'s reason.
uint next_scene_id @local = 1;

<*
 An empty scene with a root node.

 The root is a plain group at the origin, so `scene.add(...)` with no parent
 lands under it and a whole scene can be moved by moving one node.
*>
fn Scene* Scene.init(&self)
{
	// Heap-backed explicitly. A List left zero-initialised has a null allocator and
	// `list_ensure_capacity` resolves null to `tmem`, so the first push backs it
	// with temp-arena memory that any enclosing `@pool()` frees on the way out.
	self.nodes.init(mem, 64);
	self.free_slots.init(mem, 16);
	self.players.init(mem, 4);
	self.sockets.init(mem, 4);
	self.followers.init(mem, 4);
	self.tracked.init(mem, 4);
	self.morphs.init(mem, 4);
	self.material_anims.init(mem, 4);
	self.palettes.init(mem, 1);
	self.foot_rigs.init(mem, 1);
	self.draws.init(mem, 64);
	self.instances.init(mem, 64);
	self.buckets.init(mem, 16);
	self.nav_fields.init(mem, 4);
	self.mesh_lods.init(mem, 4);

	self.id = next_scene_id++;
	self.look = DEFAULT_LOOK;
	self.cull = true;
	self.occlusion_culling = true;
	self.gpu_culling = true;
	self.opaque_front_to_back = true;
	self.lod_bias = 1.0f;
	self.started = true;
	self.root = self.create_slot(NO_NODE, NO_ASSET, NO_MESH, "root");
	return self;
}

<*
 Everything derived from the node pool is out of date as of now.

 One function so that there is one list. Three things are cached off the
 hierarchy — the world matrices, the bounding box, and the shadow map's static
 half — and they are invalidated by the same events, so a mutation that
 remembered two of the three would be a bug that only shows up in the one it
 forgot. Adding a fourth cache means adding a line here and nowhere else.

 One of the four is not all-or-nothing. The query index can be told *what* moved
 and re-file that subtree instead of re-filing the scene, so `moved` is how a
 caller says "this change is one subtree and nothing else". Everything that is
 not — an add, a removal, a re-parenting, a node joining or leaving the query set
 — leaves it unset and pays for a rebuild.

 `Node.world_box` is deliberately *not* on this list, and it is the exception
 that keeps the list short rather than a fifth entry someone forgot. Clearing it
 here would mean touching every node in the pool on every setter call, which is
 the cost the cache exists to remove; it is invalidated where the thing it is
 derived from actually changes — `update_branch` for the matrix, `create_slot`
 for the mesh — and the box over the *scene* is a union of those, refitted here
 like the other three.

 @param node : `The node that changed, or null for a change that is not about one node — an add, a removal, a re-parenting. Only read to decide whether the static half of the shadow map has to be rebuilt; a null is treated as "it might have been static", which is the conservative answer.`
 @param moved : `The id of that node when the change is a movement of its transform and nothing else. NO_NODE otherwise, which drops the query index rather than re-filing.`
*>
fn void Scene.invalidate(&self, Node* node = null, NodeId moved = NO_NODE)
{
	self.matrices_current = false;
	self.bounds_current = false;
	if (moved.is_set())
	{
		self.query.note_moved(moved);
		self.mark_subtree_dirty(moved);
	}
	else
	{
		self.query.drop();
		self.subtree_bounds_dirty_all = true;
	}
	if (node == null)
	{
		self.static_revision++;
		self.lightmap_dirty_all = true;
		self.lightmap_changes++;
	}
	else if (node.static_caster)
	{
		self.static_changed(node);
	}
}

<*
 Marks `id` and its ancestors as needing a conservative subtree-bounds refresh.
 Stops at the first ancestor already marked dirty.
*>
fn void Scene.mark_subtree_dirty(&self, NodeId id)
{
	Node* first = self.node(id);
	if (first == null) return;
	first.subtree_dirty = true;
	NodeId at = first.parent;
	while (at.is_set())
	{
		Node* n = self.node(at);
		if (n == null || n.subtree_dirty) break;
		n.subtree_dirty = true;
		at = n.parent;
	}
}

<*
 A static caster changed: the cached static shadow map is stale, and so are this
 copy's lightmap tile and whatever it shadows.

 What invalidates a cached shadow map invalidates a cached lightmap. The
 difference is the reach —
 a shadow map is one image and a lightmap is a tile per copy, so the node is
 remembered and `MeshPass.resolve_lightmap` spreads the change to the receivers
 the baked lights could carry it to.
*>
fn void Scene.static_changed(&self, Node* node)
{
	self.static_revision++;
	node.lightmap_dirty = true;
	node.lightmap_seed = true;
	self.lightmap_changes++;
}

<*
 Marks a node's local transform as changed from outside the setters.

 Three callers write `Node.position` and friends directly and then set
 `Node.dirty` — `AnimationPlayer.apply`, `Physics.write_back`, and `setTransform`
 at the JS boundary — because each already has the node resolved and the setters
 would cost a second lookup per channel, per frame, per body. They call this
 instead of writing the flag, so the caches in `invalidate` are not something a
 fourth such caller has to know about.

 `Scene.touch` is the same thing for a script that wrote the fields itself.
*>
fn void Scene.mark_moved(&self, NodeId id)
{
	Node* node = self.node(id);
	if (node == null) return;
	node.dirty = true;
	// The id as well as the pointer, and that is what the handle is for: it is what
	// lets the query index re-file this subtree instead of the scene.
	self.invalidate(node, id);
}

<*
 Points this scene at the asset table its nodes reference.

 This is where `Asset.refs` comes from. Every place a node can start naming an
 asset is `create_slot` and every place it can stop is `kill`, so counting there
 means there is one implementation of the count rather than one per caller —
 which matters because being wrong by one means either a leak or a freed buffer.

 Detached by default and a no-op then. A scene with no asset table is the
 scene-math test configuration: there is no device, nothing is uploaded, and
 there is nothing to count.

 The pointer is into the `MeshPass` that owns both, so a pass must not be copied
 after `init`.
*>
fn void Scene.attach_assets(&self, Assets* assets)
{
	self.assets = assets;
}

<*
 Forgets the player rooted at `id`, if there is one.

 Called from `kill` for every node of a removed subtree, so it has to be cheap
 for the overwhelmingly common case of "this node roots nothing". The shift
 `remove_at` does is over a list with one entry per animated prop in the scene.
*>
fn void Scene.drop_player(&self, NodeId root)
{
	foreach (i, &candidate : self.players)
	{
		if (candidate.root != root) continue;
		candidate.clear_materials(self);
		candidate.free();
		self.players.remove_at(i);
		return;
	}
}

<*
 The animation player for an instantiated subtree, or null.

 Looked up by the subtree's root, which is the handle `instantiate` returned and
 the thing a script has in hand when it calls `play`. A linear scan because the
 list holds one entry per *animated prop in the scene* — a dozen, not a thousand
 — and a map keyed by `NodeId` would cost more to maintain than the scan costs to
 run.
*>
fn AnimationPlayer* Scene.player(&self, NodeId root)
{
	foreach (&candidate : self.players)
	{
		if (candidate.root == root) return candidate;
	}
	return null;
}

<*
 Frees the whole scene, the physics world and the nav bake with it.

 The two of those are the reason this is not just a list of lists: a collider is
 one heap allocation per body and a bake is a voxel grid, and neither is reachable
 from anywhere else once the scene is gone. `scene.dispose()` from a script ends
 here.
*>
fn void Scene.free(&self)
{
	// The asset references first, through the same `kill` every other way out of a
	// scene goes through — `Scene.attach_assets` has why there is only one. Freeing
	// the node list without this drops the count silently, and the file the scene
	// was holding stays resident for the life of the process with nothing naming
	// it: a `scene.dispose()` that frees the graph and not the geometry.
	if (self.started) self.remove(self.root);
	if (self.assets != null)
	{
		foreach (&chain : self.mesh_lods)
		{
			for (uint i = 0; i < chain.count; i++)
			{
				LodEntry* entry = &chain.levels[i];
				if (entry.asset.is_set() && entry.mesh != NO_MESH)
				{
					self.assets.release(entry.asset, entry.mesh);
				}
			}
		}
	}
	self.mesh_lods.free();
	if (self.occlusion != null)
	{
		mem::free(self.occlusion);
		self.occlusion = null;
	}
	self.physics.close();
	self.drop_nav();
	self.nav_fields.free();
	foreach (&node : self.nodes)
	{
		node.children.free();
		if (node.name.len > 0) node.name.free(mem);
	}
	self.nodes.free();
	self.free_slots.free();
	foreach (&player : self.players) player.free();
	self.players.free();
	self.sockets.free();
	self.sockets = { };
	foreach (&follower : self.followers) follower.joint_map.free();
	self.followers.free();
	self.followers = { };
	self.tracked.free();
	self.tracked = { };
	foreach (&entry : self.morphs) entry.weights.free();
	self.morphs.free();
	self.morphs = { };
	self.material_anims.free();
	self.material_anims = { };
	// The matrices before the table, for the morphs' reason: each entry owns a
	// `List` of its own and freeing the table alone would leak one per posed node.
	foreach (&entry : self.palettes) entry.matrices.free();
	self.palettes.free();
	self.palettes = { };
	self.foot_rigs.free();
	self.foot_rigs = { };
	self.draws.free();
	self.instances.free();
	self.buckets.free();
	self.query.free();
	*self = { };
}

// ============================================================================
// The hierarchy
// ============================================================================

<*
 Resolves a handle.

 @return `The node, or null if the id is stale: the slot was freed and possibly reused. Valid only until the next add, which may reallocate the pool.`
*>
fn Node* Scene.node(&self, NodeId id)
{
	if (!id.is_set() || id.index >= self.nodes.len()) return null;
	Node* node = &self.nodes[id.index];
	if (!node.alive || node.generation != id.generation) return null;
	return node;
}

<*
 Adds a group: a node that is traversed and transformed but never drawn.

 @param parent : `NO_NODE for the scene root.`
*>
fn NodeId Scene.add_group(&self, NodeId parent = NO_NODE, String name = "")
{
	return self.attach(parent, NO_ASSET, NO_MESH, name);
}

<*
 Adds a mesh: an asset reference plus a transform, which is the whole of what an
 instance is.

 @param asset : `A handle from Assets.load, primitive or convex.`
 @param mesh : `Index into that asset's meshes.`
*>
fn NodeId Scene.add_mesh(&self, AssetId asset, uint mesh, NodeId parent = NO_NODE, String name = "")
{
	return self.attach(parent, asset, mesh, name);
}

<*
 Places an asset's node hierarchy under `parent`, transforms and all.

 This is Three.js's `gltf.scene`. Without it the loader flattens the file and
 drops every mesh at the origin, so a file that bakes its transforms into the
 vertices renders correctly and one that positions its pieces by node does not —
 a distinction nothing in the API could express, so nothing in the suite could
 catch.

 What a glTF node becomes is `Assets.flatten`'s decision, not this function's.
 JavaScript's `asset.instantiate()` reads the same walk and builds `Object3D`s
 from it, and the two producing different trees for one file would be a bug
 nobody would think to look for.

 The references take care of themselves: every drawing node goes through
 `create_slot`, which retains the asset. So a prop instantiated twice is two
 subtrees over one upload, and dropping one subtree releases exactly its own
 references. Nothing here counts anything.

 @return `The group everything was placed under, or NO_NODE if the handle names no asset.`
*>
fn NodeId Scene.instantiate(
	&self,
	AssetId asset,
	NodeId parent = NO_NODE,
	String name = "",
	bool skeleton = false,
	bool compute_skin = false,
	bool physics = false
)
{
	if (self.assets == null) return NO_NODE;
	Asset* loaded = self.assets.slot(asset);
	if (loaded == null) return NO_NODE;

	NodeId group = self.add_group(parent, name.len > 0 ? name : basename(loaded.path));

	List{PlacedNode} placed;
	placed.init(mem, 16);
	defer placed.free();
	self.assets.flatten(asset, &placed, skeleton, physics);

	// Parents precede their children in the walk, so `created` always has the entry
	// a child needs by the time the child is reached. One pass, no fixups.
	List{NodeId} created;
	created.init(mem, placed.len() + 1);
	defer created.free();

	foreach (&entry : placed)
	{
		AssetId owner_asset = entry.asset.is_set() ? entry.asset : asset;
		NodeId into = entry.parent < 0 ? group : created[entry.parent];
		NodeId id   = entry.mesh < 0 ? self.add_group(into, entry.name)
			: self.add_mesh(owner_asset, (uint)entry.mesh, into, entry.name);

		Node* node = self.node(id);
		node.position = entry.position;
		node.rotation = entry.rotation;
		node.scale = entry.scale;
		// White unless the file instanced this copy and gave it a `_COLOR_0`.
		// Written unconditionally rather than only when it differs: `add_mesh`
		// already left it white, so the branch would save an assignment and cost a
		// comparison.
		node.color = entry.color;
		// What the file said collides, or the default when it was not asked.
		// Written rather than routed through `set_collides`, which would drop the
		// query index once per node of the level.
		node.collides = entry.collides;
		node.collision_only = entry.collision_only;
		if (entry.file_body >= 0)
		{
			node.file_body_asset = owner_asset;
			node.file_body = entry.file_body;
		}
		// The rest pose, which is a baked frame like any other — so this node draws
		// correctly before anything is played and needs no branch to.
		self.set_skin(id, entry.skin);
		// Routed per character, and it splits this copy off into a draw call of its
		// own — `Node.preskinned` has the argument.
		node.preskinned = compute_skin && entry.skin >= 0;
		node.dirty = true;

		created.push(id);
	}

	// A character whose skeleton was materialised is posed *from* that skeleton —
	// which is what makes the flag worth having, and what it costs. See
	// `AnimationPlayer.live_skin`.
	self.start_player(asset, group, placed.array_view(), created.array_view(), skeleton);
	return group;
}

<*
 Tells a node which skin poses it, and points it at that skin's rest pose.

 The one place `Node.skin` and `Node.pose` are set together, because they are one
 fact: a node with a skin and no offset reads matrix zero of whatever buffer it
 finds, and a node with an offset and no skin is culled against the wrong box.
 Two callers set them — `instantiate` here and `bindSkin` from JavaScript — and
 both go through this rather than writing the fields.

 `-1` clears both, which is what a node that is not a character wants and what a
 recycled slot is reset to.

 The rest offset is only known once the poses are baked, and the bake happens at
 upload — which has already run by the time a node exists, because creating a
 drawing node retains the asset and retaining is what uploads. A skin that failed
 to bake leaves the offset at zero, and zero of a buffer that is not there reads
 as no skin at all.
*>
fn void Scene.set_skin(&self, NodeId id, int skin)
{
	Node* node = self.node(id);
	if (node == null) return;

	self.detach_follower(id);
	node = self.node(id);
	node.skin = -1;
	node.pose_asset = NO_ASSET;
	node.pose = 0;
	node.pose_next = 0;
	node.pose_t = 0;
	self.mark_subtree_dirty(id);
	// A character cannot be a static caster — `set_static_caster` refuses one, and
	// this is the other door: a node may be given a skin *after* it was marked
	// static, and a pose offset moving is a silhouette moving with no transform to
	// notice it.
	if (node.static_caster)
	{
		node.static_caster = false;
		self.static_nodes--;
		self.static_changed(node);
		node.lightmap = { 0, 0, 0, 0 };
	}
	if (skin < 0 || self.assets == null) return;

	Asset* owner = self.assets.slot(node.asset);
	if (owner == null || skin >= owner.skins.len()) return;

	node.skin = skin;
	node.pose = owner.skins[skin].rest_offset;
}

<*
 Every skinned node in a subtree, for the player that will pose them.

 Recursive over a freshly instantiated character, which is two nodes deep in the
 pruned case and a rig deep in the other — the same depth argument
 `Assets.flatten_node` makes.
*>
fn void Scene.collect_skinned(&self, NodeId id, List{SkinnedTarget}* out)
{
	Node* node = self.node(id);
	if (node == null) return;

	if (node.skin >= 0) out.push({ .node = id, .skin = (uint)node.skin });

	// By index: `out.push` cannot move the node pool, but the recursion re-reads
	// `self.node`, and holding a `Node*` across it is the habit worth not having.
	sz children = node.children.len();
	for (sz i = 0; i < children; i++)
	{
		self.collect_skinned(self.node(id).children[i], out);
	}
}

<*
 Collect every mesh node in a subtree whose asset primitive names a glTF
 material, for `KHR_animation_pointer` material channels.
*>
fn void Scene.collect_material_targets(&self, NodeId id, AssetId asset, Asset* owner, List{MaterialTarget}* out)
{
	Node* node = self.node(id);
	if (node == null) return;

	if (node.asset == asset && node.mesh != NO_MESH && node.mesh < owner.meshes.len())
	{
		int mat_index = owner.meshes[node.mesh].gltf_material;
		if (mat_index >= 0)
		{
			out.push({ .node = id, .gltf_material = (uint)mat_index });
		}
	}

	sz children = node.children.len();
	for (sz i = 0; i < children; i++)
	{
		self.collect_material_targets(self.node(id).children[i], asset, owner, out);
	}
}

<*
 Gives a freshly instantiated subtree its animation player, if the asset has
 anything to play.

 The map from glTF node index to `NodeId` can only be built here: `flatten`
 carries the glTF index on each entry and this walk is the only thing that knows
 what each entry became. Nothing else has both halves, which is why this is not a
 method on `Assets`.

 A player is created even though nothing is playing. The alternative is building
 the map on the first `play`, which would mean walking the tree a second time —
 and `play` is called from an animation callback, where a hidden tree walk shows
 up as a stutter the first time a character moves.

 Nothing happens for an asset with no clips, so a scene of ten thousand crates
 holds no players at all.
*>
fn void Scene.start_player(
	&self,
	AssetId asset,
	NodeId root,
	PlacedNode[] placed,
	NodeId[] created,
	bool live_skin = false
)
{
	List{uint} sources;
	List{NodeId} nodes;
	sources.init(mem, placed.len);
	nodes.init(mem, placed.len);
	defer sources.free();
	defer nodes.free();

	foreach (i, &entry : placed)
	{
		if (entry.gltf_node < 0) continue;
		sources.push((uint)entry.gltf_node);
		nodes.push(created[i]);
	}

	self.bind_player(asset, root, sources.array_view(), nodes.array_view(), live_skin);
}

<*
 Gives a subtree an animation player from a map somebody else built.

 Two callers, arriving from opposite directions. `start_player` above has just
 walked `Assets.flatten` and knows which entry became which node.
 `asset.instantiate()` in JavaScript built the same tree as `Object3D`s and let
 the ordinary `add` path materialize them — so the host never saw the walk, and
 JavaScript is the only thing that knows the correspondence. Both end up here,
 which is why this takes the map as two plain arrays.

 Replaces an existing player on the same root rather than adding a second: two
 players over one subtree would both write to the same nodes every frame, and
 which one won would depend on list order.

 @param gltf_nodes : `The glTF node index each node came from, one per entry and the same length as the node array.`
*>
fn bool Scene.bind_player(&self, AssetId asset, NodeId root, uint[] gltf_nodes, NodeId[] nodes, bool live_skin = false)
{
	if (self.assets == null) return false;
	Asset* loaded = self.assets.slot(asset);
	// Skins count as something to play. A rigged character with no clips still
	// needs a player, because a player is what holds the map from the file's joint
	// nodes to this instance's — which is what the live palette is computed
	// through. Without this a `skeleton: true` character with no animation would
	// have bones a script could move and nothing that read them.
	if (loaded == null || (loaded.clips.len() == 0 && loaded.skins.len() == 0)) return false;

	self.drop_player(root);

	AnimationPlayer player = {
		.root = root,
		.asset = asset,
		.live_skin = live_skin && loaded.skins.len() > 0,
	};
	player.targets.init(mem, loaded.nodes.len());
	for (sz i = 0; i < loaded.nodes.len(); i++) player.targets.push(NO_NODE);

	foreach (i, source : gltf_nodes)
	{
		if (i >= nodes.len) break;
		if (source >= player.targets.len()) continue;
		player.targets[source] = nodes[i];
	}

	// The skinned meshes, found once here rather than searched for per frame.
	// 
	// A walk of the subtree rather than of `nodes`, because `nodes` is the channel
	// map and only covers entries that came from a glTF node. A mesh with several
	// primitives becomes one child per primitive with no glTF node of its own —
	// `PlacedNode.gltf_node` is -1 for exactly those — and every one of them is
	// skinned. Scanning the map would pose the first primitive of a character and
	// leave the rest in their bind pose.
	player.skinned.init(mem, 1);
	self.collect_skinned(root, &player.skinned);
	player.material_targets.init(mem, 2);
	self.collect_material_targets(root, asset, loaded, &player.material_targets);

	self.players.push(player);
	return true;
}

<*
 Starts a clip on an instantiated subtree.

 The clip's curves are read here rather than at load — `Assets.ensure_clip`, and
 the rule one level up: a file describes itself cheaply and pays when it is used.
 A character with eleven clips reads the one that plays.

 The instance is posed immediately, before any frame is stepped, so a prop placed
 and played in the same breath looks like its first frame rather than like its
 rest pose for one frame.

 @param speed : `A multiplier on time. Negative plays backwards, and a non-looping clip run backwards stops at its start.`
 @param time : `Seconds into the clip to start at, measured from its own start. What a crowd needs: a hundred characters playing one walk cycle at a hundred phases is a hundred different values of this and one baked clip.`
 @param fade : `Seconds to crossfade out of whatever is posing the character, playing or held. Zero is the snap, and asking for one when the clip named is already the clip playing only takes its speed and loop — which is what makes calling this every frame from a state machine safe.`
 @param sync : `Where to start in cycles of the clip being left rather than in seconds: the incoming clip starts at the outgoing one's phase plus this, in [0, 1). Negative is no sync, and so is there being nothing to sync from. Overrides time.`
 @return `False if the subtree has no player or the asset has no clip by that name, which is a question rather than an error — mesh.animations is where the list lives.`
*>
fn bool Scene.play(
	&self,
	NodeId root,
	String clip,
	bool loop = true,
	float speed = 1.0f,
	float time = 0,
	float fade = 0,
	float sync = -1
)
{
	if (self.assets == null) return false;
	AnimationPlayer* player = self.player(root);
	if (player == null) return false;

	Asset* loaded = self.assets.slot(player.asset);
	if (loaded == null) return false;

	int found = loaded.find_clip(clip);
	if (found < 0) return false;

	self.assets.ensure_clip(player.asset, (uint)found);

	AnimationClip* incoming = &self.assets.slot(player.asset).clips[found];

	// **Asking to fade into the clip already playing does not restart it.** The
	// call a locomotion state machine makes is `play(state.clip, { fade, speed })`
	// every time it runs, and restarting the fade on every one of those would hold
	// the character at the start of a fade forever. The speed and the loop flag
	// are taken, though, because a walk whose rate follows the ground speed is the
	// same walk asked for every frame at a slightly different rate — and the clip
	// is raised again if it was on its way out, which is a walk, run, walk inside
	// one fade turning round from the mix it had reached rather than popping.
	// Restarting a clip outright is still `play` without a fade.
	if (fade > 0)
	{
		int running = player.playing_layer(found);
		if (running >= 0)
		{
			AnimationLayer* layer = &player.layers[running];
			layer.speed = speed;
			layer.loop = loop;
			player.raise((uint)running, fade);
			return true;
		}
	}

	// Where the clip starts: `time`, or — for `sync` — the phase of the clip the
	// character is heading for now (`AnimationPlayer.dominant`), so a walk faded
	// into a run lands the run on the same step rather than on its own first frame.
	float start = incoming.start + time;
	int top = player.dominant();
	if (sync >= 0 && top >= 0)
	{
		AnimationLayer* now = &player.layers[top];
		if (now.clip >= 0 && now.clip < loaded.clips.len())
		{
			AnimationClip* current = &loaded.clips[now.clip];
			if (current.duration > 0 && incoming.duration > 0)
			{
				double phase = (double)(now.time - current.start) / current.duration + sync;
				phase -= math::floor(phase);
				start = incoming.start + (float)(phase * incoming.duration);
			}
		}
	}
	// A phase past the end wraps rather than being refused, so a crowd can be
	// spread with `i / count * duration` and not have to know the duration.
	if (loop) start = (float)clip_loop_time(incoming, start);

	// **A fade joins the stack; a snap replaces it.** Whatever is posing the
	// character — playing, held at the end of a one-shot, or `stop()`ped — is what
	// the fade leaves, frozen if it was frozen. Only a character that has never
	// played has nothing to fade from, and fading up out of a rest pose is a pop
	// with extra steps, so that fade is a snap.
	if (fade > 0 && player.layer_count > 0)
	{
		uint at = player.add_layer(found);
		AnimationLayer* layer = &player.layers[at];
		layer.time = start;
		layer.speed = speed;
		layer.loop = loop;
		player.raise(at, fade);
	}
	else
	{
		// The clips it replaces let go of their nodes, so one they drove and this
		// one does not is not left in their last pose.
		player.reset_layers(self, loaded);
		player.layer_count = 1;
		player.phased = false;
		player.layers[0] = {
			.clip = found, .time = start, .speed = speed, .loop = loop, .playing = true,
			.weight = 1.0f, .target = 1.0f, .offset = -1,
		};
	}

	// Posed at the frame it asked for rather than sitting in its bind pose until
	// something steps the clock — nodes and skin both, which is what `repose` is.
	player.repose(self, loaded);
	// And anything hanging off a bone with it: a sword attached to a character
	// that is then played should be in the played hand, not in the rest hand.
	self.update_sockets();
	self.update_followers();
	return true;
}

<*
 Holds several clips at once, at the weights asked for.

 `play` raises one clip to the whole of the picture; this sets the target of each
 clip named and lowers every other, over `fade` seconds — a walk and a run mixed by
 how fast the character is going, an aim layered at a third over an idle. Called
 every frame with weights that change a little each time, which is what it is for:
 a clip already on the stack is never restarted, only re-aimed.

 `offsets` locks a clip to the shared cycle, that many cycles on (`sync`), so two
 loops of different lengths keep their feet together; negative leaves it on its
 own clock. Weights summing past one are normalised; summing to less leaves the
 rest pose showing through the remainder.

 @param fade : `Seconds for the weights to arrive. Zero is the next frame.`
 @param speed : `The rate every named clip plays at.`
 @return `False if the subtree has no player or any name is not one of its clips — and then nothing changed.`
*>
fn bool Scene.blend(&self, NodeId root, String[] clips, float[] weights, float fade = 0, float[] offsets = {}, float speed = 1.0f)
{
	if (self.assets == null) return false;
	AnimationPlayer* player = self.player(root);
	if (player == null) return false;
	Asset* loaded = self.assets.slot(player.asset);
	if (loaded == null || clips.len != weights.len || clips.len > ANIMATION_LAYERS) return false;

	int[ANIMATION_LAYERS] found;
	foreach (k, name : clips)
	{
		found[k] = loaded.find_clip(name);
		if (found[k] < 0) return false;
	}
	foreach (k, index : found[:clips.len]) self.assets.ensure_clip(player.asset, (uint)index);
	loaded = self.assets.slot(player.asset);

	// Everything not named leaves.
	for (uint i = 0; i < player.layer_count; i++)
	{
		AnimationLayer* layer = &player.layers[i];
		bool named = false;
		foreach (index : found[:clips.len]) named = named || (layer.clip == index && layer.playing);
		if (named) continue;
		player.let_go(layer, fade);
	}

	bool locking = !player.phased;
	foreach (k, index : found[:clips.len])
	{
		int at = player.playing_layer(index);
		float offset = k < offsets.len ? offsets[k] : -1.0f;
		// A clip held at nothing that is not already on the stack has nothing to
		// show and no weight to lose. Adding it would put a layer on for a frame
		// and drop it again, every frame a walk is blended with a run it is not
		// running — and two layers compose the pose on the CPU where one reads the
		// table. It joins, phase-locked, the frame its weight is more than nothing.
		if (at < 0 && weights[k] <= 0) continue;
		if (at < 0)
		{
			at = (int)player.add_layer(index);
			AnimationClip* clip = &loaded.clips[index];
			AnimationLayer* fresh = &player.layers[at];
			fresh.time = clip.start;
			if (offset >= 0 && player.phased && clip.duration > 0)
			{
				double cycle = player.phase + offset;
				cycle -= math::floor(cycle);
				fresh.time = clip.start + (float)(cycle * clip.duration);
			}
		}
		AnimationLayer* layer = &player.layers[at];
		float target = weights[k] > 0 ? weights[k] : 0;
		if (target <= 0)
		{
			player.let_go(layer, fade);
		}
		else
		{
			layer.target = target;
			float distance = target > layer.weight ? target - layer.weight : layer.weight - target;
			layer.rate = fade > 0 ? distance / fade : 0;
		}
		layer.speed = speed;
		layer.loop = true;
		layer.offset = offset;
	}

	// A lock that starts now starts from where the heaviest locked clip already is,
	// so taking up the lock does not jump its stride.
	if (locking)
	{
		int anchor = -1;
		for (uint i = 0; i < player.layer_count; i++)
		{
			AnimationLayer* layer = &player.layers[i];
			if (layer.offset < 0) continue;
			if (anchor < 0 || layer.weight > player.layers[anchor].weight) anchor = (int)i;
		}
		if (anchor >= 0)
		{
			AnimationLayer* layer = &player.layers[anchor];
			AnimationClip* clip = &loaded.clips[layer.clip];
			double cycle = clip.duration > 0 ? (double)(layer.time - clip.start) / clip.duration - layer.offset : 0;
			player.phase = cycle - math::floor(cycle);
			player.phased = true;
		}
	}

	player.place_locked(loaded);
	if (fade <= 0) player.step_weights(0);
	player.repose(self, loaded);
	self.update_sockets();
	self.update_followers();
	return true;
}

<*
 Stops a clip where it is.

 Deliberately not a rewind: a character that stops mid-stride and snaps to its
 rest pose is the thing `stop()` is usually reached for to *prevent*. Playing
 something else is how you leave the pose.
*>
fn bool Scene.stop(&self, NodeId root)
{
	AnimationPlayer* player = self.player(root);
	if (player == null) return false;
	// Every clock and every weight where it is: a stopped player steps nothing, and
	// a fade frozen half way stays half way until something is played.
	for (uint i = 0; i < player.layer_count; i++)
	{
		AnimationLayer* layer = &player.layers[i];
		layer.playing = false;
		layer.target = layer.weight;
		layer.rate = 0;
	}
	return true;
}

<*
 Advances every playing clip by `dt` seconds.

 Runs in the host frame *before* the animation callback, so a callback can read
 where a character got to, and so animation runs with no `setAnimationLoop`
 registered at all.

 @return `Whether anything is still playing, which the sleep condition in main.c3 has to know or the window sleeps in the middle of a walk cycle.`
*>
fn bool Scene.step_animations(&self, float dt)
{
	if (self.assets == null) return false;

	bool playing = false;
	foreach (&player : self.players)
	{
		player.advance(self, self.assets, dt);
		if (player.active()) playing = true;
	}
	// After the players, because a socket reads the pose they have just written.
	self.update_sockets();
	self.update_followers();
	return playing;
}

<*
 Whether any clip is playing, without stepping anything.

 The same question `step_animations` answers, asked by a frame that has not
 stepped yet — the sleep condition is evaluated after the step, but a caller
 deciding whether to *start* a frame needs it before.
*>
fn bool Scene.is_animating(&self)
{
	foreach (&player : self.players)
	{
		if (player.active()) return true;
	}
	return false;
}

<*
 The file name out of a path, for naming the group an instantiation lands in.

 A group called `props/crate.glb` is not wrong, only unreadable in a hierarchy
 dump; `crate.glb` is what a `console.log` of a scene wants to show.
*>
fn String basename(String path) @local
{
	usz start = 0;
	foreach (i, c : path)
	{
		if (c == '/' || c == '\\') start = (usz)i + 1;
	}
	return path[start..];
}

fn NodeId Scene.attach(&self, NodeId parent, AssetId asset, uint mesh, String name)
{
	if (!self.started) self.init();

	NodeId use_parent = parent.is_set() ? parent : self.root;
	if (self.node(use_parent) == null) use_parent = self.root;

	NodeId id = self.create_slot(use_parent, asset, mesh, name);
	if (use_parent.is_set())
	{
		// Re-resolved *after* create_slot, which may have grown the pool and
		// invalidated every Node* taken before it.
		Node* parent_node = self.node(use_parent);
		if (parent_node != null) parent_node.children.push(id);
	}
	return id;
}

fn NodeId Scene.create_slot(&self, NodeId parent, AssetId asset, uint mesh, String name)
{
	uint index;
	if (self.free_slots.len() > 0)
	{
		index = self.free_slots.pop()!!;
	}
	else
	{
		index = (uint)self.nodes.len();
		Node fresh;
		fresh.children.init(mem, 4);
		self.nodes.push(fresh);
	}

	Node* node = &self.nodes[index];

	// Zero the whole slot while reusing its `children` list storage so newly
	// added fields (like `had_world`/`prev_world`) can never stay stale on recycle.
	uint generation = next_node_generation++;
	List{NodeId} children = node.children;
	children.clear();
	*node = {
		.name            = name.len > 0 ? name.copy(mem) : "",
		.rotation        = NO_ROTATION,
		.scale           = { 1, 1, 1 },
		.parent          = parent,
		.children        = children,
		.world           = matrix::IDENTITY4{float},
		.normal          = matrix::IDENTITY4{float},
		.asset           = asset,
		.mesh            = mesh,
		.material        = DEFAULT_MATERIAL,
		.color           = { 1, 1, 1, 1 },
		.skin            = -1,
		.pose_asset      = NO_ASSET,
		.file_body_asset = NO_ASSET,
		.file_body       = -1,
		.visible         = true,
		.world_visible   = true,
		.collides        = true,
		.blocks          = true,
		.dirty           = true,
		.subtree_dirty   = true,
		.generation      = generation,
		.alive           = true,
	};

	// One of the two halves of `Asset.refs` — see `attach_assets`. Counted after
	// the slot is fully written, so a table that somehow reads back into the scene
	// sees a consistent node.
	if (self.assets != null && asset.is_set()) self.assets.retain(asset, mesh);

	// A fresh slot is dynamic — `static_caster` was reset a few lines up — so the
	// static map does not have to be rebuilt for it. It is invalidated here all the
	// same, because a node that is *about* to be marked static arrives through this
	// door and `set_static_caster` bumps the revision itself.
	self.invalidate(node);

	return { .index = index, .generation = generation };
}

<*
 Removes a node and everything under it.

 Removing the root empties the scene but keeps the root itself, so a `Scene` is
 never left without somewhere to add to.
*>
fn void Scene.remove(&self, NodeId id)
{
	Node* node = self.node(id);
	if (node == null) return;

	if (id == self.root)
	{
		for (sz i = 0; i < node.children.len(); i++)
		{
			self.kill(self.nodes[id.index].children[i]);
		}
		self.nodes[id.index].children.clear();
		return;
	}

	NodeId parent     = node.parent;
	Node* parent_node = self.node(parent);
	if (parent_node != null)
	{
		foreach (i, sibling : parent_node.children)
		{
			if (sibling == id)
			{
				parent_node.children.remove_at(i);
				break;
			}
		}
	}
	self.kill(id);
}

fn void Scene.kill(&self, NodeId id)
{
	Node* node = self.node(id);
	if (node == null) return;

	for (sz i = 0; i < self.nodes[id.index].children.len(); i++)
	{
		self.kill(self.nodes[id.index].children[i]);
	}

	node = self.node(id);
	if (node == null) return;

	// The other half of `Asset.refs`. Every path out of the scene ends here —
	// `remove`, `Scene.remove(root)` for `new three.Scene()`, and the recursion
	// above for a whole subtree — so there is nowhere else a reference can be
	// dropped from.
	if (self.assets != null && node.asset.is_set()) self.assets.release(node.asset, node.mesh);

	// An instantiated subtree's player goes with the subtree's root. Guarded on the
	// list being non-empty rather than searched unconditionally, because `kill`
	// runs once per node of every removal and almost no scene has players at all.
	if (self.players.len() > 0) self.drop_player(id);

	// Release any spatial cull volume anchored on this node.
	if (node.own_cull_volume != 0)
	{
		uint slot = (uint)node.own_cull_volume - 1;
		if (slot < MAX_CULL_VOLUMES && self.cull_volumes[slot].shape != NONE)
		{
			self.cull_volumes[slot] = { };
			if (self.cull_volume_count > 0) self.cull_volume_count--;
		}
		node.own_cull_volume = 0;
		node.cull_volume = 0;
	}
	if (node.occluder_kind != NONE)
	{
		if (self.occluder_count > 0) self.occluder_count--;
		node.occluder_kind = NONE;
	}

	if (node.name.len > 0) node.name.free(mem);
	node.name = "";
	node.children.clear();
	node.alive = false;
	// Before the flag is cleared, so a static caster's removal is seen as one.
	self.invalidate(node);
	if (node.static_caster)
	{
		self.static_nodes--;
		// The tile dies with the node and there is nobody left to spread the change
		// from, so the whole atlas is what is asked about.
		self.lightmap_dirty_all = true;
		self.lightmap_changes++;
	}
	node.static_caster = false;
	node.lightmap = { 0, 0, 0, 0 };
	node.lightmap_dirty = false;
	node.lightmap_seed = false;

	// `alive` is what makes every outstanding id to this slot stale from here, and
	// the fresh number `create_slot` draws is what keeps it stale once the slot is
	// reused. Nothing to bump.
	self.free_slots.push(id.index);
}

<*
 Re-parents, keeping the node's *local* transform.

 Three.js's `add` does the same and it is worth being explicit about: the object
 does not stay where it was on screen, it stays where it was relative to its new
 parent. Preserving world position is a different operation and does not exist
 yet.
*>
fn void Scene.set_parent(&self, NodeId id, NodeId parent)
{
	if (id == self.root) return;
	Node* node = self.node(id);
	if (node == null) return;

	NodeId target = parent.is_set() ? parent : self.root;
	if (self.node(target) == null) return;
	if (target == id) return;

	// A cycle would make `update_branch` recur until the stack runs out, and the
	// stack running out is a much worse error message than nothing happening.
	NodeId walk = target;
	while (walk.is_set())
	{
		if (walk == id) return;
		Node* step = self.node(walk);
		if (step == null) break;
		walk = step.parent;
	}

	Node* old_parent = self.node(node.parent);
	if (old_parent != null)
	{
		foreach (i, sibling : old_parent.children)
		{
			if (sibling == id)
			{
				old_parent.children.remove_at(i);
				break;
			}
		}
	}

	node = self.node(id);
	node.parent = target;
	node.dirty = true;
	self.node(target).children.push(id);
	// Null rather than `node`: a re-parenting moves the whole subtree, and a
	// dynamic node can carry static children.
	self.invalidate();
}

// The transform setters. Each marks the node dirty; `update_world_matrices`
// carries that down to every descendant. Mutating `Scene.node(id).position`
// directly is legal and faster in a loop, but then `touch` is not optional.
fn void Scene.set_position(&self, NodeId id, Vec3 position)
{
	Node* node = self.node(id);
	if (node == null) return;
	node.position = position;
	self.mark_moved(id);
}

<*
 Euler angles in, quaternion stored. `node.c3`'s header has the why; the order is
 XYZ, Three.js's default.
*>
fn void Scene.set_rotation(&self, NodeId id, Vec3 rotation)
{
	Node* node = self.node(id);
	if (node == null) return;
	node.rotation = quat_from_euler(rotation);
	self.mark_moved(id);
}

<*
 A rotation that did not come from Euler angles: a glTF node's TRS, or a sampled
 animation channel.

 Normalized on the way in rather than trusted. A file may store a quaternion that
 has drifted, and `to_matrix` normalizes anyway — doing it here means the node's
 own value is the one everything else reads back, instead of a nearly-unit
 quaternion that produces a correct matrix and a wrong slerp.
*>
fn void Scene.set_quaternion(&self, NodeId id, Quaternionf rotation)
{
	Node* node = self.node(id);
	if (node == null) return;
	node.rotation = rotation.normalize();
	self.mark_moved(id);
}

fn void Scene.set_scale(&self, NodeId id, Vec3 scale)
{
	Node* node = self.node(id);
	if (node == null) return;
	node.scale = scale;
	self.mark_moved(id);
}

<*
 Hides or shows this node, and everything under it.

 This does not dirty the node and does not touch the query index. `query_node`
 tests `world_visible` when it *answers*, which is what makes toggling visibility
 free — routing this through `mark_moved` instead throws the index away on every
 call, measured on eleven characters hiding themselves around each sweep at
 32.7 ms a fixed step against 5.9 ms.

 The reason that looks necessary is that `world_visible` is resolved in the
 world-matrix walk, so the only obvious way to propagate a change is to make the
 walk run. `propagate_visible` does that one job directly instead. Nothing else
 about the node changed: the transform is where it was, so the matrices, the
 bounds and every entry's box are all still correct.

 What does still have to be said is the shadow map's static half, and only when
 the subtree actually contains a static caster — a hidden wall casts no shadow,
 and that image is cached until something bumps the revision.
*>
fn void Scene.set_visible(&self, NodeId id, bool visible)
{
	Node* node = self.node(id);
	if (node == null || node.visible == visible) return;
	node.visible = visible;

	// The parent's *resolved* visibility, so hiding a node under a hidden group is
	// the no-op it should be. A missing parent is the root's case.
	Node* parent = self.node(node.parent);
	self.propagate_visible(id, parent == null || parent.world_visible);
	self.mark_subtree_dirty(id);
}

<*
 Carries a resolved visibility down a subtree.

 The half of `update_branch` that is about visibility, on its own, so a change to
 `visible` costs the subtree rather than the world-matrix walk and the caches
 hanging off it. Written unconditionally rather than stopping where the value
 already agrees: the walk is a bool store per node — hiding a whole four-hundred-
 node scene is cheaper than one query-index rebuild — and an early exit would
 have to reason about the one node whose `world_visible` is seeded optimistically
 by `create_slot`.

 Recursive and reading children through `self.nodes` for `update_branch`'s
 reasons; nothing may add or remove a node during it.
*>
fn void Scene.propagate_visible(&self, NodeId id, bool parent_visible)
{
	Node* node = self.node(id);
	if (node == null) return;

	bool now = parent_visible && node.visible;
	if (node.world_visible != now)
	{
		if (node.static_caster) self.static_changed(node);
		node.subtree_dirty = true;
	}
	node.world_visible = now;

	sz count = node.children.len();
	for (sz i = 0; i < count; i++) self.propagate_visible(self.nodes[id.index].children[i], now);
}

<*
 Whether this node is swept against, and by every spatial query with it.

 `Node.collides` has the argument. Off means the mesh is drawn and is not in the
 query index at all, so it costs a sweep nothing rather than being rejected by
 one — the difference between a pickup and a hundred grass tufts.

 The whole index is dropped, because this decides membership rather than an
 answer. That is the cost of the flag and the reason it is an authoring property:
 a script toggling it per frame is asking for the rebuild `set_visible` above no
 longer pays.
*>
fn void Scene.set_collides(&self, NodeId id, bool collides)
{
	Node* node = self.node(id);
	if (node == null || node.collides == collides) return;
	node.collides = collides;
	self.query.drop();
}

<*
 Whether this node stands in a mover's way — gathered by sweeps, the nav bake
 and nav path shortening.

 `Node.blocks` has the argument. The index is untouched, unlike `set_collides`:
 a non-blocking node is still raycast and picked, and the flag is read where
 triangles are gathered, so toggling it costs nothing.
*>
fn void Scene.set_blocks(&self, NodeId id, bool blocks)
{
	Node* node = self.node(id);
	if (node == null) return;
	node.blocks = blocks;
}

<*
 Whether this node is only ever swept against — in every query and in no draw.

 `Node.collision_only` has the argument. The index is untouched, unlike
 `set_collides`: this decides what the *draw list* does with the node, and that
 is rebuilt from scratch every frame.
*>
fn void Scene.set_collision_only(&self, NodeId id, bool only)
{
	Node* node = self.node(id);
	if (node == null || node.collision_only == only) return;
	node.collision_only = only;
	self.mark_subtree_dirty(id);
}

<*
 Records which of a file's bodies this node carries, for `scene.export` to write
 back. See `Node.file_body`.

 @param asset : "The asset the body is in"
 @param body : "Index into that asset's bodies, or -1 for none"
*>
fn void Scene.set_file_body(&self, NodeId id, AssetId asset, int body)
{
	Node* node = self.node(id);
	if (node == null) return;
	node.file_body_asset = body < 0 ? NO_ASSET : asset;
	node.file_body = body < 0 ? -1 : body;
}

<*
 Draws this node with a different material.

 No `dirty` flag, unlike `set_visible` and the transform setters. Those three
 feed the world-matrix walk, which caches its result; the material feeds the
 bucket key, and `build_draw_list` throws the whole draw list away and rebuilds
 it from scratch every frame.

 The index is not validated here — `Scene` has no view of `MeshPass.materials`,
 and reaching for one would put the render pass inside the scene graph. The JS
 verb validates before it calls, and `MeshPass.record` skips a bucket whose
 material does not resolve.
*>
fn void Scene.set_material(&self, NodeId id, uint material)
{
	Node* node = self.node(id);
	if (node == null) return;
	if (node.material != material)
	{
		node.material = material;
		self.mark_subtree_dirty(id);
	}
	// Not `mark_moved`: nothing about the node's transform changed and the world
	// box is where it was. What *can* change is whether this copy casts at all —
	// `MeshPass.casts_shadow` reads the material's blend mode — so a static caster
	// changing material is a static map to rebuild.
	if (node.static_caster) self.static_changed(node);
}

<*
 Puts this node in the half of the shadow map that is drawn once and kept.

 In a village the sun does not move and the buildings do not move, and the shadow
 pass would otherwise rasterise every one of them into an image identical to the
 previous frame's. This is the per-node bool that partitions the casters, and it
 comes with the promise that it does not split a draw bucket — the flag orders
 copies *within* a bucket rather than keying one, so a wall marked static and its
 neighbour that is not are still one `vkCmdDrawIndexed` in the colour pass.

 What it costs to be wrong: a node marked static that then moves leaves its old
 silhouette baked into the cached map until something else invalidates it. Moving
 one through the setters here is safe — they bump the revision — so the failure
 needs a transform written by hand with no `touch`, which is the same failure
 that already draws the node in the wrong place.

 Refused on anything with a skin. A skinned node's silhouette is not its
 transform: it is `Node.pose`, an offset into a palette that
 `AnimationPlayer.key_pose` rewrites without touching a transform at all, and a
 compute-routed copy's vertices live in a buffer the dispatch refills every
 frame. Neither is something the setters here can see move, so "it does not move"
 cannot be made true of a character.

 @return `Whether the node is static now. False for a handle that names nothing and for a skinned node, which is a refusal rather than an error — see above.`
*>
fn bool Scene.set_static_caster(&self, NodeId id, bool value)
{
	Node* node = self.node(id);
	if (node == null) return false;
	bool wanted = value && node.skin < 0 && !node.preskinned;
	if (node.static_caster == wanted) return wanted;
	// Bumped whichever way it went: a node joining the static set has to be drawn
	// into the map, and one leaving it has to be taken out.
	node.static_caster = wanted;
	if (wanted)
	{
		self.static_nodes++;
	}
	else
	{
		self.static_nodes--;
	}
	self.static_changed(node);
	// A node that has stopped being static has stopped being a receiver: it is
	// about to move, and a tile it kept reading would be last position's light.
	if (!wanted) node.lightmap = { 0, 0, 0, 0 };
	return wanted;
}

<*
 Tints one copy, without costing a draw call.

 Neither this nor `set_variant` marks the node dirty: `dirty` drives the
 world-matrix walk, and these two are copied into the instance record on every
 `build_draw_list` regardless. Marking it would be a wasted subtree traversal per
 colour change, which for a script recolouring a thousand nodes is a thousand of
 them.

 @param color : `sRGB rgb and an alpha - the components a colour picker gives, not linear ones. The shaders decode it before it multiplies albedo, so 0xff8040 renders as 0xff8040 under a full light; see gpu/color.c3. The alpha reaches shade() untransferred - coverage is not a colour - and is still not blended with.`
*>
fn void Scene.set_color(&self, NodeId id, float[4] color)
{
	Node* node = self.node(id);
	if (node == null) return;
	node.color = color;
}

<*
 Points one copy at a row of its material's table.

 Not validated against the material here, and deliberately: a node may be given a
 variant before it is given the material that gives the number meaning, and the
 shader clamps against the row count it was compiled with — so the failure mode
 is the last row rather than a refusal at the wrong moment.
*>
fn void Scene.set_variant(&self, NodeId id, uint variant)
{
	Node* node = self.node(id);
	if (node == null) return;
	node.variant = variant;
}

<*
 Renames a node.

 The scene owns every name — `create_slot` copies what it is given and `kill`
 frees it — so this frees the old one before taking a copy of the new. Anything
 else would either leak on every rename or leave `Scene.free` freeing a string
 that came from somewhere else.
*>
fn void Scene.set_name(&self, NodeId id, String name)
{
	Node* node = self.node(id);
	if (node == null) return;
	if (node.name.len > 0) node.name.free(mem);
	node.name = name.len > 0 ? name.copy(mem) : "";
}

<*
 Says that this node's local transform was written by hand.

 Not optional. Writing `scene.node(id).position` directly and letting the next
 walk notice happens to work only while `update_world_matrices` re-descends the
 whole tree every time; it does not — see `Scene.matrices_current` — so a
 hand-written transform that is not touched is a node drawn where it used to be.
*>
fn void Scene.touch(&self, NodeId id)
{
	self.mark_moved(id);
}

// ============================================================================
// Subtree cull volumes & mesh LODs
// ============================================================================

<*
 Attaches or updates a subtree-scoped spatial cull volume.

 @param root : "Subtree root node the volume applies to"
 @param shape : "Volume shape; NONE clears any existing volume on root"
 @param center : "Volume center in world space, or root-local space when local_space is true"
 @param radius : "Volume radius; must be finite and non-negative"
 @param local_space : "Interpret center, radius and Y bounds in root's local space"
 @param cull_shadows : "Drop culled nodes from the shadow pass as well as color"
 @param y_min : "Lower Y slab bound for CYLINDER volumes"
 @param y_max : "Upper Y slab bound for CYLINDER volumes"
 @require math::is_finite(radius) && radius >= 0.0f : "Radius must be finite and non-negative"

 @return "True if the volume was set or cleared; false if root is stale or all slots are full"
*>
fn bool Scene.set_cull_volume(
	&self,
	NodeId root,
	CullShape shape,
	Vec3 center,
	float radius,
	bool local_space = false,
	bool cull_shadows = true,
	float y_min = -1e30f,
	float y_max = 1e30f
)
{
	if (shape == NONE)
	{
		self.clear_cull_volume(root);
		return self.node(root) != null;
	}
	Node* node = self.node(root);
	if (node == null) return false;

	uint slot = MAX_CULL_VOLUMES;
	bool assigned = node.own_cull_volume == 0;
	if (!assigned)
	{
		slot = (uint)node.own_cull_volume - 1;
	}
	else
	{
		for (uint i = 0; i < MAX_CULL_VOLUMES; i++)
		{
			if (self.cull_volumes[i].shape == NONE)
			{
				slot = i;
				break;
			}
		}
		if (slot >= MAX_CULL_VOLUMES) return false;
		node.own_cull_volume = (char)(slot + 1);
		self.cull_volume_count++;
	}

	self.cull_volumes[slot] = {
		.shape = shape,
		.root = root,
		.local_space = local_space,
		.cull_shadows = cull_shadows,
		.center = center,
		.radius = radius,
		.y_min = y_min,
		.y_max = y_max,
	};

	if (assigned)
	{
		Node* parent = self.node(node.parent);
		self.propagate_cull_volume(root, parent != null ? parent.cull_volume : 0);
		self.mark_subtree_dirty(root);
	}
	return true;
}

<*
 Clears any spatial cull volume anchored on `root` and restores inherited volume state.

 @param root : "Node whose anchored cull volume should be removed"
*>
fn void Scene.clear_cull_volume(&self, NodeId root)
{
	Node* node = self.node(root);
	if (node == null || node.own_cull_volume == 0) return;

	uint slot = (uint)node.own_cull_volume - 1;
	if (slot < MAX_CULL_VOLUMES && self.cull_volumes[slot].shape != NONE)
	{
		self.cull_volumes[slot] = { };
		if (self.cull_volume_count > 0) self.cull_volume_count--;
	}
	node.own_cull_volume = 0;
	Node* parent = self.node(node.parent);
	self.propagate_cull_volume(root, parent != null ? parent.cull_volume : 0);
	self.mark_subtree_dirty(root);
}

<*
 Marks a node and its subtree as exempt from any ancestor's cull volume.

 @param id : "Node to toggle exemption on"
 @param exempt : "True to opt out of ancestor cull volumes"
*>
fn void Scene.set_cull_exempt(&self, NodeId id, bool exempt)
{
	Node* node = self.node(id);
	if (node == null || node.cull_exempt == exempt) return;
	node.cull_exempt = exempt;
	Node* parent = self.node(node.parent);
	self.propagate_cull_volume(id, parent != null ? parent.cull_volume : 0);
	self.mark_subtree_dirty(id);
}

<*
 Sets the maximum camera distance in metres for rendering this node (0 = unlimited).

 @param id : "Node to configure"
 @param distance : "Non-negative finite distance in metres, or 0 for unlimited"
 @require math::is_finite(distance) && distance >= 0.0f : "Cull distance must be finite and non-negative"
*>
fn void Scene.set_cull_distance(&self, NodeId id, float distance)
{
	Node* node = self.node(id);
	if (node == null) return;
	node.cull_distance = distance;
}

<*
 Sets the maximum camera distance in metres for keeping off-camera shadow casters (0 = unlimited).

 @param id : "Node to configure"
 @param distance : "Non-negative finite distance in metres, or 0 for unlimited"
 @require math::is_finite(distance) && distance >= 0.0f : "Shadow cull distance must be finite and non-negative"
*>
fn void Scene.set_shadow_cull_distance(&self, NodeId id, float distance)
{
	Node* node = self.node(id);
	if (node == null) return;
	node.shadow_cull_distance = distance;
}

<*
 Marks a node as a conservative box occluder for software occlusion culling.

 @param id : "Node that carries the occluder"
 @param box : "Local-space solid box when custom_box is true"
 @param custom_box : "True to use `box`, false to use the node's own mesh bounds"
 @param inset : "Optional inward shrink in local metres applied to the box"
 @require math::is_finite(inset) && inset >= 0.0f : "Occluder inset must be finite and non-negative"
*>
fn void Scene.set_occluder_box(&self, NodeId id, collision::Aabb3 box = { }, bool custom_box = false, float inset = 0.0f)
{
	Node* node = self.node(id);
	if (node == null) return;
	if (node.occluder_kind == NONE) self.occluder_count++;
	node.occluder_kind = BOX;
	node.occluder_box = box;
	node.occluder_custom_box = custom_box;
	node.occluder_inset = inset;
	self.mark_subtree_dirty(id);
}

<*
 Marks a node as a low-poly mesh occluder (triangles up to `OCC_MAX_MESH_TRIS` are rasterized).

 @param id : "Node whose mesh triangles act as an occluder"
*>
fn void Scene.set_occluder_mesh(&self, NodeId id)
{
	Node* node = self.node(id);
	if (node == null) return;
	if (node.occluder_kind == NONE) self.occluder_count++;
	node.occluder_kind = MESH;
	node.occluder_custom_box = false;
	node.occluder_inset = 0.0f;
	self.mark_subtree_dirty(id);
}

<*
 Removes any software occluder attached to `id`.
*>
fn void Scene.clear_occluder(&self, NodeId id)
{
	Node* node = self.node(id);
	if (node == null || node.occluder_kind == NONE) return;
	node.occluder_kind = NONE;
	node.occluder_custom_box = false;
	node.occluder_inset = 0.0f;
	if (self.occluder_count > 0) self.occluder_count--;
	self.mark_subtree_dirty(id);
}

<*
 Carries resolved cull-volume slot indices down a subtree without dirtying matrices.

 @param id : "Subtree root to update"
 @param parent_volume : "Resolved cull volume slot + 1 inherited from the parent, or 0"
*>
fn void Scene.propagate_cull_volume(&self, NodeId id, char parent_volume)
{
	Node* node = self.node(id);
	if (node == null) return;

	char resolved = node.cull_exempt ? 0 : (node.own_cull_volume != 0 ? node.own_cull_volume : parent_volume);
	node.cull_volume = resolved;

	sz count = node.children.len();
	for (sz i = 0; i < count; i++)
	{
		self.propagate_cull_volume(self.nodes[id.index].children[i], resolved);
	}
}

<*
 Sets the global screen-height multiplier applied to mesh LOD selection.

 @param bias : "Positive finite multiplier (>1 keeps finer LODs further away)"
 @require math::is_finite(bias) && bias > 0.0f : "LOD bias must be positive and finite"
*>
fn void Scene.set_lod_bias(&self, float bias)
{
	self.lod_bias = bias;
}

<*
 Registers fallback LOD tiers for one `(base_asset, base_mesh)` pair.
 Retains every target LOD mesh and releases any replaced chain symmetrically.
 Skinned target meshes must belong to `base_asset` so they share its pose table.

 @param [&inout] assets : "Asset table holding base and LOD meshes"
 @param base_asset : "Asset handle of the base (LOD 0) mesh"
 @param base_mesh : "Mesh index of the base (LOD 0) mesh"
 @param [in] levels : "Fallback tiers; mesh == NO_MESH small-feature-culls the instance"
 @require base_asset.is_set() && base_mesh != NO_MESH : "Base mesh must be set"

 @return? LOD_TOO_MANY, LOD_INVALID_MESH, LOD_SKIN_MISMATCH
*>
fn void? Scene.set_mesh_lods(&self, Assets* assets, AssetId base_asset, uint base_mesh, LodEntry[] levels)
{
	if (levels.len == 0)
	{
		self.clear_mesh_lods(assets, base_asset, base_mesh);
		return;
	}
	if (levels.len > MAX_LOD_LEVELS) return LOD_TOO_MANY~;
	if (assets.mesh(base_asset, base_mesh) == null) return LOD_INVALID_MESH~;

	LodChain chain = {
		.key_asset = base_asset,
		.key_mesh = base_mesh,
		.count = (uint)levels.len,
	};

	foreach (i, entry : levels)
	{
		if (!math::is_finite(entry.min_screen_h) || entry.min_screen_h < 0.0f) return LOD_INVALID_MESH~;
		if (entry.mesh == NO_MESH)
		{
			chain.levels[i] = { .asset = NO_ASSET, .mesh = NO_MESH, .min_screen_h = entry.min_screen_h };
			continue;
		}
		GpuMesh* target = assets.mesh(entry.asset, entry.mesh);
		if (target == null) return LOD_INVALID_MESH~;
		if (target.has_skin && entry.asset != base_asset) return LOD_SKIN_MISMATCH~;
		chain.levels[i] = entry;
	}

	// Keep tiers sorted by descending screen-height threshold (finest fallback first).
	for (uint i = 1; i < chain.count; i++)
	{
		LodEntry key = chain.levels[i];
		uint j = i;
		while (j > 0 && chain.levels[j - 1].min_screen_h < key.min_screen_h)
		{
			chain.levels[j] = chain.levels[j - 1];
			j--;
		}
		chain.levels[j] = key;
	}

	// Retain new entries before releasing old ones so shared assets never dip to zero.
	for (uint i = 0; i < chain.count; i++)
	{
		LodEntry* entry = &chain.levels[i];
		if (entry.asset.is_set() && entry.mesh != NO_MESH) assets.retain(entry.asset, entry.mesh);
	}

	LodChain* existing = find_lod_chain(self.mesh_lods.array_view(), base_asset, base_mesh);
	if (existing != null)
	{
		for (uint i = 0; i < existing.count; i++)
		{
			LodEntry* old = &existing.levels[i];
			if (old.asset.is_set() && old.mesh != NO_MESH) assets.release(old.asset, old.mesh);
		}
		*existing = chain;
	}
	else
	{
		self.mesh_lods.push(chain);
	}

	foreach (&node : self.nodes)
	{
		if (node.alive && node.asset == base_asset && node.mesh == base_mesh) node.last_lod = 0;
	}
}

<*
 Removes any LOD chain registered for `(base_asset, base_mesh)` and releases its
 retained target meshes.

 @param [&inout] assets : "Asset table holding the retained LOD meshes"
 @param base_asset : "Asset handle of the base mesh"
 @param base_mesh : "Mesh index of the base mesh"
 @require base_asset.is_set() && base_mesh != NO_MESH : "Base mesh must be set"
*>
fn void Scene.clear_mesh_lods(&self, Assets* assets, AssetId base_asset, uint base_mesh)
{
	foreach (idx, &existing : self.mesh_lods)
	{
		if (existing.key_asset != base_asset || existing.key_mesh != base_mesh) continue;
		for (uint i = 0; i < existing.count; i++)
		{
			LodEntry* old = &existing.levels[i];
			if (old.asset.is_set() && old.mesh != NO_MESH) assets.release(old.asset, old.mesh);
		}
		self.mesh_lods.remove_at(idx);
		foreach (&node : self.nodes)
		{
			if (node.alive && node.asset == base_asset && node.mesh == base_mesh) node.last_lod = 0;
		}
		return;
	}
}

// ============================================================================
// World matrices
// ============================================================================

<*
 Recomputes the world matrix of every node whose local transform changed, and of
 everything below it.

 Depth-first and recursive: a scene deep enough to overflow the stack is a scene
 with tens of thousands of levels of parenting, which is not a shape this API
 encourages. Nothing may add or remove a node during the walk — `node.children`
 is iterated in place.
*>
fn void Scene.update_world_matrices(&self)
{
	// The repeat is free. A frame walks this three to five times —
	// `Scene.bounds` for the shadow fit, `follow_camera`, `Scene.update`, and once
	// more for every bounding box a script asks for — and `Node.dirty` only ever
	// saved the arithmetic, never the walk. See `Scene.matrices_current` for what
	// has to hold for this line to be safe.
	if (self.matrices_current) return;
	if (!self.root.is_set()) return;
	self.update_branch(self.root, matrix::IDENTITY4{float}, true, false, 0);
	self.matrices_current = true;
}

fn bool Scene.update_branch(
	&self,
	NodeId id,
	Matrix4f parent_world,
	bool parent_visible,
	bool parent_changed,
	char parent_volume = 0
)
{
	Node* node = self.node(id);
	if (node == null) return false;

	bool changed = parent_changed || node.dirty;
	if (changed)
	{
		Vec3 before = node.world_position();
		node.world = parent_world * node.local_matrix();
		node.normal = normal_matrix(node.world);
		if (node.had_world)
		{
			node.prev_world = before;
		}
		else
		{
			node.prev_world = node.world_position();
			node.had_world = true;
		}
		node.dirty = false;
		// And where the node's own bounding box is really invalidated, for the same
		// reason and with the same reach: `changed` carries down the tree, so a group
		// that moved invalidates the box of everything under it without the setter
		// that moved it having heard of any of them. See `Node.world_box`.
		node.world_box_current = false;
		// Where the cached shadow map is really invalidated, and it is here rather
		// than in the setters because this is the only place that knows a node
		// *actually* moved. A static wall parented to a dynamic group is the case
		// that makes the difference: the setter was handed the group, which is not
		// static, so nothing there would have said anything — and the wall's world
		// matrix changed all the same. `changed` carries down the tree, so asking
		// here catches the whole subtree of every move.
		if (node.static_caster) self.static_changed(node);
	}

	bool prev_visible = node.world_visible;
	node.world_visible = parent_visible && node.visible;
	bool dirty_bounds = changed || (node.world_visible != prev_visible);
	char volume = node.cull_exempt ? 0 : (node.own_cull_volume != 0 ? node.own_cull_volume : parent_volume);
	node.cull_volume = volume;

	// Copied out before recursing: the children list is walked by index because
	// `self.node` inside the recursion may not reallocate, but reading through a
	// pointer taken before a call that takes `&self` is exactly the habit that
	// stops being safe the day something does.
	Matrix4f world = node.world;
	bool visible   = node.world_visible;
	sz count       = node.children.len();
	for (sz i = 0; i < count; i++)
	{
		NodeId child = self.nodes[id.index].children[i];
		if (self.update_branch(child, world, visible, changed, volume)) dirty_bounds = true;
	}
	if (dirty_bounds) self.nodes[id.index].subtree_dirty = true;
	return dirty_bounds;
}

<*
 The world matrices of one subtree, without walking the rest of the scene.

 For a pass that needs one character's bones current in the middle of a frame —
 the foot IK — where the whole walk is most of what that pass would cost. The
 ancestors' matrices are computed into locals and their flags left alone, so the
 full walk still finds them dirty and still updates their other children; the
 subtree's are written as the full walk writes them. An ancestor that moved makes
 the full walk do this subtree again, which is right and costs the subtree.
*>
fn void Scene.update_subtree_matrices(&self, NodeId id)
{
	if (self.matrices_current) return;
	Node* node = self.node(id);
	if (node == null) return;

	NodeId[64] chain;
	usz depth = 0;
	NodeId at = node.parent;
	while (at.is_set())
	{
		Node* above = self.node(at);
		if (above == null) return;
		// Deeper than any rig is parented; the whole walk is the honest answer.
		if (depth == chain.len)
		{
			self.update_world_matrices();
			return;
		}
		chain[depth++] = at;
		at = above.parent;
	}

	Matrix4f world = matrix::IDENTITY4{float};
	bool visible   = true;
	bool changed   = false;
	char volume    = 0;
	for (usz i = depth; i > 0; i--)
	{
		Node* above = self.node(chain[i - 1]);
		changed     = changed || above.dirty;
		world       = changed ? world * above.local_matrix() : above.world;
		visible     = visible && above.visible;
		volume      = above.cull_exempt ? 0 : (above.own_cull_volume != 0 ? above.own_cull_volume : volume);
	}
	self.update_branch(id, world, visible, changed, volume);
}

// ============================================================================
// Culling
// ============================================================================

struct Plane
{
	Vec3 normal;
	float distance;
}

struct Frustum
{
	Plane[6] planes;
}

<*
 The six clip planes of a view-projection matrix (Gribb & Hartmann).

 The near plane is row 2 alone rather than `w + z` because this projection is the
 Vulkan/D3D [0,1] depth convention, not OpenGL's [-1,1]. Using the OpenGL form
 culls nothing that should be culled and is invisible until something far away
 disappears.

 `gpu/target.c3`'s negative-height viewport does not enter into this: it flips Y
 in the viewport transform, after clipping, so the planes derived from the matrix
 are the ones the hardware will actually use.
*>
fn Frustum frustum_of(Matrix4f m)
{
	float[<16>] v = m.m;
	// Rows of a column-major matrix.
	float[<4>] r0 = { v[0], v[4], v[8], v[12] };
	float[<4>] r1 = { v[1], v[5], v[9], v[13] };
	float[<4>] r2 = { v[2], v[6], v[10], v[14] };
	float[<4>] r3 = { v[3], v[7], v[11], v[15] };

	Frustum frustum;
	frustum.planes[0] = plane_of(r3 + r0); // left
	frustum.planes[1] = plane_of(r3 - r0); // right
	frustum.planes[2] = plane_of(r3 + r1); // bottom
	frustum.planes[3] = plane_of(r3 - r1); // top
	frustum.planes[4] = plane_of(r2); // near
	frustum.planes[5] = plane_of(r3 - r2); // far
	return frustum;
}

fn Plane plane_of(float[<4>] v) @local
{
	Vec3 normal  = { v[0], v[1], v[2] };
	float length = normal.length();
	// A degenerate plane accepts everything rather than rejecting everything: a
	// cull that hides the scene is far worse than a cull that does nothing.
	if (length < 1e-8f) return { .normal = { 0, 0, 0 }, .distance = 1.0f };
	return { .normal = normal / length, .distance = v[3] / length };
}

enum FrustumHit : char
{
	OUTSIDE,
	INTERSECT,
	INSIDE,
}

<*
 Classifies `box` against all six frustum planes: completely outside, straddling,
 or completely inside (so descendants can skip per-node frustum tests).
*>
fn FrustumHit Frustum.classify(&self, collision::Aabb3 box)
{
	bool all_inside = true;
	foreach (&plane : self.planes)
	{
		Vec3 positive = {
			plane.normal.x >= 0 ? box.max.x : box.min.x,
			plane.normal.y >= 0 ? box.max.y : box.min.y,
			plane.normal.z >= 0 ? box.max.z : box.min.z,
		};
		if (plane.normal.dot(positive) + plane.distance < 0) return OUTSIDE;
		if (all_inside)
		{
			Vec3 negative = {
				plane.normal.x >= 0 ? box.min.x : box.max.x,
				plane.normal.y >= 0 ? box.min.y : box.max.y,
				plane.normal.z >= 0 ? box.min.z : box.max.z,
			};
			if (plane.normal.dot(negative) + plane.distance < 0) all_inside = false;
		}
	}
	return all_inside ? INSIDE : INTERSECT;
}

<*
 Is any part of `box` on the inside of every plane?

 The "positive vertex" test: only the box corner furthest along each plane's
 normal has to be checked, because if that one is behind the plane they all are.
 False positives are possible near the corners of the frustum and are harmless —
 they cost a draw, not a wrong picture.
*>
fn bool Frustum.contains(&self, collision::Aabb3 box)
{
	foreach (&plane : self.planes)
	{
		Vec3 positive = {
			plane.normal.x >= 0 ? box.max.x : box.min.x,
			plane.normal.y >= 0 ? box.max.y : box.min.y,
			plane.normal.z >= 0 ? box.max.z : box.min.z,
		};
		if (plane.normal.dot(positive) + plane.distance < 0) return false;
	}
	return true;
}

fn float aabb_distance_sq(collision::Aabb3 box, Vec3 point) @local @inline
{
	float dx = math::clamp(point.x, box.min.x, box.max.x) - point.x;
	float dy = math::clamp(point.y, box.min.y, box.max.y) - point.y;
	float dz = math::clamp(point.z, box.min.z, box.max.z) - point.z;
	return dx * dx + dy * dy + dz * dz;
}

// `box` into `total`, or `total` becomes it when `found` says there is nothing yet.
fn void union_into(collision::Aabb3* total, bool* found, collision::Aabb3 box)
{
	if (*found)
	{
		total.expand_by_aabb(box);
		return;
	}
	*total = box;
	*found = true;
}

<*
 The tight world-space box of one mesh under one transform.

 ## Why this is not `Aabb3.transform_matrix`

 `transform_matrix` re-bounds a *box*: it takes the mesh's local AABB, rotates
 its extent and takes the axis-aligned hull of the result. That is exact only
 when the shape genuinely fills its box, or when the rotation is a multiple of 90
 degrees — and it is conservative rather than wrong, which is why it stays in the
 places that want conservative: frustum culling, the ray broad phase, and the
 shadow-map fit.

 It is the wrong answer for *measuring*, and the failure is sharp rather than
 marginal. `ConeGeometry(1, 1, 4)` is a square pyramid whose base sits corner-on
 to the axes; turn it 45 degrees, which is exactly what makes it a hip roof, and
 re-bounding the box reports a half-extent of 1.414 where the truth is 0.707.
 Doubled. A church full of that shape at that angle reported a minimum z of -49
 for a spire that stops at -45.8.

 That number is not merely reported: `align`, `snapTo`, `alignTo`, `frameAll`
 and `BoxHelper` all place things with it, so `align('y', 'min', 0)` on a
 rotated pyramid floats the piece half a unit off the ground — and the helper
 drawn to check it agrees, because it is reading the same wrong box.

 So this bounds the transformed *vertices*. `hull_positions` is every position
 the mesh has, kept on the CPU for picking, so the pass is exact and needs
 nothing uploaded or cached.

 ## The fallback

 `hull_positions` is filled by `upload_primitive`, so a mesh that has not been
 uploaded has nothing to bound but its local AABB. This returns the conservative
 box in that case rather than pretending to an exactness it does not have.

 Every node in a scene is past that point: `Scene.create_slot` retains the mesh
 it names, `Assets.retain` calls `ensure_uploaded`, and `boundingBox()` throws
 unless the object is in a scene. So the fallback covers a device-less runtime
 and an upload that failed and was swallowed — the two states in which a
 wrong-but-valid box beats no box — and not a state a script can put an object
 into and then measure.

 That matters because the alternative would have been to force an upload here,
 and `frame_camera` runs at startup — so measuring would pull every mesh in a
 file onto the device at load, which is exactly what
 `measuring_a_loaded_mesh_does_not_upload_it` exists to prevent.
*>
fn collision::Aabb3 world_mesh_bounds(Matrix4f m, GpuMesh* mesh)
{
	if (mesh.hull_positions.len == 0) return mesh.bounds.transform_matrix(m);

	Vec3 first = transform_point(m, mesh.hull_positions[0]);
	collision::Aabb3 box = { .min = first, .max = first };
	foreach (p : mesh.hull_positions[1..]) box.expand_by_point(transform_point(m, p));
	return box;
}

<*
 The above, cached on the node.

 What `Scene.bounds` and `Scene.grow_bounds` actually call, and the difference
 between them is the whole of the fix: the scene's box is a union of per-node
 boxes, so the frame where one character moved refits one box rather than every
 vertex in the level. `Node.world_box` carries what invalidates an entry.

 Exactness is unchanged — a cache hit returns the box `world_mesh_bounds` would
 have returned — which is why the fallback and the hull length are keyed rather
 than ignored: a box fitted around the conservative local box before the mesh
 uploaded is not the exact one, and reusing it would quietly turn the promise
 into "exact, eventually".
*>
fn collision::Aabb3 Scene.node_world_box(&self, Node* node, GpuMesh* mesh)
{
	if (node.world_box_current && node.world_box_hull == mesh.hull_positions.len)
	{
		return node.world_box;
	}
	// **A node that only slid keeps its fit.** Every vertex through the matrix is
	// exact, and for a character that walks it was every vertex of the character
	// every frame — the walk writes his position each frame whether or not he turns.
	// Where the rotation and scale are the ones the box was fitted under, the exact
	// box of the moved vertices is the old one moved by the same amount.
	if (node.world_box_fitted && node.world_box_hull == mesh.hull_positions.len
		&& same_linear_part(node.world_box_world, node.world))
	{
		Vec3 by = {
			node.world.m[12] - node.world_box_world.m[12],
			node.world.m[13] - node.world_box_world.m[13],
			node.world.m[14] - node.world_box_world.m[14],
		};
		node.world_box = { .min = node.world_box.min + by, .max = node.world_box.max + by };
	}
	else
	{
		node.world_box = world_mesh_bounds(node.world, mesh);
		node.world_box_hull = mesh.hull_positions.len;
		node.world_box_fitted = true;
		self.bounds_fits++;
	}
	node.world_box_world = node.world;
	node.world_box_current = true;
	return node.world_box;
}

// Whether two matrices rotate and scale alike, so that they differ by a
// translation alone.
fn bool same_linear_part(Matrix4f a, Matrix4f b) @local
{
	foreach (i : (uint[9]){ 0, 1, 2, 4, 5, 6, 8, 9, 10 })
	{
		if (a.m[i] != b.m[i]) return false;
	}
	return true;
}

// ============================================================================
// The instance table
// ============================================================================

<*
 Where `build_draw_list` puts the copies it places.

 A function pointer rather than a slice, because of *when* the number is known: it
 is the length of the sorted draw list, which does not exist until the traversal
 and the sort have run — and the memory that answers it is a per-frame GPU
 allocation two layers up. So this is the one call between the loop that knows the
 count and the pass that owns the buffer.

 Answering null means "put them in `Scene.instances`", which is what a caller with
 no device does and what a growth that failed falls back to. Writing directly into
 the mapped buffer avoids copying the full list every frame (635 KB a frame on the
 reference village).

 @param count : `Exactly how many copies are about to be written. Never zero — an empty draw list returns before this is asked.`
 @return `Where to write them, or null to use the list instead.`
*>
alias InstanceReserve = fn Instance*(void* context, sz count);

struct ResolvedCullVolume @local
{
	CullShape shape;
	bool cull_shadows;
	Vec3 center;
	float radius_sq;
	float y_min;
	float y_max;
}

fn bool cull_volume_contains(ResolvedCullVolume* vol, collision::Aabb3 box) @local @inline
{
	switch (vol.shape)
	{
		case NONE:
			return true;
		case SPHERE:
			float dx = math::clamp(vol.center.x, box.min.x, box.max.x) - vol.center.x;
			float dy = math::clamp(vol.center.y, box.min.y, box.max.y) - vol.center.y;
			float dz = math::clamp(vol.center.z, box.min.z, box.max.z) - vol.center.z;
			return dx * dx + dy * dy + dz * dz <= vol.radius_sq;
		case CYLINDER:
			if (vol.y_min <= vol.y_max && (box.max.y < vol.y_min || box.min.y > vol.y_max)) return false;
			float dx = math::clamp(vol.center.x, box.min.x, box.max.x) - vol.center.x;
			float dz = math::clamp(vol.center.z, box.min.z, box.max.z) - vol.center.z;
			return dx * dx + dz * dz <= vol.radius_sq;
	}
}

fn bool cull_volume_fully_contains(ResolvedCullVolume* vol, collision::Aabb3 box) @local @inline
{
	switch (vol.shape)
	{
		case NONE:
			return true;
		case SPHERE:
			float dx = math::max(math::abs(box.min.x - vol.center.x), math::abs(box.max.x - vol.center.x));
			float dy = math::max(math::abs(box.min.y - vol.center.y), math::abs(box.max.y - vol.center.y));
			float dz = math::max(math::abs(box.min.z - vol.center.z), math::abs(box.max.z - vol.center.z));
			return dx * dx + dy * dy + dz * dz <= vol.radius_sq;
		case CYLINDER:
			if (vol.y_min <= vol.y_max && (box.min.y < vol.y_min || box.max.y > vol.y_max)) return false;
			float dx = math::max(math::abs(box.min.x - vol.center.x), math::abs(box.max.x - vol.center.x));
			float dz = math::max(math::abs(box.min.z - vol.center.z), math::abs(box.max.z - vol.center.z));
			return dx * dx + dz * dz <= vol.radius_sq;
	}
}

// Extracts |P[1][1]| from a column-major view-projection matrix, invariant to
// off-axis XR projection shifts. Returns 0 for orthographic or degenerate matrices.
fn float projection_y_scale(Matrix4f vp) @local
{
	Vec3 r1 = { vp.m[1], vp.m[5], vp.m[9] };
	Vec3 r3 = { vp.m[3], vp.m[7], vp.m[11] };
	float r3_len = r3.length();
	if (r3_len < 1e-6f) return 0.0f;
	return r1.cross(r3).length() / r3_len;
}

fn LodChain* find_lod_chain(LodChain[] chains, AssetId asset, uint mesh) @local
{
	foreach (&chain : chains)
	{
		if (chain.key_asset.index == asset.index && chain.key_mesh == mesh
			&& chain.key_asset.generation == asset.generation)
		{
			return chain;
		}
	}
	return null;
}

fn uint select_lod(LodChain* chain, float screen_h, uint current) @local
{
	uint cur    = current <= chain.count ? current : 0;
	uint chosen = 0;
	for (uint k = 0; k < chain.count; k++)
	{
		float threshold = chain.levels[k].min_screen_h;
		// ±8% hysteresis around each tier boundary prevents head-bob flicker.
		float cutoff = cur <= k ? threshold * (1.0f - LOD_HYSTERESIS) : threshold * (1.0f + LOD_HYSTERESIS);
		if (screen_h < cutoff)
		{
			chosen = k + 1;
		}
		else
		{
			break;
		}
	}
	return chosen;
}

<*
 Brings the world matrices up to date and rebuilds the draw list for a camera.

 The near plane goes in whether or not culling is on, and the two uses of the
 frustum are worth separating because they are different questions. Culling asks
 whether a box is inside six planes and is a performance choice a script can turn
 off; the depth sort asks how far along the view direction a transparent draw
 sits, and turning that off would not make the frame faster, it would make it
 wrong. So `self.cull` gates the frustum pointer and nothing else.

 @param view_projection : `What the frustum and the near plane are derived from. Culling is skipped entirely when Scene.cull is false; the near plane is passed regardless.`
 @param transparent : `One bool per material index — whether that material blends. Empty means an entirely opaque frame, which is what every caller but MeshPass.record passes.`
 @param light_view_projection : `The light's clip matrix when a shadow pass will read this draw list, null otherwise. Its frustum keeps casters the camera cannot see — but as a second test beside the camera's rather than instead of it, so both passes get a cull.`
 @param reserve : `Where the instance array goes — see InstanceReserve. Null puts it in Scene.instances, which is what every caller but a frame does.`
 @param casting : `One bool per material index — whether it goes into a shadow map. Empty, or an index past its end, casts.`
*>
fn void Scene.update(
	&self,
	Assets* assets,
	Matrix4f view_projection,
	bool[] transparent = { },
	float[] margins = { },
	Matrix4f* light_view_projection = null,
	InstanceReserve reserve = null,
	void* reserve_context = null,
	bool shadow_all = false,
	Matrix4f[] extra_view_projections = { },
	bool[] casting = { },
	float proj_y = 0.0f,
	Vec3* camera_eye = null,
	int[] render_orders = { }
)
{
	self.update_world_matrices();
	Frustum frustum = frustum_of(view_projection);
	// Two frustums, and `cull` gates only the camera's. A script turning culling
	// off is asking for its own draws not to be dropped; it is not asking the
	// shadow pass to rasterise the far side of the level, and a light box smaller
	// than the scene would then be the only thing keeping the map affordable.
	// 
	// Neither turns the *sort* off: `frustum.planes[4]` is the near plane and a
	// transparent draw is ordered by it whether or not anything was culled.
	Frustum light;
	if (light_view_projection != null) light = frustum_of(*light_view_projection);
	float use_proj_y = proj_y > 0.0f ? proj_y : projection_y_scale(view_projection);
	@pool()
	{
		Frustum[] extra_frustums = alloc::new_array(tmem, Frustum, (sz)extra_view_projections.len);
		foreach (i, projection : extra_view_projections) extra_frustums[i] = frustum_of(projection);
		self.build_draw_list(
			assets,
			self.cull ? &frustum : null,
			transparent,
			&frustum.planes[4],
			margins,
			light_view_projection != null ? &light : null,
			false,
			reserve,
			reserve_context,
			shadow_all,
			extra_frustums,
			casting,
			use_proj_y,
			camera_eye,
			&view_projection,
			extra_view_projections,
			render_orders
		);
	};
	// Promoted here rather than inside `build_draw_list`, because this call is what
	// "a frame happened" means and the other caller is a query. Assigned
	// unconditionally: with `cull` off nothing was dropped and zero is the honest
	// answer, where holding the previous number would report a camera that has
	// stopped being consulted.
	self.culled_last_frame = self.culled;
	self.shadow_culled_last_frame = self.shadow_culled;
	self.volume_culled_last_frame = self.volume_culled;
	self.subtree_culled_last_frame = self.subtree_culled;
	self.occluded_last_frame = self.occluded;
}

// ----------------------------------------------------------------------------

<*
 Where every transparent draw sits, whatever material it names.

 One band above every opaque material and one below the lines. A real material
 index colliding with it would need four billion materials in one context, which
 is several orders of magnitude past the point at which the `List{Material}`
 holding them stopped fitting in memory.
*>
const uint LINE_DEPTH_ORDER  = 0xfffffffd;
const uint TRANSPARENT_ORDER = 0xfffffffe;

<*
 Where a material sits in the frame, as opposed to what its index is.

 Identity everywhere except two bands at the top. The line material sorts last
 however low its index is: `LINE_MATERIAL` is 1 — it has to be a small number,
 because it is built before any script can ask for a material and indices are
 handed out in order — and 1 would otherwise put every debug line *underneath*
 the scene it is drawn to explain.

 That would not look like an ordering bug. `LINE_STATE` writes no depth and tests
 none, so a line drawn first is painted over by the next opaque triangle and
 vanishes — which reads as "the helper did not work".

 Transparency takes the band just below it, and the two decisions are the same
 decision made twice. A blended pipeline writes no depth either, so a transparent
 draw recorded before an opaque one behind it is overwritten rather than blended
 with, and glass drawn before its own wall shows the clear colour through it.
 Lines stay above transparency deliberately: a debug helper is drawn to be
 *seen*.

 @param transparent : `Whether this material blends — MeshPass.record's table, not something Scene can work out for itself.`
*>
fn uint draw_order(uint material, bool transparent) @local
{
	if (material == LINE_MATERIAL) return 0xffffffffu;
	if (material == LINE_MATERIAL_DEPTH) return LINE_DEPTH_ORDER;
	return transparent ? TRANSPARENT_ORDER : material;
}

struct CullCtx @local
{
	Assets* assets;
	Frustum* frustum;
	Frustum[] extra_frustums;
	Frustum* light;
	Plane* near;
	Vec3* camera_eye;
	OcclusionBuffer* occlusion;
	bool[] transparent;
	bool[] casting;
	ResolvedCullVolume* resolved;
	bool shadow_all;
	bool check_volumes;
	bool check_lods;
	float proj_y;
}

fn ulong hash_float_slice(float[] xs) @local
{
	ulong h = (ulong)xs.len * 0x9e3779b97f4a7c15ul;
	foreach (v : xs) h = @hash_value(h, v);
	return h;
}

fn ulong hash_bool_slice(bool[] xs) @local
{
	ulong h = (ulong)xs.len * 0x517cc1b727220a95ul;
	foreach (v : xs) h = @hash_value(h, v);
	return h;
}

<*
 Refreshes cached conservative per-node and subtree world AABBs for dirty branches.
 Untouched static branches return in O(1).
*>
fn void Scene.update_subtree_bounds(&self, Assets* assets, float[] margins, bool[] casting)
{
	if (!self.root.is_set()) return;
	ulong margins_hash = hash_float_slice(margins);
	ulong casting_hash = hash_bool_slice(casting);
	sz soft_count = self.physics.softs.len();
	bool force = self.subtree_bounds_dirty_all
		|| self.subtree_assets_revision != assets.revision
		|| self.subtree_margins_hash != margins_hash
		|| self.subtree_casting_hash != casting_hash
		|| self.subtree_soft_count != soft_count;

	self.update_subtree_node(self.root, assets, margins, casting, force);
	self.subtree_bounds_dirty_all = false;
	self.subtree_assets_revision = assets.revision;
	self.subtree_margins_hash = margins_hash;
	self.subtree_casting_hash = casting_hash;
	self.subtree_soft_count = soft_count;
}

fn void Scene.update_subtree_node(&self, NodeId id, Assets* assets, float[] margins, bool[] casting, bool force)
{
	Node* node = self.node(id);
	if (node == null) return;
	if (!force && !node.subtree_dirty && !node.subtree_has_soft) return;

	if (!node.alive || !node.world_visible)
	{
		node.has_cull_box = false;
		node.has_subtree_box = false;
		node.subtree_drawables = 0;
		node.subtree_has_cull_exempt = false;
		node.subtree_has_caster = false;
		node.subtree_has_soft = false;
		node.subtree_has_occluder = false;
		node.subtree_dirty = false;
		return;
	}

	bool has_box = false;
	collision::Aabb3 box = { };
	uint drawables = 0;
	bool has_vol_override = false;
	bool has_caster = false;
	bool has_soft = false;
	bool has_occluder = node.occluder_kind != NONE;

	if (node.asset.is_set() && node.mesh != NO_MESH && !node.collision_only)
	{
		GpuMesh* mesh = assets.mesh(node.asset, node.mesh);
		if (mesh != null && mesh.uploaded)
		{
			SoftMesh* soft = self.physics.soft_for(id);
			collision::Aabb3 local = mesh.bounds;
			if (node.skin >= 0) local = self.skinned_box(assets, id, node.asset, local);
			if (soft != null)
			{
				local = soft.bounds;
				has_soft = true;
			}
			if (node.material < margins.len && margins[node.material] > 0.0f)
			{
				local = local.grow(margins[node.material]);
			}
			collision::Aabb3 own_box = local.transform_matrix(node.world);
			node.cull_box = own_box;
			node.has_cull_box = true;
			box = own_box;
			has_box = true;
			drawables = 1;
			if (node.material >= casting.len || casting[node.material]) has_caster = true;
		}
		else
		{
			node.has_cull_box = false;
		}
	}
	else
	{
		node.has_cull_box = false;
	}

	sz child_count = node.children.len();
	for (sz i = 0; i < child_count; i++)
	{
		NodeId child_id = self.nodes[id.index].children[i];
		self.update_subtree_node(child_id, assets, margins, casting, force);
		Node* child = self.node(child_id);
		if (child == null || !child.alive || !child.world_visible) continue;
		if (child.has_subtree_box) union_into(&box, &has_box, child.subtree_box);
		drawables += child.subtree_drawables;
		if (child.cull_exempt || child.own_cull_volume != 0 || child.subtree_has_cull_exempt)
		{
			has_vol_override = true;
		}
		has_caster = has_caster || child.subtree_has_caster;
		has_soft = has_soft || child.subtree_has_soft;
		has_occluder = has_occluder || child.subtree_has_occluder;
	}

	Node* done = &self.nodes[id.index];
	done.subtree_box = box;
	done.has_subtree_box = has_box;
	done.subtree_drawables = drawables;
	done.subtree_has_cull_exempt = has_vol_override;
	done.subtree_has_caster = has_caster;
	done.subtree_has_soft = has_soft;
	done.subtree_has_occluder = has_occluder;
	done.subtree_dirty = false;
}

<*
 Walks only branches containing active occluders and rasterizes them into `occ`.
*>
fn void Scene.rasterize_occluder_branch(&self, NodeId id, Assets* assets, Frustum* frustum, Frustum[] extra_frustums, OcclusionBuffer* occ)
{
	Node* node = self.node(id);
	if (node == null || !node.alive || !node.world_visible || !node.subtree_has_occluder) return;

	if (node.occluder_kind == BOX)
	{
		collision::Aabb3 local;
		bool valid = false;
		if (node.occluder_custom_box)
		{
			local = node.occluder_box;
			valid = true;
		}
		else if (node.asset.is_set() && node.mesh != NO_MESH)
		{
			GpuMesh* mesh = assets.mesh(node.asset, node.mesh);
			if (mesh != null && mesh.uploaded)
			{
				local = mesh.bounds;
				valid = true;
			}
		}
		if (valid)
		{
			if (node.occluder_inset > 0.0f)
			{
				Vec3 pad = { node.occluder_inset, node.occluder_inset, node.occluder_inset };
				local = { .min = local.min + pad, .max = local.max - pad };
			}
			if (local.min.x < local.max.x && local.min.y < local.max.y && local.min.z < local.max.z)
			{
				collision::Aabb3 world_box = local.transform_matrix(node.world);
				bool in_view = frustum == null || frustum.contains(world_box);
				if (!in_view)
				{
					foreach (&extra : extra_frustums)
					{
						if (extra.contains(world_box))
						{
							in_view = true;
							break;
						}
					}
				}
				if (in_view) occ.rasterize_box(local, node.world);
			}
		}
	}
	else if (node.occluder_kind == MESH && node.asset.is_set() && node.mesh != NO_MESH)
	{
		GpuMesh* mesh = assets.mesh(node.asset, node.mesh);
		if (mesh != null && mesh.uploaded)
		{
			collision::Aabb3 world_box = mesh.bounds.transform_matrix(node.world);
			bool in_view = frustum == null || frustum.contains(world_box);
			if (!in_view)
			{
				foreach (&extra : extra_frustums)
				{
					if (extra.contains(world_box))
					{
						in_view = true;
						break;
					}
				}
			}
			if (in_view) occ.rasterize_mesh(mesh, node.world);
		}
	}

	sz count = self.nodes[id.index].children.len();
	for (sz i = 0; i < count; i++)
	{
		NodeId child = self.nodes[id.index].children[i];
		self.rasterize_occluder_branch(child, assets, frustum, extra_frustums, occ);
	}
}

fn void Scene.cull_subtree(
	&self,
	CullCtx* ctx,
	NodeId id,
	FrustumHit cam_state,
	FrustumHit light_state,
	bool vol_rejected,
	bool parent_occluded
)
{
	Node* node = self.node(id);
	if (node == null || !node.alive || !node.world_visible) return;

	sz child_count = node.children.len();
	if (child_count > 0)
	{
		if (node.subtree_drawables == 0) return;

		if (node.has_subtree_box)
		{
			if (!vol_rejected && ctx.check_volumes && node.cull_volume != 0 && !node.subtree_has_cull_exempt)
			{
				ResolvedCullVolume* vol = &ctx.resolved[node.cull_volume - 1];
				if (vol.shape != NONE && !cull_volume_contains(vol, node.subtree_box))
				{
					if (vol.cull_shadows)
					{
						self.volume_culled += node.subtree_drawables;
						self.culled += node.subtree_drawables;
						self.subtree_culled += node.subtree_drawables;
						return;
					}
					vol_rejected = true;
					cam_state = OUTSIDE;
				}
			}

			if (cam_state == INTERSECT && ctx.frustum != null)
			{
				FrustumHit hit = ctx.frustum.classify(node.subtree_box);
				if (hit == OUTSIDE && ctx.extra_frustums.len > 0)
				{
					foreach (&extra : ctx.extra_frustums)
					{
						FrustumHit eh = extra.classify(node.subtree_box);
						if (eh != OUTSIDE)
						{
							hit = eh;
							break;
						}
					}
				}
				cam_state = hit;
			}

			if (cam_state != OUTSIDE && ctx.occlusion != null && !node.subtree_has_occluder)
			{
				if (ctx.occlusion.is_box_occluded(node.subtree_box))
				{
					cam_state = OUTSIDE;
					parent_occluded = true;
				}
			}

			if (light_state == INTERSECT && ctx.light != null && !ctx.shadow_all)
			{
				if (!node.subtree_has_caster)
				{
					light_state = OUTSIDE;
				}
				else
				{
					light_state = ctx.light.classify(node.subtree_box);
				}
			}

			if (cam_state == OUTSIDE && (light_state == OUTSIDE || !node.subtree_has_caster))
			{
				if (vol_rejected) self.volume_culled += node.subtree_drawables;
				if (parent_occluded) self.occluded += node.subtree_drawables;
				self.culled += node.subtree_drawables;
				if (ctx.light != null) self.shadow_culled += node.subtree_drawables;
				self.subtree_culled += node.subtree_drawables;
				return;
			}
		}
	}

	if (node.has_cull_box)
	{
		GpuMesh* mesh = ctx.assets.mesh(node.asset, node.mesh);
		if (mesh != null && mesh.uploaded)
		{
			collision::Aabb3 box = node.cull_box;
			bool is_transparent = node.material < ctx.transparent.len && ctx.transparent[node.material];
			SoftMesh* soft = self.physics.soft_for(id);

			AssetId draw_asset = node.asset;
			uint draw_mesh = node.mesh;
			GpuMesh* draw_gpu = mesh;
			LodChain* lod_chain = (ctx.check_lods && soft == null)
				? find_lod_chain(self.mesh_lods.array_view(), node.asset, node.mesh) : null;

			bool drop_self = false;
			bool visible = cam_state != OUTSIDE;
			bool frustum_intersect = false;
			bool vol_intersect = false;
			bool node_vol_rejected = vol_rejected;
			if (!node_vol_rejected && ctx.check_volumes && node.cull_volume != 0)
			{
				ResolvedCullVolume* vol = &ctx.resolved[node.cull_volume - 1];
				if (vol.shape != NONE)
				{
					if (!cull_volume_contains(vol, box))
					{
						self.volume_culled++;
						if (vol.cull_shadows)
						{
							self.culled++;
							drop_self = true;
						}
						else
						{
							node_vol_rejected = true;
							visible = false;
						}
					}
					else if (!cull_volume_fully_contains(vol, box))
					{
						vol_intersect = true;
					}
				}
			}
			else if (node_vol_rejected)
			{
				self.volume_culled++;
			}

			if (!drop_self)
			{
				if (visible && cam_state == INTERSECT && ctx.frustum != null)
				{
					FrustumHit hit = ctx.frustum.classify(box);
					if (hit == OUTSIDE)
					{
						visible = false;
						foreach (&extra : ctx.extra_frustums)
						{
							FrustumHit eh = extra.classify(box);
							if (eh != OUTSIDE)
							{
								visible = true;
								hit = eh;
								break;
							}
						}
					}
					if (visible && hit == INTERSECT)
					{
						frustum_intersect = true;
						foreach (&extra : ctx.extra_frustums)
						{
							if (extra.classify(box) == INSIDE)
							{
								frustum_intersect = false;
								break;
							}
						}
					}
				}

				float depth = ctx.near != null ? ctx.near.normal.dot(box.center()) + ctx.near.distance : 0.0f;
				float dist_sq = 0.0f;
				bool have_dist = false;
				if (ctx.frustum != null && (node.cull_distance > 0.0f || node.shadow_cull_distance > 0.0f))
				{
					dist_sq = ctx.camera_eye != null
						? aabb_distance_sq(box, *ctx.camera_eye)
						: (depth > 0.0f ? depth * depth : 0.0f);
					have_dist = true;
					if (visible && node.cull_distance > 0.0f && dist_sq > node.cull_distance * node.cull_distance)
					{
						visible = false;
					}
				}

				bool may_be_occluded = false;
				if (parent_occluded)
				{
					self.occluded++;
				}
				else if (visible && ctx.occlusion != null && node.occluder_kind == NONE)
				{
					if (ctx.occlusion.is_box_occluded(box))
					{
						visible = false;
						self.occluded++;
					}
					else
					{
						may_be_occluded = ctx.occlusion.may_box_be_occluded(box);
					}
				}

				if (!visible)
				{
					self.culled++;
					bool material_casts = node.material >= ctx.casting.len || ctx.casting[node.material];
					bool in_shadow_dist = node.shadow_cull_distance <= 0.0f || !have_dist
						|| dist_sq <= node.shadow_cull_distance * node.shadow_cull_distance;
					bool in_light = ctx.shadow_all
						|| (ctx.light != null && (light_state == INSIDE
							|| (light_state == INTERSECT && ctx.light.contains(box))));
					if (!(material_casts && in_shadow_dist && in_light))
					{
						if (ctx.light != null) self.shadow_culled++;
						drop_self = true;
					}
				}

				if (!drop_self && lod_chain != null)
				{
					float r_world = 0.5f * (box.max - box.min).length();
					float denom = depth > 1e-4f ? depth : 1e-4f;
					float screen_h = (r_world * ctx.proj_y * self.lod_bias) / denom;
					uint chosen = select_lod(lod_chain, screen_h, (uint)node.last_lod);
					node.last_lod = (char)chosen;
					if (chosen > 0)
					{
						LodEntry* entry = &lod_chain.levels[chosen - 1];
						if (entry.mesh == NO_MESH)
						{
							if (visible)
							{
								self.culled++;
							}
							else if (ctx.light != null)
							{
								self.shadow_culled++;
							}
							drop_self = true;
						}
						else
						{
							GpuMesh* candidate = ctx.assets.mesh(entry.asset, entry.mesh);
							if (candidate != null && candidate.uploaded)
							{
								draw_asset = entry.asset;
								draw_mesh = entry.mesh;
								draw_gpu = candidate;
							}
						}
					}
				}

				if (!drop_self)
				{
					self.draws.push(
						{
							.asset = draw_asset,
							.pose_asset = node.pose_asset.is_set() ? node.pose_asset : draw_asset,
							.mesh = draw_mesh,
							.material = node.material,
							.key = bucket_key(draw_asset.index, draw_mesh),
							.slot = id.index,
							.order = draw_order(node.material, is_transparent),
							.depth = depth,
							.visible = visible,
							.preskinned = node.preskinned && node.skin >= 0 && draw_gpu.has_skin,
							.is_static = node.static_caster,
							.soft = soft != null,
							.cull_intersect = frustum_intersect || vol_intersect,
							.may_be_occluded = may_be_occluded,
						}
					);
				}
			}
		}
	}

	for (sz i = 0; i < child_count; i++)
	{
		NodeId child = self.nodes[id.index].children[i];
		self.cull_subtree(ctx, child, cam_state, light_state, vol_rejected, parent_occluded);
	}
}

<*
 Flattens, culls, sorts by bucket key, and writes one `Instance` per drawn node.

 @param transparent : `One bool per material index — whether that material blends. Empty is an opaque frame, and is what stats() passes.`
 @param near : `The camera's near plane, for the back-to-front sort. Null means no sort, which is stats()' configuration: a query has no camera to sort by.`
 @param light : `The light's frustum when a shadow pass will read this list, null otherwise. A draw kept by this and not by the camera goes into the tail of its bucket — see Bucket.visible.`
 @param counts_only : `Build the buckets and leave the instance array empty — stats()' configuration, and nothing a frame may pass. See Scene.stats.`
 @param casting : `One bool per material index — whether it goes into a shadow map (MeshPass.casts_shadow). Empty, or an index past its end, casts.`
*>
fn void Scene.build_draw_list(
	&self,
	Assets* assets,
	Frustum* frustum,
	bool[] transparent = { },
	Plane* near = null, // Indexed by material, exactly as `transparent` is, and empty when nobody has
	// asked for one.
	float[] margins = { },
	Frustum* light = null,
	bool counts_only = false,
	InstanceReserve reserve = null,
	void* reserve_context = null,
	bool shadow_all = false,
	Frustum[] extra_frustums = { },
	bool[] casting = { },
	float proj_y = 0.0f,
	Vec3* camera_eye = null,
	Matrix4f* view_projection = null,
	Matrix4f[] extra_view_projections = { },
	int[] render_orders = { }
)
{
	self.draws.clear();
	self.instances.clear();
	self.buckets.clear();
	self.culled = 0;
	self.shadow_culled = 0;
	self.volume_culled = 0;
	self.subtree_culled = 0;
	self.occluded = 0;

	if (counts_only)
	{
		foreach (slot, &node : self.nodes)
		{
			if (!node.alive || !node.world_visible) continue;
			if (!node.asset.is_set() || node.mesh == NO_MESH) continue;
			if (node.collision_only) continue;
			GpuMesh* mesh = assets.mesh(node.asset, node.mesh);
			if (mesh == null || !mesh.uploaded) continue;
			bool is_transparent = node.material < transparent.len && transparent[node.material];
			NodeId id = { (uint)slot, node.generation };
			SoftMesh* soft = self.physics.soft_for(id);
			self.draws.push(
				{
					.asset = node.asset,
					.pose_asset = node.pose_asset.is_set() ? node.pose_asset : node.asset,
					.mesh = node.mesh,
					.material = node.material,
					.key = bucket_key(node.asset.index, node.mesh),
					.slot = (uint)slot,
					.order = draw_order(node.material, is_transparent),
					.depth = 0.0f,
					.visible = true,
					.preskinned = node.preskinned && node.skin >= 0 && mesh.has_skin,
					.is_static = node.static_caster,
					.soft = soft != null,
				}
			);
		}
	}
	else
	{
		// Pre-resolve active subtree cull volumes to world space once per frame.
		ResolvedCullVolume[MAX_CULL_VOLUMES] resolved;
		bool check_volumes = self.cull_volume_count > 0;
		if (check_volumes)
		{
			for (sz i = 0; i < MAX_CULL_VOLUMES; i++)
			{
				CullVolume* src = &self.cull_volumes[i];
				if (src.shape == NONE) continue;
				Vec3 center  = src.center;
				float radius = src.radius;
				float y_min  = src.y_min;
				float y_max  = src.y_max;
				if (src.local_space)
				{
					Node* root = self.node(src.root);
					if (root == null) continue;
					center = transform_point(root.world, src.center);
					Vec3 col_x = { root.world.m[0], root.world.m[1], root.world.m[2] };
					Vec3 col_y = { root.world.m[4], root.world.m[5], root.world.m[6] };
					Vec3 col_z = { root.world.m[8], root.world.m[9], root.world.m[10] };
					float sx     = col_x.length();
					float sy     = col_y.length();
					float sz_len = col_z.length();
					float scale_r = src.shape == CYLINDER
						? math::max(sx, sz_len)
						: math::max(sx, math::max(sy, sz_len));
					radius = src.radius * scale_r;
					if (y_min > -1e29f) y_min = transform_point(root.world, { src.center.x, y_min, src.center.z }).y;
					if (y_max < 1e29f) y_max = transform_point(root.world, { src.center.x, y_max, src.center.z }).y;
					if (src.y_min <= src.y_max && y_min > y_max) @swap(y_min, y_max);
				}
				resolved[i] = {
					.shape = src.shape,
					.cull_shadows = src.cull_shadows,
					.center = center,
					.radius_sq = radius * radius,
					.y_min = y_min,
					.y_max = y_max,
				};
			}
		}

		self.update_subtree_bounds(assets, margins, casting);

		OcclusionBuffer* active_occ = null;
		if (frustum != null && self.occlusion_culling && self.occluder_count > 0 && view_projection != null
			&& extra_view_projections.len < OCC_MAX_VIEWS)
		{
			if (self.occlusion == null) self.occlusion = mem::new(OcclusionBuffer);
			Matrix4f[OCC_MAX_VIEWS] occ_views;
			occ_views[0] = *view_projection;
			uint vcount = 1;
			if (extra_view_projections.len == 1)
			{
				occ_views[1] = extra_view_projections[0];
				vcount = 2;
			}
			self.occlusion.begin(occ_views[:vcount]);
			if (self.root.is_set())
			{
				self.rasterize_occluder_branch(self.root, assets, frustum, extra_frustums, self.occlusion);
			}
			if (self.occlusion.rasterized_occluders > 0)
			{
				self.occlusion.build_pyramids();
				active_occ = self.occlusion;
			}
		}
		else if (self.occlusion != null)
		{
			self.occlusion.view_count = 0;
			self.occlusion.rasterized_occluders = 0;
		}

		CullCtx ctx = {
			.assets = assets,
			.frustum = frustum,
			.extra_frustums = extra_frustums,
			.light = light,
			.near = near,
			.camera_eye = camera_eye,
			.occlusion = active_occ,
			.transparent = transparent,
			.casting = casting,
			.resolved = &resolved[0],
			.shadow_all = shadow_all,
			.check_volumes = check_volumes,
			.check_lods = self.mesh_lods.len() > 0 && near != null && proj_y > 0.0f,
			.proj_y = proj_y,
		};
		FrustumHit init_cam = frustum != null ? INTERSECT : INSIDE;
		FrustumHit init_light = shadow_all ? INSIDE : (light != null ? INTERSECT : OUTSIDE);
		if (self.root.is_set()) self.cull_subtree(&ctx, self.root, init_cam, init_light, false, false);
	}

	if (self.draws.len() == 0) return;

	// The count, and the one moment it is known before the copies are written: the
	// traversal is over, so this is exactly how many there will be, and the
	// coalescing loop has not started, so nothing has been placed yet. See
	// `InstanceReserve` — a null answer, and every caller that passes none, puts
	// them in `Scene.instances` the way this always did.
	Instance* into = null;
	if (!counts_only && reserve != null) into = reserve(reserve_context, (sz)self.draws.len());

	// Sorted emit, not a permutation of finished buckets. This one sort puts the
	// draws in the order they will be recorded in, and the coalescing loop below is
	// exactly the loop it was before transparency existed: it walks the sorted list
	// and opens a bucket wherever (key, material) changes. So adjacent transparent
	// draws sharing both still fuse into one instanced bucket, and depth-interleaved
	// ones split into more — a wall of glass panes seen edge-on is one draw, and the
	// same panes with something else woven between them is several. That cost is
	// three.js's too, whose per-object sort splits the same way; the alternative is
	// sorting buckets after the fact, which cannot order two panes that landed in
	// the same bucket.
	// 
	// `order` and `depth` were computed at push time because this comparator is a
	// captureless function pointer — see `Draw`.
	// 
	// Merge, not quick, and the reason is this data. `std::sort::quicksort` pivots
	// on `list[l]` with no median-of-three and no three-way partition, so a run of
	// elements the comparator calls equal peels exactly one element per pass: a run
	// of *k* costs *k²/2*. This list is the worst input that shape has — a few
	// thousand draws over as many distinct keys as there are buckets, which is nine
	// in the reference village, pushed in node-slot order and so already ascending
	// whenever a script places one asset at a time. Measured on 4178 draws in 9
	// buckets: 8.7M comparisons and 20.4 ms against mergesort's 24.9k and 0.196 ms,
	// for the same answer element for element.
	// 
	// Being stable is the second reason: draws the comparator cannot separate keep
	// their slot order, so a bucket's instances land in the same sequence every
	// frame instead of in whatever order a partition happened to leave.
	mergesort(self.draws.array_view(), fn int (Draw a, Draw b)
	{
		if (a.order < b.order) return -1;
		if (a.order > b.order) return 1;
		// Farthest first, and only within the transparent band: everything else is
		// depth-tested and depth-written, so its order is the hardware's business
		// and sorting it would only scatter the pipeline binds. Material and key
		// break the tie so draws at equal depth still coalesce.
		if (a.order == TRANSPARENT_ORDER)
		{
			if (a.depth > b.depth) return -1;
			if (a.depth < b.depth) return 1;
			if (a.material < b.material) return -1;
			if (a.material > b.material) return 1;
		}
		if (a.key < b.key) return -1;
		if (a.key > b.key) return 1;
		if (a.pose_asset.index < b.pose_asset.index) return -1;
		if (a.pose_asset.index > b.pose_asset.index) return 1;
		// Last but one, and only so that copies routed through compute sit beside
		// each other: they cannot share a bucket with copies that are not, and
		// interleaving them would make four draws out of two.
		if (a.preskinned != b.preskinned) return a.preskinned ? 1 : -1;
		// Last, and the position is the whole design. Every key above this one
		// decides which bucket a draw lands in; this one decides where it sits
		// *inside* that bucket, so a bucket stays one bucket and its camera-visible
		// copies are a prefix of it. Move this above `key` and every mesh with a
		// partly-visible set of copies becomes two draw calls.
		uint cell_a = draw_cell(a.visible, a.is_static);
		uint cell_b = draw_cell(b.visible, b.is_static);
		if (cell_a != cell_b) return cell_a < cell_b ? -1 : 1;
		// After the cell, so it only orders copies inside one bucket's range and
		// never splits a bucket: nearest first. On a tiler with no depth prepass the
		// early depth test is what throws hidden fragments away, and it can only
		// throw away what is behind something already drawn. Four walls drawn back
		// to front shaded all four - 10 ms in `examples/vr_bench.js` - and front to
		// back only the first, 3.5 ms. The transparent band already ran farthest
		// first above, so this never reverses it.
		if (a.order != TRANSPARENT_ORDER)
		{
			if (a.depth < b.depth) return -1;
			if (a.depth > b.depth) return 1;
		}
		return 0;
	});

	// Deliberately not equal to the first draw, so the first iteration always opens
	// a bucket. `open_material` is part of that sentinel: two materials over one
	// mesh are adjacent in the sort and share a key.
	ulong open              = self.draws[0].key + 1;
	uint open_material      = self.draws[0].material;
	AssetId open_pose_asset = NO_ASSET;
	bool open_preskinned    = self.draws[0].preskinned;
	// Whether the bucket standing open belongs to a soft body. One of the two
	// halves of "a soft copy never shares": this one closes the bucket a soft
	// draw opened, and the `draw.soft` test below is what opens it.
	bool open_soft          = false;
	// Where the next copy goes, counted rather than read off `self.instances`,
	// because in a counting build there is no instance array to read it off. The two
	// are the same number in every build that writes one.
	uint placed             = 0;
	foreach (draw : self.draws)
	{
		Node* node = &self.nodes[draw.slot];
		// `draw.soft || open_soft` rather than a key comparison, and it is not a
		// tiebreak the sort could do: two soft copies of one mesh agree about every
		// key there is and still cannot share, because each one's vertices are its
		// own buffer. So a soft draw always opens a bucket, and always closes it
		// behind itself.
		if (draw.key != open || draw.material != open_material || draw.pose_asset != open_pose_asset
			|| draw.preskinned != open_preskinned || draw.soft || open_soft)
		{
			open = draw.key;
			open_material = draw.material;
			open_pose_asset = draw.pose_asset;
			open_preskinned = draw.preskinned;
			open_soft = draw.soft;
			// Read off the draw (which may have selected an LOD mesh) rather than unpacked
			// from the key, which only carries the slot index.
			int mat_render_order = draw.material < render_orders.len ? render_orders[draw.material] : 0;
			self.buckets.push(
				{
					.asset = draw.asset,
					.pose_asset = draw.pose_asset,
					.mesh = draw.mesh,
					.material = draw.material,
					.first = placed,
					.count = 0,
					.visible = 0,
					.static_first = 0,
					.static_count = 0,
					.min_depth = 1e30f,
					.render_order = mat_render_order,
					.preskinned = draw.preskinned,
					.node = draw.soft ? (NodeId) { draw.slot, node.generation } : NO_NODE,
					.is_transparent = draw.order == TRANSPARENT_ORDER,
				}
			);
		}

		if (!counts_only)
		{
			Instance copy = {
					.model = node.world,
					.normal = node.normal,
					.color = node.color,
					.variant = node
						.variant, // The whole of what a hundred characters at a hundred phases disagree
						// about. Zero on everything that is not skinned, which the shader
						// reads as nothing because the bucket's flags say there is no skin.
					.pose = node.pose,
					// The next baked frame and how far toward it; zero on everything
					// held on one frame. `AnimationPlayer` is the only writer of either.
					.pose_next = node.pose_next,
					.pose_t = node.pose_t,
					// Written by `MeshPass.write_morph_weights` just before this walk,
					// and zero on everything it did not touch.
					.morph = node.morph,
					.lightmap = self.lightmap_live ? node.lightmap : (float[4]) { 0, 0, 0, 0 },
					.mat_anim = node.mat_anim,
			};
			// Straight into the mapped buffer when there is one, and into the list
			// when there is not. `placed` is the index either way, which is what makes
			// the two the same arrangement: `Bucket.first` counts from the start of
			// the array whichever array it is.
			if (into != null)
			{
				into[placed] = copy;
			}
			else
			{
				self.instances.push(copy);
			}
		}
		placed++;

		Bucket* bucket = &self.buckets[self.buckets.len() - 1];
		bucket.count++;
		// Correct as running totals only because the sort laid the four cells out in
		// order: each of these counts wherever it finds one, and it is the
		// comparator that makes "how many" the same number as "how many at the
		// front". `static_first` is the size of cell 0 — the visible copies that are
		// not static — which is exactly where cell 1 begins.
		if (draw.visible)
		{
			if (bucket.visible == 0)
			{
				bucket.cull_volume = node.cull_volume;
				bucket.min_depth = draw.depth;
			}
			else
			{
				if (bucket.cull_volume != node.cull_volume)
				{
					// Mixed volumes in one bucket: keep GPU volume test conservative (disabled).
					bucket.cull_volume = 0;
				}
				if (draw.depth < bucket.min_depth) bucket.min_depth = draw.depth;
			}
			if (linear_determinant(node.world) < 0.0f) bucket.flipped_winding = true;
			if (draw.cull_intersect) bucket.cull_intersect = true;
			if (draw.may_be_occluded) bucket.may_be_occluded = true;
			if (node.occluder_kind != NONE) bucket.has_occluder = true;
			bucket.visible++;
		}
		if (draw.visible && !draw.is_static) bucket.static_first++;
		if (draw.is_static) bucket.static_count++;
	}

	// Reorder the opaque non-line bucket prefix by explicit render_order and coarse front-to-back depth.
	// Runs after coalescing so instanced buckets are never split and transparent/line buckets stay last.
	if (!counts_only && self.buckets.len() > 1)
	{
		sz opaque_end = 0;
		while (opaque_end < self.buckets.len())
		{
			Bucket* b = &self.buckets[opaque_end];
			if (b.is_transparent || is_line_material(b.material)) break;
			opaque_end++;
		}
		if (opaque_end > 1)
		{
			if (self.opaque_front_to_back && near != null)
			{
				mergesort(self.buckets.entries[:opaque_end], &cmp_opaque_bucket_depth);
			}
			else if (render_orders.len > 0)
			{
				mergesort(self.buckets.entries[:opaque_end], &cmp_opaque_bucket_order);
			}
		}
	}
}

// Coarse half-octave logarithmic depth band for front-to-back opaque bucket sorting.
// Keeps buckets at similar distance grouped by material while presenting near occluders first for LRZ/early-Z.
fn uint opaque_depth_band(float depth) @local @inline
{
	if (!math::is_finite(depth) || depth >= 1e29f) return uint::max;
	float clamped = depth < 0.125f ? 0.125f : depth;
	return bitcast(clamped, uint) >> 22;
}

fn int cmp_opaque_bucket_depth(Bucket a, Bucket b) @local
{
	if (a.render_order < b.render_order) return -1;
	if (a.render_order > b.render_order) return 1;
	uint band_a = opaque_depth_band(a.min_depth);
	uint band_b = opaque_depth_band(b.min_depth);
	if (band_a < band_b) return -1;
	if (band_a > band_b) return 1;
	if (a.material < b.material) return -1;
	if (a.material > b.material) return 1;
	return 0;
}

fn int cmp_opaque_bucket_order(Bucket a, Bucket b) @local
{
	if (a.render_order < b.render_order) return -1;
	if (a.render_order > b.render_order) return 1;
	return 0;
}

fn ulong bucket_key(uint asset, uint mesh) @inline => ((ulong)asset << 32) | (ulong)mesh;

<*
 How many distinct meshes the buckets cover.

 Not `buckets.len()`: one mesh drawn under two materials is two buckets and one
 mesh.

 A quadratic scan rather than a set, because the buckets are sorted
 material-major and (asset, mesh) pairs are therefore not adjacent, and because
 the count is bucket-sized: a scene with two hundred distinct meshes does forty
 thousand integer compares once per `stats()` call, which is not a number worth a
 hash table and an allocation.
*>
// How many copies the buckets cover. `build_draw_list` in counting mode writes no
// instance array, so this is where the number comes from — and it is the same
// number a writing build would have left in `instances.len()`, because every draw
// increments exactly one bucket's count.
fn uint count_instances(
	Bucket[] buckets
)
{
	uint total = 0;
	foreach (bucket : buckets) total += bucket.count;
	return total;
}

fn uint count_unique_meshes(Bucket[] buckets)
{
	uint unique = 0;
	foreach (i, bucket : buckets)
	{
		bool seen = false;
		for (sz j = 0; j < i; j++)
		{
			if (buckets[j].asset.index == bucket.asset.index && buckets[j].mesh == bucket.mesh)
			{
				seen = true;
				break;
			}
		}
		if (!seen) unique++;
	}
	return unique;
}

<*
 The numbers, computed fresh with culling off.

 Deliberately not a read of the last frame's draw list: "1000 instances is one
 draw call" has to be a fact about the scene, not about where the camera was
 pointing when it was last asked. The side effect is that the draw list is left
 unculled — the next `update` rebuilds it, which it would have done anyway.

 `culled_last_frame` is the one number here that is deliberately *not* computed
 fresh, for that same reason: this rebuild culls nothing, so counting during it
 would report zero however much the camera dropped. It is read off `Scene`'s
 record of the last `update` instead.

 ## Transparency makes this an under-count, on purpose

 The rebuild passes neither the transparent table nor a near plane, so nothing
 here is depth-sorted — which means a frame with transparent materials in it may
 issue *more* draws than this reports. Depth interleaving can only ever split a
 bucket, never merge two, so the number below is a floor rather than an estimate.

 That is the same decision `cull` already forced, one axis further along. A
 depth-sorted count would answer a different number for every camera angle, and
 `draw_calls` would stop being a fact about the scene. `stats()` answers "what
 does this scene cost", not "what did this camera angle cost"; the second
 question is a profiler's and wants the frame.
*>
fn SceneStats Scene.stats(&self, Assets* assets)
{
	self.update_world_matrices();
	// Counting, not writing. Every number below is read off the *buckets*; nothing
	// here has ever looked at an `Instance`, and building 148 bytes per drawable to
	// throw them away is 635 KB on the reference village after every script an
	// agent runs. The buckets still need the sort that produces them, so this is
	// not free; what it saves is the write and the growth of a list a query has no
	// reader for.
	// 
	// The list is left empty rather than stale, which is the honest state: the next
	// `update` rebuilds both halves, and it would have done that anyway.
	self.build_draw_list(assets, null, { }, null, { }, null, true);

	SceneStats stats = {
		.draw_calls = (uint)self.buckets.len(),
		.unique_meshes = count_unique_meshes(
			self.buckets.array_view()
		), // Summed over the buckets rather than read off `self.instances`, which the
		// counting build above deliberately left empty. Same number: every draw that
		// survived lands in exactly one bucket.
		.instances = count_instances(self.buckets.array_view()),
		.assets = assets.resident(),
		.textures = assets.texture_count(),
		.texture_bytes = assets.texture_bytes(),
		.texture_compressed_bytes = assets.texture_compressed_bytes(),
		.texture_slots = assets.texture_slots(),
		.texture_slot_capacity = assets.texture_slot_capacity(),
		.culled_last_frame = self.culled_last_frame,
		.shadow_culled_last_frame = self.shadow_culled_last_frame,
		.volume_culled_last_frame = self.volume_culled_last_frame,
		.subtree_culled_last_frame = self.subtree_culled_last_frame,
		.occluded_last_frame = self.occluded_last_frame,
		// Copied out rather than recounted: they are what the sweeps since the last
		// tick actually did, and nothing this call does adds to them.
		.sweep = self.sweep,
		.foot_ik = self.foot_ik,
	};

	foreach (&node : self.nodes)
	{
		if (!node.alive) continue;
		stats.nodes++;

		// The same four conditions `rebuild_query_index` files on, in the same
		// order. Kept in step by hand: they are four lines apiece and a shared
		// helper would have to take the `Assets*` and the node and answer a bool,
		// which is what this is.
		if (!node.collides || !node.asset.is_set() || node.mesh == NO_MESH) continue;
		GpuMesh* mesh = assets.mesh(node.asset, node.mesh);
		if (mesh == null || mesh.bvh == null) continue;
		stats.colliders++;
	}

	foreach (bucket : self.buckets)
	{
		GpuMesh* mesh = assets.mesh(bucket.asset, bucket.mesh);
		if (mesh == null) continue;
		stats.triangles += (mesh.index_count / 3) * bucket.count;
		stats.vertices += mesh.vertex_count * bucket.count;

		if (!mesh.has_skin) continue;
		stats.skinned_draws++;
		stats.skinned_instances += bucket.count;
		if (bucket.preskinned) stats.preskinned_instances += bucket.count;
	}

	stats.pose_bytes = assets.pose_bytes();

	return stats;
}

<*
 The world-space bounds of everything drawable in the scene.

 What the camera frames on. Derived from instance bounds rather than from the
 assets' own, because an asset placed a kilometre from the origin is a kilometre
 from the origin.
*>
fn collision::Aabb3 Scene.bounds(&self, Assets* assets)
{
	// Cached twice over, because this is the most expensive query in the project.
	// The flag is the still-frame case; the loop below is the moving one, and it
	// unions per-node boxes rather than re-walking vertices so that the price of a
	// frame is the geometry that *moved* rather than the geometry that exists. On a
	// scene of 1.2M triangles with one character walking that is the difference
	// between 50 ms a frame and nothing measurable.
	//
	// `Scene.bounds_box` carries what invalidates the flag and `Node.world_box`
	// what invalidates an entry.
	if (self.bounds_current) return self.bounds_box;

	self.update_world_matrices();

	bool found = false;
	collision::Aabb3 total;

	foreach (&node : self.nodes)
	{
		if (!node.alive || !node.asset.is_set() || node.mesh == NO_MESH) continue;
		// Not drawable, so not part of what the camera frames or the shadow map
		// fits — a collision proxy is a shape, not a picture.
		if (node.collision_only) continue;
		GpuMesh* mesh = assets.mesh(node.asset, node.mesh);
		if (mesh == null) continue;

		union_into(&total, &found, self.node_world_box(node, mesh));
	}

	// The unit box is cached like any other answer. An empty scene is asked this
	// question by every frame that has shadows on, and re-walking an empty node pool
	// to be told the same thing is the same waste in miniature.
	if (!found) total = { .min = { -1, -1, -1 }, .max = { 1, 1, 1 } };
	self.bounds_box = total;
	self.bounds_current = true;
	return total;
}

<*
 The world-space bounds of one subtree, its root included.

 `Scene.bounds` is this over everything and is what the camera frames on. The
 restricted form is what a *script* needs, and for a different reason: a kit
 piece's origin is wherever its exporter left it, so "put this window on that
 wall" is a question about where the piece's faces are, not about where its
 transform is. Without this the answer has to be carried into the script as a
 hand-copied table of sizes, which goes stale silently.

 Empty rather than unit-sized when nothing under `root` draws. `Scene.bounds`
 answers with a unit box in that case because the camera must point *somewhere*;
 here the caller asked about a specific subtree and "it has no size" is the
 truthful answer, which is why `found` is out-of-band rather than encoded as a
 degenerate box a caller would have to recognise.

 @param found : `Out. False when nothing under root draws — a Group of Groups, or a node whose mesh is not resident. The box is not written then.`
*>
fn collision::Aabb3 Scene.subtree_bounds(&self, Assets* assets, NodeId root, bool* found)
{
	self.update_world_matrices();

	collision::Aabb3 total;
	*found = false;
	self.grow_bounds(assets, root, &total, found);
	return total;
}

<*
 One node's contribution to `subtree_bounds`, then its children's.
*>
fn void Scene.grow_bounds(&self, Assets* assets, NodeId id, collision::Aabb3* total, bool* found)
{
	Node* node = self.node(id);
	if (node == null || !node.alive) return;

	if (assets != null && node.asset.is_set() && node.mesh != NO_MESH && !node.collision_only)
	{
		GpuMesh* mesh = assets.mesh(node.asset, node.mesh);
		if (mesh != null)
		{
			// The same cache `Scene.bounds` fills, and filled here for the same reason:
			// a script measuring one piece per frame while the level stands still
			// should pay for the piece.
			union_into(total, found, self.node_world_box(node, mesh));
		}
	}

	foreach (child : node.children) self.grow_bounds(assets, child, total, found);
}
