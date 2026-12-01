<*
 Baking a rigged asset's clips into joint matrices, once, for the GPU to key
 into.

 The obvious alternative is a live palette: every skinned instance's joint
 matrices recomputed and uploaded every frame, about 192 KB a frame for fifty
 characters. This does the opposite:

 - A clip is sampled at a fixed rate once, when the first skinned mesh of the
 file uploads, into a device-local buffer that never changes again.
 - An instance names a frame with one `uint` — `Instance.pose`, an offset in
 matrices. A hundred zombies mid-stride at a hundred different phases disagree
 about that number and nothing else, so they stay one bucket and one
 `vkCmdDrawIndexed`, and the crowd costs a hundred integers a frame.

 The trade is memory against per-frame work, and the memory is small: sixty
 joints at thirty frames a second is 115 KB per second of clip, so a character
 with ten clips is a megabyte uploaded once.

 It also cannot tear. A host-visible palette rewritten while the GPU is still
 reading last frame's copy is the classic failure here; a baked table is written
 before anything draws and read for the life of the asset.

 ## What it gives up

 Quantised time and no way to move a bone — the same limitation from two sides:
 the pose is a table lookup, so nothing can influence it that was not sampled at
 bake time. A crossfade is the exception that fits: two looked-up frames and a
 weight, mixed in the shader (`key_pose`). `MeshPass` writes a *live*
 palette into the same shader contract for characters instantiated with a
 skeleton, and `Instance.pose`'s top bit says which of the two buffers a copy
 reads, so the two kinds of character still share a draw call and a script that
 needs a look-at asks for the expensive one by name.

 ## The rest pose is not a special case

 Every skin's segment zero is its bind pose, baked like any other frame, and a
 skinned node starts pointing at it. So a character that has never played
 anything draws correctly with no branch in the shader and no "is something
 playing" question in the draw loop — and checking that segment is exactly the
 identity is what proves the inverse bind matrices and the node transforms agree.
*>
module three;

import std::math;
import std::math::matrix;
import std::math::vector;
import std::math::quaternion;
import std::collections::list;
import collision;
import vk;
import gltf;

<*
 Where one clip's frames sit in an asset's pose buffer.

 `frame_offset` and `joint_count` are both in matrices, so frame `f` of this
 segment starts at `frame_offset + f * joint_count`.

 `frame_count` includes the endpoint at `t = duration`, so a one-second clip at
 thirty frames a second is thirty-one frames and not thirty. Dropping it makes a
 looping clip skip from the frame before the end back to the start, which reads
 as a hitch once per loop and gets blamed on the animation.
*>
struct BakedPose
{
	uint skin;
	uint clip;
	uint frame_offset;
	uint frame_count;
	uint joint_count;
	float fps;
}

<*
 How finely a clip is sampled.

 Thirty is the rate at which the quantisation stops being visible on ordinary
 locomotion. A constant rather than a parameter because the memory it decides is
 per asset, and the case that would want tuning — a slow, close-up performance
 that shows the stepping — is better answered by the live palette than by baking
 the whole file finer.
*>
const float BAKE_FPS = 30.0;

// One node's transform while a frame is being posed. The three channels are
// carried separately rather than as a matrix, because a clip may drive one of
// them and leave the other two at the file's own values.
struct PosedNode
{
	Vec3 position;
	Quaternionf rotation;
	Vec3 scale;
}

<*
 Packs a joint's rigid-plus-uniform-scale transform into a 32-byte `SkinJoint`.

 Uses the Shepperd trace method on the unscaled orthonormal basis so quaternion
 conventions match dual-quaternion blending in `shaders/skin_math.shady`.
 A zero-scaled joint keeps the identity rotation and scale 0 without NaNs.

 @param m : "Column-major joint transform (`world * inverse_bind`)"
 @return "Pre-decomposed 32-byte joint for GPU upload"
*>
fn SkinJoint pack_skin_joint(Matrix4f m)
{
	Vec3 col0 = { m.m[0], m.m[1], m.m[2] };
	float scale = col0.length();
	float[4] rot = { 0, 0, 0, 1 };
	if (scale > 1e-8f)
	{
		float inv = 1.0f / scale;
		Vec3 cx = col0 * inv;
		Vec3 cy = (Vec3){ m.m[4], m.m[5], m.m[6] } * inv;
		Vec3 cz = (Vec3){ m.m[8], m.m[9], m.m[10] } * inv;
		float t;
		float[4] q;
		if (cz.z < 0.0f)
		{
			if (cx.x > cy.y)
			{
				t = 1.0f + cx.x - cy.y - cz.z;
				q = { t, cy.x + cx.y, cz.x + cx.z, cy.z - cz.y };
			}
			else
			{
				t = 1.0f - cx.x + cy.y - cz.z;
				q = { cy.x + cx.y, t, cz.y + cy.z, cz.x - cx.z };
			}
		}
		else
		{
			if (cx.x < -cy.y)
			{
				t = 1.0f - cx.x - cy.y + cz.z;
				q = { cz.x + cx.z, cz.y + cy.z, t, cx.y - cy.x };
			}
			else
			{
				t = 1.0f + cx.x + cy.y + cz.z;
				q = { cy.z - cz.y, cz.x - cx.z, cx.y - cy.x, t };
			}
		}
		float len_sq = q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3];
		if (len_sq > 1e-12f)
		{
			float norm = 1.0f / math::sqrt(len_sq);
			rot = { q[0] * norm, q[1] * norm, q[2] * norm, q[3] * norm };
		}
	}
	else
	{
		scale = 0.0f;
	}
	return {
		.rot = rot,
		.pos_scale = { m.m[12], m.m[13], m.m[14], scale },
	};
}

<*
 Bakes every clip of every skin of an asset into one device-local buffer.

 Called from `Assets.ensure_uploaded` the first time a skinned primitive of the
 file reaches the device, so a file that describes a skeleton and never draws it
 bakes nothing.

 Every clip at once rather than one at a time. Baking lazily per clip would mean
 growing a device-local buffer — a copy command and a barrier, or a CPU mirror of
 the whole table — and a character's clips *are* the character: nobody ships a
 walk cycle they do not intend to play. So the first play of anything pays for
 all of it once, and every offset handed out afterwards stays valid for the life
 of the asset.

 Failure is not fatal to the asset. A skin whose inverse bind accessor will not
 read leaves the buffer unbuilt, every skinned node keeps `pose == 0`, and the
 mesh draws its bind pose.
