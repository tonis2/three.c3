<*
 `Object3D`: a parent, a child list, a local TRS, a cached world matrix and a
 dirty flag. Nothing here holds geometry — a node that draws does it by naming
 an asset and a mesh inside it, never by owning vertices. That refusal is what
 makes the instance table possible: N nodes pointing at one mesh are N
 transforms and one upload, by construction rather than by an optimisation pass.

 ## Nodes are addressed by id, not by pointer

 `Scene` owns every node in one `List`, so a `Node*` is invalidated the moment
 another node is created. Every reference between nodes is therefore a `NodeId`
 — an index and a generation — and `Scene.node` is the only way to turn one into
 a pointer. The generation is what lets a JS handle revalidate and *throw*
 rather than dereference a freed node: a bare index cannot tell "slot 7" from
 "slot 7 after something else was put in it".

 ## A quaternion here, Euler angles in JavaScript

 `m.rotation.y = Math.PI / 2` is what an agent who has memorised Three.js will
 write, so Euler angles have to be the API — but not the storage. `Node` holds a
 quaternion and `prelude.js` holds the Euler triple it was written from.

 Each side stores the form its own work needs, and the conversion is one-way at
 the boundary (`js_set_transform`), so there is no second source of truth. The
 Euler angles live on the JavaScript object, which is where they are read back
 from, so `rotation.z = 2 * Math.PI` reads back as `2 * Math.PI` rather than `0`,
 exactly as in Three.js. The quaternion lives here, where rotations are composed,
 interpolated and sampled out of a glTF animation.

 Euler on both sides is lossy the moment something wants to *set* a rotation
 that did not come from Euler angles — a glTF node's TRS, a sampled animation
 channel — because converting to Euler to store and back to a matrix to use is
 lossy at every gimbal-locked pose. That is the class of bug that reads as "the
 arm flips once per cycle".
*>
module three;

import std::collections::list;
import std::math;
import std::math::vector;
import std::math::matrix;
import std::math::quaternion;
import collision;

// A node that draws nothing — a group, or the scene root. `NO_ASSET` is an
// `AssetId` and lives in `scene/asset.c3` beside the handle it is the absence of.
const uint NO_MESH = uint::max;

<*
 A handle to a node in a particular `Scene`.

 Ids from one scene mean nothing in another; there is no tagging to catch that,
 because a scene is not a thing an agent juggles two of. Staleness *within* a
 scene is caught, and that is the case that actually happens.
*>
struct NodeId
{
	uint index;
	uint generation;
}

const NodeId NO_NODE = { uint::max, 0 };

fn bool NodeId.is_set(self) => self.index != uint::max;
fn bool NodeId.equals(
	self,
	NodeId other
) @operator(==) => self.index == other.index && self.generation == other.generation;

// One number for the pair, for a map keyed by node.
fn ulong NodeId.key(self) => (ulong)self.generation << 32 | self.index;

struct Node
{
	String name;

	// The local transform. Applied scale-first, then rotation, then translation
	// — `local_matrix` is where that order is written down.
	// 
	// `rotation` is a quaternion and is always normalized; `quat_from_euler` is
	// the door Euler angles come in through. See the header for why it is not
	// stored as a triple.
	Vec3 position;
	Quaternionf rotation;
	Vec3 scale;

	NodeId parent;
	List{NodeId} children;

	// Cached. Recomputed by `Scene.update_world_matrices` when this node is
	// dirty or an ancestor was.
	Matrix4f world;
	// World translation as of the previous time this node's matrix was rebuilt.
	// `move_capsule` subtracts it from the current one to ride a moving floor.
	Vec3 prev_world;
	bool had_world;
	// Inverse transpose of `world`'s linear part in the upper 3x3, with the
	// volume scale (`|det|^(1/3)`) packed in `m[15]` for `Surface.scale`.
	Matrix4f normal;

	// What this node draws. `mesh` indexes that asset's `meshes`; a group
	// carries NO_ASSET and is traversed but never drawn.
	// 
	// A handle rather than an index, because assets can be unloaded and their
	// slots reused. A node never outlives the asset it names — it holds a
	// reference for as long as it is alive, and the sweep only takes assets at
	// zero — so this generation never goes stale. It is carried so the handle a
	// node hands *back* (to a raycast hit, to the draw list) is a whole handle.
	AssetId asset;
	uint mesh;

	<*
	 The exact world box of this node's mesh, cached, and whether it is still the
	 one this node's world matrix implies.

