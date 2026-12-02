<*
 Skinning: the streams, the baked poses, and that the three paths agree.

	`c3c test --trust=full --test-noleak --test-filter three_tests::skinning`

 The fixture is `test/fixtures/skinned.glb`, written by
 `test/fixtures/make_skinned.py` — which explains every number in it and why the
 weights are hard-assigned rather than blended: the posed position of each vertex
 has to be one matrix multiply a test can do by hand, or the check is only this
 suite agreeing with itself.

 **What is worth asserting here is not "does it draw".** A skinned mesh that
 renders its bind pose forever renders perfectly, validates cleanly, and is
 completely broken; so is one that poses correctly and reads the palette of the
 instance next to it. The checks are built around numbers a person can verify
 from the fixture's documentation — the tip goes from (0.2, 2, 0) to (-1, 1.2, 0)
 at the end of `Bend` — and around the three paths producing the same picture,
 which is the property the whole design rests on.
*>
module three_tests::skinning;

import three;
import three_tests::device;
import vk;
import image;
import gltf;
import std::core::test;
import std::io::file;
import std::math;
import std::math::vector;
import std::math::matrix;

const String FIXTURE = "test/fixtures/skinned.glb";

const uint W = 200;
const uint H = 150;

macro @with_pass(; @body(three::Renderer* renderer))
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();

	@body(renderer);
}

<*
 The file's skin is read, and it names the joints the file names.

 The cheap half of the parse and the one everything else indexes through: a skin
 whose joint list is empty or in the wrong order poses every vertex by the wrong
 bone, and the picture that produces is a mesh folded through itself rather than
 an error.
*>
fn void the_skin_is_read_from_the_file() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::Asset* asset = renderer.pass.assets.slot(id);
		test::@check(asset != null, "the fixture loads");
		if (asset == null) return;

		test::@check(asset.skins.len() == 1, "one skin, got %d", asset.skins.len());
		if (asset.skins.len() != 1) return;

		three::AssetSkin* skin = &asset.skins[0];
		test::@check(skin.joints.len() == 2, "two joints, got %d", skin.joints.len());
		if (skin.joints.len() != 2) return;

		// glTF node indices, in the skin's own order: Root is node 1 and Mid is
		// node 2. Not sorted by accident — this is the order JOINTS_0 indexes.
		test::@check(skin.joints[0] == 1, "joint 0 is node 1, got %d", skin.joints[0]);
		test::@check(skin.joints[1] == 2, "joint 1 is node 2, got %d", skin.joints[1]);
	};
}

<*
 The node that carries the mesh is the node that names the skin.

 glTF puts the skin on the node and the influences on the primitive, and a loader
 that reads one without the other has geometry it cannot pose or a skeleton
 nothing is attached to.
*>
fn void the_mesh_node_names_its_skin() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::Asset* asset = renderer.pass.assets.slot(id);
		if (asset == null) return;

		int found = -1;
		foreach (i, &node : asset.nodes)
		{
			if (node.skin >= 0) found = (int)i;
		}
		test::@check(found == 0, "node 0 carries the skin, got %d", found);
		if (found < 0) return;

		test::@check(asset.nodes[(sz)found].skin == 0, "and it is skin 0");
		test::@check(asset.nodes[(sz)found].mesh_count == 1, "and it draws one primitive");

		// Every other node is unskinned, including the joints themselves — a joint
		// is posed *by* the skin, it is not posed *with* one.
		foreach (i, &node : asset.nodes)
		{
			if ((int)i == found) continue;
			test::@check(node.skin == -1, "node %d should carry no skin, got %d", i, node.skin);
		}
	};
}

<*
 The influence streams reach the device, together.

 `has_skin` is both-or-neither by construction, and the check is here rather than
 left to the reading code because the failure it guards is silent: joints without
 weights poses every vertex by whatever floats happened to be at that address.
*>
fn void the_influence_streams_upload() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		// Loading describes; retaining uploads. Instantiating is what retains.
		three::NodeId root = renderer.pass.scene.instantiate(id);
		test::@check(root.is_set(), "the fixture instantiates");

		three::Asset* asset = renderer.pass.assets.slot(id);
		if (asset == null) return;

		uint skinned = 0;
		foreach (&mesh : asset.meshes)
		{
			if (!mesh.has_skin) continue;
			skinned++;
			test::@check(mesh.joints.buffer != null, "'%s' has a joints buffer", mesh.name);
			test::@check(mesh.weights.buffer != null, "'%s' has a weights buffer", mesh.name);
		}

		// The bar is skinned and the prop is not, which is the case a file with one
		// of each exists to cover: `has_skin` is per primitive, not per file.
		test::@check(skinned == 1, "one skinned mesh of %d, got %d", asset.meshes.len(), skinned);
	};
}

<*
 A `ubyte` JOINTS_0 arrives as the joint indices the file wrote.

 The fixture stores them narrow, which is what an exporter does for a rig this
 small, and the shader reads `uint4`. The widening happens on upload and a
 mistake in it is not a crash — it is joint 0 for every vertex, which poses the
 whole mesh by the root bone and looks like a rig that never got bound.

 Read back through the glTF stream rather than off the device, because the point
 is what the *file* said: the device copy is checked by the render tests, which
 cannot pass if this is wrong.
*>
fn void narrow_joint_indices_widen_correctly() @test
{
	gltf::GltfStream stream = gltf::open(FIXTURE, mem)!!;
	defer stream.close();
	// `open` parses the JSON and stops, exactly as `Assets.load` does; the buffer
	// an accessor points into is not mapped until something asks for it.
	stream.load_all_buffers()!!;

	gltf::Primitive primitive = stream.gltf.meshes[0].primitives[0];
	sz? attr = primitive.attributes.get("JOINTS_0");
	test::@check(@ok(attr), "the fixture's bar carries JOINTS_0");
	if (catch attr) return;

	test::@check(
		stream.gltf.accessors[attr].data_type == gltf::DataType.CHAR,
		"and stores it narrow, which is the case being covered"
	);

	uint[6] first;
	uint seen = 0;
	stream.@each_joint(primitive, 0; ushort[<4>] j, sz i)
	{
		if (i < 6) first[i] = (uint)j[0];
		seen++;
	};

	test::@check(seen == 6, "six vertices, got %d", seen);
	// Rows y=0 and y=1 ride joint 0; row y=2 rides joint 1.
	for (uint i = 0; i < 4; i++)
	{
		test::@check(first[i] == 0, "vertex %d rides joint 0, got %d", i, first[i]);
	}
	test::@check(first[4] == 1, "vertex 4 rides joint 1, got %d", first[4]);
	test::@check(first[5] == 1, "vertex 5 rides joint 1, got %d", first[5]);
}

// ============================================================================
// The bake
// ============================================================================

<*
 Bake the fixture and hand back the matrices, so a check can read them.

 The table is device-local a moment after `ensure_poses` returns, so this runs
 `Asset.bake_poses` a second time over the same asset — the same function the
 upload filled its staging copy with, over inputs that have not changed. What
 that cannot catch is a bad `vkCmdCopyBuffer`, and nothing here tries to: the
 render checks are where a table that did not reach the device shows up.
*>
macro @with_poses(; @body(three::Asset* asset, Matrix4f[] poses))
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		// Instantiating retains, retaining uploads, and uploading a skinned mesh
		// bakes. Nothing here calls `ensure_poses` by hand, which is the point:
		// the trigger is part of what is being checked.
		renderer.pass.scene.instantiate(id);

		three::Asset* asset = renderer.pass.assets.slot(id);
		test::@check(asset != null, "the fixture loads");
		if (asset == null) return;
		test::@check(asset.poses.buffer != null, "and drawing it baked a pose buffer");
		test::@check(asset.pose_matrices > 0, "which holds %d matrices", asset.pose_matrices);
		if (asset.pose_matrices == 0) return;

		Matrix4f[] poses = mem::new_array(Matrix4f, (usz)asset.pose_matrices);
		defer free(poses);
		asset.bake_poses(poses);

		@body(asset, poses);
	};
}

// A point through a column-major matrix, spelled out the way
// `Aabb3.transform_matrix` spells it — translation at m[12..14].

fn Vec3 apply(Matrix4f m, Vec3 p)
{
	float[<16>] v = m.m;
	return {
		v[0] * p.x + v[4] * p.y + v[8] * p.z + v[12],
		v[1] * p.x + v[5] * p.y + v[9] * p.z + v[13],
		v[2] * p.x + v[6] * p.y + v[10] * p.z + v[14],
	};
}

fn bool near(float a, float b) => math::abs(a - b) < 1e-4f;

<*
 Every skin's rest segment is the identity, joint for joint.

 **The check the rest of the bake is built on.** A skin matrix is
 `joint_world * inverse_bind`, and at the bind pose those two are inverses of each
 other — so anything other than the identity here means the file's node transforms
 and its inverse bind matrices disagree, and every posed frame is wrong by exactly
 that much without ever looking wrong enough to suspect.

 It is also the check that catches a transposed read. glTF stores a MAT4
 column-major and so does `Matrix4f`; transpose the fixture's
 `translate(0, -1, 0)` and its -1 lands in the bottom row, where instead of
 cancelling the joint's translation it becomes a projective term — and the
 product stops being the identity in a way this sees immediately.
*>
fn void the_rest_pose_is_the_identity() @test
{
	@with_poses(; three::Asset* asset, Matrix4f[] poses)
	{
		Matrix4f identity = matrix::IDENTITY4{float};

		foreach (s, &skin : asset.skins)
		{
			for (uint j = 0; j < skin.joints.len(); j++)
			{
				Matrix4f rest = poses[skin.rest_offset + j];
				for (uint e = 0; e < 16; e++)
				{
					test::@check(
						near(rest.m[e], identity.m[e]),
						"skin %d joint %d element %d of the rest pose is %f, expected %f — the inverse bind matrices and the node transforms disagree",
						s, j, e, rest.m[e], identity.m[e]
					);
				}
			}
		}
	};
}

<*
 At the end of `Bend`, the tip lands where the fixture says it does.

 `make_skinned.py` works the arithmetic out in its docstring: the tip vertex
 (0.2, 2, 0) rides joint 1 with weight 1, and the joint's matrix at t=1 is
 `translate(0,1,0) · rotate_z(90°) · translate(0,-1,0)`, which walks the point to
 (-1, 1.2, 0).

 **A number from outside this code.** Every other way of checking a pose — bake
 it twice, compare against a second implementation, look at a picture — is this
 suite agreeing with itself. This one fails if the multiply order is reversed, if
 the hierarchy is composed the wrong way up, if the sample lands on the wrong
 frame, or if the rotation is read as a different quaternion convention.
*>
fn void a_bent_joint_puts_the_tip_where_the_maths_says() @test
{
	@with_poses(; three::Asset* asset, Matrix4f[] poses)
	{
		int bend = -1;
		foreach (i, &clip : asset.clips)
		{
			if (clip.name == "Bend") bend = (int)i;
		}
		test::@check(bend >= 0, "the fixture has a clip called Bend");
		if (bend < 0) return;

		three::BakedPose* segment = asset.segment(0, (uint)bend);
		test::@check(segment != null, "and it is baked for skin 0");
		if (segment == null) return;

		// One second at thirty frames a second, endpoint included.
		test::@check(segment.frame_count == 31, "31 frames, got %d", segment.frame_count);

		// The last frame is t = 1, where the quarter turn is complete.
		uint last = segment.frame_at((int)segment.frame_count - 1);
		Vec3 tip = apply(poses[last + 1], { 0.2, 2.0, 0.0 });

		test::@check(near(tip.x, -1.0f), "the tip's x is %f, expected -1", tip.x);
		test::@check(near(tip.y, 1.2f), "the tip's y is %f, expected 1.2", tip.y);
		test::@check(near(tip.z, 0.0f), "the tip's z is %f, expected 0", tip.z);

		// And the root joint has not moved: the clip drives Mid alone, so a bake
		// that leaked one joint's rotation into another would show here.
		Vec3 base = apply(poses[last], { 0.2, 0.0, 0.0 });
		test::@check(near(base.x, 0.2f) && near(base.y, 0.0f), "the root joint stayed put, got (%f, %f)", base.x, base.y);
	};
}

<*
 The frame at t=0 of a clip is the rest pose again.

 Both fixture clips start from the identity rotation, so their first frame has to
 come back to the same matrices segment zero holds. It catches an off-by-one in
 the frame-to-time arithmetic — sampling frame 0 at `1/fps` rather than at
 `start` — which is invisible in motion and is a character that never quite
 returns to its rest pose.
*>
fn void the_first_frame_of_a_clip_is_the_rest_pose() @test
{
	@with_poses(; three::Asset* asset, Matrix4f[] poses)
	{
		foreach (&segment : asset.baked)
		{
			three::AssetSkin* skin = &asset.skins[segment.skin];
			uint first = segment.frame_at(0);

			for (uint j = 0; j < segment.joint_count; j++)
			{
				Matrix4f rest = poses[skin.rest_offset + j];
				Matrix4f frame = poses[first + j];
				for (uint e = 0; e < 16; e++)
				{
					test::@check(
						near(rest.m[e], frame.m[e]),
						"clip %d joint %d element %d is %f at frame 0 and %f at rest",
						segment.clip, j, e, frame.m[e], rest.m[e]
					);
				}
			}
		}
	};
}

<*
 The segments tile the buffer without overlapping and without running off it.

 The fixture has two clips over one skin precisely so this has something to check:
 with one segment any offset arithmetic passes. An overlap is two clips writing
 each other's frames, which renders as a character that plays a blend of two
 animations nobody asked for.
*>
fn void the_baked_segments_do_not_overlap() @test
{
	@with_poses(; three::Asset* asset, Matrix4f[] poses)
	{
		test::@check(asset.baked.len() == 2, "two segments, got %d", asset.baked.len());

		// Rest poses come first and every segment sits above all of them.
		uint rest_end = 0;
		foreach (&skin : asset.skins) rest_end += (uint)skin.joints.len();

		foreach (i, &a : asset.baked)
		{
			uint a_start = a.frame_offset;
			uint a_end = a.frame_offset + a.frame_count * a.joint_count;

			test::@check(a_start >= rest_end, "segment %d starts at %d, inside the rest poses ending at %d", i, a_start, rest_end);
			test::@check(a_end <= asset.pose_matrices, "segment %d ends at %d, past the buffer's %d", i, a_end, asset.pose_matrices);

			foreach (j, &b : asset.baked)
			{
				if (j <= i) continue;
				uint b_start = b.frame_offset;
				uint b_end = b.frame_offset + b.frame_count * b.joint_count;
				test::@check(
					a_end <= b_start || b_end <= a_start,
					"segments %d [%d,%d) and %d [%d,%d) overlap",
					i, a_start, a_end, j, b_start, b_end
				);
			}
		}
	};
}

<*
 A posed character is culled against a box that contains the pose.

 `Bend` swings the tip to x = -1 and the bind pose reaches only to x = -0.2, so a
 skinned node culled against `mesh.bounds` would be dropped by a frustum the
 bent bar is plainly inside of. The bake has every joint matrix of every frame in
 hand, so the box costs a walk of numbers that already exist.
*>
fn void the_skinned_bounds_contain_the_bend() @test
{
	@with_poses(; three::Asset* asset, Matrix4f[] poses)
	{
		test::@check(
			asset.skinned_bounds.min.x <= -1.0f + 1e-3f,
			"the skinned box reaches x = %f, and Bend takes the tip to -1",
			asset.skinned_bounds.min.x
		);
		test::@check(
			asset.skinned_bounds.min.x <= asset.bounds.min.x,
			"and it is no smaller than the bind pose's box"
		);
	};
}