*>
fn void? Assets.ensure_poses(&self, Gpu* gpu, AssetId id)
{
	Asset* asset = self.slot(id);
	if (asset == null) return;
	// Built once. The buffer is immutable, so its existence is the memo.
	if (asset.poses.buffer != null) return;
	if (asset.skins.len() == 0 || asset.nodes.len() == 0) return;
	if (!asset.has_stream) return;

	foreach (i, &skin : asset.skins)
	{
		read_inverse_binds(asset, (uint)i);
		if (!skin.loaded) return;
	}

	// The curves, for every clip. `ensure_clip` is the memo and is idempotent, so
	// a clip somebody already played is not read twice.
	for (uint clip = 0; clip < asset.clips.len(); clip++)
	{
		self.ensure_clip(id, clip);
	}

	uint total = plan_segments(asset);
	if (total == 0) return;

	Matrix4f[] poses = mem::new_array(Matrix4f, (usz)total);
	defer free(poses);

	asset.bake_poses(poses);

	SkinJoint[] packed = mem::new_array(SkinJoint, (usz)total);
	defer free(packed);
	foreach (i, pose : poses) packed[i] = pack_skin_joint(pose);

	asset.poses = gpu.upload_stream(packed.ptr, SkinJoint::size * (sz)total)!;
	asset.pose_matrices = total;
	measure_skinned_bounds(asset, poses);
}

<*
 Reads one skin's inverse bind matrices, and the bind matrices that undo them.

 No transpose. glTF stores a MAT4 column-major and C3's `Matrix4f` is
 column-major — `to_matrix` in gltf.c3l puts the translation at m[12..14] and
 `Node.world_position` reads it back from there — so the accessor's bytes are the
 matrix. `gltf.c3l`'s `@build_skin_matrixes` transposes twice on the way through,
 which is right for a consumer that wants row-major and is not this one.

 `the_rest_pose_is_the_identity` fails on a transposed read: a transposed
 `translate(0, -1, 0)` puts its -1 in the bottom row, where it becomes a
 projective term instead of cancelling the joint's own translation.

 A skin with no accessor gets identity matrices, which is what the specification
 says an absent `inverseBindMatrices` means: the mesh is already in each joint's
 space.
*>
fn void read_inverse_binds(Asset* asset, uint index)
{
	AssetSkin* skin = &asset.skins[index];
	if (skin.loaded) return;

	sz count = skin.joints.len();
	skin.inverse_bind.init(mem, count);
	skin.bind.init(mem, count);

	if (index >= asset.stream.gltf.skins.len())
	{
		skin.loaded = true;
		return;
	}

	gltf::Skin source = asset.stream.gltf.skins[index];
	bool has_matrices = source.inverseBindAccessor < asset.stream.gltf.accessors.len();
	if (has_matrices)
	{
		if (catch asset.stream.load_skin_buffers(index)) has_matrices = false;
	}

	for (sz i = 0; i < count; i++)
	{
		Matrix4f inverse_bind = matrix::IDENTITY4{float};
		if (has_matrices)
		{
			gltf::Accessor accessor = asset.stream.gltf.accessors[source.inverseBindAccessor];
			if (i < accessor.count) inverse_bind = asset.stream.@cast_buffer(accessor, i, Matrix4f);
		}
		skin.inverse_bind.push(inverse_bind);
		skin.bind.push(invert(inverse_bind));
	}

	skin.loaded = true;
}

<*
 Decides where every segment goes, and returns how many matrices the buffer
 needs.

 Rest poses first, all of them, so a skin's rest offset is small and stable and
 does not move when a clip is added. Then one segment per (skin, clip): a clip is
 baked per skin because a joint matrix is only meaningful against the inverse
 bind pose it was folded through, so two skins playing one clip are two different
 sets of matrices.
*>
fn uint plan_segments(Asset* asset) @local
{
	uint offset = 0;

	foreach (&skin : asset.skins)
	{
		skin.rest_offset = offset;
		offset += (uint)skin.joints.len();
	}

	asset.baked.init(mem, asset.skins.len() * (asset.clips.len() + 1));

	foreach (s, &skin : asset.skins)
	{
		uint joint_count = (uint)skin.joints.len();
		if (joint_count == 0) continue;

		foreach (c, &clip : asset.clips)
		{
			// A clip a cutscene added is played composed and may leave again, so it
			// gets no frames here and no segment that would outlive it.
			if (clip.added) continue;
			uint frames = frame_count_of(clip.duration);
			// Spread so the last frame is the clip's end exactly. At a flat thirty a
			// second a 1.05 s walk's last frame would be sampled past its end and
			// clamped to its last key, and a pose interpolated toward it would stop
			// short of the seam and jump on the wrap.
			float fps = frames > 1 && clip.duration > 0 ? (float)(frames - 1) / clip.duration : BAKE_FPS;
			asset.baked.push(
				{
					.skin = (uint)s,
					.clip = (uint)c,
					.frame_offset = offset,
					.frame_count = frames,
					.joint_count = joint_count,
					.fps = fps,
				}
			);
			offset += frames * joint_count;
		}
	}

	return offset;
}

<*
 How many frames a clip of this length bakes to, endpoint included.

 A zero-length clip — a pose rather than an animation, which a file may legally
 contain — is one frame, not zero: a segment with no frames is an offset nothing
 can key, and the instance keying it would read whatever sat there.
*>
fn uint frame_count_of(float duration) @local
{
	if (duration <= 0) return 1;
	return (uint)math::ceil((double)duration * (double)BAKE_FPS) + 1;
}