	 The per-node half of `Scene.bounds`, and the reason a walking character does
	 not cost the level a million vertex transforms a frame. `world_mesh_bounds` is
	 exact rather than conservative — every vertex of the mesh through a matrix —
	 so the scene-wide box has to be a union of per-node boxes if it is to be
	 refitted for the one node that moved rather than for all of them.

	 Invalidated in exactly two places, which are the only two that can change the
	 answer: `update_branch`, the one place that knows a node's world matrix was
	 actually recomputed, and `create_slot`, the only writer of `asset` and `mesh`.
	 A node dying needs nothing — `Scene.bounds` skips it and re-unions, because
	 `invalidate` cleared `Scene.bounds_current` on the way past.

	 `world_box_hull` is the third thing that can move it and the reason this is
	 not one bool. `world_mesh_bounds` answers with the conservative *local* box
	 until the mesh has uploaded, so a box taken before the upload is not the exact
	 one; the hull length is part of the key rather than a separate signal, because
	 `upload_primitive` is what fills `hull_positions` and it runs once.
	*>
	collision::Aabb3 world_box;
	usz world_box_hull;
	bool world_box_current;
	// The world matrix `world_box` was last made current under, and whether it
	// was ever fitted at all: a box fitted under the same rotation and scale is
	// moved by the translation rather than refitted. `create_slot` clears it.
	Matrix4f world_box_world;
	bool world_box_fitted;

	// How this node draws. Indexes `MeshPass.materials`; `DEFAULT_MATERIAL` is
	// the built-in shader every node starts on, and it is a shared index rather
	// than a per-node copy because a thousand instances stop being one draw call
	// the moment two nodes with the same mesh disagree here.
	// 
	// Deliberately *not* inherited, unlike `visible`: Three.js resolves a
	// child's material entirely on the child. The mechanism to inherit exists
	// and is nearly free — `world_visible` is recomputed on every walk anyway —
	// so this is a semantic choice, not a cost one.
	uint material;

	// The two per-copy channels, written straight into this node's `Instance`
	// and read by `SV_InstanceID`. They are what a node may disagree with its
	// neighbours about without costing a draw call; everything else that changes
	// how a mesh looks is bucket state. See `Instance`.
	// 
	// Not inherited, for `material`'s reason.
	float[4] color;
	uint variant;

	// Which of the asset's skins poses this node's mesh, or -1. The marker that
	// this is a character rather than a prop: it decides which box the node is
	// culled against and whether the draw sets a skin flag at all.
	int skin;

	// Whose baked pose table `pose` / `pose_next` index into, or `NO_ASSET` to
	// read from `asset` itself. Set by `Scene.attach_follower` when a separate
	// garment mesh borrows another character's rig and clips.
	AssetId pose_asset;

	// Where this node's joint matrices start, in matrices, with `POSE_LIVE` in
	// the top bit for a character posed from its bone nodes — or from matrices an
	// application handed over, `Scene.set_palette` — rather than from a baked
	// clip. Copied straight into `Instance.pose`.
	// 
	// Seeded to the skin's rest offset, so a character that has never played
	// anything draws its bind pose — there is no "nothing is playing" case in
	// the shader or the draw loop, because rest is a baked frame like any other.
	// `AnimationPlayer.advance` moves it afterwards.
	uint pose;

	<*
	 The baked frame after `pose`, and how far toward it the clip's time is.

	 Zero and zero on a copy held on one frame — the end of a one-shot, a
	 `stop()` — and on every live or composed character, whose palette is exact
	 already. Copied straight into `Instance.pose_next` and `Instance.pose_t`.
	*>
	uint pose_next;
	float pose_t;

	<*
	 Which slice of this frame's morph weights this node's copy reads, plus one.

	 Written every frame by `MeshPass.write_morph_weights` from
	 `Scene.morphs` — the weights themselves are not here, because almost no node
	 has any and a `List` per node would be a pointer, a length and a capacity per
	 crate. Zero means "does not morph", and it is what a recycled slot carries.
	*>
	uint morph;

	// Index (+1) into this frame's `FrameBlock.material_anims` override buffer,
	// written by `MeshPass.write_material_anims` from `Scene.material_anims`.
	// Zero means no animated material override.
	uint mat_anim;

	<*
	 Whether the compute pass poses this node's vertices instead of the vertex
	 shader — `instantiate({ skinning: 'compute' })`.

	 It splits the bucket, which is the cost to know about before setting it:
	 pre-skinned vertices come out of a buffer the compute pass wrote, so a copy
	 with this set cannot share a `DrawRecord` — or a draw call — with one that
	 has not. It buys the blend being paid once per frame rather than once per
	 draw, which is worth nothing until the same character is drawn in a second
	 pass. See `shaders/skin.shady`.
	*>
	bool preskinned;