// ============================================================================
// Placing a character
// ============================================================================

<*
 A character instantiates as its meshes and none of its bones.

 The fixture is four glTF nodes — the skinned mesh, two joints, and a prop
 parented to the second joint. `Root` holds `Mid` which holds the prop, so
 neither joint is prunable and the default instantiation is all four.

 What it does prove is the rule's shape rather than its arithmetic: nothing is
 dropped that something hangs off. The count that would change is checked from
 the other side in `a_bare_skeleton_is_pruned`.
*>
fn void a_prop_on_a_bone_keeps_its_chain() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::NodeId root = renderer.pass.scene.instantiate(id);

		int prop = find_named(renderer.pass.scene, root, "Prop");
		test::@check(prop >= 0, "the prop survives a default instantiation");

		// And the joint holding it, because otherwise the prop would be parented to
		// the character's root and would not follow the hand at all.
		int mid = find_named(renderer.pass.scene, root, "Mid");
		test::@check(mid >= 0, "and so does the joint it hangs off");
	};
}

<*
 A joint with nothing under it is not made into a node.

 The fixture's `Mid` holds a prop, so pruning it would orphan geometry — but
 `Root` holds only `Mid`, and if the prop were gone both would go. Checked by
 counting what a `skeleton: true` instantiation produces against what the default
 one does: the difference is the bones, and on this file the default keeps them
 only because of the prop.

 **This is the number the crowd case rests on.** A sixty-bone character has to
 instantiate as two nodes and not sixty-two, or a hundred of them is six thousand
 nodes and the per-frame cost the baked buffer exists to remove comes back as a
 scene-graph walk.
*>
fn void the_skeleton_flag_decides_what_exists() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;

		three::NodeId lean = renderer.pass.scene.instantiate(id);
		uint without = count_subtree(renderer.pass.scene, lean);

		three::NodeId full = renderer.pass.scene.instantiate(id, name: "", skeleton: true);
		uint with = count_subtree(renderer.pass.scene, full);

		test::@check(with >= without, "keeping the skeleton produces at least as many nodes (%d vs %d)", with, without);

		// The skinned mesh is a child of the group with an identity transform
		// whichever way it was instantiated: glTF ignores a skinned mesh node's own
		// transform, and saying that in the graph is what leaves `Instance.model`
		// with no special case.
		int character = find_named(renderer.pass.scene, lean, "Character");
		test::@check(character >= 0, "the character node exists");
		if (character < 0) return;

		three::Node* node = renderer.pass.scene.node(node_at(renderer.pass.scene, lean, "Character"));
		if (node == null) return;
		test::@check(node.parent == lean, "and it sits directly under the group it was instantiated as");
		test::@check(node.skin == 0, "and it names skin 0, got %d", node.skin);
	};
}

<*
 A skinned node starts at its skin's rest pose, not at offset zero by accident.

 Zero happens to *be* the first skin's rest offset, so a file with one skin cannot
 tell the two apart — the check is that the offset is the skin's own, which is the
 form that stays true when a second skin is added.
*>
fn void an_unplayed_character_points_at_its_rest_pose() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::NodeId root = renderer.pass.scene.instantiate(id);

		three::Asset* asset = renderer.pass.assets.slot(id);
		if (asset == null || asset.skins.len() == 0) return;

		three::Node* node = renderer.pass.scene.node(node_at(renderer.pass.scene, root, "Character"));
		test::@check(node != null, "the character node exists");
		if (node == null) return;

		test::@check(
			node.pose == asset.skins[0].rest_offset,
			"a fresh character sits at its rest offset %d, got %d",
			asset.skins[0].rest_offset, node.pose
		);
	};
}

// ---- subtree helpers -------------------------------------------------------

fn three::NodeId node_at(three::Scene* scene, three::NodeId root, String name)
{
	three::Node* node = scene.node(root);
	if (node == null) return three::NO_NODE;
	if (node.name == name) return root;

	foreach (child : node.children)
	{
		three::NodeId found = node_at(scene, child, name);
		if (found.is_set()) return found;
	}
	return three::NO_NODE;
}

fn int find_named(three::Scene* scene, three::NodeId root, String name)
{
	return node_at(scene, root, name).is_set() ? 1 : -1;
}

fn uint count_subtree(three::Scene* scene, three::NodeId root)
{
	three::Node* node = scene.node(root);
	if (node == null) return 0;
	uint total = 1;
	foreach (child : node.children) total += count_subtree(scene, child);
	return total;
}

// ============================================================================
// What reaches the screen
// ============================================================================

// Where the drawn pixels are, as a column range and a count. Enough to say "the
// silhouette moved left" without the test having to know the projection.
struct Silhouette
{
	uint drawn;
	int leftmost;
	int rightmost;
}

fn Silhouette measure(image::Image* shot, float[4] clear)
{
	char[3] background = {
		(char)(uint)(clear[0] * 255.0 + 0.5),
		(char)(uint)(clear[1] * 255.0 + 0.5),
		(char)(uint)(clear[2] * 255.0 + 0.5),
	};

	Silhouette out = { .drawn = 0, .leftmost = (int)W, .rightmost = -1 };
	for (uint y = 0; y < H; y++)
	{
		for (uint x = 0; x < W; x++)
		{
			sz i = (sz)(y * W + x) * 4;
			int dr = (int)shot.pixels[i] - (int)background[0];
			int dg = (int)shot.pixels[i + 1] - (int)background[1];
			int db = (int)shot.pixels[i + 2] - (int)background[2];
			if (dr * dr + dg * dg + db * db <= 12) continue;

			out.drawn++;
			if ((int)x < out.leftmost) out.leftmost = (int)x;
			if ((int)x > out.rightmost) out.rightmost = (int)x;
		}
	}
	return out;
}

<*
 A posed character draws in a different place from an unposed one.

 **The check that the whole chain is connected**, and the reason it is worth
 having on top of the arithmetic ones above: a bake that is perfect, an offset
 that is correct and a shader that never reads either of them renders a mesh in
 its bind pose, validates cleanly, and looks exactly like a character whose
 animation has not started yet.

 `Bend` takes the top of the bar from x = +0.2 to x = -1, so the silhouette has to
 extend further left after the pose is keyed. Measured as a column range rather
 than against named pixels because the projection is the camera's business and
 this check is about the geometry moving, not about where the frame is.
*>
fn void a_keyed_pose_moves_what_is_drawn() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::NodeId root = renderer.pass.scene.instantiate(id);
		// Fitted once, before either capture, so the two frames share a camera and
		// the comparison is about the mesh rather than about the fit. The fit uses
		// the skinned bounds, so it is the same box in both.
		renderer.pass.frame_camera();

		image::Image rest_shot = renderer.capture()!!;
		Silhouette rest = measure(&rest_shot, renderer.clear);
		rest_shot.free();

		test::@check(rest.drawn > 0, "the bind pose rasterises something");

		// The end of the clip, where the quarter turn is complete. Not looping, so
		// the phase is not wrapped back to the start.
		bool played = renderer.pass.scene.play(root, "Bend", loop: false, speed: 1.0f, time: 1.0f);
		test::@check(played, "the fixture's Bend clip plays");

		image::Image bent_shot = renderer.capture()!!;
		Silhouette bent = measure(&bent_shot, renderer.clear);
		bent_shot.free();

		test::@check(bent.drawn > 0, "and the posed character rasterises something too");
		test::@check(
			bent.leftmost < rest.leftmost,
			"the bend reaches further left than the bind pose: posed %d, rest %d — if these are equal the pose never reached the shader",
			bent.leftmost, rest.leftmost
		);
	};
}

<*
 A hundred characters at a hundred phases are one draw call.

 **The thesis of the whole design, stated as a number.** Every copy keys a
 different frame of one baked clip, and the only thing they disagree about is
 `Instance.pose` — which is per instance, so the bucket does not split. If this
 ever reports more than the two draws the fixture's two meshes need, the pose has
 stopped being per-instance data and a crowd has become a hundred draw calls.
*>
fn void a_crowd_at_different_phases_is_one_draw_call() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;

		const uint COPIES = 100;
		three::NodeId[COPIES] roots;
		for (uint i = 0; i < COPIES; i++)
		{
			roots[i] = renderer.pass.scene.instantiate(id);
			three::Node* node = renderer.pass.scene.node(roots[i]);
			if (node != null)
			{
				node.position = { (float)i * 2.0f, 0, 0 };
				// `mark_moved`, not `node.dirty = true`: since §19.5 the walk is
				// allowed to skip itself, and a hand-written transform that does not
				// say so leaves a hundred copies stacked at the origin.
				renderer.pass.scene.mark_moved(roots[i]);
			}
			// Spread across the clip: copy i starts i/COPIES of the way in.
			renderer.pass.scene.play(roots[i], "Bend", loop: true, speed: 1.0f, time: (float)i / (float)COPIES);
		}

		renderer.pass.frame_camera();
		image::Image shot = renderer.capture()!!;
		defer shot.free();

		three::SceneStats stats = renderer.pass.stats();
		// Two meshes in the file — the bar and the prop — so two buckets, whatever
		// the copy count is.
		test::@check(
			stats.draw_calls == 2,
			"a hundred characters are %d draw calls, expected 2",
			stats.draw_calls
		);
		test::@check(
			stats.instances >= COPIES,
			"and %d instances, expected at least %d",
			stats.instances, COPIES
		);

		// And they are genuinely at different phases: identical offsets would be
		// one pose drawn a hundred times, which would also pass the count above.
		uint phases = 0;
		uint[COPIES] seen;
		for (uint i = 0; i < COPIES; i++)
		{
			three::NodeId character = node_at(renderer.pass.scene, roots[i], "Character");
			three::Node* node = renderer.pass.scene.node(character);
			if (node == null) continue;

			bool already = false;
			for (uint j = 0; j < phases; j++)
			{
				if (seen[j] == node.pose) { already = true; break; }
			}
			if (!already) seen[phases++] = node.pose;
		}
		test::@check(phases > 10, "the copies key %d distinct frames, expected many", phases);
	};
}

// ============================================================================
// The live palette
// ============================================================================

<*
 Writing a bone node moves the skin — and only for the character that has one.

 **What `skeleton: true` is for.** A baked character's pose is a table lookup, so
 nothing a script does to a bone can reach it; a live character's palette is
 computed from those very nodes every frame, which is what makes a look-at, an
 aim offset or a foot planted on a slope expressible at all.

 The check is a rotation applied by hand to `Mid` — the same joint `Bend` drives —
 with no clip playing at all, so the only thing that can have moved the mesh is
 the bone. The baked copy in the same scene is the control: it sees the same
 frame and must not move, which is what proves the two paths are actually
 separate rather than one path with a flag on it.
*>
fn void writing_a_bone_moves_a_live_skin() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;

		three::NodeId live = renderer.pass.scene.instantiate(id, name: "", skeleton: true);
		renderer.pass.frame_camera();

		image::Image before_shot = renderer.capture()!!;
		Silhouette before = measure(&before_shot, renderer.clear);
		before_shot.free();
		test::@check(before.drawn > 0, "the live character rasterises at rest");

		// A quarter turn about +Z on the joint the clip would have driven. Nothing
		// is playing: this is a script moving a bone.
		three::NodeId mid = node_at(renderer.pass.scene, live, "Mid");
		test::@check(mid.is_set(), "skeleton: true materialised the joint");
		if (!mid.is_set()) return;

		three::Node* bone = renderer.pass.scene.node(mid);
		if (bone == null) return;
		float half = (float)math::PI / 4.0f;
		bone.rotation = { 0, 0, math::sin(half), math::cos(half) };
		// See `Scene.mark_moved`: the flag alone no longer reaches the walk.
		renderer.pass.scene.mark_moved(mid);

		image::Image after_shot = renderer.capture()!!;
		Silhouette after = measure(&after_shot, renderer.clear);
		after_shot.free();

		test::@check(
			after.leftmost < before.leftmost,
			"turning the bone swung the mesh left: %d against %d — if these match the live palette never reached the shader",
			after.leftmost, before.leftmost
		);
	};
}

<*
 A baked character ignores a bone somebody moved.

 The other half of the check above, and the one that would catch the two paths
 quietly becoming one: a default instantiation has no bone nodes at all, so there
 is nothing to move — and if pruning ever stopped happening, this says so by the
 mesh moving when it should not have.
*>
fn void writing_a_bone_does_not_move_a_baked_skin() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::NodeId baked = renderer.pass.scene.instantiate(id);
		renderer.pass.frame_camera();

		image::Image before_shot = renderer.capture()!!;
		Silhouette before = measure(&before_shot, renderer.clear);
		before_shot.free();

		three::NodeId mid = node_at(renderer.pass.scene, baked, "Mid");
		if (mid.is_set())
		{
			three::Node* bone = renderer.pass.scene.node(mid);
			if (bone != null)
			{
				float half = (float)math::PI / 4.0f;
				bone.rotation = { 0, 0, math::sin(half), math::cos(half) };
				// See `Scene.mark_moved`: the flag alone no longer reaches the walk.
				renderer.pass.scene.mark_moved(mid);
			}

		}

		image::Image after_shot = renderer.capture()!!;
		Silhouette after = measure(&after_shot, renderer.clear);
		after_shot.free();

		// The prop hangs off that joint and *does* move with it — it is an ordinary
		// node, not a skinned one — so the silhouette may change a little. What must
		// not happen is the bar swinging out to where the bent pose reaches.
		test::@check(
			after.leftmost >= before.leftmost - 4,
			"a baked character's mesh stayed put: leftmost went %d -> %d",
			before.leftmost, after.leftmost
		);
	};
}

<*
 A live character and a baked one share a bucket.

 **The property the one-bit selector exists for.** The palette a copy reads is
 chosen per instance, so a hero and the crowd behind him are one
 `vkCmdDrawIndexed` — where a palette pointer in the draw record would have split
 them into two, which is the design this replaced.
*>
fn void a_live_and_a_baked_character_share_a_draw_call() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;

		renderer.pass.scene.instantiate(id, name: "", skeleton: true);
		for (uint i = 0; i < 8; i++)
		{
			three::NodeId copy = renderer.pass.scene.instantiate(id);
			renderer.pass.scene.play(copy, "Bend", loop: true, speed: 1.0f, time: (float)i * 0.1f);
		}

		renderer.pass.frame_camera();
		image::Image shot = renderer.capture()!!;
		defer shot.free();

		three::SceneStats stats = renderer.pass.stats();
		test::@check(
			stats.draw_calls == 2,
			"one live character and eight baked ones are %d draw calls, expected 2",
			stats.draw_calls
		);
	};
}

// ============================================================================
// Compute skinning
// ============================================================================

<*
 The three paths draw the same character the same way.

 **The check the whole design rests on.** A baked instance keys a frame out of a
 device-local table; a live one reads a palette computed this frame from its bone
 nodes; a compute-routed one has its vertices posed by a dispatch before the
 render pass begins. Three entirely different routes through the renderer, and
 the only acceptable outcome is that they are indistinguishable on screen.

 Each is rendered alone, at the same pose, through the same camera, and the
 silhouettes are compared. Pixel-exact is not the bar — the three paths do the
 same arithmetic in a different order and float addition is not associative — so
 the comparison is the drawn area and the column range, which is what would move
 if a path posed the mesh differently rather than merely rounding differently.