<*
 Fills the planned buffer: every rest pose, then every frame of every segment.

 Public for the tests. What matters about a bake is the numbers in it, and they
 are on the device a moment after this returns — checking them through a picture
 would mean a render test for every arithmetic mistake, and a readback would mean
 a staging buffer built for nothing else. So this is callable with an array of
 the caller's own, and `the_rest_pose_is_the_identity` and
 `a_bent_joint_puts_the_tip_where_the_maths_says` run it over the same inputs the
 upload ran it over.

 Deterministic: same asset, same output.

 @param poses : `At least Asset.pose_matrices long, which plan_segments decided.`
*>
fn void Asset.bake_poses(&self, Matrix4f[] poses)
{
	Asset* asset        = self;
	sz nodes            = asset.nodes.len();
	PosedNode[] scratch = mem::new_array(PosedNode, nodes);
	Matrix4f[] locals   = mem::new_array(Matrix4f, nodes);
	Matrix4f[] world    = mem::new_array(Matrix4f, nodes);
	defer
	{
		free(scratch);
		free(locals);
		free(world);
	}

	// The rest poses. `null` for the clip means "the file's own node transforms",
	// which is the bind pose, so every matrix here should come out the identity.
	pose_at(asset, null, 0, scratch, locals, world);
	foreach (&skin : asset.skins)
	{
		write_joints(skin, world, poses[skin.rest_offset..]);
	}

	foreach (&segment : asset.baked)
	{
		AssetSkin* skin     = &asset.skins[segment.skin];
		AnimationClip* clip = &asset.clips[segment.clip];

		for (uint frame = 0; frame < segment.frame_count; frame++)
		{
			// The clip's own numbers: glTF times are absolute and need not start
			// at zero, so a frame is measured from `start` rather than from zero.
			float time = clip.start + (float)frame / segment.fps;
			pose_at(asset, clip, time, scratch, locals, world);

			usz at = (usz)segment.frame_offset + (usz)frame * (usz)segment.joint_count;
			write_joints(skin, world, poses[at..]);
		}
	}
}

<*
 Puts the asset's nodes into the pose a clip holds at `time`, and composes their
 world matrices.

 The same two halves `AnimationPlayer` runs per frame on the live scene graph,
 done here on the asset's own copy of the hierarchy — which is why nothing about
 baking needs a `Scene`, and why a hundred instances share one bake.

 `clip` may be null, meaning the file's own transforms: the bind pose.
*>
fn void pose_at(
	Asset* asset,
	AnimationClip* clip,
	float time,
	PosedNode[] scratch,
	Matrix4f[] locals,
	Matrix4f[] world
) @local
{
	foreach (i, &node : asset.nodes)
	{
		scratch[i] = { .position = node.position, .rotation = node.rotation, .scale = node.scale };
	}

	if (clip != null)
	{
		float[4] value;
		foreach (&channel : clip.channels)
		{
			if (channel.node >= scratch.len) continue;
			// A baked pose is a table of joint matrices and a morph weight is not
			// one, so this is the one channel the bake has nothing to do with — and
			// skipping it *before* the sample matters, because a WEIGHTS channel is
			// as wide as the mesh has targets and `value` is four floats.
			if (channel.path == AnimatedPath.WEIGHTS) continue;
			channel.sample(time, value[..]);

			switch (channel.path)
			{
				case AnimatedPath.TRANSLATION:
					scratch[channel.node].position = { value[0], value[1], value[2] };
				case AnimatedPath.ROTATION:
					scratch[channel.node].rotation = { value[0], value[1], value[2], value[3] };
				case AnimatedPath.SCALE:
					scratch[channel.node].scale = { value[0], value[1], value[2] };
				default:
					break;
			}
		}
	}

	asset.compose_posed(scratch, locals, world);
}

<*
 Every node's world matrix in the asset's own space, from one transform per node.

 The second half of `pose_at`, split out so a pose that did not come from one clip
 — `AnimationPlayer.blend_layers`, mixing several — composes exactly as a baked
 frame does: from the asset's roots, under an identity parent, so a joint matrix
 comes out relative to the mesh node and the instance's own matrix goes on top in
 the shader.
*>
fn void Asset.compose_posed(&self, PosedNode[] posed, Matrix4f[] locals, Matrix4f[] world)
{
	foreach (i, &node : posed)
	{
		if (i >= locals.len) break;
		locals[i] = trs(node.position, node.rotation, node.scale);
	}

	foreach (root : self.roots)
	{
		compose_from(self, root, matrix::IDENTITY4{float}, locals, world);
	}
}

<*
 One skin's joint matrices out of a composed pose — `write_joints` for a caller
 outside this file, which is the blend that poses a baked character on the CPU.
*>
fn void Asset.skin_joints(&self, uint skin, Matrix4f[] world, Matrix4f[] out)
{
	if (skin >= self.skins.len()) return;
	write_joints(&self.skins[skin], world, out);
}

<*
 One node's world matrix and every descendant's.

 Recursive for `flatten_node`'s reason: a glTF hierarchy is a rig, its depth is
 single digits in every file that exists, and a cycle is not expressible because
 `record_nodes` derives roots from "nothing claims it".
*>
fn void compose_from(Asset* asset, uint index, Matrix4f parent, Matrix4f[] locals, Matrix4f[] world) @local
{
	if (index >= world.len) return;
	world[index] = parent.mul(locals[index]);
	foreach (child : asset.nodes[index].children)
	{
		compose_from(asset, child, world[index], locals, world);
	}
}

<*
 One skin's joint matrices for a pose that has already been composed.

 `world * inverse_bind`, in that order: the inverse bind takes a vertex out of
 the mesh's bind pose and into the joint's own space, and the world matrix then
 puts it wherever that joint has moved to. Reversing them produces a mesh turned
 inside out around its own root rather than a posed one.
*>
fn void write_joints(AssetSkin* skin, Matrix4f[] world, Matrix4f[] out) @local
{
	foreach (j, node : skin.joints)
	{
		if (j >= out.len) return;
		// A joint naming a node the file does not have poses nothing rather than
		// reading past the hierarchy — the vertices riding it stay where the bind
		// pose left them, which is visible and local instead of catastrophic.
		out[j] = node < world.len ? world[node].mul(skin.inverse_bind[j]) : matrix::IDENTITY4{float};
	}
}