	<*
	 Whether this node is in the half of the shadow map that is drawn once and
	 kept — `mesh.static = true`.

	 It does not split a draw bucket, which is the difference between it and
	 `preskinned` one line up, and the reason it can be set on ten thousand
	 crates without costing a draw call. It is a tiebreak in the sort rather than
	 a key, so it orders copies *inside* their bucket; `Bucket.static_first` is
	 the layout.

	 Off by default. A scene where everything is dynamic is the renderer as it
	 was before this existed — the whole map rebuilt every frame — and guessing
	 that a node is static because nothing has moved it *yet* is how a building's
	 shadow gets left behind after it moves.

	 `Scene.set_static_caster` is the only writer, and it refuses on a node the
	 compute skinning pass poses.
	*>
	bool static_caster;

	<*
	 This node's tile in the lightmap atlas: xy its corner in atlas uv, zw its
	 size, and zw zero for a node with no tile.

	 Written by `three.lights.bake()` and copied into the instance every frame.
	 Zero on a node whose mesh's uvs cannot carry a tile, on a node that is not
	 static, and on every node in a scene that has never baked — all of which are
	 the same thing to the shader, which shades every light in real time there.
	*>
	float[4] lightmap;

	// Whether this copy's tile still describes the world, and whether the change
	// that made it stale has been spread to the receivers around it yet.
	// `Scene.static_changed` sets both; `render/lightmap.c3` clears them.
	bool lightmap_dirty;
	bool lightmap_seed;

	// `visible` is this node's own flag; `world_visible` is it AND every
	// ancestor's, resolved in the same walk that builds the world matrices.
	// Three.js hides a whole subtree by hiding its root, and a flat scan of the
	// node pool cannot see that on its own.
	bool visible;
	bool world_visible;
	bool dirty;

	// Resolved cull volume slot + 1 inherited down the hierarchy, or 0 for none.
	char cull_volume;
	// Cull volume slot + 1 anchored on this node itself, or 0 for none.
	char own_cull_volume;
	// Opt this node and its subtree out of any ancestor cull volume.
	bool cull_exempt;
	// Last selected LOD tier (0 = base mesh, 1..MAX_LOD_LEVELS = chain entry) for hysteresis.
	char last_lod;
	// Max camera distance in metres (0 = unlimited) for camera and off-camera shadow culling.
	float cull_distance;
	float shadow_cull_distance;
	// Cached conservative world draw box (own mesh + skin/soft/margin) and subtree union.
	collision::Aabb3 cull_box;
	collision::Aabb3 subtree_box;
	uint subtree_drawables;
	bool has_cull_box;
	bool has_subtree_box;
	bool subtree_dirty;
	bool subtree_has_cull_exempt;
	bool subtree_has_caster;
	bool subtree_has_soft;
	bool subtree_has_occluder;
	// Software occluder definition attached to this node (NONE when not an occluder).
	OccluderKind occluder_kind;
	collision::Aabb3 occluder_box;
	float occluder_inset;
	bool occluder_custom_box;

	<*
	 Whether this node is collision geometry.

	 The flag that says a drawable is only a drawable. Every mesh in the query
	 index is swept against, so without it a pickup lying on a path is a bollard
	 and a field of grass is a fence; `trigger: true` does not help, because that
	 is a *physics* property and a sweep never sees a body. The alternative is
	 two nodes — the thing you can see and an invisible volume beside it — which
	 is tolerable for one pickup and silly for a hundred tufts.

	 On by default, because the surprising answer is a wall walked through rather
	 than a pickup that blocks. Not inherited, unlike `visible`: it describes one
	 piece of geometry rather than a subtree, and a script hiding a whole
	 character from one sweep wants `IgnoreSet`, which is per call.

	 `Scene.set_collides` is the only writer, and it drops the query index — this
	 is filed out at build time rather than tested at answer time, so changing it
	 is a rebuild. Right for a flag set when a level is authored, wrong for one
	 toggled per frame.
	*>
	bool collides;

	<*
	 Whether this node is collision geometry and *nothing else* — in every query
	 and in no draw.

	 The other half of `collides`, and the reason an implicit shape can exist
	 here at all. A `KHR_implicit_shapes` box on a barrel is a collider with no
	 triangles, and a node that draws nothing is queried by nothing — so the
	 importer gives the shape a low-poly proxy mesh and sets this, and
	 `build_draw_list` steps over the node while `rebuild_query_index` files it.