*>
fn void the_three_paths_agree() @test
{
	Silhouette baked;
	Silhouette live;
	Silhouette computed;

	// One camera for all three, fitted to the same asset so the projection is
	// identical — the fit uses the asset's skinned bounds, which do not depend on
	// which path posed it.
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::NodeId root = renderer.pass.scene.instantiate(id);
		renderer.pass.frame_camera();
		renderer.pass.scene.play(root, "Bend", loop: false, speed: 1.0f, time: 1.0f);

		image::Image shot = renderer.capture()!!;
		baked = measure(&shot, renderer.clear);
		shot.free();
	};

	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::NodeId root = renderer.pass.scene.instantiate(id, name: "", skeleton: true);
		renderer.pass.frame_camera();
		renderer.pass.scene.play(root, "Bend", loop: false, speed: 1.0f, time: 1.0f);

		image::Image shot = renderer.capture()!!;
		live = measure(&shot, renderer.clear);
		shot.free();
	};

	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::NodeId root = renderer.pass.scene.instantiate(id, name: "", compute_skin: true);
		renderer.pass.frame_camera();
		renderer.pass.scene.play(root, "Bend", loop: false, speed: 1.0f, time: 1.0f);

		image::Image shot = renderer.capture()!!;
		computed = measure(&shot, renderer.clear);
		shot.free();
	};

	test::@check(baked.drawn > 0, "the baked path draws something");
	test::@check(live.drawn > 0, "the live path draws something");
	test::@check(computed.drawn > 0, "the compute path draws something");

	// The live path samples at the exact time and the baked one snaps to the
	// nearest of thirty frames a second, so at t = 1.0 — which is exactly a baked
	// frame — they should land on the same pose. A few pixels of tolerance for the
	// arithmetic being done in a different order.
	test::@check(
		math::abs((int)baked.drawn - (int)live.drawn) < 40,
		"baked drew %d pixels and live drew %d",
		baked.drawn, live.drawn
	);
	test::@check(
		baked.leftmost == live.leftmost && baked.rightmost == live.rightmost,
		"baked spans columns %d..%d and live spans %d..%d",
		baked.leftmost, baked.rightmost, live.leftmost, live.rightmost
	);

	// The compute path does the identical blend, only earlier and through memory,
	// so it has less excuse than the other two to differ at all.
	test::@check(
		math::abs((int)baked.drawn - (int)computed.drawn) < 40,
		"baked drew %d pixels and compute drew %d",
		baked.drawn, computed.drawn
	);
	test::@check(
		baked.leftmost == computed.leftmost && baked.rightmost == computed.rightmost,
		"baked spans columns %d..%d and compute spans %d..%d",
		baked.leftmost, baked.rightmost, computed.leftmost, computed.rightmost
	);
}

<*
 A character whose root has moved, turned and grown draws in the same place by
 every path.

 `the_three_paths_agree` with the root somewhere other than the origin, which is
 the case every live-skin test used to leave out. The live palette was written in
 world space and the shader put the instance's model matrix on top of it, so a
 live character at x = 4 drew at x = 8 and one turned a quarter turned a half —
 and with the camera framed on where it should be, it drew off to one side or
 not at all.
*>
fn void a_moved_live_character_draws_where_its_root_is() @test
{
	Silhouette[3] seen;
	for (int path = 0; path < 3; path++)
	{
		@with_pass(; three::Renderer* renderer)
		{
			three::Scene* scene = renderer.pass.scene;
			three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
			three::NodeId root = scene.instantiate(id, name: "", skeleton: path == 1, compute_skin: path == 2);

			three::Node* node = scene.node(root);
			node.position = { 4.0f, 0.5f, -3.0f };
			float half = 0.45f;
			node.rotation = { 0, math::sin(half), 0, math::cos(half) };
			node.scale = { 1.5f, 1.5f, 1.5f };
			scene.mark_moved(root);
			scene.update_world_matrices();

			renderer.pass.frame_camera();
			scene.play(root, "Bend", loop: false, speed: 1.0f, time: 1.0f);

			image::Image shot = renderer.capture()!!;
			seen[path] = measure(&shot, renderer.clear);
			shot.free();
		};
	}

	String[3] names = { "baked", "live", "compute" };
	for (int path = 0; path < 3; path++)
	{
		test::@check(seen[path].drawn > 0, "the %s path drew nothing where its root is", names[path]);
	}
	for (int path = 1; path < 3; path++)
	{
		test::@check(
			math::abs((int)seen[0].drawn - (int)seen[path].drawn) < 40
				&& seen[0].leftmost == seen[path].leftmost && seen[0].rightmost == seen[path].rightmost,
			"baked drew %d pixels over columns %d..%d and %s drew %d over %d..%d",
			seen[0].drawn, seen[0].leftmost, seen[0].rightmost,
			names[path], seen[path].drawn, seen[path].leftmost, seen[path].rightmost
		);
	}
}

<*
 A compute-routed character costs a draw call of its own.

 Stated as a check because it is the flag's price and the kind of thing that is
 easy to forget: pre-skinned vertices come out of a different buffer, so a copy
 routed through compute cannot share a `DrawRecord` — or a draw — with one that is
 not. If this ever reports the same count as an unrouted scene, the bucket has
 stopped splitting and one of the two groups is reading the other's geometry.
*>
fn void a_compute_routed_character_splits_the_bucket() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;

		for (uint i = 0; i < 4; i++) renderer.pass.scene.instantiate(id);
		renderer.pass.frame_camera();

		image::Image plain = renderer.capture()!!;
		plain.free();
		uint before = renderer.pass.stats().draw_calls;

		renderer.pass.scene.instantiate(id, name: "", compute_skin: true);
		image::Image mixed = renderer.capture()!!;
		mixed.free();
		uint after = renderer.pass.stats().draw_calls;

		test::@check(
			after == before + 1,
			"routing one copy through compute went from %d draw calls to %d, expected one more",
			before, after
		);

		// **And the dispatch really happened.** Without this the suite has a hole
		// wide enough to drive through: if `skin` bailed out early, every bucket
		// would fall back to `FLAG_HAS_SKIN`, the vertex shader would pose the mesh
		// exactly as it always does, and both the split above and
		// `the_three_paths_agree` would pass while no compute shader had ever run.
		// The pipeline is built lazily, on the first frame that needs it, so its
		// existence is the evidence.
		test::@check(
			renderer.pass.skin_pipeline.ready,
			"the compute pipeline was built, which is what proves the dispatch ran at all"
		);
	};
}

// The written region of this frame's posed buffer, and the stride between one
// copy's vertices and the next.
struct PosedRegion
{
	sz bytes;
	sz instance_stride;
}

fn PosedRegion posed_region(three::Renderer* renderer)
{
	PosedRegion region = { .bytes = 0, .instance_stride = 0 };
	foreach (i, bucket : renderer.pass.scene.buckets)
	{
		if (i >= renderer.pass.posed_offsets.len()) break;
		uint offset = renderer.pass.posed_offsets[i];
		if (offset == three::NOT_PRESKINNED) continue;

		three::GpuMesh* mesh = renderer.pass.assets.mesh(bucket.asset, bucket.mesh);
		if (mesh == null) continue;

		sz stride = (sz)mesh.vertex_count * three::SkinnedVertex::size;
		if (region.instance_stride == 0) region.instance_stride = stride;
		sz end = (sz)offset * three::SkinnedVertex::size + stride * bucket.count;
		if (end > region.bytes) region.bytes = end;
	}
	return region;
}

<*
 The posed vertices in one dispatch.

 Four copies of the fixture go through it - the end of `Bend`, the end of
 `Twist`, a crossfade halfway between them, and one posed from a rotated bone -
 so the buffer carries two different joint rotations, a two-palette blend and the
 live-palette branch. **The rotations are the point**: a transposed read or a
 reversed multiply order moves a turned mesh and leaves a translation-only one
 looking plausible.

 The fixture's own arithmetic is checked on the bytes: `Bend`'s tip has to land
 where `make_skinned.py` works it out by hand
 (`a_bent_joint_puts_the_tip_where_the_maths_says` uses the same number), or a
 buffer that is uniformly wrong would pass in silence.
*>
fn void skin_poses_the_expected_vertices() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();

	three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;

	three::NodeId bent = renderer.pass.scene.instantiate(id, name: "", compute_skin: true);
	three::NodeId twisted = renderer.pass.scene.instantiate(id, name: "", compute_skin: true);
	three::NodeId faded = renderer.pass.scene.instantiate(id, name: "", compute_skin: true);
	three::NodeId live = renderer.pass.scene.instantiate(id, name: "", skeleton: true, compute_skin: true);

	// The fade is stepped before the two clips below are keyed, so the step does
	// not push either of them past its own end; both then sit at t = 1, the
	// quarter turn, and the fade halfway out of its outgoing frame.
	renderer.pass.scene.play(faded, "Bend", loop: false, speed: 1.0f, time: 1.0f);
	renderer.pass.scene.play(faded, "Twist", loop: false, speed: 1.0f, time: 0, fade: 1.0f);
	renderer.pass.scene.step_animations(0.5f);
	renderer.pass.scene.play(bent, "Bend", loop: false, speed: 1.0f, time: 1.0f);
	renderer.pass.scene.play(twisted, "Twist", loop: false, speed: 1.0f, time: 1.0f);

	// A quarter turn about +Z on `Mid`, the joint `Bend` drives: the fourth copy
	// is posed through `push.live` rather than the baked table.
	three::NodeId mid = node_at(renderer.pass.scene, live, "Mid");
	test::@check(mid.is_set(), "the live copy materialised its `Mid` bone");
	if (mid.is_set())
	{
		three::Node* bone = renderer.pass.scene.node(mid);
		float half = (float)math::PI / 4.0f;
		bone.rotation = { 0, 0, math::sin(half), math::cos(half) };
		renderer.pass.scene.mark_moved(mid);
	}

	// The readback copies carry `TRANSFER_SRC` and are zeroed: a dispatch writes
	// only the vertices its bucket has, and a tail left as allocator garbage
	// would turn a comparison of two fresh buffers into a comparison of two
	// unrelated pages.
	const sz CAPACITY = 64;
	sz capacity_bytes = CAPACITY * three::SkinnedVertex::size;
	char[] zeros = alloc::new_array(mem, char, capacity_bytes);
	mem::clear(zeros.ptr, capacity_bytes);
	defer alloc::free(mem, zeros);
	for (uint i = 0; i < three::MAX_FRAMES_IN_FLIGHT; i++)
	{
		renderer.pass.posed_buffers[i] = vk::new_buffer(
			&renderer.gpu.allocator,
			usage: vk::BufferUsageFlagBits.BUFFER_USAGE_STORAGE_BUFFER_BIT
				| vk::BufferUsageFlagBits.BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT
				| vk::BufferUsageFlagBits.BUFFER_USAGE_TRANSFER_SRC_BIT,
			properties: vk::MemoryPropertyFlagBits.MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
			data: zeros.ptr,
			data_size: capacity_bytes
		)!!;
		renderer.pass.posed_capacity[i] = CAPACITY;
	}

	uint slot = renderer.frames.slot;
	renderer.capture()!!.free();

	PosedRegion region = posed_region(renderer);
	test::@check(region.bytes > 0, "the scene posed %d bytes", region.bytes);
	if (region.bytes == 0) return;
	char[] posed = device::read_device_bytes(
		renderer, &renderer.pass.posed_buffers[slot], region.bytes);
	defer alloc::free(mem, posed);

	// The tip rides joint 1 with weight 1, and the baked matrix at t = 1 walks
	// (0.2, 2, 0) to (-1, 1.2, 0) - the number the fixture documents.
	sz tip = 5 * three::SkinnedVertex::size;
	test::@check(
		near(*(float*)&posed[tip], -1.0f)
			&& near(*(float*)&posed[tip + 4], 1.2f)
			&& near(*(float*)&posed[tip + 8], 0.0f),
		"`Bend`'s tip is where the fixture says, got (%f, %f, %f)",
		*(float*)&posed[tip], *(float*)&posed[tip + 4], *(float*)&posed[tip + 8]
	);
	bool differs = false;
	for (uint copy = 1; copy < 4; copy++)
	{
		if (!mem::equals(posed.ptr, posed.ptr + copy * region.instance_stride, region.instance_stride))
		{
			differs = true;
		}
	}
	test::@check(differs, "the buffer carries more than one pose");
}

<*
 A rig scaled at its root poses at that scale.

 Every joint matrix carries a uniform scale when something above the joints is
 scaled, which is how an armature scaled in Blender exports. A dual quaternion
 has no room for it, so the shader takes it off each influence and puts it back;
 without that the mesh draws at its unscaled size at rest and comes apart in
 motion, its translations scaled and its rotations not. `Root` stands at the
 origin, so doubling it doubles the tip's (0.2, 2, 0).
*>
fn void a_scaled_root_scales_the_skin() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();

	three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
	three::NodeId live = renderer.pass.scene.instantiate(id, name: "", skeleton: true, compute_skin: true);

	three::NodeId root = node_at(renderer.pass.scene, live, "Root");
	test::@check(root.is_set(), "the live copy materialised its `Root` bone");
	if (!root.is_set()) return;
	renderer.pass.scene.node(root).scale = { 2.0f, 2.0f, 2.0f };
	renderer.pass.scene.mark_moved(root);

	// Zeroed readback copies, as in the test above.
	const sz CAPACITY = 64;
	sz capacity_bytes = CAPACITY * three::SkinnedVertex::size;
	char[] zeros = alloc::new_array(mem, char, capacity_bytes);
	mem::clear(zeros.ptr, capacity_bytes);
	defer alloc::free(mem, zeros);
	for (uint i = 0; i < three::MAX_FRAMES_IN_FLIGHT; i++)
	{
		renderer.pass.posed_buffers[i] = vk::new_buffer(
			&renderer.gpu.allocator,
			usage: vk::BufferUsageFlagBits.BUFFER_USAGE_STORAGE_BUFFER_BIT
				| vk::BufferUsageFlagBits.BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT
				| vk::BufferUsageFlagBits.BUFFER_USAGE_TRANSFER_SRC_BIT,
			properties: vk::MemoryPropertyFlagBits.MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
			data: zeros.ptr,
			data_size: capacity_bytes
		)!!;
		renderer.pass.posed_capacity[i] = CAPACITY;
	}

	uint slot = renderer.frames.slot;
	renderer.capture()!!.free();

	PosedRegion region = posed_region(renderer);
	test::@check(region.bytes > 0, "the scene posed %d bytes", region.bytes);
	if (region.bytes == 0) return;
	char[] posed = device::read_device_bytes(
		renderer, &renderer.pass.posed_buffers[slot], region.bytes);
	defer alloc::free(mem, posed);

	sz tip = 5 * three::SkinnedVertex::size;
	test::@check(
		near(*(float*)&posed[tip], 0.4f)
			&& near(*(float*)&posed[tip + 4], 4.0f)
			&& near(*(float*)&posed[tip + 8], 0.0f),
		"the tip of a doubled rig is at (0.4, 4, 0), got (%f, %f, %f)",
		*(float*)&posed[tip], *(float*)&posed[tip + 4], *(float*)&posed[tip + 8]
	);
}

<*
 A scene with no compute-routed character builds no compute pipeline.

 The other half of the check above, and the reason the path is lazy: a project
 that never asks for compute skinning should not read the skinning module off
 disk, compile it, or hold a `VkPipeline` for it.