<*
 The box every baked frame of this asset fits inside.

 The asset's bind-pose bounds transformed by each joint matrix of each frame, and
 unioned. Conservative — a joint that moves a hand does not move the whole box —
 and that is the right direction to be wrong in: too big keeps a draw the frustum
 could have skipped, too small drops a character the camera can see.

 An exact bound would be a pass over every vertex of every frame, buying back a
 handful of draw calls in exchange for the bake becoming the slow part of loading
 a character.
*>
fn void measure_skinned_bounds(Asset* asset, Matrix4f[] poses) @local
{
	asset.skinned_bounds = bounds_over(asset.bounds, poses);
}

<*
 `bind` through every joint matrix, unioned, or `bind` itself when there are
 none. Conservative in the safe direction: a joint that moves a hand moves the
 whole box.
*>
fn collision::Aabb3 bounds_over(collision::Aabb3 bind, Matrix4f[] poses)
{
	if (poses.len == 0) return bind;
	collision::Aabb3 box = bind.transform_matrix(poses[0]);
	foreach (pose : poses[1..]) box.expand_by_aabb(bind.transform_matrix(pose));
	return box;
}

<*
 Which baked segment plays a clip on a skin, or null.

 Linear over a list that is `skins * clips` long — single digits times single
 digits in every file — and called on `play`, not per frame: the player keeps the
 segment it found.
*>
fn BakedPose* Asset.segment(&self, uint skin, uint clip)
{
	foreach (&segment : self.baked)
	{
		if (segment.skin == skin && segment.clip == clip) return segment;
	}
	return null;
}

<*
 The matrix offset of one frame of a segment, clamped to the segment.

 Clamping rather than wrapping: the caller has already decided what a time past
 the end means — a loop wrapped it, a one-shot stopped on it — and a second
 opinion here would silently disagree with whichever one was right.
*>
fn uint BakedPose.frame_at(&self, int frame)
{
	if (frame < 0) frame = 0;
	if (frame >= (int)self.frame_count) frame = (int)self.frame_count - 1;
	return self.frame_offset + (uint)frame * self.joint_count;
}

<*
 A CPU copy of the baked table, built the first time something asks where a bone
 is and never otherwise.

 **The table is device-local and the device is not readable**, so a socket — "put
 the sword in that hand" — has nowhere to read `pose * bind` from. Three ways out,
 and this is the third:

 - Keeping the array `ensure_poses` already built would double the pose memory of
 every rigged file in the project, whether or not anything ever asks a question
 about a bone.
 - Sampling the clip again along the bone's ancestor chain would answer a slightly
 different question: the curves at the player's exact time, where what is drawn
 is the nearest baked frame. A sword half a bake frame ahead of the hand holding
 it is the kind of wrong that is only visible in motion.
 - Re-running the bake answers exactly the question the GPU is answering, because
 it is the same deterministic function over the same inputs. `Asset.bake_poses`
 is public and says so.

 So a file nothing is socketed to spends nothing, and one that is spends a second
 copy of its pose table — per asset, not per instance, and once.
*>
fn void Assets.ensure_pose_mirror(&self, AssetId id)
{
	Asset* asset = self.slot(id);
	if (asset == null || asset.pose_mirror.len > 0) return;
	if (asset.pose_matrices == 0 || asset.nodes.len() == 0) return;

	asset.pose_mirror = mem::new_array(Matrix4f, (usz)asset.pose_matrices);
	asset.bake_poses(asset.pose_mirror);
}

<*
 Where one joint of one skin sits, for one frame of the baked table.

 `pose * bind`, which is the inverse of what `write_joints` did: the table holds
 `world * inverse_bind`, so multiplying the bind matrix back in leaves the bone's
 own world matrix in the asset's space — the space a socket node's parent is
 already in. **This is what `AssetSkin.bind` is kept for, and the only thing that
 reads it.**

 The identity when the mirror is not built or the offset is off the end, which
 puts a socket at the character's origin: visible and local, rather than a read
 past an array.
*>
fn Matrix4f Asset.bone_matrix(&self, uint skin, uint joint, uint offset)
{
	if (skin >= self.skins.len()) return matrix::IDENTITY4{float};
	AssetSkin* rig = &self.skins[skin];
	if (joint >= rig.bind.len()) return matrix::IDENTITY4{float};

	usz at = (usz)offset + (usz)joint;
	if (at >= self.pose_mirror.len) return matrix::IDENTITY4{float};
	return self.pose_mirror[at].mul(rig.bind[joint]);
}

// ============================================================================
// Skins and palettes a caller owns
// ============================================================================

<*
 Gives a *built* asset a skin, so geometry uploaded with influences has
 something to index.

 The third way an asset gets a skeleton, and the one for a caller that already
 has one. `Assets.load` reads a skin out of a glTF and `ensure_poses` bakes its
 clips; both of those start from a file. An application that builds its own rig —
 crig, which owns a skeleton, a weight solver and a posing tool of its own, and
 hands three triangles — has no file, no glTF nodes and no clips to bake, so
 `ensure_poses` returns immediately for its asset and the mesh would draw at rest
 forever.

 What is created is deliberately the *empty* skin: `joints` numbered 0..N-1 and
 the inverse binds identity. Both are honest here rather than a stand-in. The
 caller's palette is already the joint's mesh-space transform times its inverse
 bind — it is the whole point of a palette — so folding a second inverse bind
 through it would undo the pose, and
 the joint list only ever has to be as long as the palette, because nothing here
 maps these joints onto nodes. `Scene.set_palette` is what fills the matrices.

 The rest palette is N identities, which is exactly right for a mesh whose
 vertices are already at rest in model space: a node pointing at offset zero
 draws the geometry as it was uploaded. That matters beyond tidiness — it is
 what a mesh looks like the moment the palette is cleared, and what one looks
 like between the upload and the first frame that poses it.

 Idempotent by the buffer, the same memo `ensure_poses` uses: an asset that
 already has a pose table keeps it.

 @param joints : `How many matrices a palette for this asset carries. Zero attaches nothing.`
 @return `The index of the new skin, for Scene.set_skin, or -1 when nothing was attached.`