	 `visible = false` is not the same thing and cannot stand in for it:
	 `query_node` skips an invisible node at answer time, which is exactly the
	 behaviour a hidden character wants and exactly the wrong one here.

	 Off by default, and only `Assets.flatten` and `Scene.set_collision_only`
	 turn it on. A node with no mesh is unaffected — it was in neither list to
	 begin with.
	*>
	bool collision_only;

	<*
	 Whether this node stands in a mover's way.

	 The half of `collides` a character needs turned off and its picking needs
	 kept. Off, the node is still in the query index — a raycast, a pick and
	 `query.sphere` still find it — but no sweep gathers its triangles: not a
	 capsule sweep, not `moveAndSlide`, not the nav bake and not the sweep that
	 pulls a nav path tight. Without it a character standing on a route was a
	 wall across it, and a character asking for a path from where it stood
	 blocked its own first step, so every path it asked for came back empty.

	 Tested where triangles are gathered rather than filed out of the index,
	 because the index is the thing a pick still needs. So unlike `collides`
	 it costs no rebuild, and a script may toggle it as often as it likes.

	 On by default. Not inherited, for `collides`' reason.
	*>
	bool blocks;

	<*
	 The `KHR_physics_rigid_bodies` block this node was placed from — an index into
	 that asset's `bodies` — or -1.

	 Recorded at placement by `instantiate({ physics: true })`, on the node that
	 carries the collider: the drawing for a mesh or hull, each copy of an
	 instanced node, the node itself for a shape. It is what `scene.export` writes
	 back, since a level with nothing moving has no solver bodies to read.
	*>
	AssetId file_body_asset;
	int file_body;

	// Slot bookkeeping. `generation` is bumped when the slot is reused, which is
	// what makes a stale NodeId detectable rather than silently valid.
	uint generation;
	bool alive;
}

<*
 The local transform, scale-first.

 `Matrix4x4.translate`/`mul`/`scale` all post-multiply, so this chain reads left
 to right as T·R·S and applies right to left to a vertex: scaled, then rotated,
 then moved. Any other order makes a rotated non-uniform scale shear, which looks
 like a broken mesh rather than a wrong multiply.
*>
fn Matrix4f Node.local_matrix(&self) => trs(self.position, self.rotation, self.scale);

// Translation, rotation and scale composed as T·R·S — see `Node.local_matrix`.
fn Matrix4f trs(Vec3 position, Quaternionf rotation, Vec3 scale)
{
	return matrix::IDENTITY4{float}.translate(position).mul(rotation.to_matrix()).scale(scale);
}

<*
 Three.js's default Euler order, XYZ, as a quaternion.

 The order is a promise this API makes, not a detail: `rotation.x` followed by
 `rotation.y` composing the other way round is a rotation that looks right at 90°
 and wrong everywhere else. `std::math::quaternion::from_euler` exists and is
 deliberately not used — it documents itself as ZYX, the opposite composition,
 and would silently disagree with every Three.js snippet an agent pastes in.

 XYZ names the *intrinsic* order, so the composed rotation is `Rx · Ry · Rz` and
 the Z rotation is the one a vertex meets first.
 `euler_order_survived_the_quaternion` in `scene_test` compares numerically
 against the exact `rotate_x().rotate_y().rotate_z()` chain.
*>
fn Quaternionf quat_from_euler(Vec3 euler)
{
	// Half angles: a quaternion rotates by twice its own angle.
	float cos_x = math::cos(euler.x * 0.5f);
	float sin_x = math::sin(euler.x * 0.5f);
	float cos_y = math::cos(euler.y * 0.5f);
	float sin_y = math::sin(euler.y * 0.5f);
	float cos_z = math::cos(euler.z * 0.5f);
	float sin_z = math::sin(euler.z * 0.5f);

	return {
		sin_x * cos_y * cos_z + cos_x * sin_y * sin_z,
		cos_x * sin_y * cos_z - sin_x * cos_y * sin_z,
		cos_x * cos_y * sin_z + sin_x * sin_y * cos_z,
		cos_x * cos_y * cos_z - sin_x * sin_y * sin_z,
	};
}

<*
 The other direction: a quaternion as XYZ Euler angles, for handing a rotation
 to JavaScript.

 Deliberately the only place that converts backwards, and it exists for one
 reason: `asset.instantiate()` builds `Object3D`s, an `Object3D`'s `rotation` is
 an Euler triple, and a glTF node's rotation is a quaternion. Nothing on the host
 round-trips through this.

 The decomposition is not unique and does not need to be. `quat_from_euler` of
 what this returns reproduces the *rotation*, which is what anything downstream
 can observe; the individual angles are one of several triples naming it, and at
 the singularity — pitch at ±90°, where X and Z become the same axis — the split
 between them is arbitrary. Three.js resolves it the same way, giving the whole
 turn to X.

 Via the matrix rather than directly from the components, because that is the
 form in which the singularity is a single readable comparison instead of three.