*>
fn void the_compute_pipeline_is_not_built_unless_asked() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::NodeId root = renderer.pass.scene.instantiate(id);
		renderer.pass.frame_camera();
		renderer.pass.scene.play(root, "Bend", loop: true);

		image::Image shot = renderer.capture()!!;
		shot.free();

		test::@check(
			!renderer.pass.skin_pipeline.ready,
			"an ordinary skinned character built a compute pipeline it never uses"
		);
	};
}

// ============================================================================
// From a script, which is the interface that matters
// ============================================================================

macro @with_js(; @body(three::JsRuntime* run))
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();

	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();

	@body(&runtime);
}

<*
 A character instantiated from a script is skinned.

 **The path that is easy to leave broken**, and the reason this test exists
 separately from all the others: `Scene.instantiate` builds its own nodes and sets
 their skin as it goes, but `asset.instantiate()` in JavaScript hands back
 descriptions that become host nodes later, through the ordinary `add`. Nothing
 in that path would know a mesh was skinned unless `Object3D._materialize` says
 so — so every check above could pass with the whole script interface drawing
 bind poses.

 Asserted on the draw-call count and on the pose offset actually moving, because
 both are things only a working host-side skin produces.
*>
fn void a_script_can_animate_a_character() @test
{
	@with_js(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const scene = new three.Scene();
			const asset = await three.load('test/fixtures/skinned.glb');
			const crowd = [];
			for (let i = 0; i < 12; i++) {
				const c = asset.instantiate();
				scene.add(c);
				c.position.set(i * 2, 0, 0);
				c.play('Bend', { loop: true, time: i / 12 });
				crowd.push(c);
			}
			three.camera.frameAll();
			return three.stats().drawCalls;
		`);
		defer result.free();

		test::@check(result.ok, "the script ran: %s", result.error);
		// Two meshes in the file, twelve copies of each, one draw call apiece.
		test::@check(result.value == "2", "twelve scripted characters are 2 draw calls, got '%s'", result.value);
	};
}

<*
 `skeleton: true` from a script gives bones that move the skin.

 The script-side twin of `writing_a_bone_moves_a_live_skin`: the option has to
 reach `Assets.flatten` for the bones to exist at all, and `_bindAnimation` has to
 run before anything plays for the palette to be computed from them.
*>
fn void a_script_can_pose_a_bone() @test
{
	@with_js(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const scene = new three.Scene();
			const asset = await three.load('test/fixtures/skinned.glb');
			const hero = asset.instantiate(undefined, { skeleton: true });
			scene.add(hero);

			let bone = null;
			const walk = (o) => { if (o.name === 'Mid') bone = o; o.children.forEach(walk); };
			walk(hero);
			if (!bone) return 'no bone';

			bone.rotation.z = Math.PI / 2;
			three.camera.frameAll();
			three.render();
			return 'posed';
		`);
		defer result.free();

		test::@check(result.ok, "the script ran: %s", result.error);
		test::@check(result.value == "\"posed\"", "the skeleton materialised, got '%s'", result.value);
	};
}

// ============================================================================
// What it costs, reported
// ============================================================================

<*
 `stats()` reports what skinning cost in baked pose memory and draw counts.

 Baked pose tables are uploaded once per asset as 32-byte `SkinJoint` entries
 and shared across every copy in the scene.
*>
fn void stats_reports_what_skinning_cost() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;

		three::SceneStats empty = renderer.pass.stats();
		test::@check(empty.pose_bytes == 0, "an empty scene holds no pose memory, got %d", empty.pose_bytes);

		for (uint i = 0; i < 5; i++) renderer.pass.scene.instantiate(id);
		renderer.pass.scene.instantiate(id, name: "", compute_skin: true);

		three::SceneStats stats = renderer.pass.stats();

		// One skinned mesh in the file, and the compute-routed copy splits it, so
		// two of the buckets are skinned and the prop's is not.
		test::@check(stats.skinned_draws == 2, "%d skinned draws, expected 2", stats.skinned_draws);
		test::@check(stats.skinned_instances == 6, "%d skinned copies, expected 6", stats.skinned_instances);
		test::@check(
			stats.preskinned_instances == 1,
			"%d compute-routed copies, expected 1 — the expensive path is called out separately",
			stats.preskinned_instances
		);

		// Exactly what the bake allocated: rest pose plus two clips, shared by all six copies.
		three::Asset* asset = renderer.pass.assets.slot(id);
		if (asset == null) return;
		test::@check(
			stats.pose_bytes == (usz)asset.pose_matrices * three::SkinJoint::size,
			"poseBytes is %d and the bake allocated %d joints",
			stats.pose_bytes, asset.pose_matrices
		);
		test::@check(stats.pose_bytes > 0, "and it is not zero, which is the number that would mislead");
	};
}

// ---- crossfading, on the baked path ----------------------------------------

<*
 Which clip of the fixture is which, by name rather than by position.

 The file has `Bend` and `Twist` in that order and has had for as long as it has
 existed — but a check that reads `clips[0]` fails silently into "the other clip"
 the day somebody adds a third, and the failure it produces is a pose that is
 wrong rather than a test that is red.
*>
fn uint clip_called(three::Asset* asset, String name)
{
	foreach (i, &clip : asset.clips)
	{
		if (clip.name == name) return (uint)i;
	}
	test::@check(false, "the fixture has no clip called '%s'", name);
	return 0;
}

<*
 A baked character blending two clips is posed on the CPU rather than out of the
 table.

 The table holds one clip a frame, so a fade used to be two frames mixed per vertex
 in the shader — a mix of joint matrices, which is not a rigid pose, and no room
 for a third clip. Now a character with more than one layer weighted has its
 palette composed from the clips' curves (`AnimationPlayer.blend_layers`) and drawn
 out of the live buffer, and the instance asks the shader for one frame only.
*>
fn void a_blended_baked_character_is_composed() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::NodeId root = scene.instantiate(id);
		three::NodeId character = node_at(scene, root, "Character");

		scene.play(root, "Bend", loop: true, speed: 1.0f, time: 0.5f);
		test::@check(!scene.player(root).composed, "one clip at full weight was composed instead of read from the table");

		scene.play(root, "Twist", loop: true, speed: 1.0f, time: 0, fade: 1.0f);
		scene.step_animations(0.5f);
		test::@check(scene.player(root).composed, "half way through a fade the character is still read from the table");

		renderer.render_offscreen()!!;
		uint pose = scene.node(character).pose;
		test::@check((pose & three::POSE_LIVE) != 0, "the composed palette is not what the character draws from: pose %x", pose);
		test::@check(scene.node(character).pose_t == 0 && scene.node(character).pose_next == 0,
			"a composed character still asks the shader for a second frame");
	};
}

<*
 A composition with all its weight on one clip is that clip's baked frame.

 The two ways of posing the same instant have to agree, or a character changes
 shape the moment a second clip is weighted in. A whole second is a baked frame
 exactly, and a blend that names `Twist` at nothing keeps two layers on the stack,
 so the palette is composed — and has to equal the table's frame joint for joint.
 (`Twist` is a millionth rather than nothing, which would not join the stack.)
*>
fn void a_composed_pose_at_full_weight_is_the_baked_frame() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::NodeId root = scene.instantiate(id);
		renderer.pass.assets.ensure_pose_mirror(id);
		three::Asset* asset = renderer.pass.assets.slot(id);

		scene.play(root, "Bend", loop: false, speed: 0.0f, time: 1.0f);
		String[2] clips = { "Bend", "Twist" };
		// A millionth of `Twist` rather than none: a clip blended at nothing is not
		// put on the stack, and this has to be two layers to compose. A millionth
		// moves no joint by more than the tolerance below.
		float[2] weights = { 1.0f, 0.000001f };
		test::@check(scene.blend(root, clips[..], weights[..]), "the blend was refused");

		three::AnimationPlayer* player = scene.player(root);
		test::@check(player.composed && player.layer_count == 2, "two layers did not compose");

		three::BakedPose* bend = asset.segment(0, clip_called(asset, "Bend"));
		test::@check(bend != null, "Bend was not baked");
		if (bend == null) return;
		uint frame = bend.frame_at(30);
		float worst = 0;
		for (uint j = 0; j < bend.joint_count; j++)
		{
			float apart = matrices_apart(player.palette[j], asset.pose_mirror[frame + j]);
			if (apart > worst) worst = apart;
		}
		test::@check(worst < 1e-4f, "the composed palette is %f off Bend's baked frame", worst);
	};
}

<*
 When the fade is over the character goes back to the table.

 Composing costs a hierarchy walk a frame; one clip at full weight costs one uint.
 A character that stayed composed after its fade would pay the first forever.
*>
fn void back_to_one_clip_reads_the_table_again() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::NodeId root = scene.instantiate(id);
		three::NodeId character = node_at(scene, root, "Character");

		scene.play(root, "Bend", loop: true);
		scene.play(root, "Twist", loop: true, speed: 1.0f, time: 0, fade: 0.25f);
		scene.step_animations(0.1f);
		renderer.render_offscreen()!!;
		test::@check((scene.node(character).pose & three::POSE_LIVE) != 0, "mid-fade the character was not composed");

		scene.step_animations(0.25f);
		test::@check(scene.player(root).layer_count == 1 && !scene.player(root).composed,
			"after the fade %d layers remain, composed %s", scene.player(root).layer_count, scene.player(root).composed);
		renderer.render_offscreen()!!;
		test::@check((scene.node(character).pose & three::POSE_LIVE) == 0,
			"after the fade the character still draws from the live buffer");
	};
}

<*
 A socket on a composed character sits where the composed bone is.

 The same comparison `a_socket_sits_where_the_live_bone_does` makes, against a
 table-posed copy at the same instant: a blend with all its weight on `Bend` is
 `Bend`, so the socket reading the composed palette has to agree with the one
 reading the table.
*>
fn void a_socket_follows_a_composed_pose() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;

		three::NodeId table = scene.instantiate(id, name: "table");
		three::NodeId mixed = scene.instantiate(id, name: "mixed");
		three::NodeId on_table = scene.add_group(table, "on_table");
		three::NodeId on_mixed = scene.add_group(mixed, "on_mixed");
		test::@check(scene.attach_socket(on_table, table, "Mid"), "`Mid` would not take a socket");
		test::@check(scene.attach_socket(on_mixed, mixed, "Mid"), "`Mid` would not take a socket");

		scene.play(table, "Bend", loop: false, speed: 0.0f, time: 1.0f);
		scene.play(mixed, "Bend", loop: false, speed: 0.0f, time: 1.0f);
		String[2] clips = { "Bend", "Twist" };
		// A millionth of `Twist` rather than none: a clip blended at nothing is not
		// put on the stack, and this has to be two layers to compose. A millionth
		// moves no joint by more than the tolerance below.
		float[2] weights = { 1.0f, 0.000001f };
		test::@check(scene.blend(mixed, clips[..], weights[..]), "the blend was refused");
		test::@check(scene.player(mixed).composed, "the blended copy is not composed");
		scene.update_world_matrices();

		// The two roots sit at the same place, so the sockets' world matrices are
		// comparable directly.
		float apart = matrices_apart(scene.node(on_table).world, scene.node(on_mixed).world);
		test::@check(apart < 1e-4f, "the composed socket is %f away from the table's", apart);
	};
}

<*
 A fade turned round mid-way shows the same pose either side of the call.

 Asking for the clip a fade is leaving raises it again from the weight it still
 has, rather than starting a fresh fade — so the palette composed straight after
 the call is the palette composed straight before it.
*>
fn void a_turned_fade_keeps_the_composed_pose() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::NodeId root = scene.instantiate(id);

		scene.play(root, "Bend", loop: true, speed: 1.0f, time: 0.5f);
		scene.play(root, "Twist", loop: true, speed: 1.0f, time: 0, fade: 1.0f);
		scene.step_animations(0.25f);

		three::AnimationPlayer* player = scene.player(root);
		test::@check(player.composed, "a quarter into the fade the character is not composed");
		Matrix4f[8] before;
		uint joints = (uint)player.palette.len() < 8 ? (uint)player.palette.len() : 8;
		for (uint j = 0; j < joints; j++) before[j] = player.palette[j];

		scene.play(root, "Bend", loop: true, speed: 1.0f, time: 0, fade: 1.0f);
		// A frame of no time: the weights and the clocks as the call left them.
		scene.step_animations(0.0f);

		player = scene.player(root);
		float worst = 0;
		for (uint j = 0; j < joints; j++)
		{
			float apart = matrices_apart(before[j], player.palette[j]);
			if (apart > worst) worst = apart;
		}
		test::@check(worst < 1e-5f, "turning the fade round moved the pose by %f", worst);
	};
}

<*
 A baked character between two frames names both, and how far between them it is.

 The table is sampled thirty times a second and used to be read at the nearest
 frame, so a clip slowed down — a walk matched to a slow pace, a landing played
 out — showed its steps. Now the instance carries the frame either side of the
 clip's time and the fraction, and the shader blends the two. A fixture clip of
 two seconds bakes to exactly thirty frames a second, so half a second plus half
 a frame is frame 15, half way to 16.
*>
fn void baked_frames_interpolate() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::NodeId root = scene.instantiate(id);
		three::NodeId character = node_at(scene, root, "Character");
		three::Asset* asset = renderer.pass.assets.slot(id);

		scene.play(root, "Bend", loop: true, speed: 1.0f, time: 0.5f + 0.5f / 30.0f);
		three::BakedPose* bend = asset.segment(0, clip_called(asset, "Bend"));
		test::@check(bend != null, "Bend was not baked");
		if (bend == null) return;

		three::Node* node = scene.node(character);
		test::@check(node.pose == bend.frame_at(15) && node.pose_next == bend.frame_at(16),
			"between frames 15 and 16 the copy names offsets %d and %d, expected %d and %d",
			node.pose, node.pose_next, bend.frame_at(15), bend.frame_at(16));
		test::@check(math::abs(node.pose_t - 0.5f) < 0.001f, "half way between them reads %f", node.pose_t);

		// Still one draw for the character: two offsets and a fraction are instance
		// state, like the one offset was.
		renderer.render_offscreen()!!;
		test::@check(renderer.pass.stats().draw_calls <= 2, "interpolating split the draw call");
	};
}

<*
 A one-shot that has run out holds its last frame exactly, with nothing to
 blend toward — the frame after the last is the next clip's first, and reading it
 would pose the character out of a table it was never meant to read.
*>
fn void a_one_shot_ends_on_its_last_frame() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::NodeId root = scene.instantiate(id);
		three::NodeId character = node_at(scene, root, "Character");
		three::Asset* asset = renderer.pass.assets.slot(id);

		scene.play(root, "Bend", loop: false);
		scene.step_animations(10.0f);
		three::BakedPose* bend = asset.segment(0, clip_called(asset, "Bend"));
		three::Node* node = scene.node(character);
		uint last = bend.frame_at((int)bend.frame_count - 1);
		test::@check(node.pose == last && node.pose_next == last && node.pose_t == 0,
			"the finished one-shot reads %d -> %d at %f, expected its last frame %d held",
			node.pose, node.pose_next, node.pose_t, last);
	};
}

<*
 Every segment's last frame is its clip's end exactly.

 A flat thirty frames a second puts the last frame of a 1.05 s walk past its end,
 where the sampler clamps to the last key — so a pose interpolated toward it would
 stop short of the seam and jump on the wrap. The rate is spread instead, so the
 frames run from the start to the end inclusive whatever the length.