*>
fn int? Assets.attach_skin(&self, Gpu* gpu, AssetId id, uint joints)
{
	Asset* asset = self.slot(id);
	if (asset == null || joints == 0) return -1;
	// A file's own skins are read at load and baked by `ensure_poses`; adding one
	// here would be a second skeleton on a character that has one, and a rest
	// offset of zero pointing into a table this did not plan.
	if (asset.has_stream) return -1;
	// The same memo `ensure_poses` keeps, and for the same reason: the buffer is
	// the record that the work has been done.
	if (asset.poses.buffer != null) return -1;

	// Identity rather than zero, and built before anything is pushed, so a failed
	// upload leaves the asset exactly as it was rather than carrying a skin whose
	// palette is not there.
	SkinJoint[] rest = mem::new_array(SkinJoint, (usz)joints);
	defer free(rest);
	SkinJoint identity = { .rot = { 0, 0, 0, 1 }, .pos_scale = { 0, 0, 0, 1 } };
	foreach (&entry : rest) *entry = identity;

	vk::Memory poses = gpu.upload_stream(rest.ptr, SkinJoint::size * (sz)joints)!;

	AssetSkin skin;
	skin.joints.init(mem, joints);
	skin.inverse_bind.init(mem, joints);
	skin.bind.init(mem, joints);
	for (uint j = 0; j < joints; j++)
	{
		skin.joints.push(j);
		skin.inverse_bind.push(matrix::IDENTITY4{float});
		skin.bind.push(matrix::IDENTITY4{float});
	}
	skin.rest_offset = 0;
	skin.loaded = true;

	// A built asset's `skins` is the zero value — `upload_built` fills `path` and
	// `meshes` and nothing else — and a `List` pushed to with a null allocator
	// resolves to `tmem`, which any `@pool()` up the stack would free out from
	// under the asset. Backed explicitly before the first push, for
	// `GeometryBuilder.init`'s reason.
	if (asset.skins.len() == 0) asset.skins.init(mem, 1);
	asset.skins.push(skin);

	asset.poses = poses;
	asset.pose_matrices = joints;
	// The rest box, because at rest that is what the mesh occupies. A palette that
	// takes a limb outside it grows the box that frame — `Scene.set_palette`
	// measures its own, and `build_draw_list` prefers it. This is what a node with
	// no palette is culled against.
	asset.skinned_bounds = asset.bounds;
	return (int)(asset.skins.len() - 1);
}

<*
 One node's joint matrices, written from outside.

 The fourth pose path, beside the baked table, the bone-node palette and the
 compute skinner — and the one for a caller that owns its own skeleton. Nothing
 here samples a clip or reads a node: the matrices arrive whole, already the
 joint's mesh-space transform times its inverse bind, which is the same contract
 `write_live_poses` produces from bone nodes and the same one
 `shaders/skinning.shady` reads.

 A side table rather than a field on `Node`, for `MorphWeights`' reason: almost
 no node has one, and a `List` per node would be a pointer, a length and a
 capacity per crate in the level.

 `bounds` is the whole of why this is a struct and not just the matrices. A
 skinned node is culled against the box its poses can reach, and the asset's
 `skinned_bounds` is the union over *baked* frames — which for an asset posed
 from outside is only its rest box. A raised arm would then leave the box and the
 character would vanish at certain camera angles. Measured here, at the moment
 the matrices arrive, because that is the only moment they are known and because
 it is one box transform per joint: tens of matrices, not a pass over vertices.
*>
struct LivePalette
{
	NodeId node;
	List{Matrix4f} matrices; // owned
	collision::Aabb3 bounds;
}

<*
 This node's live palette entry, or null.

 A linear scan, like `Scene.player` and `Scene.morph_weights`: the list holds one
 entry per node an application poses by hand, which is a handful in the scene
 that has any and zero in every scene that does not. Callers on the hot path —
 `build_draw_list` — check `palettes.len()` first, so a scene without one pays a
 compare.

 Stale by construction the moment the table grows, which is why nothing keeps
 one.
*>
fn LivePalette* Scene.live_palette(&self, NodeId id)
{
	foreach (&entry : self.palettes)
	{
		if (entry.node == id) return entry;
	}
	return null;
}

<*
 The box a skinned node's mesh reaches, in its own space: the live palette's
 when one poses it, else the baked frames' union, else `bounds`.

 Culling, the scene cache and the shadow pass all ask this. A rest box in any of
 them loses a limb that leaves it — culled, or left unrepainted.
*>
fn collision::Aabb3 Scene.skinned_box(&self, Assets* assets, NodeId id, AssetId asset, collision::Aabb3 bounds)
{
	Node* node = self.node(id);
	bool borrows = node != null && node.pose_asset.is_set();
	Asset* owner = assets.slot(borrows ? node.pose_asset : asset);
	if (owner != null && owner.pose_matrices > 0)
	{
		if (borrows)
		{
			bounds.expand_by_aabb(owner.skinned_bounds);
		}
		else
		{
			bounds = owner.skinned_bounds;
		}
	}
	// Checked first so a scene that poses nothing by hand pays no scan.
	if (self.palettes.len() > 0)
	{
		LivePalette* posed = self.live_palette(id);
		if (posed != null) bounds = posed.bounds;
	}
	return bounds;
}

<*
 Poses one node's mesh by matrices the caller computed.

 	`scene.set_palette(model, palette);`

 One matrix per joint of the skin the node names, each taking a *rest-pose*
 vertex to where it belongs in the mesh's own space — the joint's mesh-space
 transform times its inverse bind, identity at rest; the node's world matrix goes
 on top in the shader, as for every other mesh. Handing
 in bone-space transforms instead poses the mesh by its own bind pose twice and
 turns it inside out around the root, which is the one mistake worth naming here
 because it produces a picture rather than an error.

 Copied rather than borrowed. The matrices are read by `write_live_poses` during
 the next `prepare`, which may be several calls after this one, and an
 application that rebuilds its palette every frame — which is what an application
 with one is doing — would otherwise hand over an array it is about to free.

 **Refused when the node names no skin.** `Scene.set_skin` is what says which
 skin poses a node, and the count comes off that skin: a palette shorter than it
 leaves joints reading past the slice, and one longer names joints the geometry's
 influences cannot index.

 @param matrices : `Exactly one per joint of the node's skin.`
 @return `False when the node is gone, names no skin, or the count disagrees — a question rather than an error.`