*>
fn Vec3 euler_from_quat(Quaternionf rotation)
{
	Matrix4f m = rotation.to_matrix();

	// Column-major, so `m13` — row 1, column 3 — is element 8. The quaternion's
	// own `to_matrix` and Three.js's agree element for element, which is what
	// makes the case analysis below transplantable.
	float m13 = m.m[8];
	float y   = math::asin(m13 < -1.0f ? -1.0f : (m13 > 1.0f ? 1.0f : m13));

	if (math::abs(m13) < 0.9999999f)
	{
		return { math::atan2(-m.m[9], m.m[10]), y, math::atan2(-m.m[4], m.m[0]) };
	}
	return { math::atan2(m.m[6], m.m[5]), y, 0 };
}

// A rotation of nothing. Named because `{ 0, 0, 0, 1 }` at a call site is the
// kind of literal that gets typed as `{ 0, 0, 0, 0 }` once and then normalizes
// to garbage.
const Quaternionf NO_ROTATION = { 0, 0, 0, 1 };

// White, and the same argument: `Node.color` multiplies albedo, so the identity
// is four ones and a zeroed struct literal is a node that draws black.
const float[4] NO_TINT = { 1, 1, 1, 1 };

<*
 Where this node ended up, in world space. Valid after
 `Scene.update_world_matrices`.
*>
fn Vec3 Node.world_position(&self) => translation_of(self.world);

// The translation column of a column-major 4x4.
fn Vec3 translation_of(Matrix4f m) => { m.m[12], m.m[13], m.m[14] };

// The upper-left 3x3 of a column-major 4x4: its linear part, translation left out.
fn Matrix3f linear_part(Matrix4f m)
{
	return { .m = { m.m[0], m.m[1], m.m[2], m.m[4], m.m[5], m.m[6], m.m[8], m.m[9], m.m[10] } };
}

// The determinant of the linear part, whose sign says whether the matrix flips winding.
fn float linear_determinant(Matrix4f m) => linear_part(m).determinant();

<*
 The matrix a normal has to be transformed by: the inverse transpose of the
 world matrix's linear part.

 Not the upper 3x3 of the world matrix, which is the shortcut that renders fine
 and lights wrong. That is only correct for rotation and uniform scale, and the
 API deliberately allows `scale.set(1, 2, 1)` — under which normals are no longer
 perpendicular to the surface and a stretched object is lit as though it were
 not. Nothing about that reads as an error: the geometry is the right shape and
 the shading is subtly wrong.

 `std::math::matrix` has no `inverse`, so this is `adjoint / determinant`, whose
 transpose is what a normal wants. A singular linear part — any scale component
 of zero — has no inverse and falls back to identity rather than to NaNs that
 would propagate into the colour.
*>
fn Matrix4f normal_matrix(Matrix4f world)
{
	Matrix3f linear = linear_part(world);

	float det = linear.determinant();
	if (math::abs(det) < 1e-8f) return matrix::IDENTITY4{float};

	Matrix3f adjugate          = linear.adjoint();
	Matrix3f inverse_transpose = adjugate.transpose();
	inverse_transpose = inverse_transpose * (1.0f / det);

	float volume_scale = math::pow(math::abs(det), 1.0f / 3.0f);
	float[<9>] n = inverse_transpose.m;
	return {
		.m = {
			n[0],
			n[1],
			n[2],
			0,
			n[3],
			n[4],
			n[5],
			0,
			n[6],
			n[7],
			n[8],
			0,
			0,
			0,
			0,
			// Volume scale |det(linear)|^(1/3), read by shaders/mesh.shady as Surface.scale.
			volume_scale,
		}
	};
}

<*
 The inverse of a world matrix, for taking a ray from world space into an
 instance's own space (`scene/pick.c3`).

 `std::math::matrix` stops at `adjoint` and `determinant`, and the inverse is
 their quotient. A singular matrix returns identity — a raycast against a
 zero-scaled instance should miss, not produce NaN coordinates that compare false
 against every subsequent hit and silently win.
*>
fn Matrix4f invert(Matrix4f m)
{
	float det = m.determinant();
	if (math::abs(det) < 1e-12f) return matrix::IDENTITY4{float};
	Matrix4f adjugate = m.adjoint();
	return adjugate * (1.0f / det);
}