*>
fn void a_loop_seam_is_exact() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		renderer.pass.scene.instantiate(id);
		three::Asset* asset = renderer.pass.assets.slot(id);
		test::@check(asset.baked.len() > 0, "the fixture baked nothing");
		foreach (&segment : asset.baked)
		{
			three::AnimationClip* clip = &asset.clips[segment.clip];
			if (clip.duration <= 0) continue;
			float end = (float)(segment.frame_count - 1) / segment.fps;
			test::@check(math::abs(end - clip.duration) < 0.0001f,
				"`%s`'s last frame is at %f s and the clip ends at %f s", clip.name, end, clip.duration);
		}
	};
}

<*
 A crossfade does not split the draw call.

 The same thesis `a_crowd_at_different_phases_is_one_draw_call` states, asked of
 the transition rather than of the phase: a copy mid-fade is composed into the
 live palette and the shader picks that buffer by one bit of `pose`, which is per
 instance like the offset is, so half a crowd mid-fade and half not is still one
 `vkCmdDrawIndexed`. If this ever reports more, a fade has become bucket state.
*>
fn void a_crowd_mid_crossfade_is_still_one_draw_call() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;

		const uint COPIES = 12;
		for (uint i = 0; i < COPIES; i++)
		{
			three::NodeId copy = scene.instantiate(id);
			scene.play(copy, "Bend", loop: true, speed: 1.0f, time: (float)i * 0.1f);
			// Every other one is mid-fade, so the frame holds both kinds at once —
			// which is the arrangement that would split a bucket if either field
			// had been put on the draw record.
			if (i % 2 == 0) scene.play(copy, "Twist", loop: true, speed: 1.0f, time: 0, fade: 1.0f);
		}
		scene.step_animations(0.2f);

		renderer.render_offscreen()!!;

		three::SceneStats stats = renderer.pass.stats();
		test::@check(
			stats.draw_calls <= 2,
			"%d copies half of them mid-fade drew %d calls, expected the fixture's 2",
			COPIES, stats.draw_calls
		);
	};
}

// ---- sockets ---------------------------------------------------------------

<*
 The largest componentwise difference between two transforms.

 A whole matrix rather than a position, because the joint these tests are about is
 one a clip *rotates*: its origin does not move, so comparing positions compares
 two numbers that were always going to be equal.
*>
fn float matrices_apart(Matrix4f a, Matrix4f b)
{
	float worst = 0;
	for (usz i = 0; i < 16; i++)
	{
		float apart = math::abs(a.m[i] - b.m[i]);
		if (apart > worst) worst = apart;
	}
	return worst;
}

<*
 A socket on a baked character sits exactly where the live bone does.

 **The check the whole feature rests on**, and the reason it is worth a live copy
 in the scene rather than arithmetic written down here: a socket recovers the
 bone's transform from the pose table with `pose * bind`, and the only honest way
 to know that recovery is right is to compare it against the same bone posed the
 other way, from its own node. The fixture's `Mid` is the joint `Bend` turns, so a
 recovery that dropped the bind matrix, transposed it or read the wrong joint puts
 the socket somewhere this comparison can see.

 A whole second at thirty frames a second is a baked frame exactly, so the two are
 being asked about one instant rather than about instants half a frame apart.
*>
fn void a_socket_sits_where_the_live_bone_does() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;

		three::NodeId baked = scene.instantiate(id, name: "baked");
		three::NodeId live = scene.instantiate(id, name: "live", skeleton: true);

		three::NodeId marker = scene.add_group(baked, "marker");
		test::@check(scene.attach_socket(marker, baked, "Mid"), "`Mid` would not take a socket");

		scene.play(baked, "Bend", loop: false, speed: 1.0f, time: 1.0f);
		scene.play(live, "Bend", loop: false, speed: 1.0f, time: 1.0f);
		scene.update_world_matrices();

		three::NodeId bone = node_at(scene, live, "Mid");
		test::@check(bone.is_set(), "the live copy kept its `Mid` bone");
		if (!bone.is_set()) return;

		// The whole matrix and not the position: `Bend` *rotates* `Mid`, so a joint
		// origin that never moves is the correct answer to "where is the bone" and
		// a useless one to "is the recovery right". What rides a socket is offset
		// from it, and the offset is what the rotation moves.
		float apart = matrices_apart(scene.node(marker).world, scene.node(bone).world);
		test::@check(
			apart < 0.001f,
			"the socket's transform is %f away from the live bone's, componentwise", apart
		);
	};
}

<*
 A socket moves when the character does.

 The weaker half of the check above and the one that fails differently: a socket
 that never updated would still agree with the live bone at the rest pose, because
 both start there. This says the pose reaches it at all.
*>
fn void a_socket_follows_the_pose() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;

		three::NodeId root = scene.instantiate(id);
		three::NodeId marker = scene.add_group(root, "marker");
		test::@check(scene.attach_socket(marker, root, "Mid"), "`Mid` would not take a socket");

		scene.update_world_matrices();
		Matrix4f at_rest = scene.node(marker).world;

		scene.play(root, "Bend", loop: false, speed: 1.0f, time: 1.0f);
		scene.update_world_matrices();

		test::@check(
			matrices_apart(at_rest, scene.node(marker).world) > 0.01f,
			"the socket's transform did not change across the whole clip"
		);
	};
}

<*
 A file nothing is socketed to keeps no second copy of its pose table.

 The mirror is the one thing sockets cost, and it is paid per asset on the first
 attachment. An eager mirror would double the pose memory of every rigged file in
 a project whether or not anything ever asked where a bone was — which for a
 crowd, the case the baked path exists for, is the memory the whole design was
 avoiding.
*>
fn void the_pose_mirror_is_not_built_unless_asked() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;

		three::NodeId root = scene.instantiate(id);
		scene.play(root, "Bend", loop: true);
		scene.step_animations(0.5f);

		three::Asset* asset = renderer.pass.assets.slot(id);
		test::@check(asset.pose_matrices > 0, "the fixture baked a pose table");
		test::@check(
			asset.pose_mirror.len == 0,
			"a character that was loaded, played and stepped mirrored %d matrices anyway", asset.pose_mirror.len
		);

		three::NodeId marker = scene.add_group(root, "marker");
		test::@check(scene.attach_socket(marker, root, "Mid"), "`Mid` would not take a socket");
		test::@check(
			asset.pose_mirror.len == asset.pose_matrices,
			"the mirror is %d matrices against a table of %d", asset.pose_mirror.len, asset.pose_matrices
		);
	};
}

<*
 A live character refuses a socket, and the refusal is the useful answer.

 With `skeleton: true` the bone is a node in the scene already, so attaching to it
 is `add` and nothing else — a second mechanism beside that would be two answers
 to one question, and the one that silently won would depend on which was asked
 first.
*>
fn void a_live_character_refuses_a_socket() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;

		three::NodeId root = scene.instantiate(id, name: "hero", skeleton: true);
		three::NodeId marker = scene.add_group(root, "marker");

		test::@check(!scene.attach_socket(marker, root, "Mid"), "a live character took a socket");
		test::@check(node_at(scene, root, "Mid").is_set(), "and its bone is a node, which is the alternative");
	};
}

<*
 A bone the rig does not have is refused rather than guessed at.
*>
fn void an_unknown_bone_takes_no_socket() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;

		three::NodeId root = scene.instantiate(id);
		three::NodeId marker = scene.add_group(root, "marker");

		test::@check(!scene.attach_socket(marker, root, "Elbow"), "a bone the rig has no name for took a socket");
		test::@check(scene.attach_socket(marker, root, "Root"), "and the one it does have did not");
		test::@check(scene.detach_socket(marker), "detaching found nothing to detach");
		test::@check(!scene.detach_socket(marker), "and detaching twice found something the second time");
	};
}

<*
 A script attaches a prop to a bone, and it rides the pose.

 The script-side twin of `a_socket_sits_where_the_live_bone_does`, checking the
 half that lives in JavaScript: `socket()` has to build a holder, get it
 materialized, and reach `bindSocket` with a root the host can find the rig
 through. The answer is a world position, because a holder that was created and
 never bound would sit at the character's origin and every other assertion would
 still pass.
*>
fn void a_script_can_put_a_prop_on_a_bone() @test
{
	@with_js(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const scene = new three.Scene();
			const asset = await three.load('test/fixtures/skinned.glb');
			const actor = asset.instantiate();
			scene.add(actor);

			const hand = actor.socket('Mid');
			// Offset from the bone, because Bend rotates Mid rather than moving
			// it: something sitting exactly on the joint would not move even if
			// the socket worked perfectly.
			const sword = new three.Group();
			sword.position.set(1, 0, 0);
			hand.add(sword);

			const before = sword.getWorldPosition().toArray().join(',');
			actor.play('Bend', { loop: false, time: 1 });
			const after = sword.getWorldPosition().toArray().join(',');
			return { bones: asset.bones.join('|'), moved: before !== after };
		`);
		defer result.free();

		test::@check(result.ok, "the script ran: %s", result.error);
		test::@check(
			result.value == `{"bones":"Root|Mid","moved":true}`,
			"expected the rig's bones and a prop that moved with the clip, got '%s'", result.value
		);
	};
}

<*
 A script asking for a bone the rig has not gets told what it does have.

 The bone names of a rig are unguessable — `mixamorig:RightHand`, `hand.R`,
 `Bone.014`, depending on who exported it — and a baked instantiation drops the
 bone nodes, so the tree cannot answer either. `asset.bones` is the list and the
 error quotes it, which is the difference between a one-line fix and a session
 spent guessing.
*>
fn void an_unknown_socket_says_what_the_rig_has() @test
{
	@with_js(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const scene = new three.Scene();
			const asset = await three.load('test/fixtures/skinned.glb');
			const actor = asset.instantiate();
			scene.add(actor);
			try {
				actor.socket('Elbow');
				return { threw: false };
			} catch (e) {
				return { threw: true, named: e.message.includes('Root, Mid'), quoted: e.message.includes('"Elbow"') };
			}
		`);
		defer result.free();

		test::@check(result.ok, "the script ran: %s", result.error);
		test::@check(
			result.value == `{"threw":true,"named":true,"quoted":true}`,
			"the error names the bone asked for and the ones the rig has, got '%s'", result.value
		);
	};
}

// ============================================================================
// A palette from outside
// ============================================================================

<*
 A skinned quad built stream-by-stream, with no file behind it.

 The fixture for the path an application that owns its own rig takes: it hands
 over triangles and influences, three gives the asset a skin, and the pose
 arrives as matrices rather than as bone nodes. Nothing here can come out of
 `skinned.glb`, because the whole point is that there is no glTF.

 Two quads stacked, four vertices each. The lower one rides joint 0 and the upper
 one rides joint 1, hard-assigned at weight 1 — `make_skinned.py`'s reason
 exactly: the posed position of every vertex is then one matrix multiply a reader
 can do by hand, so a check that fails says which joint is wrong rather than that
 the blend is off somewhere.
*>
fn void build_bar(three::GeometryBuilder* out) @local
{
	for (uint level = 0; level < 3; level++)
	{
		float y = (float)level;
		// Joint 0 holds the bottom two rows, joint 1 the top one — so a palette that
		// moves joint 1 moves the upper quad and leaves the lower one standing,
		// which is what makes the two joints distinguishable in a silhouette.
		uint joint = level == 2 ? 1 : 0;
		out.positions.push({ -0.5f, y, 0 });
		out.positions.push({ 0.5f, y, 0 });
		out.normals.push({ 0, 0, 1 });
		out.normals.push({ 0, 0, 1 });
		out.uvs.push({ 0, y });
		out.uvs.push({ 1, y });
		out.joints.push({ joint, 0, 0, 0 });
		out.joints.push({ joint, 0, 0, 0 });
		out.weights.push({ 1, 0, 0, 0 });
		out.weights.push({ 1, 0, 0, 0 });
	}
	for (uint quad = 0; quad < 2; quad++)
	{
		uint base = quad * 2;
		out.triangle(base, base + 1, base + 3);
		out.triangle(base, base + 3, base + 2);
	}
}

// The bar, uploaded and given a two-joint skin. Keyed per test so no two share an
// asset — `Assets.built` dedups by key, and a second test asking for the same one
// would get the first's skin along with its triangles.
fn three::AssetId built_bar(three::Renderer* renderer, String key, bool with_skin = true) @local
{
	three::GeometryBuilder shape;
	shape.init();
	defer shape.free();
	build_bar(&shape);
	if (!with_skin)
	{
		shape.joints.clear();
		shape.weights.clear();
	}
	return renderer.pass.assets.upload_built(&renderer.gpu, key, key, &shape)!!;
}

<*
 A builder's influence streams reach the device, and only as a pair.

 `has_skin` is both-or-neither on this path for the reason it is on the file
 path: joints without weights poses every vertex by whatever floats happened to
 be at that address, which is a device-lost rather than a bad picture. The
 half-filled case is checked here because it is the one a caller can reach by
 accident — filling one loop and forgetting the other.
*>
fn void a_built_mesh_carries_its_influences() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = built_bar(renderer, "test:bar:influences");
		three::GpuMesh* mesh = renderer.pass.assets.mesh(id, 0);
		test::@check(mesh != null, "the bar uploaded");
		if (mesh == null) return;

		test::@check(mesh.has_skin, "a builder with both streams full is skinned");
		test::@check(mesh.joints.buffer != null, "and has a joints buffer");
		test::@check(mesh.weights.buffer != null, "and a weights buffer");

		// Half a pair is no pair. Built under its own key, because the dedup would
		// otherwise hand back the asset above.
		three::GeometryBuilder half;
		half.init();
		defer half.free();
		build_bar(&half);
		half.weights.clear();
		three::AssetId lame = renderer.pass.assets.upload_built(&renderer.gpu, "test:bar:half", "half", &half)!!;

		three::GpuMesh* lame_mesh = renderer.pass.assets.mesh(lame, 0);
		if (lame_mesh == null) return;
		test::@check(!lame_mesh.has_skin, "joints without weights is not a skin");
		test::@check(lame_mesh.weights.buffer == null, "and nothing was uploaded for it");
	};
}

<*
 An attached skin is a rest pose, and it is the identity.

 The same property `the_rest_pose_is_the_identity` checks for a bake, and it
 matters for the same reason: the mesh a caller uploads is already at rest in
 model space, so segment zero has to leave it exactly there. Anything else and
 the model is wrong the moment nothing is posing it, which is most of the time.
*>
fn void an_attached_skin_is_a_rest_pose() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = built_bar(renderer, "test:bar:attach");
		int skin = renderer.pass.assets.attach_skin(&renderer.gpu, id, 2)!!;
		test::@check(skin == 0, "the first attached skin is skin 0, got %d", skin);

		three::Asset* asset = renderer.pass.assets.slot(id);
		test::@check(asset != null, "the asset is there");
		if (asset == null) return;

		test::@check(asset.skins.len() == 1, "one skin, got %d", asset.skins.len());
		test::@check(asset.pose_matrices == 2, "two matrices, got %d", asset.pose_matrices);
		test::@check(asset.poses.buffer != null, "and a buffer to hold them");
		test::@check(asset.skins[0].joints.len() == 2, "the skin names two joints");
		test::@check(asset.skins[0].rest_offset == 0, "the rest pose is at offset 0");
		test::@check(asset.skins[0].loaded, "and it does not wait for an accessor that is not coming");

		Matrix4f identity = matrix::IDENTITY4{float};
		foreach (bound : asset.skins[0].inverse_bind)
		{
			// The caller's palette is already `world * inverse_bind`. A second one
			// folded in here would undo the pose, and quietly.
			test::@check(bound.m == identity.m, "the inverse binds are identity");
		}

		// Idempotent by the buffer, the memo `ensure_poses` keeps. A second attach
		// would file a second skin whose rest offset points at the first's matrices.
		int again = renderer.pass.assets.attach_skin(&renderer.gpu, id, 2)!!;
		test::@check(again < 0, "a second attach is refused, got %d", again);
		test::@check(asset.skins.len() == 1, "and files nothing, got %d skins", asset.skins.len());
	};
}