*>
fn bool Scene.set_palette(&self, NodeId id, Matrix4f[] matrices)
{
	Node* node = self.node(id);
	if (node == null || node.skin < 0 || self.assets == null) return false;

	Asset* owner = self.assets.slot(node.asset);
	if (owner == null || node.skin >= owner.skins.len()) return false;
	if (matrices.len != owner.skins[node.skin].joints.len()) return false;

	LivePalette* entry = self.live_palette(id);
	if (entry == null)
	{
		LivePalette fresh = { .node = id };
		fresh.matrices.init(mem, matrices.len);
		self.palettes.push(fresh);
		entry = &self.palettes[self.palettes.len() - 1];
	}

	entry.matrices.clear();
	foreach (matrix : matrices) entry.matrices.push(matrix);

	// The box this pose actually reaches — see `LivePalette.bounds`. Measured
	// exactly as `measure_skinned_bounds` measures a bake: the mesh's own bind box
	// through every joint matrix, unioned. Conservative in the safe direction, a
	// joint that moves a hand moving the whole box.
	collision::Aabb3 bind = node.mesh < owner.meshes.len() ? owner.meshes[node.mesh].bounds : owner.bounds;
	entry.bounds = bounds_over(bind, entry.matrices.array_view());
	return true;
}

<*
 Takes a node off the live palette, and puts its mesh back at rest.

 The offset is what has to be undone, not just the entry: an instance carrying
 `POSE_LIVE | at` into a frame where nothing wrote that slice reads whatever the
 buffer holds, so the node is pointed back at its skin's rest pose here rather
 than left for the next writer to fix. That rest pose is the identity for an
 asset `attach_skin` built and the bind pose for a file's own skin, and in both
 cases it is the mesh standing as it was modelled.

 @return `Whether it was on it.`
*>
fn bool Scene.clear_palette(&self, NodeId id)
{
	foreach (i, &entry : self.palettes)
	{
		if (entry.node != id) continue;
		entry.matrices.free();
		self.palettes.remove_at(i);

		Node* node = self.node(id);
		if (node == null) return true;
		node.pose = 0;
		if (node.skin >= 0 && self.assets != null)
		{
			Asset* owner = self.assets.slot(node.asset);
			if (owner != null && node.skin < owner.skins.len())
			{
				node.pose = owner.skins[node.skin].rest_offset;
			}
		}
		return true;
	}
	return false;
}

<*
 Every palette whose node is gone, dropped.

 Called from `write_live_poses` for `sweep_morphs`' reason: a node's death has
 several paths through `Scene.kill`, and sweeping a short list at the one place
 that walks it anyway is cheaper than a hook on the frequent one.

 A recycled slot cannot be mistaken for the node that died — `Scene.node` is
 asked, and it compares generations — so the worst a delayed sweep costs is an
 entry's matrices sitting in the table until the next frame.
*>
fn void Scene.sweep_palettes(&self)
{
	for (sz i = self.palettes.len(); i > 0; i--)
	{
		if (self.node(self.palettes[i - 1].node) != null) continue;
		self.palettes[i - 1].matrices.free();
		self.palettes.remove_at(i - 1);
	}
}

// ============================================================================
// Sockets
// ============================================================================

<*
 One node kept on one bone of a baked character.

 **Sockets are for the baked path and refuse the live one**, which is not a
 shortfall: a `skeleton: true` character has its bones as scene nodes already, so
 attaching a sword to its hand is `hand.add(sword)` through the ordinary graph and
 a second mechanism beside it would be two answers to one question. A baked
 character has no bone nodes at all — that absence is what makes a hundred of them
 a hundred nodes — so its bone transforms have to be recovered from the pose table
 and written somewhere, and this is the somewhere.
*>
struct Socket
{
	// The node being kept on the bone. Its parent is the character's group, so
	// what is written into it is the bone's transform in the asset's own space and
	// the ordinary world-matrix walk does the rest.
	NodeId node;

	// The skinned mesh whose `pose` says which frame to read — the drawing node
	// and not the group, because the pose offset is per drawn copy.
	NodeId character;
	uint skin;
	uint joint;

	// What the character's pose was the last time this was written. **A character
	// standing still writes nothing and marks nothing moved**, which is what keeps
	// one socket from forcing the world-matrix walk on every frame of a still
	// scene. The three fields together are the whole of what the bone transform
	// depends on, so comparing them is exact rather than a heuristic.
	uint pose;
	uint pose_next;
	float pose_t;
	bool written;
}

<*
 Puts `node` on the bone called `bone`, somewhere under the character at `root`.

 The node keeps its own identity — it is an ordinary scene node and can hold a
 subtree — and what it loses is its transform, which is overwritten every frame
 the pose changes. Attaching a second node to the same bone is fine and attaching
 one node twice replaces the first attachment.

 Refused on a live character, and the refusal is the useful answer: with
 `skeleton: true` the bone is already a node in the scene, so `getObjectByName`
 finds it and `add` puts something on it, which is one mechanism rather than two.

 @param root : `The group an instantiation returned. The bone is looked for in every skinned mesh under it, so a file with two skinned meshes finds whichever one names it.`
 @return `False when the subtree has no skinned mesh with a joint of that name, or when the character is posed live. A question rather than an error: the bone names are the file's own.`
*>
fn bool Scene.attach_socket(&self, NodeId node, NodeId root, String bone)
{
	if (self.assets == null || self.node(node) == null) return false;

	AnimationPlayer* player = self.player(root);
	if (player != null && player.live_skin) return false;

	NodeId character = NO_NODE;
	uint skin        = 0;
	uint joint       = 0;
	if (!self.find_bone(root, bone, &character, &skin, &joint)) return false;

	Node* posed = self.node(character);
	if (posed == null) return false;
	self.assets.ensure_pose_mirror(posed.asset);

	self.detach_socket(node);
	self.sockets.push({ .node = node, .character = character, .skin = skin, .joint = joint });
	self.update_sockets();
	return true;
}

<*
 Takes a node off whatever bone it was on, leaving it where the bone last put it.

 @return `Whether it was on one.`
*>
fn bool Scene.detach_socket(&self, NodeId node)
{
	foreach (i, &socket : self.sockets)
	{
		if (socket.node != node) continue;
		self.sockets.remove_at(i);
		return true;
	}
	return false;
}

<*
 The skinned mesh under `id` that has a joint called `bone`, and which joint.

 Recursive over an instantiated character, which is `flatten_node`'s depth
 argument again. The name is the *asset node's*, because that is what a rig calls
 its bones and what a file's author typed.
*>
fn bool Scene.find_bone(&self, NodeId id, String bone, NodeId* character, uint* skin, uint* joint)
{
	Node* node = self.node(id);
	if (node == null) return false;

	if (node.skin >= 0)
	{
		Asset* owner = self.assets.slot(node.asset);
		if (owner != null && node.skin < owner.skins.len())
		{
			AssetSkin* rig = &owner.skins[node.skin];
			foreach (j, source : rig.joints)
			{
				if (source >= owner.nodes.len()) continue;
				if (owner.nodes[source].name != bone) continue;

				*character = id;
				*skin = (uint)node.skin;
				*joint = (uint)j;
				return true;
			}
		}
	}

	foreach (child : node.children)
	{
		if (self.find_bone(child, bone, character, skin, joint)) return true;
	}
	return false;
}

<*
 Every socket put back on its bone, for the pose its character is in now.

 Runs once a frame from `step_animations`, and again from `play` so that a
 character posed without the clock being stepped drags what is attached to it
 along. Costs nothing in a scene with no sockets and nothing in a frame where
 nothing moved — see `Socket.pose`.

 A socket whose node or character has been killed is dropped here rather than by
 the kill: a node's death is one of several, and sweeping the short list at the
 one place that walks it anyway is cheaper than a hook on the frequent path.
*>
fn void Scene.update_sockets(&self)
{
	if (self.sockets.len() == 0 || self.assets == null) return;

	// Backwards, so removing an entry does not skip the one after it.
	for (sz i = self.sockets.len(); i > 0; i--)
	{
		Socket* socket  = &self.sockets[i - 1];
		Node* node      = self.node(socket.node);
		Node* character = self.node(socket.character);
		if (node == null || character == null)
		{
			self.sockets.remove_at(i - 1);
			continue;
		}

		// A character blending several clips is posed from a palette composed this
		// frame rather than from a frame of the table; baked crowd characters have
		// POSE_LIVE clear and skip scanning players.
		Matrix4f* composed = (character.pose & POSE_LIVE) != 0
			? self.composed_joint(socket.character, socket.skin, socket.joint)
			: null;

		if (composed == null && socket.written && socket.pose == character.pose
			&& socket.pose_next == character.pose_next && socket.pose_t == character.pose_t)
		{
			continue;
		}

		Asset* owner = self.assets.slot(character.asset);
		if (owner == null) continue;

		Matrix4f world = composed != null
			? composed.mul(owner.skins[socket.skin].bind[socket.joint])
			: owner.bone_matrix(socket.skin, socket.joint, character.pose);
		// Between two baked frames, as the shader draws it.
		if (composed == null && character.pose_t > 0)
		{
			Matrix4f next = owner.bone_matrix(socket.skin, socket.joint, character.pose_next);
			world = mix_rigid(world, next, character.pose_t);
		}

		decompose(world, &node.position, &node.rotation, &node.scale);
		self.mark_moved(socket.node);

		socket.pose = character.pose;
		socket.pose_next = character.pose_next;
		socket.pose_t = character.pose_t;
		socket.written = true;
	}
}

<*
 Two bone transforms mixed as transforms — position and scale by a lerp, rotation
 by a slerp — `weight` of the second. A socket's half of interpolating between two
 baked frames.
*>
fn Matrix4f mix_rigid(Matrix4f from, Matrix4f to, float weight)
{
	Vec3 from_position;
	Quaternionf from_rotation;
	Vec3 from_scale;
	Vec3 to_position;
	Quaternionf to_rotation;
	Vec3 to_scale;
	decompose(from, &from_position, &from_rotation, &from_scale);
	decompose(to, &to_position, &to_rotation, &to_scale);
	Vec3 position = from_position + (to_position - from_position) * weight;
	Vec3 scale = from_scale + (to_scale - from_scale) * weight;
	Quaternionf rotation = from_rotation.slerp(to_rotation, weight);
	return trs(position, rotation, scale);
}

<*
 One joint's matrix out of the palette a blending character was composed into
 this frame, or null when the mesh is not on one — see `AnimationPlayer.composed`.
*>
fn Matrix4f* Scene.composed_joint(&self, NodeId mesh, uint skin, uint joint)
{
	foreach (&player : self.players)
	{
		if (!player.composed) continue;
		Asset* owner = self.assets.slot(player.asset);
		if (owner == null) continue;
		sz at = 0;
		foreach (&target : player.skinned)
		{
			if (target.skin >= owner.skins.len()) continue;
			sz count = owner.skins[target.skin].joints.len();
			if (target.node == mesh && target.skin == skin)
			{
				if (joint >= count || at + joint >= player.palette.len()) return null;
				return &player.palette[at + joint];
			}
			at += count;
		}
	}
	return null;
}

// ============================================================================
// Shared-rig followers (separate skinned garments borrowing a base rig's pose)
// ============================================================================

<*
 A skinned mesh node posed by another character's rig and animations.

 When the garment's joint names match the base rig in order (`direct == true`),
 it reads the base asset's baked GPU pose table (or live palette slice) directly
 with zero per-frame matrix work and full GPU instancing. Otherwise `joint_map`
 gathers the base character's posed joints by name into the frame's live palette.