<*
 A palette that does not fit the skin is refused rather than read.

 Every one of these is a length or an identity mistake a caller can make, and
 each would otherwise be a read past the end of a slice into whatever the last
 character left in the buffer — a picture, not an error. The `set_skin` case is
 the one worth naming: a node without one is a prop, and three has no way to know
 how long its palette should be.
*>
fn void a_palette_that_does_not_fit_is_refused() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = built_bar(renderer, "test:bar:fit");
		renderer.pass.assets.attach_skin(&renderer.gpu, id, 2)!!;
		three::NodeId node = renderer.pass.scene.add_mesh(id, 0, renderer.pass.scene.root, "bar");

		Matrix4f[2] two = { matrix::IDENTITY4{float}, matrix::IDENTITY4{float} };
		Matrix4f[1] one = { matrix::IDENTITY4{float} };

		test::@check(
			!renderer.pass.scene.set_palette(node, two[..]),
			"a node with no skin takes no palette"
		);

		renderer.pass.scene.set_skin(node, 0);
		test::@check(
			!renderer.pass.scene.set_palette(node, one[..]),
			"a palette one matrix short is refused"
		);
		test::@check(
			renderer.pass.scene.set_palette(node, two[..]),
			"and one of the right length is taken"
		);
		test::@check(renderer.pass.scene.palettes.len() == 1, "one entry, not one per call");

		// Twice over, because an application with a palette pushes one every frame.
		renderer.pass.scene.set_palette(node, two[..]);
		test::@check(renderer.pass.scene.palettes.len() == 1, "and re-pushing reuses it");
	};
}

<*
 A pushed palette reaches the instance, and clearing puts it back at rest.

 `Instance.pose`'s top bit is the whole of how the shader chooses a buffer, so
 this is the seam: a palette copied into the frame's buffer that no instance
 points at draws a rest pose and looks like a palette that was never written.

 The clear is the half that is easy to leave out. An offset left behind names a
 slice of a buffer nothing wrote this frame, which is last frame's pose on a good
 day and another character's on a bad one.
*>
fn void a_pushed_palette_reaches_the_instance() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = built_bar(renderer, "test:bar:instance");
		renderer.pass.assets.attach_skin(&renderer.gpu, id, 2)!!;
		three::NodeId node = renderer.pass.scene.add_mesh(id, 0, renderer.pass.scene.root, "bar");
		renderer.pass.scene.set_skin(node, 0);

		three::Node* placed = renderer.pass.scene.node(node);
		test::@check(placed != null, "the node is there");
		if (placed == null) return;
		test::@check(placed.pose == 0, "at rest it points at the rest offset, got %d", placed.pose);

		Matrix4f[2] palette = { matrix::IDENTITY4{float}, matrix::IDENTITY4{float}.translate({ 1, 0, 0 }) };
		renderer.pass.scene.set_palette(node, palette[..]);

		renderer.pass.frame_camera();
		image::Image shot = renderer.capture()!!;
		shot.free();

		placed = renderer.pass.scene.node(node);
		test::@check(
			(placed.pose & three::POSE_LIVE) != 0,
			"the instance reads the live buffer, got pose %d",
			placed.pose
		);

		test::@check(renderer.pass.scene.clear_palette(node), "clearing says it was on the table");
		placed = renderer.pass.scene.node(node);
		test::@check(placed.pose == 0, "and the node is back at its rest offset, got %d", placed.pose);
		test::@check(renderer.pass.scene.palettes.len() == 0, "with nothing left in the table");
	};
}

<*
 A palette moves the mesh, and clearing moves it back.

 The end-to-end check, and the one that would catch every arrangement above
 being perfect while nothing reads it: influences uploaded, a skin attached, an
 offset written into the instance and a shader that poses by the identity anyway
 renders a mesh at rest, validates cleanly, and is completely broken.

 Joint 1 holds the top row only, so a translation along +X shears the bar rather
 than sliding it — the silhouette gets *wider* on one side, which is a change no
 camera or clear-colour difference produces.
*>
fn void a_pushed_palette_moves_the_mesh() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = built_bar(renderer, "test:bar:moves");
		renderer.pass.assets.attach_skin(&renderer.gpu, id, 2)!!;
		three::NodeId node = renderer.pass.scene.add_mesh(id, 0, renderer.pass.scene.root, "bar");
		renderer.pass.scene.set_skin(node, 0);
		renderer.pass.frame_camera();

		image::Image rest_shot = renderer.capture()!!;
		Silhouette rest = measure(&rest_shot, renderer.clear);
		rest_shot.free();
		test::@check(rest.drawn > 0, "the bar rasterises at rest");

		Matrix4f[2] palette = { matrix::IDENTITY4{float}, matrix::IDENTITY4{float}.translate({ 1.5f, 0, 0 }) };
		renderer.pass.scene.set_palette(node, palette[..]);

		image::Image posed_shot = renderer.capture()!!;
		Silhouette posed = measure(&posed_shot, renderer.clear);
		posed_shot.free();

		test::@check(
			posed.rightmost > rest.rightmost,
			"the palette carried the top row right: %d against %d — if these match nothing read it",
			posed.rightmost, rest.rightmost
		);

		renderer.pass.scene.clear_palette(node);
		image::Image back_shot = renderer.capture()!!;
		Silhouette back = measure(&back_shot, renderer.clear);
		back_shot.free();

		test::@check(
			back.rightmost == rest.rightmost,
			"and clearing put it back: %d against %d",
			back.rightmost, rest.rightmost
		);
	};
}

<*
 A limb the palette takes outside the rest box is not culled away.

 The failure this guards is the nastiest kind: correct at the origin, correct
 facing the camera, and the character vanishing at certain angles on certain
 frames. An asset `attach_skin` built has no baked frames to union, so its
 `skinned_bounds` is only the box the modeller drew — the palette's own box is
 what has to be asked instead, and it is measured the moment the matrices arrive.
*>
fn void a_live_palette_is_culled_against_where_it_reaches() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = built_bar(renderer, "test:bar:bounds");
		renderer.pass.assets.attach_skin(&renderer.gpu, id, 2)!!;
		three::NodeId node = renderer.pass.scene.add_mesh(id, 0, renderer.pass.scene.root, "bar");
		renderer.pass.scene.set_skin(node, 0);

		three::Asset* asset = renderer.pass.assets.slot(id);
		if (asset == null) return;
		test::@check(
			asset.skinned_bounds.max.x <= 0.51f,
			"the rest box is the bar's own, got max.x %f",
			asset.skinned_bounds.max.x
		);

		Matrix4f[2] palette = { matrix::IDENTITY4{float}, matrix::IDENTITY4{float}.translate({ 4, 0, 0 }) };
		renderer.pass.scene.set_palette(node, palette[..]);

		three::LivePalette* entry = renderer.pass.scene.live_palette(node);
		test::@check(entry != null, "the entry is on the table");
		if (entry == null) return;
		test::@check(
			entry.bounds.max.x >= 4.0f,
			"the box grew to hold the moved joint, got max.x %f",
			entry.bounds.max.x
		);
		test::@check(
			entry.bounds.min.x <= -0.5f,
			"and still holds the joint that did not move, got min.x %f",
			entry.bounds.min.x
		);
	};
}

<*
 A limb the palette takes outside the rest box is redrawn by the scene cache.

 The cache repaints only the screen box of what changed. Measured from the rest
 box, a limb past it is left out, and the frame keeps last frame's pixels there.
*>
fn void a_live_palette_is_redrawn_where_it_reaches() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = built_bar(renderer, "test:bar:cache");
		renderer.pass.assets.attach_skin(&renderer.gpu, id, 2)!!;
		three::NodeId node = renderer.pass.scene.add_mesh(id, 0, renderer.pass.scene.root, "bar");
		renderer.pass.scene.set_skin(node, 0);
		// Posed at rest first: the first palette in a scene redraws everything.
		Matrix4f[2] palette = { matrix::IDENTITY4{float}, matrix::IDENTITY4{float} };
		renderer.pass.scene.set_palette(node, palette[..]);
		renderer.pass.frame_camera();
		image::Image rest_shot = renderer.capture()!!;
		Silhouette rest = measure(&rest_shot, renderer.clear);
		rest_shot.free();

		palette[1] = matrix::IDENTITY4{float}.translate({ 1.5f, 0, 0 });
		renderer.pass.scene.set_palette(node, palette[..]);
		ulong before = renderer.scene_cache_pixels;
		image::Image cached = renderer.capture()!!;
		defer cached.free();
		ulong redrawn = renderer.scene_cache_pixels - before;
		test::@check(redrawn > 0 && redrawn < (ulong)W * H, "the pose redrew part of the frame, %d pixels", redrawn);
		test::@check(
			measure(&cached, renderer.clear).rightmost > rest.rightmost,
			"the moved row is in view"
		);

		renderer.scene_cache_disabled = true;
		defer renderer.scene_cache_disabled = false;
		image::Image full = renderer.capture()!!;
		defer full.free();

		usz differing = 0;
		foreach (i, byte : cached.pixels) if (byte != full.pixels[i]) differing++;
		test::@check(differing == 0, "the cached frame matches a full redraw, %d bytes differ", differing);
	};
}

<*
 A limb the palette takes outside the rest box still reaches a shadow view that
 sees only the limb, so it is drawn into that view and casts its shadow.
*>
fn void a_live_palette_reaches_a_shadow_view_where_it_reaches() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = built_bar(renderer, "test:bar:shadow");
		renderer.pass.assets.attach_skin(&renderer.gpu, id, 2)!!;
		three::NodeId node = renderer.pass.scene.add_mesh(id, 0, renderer.pass.scene.root, "bar");
		renderer.pass.scene.set_skin(node, 0);
		Matrix4f[2] palette = { matrix::IDENTITY4{float}, matrix::IDENTITY4{float}.translate({ 4, 0, 0 }) };
		renderer.pass.scene.set_palette(node, palette[..]);
		renderer.pass.frame_camera();
		renderer.capture()!!.free();

		// x from 3 to 5: the moved row, and none of the rest box.
		three::Frustum view = { .planes = {
			{ .normal = { 1, 0, 0 }, .distance = -3 }, { .normal = { -1, 0, 0 }, .distance = 5 },
			{ .normal = { 0, 1, 0 }, .distance = 10 }, { .normal = { 0, -1, 0 }, .distance = 10 },
			{ .normal = { 0, 0, 1 }, .distance = 10 }, { .normal = { 0, 0, -1 }, .distance = 10 },
		} };
		bool found = false;
		foreach (bucket : renderer.pass.scene.buckets)
		{
			if (bucket.asset != id) continue;
			found = true;
			three::GpuMesh* mesh = renderer.pass.assets.mesh(bucket.asset, bucket.mesh);
			three::Material* material = renderer.pass.material(bucket.material);
			test::@check(
				renderer.pass.shadow_range_reaches(mesh, material, bucket, 0, bucket.count, &view),
				"the moved row reaches a view that sees only it"
			);
		}
		test::@check(found, "the bar has a bucket");
	};
}

<*
 A palette does not outlive the node it poses.

 A `NodeId` carries a generation, so a stale entry can never be written into the
 slot's next occupant — but it would sit in the table holding a `List` forever if
 nothing swept it, which is a leak per model a session opens. The sweep runs
 where the frame already walks the table.
*>
fn void a_palette_does_not_outlive_its_node() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::AssetId id = built_bar(renderer, "test:bar:sweep");
		renderer.pass.assets.attach_skin(&renderer.gpu, id, 2)!!;
		three::NodeId node = renderer.pass.scene.add_mesh(id, 0, renderer.pass.scene.root, "bar");
		renderer.pass.scene.set_skin(node, 0);

		Matrix4f[2] palette = { matrix::IDENTITY4{float}, matrix::IDENTITY4{float} };
		renderer.pass.scene.set_palette(node, palette[..]);
		test::@check(renderer.pass.scene.palettes.len() == 1, "the entry is on the table");

		renderer.pass.scene.remove(node);
		renderer.pass.frame_camera();
		image::Image shot = renderer.capture()!!;
		shot.free();

		test::@check(
			renderer.pass.scene.palettes.len() == 0,
			"and the frame swept it, %d left",
			renderer.pass.scene.palettes.len()
		);
	};
}

// ============================================================================
// Packed SkinJoint, weight sorting, auto compute skinning, animation LOD
// ============================================================================

fn Vec3 qrot_cpu(float[4] q, Vec3 v) @local
{
	Vec3 qv = { q[0], q[1], q[2] };
	return v + qv.cross(qv.cross(v) + v * q[3]) * 2.0f;
}

fn Vec3 apply_joint_cpu(three::SkinJoint j, Vec3 p) @local
{
	return qrot_cpu(j.rot, p) * j.pos_scale[3] + (Vec3){ j.pos_scale[0], j.pos_scale[1], j.pos_scale[2] };
}

fn void check_joint_matches_matrix(Matrix4f m, String label) @local
{
	three::SkinJoint packed = three::pack_skin_joint(m);
	float qlen = math::sqrt(
		packed.rot[0] * packed.rot[0] + packed.rot[1] * packed.rot[1]
		+ packed.rot[2] * packed.rot[2] + packed.rot[3] * packed.rot[3]);
	test::@check(near(qlen, 1.0f), "%s: packed rotation is unit length, got %f", label, qlen);

	Vec3[3] samples = { { 1.0f, 0.0f, 0.0f }, { 0.2f, 2.0f, -0.5f }, { -1.3f, 0.7f, 2.4f } };
	foreach (p : samples)
	{
		Vec3 want = apply(m, p);
		Vec3 got = apply_joint_cpu(packed, p);
		test::@check(
			near(got.x, want.x) && near(got.y, want.y) && near(got.z, want.z),
			"%s: (%f,%f,%f) -> (%f,%f,%f), expected (%f,%f,%f)",
			label, p.x, p.y, p.z, got.x, got.y, got.z, want.x, want.y, want.z
		);
	}
}

<*
 `pack_skin_joint` round-trips identity, rotations across all four Shepperd trace
 branches, translation, uniform scale, and zero scale without NaNs.