*>
struct RigFollower
{
	NodeId node;
	NodeId character;
	uint skin;
	uint source_skin;
	bool direct;
	List {int} joint_map; // owned; garment joint index -> base joint index or -1
}

fn void Scene.restore_rest_pose(&self, NodeId id)
{
	Node* node = self.node(id);
	if (node == null) return;
	node.pose_asset = NO_ASSET;
	node.pose = 0;
	node.pose_next = 0;
	node.pose_t = 0;
	if (node.skin >= 0 && self.assets != null)
	{
		Asset* owner = self.assets.slot(node.asset);
		if (owner != null && node.skin < owner.skins.len())
		{
			node.pose = owner.skins[node.skin].rest_offset;
		}
	}
	self.mark_subtree_dirty(id);
}

fn bool Scene.find_skinned(&self, NodeId id, NodeId skip, NodeId* character, uint* skin)
{
	Node* node = self.node(id);
	if (node == null) return false;

	if (id != skip && node.skin >= 0 && !node.pose_asset.is_set())
	{
		Asset* owner = self.assets.slot(node.asset);
		if (owner != null && node.skin < owner.skins.len() && owner.skins[node.skin].joints.len() > 0)
		{
			*character = id;
			*skin = (uint)node.skin;
			return true;
		}
	}

	foreach (child : node.children)
	{
		if (self.find_skinned(child, skip, character, skin)) return true;
	}
	return false;
}

<*
 Binds a skinned mesh node to borrow its pose from a rigged character at `root`.

 Matches joints by bone name. Re-attaching a node replaces its previous target.

 @param node : "Skinned mesh node whose vertices will follow `root`"
 @param root : "Root or skinned mesh node of the target character"
 @return "True when both sides carry compatible skeletons with at least one matching bone"
*>
fn bool Scene.attach_follower(&self, NodeId node, NodeId root)
{
	if (self.assets == null) return false;
	Node* garment = self.node(node);
	if (garment == null || garment.skin < 0) return false;

	Asset* garment_owner = self.assets.slot(garment.asset);
	if (garment_owner == null || garment.skin >= garment_owner.skins.len()) return false;

	NodeId character = NO_NODE;
	uint source_skin = 0;
	if (!self.find_skinned(root, node, &character, &source_skin)) return false;

	Node* base = self.node(character);
	if (base == null) return false;
	Asset* base_owner = self.assets.slot(base.asset);
	if (base_owner == null || source_skin >= base_owner.skins.len()) return false;

	AssetSkin* garment_rig = &garment_owner.skins[garment.skin];
	AssetSkin* base_rig = &base_owner.skins[source_skin];
	if (garment_rig.joints.len() == 0 || base_rig.joints.len() == 0) return false;

	List {int} joint_map;
	joint_map.init(mem, garment_rig.joints.len());

	bool direct = garment_rig.joints.len() <= base_rig.joints.len();
	usz matched = 0;
	for (sz j = 0; j < garment_rig.joints.len(); j++)
	{
		int mapped = -1;
		uint gsrc = garment_rig.joints[j];
		if (gsrc < garment_owner.nodes.len())
		{
			String gname = garment_owner.nodes[gsrc].name;
			if (gname.len > 0)
			{
				foreach (k, bsrc : base_rig.joints)
				{
					if (bsrc < base_owner.nodes.len() && base_owner.nodes[bsrc].name == gname)
					{
						mapped = (int)k;
						break;
					}
				}
			}
		}
		joint_map.push(mapped);
		if (mapped >= 0) matched++;
		if (mapped != (int)j) direct = false;
	}

	if (matched == 0)
	{
		joint_map.free();
		return false;
	}

	if (!direct) self.assets.ensure_pose_mirror(base.asset);

	self.detach_follower(node);
	self.followers.push({
		.node = node,
		.character = character,
		.skin = (uint)garment.skin,
		.source_skin = source_skin,
		.direct = direct,
		.joint_map = joint_map,
	});

	garment = self.node(node);
	base = self.node(character);
	if (garment != null && base != null)
	{
		garment.pose_asset = base.asset;
		if (direct)
		{
			garment.pose = base.pose;
			garment.pose_next = base.pose_next;
			garment.pose_t = base.pose_t;
		}
		self.mark_subtree_dirty(node);
	}
	return true;
}

<*
 Detaches a skinned mesh node from any character rig it is following and restores its rest pose.

 @param node : "Garment mesh node to detach"
 @return "True if the node was following a rig"
*>
fn bool Scene.detach_follower(&self, NodeId node)
{
	foreach (i, &follower : self.followers)
	{
		if (follower.node != node) continue;
		follower.joint_map.free();
		self.followers.remove_at(i);
		self.restore_rest_pose(node);
		return true;
	}
	return false;
}

<*
 Removes follower entries whose garment or target character has died, restoring surviving garments to rest.
*>
fn void Scene.sweep_followers(&self)
{
	if (self.followers.len() == 0) return;

	for (sz i = self.followers.len(); i > 0; i--)
	{
		RigFollower* f = &self.followers[i - 1];
		Node* garment = self.node(f.node);
		Node* base = self.node(f.character);
		if (garment == null || base == null || garment.skin < 0 || base.skin < 0)
		{
			NodeId live_garment = garment != null ? f.node : NO_NODE;
			f.joint_map.free();
			self.followers.remove_at(i - 1);
			if (live_garment.is_set()) self.restore_rest_pose(live_garment);
		}
	}
}

<*
 Syncs baked pose offsets for direct rig followers after animations step or change.
*>
fn void Scene.update_followers(&self)
{
	if (self.followers.len() == 0) return;
	self.sweep_followers();

	foreach (&f : self.followers)
	{
		Node* garment = self.node(f.node);
		Node* base = self.node(f.character);
		if (garment == null || base == null) continue;
		garment.pose_asset = base.asset;
		if (f.direct)
		{
			garment.pose = base.pose;
			garment.pose_next = base.pose_next;
			garment.pose_t = base.pose_t;
		}
	}
}