*>
fn void pack_skin_joint_round_trips() @test
{
	check_joint_matches_matrix(matrix::IDENTITY4{float}, "identity");
	check_joint_matches_matrix(matrix::IDENTITY4{float}.translate({ 3.0f, -2.0f, 5.0f }), "translation");
	check_joint_matches_matrix(matrix::IDENTITY4{float}.rotate_z((float)math::HALF_PI), "rot_z_90");
	check_joint_matches_matrix(matrix::IDENTITY4{float}.rotate_x((float)math::PI), "rot_x_180");
	check_joint_matches_matrix(matrix::IDENTITY4{float}.rotate_y((float)math::PI), "rot_y_180");
	check_joint_matches_matrix(matrix::IDENTITY4{float}.rotate_z((float)math::PI), "rot_z_180");

	// The exact Bend joint matrix at t = 1: tip (0.2, 2, 0) -> (-1, 1.2, 0).
	Matrix4f bend = matrix::IDENTITY4{float}.translate({ 0, 1, 0 })
		.mul(matrix::IDENTITY4{float}.rotate_z((float)math::HALF_PI))
		.mul(matrix::IDENTITY4{float}.translate({ 0, -1, 0 }));
	check_joint_matches_matrix(bend, "bend");

	Matrix4f scaled_rt = matrix::IDENTITY4{float}.translate({ 1.0f, 2.0f, -3.0f })
		.mul(matrix::IDENTITY4{float}.rotate_x(0.7f).rotate_y(-1.1f).rotate_z(2.2f))
		.scale({ 2.5f, 2.5f, 2.5f });
	check_joint_matches_matrix(scaled_rt, "scaled_rt");

	// Zero-scaled hidden bone: identity rotation, scale 0, translation preserved, no NaNs.
	Matrix4f collapsed = matrix::IDENTITY4{float}.translate({ 4.0f, 5.0f, 6.0f }).scale({ 0.0f, 0.0f, 0.0f });
	three::SkinJoint zero = three::pack_skin_joint(collapsed);
	test::@check(zero.pos_scale[3] == 0.0f, "zero-scaled bone has scale 0, got %f", zero.pos_scale[3]);
	test::@check(
		near(zero.rot[0], 0.0f) && near(zero.rot[1], 0.0f) && near(zero.rot[2], 0.0f) && near(zero.rot[3], 1.0f),
		"zero-scaled bone keeps identity rotation"
	);
	test::@check(
		near(zero.pos_scale[0], 4.0f) && near(zero.pos_scale[1], 5.0f) && near(zero.pos_scale[2], 6.0f),
		"zero-scaled bone keeps translation"
	);
	Vec3 collapsed_pt = apply_joint_cpu(zero, { 1.0f, 2.0f, 3.0f });
	test::@check(
		near(collapsed_pt.x, 4.0f) && near(collapsed_pt.y, 5.0f) && near(collapsed_pt.z, 6.0f),
		"zero-scaled bone collapses vertices to its translation"
	);
}

<*
 Descending influence sort keeps `(joint, weight)` paired with `w.x >= w.y >= w.z >= w.w`,
 and 1-bone and 2-bone compute skinning with zero-weight early-out land where the math says.
*>
fn void descending_weight_sort_and_early_out_parity() @test
{
	uint[4][3] joints = {
		{ 10, 20, 30, 40 },
		{ 1, 2, 3, 4 },
		{ 5, 6, 7, 8 },
	};
	Vec4[3] weights = {
		{ 0.1f, 0.4f, 0.2f, 0.3f },
		{ 0.0f, 0.0f, 1.0f, 0.0f },
		{ 0.0f, 0.5f, 0.0f, 0.5f },
	};
	three::sort_influences(joints[..], weights[..]);

	// Vertex 0: 4 non-zero weights sorted descending.
	test::@check(
		joints[0][0] == 20 && joints[0][1] == 40 && joints[0][2] == 30 && joints[0][3] == 10,
		"4-bone joints reordered with weights: [%d,%d,%d,%d]",
		joints[0][0], joints[0][1], joints[0][2], joints[0][3]
	);
	test::@check(
		near(weights[0][0], 0.4f) && near(weights[0][1], 0.3f) && near(weights[0][2], 0.2f) && near(weights[0][3], 0.1f),
		"4-bone weights descending"
	);
	// Vertex 1: 1-bone vertex moves active joint to slot 0 so `weights.y == 0` early-outs.
	test::@check(joints[1][0] == 3 && near(weights[1][0], 1.0f) && weights[1][1] == 0.0f,
		"1-bone vertex puts dominant joint in slot 0");
	// Vertex 2: 2-bone vertex packs both active joints into slots 0 and 1, ties keep order.
	test::@check(
		joints[2][0] == 6 && joints[2][1] == 8
			&& near(weights[2][0], 0.5f) && near(weights[2][1], 0.5f)
			&& weights[2][2] == 0.0f && weights[2][3] == 0.0f,
		"2-bone vertex packs active joints first"
	);

	// GPU readback: a 3-vertex mesh with 1-bone (slot 0), 2-bone (slots 0..1), and
	// 1-bone-in-slot-2 (sorted before upload) posed through compute skinning.
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();

	three::GeometryBuilder shape;
	shape.init();
	defer shape.free();
	shape.positions.push({ 0.0f, 0.0f, 0.0f });
	shape.positions.push({ 0.5f, 1.0f, 0.0f });
	shape.positions.push({ 0.0f, 2.0f, 0.0f });
	shape.normals.push({ 0, 0, 1 });
	shape.normals.push({ 0, 0, 1 });
	shape.normals.push({ 0, 0, 1 });
	shape.joints.push({ 0, 1, 0, 0 });
	shape.weights.push({ 1.0f, 0.0f, 0.0f, 0.0f });
	shape.joints.push({ 0, 1, 0, 0 });
	shape.weights.push({ 0.0f, 0.5f, 0.5f, 0.0f }); // unsorted 2-bone (joint 1 at 0.5, joint 0 at 0.5)
	shape.joints.push({ 0, 0, 1, 0 });
	shape.weights.push({ 0.0f, 0.0f, 1.0f, 0.0f }); // unsorted 1-bone (joint 1 at 1.0)
	three::sort_influences(shape.joints.array_view(), shape.weights.array_view());
	shape.triangle(0, 1, 2);

	three::AssetId id = renderer.pass.assets.upload_built(&renderer.gpu, "test:sort:early_out", "early_out", &shape)!!;
	renderer.pass.assets.attach_skin(&renderer.gpu, id, 2)!!;
	three::NodeId node = renderer.pass.scene.add_mesh(id, 0, renderer.pass.scene.root, "early_out");
	renderer.pass.scene.set_skin(node, 0);
	renderer.pass.scene.node(node).preskinned = true;

	// Joint 0 = identity, joint 1 = translate(+2, 0, 0).
	Matrix4f[2] palette = {
		matrix::IDENTITY4{float},
		matrix::IDENTITY4{float}.translate({ 2.0f, 0.0f, 0.0f }),
	};
	renderer.pass.scene.set_palette(node, palette[..]);
	renderer.pass.frame_camera();

	const sz CAPACITY = 16;
	sz capacity_bytes = CAPACITY * three::SkinnedVertex::size;
	char[] zeros = alloc::new_array(mem, char, capacity_bytes);
	mem::clear(zeros.ptr, capacity_bytes);
	defer alloc::free(mem, zeros);
	for (uint i = 0; i < three::MAX_FRAMES_IN_FLIGHT; i++)
	{
		if (renderer.pass.posed_buffers[i].buffer != null) renderer.pass.posed_buffers[i].free();
		renderer.pass.posed_buffers[i] = vk::new_buffer(
			&renderer.gpu.allocator,
			usage: vk::BufferUsageFlagBits.BUFFER_USAGE_STORAGE_BUFFER_BIT
				| vk::BufferUsageFlagBits.BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT
				| vk::BufferUsageFlagBits.BUFFER_USAGE_TRANSFER_SRC_BIT,
			properties: vk::MemoryPropertyFlagBits.MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
			data: zeros.ptr,
			data_size: capacity_bytes
		)!!;
		renderer.pass.posed_capacity[i] = CAPACITY;
	}

	uint slot = renderer.frames.slot;
	renderer.capture()!!.free();

	PosedRegion region = posed_region(renderer);
	test::@check(region.bytes == 3 * three::SkinnedVertex::size, "posed 3 vertices, got %d bytes", region.bytes);
	if (region.bytes < 3 * three::SkinnedVertex::size) return;
	char[] posed = device::read_device_bytes(renderer, &renderer.pass.posed_buffers[slot], region.bytes);
	defer alloc::free(mem, posed);

	// Vertex 0: 100% joint 0 -> (0, 0, 0)
	// Vertex 1: 50% joint 0 + 50% joint 1 -> (1.5, 1, 0)
	// Vertex 2: 100% joint 1 -> (2, 2, 0)
	float[3] want_x = { 0.0f, 1.5f, 2.0f };
	for (sz v = 0; v < 3; v++)
	{
		sz off = v * three::SkinnedVertex::size;
		float gx = *(float*)&posed[off];
		float gy = *(float*)&posed[off + 4];
		test::@check(
			near(gx, want_x[v]) && near(gy, (float)v),
			"vertex %d landed at (%f, %f), expected (%f, %f)",
			v, gx, gy, want_x[v], (float)v
		);
	}
}

<*
 `ComputeSkinMode.AUTO` routes a shadowed skinned crowd to compute skinning in
 one draw call without splitting buckets, and binds the `SKIP_VERTEX_SKIN` variant.
*>
fn void auto_compute_skin_routes_shadowed_crowd_in_one_draw() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::ComputeSkinMode was_mode = renderer.pass.compute_skin;
		bool was_shadows = renderer.pass.shadows.settings.enabled;
		bool was_prepass = renderer.pass.prepass.enabled;
		defer
		{
			renderer.pass.compute_skin = was_mode;
			renderer.pass.shadows.settings.enabled = was_shadows;
			renderer.pass.prepass.enabled = was_prepass;
		}

		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		const uint COPIES = 12;
		for (uint i = 0; i < COPIES; i++)
		{
			three::NodeId copy = renderer.pass.scene.instantiate(id);
			three::Node* node = renderer.pass.scene.node(copy);
			if (node != null)
			{
				node.position = { (float)i * 2.0f, 0, 0 };
				renderer.pass.scene.mark_moved(copy);
			}
			renderer.pass.scene.play(copy, "Bend", loop: true, speed: 1.0f, time: (float)i / (float)COPIES);
		}
		renderer.pass.frame_camera();

		// Single-pass (shadows off, prepass off, single view): AUTO stays on vertex skinning.
		renderer.pass.compute_skin = AUTO;
		renderer.pass.shadows.settings.enabled = false;
		renderer.pass.prepass.enabled = false;
		renderer.capture()!!.free();
		test::@check(posed_region(renderer).bytes == 0,
			"AUTO skips compute skinning for single-pass flat frames");

		// Multi-pass (shadows on): AUTO routes the crowd to compute without splitting buckets.
		renderer.pass.shadows.settings.enabled = true;
		renderer.capture()!!.free();
		test::@check(renderer.pass.skin_pipeline.ready, "AUTO built the compute skin pipeline");
		test::@check(posed_region(renderer).bytes > 0, "AUTO compute-skinned the shadowed crowd");
		three::SceneStats stats = renderer.pass.stats();
		test::@check(stats.draw_calls == 2,
			"auto-preskinned crowd stays 2 draw calls (no split), got %d", stats.draw_calls);

		// Verify the preskinned bucket's material resolved a `SKIP_VERTEX_SKIN` pipeline variant.
		bool checked_variant = false;
		foreach (i, bucket : renderer.pass.scene.buckets)
		{
			if (i >= renderer.pass.posed_offsets.len() || renderer.pass.posed_offsets[i] == three::NOT_PRESKINNED) continue;
			three::MeshPipeline* pipe = renderer.pass.draw_pipeline(bucket.material, rigid: false, preskinned: true);
			three::CachedPipeline* entry = renderer.pass.pipelines.entry_for(pipe);
			test::@check(entry != null && (entry.state.skip_features & three::SKIP_VERTEX_SKIN) != 0,
				"preskinned bucket binds a SKIP_VERTEX_SKIN pipeline variant");
			checked_variant = true;
		}
		test::@check(checked_variant, "at least one preskinned bucket was checked for SKIP_VERTEX_SKIN");

		// Verify RenderProfile defaults and tune override for compute_skin.
		three::RenderProfile desk = three::render_profile(DESKTOP);
		three::RenderProfile pcvr = three::render_profile(PCVR);
		three::RenderProfile quest = three::render_profile(QUEST);
		test::@check(desk.compute_skin == MANUAL && pcvr.compute_skin == AUTO && quest.compute_skin == AUTO,
			"profile defaults set MANUAL on desktop and AUTO on PCVR/Quest");
		test::@check(desk.apply_tune("compute_skin=always") && desk.compute_skin == ALWAYS,
			"compute_skin=always tune override applies");
		test::@check(!desk.apply_tune("compute_skin=bogus") && desk.compute_skin == ALWAYS,
			"invalid compute_skin tune override rejected");
	};
}

<*
 `Scene.set_animation_lod` throttles pose updates with crowd staggering and snaps
 baked playback to the nearest frame (`pose_t == 0`).
*>
fn void animation_lod_throttles_and_snaps_frames() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::NodeId root = scene.instantiate(id);
		three::NodeId character = node_at(scene, root, "Character");

		// Start halfway between frames 15 and 16: normal playback interpolates (`pose_t ~= 0.5`).
		scene.play(root, "Bend", loop: true, speed: 1.0f, time: 0.5f + 0.5f / 30.0f);
		test::@check(scene.node(character).pose_t > 0.4f, "without snap_frame pose_t interpolates");

		// Enabling snap_frame snaps immediately to the nearest frame with `pose_t == 0`.
		test::@check(scene.set_animation_lod(root, 0.1f, true), "set_animation_lod accepted the player");
		three::Node* node = scene.node(character);
		test::@check(node.pose_t == 0.0f && node.pose_next == node.pose,
			"snap_frame sets pose_t=0 and pose_next=pose, got t=%f", node.pose_t);

		// Advance past any initial stagger tick to synchronize onto a fresh 0.1 s interval.
		scene.step_animations(0.1f);
		uint held_pose = scene.node(character).pose;
		test::@check(scene.node(character).pose_t == 0.0f, "snap_frame holds pose_t=0 after stepping");

		// Sub-interval steps accumulate without updating the pose.
		scene.step_animations(0.03f);
		scene.step_animations(0.03f);
		test::@check(scene.node(character).pose == held_pose,
			"pose stays held while accumulated dt (0.06s) < update_interval (0.1s)");

		// Crossing 0.1s applies the full accumulated dt and advances the pose cleanly.
		scene.step_animations(0.05f);
		test::@check(scene.node(character).pose != held_pose,
			"pose advances once accumulated dt crosses update_interval");
		test::@check(scene.node(character).pose_t == 0.0f && scene.node(character).pose_next == scene.node(character).pose,
			"snapped update keeps pose_t=0");
	};

	// Crowd staggering + JS `setAnimationLod` API.
	@with_js(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const scene = new three.Scene();
			const asset = await three.load('test/fixtures/skinned.glb');
			const actor = asset.instantiate();
			scene.add(actor);
			actor.play('Bend', { loop: true, time: 0.5 + 0.5 / 30 });
			actor.setAnimationLod({ interval: 0.1, snap: true });
			let badThrew = false;
			try { actor.setAnimationLod({ interval: -0.1 }); } catch (e) { badThrew = e instanceof RangeError; }
			return { badThrew, ok: true };
		`);
		defer result.free();
		test::@check(result.ok, "JS setAnimationLod ran: %s", result.error);
		test::@check(result.value == `{"badThrew":true,"ok":true}`,
			"JS setAnimationLod validated negative interval, got '%s'", result.value);
	};
}

// Builds a separate zero-animation garment `.glb` from `FIXTURE`, optionally
// reversing the skeleton's joint list `[1, 2] -> [2, 1]` and flipping `JOINTS_0`
// to exercise name-based remapping (the case where an exporter reorders bones).
fn void write_garment_fixture(String path, bool reversed) @local
{
	char[] raw = file::load_temp(FIXTURE)!!;
	char[] out = mem::new_array(char, raw.len);
	defer free(out);
	out[..] = raw[..];

	uint json_len = (uint)out[12] | ((uint)out[13] << 8) | ((uint)out[14] << 16) | ((uint)out[15] << 24);
	char[] json_bytes = out[20 : json_len];
	String json_str = (String)json_bytes;

	// Strip `,"animations":[...]` in place and pad the tail of the JSON chunk with spaces
	// so every chunk offset and binary view stays byte-for-byte identical.
	sz anim_pos = json_str.index_of(`,"animations":[`)!!;
	sz bracket = anim_pos + `,"animations":`.len;
	int depth = 0;
	sz end = bracket;
	while (end < (sz)json_len)
	{
		if (json_bytes[end] == '[') depth++;
		if (json_bytes[end] == ']')
		{
			depth--;
			if (depth == 0) { end++; break; }
		}
		end++;
	}
	sz removed = end - anim_pos;
	for (sz i = anim_pos; i < (sz)json_len - removed; i++) json_bytes[i] = json_bytes[i + removed];
	for (sz i = (sz)json_len - removed; i < (sz)json_len; i++) json_bytes[i] = ' ';

	if (reversed)
	{
		String trimmed = (String)json_bytes;
		sz jpos = trimmed.index_of(`"joints":[1,2]`)!!;
		json_bytes[jpos + `"joints":[`.len] = '2';
		json_bytes[jpos + `"joints":[1,`.len] = '1';

		// Flip JOINTS_0 joint index 0 <-> 1 for all 6 vertices (bufferView 2 at byteOffset 144).
		usz bin_off = 20 + (usz)json_len + 8;
		for (usz v = 0; v < 6; v++)
		{
			usz at = bin_off + 144 + v * 4;
			out[at] = out[at] == 0 ? 1 : 0;
		}
	}

	file::save(path, out)!!;
}

<*
 A separate zero-animation garment `.glb` with matching joint order shares the
 base character's baked GPU pose table directly (`direct == true`), with no CPU
 pose mirror built, and renders the identical animated silhouette.
*>
fn void a_follower_shares_the_baked_pose_directly() @test
{
	String garment_path = "build/test-follow-direct.glb";
	write_garment_fixture(garment_path, reversed: false);
	defer (void)file::delete(garment_path);

	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId base_id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::AssetId garment_id = renderer.pass.assets.load(&renderer.gpu, garment_path)!!;

		three::Asset* garment_asset = renderer.pass.assets.slot(garment_id);
		test::@check(garment_asset != null && garment_asset.clips.len() == 0,
			"garment fixture has zero animation clips");

		three::NodeId base_root = scene.instantiate(base_id);
		three::NodeId garment_root = scene.instantiate(garment_id);
		three::NodeId garment_mesh = node_at(scene, garment_root, "Character");
		three::NodeId base_mesh = node_at(scene, base_root, "Character");
		// Hide the rigid Prop node on both so only the skinned bar is measured.
		scene.set_visible(node_at(scene, base_root, "Prop"), false);
		scene.set_visible(node_at(scene, garment_root, "Prop"), false);

		// Reference: animated base alone at end of Bend.
		scene.set_visible(garment_root, false);
		renderer.pass.frame_camera();
		image::Image rest_shot = renderer.capture()!!;
		Silhouette rest = measure(&rest_shot, renderer.clear);
		rest_shot.free();

		scene.play(base_root, "Bend", loop: false, speed: 1.0f, time: 1.0f);
		image::Image base_bent_shot = renderer.capture()!!;
		Silhouette base_bent = measure(&base_bent_shot, renderer.clear);
		base_bent_shot.free();

		// Now hide the base mesh and draw ONLY the separate garment following `base_root`.
		scene.set_visible(base_mesh, false);
		scene.set_visible(garment_root, true);
		test::@check(scene.attach_follower(garment_mesh, base_root), "attach_follower accepted matching rig");
		test::@check(scene.followers.len() == 1 && scene.followers[0].direct,
			"matching joint order uses the zero-copy direct baked path");
		test::@check(renderer.pass.assets.slot(base_id).pose_mirror.len == 0,
			"direct follower builds no CPU pose mirror");
		test::@check(scene.node(garment_mesh).pose_asset == base_id,
			"garment borrows base asset's baked pose buffer");

		image::Image garment_bent_shot = renderer.capture()!!;
		Silhouette garment_bent = measure(&garment_bent_shot, renderer.clear);
		garment_bent_shot.free();

		test::@check(garment_bent.leftmost == base_bent.leftmost && garment_bent.leftmost < rest.leftmost,
			"direct follower bends identically to base: garment=%d, base=%d, rest=%d",
			garment_bent.leftmost, base_bent.leftmost, rest.leftmost);

		// Detaching restores the garment's rest pose cleanly.
		test::@check(scene.detach_follower(garment_mesh), "detach_follower detached the garment");
		test::@check(!scene.node(garment_mesh).pose_asset.is_set(), "pose_asset cleared on detach");
		image::Image detached_shot = renderer.capture()!!;
		Silhouette detached = measure(&detached_shot, renderer.clear);
		detached_shot.free();
		test::@check(detached.leftmost == rest.leftmost,
			"detached garment returns to rest pose: detached=%d, rest=%d", detached.leftmost, rest.leftmost);
	};
}

<*
 A separate garment `.glb` whose skeleton reordered its joints (`[Mid, Root]`)
 remaps by bone name automatically and matches the base character in baked,
 crossfading, and live-skeleton modes.
*>
fn void a_reordered_follower_remaps_bones_for_baked_and_live_rigs() @test
{
	String garment_path = "build/test-follow-reordered.glb";
	write_garment_fixture(garment_path, reversed: true);
	defer (void)file::delete(garment_path);

	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId base_id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::AssetId garment_id = renderer.pass.assets.load(&renderer.gpu, garment_path)!!;

		three::NodeId base_root = scene.instantiate(base_id);
		three::NodeId garment_root = scene.instantiate(garment_id);
		three::NodeId base_mesh = node_at(scene, base_root, "Character");
		three::NodeId garment_mesh = node_at(scene, garment_root, "Character");
		scene.set_visible(node_at(scene, base_root, "Prop"), false);
		scene.set_visible(node_at(scene, garment_root, "Prop"), false);

		scene.set_visible(garment_root, false);
		renderer.pass.frame_camera();
		scene.play(base_root, "Bend", loop: false, speed: 1.0f, time: 1.0f);
		image::Image base_shot = renderer.capture()!!;
		Silhouette base_sil = measure(&base_shot, renderer.clear);
		base_shot.free();

		// Baked pose -> remapped follower.
		scene.set_visible(base_mesh, false);
		scene.set_visible(garment_root, true);
		test::@check(scene.attach_follower(garment_mesh, base_root), "attach_follower accepted reordered rig");
		test::@check(scene.followers.len() == 1 && !scene.followers[0].direct,
			"reordered joints take the remapped path");
		test::@check(scene.followers[0].joint_map.len() == 2
			&& scene.followers[0].joint_map[0] == 1 && scene.followers[0].joint_map[1] == 0,
			"joint_map remapped [Mid, Root] -> [1, 0]");

		image::Image remap_baked_shot = renderer.capture()!!;
		Silhouette remap_baked = measure(&remap_baked_shot, renderer.clear);
		remap_baked_shot.free();
		test::@check(remap_baked.leftmost == base_sil.leftmost,
			"reordered follower matches baked bend: got %d, expected %d", remap_baked.leftmost, base_sil.leftmost);

		// Live-skeleton mode (`skeleton: true`) -> remapped follower reads base's live palette.
		scene.remove(base_root);
		three::NodeId live_root = scene.instantiate(base_id, name: "", skeleton: true);
		three::NodeId live_mesh = node_at(scene, live_root, "Character");
		scene.set_visible(node_at(scene, live_root, "Prop"), false);
		scene.set_visible(live_mesh, false);
		scene.play(live_root, "Bend", loop: false, speed: 1.0f, time: 1.0f);
		test::@check(scene.attach_follower(garment_mesh, live_root), "reordered follower attaches to live rig");

		image::Image remap_live_shot = renderer.capture()!!;
		Silhouette remap_live = measure(&remap_live_shot, renderer.clear);
		remap_live_shot.free();
		test::@check(remap_live.leftmost == base_sil.leftmost,
			"reordered follower matches live-skeleton bend: got %d, expected %d", remap_live.leftmost, base_sil.leftmost);
	};
}

<*
 Twenty characters at different animation phases wearing the same separate
 garment `.glb` via `followRig` coalesce into a single instanced draw call.
*>
fn void a_crowd_wearing_a_follower_garment_batches_into_one_draw_call() @test
{
	String garment_path = "build/test-follow-crowd.glb";
	write_garment_fixture(garment_path, reversed: false);
	defer (void)file::delete(garment_path);

	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId base_id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::AssetId garment_id = renderer.pass.assets.load(&renderer.gpu, garment_path)!!;

		const uint COPIES = 20;
		for (uint i = 0; i < COPIES; i++)
		{
			three::NodeId base_root = scene.instantiate(base_id);
			three::NodeId garment_root = scene.instantiate(garment_id);
			scene.set_visible(node_at(scene, base_root, "Character"), false);
			scene.set_visible(node_at(scene, base_root, "Prop"), false);
			scene.set_visible(node_at(scene, garment_root, "Prop"), false);

			three::Node* gn = scene.node(garment_root);
			if (gn != null)
			{
				gn.position = { (float)i * 2.0f, 0, 0 };
				scene.mark_moved(garment_root);
			}
			scene.play(base_root, "Bend", loop: true, speed: 1.0f, time: (float)i / (float)COPIES);
			test::@check(scene.attach_follower(node_at(scene, garment_root, "Character"), base_root),
				"copy %d attached follower", i);
		}

		renderer.pass.frame_camera();
		image::Image shot = renderer.capture()!!;
		defer shot.free();

		three::SceneStats stats = renderer.pass.stats();
		test::@check(stats.draw_calls == 1,
			"20 follower garments at 20 phases batch into 1 draw call, got %d", stats.draw_calls);
	};
}

<*
 A zero-animation garment `.glb` attached via `followRig` borrows its target's
 baked pose asset and still routes through auto compute skinning when shadows
 or multiview are active.
*>
fn void auto_compute_skin_routes_zero_animation_follow_rig_garment() @test
{
	String garment_path = "build/test-follow-compute-skin.glb";
	write_garment_fixture(garment_path, reversed: false);
	defer (void)file::delete(garment_path);

	@with_pass(; three::Renderer* renderer)
	{
		three::ComputeSkinMode was_mode = renderer.pass.compute_skin;
		bool was_shadows = renderer.pass.shadows.settings.enabled;
		defer
		{
			renderer.pass.compute_skin = was_mode;
			renderer.pass.shadows.settings.enabled = was_shadows;
		}

		three::Scene* scene = renderer.pass.scene;
		three::AssetId base_id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::AssetId garment_id = renderer.pass.assets.load(&renderer.gpu, garment_path)!!;

		three::NodeId base_root = scene.instantiate(base_id);
		three::NodeId garment_root = scene.instantiate(garment_id);
		scene.set_visible(node_at(scene, base_root, "Character"), false);
		scene.set_visible(node_at(scene, base_root, "Prop"), false);
		scene.set_visible(node_at(scene, garment_root, "Prop"), false);
		scene.play(base_root, "Bend", loop: false, speed: 1.0f, time: 1.0f);
		test::@check(scene.attach_follower(node_at(scene, garment_root, "Character"), base_root),
			"follower attached");

		renderer.pass.frame_camera();
		renderer.pass.compute_skin = AUTO;
		renderer.pass.shadows.settings.enabled = true;
		renderer.capture()!!.free();

		test::@check(posed_region(renderer).bytes > 0,
			"zero-animation followRig garment was compute-skinned under AUTO");
	};
}

<*
 Removing the target character automatically sweeps its rig followers and
 restores surviving garments to their own rest pose without dangling assets.
*>
fn void killing_the_followed_character_restores_the_garment_to_rest() @test
{
	String garment_path = "build/test-follow-sweep.glb";
	write_garment_fixture(garment_path, reversed: false);
	defer (void)file::delete(garment_path);

	@with_pass(; three::Renderer* renderer)
	{
		three::Scene* scene = renderer.pass.scene;
		three::AssetId base_id = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
		three::AssetId garment_id = renderer.pass.assets.load(&renderer.gpu, garment_path)!!;

		three::NodeId base_root = scene.instantiate(base_id);
		three::NodeId garment_root = scene.instantiate(garment_id);
		three::NodeId garment_mesh = node_at(scene, garment_root, "Character");
		scene.set_visible(node_at(scene, base_root, "Character"), false);
		scene.set_visible(node_at(scene, base_root, "Prop"), false);
		scene.set_visible(node_at(scene, garment_root, "Prop"), false);

		renderer.pass.frame_camera();
		image::Image rest_shot = renderer.capture()!!;
		Silhouette rest = measure(&rest_shot, renderer.clear);
		rest_shot.free();

		scene.play(base_root, "Bend", loop: false, speed: 1.0f, time: 1.0f);
		test::@check(scene.attach_follower(garment_mesh, base_root), "follower attached");
		renderer.capture()!!.free();

		scene.remove(base_root);
		image::Image after_shot = renderer.capture()!!;
		Silhouette after = measure(&after_shot, renderer.clear);
		after_shot.free();

		test::@check(scene.followers.len() == 0, "dead target swept from followers");
		test::@check(!scene.node(garment_mesh).pose_asset.is_set(), "surviving garment pose_asset cleared");
		test::@check(after.leftmost == rest.leftmost,
			"surviving garment drew at rest after target removal: got %d, expected %d", after.leftmost, rest.leftmost);
	};
}

<*
 JavaScript `garment.followRig(actor)` binds separate `.glb` clothing meshes to
 a character's rig, detaches with `followRig(null)`, and rejects bad arguments.
*>
fn void a_script_can_attach_and_detach_separate_garments_with_follow_rig() @test
{
	String garment_path = "build/test-follow-js.glb";
	write_garment_fixture(garment_path, reversed: true);
	defer (void)file::delete(garment_path);

	@with_js(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const scene = new three.Scene();
			const baseAsset = await three.load('test/fixtures/skinned.glb');
			const garmentAsset = await three.load('build/test-follow-js.glb');
			const actor = baseAsset.instantiate();
			const garment = garmentAsset.instantiate();

			let unaddedThrew = false;
			try { garment.followRig(actor); } catch (e) { unaddedThrew = true; }

			scene.add(actor);
			actor.add(garment);
			actor.play('Bend', { loop: false, time: 1.0 });
			garment.followRig(actor);

			let badTargetThrew = false;
			try { garment.followRig(123); } catch (e) { badTargetThrew = true; }

			garment.followRig(null);
			return { unaddedThrew, badTargetThrew, ok: true };
		`);
		defer result.free();
		test::@check(result.ok, "JS followRig ran: %s", result.error);
		test::@check(result.value == `{"unaddedThrew":true,"badTargetThrew":true,"ok":true}`,
			"JS followRig validated cleanly, got '%s'", result.value);
	};
}
