<*
 Shadows: the fit, the pass, and that a shadow is of the pose rather than of the
 bind box.

	`c3c test --trust=full --test-noleak --test-filter three_tests::shadow`

 **What is worth asserting here is not "is the picture darker somewhere".** A
 shadow map that is a frame late, that is fitted to the wrong box, that reads
 itself back mirrored, or that draws the bind pose of an animated character all
 produce a darker patch on the ground and all of them are wrong. So the checks
 are built around things that distinguish those:

 - The fit is asserted **by projecting the scene's own corners through it** and
   requiring every one of them inside the clip box. That is the property the
   whole pass depends on and it needs no device at all.
 - The picture checks compare **the same scene with the pass on and off**, at a
   pixel the caster cannot reach and at one it can — so "everything got darker"
   and "nothing changed" both fail.
 - The pose check moves the character between two frames of one clip and requires
   the shadow to move with it. A bind-pose shadow is stationary and would pass
   every other check in this file.
 - The two skinning paths are required to produce the **byte-identical frame**,
   which is the same standard `three_tests::skinning` holds them to for the
   colour pass.
 - The depth map itself is required to be **byte-identical through both shader
   compilers**, with a bent, turned, translated skinned caster in it.
 - The cut-out variant's map is required to be byte-identical too, with one card
   keeping every texel and one cutting all of them, so the discard is the thing
   being compared.
*>
module three_tests::shadow;

import three;
import three_tests::device;
import vk;
import image;
import std::core::test;
import std::math;
import std::math::vector;
import std::math::matrix;
import collision;

const String FIXTURE = "test/fixtures/skinned.glb";

const uint W = 240;
const uint H = 180;

macro @with_js(; @body(three::JsRuntime* run, three::Renderer* renderer))
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();

	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();

	@body(&runtime, renderer);
}

// One pixel, as rgb. The frame is `R8G8B8A8_SRGB` and the readback is a memcpy,
// so these are the bytes a PNG would carry.
fn char[3] pixel_at(image::Image* img, uint x, uint y)
{
	sz bpp = img.bytes_per_pixel();
	sz at = ((sz)y * (sz)img.width + (sz)x) * bpp;
	return { img.pixels[at], img.pixels[at + 1], img.pixels[at + 2] };
}

fn uint luma_at(image::Image* img, uint x, uint y)
{
	char[3] rgb = pixel_at(img, x, y);
	return (uint)rgb[0] + (uint)rgb[1] + (uint)rgb[2];
}

// How many bytes two frames of the same size disagree about.
fn sz differing_bytes(image::Image* a, image::Image* b)
{
	if (a.width != b.width || a.height != b.height) return sz::max;
	sz count = 0;
	foreach (i, byte : a.pixels)
	{
		if (byte != b.pixels[i]) count++;
	}
	return count;
}

// ============================================================================
// The fit, which needs no device
// ============================================================================

// A point through a column-major matrix, as the shaders do it. Written out
// rather than reached for, because the whole point of these checks is not to ask
// the same code the answer twice.
fn float[4] project(Matrix4f matrix, Vec3 point)
{
	float[<16>] m = matrix.m;
	return {
		m[0] * point.x + m[4] * point.y + m[8] * point.z + m[12],
		m[1] * point.x + m[5] * point.y + m[9] * point.z + m[13],
		m[2] * point.x + m[6] * point.y + m[10] * point.z + m[14],
		m[3] * point.x + m[7] * point.y + m[11] * point.z + m[15],
	};
}

<*
 Every corner of the scene's box lands inside the light's clip volume.

 **The property the whole pass rests on, and the one a picture cannot check.** A
 fit that is slightly too small produces a shadow map with a hole in it, which
 looks like geometry that stopped casting; one with the near and far the wrong
 way round produces an empty map, which looks like shadows being off. Neither
 says anything.

 So this asks the question directly: eight corners, through the matrix `fit`
 produced, all of them within x and y of [-1, 1] and z of [0, 1] — Vulkan's clip
 box, which is what `matrix::ortho` targets and what `shadow_factor` assumes when
 it treats an out-of-range z as "not covered".

 Asserted over several light directions rather than one, including the two
 degenerate ones: straight down, where `look_at`'s +Y up vector is parallel to
 the view and produces a matrix of NaNs if nothing swaps it; and zero, which is
 refused at the JS door and defended again in `fit` because this is the only
 place it would be silent.
*>
fn void the_fit_holds_the_whole_scene() @test
{
	collision::Aabb3 bounds = { .min = { -6, -1, -3 }, .max = { 4, 5, 9 } };

	float[4][*] directions = {
		{ 0.35, 0.80, 0.45, 0 },
		{ 0.0, 1.0, 0.0, 0 },      // straight down: the up-vector degeneracy
		{ 0.0, -1.0, 0.0, 0 },     // and straight up, which is the same one
		{ 1.0, 0.0, 0.0, 0 },      // horizontal, where the near plane is tightest
		{ -0.7, 0.2, -0.6, 0 },
		{ 0.0, 0.0, 0.0, 0 },      // refused elsewhere, survivable here
	};

	foreach (light : directions)
	{
		three::ShadowMap shadows;
		shadows.defaults();
		shadows.size = 1024;
		shadows.fit(light, bounds);

		for (uint corner = 0; corner < 8; corner++)
		{
			Vec3 point = {
				(corner & 1) != 0 ? bounds.max.x : bounds.min.x,
				(corner & 2) != 0 ? bounds.max.y : bounds.min.y,
				(corner & 4) != 0 ? bounds.max.z : bounds.min.z,
			};
			float[4] clip = project(shadows.light_view_projection, point);

			test::@check(
				clip[3] > 0.0f,
				"light [%f %f %f]: corner %d has w = %f", light[0], light[1], light[2], corner, clip[3]
			);
			// A hair of slack, because the fit is exact by construction and float
			// arithmetic on an exact fit lands on the boundary from either side.
			const float EDGE = 1.0001f;
			test::@check(
				clip[0] >= -EDGE && clip[0] <= EDGE && clip[1] >= -EDGE && clip[1] <= EDGE,
				"light [%f %f %f]: corner %d is at x %f y %f, outside the map",
				light[0], light[1], light[2], corner, clip[0], clip[1]
			);
			test::@check(
				clip[2] >= -0.0001f && clip[2] <= EDGE,
				"light [%f %f %f]: corner %d is at depth %f, outside [0, 1]",
				light[0], light[1], light[2], corner, clip[2]
			);
		}
	};
}

<*
 The normal offset and the texel size come out of the fit, and both scale.

 **They are derived rather than set, and that is what makes shadows work at any
 scene size** — the offset that stops a surface shadowing itself is two texels of
 the map, and a texel is only a length once the box has been fitted. So a scene
 ten times bigger has to produce an offset ten times bigger, and a map twice as
 wide has to halve it.

 Both directions are asserted, because the two factors enter the same expression
 and a bug that used the wrong one is a number that still looks plausible.
*>
fn void the_offset_tracks_the_scene_and_the_map() @test
{
	float[4] light = { 0.35, 0.80, 0.45, 0 };
	collision::Aabb3 small = { .min = { -1, -1, -1 }, .max = { 1, 1, 1 } };
	collision::Aabb3 large = { .min = { -10, -10, -10 }, .max = { 10, 10, 10 } };

	three::ShadowMap a;
	a.defaults();
	a.size = 1024;
	a.fit(light, small);

	three::ShadowMap b;
	b.defaults();
	b.size = 1024;
	b.fit(light, large);

	three::ShadowMap c;
	c.defaults();
	c.size = 2048;
	c.fit(light, small);

	test::@check(a.normal_offset > 0.0f, "a fitted scene has an offset, got %f", a.normal_offset);
	test::@check(
		b.normal_offset > a.normal_offset * 9.0f && b.normal_offset < a.normal_offset * 11.0f,
		"a ten times larger scene offsets about ten times as far: %f against %f",
		b.normal_offset, a.normal_offset
	);
	test::@check(
		c.normal_offset > a.normal_offset * 0.45f && c.normal_offset < a.normal_offset * 0.55f,
		"twice the map halves it: %f against %f", c.normal_offset, a.normal_offset
	);
	test::@check(
		math::abs(a.texel - 1.0f / 1024.0f) < 1e-9f && math::abs(c.texel - 1.0f / 2048.0f) < 1e-9f,
		"and a texel is one over the side: %f, %f", a.texel, c.texel
	);
}

<*
 `params` is four zeroes until the pass is live, and `w` is the switch.

 The shader's first line is `if (params.w <= 0.0) return 1.0`, so this is the
 whole of what a frame with no shadow pass costs — and it is also what a script
 setting the intensity to zero produces, which is the same question from the
 other end. Checked because the alternative implementation, a separate flag,
 would leave two things that have to agree.
*>
fn void the_params_are_the_switch() @test
{
	three::ShadowMap shadows;
	shadows.defaults();
	shadows.size = 512;
	shadows.fit({ 0, 1, 0, 0 }, { .min = { -1, -1, -1 }, .max = { 1, 1, 1 } });

	float[4] off = shadows.params();
	test::@check(off[3] == 0.0f, "not live: intensity reads 0, got %f", off[3]);
	test::@check(off[0] == 0.0f && off[1] == 0.0f && off[2] == 0.0f, "and so does everything else");

	shadows.live = true;
	float[4] on = shadows.params();
	test::@check(on[3] == 1.0f, "live: the intensity, got %f", on[3]);
	test::@check(on[0] > 0.0f && on[2] > 0.0f, "with a texel and an offset, got %f and %f", on[0], on[2]);

	shadows.intensity = 0.0f;
	test::@check(
		shadows.params()[3] == 0.0f,
		"and an intensity of zero is the same answer as no pass at all"
	);
}

// ============================================================================
// The shader
// ============================================================================

<*
 The shadow shader is the mesh push contract, one stage, and no samplers.

 Three separate claims and each is load-bearing:

 - **The mesh contract.** `MeshPipeline.init_shadow` holds it to
   `MESH_PUSH_FIELDS`, which is what lets `record_shadow` push the same block the
   main pass pushes and point at the same three buffers. A shadow shader with its
   own push layout would read the instance array at the wrong offset and draw a
   map of geometry that is not in the scene.
 - **One entry point.** A `fragmentMain` here would be a fragment stage running
   over every caster and returning nothing.
 - **No samplers.** The empty descriptor set layout is a case
   `MeshPipeline.build_layouts` did not have until this module existed — the
   binding helper faults on an empty slice rather than producing the empty layout
   it looks like it would.
*>
fn void the_shadow_shader_is_the_mesh_contract() @test
{
	three::ShaderModule mod = three::compile_shader(three::ShaderPass.SHADOW)!!;
	defer mod.free();
	test::@check(mod.ok, "it compiled: %s", mod.diagnostic);

	foreach (expected : three::MESH_PUSH_FIELDS)
	{
		three::ShaderField* found = mod.layout.field_of(expected.name);
		test::@check(found != null, "the push block has a '%s' field", expected.name);
		if (found == null) continue;
		test::@check(
			found.offset == expected.offset && found.size == expected.size,
			"'%s' is at %d+%d and the contract has it at %d+%d",
			expected.name, found.offset, found.size, expected.offset, expected.size
		);
	}
	test::@check(
		mod.layout.push_size == three::ShadowPush::size,
		"and the block adds exactly one face projection: %d bytes, want %d",
		mod.layout.push_size, three::ShadowPush::size
	);

	test::@check(mod.entries.len() == 1, "one entry point, got %d", mod.entries.len());
	if (mod.entries.len() == 1)
	{
		test::@check(mod.entries[0].name == "vertexMain", "and it is vertexMain, got %s", mod.entries[0].name);
	}
	test::@check(mod.layout.bindings.len() == 0, "no samplers, got %d", mod.layout.bindings.len());
}

// ============================================================================
// The pass, from a script
// ============================================================================

// A ground plane and one box above it, lit from almost straight down so the
// shadow lands where the arithmetic below expects it. `SHADOW` is the ground
// just clear of the box; `LIT` is the far corner of the plane, which no caster
// can reach at this light angle.
const String SCENE = `
	const scene = new three.Scene();
	const ground = new three.Mesh(new three.PlaneGeometry(12, 12), new three.MeshLambertMaterial());
	ground.rotation.x = -Math.PI / 2;
	scene.add(ground);
	const box = new three.Mesh(new three.BoxGeometry(2, 2, 2), new three.MeshLambertMaterial());
	box.position.set(0, 2.4, 0);
	scene.add(box);
	three.light.set([0.12, 1.0, 0.12], 0.2);
	three.camera.frameAll();
	three.camera.orbit(0.0, 1.0, three.camera.distance * 0.85);
`;

<*
 The ground under a box is darker with the pass on, and the ground away from it
 is not.

 **Both halves, because either alone passes for the wrong reason.** A shadow that
 darkened everything — a lookup that always reports occluded, an intensity
 applied to the ambient floor as well as the direct term — makes the first check
 pass and the second fail. A pass that recorded nothing makes the second pass and
 the first fail.

 The frames are compared to each other rather than to a stored number, so this
 says nothing about what grey the ground is and everything about what the pass
 did to it.
*>
fn void a_caster_darkens_the_ground_under_it() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult lit_run = run.run(SCENE);
		defer lit_run.free();
		test::@check(lit_run.ok, "the scene built: %s", lit_run.error);

		image::Image lit = renderer.capture()!!;
		defer lit.free();

		three::RunResult on = run.run(`three.light.shadow = true; three.stats().shadowDraws`);
		defer on.free();
		test::@check(on.ok, "shadows went on: %s", on.error);

		image::Image shadowed = renderer.capture()!!;
		defer shadowed.free();

		// Just below the middle of the frame, where the box's shadow falls with the
		// light nearly overhead and the camera looking down at it.
		uint under_x = W / 2;
		uint under_y = (uint)(H * 0.62f);
		// The near edge of the plane, which the box cannot shade from directly
		// above and which is still ground rather than background.
		uint clear_x = W / 2;
		uint clear_y = (uint)(H * 0.92f);

		uint under_before = luma_at(&lit, under_x, under_y);
		uint under_after = luma_at(&shadowed, under_x, under_y);
		uint clear_before = luma_at(&lit, clear_x, clear_y);
		uint clear_after = luma_at(&shadowed, clear_x, clear_y);

		test::@check(
			under_after + 30 < under_before,
			"the ground under the box went from %d to %d", under_before, under_after
		);
		test::@check(
			clear_after == clear_before,
			"and the ground away from it did not move: %d to %d", clear_before, clear_after
		);
	};
}

<*
 One tap shadows the same ground as the four.

 The headset's filter (`MeshPass.one_tap_shadows`) is the same 2x2 bilinear
 compare with one depth for all four texels, so under the box it has to be the
 shadow the four taps draw, within a few levels, and the ground away from the
 box has to stay untouched. The frame has to have drawn through the variant
 without the plane, or the two pictures would agree by not being two.
*>
fn void one_tap_shadows_the_same_ground() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		defer renderer.pass.one_tap_shadows = false;
		three::RunResult built = run.run(SCENE);
		defer built.free();
		test::@check(built.ok, "the scene built: %s", built.error);
		image::Image lit = renderer.capture()!!;
		defer lit.free();

		three::RunResult on = run.run(`three.light.shadow = true`);
		defer on.free();
		image::Image four = renderer.capture()!!;
		defer four.free();
		test::@check((renderer.pass.skip_features & three::SKIP_RECEIVER_PLANE) == 0, "four taps by default");

		renderer.pass.one_tap_shadows = true;
		image::Image one = renderer.capture()!!;
		defer one.free();
		test::@check((renderer.pass.skip_features & three::SKIP_RECEIVER_PLANE) != 0, "the frame dropped the plane");
		test::@check(renderer.pass.lit_pipelines.len() > 0, "and drew through a variant");

		// The two pixels `a_caster_darkens_the_ground_under_it` reads.
		uint under_x = W / 2;
		uint under_y = (uint)(H * 0.62f);
		uint clear_x = W / 2;
		uint clear_y = (uint)(H * 0.92f);
		uint under_four = luma_at(&four, under_x, under_y);
		uint under_one = luma_at(&one, under_x, under_y);
		test::@check(under_one + 30 < luma_at(&lit, under_x, under_y),
			"the ground under the box went from %d to %d", luma_at(&lit, under_x, under_y), under_one);
		test::@check(math::abs((int)under_one - (int)under_four) <= 6,
			"as dark as with four taps: %d against %d", under_one, under_four);
		test::@check(luma_at(&one, clear_x, clear_y) == luma_at(&lit, clear_x, clear_y),
			"and the ground away from it did not move: %d to %d",
			luma_at(&lit, clear_x, clear_y), luma_at(&one, clear_x, clear_y));
	};
}

<*
 Turning the pass off puts the frame back exactly as it was.

 **The claim that shadows cost nothing when they are off**, asserted as byte
 equality rather than as a resemblance. It covers more than it looks like: the
 draw list is built differently while shadows are on (no camera frustum), the
 frame block carries different numbers, and binding 1 carries a different image —
 so a frame that came back merely *similar* would mean one of those three did not
 go back.
*>
fn void turning_the_pass_off_restores_the_frame() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(SCENE);
		defer built.free();
		test::@check(built.ok, "the scene built: %s", built.error);

		image::Image before = renderer.capture()!!;
		defer before.free();

		three::RunResult on = run.run(`three.light.shadow = true`);
		defer on.free();
		image::Image during = renderer.capture()!!;
		defer during.free();

		three::RunResult off = run.run(`three.light.shadow = false`);
		defer off.free();
		image::Image after = renderer.capture()!!;
		defer after.free();

		test::@check(differing_bytes(&before, &during) > 0, "the pass changed something");
		test::@check(
			differing_bytes(&before, &after) == 0,
			"and turning it off changed it back, %d bytes still differ",
			differing_bytes(&before, &after)
		);
	};
}

<*
 A transparent material casts nothing, and neither does a debug helper.

 Counted through `stats().shadowDraws` rather than looked for in the picture,
 because "no shadow appeared" is also what a broken pass produces. The count says
 which buckets were recorded, and the arithmetic is exact: two opaque meshes cast,
 the glass and the helper do not.
*>
fn void glass_and_helpers_cast_nothing() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult result = run.run(`
			const scene = new three.Scene();
			const ground = new three.Mesh(new three.PlaneGeometry(12, 12), new three.MeshLambertMaterial());
			ground.rotation.x = -Math.PI / 2;
			scene.add(ground);
			const solid = new three.Mesh(new three.BoxGeometry(2, 2, 2), new three.MeshLambertMaterial());
			solid.position.set(-2, 2, 0);
			scene.add(solid);
			const glass = new three.Mesh(
				new three.BoxGeometry(2, 2, 2),
				new three.MeshLambertMaterial({ transparent: true, opacity: 0.4 })
			);
			glass.position.set(2, 2, 0);
			scene.add(glass);
			scene.add(new three.BoxHelper(solid));
			three.light.shadow = true;
			three.camera.frameAll();
			three.render();
			const s = three.stats();
			return [s.drawCalls, s.shadowDraws].join(',');
		`);
		defer result.free();

		test::@check(result.ok, "the script ran: %s", result.error);
		test::@check(
			result.value == `"4,2"`,
			"four buckets, two of them casters, got '%s'", result.value
		);
	};
}

<*
 A material with `castShadow` off stays out of the map, and turning it back on
 puts it back: grass that would cost a place in the map for nothing.
*>
fn void a_material_that_asks_casts_nothing() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult result = run.run(`
			const scene = new three.Scene();
			const ground = new three.Mesh(new three.PlaneGeometry(12, 12), new three.MeshLambertMaterial());
			ground.rotation.x = -Math.PI / 2;
			scene.add(ground);
			const solid = new three.Mesh(new three.BoxGeometry(2, 2, 2), new three.MeshLambertMaterial());
			solid.position.set(-2, 2, 0);
			scene.add(solid);
			const grass = new three.Mesh(new three.BoxGeometry(2, 2, 2), new three.MeshLambertMaterial({ castShadow: false }));
			grass.position.set(2, 2, 0);
			scene.add(grass);
			three.light.shadow = true;
			three.camera.frameAll();
			three.render();
			const off = three.stats().shadowDraws;
			const asked = grass.material.castShadow;
			grass.material.castShadow = true;
			three.render();
			return [three.stats().drawCalls, off, three.stats().shadowDraws, asked].join(',');
		`);
		defer result.free();

		test::@check(result.ok, "the script ran: %s", result.error);
		test::@check(
			result.value == `"3,2,3,false"`,
			"three buckets, two casters, then three once it asks again, got '%s'", result.value
		);
	};
}

// ============================================================================
// Skinning, which is what a second geometry pass is hardest on
// ============================================================================

<*
 A character's shadow is of the pose it is in, not of the pose it was authored
 in.

 **The check the whole shadow-of-a-skinned-mesh question comes down to.** A
 shadow pass that skipped the blend draws the bind pose into the map: the picture
 still has a shadow in it, it is still in the right place, and it simply never
 moves. So the character is posed at two different points of one clip and the
 shadow is required to differ between them — while the frame with shadows off at
 those same two times is required to differ too, which is what rules out "the
 clip did nothing" as the explanation.
*>
fn void the_shadow_follows_the_pose() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const scene = new three.Scene();
			const ground = new three.Mesh(new three.PlaneGeometry(8, 8), new three.MeshLambertMaterial());
			ground.rotation.x = -Math.PI / 2;
			ground.position.y = -0.02;
			scene.add(ground);
			globalThis.actor = (await three.load('test/fixtures/skinned.glb')).instantiate();
			scene.add(actor);
			three.light.set([0.3, 1.0, 0.2], 0.2);
			three.camera.frameAll();
			three.camera.orbit(0.2, 0.9, three.camera.distance);
		`);
		defer built.free();
		test::@check(built.ok, "the scene built: %s", built.error);

		three::RunResult rest = run.run(`actor.play('Bend', { time: 0 })`);
		defer rest.free();
		image::Image unshadowed_rest = renderer.capture()!!;
		defer unshadowed_rest.free();

		three::RunResult bent = run.run(`actor.play('Bend', { time: 0.9 })`);
		defer bent.free();
		image::Image unshadowed_bent = renderer.capture()!!;
		defer unshadowed_bent.free();

		test::@check(
			differing_bytes(&unshadowed_rest, &unshadowed_bent) > 0,
			"the clip moves the character at all"
		);

		three::RunResult on = run.run(`three.light.shadow = true; actor.play('Bend', { time: 0 })`);
		defer on.free();
		image::Image shadow_rest = renderer.capture()!!;
		defer shadow_rest.free();

		three::RunResult moved = run.run(`actor.play('Bend', { time: 0.9 })`);
		defer moved.free();
		image::Image shadow_bent = renderer.capture()!!;
		defer shadow_bent.free();

		// The mesh itself moved in both pairs, so the shadowed pair differing is
		// not on its own the claim. What is: the *difference between the pairs* has
		// to grow, because the shadow moved as well as the character.
		sz without = differing_bytes(&unshadowed_rest, &unshadowed_bent);
		sz with = differing_bytes(&shadow_rest, &shadow_bent);
		test::@check(
			with > without,
			"the shadow moved with the pose: %d bytes changed with the pass on, %d with it off",
			with, without
		);
	};
}

<*
 A compute-skinned character and a vertex-skinned one cast the same shadow.

 The two paths do the same arithmetic in different places, and
 `three_tests::skinning` holds them to a byte-identical *colour* frame for that
 reason. This is the same standard with the shadow pass on — which is the
 stronger claim, because the shadow pass reads the compute pass's output through
 a second pipeline and a barrier that the colour pass alone does not prove
 anything about.

 It is also where the compute path stops being strictly more work: one blend, two
 passes reading it. `plan.md` §3 predicted this pass by name as the thing that
 would make it break even.
*>
fn void the_two_skinning_paths_cast_the_same_shadow() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult vertex = run.run(`
			const scene = new three.Scene();
			const ground = new three.Mesh(new three.PlaneGeometry(8, 8), new three.MeshLambertMaterial());
			ground.rotation.x = -Math.PI / 2;
			ground.position.y = -0.02;
			scene.add(ground);
			const actor = (await three.load('test/fixtures/skinned.glb')).instantiate();
			scene.add(actor);
			actor.play('Bend', { time: 0.6 });
			three.light.set([0.3, 1.0, 0.2], 0.2);
			three.light.shadow = true;
			three.camera.frameAll();
			three.camera.orbit(0.2, 0.9, 6);
			return three.stats().preskinnedInstances;
		`);
		defer vertex.free();
		test::@check(vertex.ok, "the vertex-skinned scene built: %s", vertex.error);
		test::@check(vertex.value == "0", "and is not routed through compute, got '%s'", vertex.value);

		image::Image through_vertex = renderer.capture()!!;
		defer through_vertex.free();

		three::RunResult compute = run.run(`
			const scene = new three.Scene();
			const ground = new three.Mesh(new three.PlaneGeometry(8, 8), new three.MeshLambertMaterial());
			ground.rotation.x = -Math.PI / 2;
			ground.position.y = -0.02;
			scene.add(ground);
			const actor = (await three.load('test/fixtures/skinned.glb'))
				.instantiate(undefined, { skinning: 'compute' });
			scene.add(actor);
			actor.play('Bend', { time: 0.6 });
			three.light.set([0.3, 1.0, 0.2], 0.2);
			three.light.shadow = true;
			three.camera.frameAll();
			three.camera.orbit(0.2, 0.9, 6);
			return three.stats().preskinnedInstances;
		`);
		defer compute.free();
		test::@check(compute.ok, "the compute-skinned scene built: %s", compute.error);
		test::@check(compute.value != "0", "and is routed through compute, got '%s'", compute.value);

		image::Image through_compute = renderer.capture()!!;
		defer through_compute.free();

		test::@check(
			differing_bytes(&through_vertex, &through_compute) == 0,
			"the two paths draw the same shadowed frame, %d bytes differ",
			differing_bytes(&through_vertex, &through_compute)
		);
	};
}

fn sz shadow_depth_texel(vk::Format format)
{
	switch (format)
	{
		case FORMAT_D32_SFLOAT: return 4;
		case FORMAT_D24_UNORM_S8_UINT: return 4;
		case FORMAT_D32_SFLOAT_S8_UINT: return 8;
		default: return 4;
	}
}

<*
 One shadow atlas's depth bytes, clear value included.

 The map is copied out whole rather than sampled: `vkCmdCopyImageToBuffer`
 converts nothing, so the words that come back are the words the rasteriser and
 its clear wrote. The layout goes back where the frame's descriptors expect it,
 so this runs between captures.
*>
fn char[] read_shadow_depth(three::Renderer* renderer)
{
	three::ShadowAtlas* atlas = &renderer.pass.shadow_manager.atlas;
	sz bytes = (sz)atlas.width * atlas.height * shadow_depth_texel(atlas.format);
	vk::Memory staging = vk::new_buffer(
		&renderer.gpu.allocator,
		usage: vk::BufferUsageFlagBits.BUFFER_USAGE_TRANSFER_DST_BIT,
		properties: vk::MemoryPropertyFlagBits.MEMORY_PROPERTY_HOST_VISIBLE_BIT
			| vk::MemoryPropertyFlagBits.MEMORY_PROPERTY_HOST_COHERENT_BIT,
		data_size: bytes
	)!!;
	defer staging.free();

	renderer.gpu.handle.@single_time_command(queue: renderer.gpu.graphics ; vk::CommandBuffer cmd)
	{
		vk::ImageMemoryBarrier2 read = {
			...three::IMAGE_BARRIER,
			.subresourceRange = three::DEPTH_LEVEL,
			.image = atlas.live.image,
			.srcStageMask = vk::PipelineStageFlagBits2.PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
			.srcAccessMask = vk::AccessFlagBits2.ACCESS_2_SHADER_SAMPLED_READ_BIT
				| vk::AccessFlagBits2.ACCESS_2_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT,
			.dstStageMask = vk::PipelineStageFlagBits2.PIPELINE_STAGE_2_ALL_TRANSFER_BIT,
			.dstAccessMask = vk::AccessFlagBits2.ACCESS_2_TRANSFER_READ_BIT,
			.oldLayout = vk::ImageLayout.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
			.newLayout = vk::ImageLayout.IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
		};
		vk::cmdPipelineBarrier2(cmd, &&vk::dependencyInfo().setImageMemoryBarriers({ read }));
		vk::BufferImageCopy region = {
			.imageSubresource = {
				.aspectMask = vk::ImageAspectFlagBits.IMAGE_ASPECT_DEPTH_BIT,
				.mipLevel = 0,
				.baseArrayLayer = 0,
				.layerCount = 1,
			},
			.imageOffset = { 0, 0, 0 },
			.imageExtent = { atlas.width, atlas.height, 1 },
		};
		vk::cmdCopyImageToBuffer(cmd, atlas.live.image, vk::ImageLayout.IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
			staging.buffer, 1, &region);

		vk::ImageMemoryBarrier2 restore = {
			...read,
			.srcStageMask = vk::PipelineStageFlagBits2.PIPELINE_STAGE_2_ALL_TRANSFER_BIT,
			.srcAccessMask = vk::AccessFlagBits2.ACCESS_2_TRANSFER_READ_BIT,
			.dstStageMask = vk::PipelineStageFlagBits2.PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT
				| vk::PipelineStageFlagBits2.PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT,
			.dstAccessMask = vk::AccessFlagBits2.ACCESS_2_DEPTH_STENCIL_ATTACHMENT_READ_BIT
				| vk::AccessFlagBits2.ACCESS_2_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT,
			.oldLayout = vk::ImageLayout.IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
			.newLayout = vk::ImageLayout.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
		};
		vk::cmdPipelineBarrier2(cmd, &&vk::dependencyInfo().setImageMemoryBarriers({ restore }));
	}!!;

	char[] out = alloc::new_array(mem, char, bytes);
	mem::copy(out.ptr, staging.data(), bytes);
	return out;
}



// ============================================================================
// Materials
// ============================================================================

<*
 A `ShaderMaterial` whose body is the default draws the **byte-identical shadowed
 frame** that no material at all draws.

 **This is the check `g_shadow` exists to make passable.** `lambert(s.normal)` is
 how every material in this project, in `docs/` and in `examples/` asks for
 the built-in light, so the shadow had to reach all of them — which is why it went
 inside `lambert` rather than into its signature. The failure that would otherwise
 be silent is a `ShaderMaterial` standing in its own light: the surface renders,
 the body is unchanged, and it is the one thing in the scene that ignores the
 shadow map.

 Asserted as byte equality rather than as a resemblance, which is stronger than it
 needs to be and is free: the template's header claims a material is a change of
 *shading* and not a second renderer, and two pipelines computing the same
 arithmetic on one device produce the same bytes. It was already true before
 shadows and nothing checked it at the pixel level; it is checked now because
 shadows are the first thing that could have broken it invisibly.

 The third frame is what stops this passing for the wrong reason: with shadows off
 the two materials also agree, so the scene has to be one where the pass actually
 changed something.

 **The pitch is set before `frameAll` and the distance is never scaled**, which
 matters here in a way it would not in a script: the camera survives
 `new three.Scene()` by design, so the second scene starts from wherever the first
 left it — and `frameAll` fits against the *current* angle, so fitting first and
 turning afterwards gives two different distances for two identical scenes. Both
 halves of that were got wrong the first time this was written, and both produced
 frames that differ for a reason with nothing to do with the materials.
*>
fn void a_shader_material_draws_the_same_shadowed_frame() @test
{
	String scene = `
		const scene = new three.Scene();
		const ground = new three.Mesh(new three.PlaneGeometry(12, 12), MATERIAL);
		ground.rotation.x = -Math.PI / 2;
		scene.add(ground);
		const box = new three.Mesh(new three.BoxGeometry(2, 2, 2), new three.MeshLambertMaterial());
		box.position.set(0, 3, 0);
		scene.add(box);
		three.light.set([0.25, 1.0, 0.35], 0.2);
		three.camera.orbit(0, 45);
		three.camera.frameAll();
	`;

	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		@pool()
		{
			String plain_source = scene.treplace("MATERIAL", "new three.MeshLambertMaterial()");
			String custom_source = scene.treplace(
				"MATERIAL",
				`new three.ShaderMaterial({ fragment: "fn float3 shade(Surface s) { return s.albedo * lambert(s, s.normal); }" })`
			);

			three::RunResult plain = run.run(plain_source);
			defer plain.free();
			test::@check(plain.ok, "the plain scene built: %s", plain.error);

			image::Image unshadowed = renderer.capture()!!;
			defer unshadowed.free();

			three::RunResult on = run.run(`three.light.shadow = true`);
			defer on.free();
			image::Image with_lambert = renderer.capture()!!;
			defer with_lambert.free();

			test::@check(
				differing_bytes(&unshadowed, &with_lambert) > 0,
				"the scene is one the shadow pass changes"
			);

			three::RunResult custom = run.run(custom_source);
			defer custom.free();
			test::@check(custom.ok, "the ShaderMaterial scene built: %s", custom.error);

			three::RunResult again = run.run(`three.light.shadow = true`);
			defer again.free();
			image::Image with_body = renderer.capture()!!;
			defer with_body.free();

			test::@check(
				differing_bytes(&with_lambert, &with_body) == 0,
				"and a body of `s.albedo * lambert(s.normal)` draws it identically, %d bytes differ",
				differing_bytes(&with_lambert, &with_body)
			);
		};
	};
}

<*
 A body of `standard(s)` draws the byte-identical frame no material at all draws.

 **The claim the specular term had to keep.** `s.albedo * lambert(s.normal)` was
 the whole of the built-in shading until there was a highlight; now the built-in
 is a diffuse half the metalness takes away and a specular half it gives back, and
 `standard(s)` is the name for both of them together. If that name is not exactly
 what `material.shady` computes then the sentence in `docs/` — "standard(s) IS
 the built-in shading, whole" — is a comment rather than a fact, and a material
 written to look like the default would be subtly not.

 Byte equality for `a_shader_material_draws_the_same_shadowed_frame`'s reason: two
 pipelines computing the same arithmetic on one device produce the same bytes, so
 anything weaker would pass for a body that was merely close.

 The material carries a roughness, a metalness and a reflectance so that the
 highlight is actually part of what is being compared. With all three at their
 defaults both sides reduce to the old arithmetic and the test would pass without
 the specular term existing at all.

 Proved by injection: drop the `(1 - s.metalness)` from `standard` and the two
 frames stop matching.
*>
fn void a_body_of_standard_draws_the_built_in_frame() @test
{
	String scene = `
		const scene = new three.Scene();
		const ground = new three.Mesh(new three.PlaneGeometry(12, 12), MATERIAL);
		ground.rotation.x = -Math.PI / 2;
		scene.add(ground);
		const box = new three.Mesh(new three.BoxGeometry(2, 2, 2), new three.MeshLambertMaterial());
		box.position.set(0, 3, 0);
		scene.add(box);
		three.light.set([0.25, 1.0, 0.35], 0.2);
		three.camera.orbit(0, 45);
		three.camera.frameAll();
	`;

	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		@pool()
		{
			String surface = `roughness: 0.3, metalness: 0.4, reflectance: 0.8`;
			String plain_source = scene.treplace(
				"MATERIAL", string::tformat("new three.MeshLambertMaterial({ %s })", surface)
			);
			String custom_source = scene.treplace(
				"MATERIAL",
				string::tformat(
					`new three.ShaderMaterial({ fragment: "fn float3 shade(Surface s) { return standard(s); }", %s })`,
					surface
				)
			);

			three::RunResult plain = run.run(plain_source);
			defer plain.free();
			test::@check(plain.ok, "the plain scene built: %s", plain.error);

			three::RunResult on = run.run(`three.light.shadow = true`);
			defer on.free();
			image::Image built_in = renderer.capture()!!;
			defer built_in.free();

			three::RunResult custom = run.run(custom_source);
			defer custom.free();
			test::@check(custom.ok, "the ShaderMaterial scene built: %s", custom.error);

			three::RunResult again = run.run(`three.light.shadow = true`);
			defer again.free();
			image::Image with_body = renderer.capture()!!;
			defer with_body.free();

			test::@check(
				differing_bytes(&built_in, &with_body) == 0,
				"a body of `standard(s)` draws it identically, %d bytes differ",
				differing_bytes(&built_in, &with_body)
			);
		};
	};
}

<*
 Only light zero is shadowed, because only light zero was fitted.

 **The regression this exists for is a shadow applied to every light.** The map is
 fitted around light zero and nothing else, so folding its factor into every term
 of the loop would darken a surface for an occluder that is not between it and
 that light — a shadow in the wrong place, cast by the wrong thing, and the
 brighter the fill light the more obviously wrong it looks.

 The two frames are the same scene lit by the same one white light from the same
 direction. In the first that light is the sun and the shadow pass is off; in the
 second it is slot one, the sun is at zero intensity, and the shadow pass is on
 and rendering a map. They must come out byte for byte the same, which they can
 only do if the map reaches light zero and stops.

 Proved by injection: multiply `direct` by `g_shadow` outside the loop in
 `lambert` instead of light zero's term inside it, and the second frame gains the
 box's shadow.
*>
fn void only_the_sun_is_shadowed() @test
{
	String scene = `
		const scene = new three.Scene();
		const ground = new three.Mesh(new three.PlaneGeometry(12, 12));
		ground.rotation.x = -Math.PI / 2;
		scene.add(ground);
		const box = new three.Mesh(new three.BoxGeometry(2, 2, 2));
		box.position.set(0, 3, 0);
		scene.add(box);
		three.light.set([0.25, 1.0, 0.35], 0.2);
		three.camera.orbit(0, 45);
		three.camera.frameAll();
	`;

	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		@pool()
		{
			three::RunResult built = run.run(scene);
			defer built.free();
			test::@check(built.ok, "the scene built: %s", built.error);

			image::Image unshadowed = renderer.capture()!!;
			defer unshadowed.free();

			three::RunResult shadowed = run.run(`three.light.shadow = true`);
			defer shadowed.free();
			image::Image with_shadow = renderer.capture()!!;
			defer with_shadow.free();
			test::@check(
				differing_bytes(&unshadowed, &with_shadow) > 0,
				"the scene is one the shadow pass changes"
			);

			// The same light, moved into a slot the map was not fitted around.
			three::RunResult moved = run.run(`
				three.lights.add(three.light.direction, three.light.color, 1);
				three.light.intensity = 0;
				three.render(three.scene);
				return three.lights.length;
			`);
			defer moved.free();
			test::@check(moved.ok, "the second script succeeded: %s", moved.error);
			test::@check(moved.value == "2", "there are two lights: %s", moved.value);

			image::Image fill = renderer.capture()!!;
			defer fill.free();

			test::@check(
				differing_bytes(&unshadowed, &fill) == 0,
				"a scene lit only by light one is unshadowed even with the pass running, %d bytes differ",
				differing_bytes(&unshadowed, &fill)
			);
		};
	};
}

// ============================================================================
// What the settings do, and what they cost when they are off
// ============================================================================

<*
 A frame with shadows off allocates no image and compiles no shader.

 The opt-in claim, asserted on the two expensive things rather than on the
 setting. `ShadowMap.enabled` being false is what a script wrote; `created` being
 0 and `pipeline_ready` being false is what it bought.
*>
fn void shadows_off_build_nothing() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(SCENE);
		defer built.free();
		test::@check(built.ok, "the scene built: %s", built.error);

		image::Image shot = renderer.capture()!!;
		defer shot.free();

		three::ShadowMap* shadows = &renderer.pass.shadows;
		test::@check(!shadows.enabled, "shadows are off by default");
		test::@check(shadows.created == 0, "no image was created, got one of %d", shadows.created);
		test::@check(!shadows.pipeline_ready, "and no shadow shader was compiled");

		three::RunResult on = run.run(`three.light.shadow = true`);
		defer on.free();
		image::Image with = renderer.capture()!!;
		defer with.free();

		test::@check(shadows.created == shadows.size, "turning them on created the map at %d", shadows.size);
		test::@check(shadows.pipeline_ready, "and compiled the shader");
	};
}

<*
 The size is clamped and rounded to a power of two, and reads back as what will
 be allocated.

 A shadow map is a memory footprint, and a script that asks for 3000 and is
 quietly given 4096 has been told the wrong number about its own budget. Rounding
 *down* rather than to the nearest, because the surprise a script can absorb is
 slightly blockier shadows and not twice the memory.
*>
fn void the_size_is_clamped_and_rounded() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult result = run.run(`
			const sizes = [];
			for (const want of [1, 200, 256, 300, 1023, 2048, 100000]) {
				three.light.shadow.size = want;
				sizes.push(three.light.shadow.size);
			}
			return sizes.join(',');
		`);
		defer result.free();

		test::@check(result.ok, "the script ran: %s", result.error);
		test::@check(
			result.value == `"256,256,256,256,512,2048,8192"`,
			"clamped to 256..8192 and rounded down to a power of two, got '%s'", result.value
		);
	};
}

<*
 The four settings are independent, and `new three.Scene()` puts them back.

 The independence is what the all-four-at-once host call has to be checked for:
 `shadowSet` takes the lot every time, so a setter that read one of the other
 three back wrongly would quietly reset it. The reset is the rule
 `three.light.direction` and `scene.background` already follow — a scene that sets
 something and a scene that does not have to render the same first frame.
*>
fn void the_settings_are_independent_and_a_new_scene_resets_them() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		// The bias is a power of two so that it survives the round trip through a
		// `float` and back into a JS double unchanged. 0.002 comes back as
		// 0.0020000000949949026, which is a true statement about float32 and a
		// terrible thing to write in an expected value.
		three::RunResult set = run.run(`
			three.light.shadow.enabled = true;
			three.light.shadow.size = 1024;
			three.light.shadow.bias = 0.0009765625;
			three.light.shadow.intensity = 0.5;
			const s = three.light.shadow;
			return [s.enabled, s.size, s.bias, s.intensity].join(',');
		`);
		defer set.free();
		test::@check(set.ok, "the script ran: %s", set.error);
		test::@check(
			set.value == `"true,1024,0.0009765625,0.5"`,
			"all four survived each other, got '%s'", set.value
		);

		three::RunResult object_form = run.run(`
			three.light.shadow = { size: 512 };
			const s = three.light.shadow;
			return [s.enabled, s.size, s.bias, s.intensity].join(',');
		`);
		defer object_form.free();
		test::@check(object_form.ok, "the object form ran: %s", object_form.error);
		test::@check(
			object_form.value == `"true,512,0.0009765625,0.5"`,
			"and an object sets only what it names, got '%s'", object_form.value
		);

		three::RunResult reset = run.run(`
			new three.Scene();
			const s = three.light.shadow;
			return [s.enabled, s.size, s.bias, s.intensity].join(',');
		`);
		defer reset.free();
		test::@check(reset.ok, "the reset ran: %s", reset.error);
		test::@check(
			reset.value == `"false,2048,0,1"`,
			"a new Scene restores the defaults, got '%s'", reset.value
		);
	};
}

<*
 The camera keeps its cull while the pass is on, and the casters it dropped are
 still in the shadow pass's list.

 **This is §18.2, and it replaces a test that pinned the opposite.** Until the
 second draw list existed, one uncalled list served both passes and
 `culledLastFrame` read 0 whenever shadows were on — honest, because nothing was
 dropped, and useless, because it said nothing about the camera. The old test
 asserted that zero. What is asserted now is that the number does not move at
 all: the same scene culls the same copies with the pass on and with it off, so
 turning shadows on costs the colour pass nothing.

 The three numbers together are what make this more than "culling still works":

 - `culledLastFrame` is the same on and off, so the camera's list is unchanged.
 - `shadowCulled` is **more than zero and fewer than `culledLastFrame`**, which is
   the whole shape of two lists in one number. Zero would mean the light's box is
   still the whole scene — the pre-§18.1 fit. Equal to `culledLastFrame` would
   mean the camera's frustum had been applied to both passes, which is the
   mistake this item is one line away from. Between them is a shadow list that is
   larger than the colour list and smaller than everything.
 - `shadowDraws` is 1, so the pass did record the bucket holding them.

 The exact number is not asserted, and deliberately: it is a property of where
 §18.1's square landed on the texel grid, and a fixture pinned to it would fail
 on a change to the snapping that was an improvement.

 The scene puts most of its copies outside the camera's view so that there is
 something to cull. It leaves the camera's target alone rather than aiming it:
 `three.camera.lookAt([0, 0, 0])` puts the turntable's focus at NaN, every
 frustum plane follows it, and nothing is culled — a failure that looks exactly
 like the one this test is here to detect.

 **Proved by injection.** `Scene.update` passing the *camera's* frustum as the
 light's — the one-line version of "give the shadow pass a cull too", and the
 mistake this whole item is one edit away from: "every dropped copy is still a
 caster, got '39'". `culledLastFrame` and `shadowDraws` are both unchanged by it,
 which is the argument for asserting all three. Restored, green again.

 Passing `null` for the light frustum instead — a second list threaded through
 the signature and not through the call — leaves every check here green, because
 then nothing is kept for the light and `shadowCulled` is never counted. That
 failure is caught in pixels by the test below, and the pair is deliberate: this
 one says the *lists* are two, that one says the *shadow* is still right.
*>
fn void the_camera_keeps_its_cull_while_the_pass_is_on() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult culled = run.run(`
			const scene = new three.Scene();
			const geometry = new three.BoxGeometry(1, 1, 1);
			const material = new three.MeshLambertMaterial();
			for (let i = 0; i < 40; i++) {
				const box = new three.Mesh(geometry, material);
				box.position.set((i - 20) * 6, 0, 0);
				scene.add(box);
			}
			// Degrees, and the target is left where it starts.
			three.camera.orbit(0, 20, 8);
			three.render();
			return three.stats().culledLastFrame;
		`);
		defer culled.free();
		test::@check(culled.ok, "the script ran: %s", culled.error);
		test::@check(culled.value != "0", "the camera culls something to begin with, got '%s'", culled.value);

		three::RunResult lit = run.run(`
			three.light.shadow = true;
			three.render();
			const s = three.stats();
			return [s.culledLastFrame, s.shadowCulled, s.shadowDraws].join(',');
		`);
		defer lit.free();
		test::@check(lit.ok, "the second script ran: %s", lit.error);

		String[] parts = lit.value.trim(`"`).tsplit(",");
		test::@check(parts.len == 3, "three numbers came back: %s", lit.value);
		if (parts.len != 3) return;

		test::@check(
			parts[0] == culled.value,
			"the camera culls the same %s copies with the pass on, got '%s'", culled.value, parts[0]
		);
		int camera_dropped = culled.value.to_int() ?? -1;
		int both_dropped = parts[1].to_int() ?? -1;
		test::@check(
			both_dropped > 0,
			"the light's box drops something of its own, got '%s' — is the fit still the whole scene?", parts[1]
		);
		test::@check(
			both_dropped < camera_dropped,
			"and keeps casters the camera dropped: %d of %d went to neither pass", both_dropped, camera_dropped
		);
		test::@check(parts[2] == "1", "and the pass recorded the bucket, got '%s'", parts[2]);

		three::RunResult again = run.run(`
			three.light.shadow = false;
			three.render();
			const s = three.stats();
			return [s.culledLastFrame, s.shadowCulled].join(',');
		`);
		defer again.free();
		test::@check(again.ok, "the third script ran: %s", again.error);
		test::@check(
			again.value.contains(culled.value),
			"and it culls the same afterwards, got '%s'", again.value
		);
		test::@check(
			again.value.ends_with(`,0"`) || again.value.ends_with(",0"),
			"with no light box to be outside of, got '%s'", again.value
		);
	};
}

<*
 A caster the camera cannot see still darkens the ground it can.

 **The regression §18.2 could have introduced, asserted in pixels.** Giving the
 shadow pass a cull is one line away from giving it the *camera's* cull, and the
 result is a scene whose shadows appear and vanish as the caster crosses the edge
 of the frame — which is the single most conspicuous failure a shadow map has,
 and no counter in `stats()` would show it.

 The fixture is built so that the caster cannot be in shot: a post 8 units tall
 at x = 20, with the camera looking down at the origin from 7 units away, is
 outside the frustum by a wide margin — and `culledLastFrame` is asserted to be
 1, so a fixture that accidentally framed it fails rather than passing for the
 wrong reason. The sun is 14 degrees above the horizon on the +x side, which
 throws a streak roughly thirty units long back across the origin.

 The two frames are the same scene with the pass off and on, compared at one
 pixel the streak lands on and one it does not, exactly as
 `a_caster_darkens_the_ground_under_it` does — so "the whole frame got darker"
 fails too. The streak runs along z = 0 and is two units wide, so the two
 samples are one *column* apart in z rather than in x: the whole of the middle
 row is inside it.

 **Proved by injection**, twice, and this is the check that catches both:

 - `Scene.update` passing the camera's frustum as the light's: "the ground under
   the off-screen caster went from 411 to 411".
 - `Scene.update` passing `null` for the light frustum while the pass is live,
   which the counter test above cannot see at all: the same 411 to 411.

 The picture is otherwise unchanged in both, and every other test in this file
 stays green, which is the argument for asserting this in pixels. Restored,
 green again.
*>
fn void a_caster_outside_the_frustum_still_casts() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const scene = new three.Scene();
			const ground = new three.Mesh(new three.PlaneGeometry(80, 80), new three.MeshLambertMaterial());
			ground.rotation.x = -Math.PI / 2;
			scene.add(ground);

			const post = new three.Mesh(new three.BoxGeometry(2, 8, 2), new three.MeshLambertMaterial());
			post.position.set(20, 4, 0);
			scene.add(post);

			// Low from +x, so the post's shadow is thrown back across the origin.
			three.light.set([0.97, 0.24, 0.0], 0.25);
			three.camera.lookAt(0, 0, 0);
			three.camera.orbit(0, 70, 7);
			three.render();
			return three.stats().culledLastFrame;
		`);
		defer built.free();
		test::@check(built.ok, "the scene built: %s", built.error);
		test::@check(built.value == "1", "the caster is out of frame to begin with, got '%s'", built.value);

		image::Image before = renderer.capture()!!;
		defer before.free();

		three::RunResult on = run.run(`three.light.shadow = true; three.render();`);
		defer on.free();
		test::@check(on.ok, "the pass turned on: %s", on.error);

		image::Image after = renderer.capture()!!;
		defer after.free();

		// The streak covers the middle band of the picture — measured, y 63 to 117
		// of 180 — so the centre is inside it and a sixth of the way down is not.
		uint shaded_before = luma_at(&before, W / 2, H / 2);
		uint shaded_after  = luma_at(&after,  W / 2, H / 2);
		uint clear_before  = luma_at(&before, W / 2, H / 6);
		uint clear_after   = luma_at(&after,  W / 2, H / 6);

		test::@check(
			shaded_after + 30 < shaded_before,
			"the ground under the off-screen caster went from %d to %d", shaded_before, shaded_after
		);
		test::@check(
			clear_after == clear_before,
			"and the ground away from it did not move: %d to %d", clear_before, clear_after
		);
	};
}

<*
 The pass costs what `shadowMs` says it costs, and the scene pass does not pay
 for it.

 This is the check that makes the breakdown an instrument rather than a
 decoration, and `plan.md` §18.3 is the reason it exists: the first outdoor
 scene on this engine spent two thirds of its frame here, and finding that out
 meant rendering the same village six times with the scene edited between the
 runs. A number that moved when the pass was turned on but was charged to the
 wrong phase would have sent that investigation somewhere else.

 **Three claims.**

 - With the pass off, `shadow` is a rounding error against the frame: the mark
   is still recorded — `gpu/timing.c3` says why every mark is unconditional —
   and it bounds no commands.
 - With the pass on, `shadow` is milliseconds. A 2048-texel depth map over a
   scene this small is almost all fill, so this is the largest single number in
   the frame and not a marginal one.
 - **The growth lands in `shadow` and not in `total` alone.** A timer that
   charged the pass to whichever phase happened to be next reports the same
   `total` and the same "shadows are expensive", and a check on either of those
   would pass. So the last check is on the *increase in the frame* against the
   *increase in that one phase*, which is the property a breakdown is for.

 **Proved by injection.** The `FrameMark.SHADOW` write moved above
 `record_shadow` rather than below it — the whole of the mistake, and it changes
 nothing else about the frame: "a shadowed frame spent 0.000000 ms in the shadow
 pass, of 0.554708 (timestamps=true)". It lands on the second check rather than
 the third, because a misplaced mark leaves the phase at nothing rather than at
 a wrong number; the third check is what survives a shadow figure that is
 plausible. Restored, green again.
*>
fn void the_pass_is_charged_to_its_own_phase() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		// Keep the ordinary scene work present in both measurements so the delta
		// isolates enabling the shadow pass rather than ending scene reuse.
		renderer.scene_cache_disabled = true;
		defer renderer.scene_cache_disabled = false;
		three::RunResult built = run.run(SCENE);
		defer built.free();
		test::@check(built.ok, "the scene built: %s", built.error);

		// Twice, so the reading is not the first frame on this slot and both
		// slots have a full run of marks behind them.
		renderer.render_offscreen()!!;
		renderer.render_offscreen()!!;
		three::FrameTiming off = renderer.timing();

		three::RunResult on = run.run(`three.light.shadow = true`);
		defer on.free();
		test::@check(on.ok, "the pass turned on: %s", on.error);

		renderer.render_offscreen()!!;
		for (uint at = 0; at < renderer.pass.shadow_view_set.count; at++)
		{
			renderer.pass.shadow_view_set.views[at].live_valid = false;
			renderer.pass.shadow_view_set.views[at].dynamic_valid = false;
		}
		renderer.render_offscreen()!!;
		three::FrameTiming lit = renderer.timing();

		test::@check(
			off.shadow < 0.01,
			"an unshadowed frame spent %f ms in the shadow pass, of %f", off.shadow, off.total
		);
		test::@check(
			lit.shadow > 0.01,
			"a shadowed frame spent %f ms in the shadow pass, of %f (timestamps=%s)",
			lit.shadow, lit.total, renderer.gpu.limits.timestamps
		);

		double frame_grew = lit.total - off.total;
		double phase_grew = lit.shadow - off.shadow;
		test::@check(
			phase_grew > frame_grew * 0.5,
			"the pass cost %f ms in shadowMs while the frame grew by %f ms",
			phase_grew, frame_grew
		);
	};
}


<*
 A focus that hangs off the scene's edge still gets the whole scene's shadows.

 The headset's case: the rig — the camera's target — stands on the floor beside
 the table the player looks at, so `prepare_shadow_manager` clamps the sphere's
 centre to the near edge of the scene, and the sphere is far bigger than the
 table map. The fit used to cap the square at the scene's size but centre it on
 that edge point, and the far half of the map fell outside it: trees in plain
 view with no shadow, changing as the map moved.

 So every corner of the scene must land inside the map, for the sphere and for
 the box shape of the focus, held or not.
*>
fn void a_focus_off_the_scenes_edge_still_covers_the_scene() @test
{
	float[4] light = { 0.35, 0.80, 0.45, 0 };
	// A 1:29 map on a table 2 m from the tracking origin.
	collision::Aabb3 bounds = { .min = { 1.0, 0.7, 1.5 }, .max = { 3.2, 0.95, 3.7 } };
	Vec3 rig = { 0, 0, 0 };
	Vec3 centre = math::min(math::max(rig, bounds.min), bounds.max);
	float radius = 5.7;
	collision::Aabb3 focus = { .min = centre - (Vec3){ radius, radius, radius }, .max = centre + (Vec3){ radius, radius, radius } };

	foreach (sphere : (bool[]){ true, false })
	{
		foreach (stable : (bool[]){ false, true })
		{
			three::ShadowMap shadows;
			shadows.defaults();
			shadows.size = 1024;
			shadows.fit(light, bounds, focus, stable: stable, focus_radius: sphere ? radius : 0);
			for (uint corner = 0; corner < 8; corner++)
			{
				Vec3 point = {
					(corner & 1) != 0 ? bounds.max.x : bounds.min.x,
					(corner & 2) != 0 ? bounds.max.y : bounds.min.y,
					(corner & 4) != 0 ? bounds.max.z : bounds.min.z,
				};
				float[4] clip = project(shadows.light_view_projection, point);
				test::@check(
					clip[0] >= -1.0001f && clip[0] <= 1.0001f && clip[1] >= -1.0001f && clip[1] <= 1.0001f,
					"sphere %s, stable %s: scene corner %d is at x %f y %f, outside the map",
					sphere, stable, corner, clip[0], clip[1]
				);
			}
		}
	}
}

<*
 A focus box narrows the fit onto it, and the depth range still reaches the
 casters outside it.

 **§18.1, asserted as the two halves it has to get right at once.** Spending the
 texels on what the camera can see is easy; spending them there *without losing
 the casters standing outside the picture* is the part that is one mistake away,
 and the mistake is symmetrical — a fit that narrows the depth range along with
 the extent produces a map that is sharp and missing exactly the shadows that
 come from off-screen.

 - The focus corners land inside the clip box, as `the_fit_holds_the_whole_scene`
   requires of the scene corners. That is the fit still being a fit.
 - **A point in the scene but far outside the focus is outside x or y**, which is
   what says the texels moved. Without it, "narrowed" is satisfied by not
   narrowing.
 - **Every corner of the whole scene is still inside the depth range**, which is
   the half that keeps off-screen casters. In light space a caster and the ground
   it shadows share x and y and differ only in z, so this is exactly the property
   that makes culling against the light's box safe.
*>
fn void a_focus_box_narrows_the_fit_without_losing_the_depth() @test
{
	float[4] light = { 0.35, 0.80, 0.45, 0 };
	collision::Aabb3 bounds = { .min = { -100, -2, -100 }, .max = { 100, 20, 100 } };
	collision::Aabb3 focus  = { .min = { -10, -2, -10 },   .max = { 10, 8, 10 } };

	three::ShadowMap wide;
	wide.defaults();
	wide.size = 1024;
	wide.fit(light, bounds);

	three::ShadowMap near;
	near.defaults();
	near.size = 1024;
	near.fit(light, bounds, focus);

	test::@check(
		near.normal_offset < wide.normal_offset * 0.5f,
		"the focused fit has offset %f against the wide fit's %f — a texel did not get smaller",
		near.normal_offset, wide.normal_offset
	);

	for (uint corner = 0; corner < 8; corner++)
	{
		Vec3 inside = {
			(corner & 1) != 0 ? focus.max.x : focus.min.x,
			(corner & 2) != 0 ? focus.max.y : focus.min.y,
			(corner & 4) != 0 ? focus.max.z : focus.min.z,
		};
		float[4] clip = project(near.light_view_projection, inside);
		test::@check(
			clip[0] >= -1.0001f && clip[0] <= 1.0001f && clip[1] >= -1.0001f && clip[1] <= 1.0001f,
			"focus corner %d is at x %f y %f, outside the map it was fitted to", corner, clip[0], clip[1]
		);
	}

	// Far outside the focus and well inside the scene: the texels are elsewhere
	// now, which is the whole point of the item.
	float[4] away = project(near.light_view_projection, { 90, 0, 90 });
	test::@check(
		away[0] < -1.0f || away[0] > 1.0f || away[1] < -1.0f || away[1] > 1.0f,
		"a corner of the level is still on the map at x %f y %f, so nothing was narrowed",
		away[0], away[1]
	);

	// **The depth half.** Every corner of the scene, focused or not, is inside
	// [0, 1] — a caster over there is between the light and the ground here.
	for (uint corner = 0; corner < 8; corner++)
	{
		Vec3 point = {
			(corner & 1) != 0 ? bounds.max.x : bounds.min.x,
			(corner & 2) != 0 ? bounds.max.y : bounds.min.y,
			(corner & 4) != 0 ? bounds.max.z : bounds.min.z,
		};
		float[4] clip = project(near.light_view_projection, point);
		test::@check(
			clip[2] >= -0.0001f && clip[2] <= 1.0001f,
			"scene corner %d is at depth %f, so a caster outside the focus would be clipped",
			corner, clip[2]
		);
	};
}

<*
 The fit does not move for a camera that moved less than a texel, and does move
 for one that moved more.

 **This is the failure §18.1 was warned about**, and it is the reason the item is
 not a change of argument: a box that tracks the camera slides its texel grid
 under stationary geometry, and every shadow edge crawls. It is invisible in a
 screenshot and unmistakable in motion, which is precisely the kind of defect a
 test has to carry rather than an eye.

 So the property is asserted at the matrix, where it is exact: two fits whose
 focus boxes differ by a twentieth of a texel must produce **byte-identical**
 matrices. Only snapping can do that. A fit that merely re-bounds the focus
 produces two matrices that differ in the eighth decimal place — which is a
 shimmer, and which no tolerance-based check would call a failure.

 The second half is the one that stops the first from being satisfied by a fit
 that ignores the camera altogether: move by ten texels and the matrix must
 change.

 **Proved by injection.** The two `math::floor` calls dropped from `fit`: "a
 sub-texel move changed the fit". The whole-scene test and the focus test above
 both stayed green, which is the argument for this being its own check.
*>
fn void the_fit_snaps_to_whole_texels() @test
{
	float[4] light = { 0.35, 0.80, 0.45, 0 };
	collision::Aabb3 bounds = { .min = { -100, -2, -100 }, .max = { 100, 20, 100 } };
	collision::Aabb3 focus  = { .min = { -10, -2, -10 },   .max = { 10, 8, 10 } };

	three::ShadowMap first;
	first.defaults();
	first.size = 1024;
	first.fit(light, bounds, focus);

	// The world size of one texel, recovered from what the fit derived: the
	// offset is `per_texel * SHADOW_NORMAL_OFFSET_TEXELS`, so this is the one
	// number the test and the implementation cannot disagree about.
	float texel = first.normal_offset / (float)three::SHADOW_NORMAL_OFFSET_TEXELS;
	test::@check(texel > 0.0f, "the fit produced a texel size of %f", texel);

	float nudge = texel * 0.05f;
	collision::Aabb3 crept = { .min = focus.min + (Vec3) { nudge, 0, nudge }, .max = focus.max + (Vec3) { nudge, 0, nudge } };

	three::ShadowMap second;
	second.defaults();
	second.size = 1024;
	second.fit(light, bounds, crept);

	Matrix4f a = first.light_view_projection;
	Matrix4f b = second.light_view_projection;
	bool same = true;
	for (uint i = 0; i < 16; i++)
	{
		if (a.m[i] != b.m[i]) same = false;
	}
	test::@check(same, "a sub-texel move changed the fit");

	float stride = texel * 10.0f;
	collision::Aabb3 walked = { .min = focus.min + (Vec3) { stride, 0, stride }, .max = focus.max + (Vec3) { stride, 0, stride } };

	three::ShadowMap third;
	third.defaults();
	third.size = 1024;
	third.fit(light, bounds, walked);

	bool moved = false;
	for (uint i = 0; i < 16; i++)
	{
		if (a.m[i] != third.light_view_projection.m[i]) moved = true;
	}
	test::@check(moved, "a ten-texel move did not change the fit at all");
}

// ============================================================================
// The cached half — plan.md §19.3
// ============================================================================

// `SCENE` with a handle on the scene left behind, because these checks run
// several scripts against one context and the second one needs to reach what the
// first built. Everything else about it is `SCENE` exactly, so the pictures here
// are comparable with the ones above.
const String KEPT_SCENE = `
	const scene = new three.Scene();
	globalThis.stage = scene;
	const ground = new three.Mesh(new three.PlaneGeometry(12, 12), new three.MeshLambertMaterial());
	ground.rotation.x = -Math.PI / 2;
	scene.add(ground);
	const box = new three.Mesh(new three.BoxGeometry(2, 2, 2), new three.MeshLambertMaterial());
	box.position.set(0, 2.4, 0);
	scene.add(box);
	three.light.set([0.12, 1.0, 0.12], 0.2);
	three.camera.frameAll();
	three.camera.orbit(0.0, 1.0, three.camera.distance * 0.85);
	three.light.shadow = true;
	three.render();
`;

<*
 A village that is not moving is rasterised into the shadow map once.

 **The claim §19.3 is built on, asserted as a count rather than as a duration.**
 The plan measured depth-only geometry at 119 ns an instance and pointed out that
 the shadow pass was producing an image identical to the previous frame's, every
 frame, for a scene where the sun does not move and the buildings do not. So the
 check is on the draws: the first frame after `static` is set rasterises the
 casters into the cached image, and every frame after it rasterises **nothing at
 all** — no clear, no copy, no draws — because the map from the first frame is
 still the right map.

 `shadowDraws` reading zero is the other half and is not a formality: it is what
 says the movers' pass was skipped entirely rather than run over an empty list.
 A frame in `SHADOW_PLAN_STATIC` samples the cached image itself, so there is no
 pass to record.

 **And the picture is unchanged, byte for byte.** That is the assertion that
 makes the rest of it mean anything — a cache that produced a slightly different
 frame would be a cache that is wrong, however few draws it cost. It holds here
 because this camera can see the whole scene, so the fitted square is capped at
 the scene's own extent and `SHADOW_FIT_SLACK` has nothing to add to it; a scene
 with `shadow.distance` set would be fitted a little wider and would not be
 comparable this way. `the_stable_fit_holds_while_the_focus_does` is where that
 half is checked instead.
*>
fn void a_static_village_is_rasterised_once() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult moving = run.run(KEPT_SCENE +++ `
			const s = three.stats();
			return [s.drawCalls, s.shadowDraws, s.shadowStaticDraws].join(',');
		`);
		defer moving.free();
		test::@check(moving.ok, "the scene built: %s", moving.error);
		test::@check(moving.value == `"2,2,0"`, "two casters, drawn every frame, nothing cached: %s", moving.value);

		image::Image uncached = renderer.capture()!!;
		defer uncached.free();

		three::RunResult first = run.run(`
			stage.traverse(o => { o.static = true; });
			three.render();
			const s = three.stats();
			return [s.drawCalls, s.shadowDraws, s.shadowStaticDraws].join(',');
		`);
		defer first.free();
		test::@check(first.ok, "the scene went static: %s", first.error);
		test::@check(
			first.value == `"2,0,2"`,
			"the frame that marks them static draws them into the cached image and nowhere else: %s",
			first.value
		);

		three::RunResult second = run.run(`
			three.render();
			const s = three.stats();
			return [s.drawCalls, s.shadowDraws, s.shadowStaticDraws].join(',');
		`);
		defer second.free();
		test::@check(
			second.value == `"2,0,0"`,
			"and the next frame rasterises nothing into it at all: %s", second.value
		);

		image::Image cached = renderer.capture()!!;
		defer cached.free();
		test::@check(
			differing_bytes(&uncached, &cached) == 0,
			"the cached map draws the same frame, %d bytes differ",
			differing_bytes(&uncached, &cached)
		);

		// The cached image is the live one's extent by construction, so a resize
		// takes both and what the old one held is a picture at a resolution nothing
		// will ask for again. Worth a line here rather than a test of its own: the
		// failure is a copy between two images of different sizes, which is the one
		// mistake in this feature the validation layer *would* catch, and it would
		// catch it in whichever scene resized first.
		three::RunResult resized = run.run(`
			three.light.shadow.size = 512;
			three.render();
			const s = three.stats();
			return [s.shadowDraws, s.shadowStaticDraws].join(',');
		`);
		defer resized.free();
		test::@check(resized.ok, "the map resized: %s", resized.error);
		test::@check(
			resized.value == `"0,2"`,
			"a resize threw the cached image away and drew it again: %s", resized.value
		);
	};
}

<*
 A mover is drawn over the cached map once, and it does not split the bucket it is in.

 **Two claims, and the second is the promise the flag comes with.** The two boxes
 share one geometry and one material, so they are one bucket; one of them is
 static and one is not. `drawCalls` staying at 2 is what says the flag orders
 copies *inside* a bucket rather than keying one — `Bucket.static_first` is the
 layout that makes that possible, and the alternative design, where `static` joins
 the bucket key, would report 3 here and be the exact trade the whole renderer
 exists to refuse.

 The first claim is the arithmetic of the split pass: the cached rebuild covers
 both buckets, because both hold something static, and the movers' pass covers
 one, because only the box bucket holds anything that moves. On the frame after,
 the complete live tile is unchanged and no shadow draw is left.

 **The picture is unchanged again**, which for this plan is the harder version of
 the same claim: the copy, the load and the movers drawn over the top have to
 produce the depths a single clearing pass would have.
*>
fn void a_mover_is_drawn_over_the_cached_map() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const scene = new three.Scene();
			const ground = new three.Mesh(new three.PlaneGeometry(12, 12), new three.MeshLambertMaterial());
			ground.rotation.x = -Math.PI / 2;
			scene.add(ground);
			globalThis.ground = ground;
			const shape = new three.BoxGeometry(2, 2, 2);
			const stone = new three.MeshLambertMaterial();
			globalThis.wall = new three.Mesh(shape, stone);
			wall.position.set(-2.5, 2.4, 0);
			scene.add(wall);
			globalThis.cart = new three.Mesh(shape, stone);
			cart.position.set(2.5, 2.4, 0);
			scene.add(cart);
			three.light.set([0.12, 1.0, 0.12], 0.2);
			three.camera.frameAll();
			three.camera.orbit(0.0, 1.0, three.camera.distance * 0.85);
			three.light.shadow = true;
			three.render();
			const s = three.stats();
			return [s.drawCalls, s.shadowDraws, s.shadowStaticDraws].join(',');
		`);
		defer built.free();
		test::@check(built.ok, "the scene built: %s", built.error);
		test::@check(built.value == `"2,2,0"`, "one bucket for the two boxes, no cache yet: %s", built.value);

		image::Image uncached = renderer.capture()!!;
		defer uncached.free();

		three::RunResult split = run.run(`
			ground.static = true;
			wall.static = true;
			three.render();
			const s = three.stats();
			return [s.drawCalls, s.shadowDraws, s.shadowStaticDraws].join(',');
		`);
		defer split.free();
		test::@check(split.ok, "the scenery went static: %s", split.error);
		test::@check(
			split.value == `"2,1,2"`,
			"two buckets rebuilt into the cache, one bucket of movers over it, and still two draws: %s",
			split.value
		);

		three::RunResult held = run.run(`
			three.render();
			const s = three.stats();
			return [s.drawCalls, s.shadowDraws, s.shadowStaticDraws].join(',');
		`);
		defer held.free();
		test::@check(
			held.value == `"2,0,0"`,
			"and the unchanged cart reuses its complete live tile: %s", held.value
		);

		image::Image cached = renderer.capture()!!;
		defer cached.free();
		test::@check(
			differing_bytes(&uncached, &cached) == 0,
			"the copy and the mover on top draw the same frame, %d bytes differ",
			differing_bytes(&uncached, &cached)
		);
	};
}

<*
 Moving something marked static rebuilds the map rather than leaving its shadow
 behind.

 **The failure this feature is one mistake away from.** A cached map whose
 invalidation missed a case does not crash and does not look broken — it leaves a
 building's shadow lying on the ground after the building has gone, which reads
 as a lighting bug and is very hard to attribute. So the setter path is checked
 directly: move a static caster and the rebuild has to happen on that frame, and
 the picture has to change.

 The second half is what rules out "it rebuilt an identical map": the ground under
 where the box *was* has to come back up, which only happens if the old silhouette
 was thrown away rather than kept.
*>
fn void moving_a_static_caster_rebuilds_the_map() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(KEPT_SCENE +++ `
			stage.traverse(o => { o.static = true; });
			three.render();
			three.render();
			return three.stats().shadowStaticDraws;
		`);
		defer built.free();
		test::@check(built.ok, "the scene built: %s", built.error);
		test::@check(built.value == "0", "the map settled first: %s", built.value);

		image::Image before = renderer.capture()!!;
		defer before.free();

		three::RunResult moved = run.run(`
			stage.children[1].position.x = 3.5;
			three.render();
			return three.stats().shadowStaticDraws;
		`);
		defer moved.free();
		test::@check(moved.ok, "the box moved: %s", moved.error);
		test::@check(
			moved.value == "2",
			"moving a static caster rebuilt the cached map: %s", moved.value
		);

		image::Image after = renderer.capture()!!;
		defer after.free();
		test::@check(
			differing_bytes(&before, &after) > 0,
			"and the shadow moved with it"
		);
	};
}

<*
 A skinned mesh refuses to be static, and says so.

 A character's silhouette is `Node.pose` rather than its transform — an animation
 rewrites the offset into the palette and moves nothing the setters can see — so
 "it does not move" is not a thing that can be true of one. The refusal is a
 returned answer rather than a thrown error, because asking is reasonable: a
 script marking a whole subtree static should not have to know which of its nodes
 the file rigged.
*>
fn void a_skinned_mesh_refuses_to_be_static() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult result = run.run(`
			const scene = new three.Scene();
			const ground = new three.Mesh(new three.PlaneGeometry(12, 12), new three.MeshLambertMaterial());
			ground.rotation.x = -Math.PI / 2;
			scene.add(ground);
			const asset = await three.load('test/fixtures/skinned.glb');
			const character = asset.instantiate();
			scene.add(character);
			ground.static = true;
			const rigged = [];
			character.traverse(o => { o.static = true; if (o.geometry) rigged.push(o.static); });
			three.light.shadow = true;
			three.render();
			const s = three.stats();
			// The file holds a rigged mesh and an unrigged prop hanging off a
			// joint, so "everything under the character refused" would be the
			// wrong claim. What has to be true is that the refusals are exactly
			// the skinned draws — the prop does not move by itself and is
			// allowed to cache.
			return [
				ground.static,
				s.skinnedDraws > 0,
				rigged.filter(v => !v).length === s.skinnedDraws,
			].join(',');
		`);
		defer result.free();
		test::@check(result.ok, "the script ran: %s", result.error);
		test::@check(
			result.value == `"true,true,true"`,
			"the ground took it and every skinned mesh refused: %s", result.value
		);

	};
}

<*
 The stable fit holds still while the focus stays inside it, and lets go when it
 does not.

 **Device-free, because the question is arithmetic.** §18.1 made the light's box
 follow the camera, which is what makes a village's shadows sharp; §19.3 caches
 the map, which only pays if the box holds still. `ShadowMap.fit`'s `stable` is
 the reconciliation and this is what it promises: a small camera move produces
 the *same matrix*, not a similar one, because a stored depth image is only
 depths in a particular projection and "nearly the same fit" is not something it
 can be sampled through.

 Three cases, and the third is the one that makes the first two mean something:
 without `stable`, the same small move refits — so this is a check on the flag
 rather than on the fit happening to be insensitive to a nudge.
*>
fn void the_stable_fit_holds_while_the_focus_does() @test
{
	collision::Aabb3 bounds = { .min = { -60, 0, -60 }, .max = { 60, 12, 60 } };
	float[4] light = { 0.3f, 1.0f, 0.2f, 0.0f };

	three::ShadowMap map;
	map.defaults();
	map.size = 1024;

	collision::Aabb3 focus = { .min = { -10, 0, -10 }, .max = { 10, 8, 10 } };
	map.fit(light, bounds, focus, stable: true);
	Matrix4f first = map.light_view_projection;

	// A step the size of a few texels. Enough to move the snapped origin, and far
	// inside the slack the stable fit left around the focus.
	collision::Aabb3 nudged = { .min = { -9.4f, 0, -9.4f }, .max = { 10.6f, 8, 10.6f } };
	map.fit(light, bounds, nudged, stable: true);
	test::@check(
		same_fit(first, map.light_view_projection),
		"a small camera move kept the fit it already had"
	);

	// Far enough that the focus leaves the square, which is the exact condition
	// for the cached map no longer covering what has to be covered.
	collision::Aabb3 walked = { .min = { 20, 0, 20 }, .max = { 40, 8, 40 } };
	map.fit(light, bounds, walked, stable: true);
	test::@check(
		!same_fit(first, map.light_view_projection),
		"and let go once the focus left it"
	);

	three::ShadowMap tracking;
	tracking.defaults();
	tracking.size = 1024;
	tracking.fit(light, bounds, focus);
	Matrix4f tracked = tracking.light_view_projection;
	tracking.fit(light, bounds, nudged);
	test::@check(
		!same_fit(tracked, tracking.light_view_projection),
		"while the tracking fit — every scene with nothing cached — refits on the same nudge"
	);
}

fn bool same_fit(Matrix4f a, Matrix4f b)
{
	for (usz i = 0; i < 16; i++)
	{
		if (a.m[i] != b.m[i]) return false;
	}
	return true;
}

<*
 A static caster under a group that moves is a static caster that moved.

 **The invalidation hole that is easiest to leave open**, and the reason
 `Scene.static_revision` is bumped by the world-matrix walk rather than by the
 setters. The setter here is handed the *group*, which is not static and never
 was; the wall underneath it is, and its world matrix changes all the same. A
 version of this that only asked the node it was given would leave the wall's
 shadow behind while the wall walked away, with nothing anywhere saying so.

 Checked twice over: the rebuild has to happen on the frame the group moves, and
 the frame has to change. The second half is what rules out a rebuild that
 produced the same map.

 **Proved by injection.** `if (node.static_caster) self.static_revision++;`
 deleted from `Scene.update_branch`, which leaves only the setters bumping it:
 "moving the group rebuilt the map its static child is in: 0". Every other check
 in this file stays green, the wall is drawn in its new place, and its shadow
 stays where the wall used to be.
*>

fn void moving_a_group_rebuilds_its_static_children() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const scene = new three.Scene();
			const ground = new three.Mesh(new three.PlaneGeometry(12, 12), new three.MeshLambertMaterial());
			ground.rotation.x = -Math.PI / 2;
			ground.static = true;
			scene.add(ground);
			globalThis.yard = new three.Group();
			scene.add(yard);
			const wall = new three.Mesh(new three.BoxGeometry(2, 2, 2), new three.MeshLambertMaterial());
			wall.position.set(0, 2.4, 0);
			wall.static = true;
			yard.add(wall);
			three.light.set([0.12, 1.0, 0.12], 0.2);
			three.camera.frameAll();
			three.camera.orbit(0.0, 1.0, three.camera.distance * 0.85);
			three.light.shadow = true;
			three.render();
			three.render();
			return three.stats().shadowStaticDraws;
		`);
		defer built.free();
		test::@check(built.ok, "the scene built: %s", built.error);
		test::@check(built.value == "0", "the map settled first: %s", built.value);

		image::Image before = renderer.capture()!!;
		defer before.free();

		three::RunResult moved = run.run(`
			yard.position.x = 3.5;
			three.render();
			return three.stats().shadowStaticDraws;
		`);
		defer moved.free();
		test::@check(moved.ok, "the group moved: %s", moved.error);
		test::@check(
			moved.value == "2",
			"moving the group rebuilt the map its static child is in: %s", moved.value
		);

		image::Image after = renderer.capture()!!;
		defer after.free();
		test::@check(differing_bytes(&before, &after) > 0, "and the wall's shadow went with it");
	};
}

// §20.2: `distance` of zero used to mean the camera's far plane, which for the
// default camera is 1000 units and is not a number about the scene at all. It
// now means "derive one from where the camera is standing".
//
// The check is the shape of the answer rather than the constant: an explicit
// distance is returned untouched, and a derived one scales with the orbit
// distance and is far smaller than a default far plane.
fn void an_unset_shadow_distance_is_derived_from_the_camera() @test
{
	three::ShadowMap shadows;
	shadows.defaults();

	test::@check(shadows.distance == 0.0f, "nothing set it");

	float near_camera = shadows.reach(10.0f);
	float far_camera  = shadows.reach(40.0f);

	test::@check(near_camera > 0.0f, "a derived reach is a reach, got %s", near_camera);
	test::@check(far_camera > near_camera, "and follows the camera out");
	test::@check(near_camera * 3.99f < far_camera + 0.01f, "proportionally, %s vs %s", near_camera, far_camera);
	// The point of the change: a camera 10 units off its target does not ask for
	// a fit around a thousand units of world.
	test::@check(near_camera < 200.0f, "and is not the default far plane, %s", near_camera);

	// What a script sets is what it gets, whatever the camera is doing. This is
	// the half that keeps `distance` a knob rather than a hint.
	shadows.distance = 70.0f;
	test::@check(shadows.reach(10.0f) == 70.0f);
	test::@check(shadows.reach(400.0f) == 70.0f);
}

// `three.light.shadow.fit`, which is the numeric half of §20.2 — the half a
// headless run can assert on. Read back from the same nine numbers `fit` wrote.
fn void the_fit_reports_itself_in_world_units() @test
{
	collision::Aabb3 bounds = { .min = { -20, -2, -20 }, .max = { 20, 8, 20 } };

	three::ShadowMap shadows;
	shadows.defaults();
	shadows.size = 1024;

	// Nothing fitted yet: the honest answer is a zeroed report, and `live` false
	// is a frame with no shadows in it that needs no further explanation.
	three::ShadowFit before = shadows.report();
	test::@check(!before.live, "nothing has run yet");
	test::@check(before.extent == 0.0f, "and nothing has been fitted");

	shadows.fit({ 0.4, 0.9, 0.2, 0 }, bounds);
	shadows.live = true;

	three::ShadowFit after = shadows.report();
	test::@check(after.live);
	test::@check(after.extent > 0.0f, "the square has a width, %s", after.extent);
	// The whole scene is inside the box, so the square is at least as wide as the
	// scene's own diagonal is in one axis and no wider than its full diagonal.
	test::@check(after.extent >= 40.0f, "wide enough for a 40-unit scene, %s", after.extent);
	test::@check(after.far > after.near, "and a depth range, %s to %s", after.near, after.far);
	// The number that decides whether an edge reads as a shadow or a staircase.
	test::@check(
		math::abs(after.texel - after.extent / 1024.0f) < 1e-5f,
		"texel is extent over size, %s", after.texel
	);

	// The centre is the fitted box brought back to world space. The scene is
	// centred on the origin and the fit is centred on the scene, so it lands
	// there — an inverse written the wrong way round would put it metres off,
	// or under the light instead of under the scene.
	test::@check(math::abs(after.centre.x) < 4.0f, "centred in x, %s", after.centre.x);
	test::@check(math::abs(after.centre.z) < 4.0f, "centred in z, %s", after.centre.z);
	test::@check(math::abs(after.centre.y - 3.0f) < 6.0f, "and in y, %s", after.centre.y);
}

// ============================================================================
// The focus, and the camera motion that used to cost a rebuild — plan.md §19.5
// ============================================================================

// The eight corners of what a camera can see out to `reach`, built the way
// `look_at` builds its basis. Here rather than in `scene/camera.c3` because it is
// what the sphere is *checked against*: a containment test wants the shape the
// sphere claims to hold, stated independently of the code that answers.
fn Vec3[8] frustum_corners(three::Camera camera, float aspect, float reach)
{
	Vec3 back    =  camera.orbit_dir();
	Vec3 forward = -back;
	Vec3 right   =  forward.cross(camera.up()).normalize();
	Vec3 up      =  right.cross(forward);

	float near = camera.near_plane;
	float far  = camera.far_plane;
	if (reach > 0.0f && reach < far) far = reach;

	float tan_half = math::tan(math::deg_to_rad(camera.fov) * 0.5f);
	Vec3 eye       = camera.eye();

	Vec3[8] corners;
	uint at         = 0;
	float[2] depths = { near, far };
	float[2] signs  = { -1.0f, 1.0f };
	foreach (d : depths)
	{
		float h     = d * tan_half;
		float w     = h * aspect;
		Vec3 centre = eye + forward * d;
		foreach (sx : signs)
		{
			foreach (sy : signs)
			{
				corners[at++] = centre + right * (w * sx) + up * (h * sy);
			}
		}
	}
	return corners;
}

// What `MeshPass.prepare` derives, in the three lines a test can reproduce
// without a device: the camera's focus sphere, held inside the level.
fn void fit_to_camera(
	three::ShadowMap* map,
	float[4] light,
	collision::Aabb3 bounds,
	three::Camera camera,
	float aspect,
	float reach
)
{
	three::ViewSphere seen = camera.view_sphere(aspect, reach);
	Vec3 middle            = math::min(math::max(seen.center, bounds.min), bounds.max);
	Vec3 out               = { seen.radius, seen.radius, seen.radius };
	collision::Aabb3 focus = { .min = middle - out, .max = middle + out };
	map.fit(light, bounds, focus, stable: true, focus_radius: seen.radius);
}

// The focus as it was before the sphere: an axis-aligned box re-bounded around
// the frustum's corners, and the shape whose *extent* a yaw changes. Kept here
// because the check below is a comparison — "fewer rebuilds" is not a claim a
// test can make against nothing.
fn collision::Aabb3 frustum_box(three::Camera camera, float aspect, float reach)
{
	collision::Aabb3 box = collision::NEW_AABB3;
	Vec3[8] corners      = frustum_corners(camera, aspect, reach);
	foreach (corner : corners)
	{
		box.min = math::min(box.min, corner);
		box.max = math::max(box.max, corner);
	}
	return box;
}

<*
 The focus sphere is the same size whichever way the camera points, and holds
 every corner of the frustum it was built for.

 **Both halves, because either alone is satisfiable by a wrong answer.** A radius
 that never changes is trivially available by returning a constant, and a sphere
 that holds every corner is trivially available by returning something enormous.
 What the fit needs is a shape that does both, and `plan.md` §19.5 is what happens
 when the first is not true: the box this replaced grows as it yaws, the fit moves
 with it, and the cached shadow map is rebuilt by a camera that only turned.

 Bitwise equality on the radius rather than a tolerance, for `same_matrix`'s
 reason: it is computed from the field of view, the aspect, the two depths and
 the orbit distance, and a turn touches none of them, so the same inputs must
 produce the same float.

 The third check is the box, measured beside it. Without it "the radius does not
 change" is a fact about a number nobody was varying.
*>
fn void the_focus_sphere_cannot_be_resized_by_turning() @test
{
	three::Camera camera = three::default_camera();
	camera.target = { 4, 1, -2 };
	camera.distance = 15.5f;
	camera.near_plane = 0.1f;

	float aspect = 16.0f / 9.0f;
	float reach  = 24.0f;

	camera.yaw = 0;
	camera.pitch = 0;
	float first = camera.view_sphere(aspect, reach).radius;

	float widest = 0;
	float narrowest = 1e9f;

	float[*] yaws    = { 0, 37, 90, 143, 180, 251, 299, 355 };
	float[*] pitches = { -80, -31, 0, 12, 45, 80 };
	foreach (yaw : yaws)
	{
		foreach (pitch : pitches)
		{
			camera.yaw = yaw;
			camera.pitch = pitch;

			three::ViewSphere seen = camera.view_sphere(aspect, reach);
			test::@check(
				seen.radius == first,
				"at yaw %f pitch %f the focus radius is %f against %f — a turn resized it",
				yaw, pitch, seen.radius, first
			);

			Vec3[8] corners = frustum_corners(camera, aspect, reach);
			foreach (i, corner : corners)
			{
				float away = (corner - seen.center).length();
				test::@check(
					away <= seen.radius * 1.0001f,
					"at yaw %f pitch %f corner %d is %f from the centre of a %f sphere",
					yaw, pitch, i, away, seen.radius
				);
			}

			collision::Aabb3 box = frustum_box(camera, aspect, reach);
			float diagonal       = (box.max - box.min).length();
			if (diagonal > widest) widest = diagonal;
			if (diagonal < narrowest) narrowest = diagonal;
		}
	}

	// The number `fit` used to take its extent from, over the same angles. It is
	// the *cause* of §19.5 and it is a fact about the shape rather than about this
	// scene: an axis-aligned box around an oriented frustum is a different size
	// looking down an axis and looking down a diagonal.
	test::@check(
		widest > narrowest * 1.02f,
		"the box focus this replaced was %f to %f across the same turn — if it does not "
			"move, the check above is asserting nothing",
		narrowest, widest
	);
}

<*
 A dragged turntable keeps the fit a box focus would have thrown away.

 **The bug in `plan.md` §19.5, as the two numbers that are its whole content.**
 The report was a lag spike while dragging the view and none while walking, and
 the cause was that the fit's extent was read off an axis-aligned box around an
 oriented frustum: that box grows as it yaws, so the extent grew, so
 `ShadowMap.static_current` compared two different matrices and every static
 caster in the scene was rasterised again.

 A full turn at the measured boom, in the 60 steps a drag arrives in. Both focus
 shapes go through the *same* `fit` with the same slack — the only difference is
 the shape — so this is a check on the shape and not on the hysteresis.

 Zero and not "fewer", because the sphere is centred on the camera's *target*: a
 turn moves the eye around it and moves the target not at all, so every input the
 fit has is the same float sixty times over. The hysteresis is still what absorbs
 a target that is *walking*, which is what `the_stable_fit_holds_while_the_focus_does`
 checks.
*>
fn void a_dragged_turntable_keeps_the_fit_a_box_would_have_lost() @test
{
	collision::Aabb3 bounds = { .min = { -112, -1, -112 }, .max = { 112, 14, 112 } };
	float[4] light = { 0.3f, 1.0f, 0.2f, 0.0f };
	float aspect   = 16.0f / 9.0f;
	float reach    = 24.0f;

	three::Camera camera = three::default_camera();
	camera.distance = 15.5f;
	camera.pitch = 30.0f;
	camera.near_plane = 0.1f;

	three::ShadowMap round;
	round.defaults();
	round.size = 2048;

	three::ShadowMap boxed;
	boxed.defaults();
	boxed.size = 2048;

	uint round_rebuilds = 0;
	uint boxed_rebuilds = 0;
	Matrix4f round_was;
	Matrix4f boxed_was;
	for (uint step = 0; step < 60; step++)
	{
		camera.yaw = (float)step * 6.0f;

		fit_to_camera(&round, light, bounds, camera, aspect, reach);
		boxed.fit(light, bounds, frustum_box(camera, aspect, reach), stable: true);

		if (step > 0 && !same_fit(round_was, round.light_view_projection)) round_rebuilds++;
		if (step > 0 && !same_fit(boxed_was, boxed.light_view_projection)) boxed_rebuilds++;
		round_was = round.light_view_projection;
		boxed_was = boxed.light_view_projection;
	}

	test::@check(
		round_rebuilds == 0,
		"a full turn cost %d rebuilds — the sphere is centred on the target precisely so it costs none",
		round_rebuilds
	);
	test::@check(
		boxed_rebuilds > 0,
		"the box focus refitted %d times, so the check above is against nothing",
		boxed_rebuilds
	);
}

<*
 A scene-fitted map is not in the camera's key at all.

 `ShadowSettings.follow` set false is the answer to the cost the check above
 halves rather than removes: a camera that keeps moving in a level bigger than
 its own view must eventually refit, and a scene that would rather pay texels
 than a rebuild says so. `MeshPass.prepare` spells that as "pass no focus", and
 what `fit` does with no focus is fit the scene — so the fit is a function of the
 light and of `Scene.bounds` and of nothing else.

 The camera is moved further here than any drag would: a different orbit, a
 different target and a different distance, which between them change every input
 the following fit has.
*>
fn void a_scene_fitted_map_is_not_in_the_cameras_key() @test
{
	collision::Aabb3 bounds = { .min = { -112, -1, -112 }, .max = { 112, 14, 112 } };
	float[4] light = { 0.3f, 1.0f, 0.2f, 0.0f };

	three::ShadowMap map;
	map.defaults();
	map.size = 2048;
	map.fit(light, bounds, stable: true);
	Matrix4f first = map.light_view_projection;

	map.fit(light, bounds, stable: true);
	test::@check(same_fit(first, map.light_view_projection), "the same scene fitted differently twice");

	// And the light is still what moves it, which is the other half of the
	// promise: a scene-fitted map is not a map that never rebuilds.
	map.fit({ -0.5f, 0.8f, 0.1f, 0.0f }, bounds, stable: true);
	test::@check(
		!same_fit(first, map.light_view_projection),
		"the sun turned and the fit did not follow it"
	);
}

// A level big enough that the fit is a window onto it rather than the whole of
// it, with something static in every direction. `ORBIT_SCENE` and not `SCENE`
// because the question is what a *drag across a large scene* costs, and a 12-unit
// ground is fitted whole whichever way the camera points.
const String ORBIT_SCENE = `
	const scene = new three.Scene();
	globalThis.stage = scene;
	const ground = new three.Mesh(new three.PlaneGeometry(200, 200), new three.MeshLambertMaterial());
	ground.rotation.x = -Math.PI / 2;
	scene.add(ground);
	const geom = new three.BoxGeometry(2, 4, 2);
	const mat = new three.MeshLambertMaterial();
	for (let x = -4; x <= 4; x++) {
		for (let z = -4; z <= 4; z++) {
			const b = new three.Mesh(geom, mat);
			b.position.set(x * 8, 2, z * 8);
			scene.add(b);
		}
	}
	three.light.set([0.3, 1.0, 0.2], 0.2);
	three.camera.orbit(0, 30, 15.5);
	three.light.shadow = { enabled: true, size: 1024, distance: 24 };
	scene.traverse(o => { o.static = true; });
	three.render();
`;

<*
 Dragging the view across a large static level rasterises nothing.

 **The report in `plan.md` §19.5, end to end and through the script's own door.**
 It arrived as "a lag spike while dragging, and none the moment the view changes
 to first person", and `shadowStaticDraws` is exactly that spike counted: it is
 non-zero only in a frame that rebuilt the cached map, which on this scene is 82
 casters rasterised again for a camera that moved nothing but its angle.

 Sixty frames of a full turn, and then a dolly. The dolly is what stops this
 being a check that the cache is never invalidated at all: pulling the camera back
 makes the sphere genuinely bigger, the map genuinely has to cover more ground,
 and a rebuild there is the right answer rather than a regression.
*>
fn void dragging_the_view_across_a_static_level_rebuilds_nothing() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult turned = run.run(ORBIT_SCENE +++ `
			let rebuilt = 0;
			for (let i = 1; i <= 60; i++) {
				three.camera.orbit(i * 6, 30, 15.5);
				three.render();
				if (three.stats().shadowStaticDraws > 0) rebuilt++;
			}
			return rebuilt;
		`);
		defer turned.free();
		test::@check(turned.ok, "the scene built and turned: %s", turned.error);
		test::@check(
			turned.value == "0",
			"a full turn over a static level rebuilt the cached map %s times",
			turned.value
		);

		three::RunResult dollied = run.run(`
			three.camera.orbit(360, 30, 44);
			three.render();
			return three.stats().shadowStaticDraws > 0;
		`);
		defer dollied.free();
		test::@check(dollied.ok, "the camera pulled back: %s", dollied.error);
		test::@check(
			dollied.value == "true",
			"pulling the camera back did not rebuild the map, so the check above is asserting nothing"
		);
	};
}

<*
 `three.light.shadow.follow` is a property like the other five, and takes the
 camera out of the fit.

 The round trip first, because a sixth field on `shadowGet`'s array is the one
 way the other five break: each setter reads the lot back and writes the lot, so
 a field left out of one of them is a property that silently resets another.

 Then the fit itself, through `three.light.shadow.fit`: scene-fitted, a camera
 that has moved to somewhere else entirely leaves the box where it was.
*>
fn void a_scene_fitted_shadow_ignores_where_the_camera_went() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult result = run.run(ORBIT_SCENE +++ `
			const on = three.light.shadow.follow;
			three.light.shadow.follow = false;
			three.light.shadow.bias = 0.25;
			const still_off = three.light.shadow.follow;
			three.render();
			const before = three.light.shadow.fit;

			three.camera.orbit(140, 12, 60);
			three.camera.lookAt({ x: 40, y: 0, z: -30 });
			three.render();
			const after = three.light.shadow.fit;

			const same = before.extent === after.extent
				&& before.center.every((v, i) => v === after.center[i]);
			return [on, still_off, three.light.shadow.bias, same].join(',');
		`);
		defer result.free();
		test::@check(result.ok, "the script ran: %s", result.error);
		test::@check(
			result.value == `"true,false,0.25,true"`,
			"follow defaults on, turns off, survives a bias written beside it, and takes the camera "
				"out of the fit: %s",
			result.value
		);
	};
}

// ============================================================================
// Alpha-tested shadows — plan.md §28
// ============================================================================

// A card with holes in it, over a floor, lit straight down.
//
// The image is 2x2 and nearest-filtered, so the quad is four quadrants: two
// opaque and two clear, which is the smallest thing that is a cut-out rather
// than a fade. Linear space and no mips, because the alpha here is a *mask* —
// through an sRGB view and a mip chain the threshold would be compared against a
// number the file does not contain.
const String CUTOUT_SCENE = `
	const scene = new three.Scene();
	const ground = new three.Mesh(new three.PlaneGeometry(40, 40), new three.MeshLambertMaterial());
	ground.rotation.x = -Math.PI / 2;
	scene.add(ground);

	const sheet = new three.DataTexture(new Uint8Array([
		255, 255, 255, 255,   255, 255, 255, 0,
		255, 255, 255, 0,     255, 255, 255, 255,
	]), 2, 2, {
		colorSpace: three.LinearSRGBColorSpace,
		generateMipmaps: false,
		filter: three.NearestFilter,
	});

	globalThis.leaf = new three.MeshLambertMaterial({ map: sheet });
	const card = new three.Mesh(new three.PlaneGeometry(6, 6), globalThis.leaf);
	card.rotation.x = -Math.PI / 2;
	card.position.set(0, 10, 0);
	// Red, so a quadrant that stops being drawn stops being red: the floor under
	// it is the same white material lit by the same overhead light, and a card the
	// colour of what is behind it is a cut-out nothing can see.
	card.color = 0xff2020;
	scene.add(card);

	// Off the vertical, so the shadow lands beside the card rather than under it —
	// a card ten units up throws its shadow five units along, which is more than
	// its own half width, so the shadow is on open floor the camera can see.
	three.light.set([0.5, 1.0, 0.35], 0.25);
	three.camera.orbit(25, 40, 30);
	three.render();
`;

<*
 `material.alphaTest` cuts the surface, and cuts the shadow it throws.

 **The check is built around the half that is easy to fake.** Making the *card*
 have holes in it is one `discard` in `material.shady` and would be visible in a
 screenshot; making its *shadow* have the
 same holes needs a fragment stage on a pass that has never had one, a second
 pipeline, and the base colour map bound to it — and a renderer that did the first
 and not the second draws a leaf casting the shadow of its quad, which is the
 state this feature was written to leave.

 So the assertion is a comparison of comparisons, and needs no pixel coordinates:

 - With shadows **off**, turning `alphaTest` on changes the frame by the card's
   own missing quadrants. That is the colour half.
 - With shadows **on**, it has to change the frame by *more* than that — the
   missing quadrants and the light now reaching the floor under them.

 A renderer whose shadow pass ignores `alphaTest` produces the same difference
 both times, which is exactly the failure that looks right in a screenshot of the
 card.
*>
fn void an_alpha_tested_card_casts_the_shadow_of_its_holes() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(CUTOUT_SCENE);
		defer built.free();
		test::@check(built.ok, "the cut-out scene built: %s", built.error);

		image::Image whole = renderer.capture()!!;
		defer whole.free();

		three::RunResult cut = run.run(`
			leaf.alphaTest = 0.5;
			three.render();
			return leaf.alphaTest;
		`);
		defer cut.free();
		test::@check(cut.ok, "the cut-out was set: %s", cut.error);
		test::@check(cut.value == "0.5", "and reads back as 0.5, not %s", cut.value);

		image::Image holes = renderer.capture()!!;
		defer holes.free();

		sz unlit = differing_bytes(&whole, &holes);
		test::@check(unlit > 0, "with no shadow pass, alphaTest changed nothing about the card itself");

		three::RunResult shadowed = run.run(`
			leaf.alphaTest = 0;
			three.light.shadow = { enabled: true, size: 1024, distance: 40 };
			three.render();
		`);
		defer shadowed.free();
		test::@check(shadowed.ok, "shadows went on: %s", shadowed.error);

		image::Image quad_shadow = renderer.capture()!!;
		defer quad_shadow.free();

		three::RunResult cut_shadow = run.run(`
			leaf.alphaTest = 0.5;
			three.render();
		`);
		defer cut_shadow.free();
		test::@check(cut_shadow.ok, "the cut-out went back on: %s", cut_shadow.error);

		image::Image holes_shadow = renderer.capture()!!;
		defer holes_shadow.free();

		sz lit = differing_bytes(&quad_shadow, &holes_shadow);
		test::@check(
			lit > unlit,
			"the same cut-out changed %d bytes with no shadow pass and %d with one — the shadow pass "
				"is drawing the whole quad",
			unlit, lit
		);
	};
}

fn void a_point_shadow_keeps_alpha_mask_holes() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(CUTOUT_SCENE);
		defer built.free();
		test::@check(built.ok, "the cut-out scene built: %s", built.error);
		three::RunResult point = run.run(`
			three.light.intensity = 0;
			three.lights.add({ position: [8, 18, 5], range: 40, intensity: 300 });
			leaf.alphaTest = 0;
		`);
		defer point.free();
		test::@check(point.ok, "the point light was added: %s", point.error);
		image::Image whole = renderer.capture()!!;
		defer whole.free();

		three::RunResult cut = run.run(`leaf.alphaTest = 0.5`);
		defer cut.free();
		image::Image holes = renderer.capture()!!;
		defer holes.free();
		sz unshadowed = differing_bytes(&whole, &holes);
		test::@check(unshadowed > 0, "the point-lit card itself shows its alpha cut-out");

		three::RunResult opaque_shadow = run.run(`
			leaf.alphaTest = 0;
			three.lights.shadow = { enabled: true, size: 512, bias: 0, intensity: 1 };
		`);
		defer opaque_shadow.free();
		test::@check(opaque_shadow.ok, "the point shadow enabled: %s", opaque_shadow.error);
		image::Image whole_shadow = renderer.capture()!!;
		defer whole_shadow.free();
		three::RunResult cut_shadow = run.run(`leaf.alphaTest = 0.5`);
		defer cut_shadow.free();
		image::Image holes_shadow = renderer.capture()!!;
		defer holes_shadow.free();
		sz shadowed = differing_bytes(&whole_shadow, &holes_shadow);
		test::@check(shadowed > unshadowed,
			"the cut-out changed %d bytes without local shadows and %d with them — its holes reach the receiver",
			unshadowed, shadowed);
	};
}

<*
 A scene with no cut-out in it compiles no second shadow pipeline.

 The other half of `ShadowMap.cutout_pipeline`'s claim, and the reason it is a
 second pipeline rather than a sampler on the one every caster shares: a project
 that never sets `alphaTest` pays neither a second shader compile nor a
 `VkPipeline` nor a descriptor push. Asserted through `three.stats()`, which counts pipelines
 already.
*>
fn void a_scene_with_no_cutout_builds_no_second_shadow_pipeline() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult plain = run.run(CUTOUT_SCENE +++ `
			three.light.shadow = { enabled: true, size: 512, distance: 40 };
			three.render();
			return three.stats().shadowCutout;
		`);
		defer plain.free();
		test::@check(plain.ok, "the scene rendered with shadows: %s", plain.error);
		test::@check(plain.value == "false", "a scene with no alphaTest built a cut-out pipeline anyway");

		three::RunResult cut = run.run(`
			leaf.alphaTest = 0.5;
			three.render();
			return three.stats().shadowCutout;
		`);
		defer cut.free();
		test::@check(cut.ok, "the cut-out was set: %s", cut.error);
		test::@check(cut.value == "true", "and a scene with one did not build it");
	};
}

// ============================================================================
// Back faces, which are shaded and shadowed with the normal turned round
// ============================================================================

// The largest single-channel disagreement between two frames over a rectangle,
// and where it was. Ordinary `differing_bytes` counts bytes that moved at all,
// which is the wrong question for two frames that are meant to be the same
// picture computed from mirrored geometry: the interpolators are fed positions
// a rotation of exactly π has rounded, so a handful of texels land a unit apart
// and none of that is the flip.
fn uint worst_gap(image::Image* a, image::Image* b, uint x0, uint y0, uint x1, uint y1, uint* at_x, uint* at_y)
{
	uint worst = 0;
	for (uint y = y0; y < y1; y++)
	{
		for (uint x = x0; x < x1; x++)
		{
			char[3] one = pixel_at(a, x, y);
			char[3] two = pixel_at(b, x, y);
			for (uint c = 0; c < 3; c++)
			{
				uint gap = one[c] > two[c] ? (uint)one[c] - (uint)two[c] : (uint)two[c] - (uint)one[c];
				if (gap > worst)
				{
					worst = gap;
					*at_x = x;
					*at_y = y;
				}
			}
		}
	}
	return worst;
}

// A double-sided quad filling the frame, a bar hung in front of it to lay a
// shadow across it, and the sun on the camera's side of both. `quad.rotation.y`
// is the whole experiment: 0 winds and normals it at the camera, π winds and
// normals it into the screen and leaves `DoubleSide` to draw it anyway.
//
// The light is up and toward the viewer so that the quad's *own* normal decides
// whether it is lit at all — a sun straight overhead would graze both cases
// equally and say nothing.
const String FACING_SCENE = `
	const scene = new three.Scene();
	globalThis.quad = new three.Mesh(new three.PlaneGeometry(12, 12), new three.MeshLambertMaterial({ side: three.DoubleSide }));
	scene.add(quad);
	const bar = new three.Mesh(new three.BoxGeometry(6, 0.5, 0.5), new three.MeshLambertMaterial());
	bar.position.set(0, 1.6, 2.0);
	scene.add(bar);
	three.light.set([0.0, 0.55, 0.83], 0.15);
	three.camera.lookAt(0, 0, 0);
	three.camera.orbit(0, 0, 9);
`;

// The band the bar's shadow falls in, and a patch of quad well below it that no
// caster reaches. Both are clear of the bar's own silhouette near the top of the
// frame. The arithmetic is in `FACING_SCENE`'s light direction: the bar sits at
// y 1.6, z 2.0, and the sun's ray drops it to about y 0.27 on the plane.
// The material the scene names, spelled once so `a_shader_material_flips_its_back_face_too`
// can lift it back out and put a body in its place.
const String FACING_MATERIAL = `new three.MeshLambertMaterial({ side: three.DoubleSide })`;

const uint BAND_Y0 = 76;
const uint BAND_Y1 = 90;
const uint OPEN_Y0 = 140;
const uint OPEN_Y1 = 170;

<*
 An inside-out double-sided quad renders and shadows exactly as its outside-out
 twin.

 **The rule is Blender's and every other renderer's**: a back face is shaded with
 its normal turned toward the eye. It matters because a file is free to wind a
 wall into itself and rely on `side: DoubleSide` to draw it — the FF9 hatch does
 exactly that — and the engine shaded such a wall with the normal as it came.
 Two things went wrong at once and this asserts both, which is why the shadow
 pass is turned on for the second half: `n·l` came out negative so the surface
 was black, and `shadow_factor` lifted its sample *along* that normal and so into
 the slab, so the wall shadowed itself.

 The two frames are the same scene with `rotation.y` at 0 and at π, so nothing is
 compared against a stored number: the claim is that the two are the same
 picture, which is what "flipped toward the viewer" means. A tolerance of 2 rather
 than byte equality because a rotation of exactly π rounds the positions the
 interpolators are fed.

 `the_shadow_band_is_darker` below it is not decoration — without it a fix that
 turned the shadow lookup off entirely would pass this check twice over.
*>
fn void an_inside_out_quad_shades_like_its_twin() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(FACING_SCENE);
		defer built.free();
		test::@check(built.ok, "the scene built: %s", built.error);

		image::Image front = renderer.capture()!!;
		defer front.free();

		three::RunResult turned = run.run(`quad.rotation.y = Math.PI`);
		defer turned.free();
		test::@check(turned.ok, "the quad turned round: %s", turned.error);

		image::Image back = renderer.capture()!!;
		defer back.free();

		uint gap_x, gap_y;
		uint gap = worst_gap(&front, &back, 0, 60, W, H, &gap_x, &gap_y);
		test::@check(
			gap <= 2,
			"with no shadow pass the two windings draw the same quad, worst channel gap %d at (%d, %d)",
			gap, gap_x, gap_y
		);

		// It has to be a quad and not a background: a flip that discarded every
		// back face would make the two frames agree perfectly.
		test::@check(
			luma_at(&front, W / 2, OPEN_Y0 + 5) > 30,
			"and the quad is lit rather than black, luma %d",
			luma_at(&front, W / 2, OPEN_Y0 + 5)
		);

		three::RunResult on = run.run(`
			quad.rotation.y = 0;
			three.light.shadow = { enabled: true, size: 1024, distance: 40 };
		`);
		defer on.free();
		test::@check(on.ok, "shadows went on: %s", on.error);

		image::Image front_shadow = renderer.capture()!!;
		defer front_shadow.free();

		three::RunResult turned_again = run.run(`quad.rotation.y = Math.PI`);
		defer turned_again.free();
		test::@check(turned_again.ok, "the quad turned round again: %s", turned_again.error);

		image::Image back_shadow = renderer.capture()!!;
		defer back_shadow.free();

		gap = worst_gap(&front_shadow, &back_shadow, 0, 60, W, H, &gap_x, &gap_y);
		test::@check(
			gap <= 2,
			"and with the shadow pass on they shadow the same, worst channel gap %d at (%d, %d)",
			gap, gap_x, gap_y
		);

		// The half that says the agreement above is about a shadowed picture: the
		// bar's band is darker than the open quad below it, in both windings.
		uint band_front = luma_at(&front_shadow, W / 2, (BAND_Y0 + BAND_Y1) / 2);
		uint open_front = luma_at(&front_shadow, W / 2, (OPEN_Y0 + OPEN_Y1) / 2);
		uint band_back = luma_at(&back_shadow, W / 2, (BAND_Y0 + BAND_Y1) / 2);
		uint open_back = luma_at(&back_shadow, W / 2, (OPEN_Y0 + OPEN_Y1) / 2);
		test::@check(
			band_front + 20 < open_front,
			"the bar's shadow is on the quad, band %d against open %d",
			band_front, open_front
		);
		test::@check(
			band_back + 20 < open_back,
			"and on the turned quad too, band %d against open %d",
			band_back, open_back
		);
	};
}

<*
 A single-sided quad seen from behind still draws nothing.

 **The other half of the flip, and the one that says it changed no cull.** The
 negation in both fragment stages runs on every back-facing fragment there is —
 what keeps it from touching an ordinary mesh is that `material.side` gives a
 `FrontSide` material a cull mode that never rasterises one. So this asserts the
 culling directly: the same quad, the same rotation, a material that is not
 double-sided, and a frame byte-identical to the one with the quad hidden.
*>
fn void a_single_sided_quad_is_still_culled_from_behind() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const scene = new three.Scene();
			globalThis.quad = new three.Mesh(
				new three.PlaneGeometry(12, 12),
				new three.MeshLambertMaterial()
			);
			scene.add(quad);
			three.light.set([0.0, 0.55, 0.83], 0.15);
			three.camera.lookAt(0, 0, 0);
			three.camera.orbit(0, 0, 9);
		`);
		defer built.free();
		test::@check(built.ok, "the scene built: %s", built.error);

		image::Image drawn = renderer.capture()!!;
		defer drawn.free();

		three::RunResult hidden = run.run(`quad.visible = false`);
		defer hidden.free();
		test::@check(hidden.ok, "the quad was hidden: %s", hidden.error);

		image::Image empty = renderer.capture()!!;
		defer empty.free();

		three::RunResult behind = run.run(`quad.visible = true; quad.rotation.y = Math.PI`);
		defer behind.free();
		test::@check(behind.ok, "the quad turned round: %s", behind.error);

		image::Image culled = renderer.capture()!!;
		defer culled.free();

		test::@check(differing_bytes(&drawn, &empty) > 0, "the quad drew something facing the camera");
		test::@check(
			differing_bytes(&culled, &empty) == 0,
			"and nothing at all facing away, %d bytes differ from the empty frame",
			differing_bytes(&culled, &empty)
		);
	};
}

<*
 A `ShaderMaterial` flips its back face the same way the built-in one does.

 `material.shady` carries the flip in `mesh_fragment`, ahead of the body, so a body
 whose text is the default lands where no material at all lands. The check is the one
 `a_body_of_standard_draws_the_built_in_frame` makes — the same scene twice, once
 with `MeshLambertMaterial` and once with a body of `standard(s)`, byte for byte
 identical — asked of a quad turned away from the camera, with the shadow pass on.

 Proved by injection: remove the flip and both frames go black, which the luma
 check beside the equality catches — the equality alone would still hold.
*>
fn void a_shader_material_flips_its_back_face_too() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		@pool()
		{
			// `FACING_SCENE`, with the material left open and the quad already
			// turned round. Built from the same string the two checks above use, so
			// the three of them cannot drift apart.
			String scene = string::tformat(
				"%s%s",
				FACING_SCENE.treplace(FACING_MATERIAL, "MATERIAL"),
				`
					quad.rotation.y = Math.PI;
					three.light.shadow = { enabled: true, size: 1024, distance: 40 };
				`
			);

			three::RunResult plain = run.run(scene.treplace("MATERIAL", FACING_MATERIAL));
			defer plain.free();
			test::@check(plain.ok, "the plain scene built: %s", plain.error);

			image::Image built_in = renderer.capture()!!;
			defer built_in.free();

			three::RunResult custom = run.run(scene.treplace(
				"MATERIAL",
				`new three.ShaderMaterial({ fragment: "fn float3 shade(Surface s) { return standard(s); }", side: three.DoubleSide })`
			));
			defer custom.free();
			test::@check(custom.ok, "the ShaderMaterial scene built: %s", custom.error);

			image::Image with_body = renderer.capture()!!;
			defer with_body.free();

			test::@check(
				differing_bytes(&built_in, &with_body) == 0,
				"the two shaders draw the turned quad identically, %d bytes differ",
				differing_bytes(&built_in, &with_body)
			);
			// And it is a lit quad rather than two matching black frames.
			test::@check(
				luma_at(&built_in, W / 2, OPEN_Y0 + 5) > 30,
				"and it is lit rather than black, luma %d",
				luma_at(&built_in, W / 2, OPEN_Y0 + 5)
			);
		};
	};
}

fn void point_shadow_settings_are_opt_in_shared_and_scene_owned() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult set = run.run(`
			three.lights.shadow = { enabled: true, size: 700, bias: 0.0009765625, intensity: 0.5 };
			const s = three.lights.shadow;
			return [s.enabled, s.size, s.bias, s.intensity].join(',');
		`);
		defer set.free();
		test::@check(set.ok, "point shadow settings ran: %s", set.error);
		test::@check(set.value == `"true,512,0.0009765625,0.5"`, "settings clamp independently: %s", set.value);

		three::RunResult reset = run.run(`new three.Scene(); return [three.lights.shadow.enabled, three.lights.shadow.size].join(',')`);
		defer reset.free();
		test::@check(reset.ok && reset.value == `"false,0"`, "a new scene restores unconfigured opt-out: %s", reset.value);
	};
}

fn void a_point_light_casts_through_builtin_and_layered_shading() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		String[*] materials = {
			`new three.MeshLambertMaterial()`,
			`new three.LayeredMaterial({ layers: [{ tint: [1, 1, 1] }] })`,
		};
		foreach (material : materials)
		{
			@pool()
			{
				String source = string::tformat(`
					const s = new three.Scene();
					three.light.intensity = 0; three.light.ambient = 0.02;
					const m = %s;
					const floor = new three.Mesh(new three.BoxGeometry(12, .2, 12), m);
					floor.position.y = -1.1; s.add(floor);
					s.add(new three.Mesh(new three.BoxGeometry(1, 2, 1), m));
					three.lights.add({ position: [3, 2, 1], range: 12, intensity: 30 });
					three.camera.target.set(0, 0, 0); three.camera.orbit(35, 20, 11);
				`, material);
				three::RunResult built = run.run(source);
				defer built.free();
				test::@check(built.ok, "the point-shadow scene built: %s", built.error);

				image::Image open = renderer.capture()!!;
				defer open.free();
				three::RunResult enabled = run.run(`three.lights.shadow = { enabled: true, size: 256, bias: 0.00001 }`);
				defer enabled.free();
				test::@check(enabled.ok, "point shadows enabled: %s", enabled.error);
				image::Image shadowed = renderer.capture()!!;
				defer shadowed.free();
				test::@check(differing_bytes(&open, &shadowed) > 100,
					"six-face point depth changes the %s frame", material);
			};
		}
	};
}

fn void point_shadow_resources_survive_resize_toggle_and_light_removal() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const s = new three.Scene();
			s.add(new three.Mesh(new three.BoxGeometry(1, 1, 1)));
			three.lights.add({ position: [2, 2, 2], range: 8, intensity: 10 });
			three.lights.shadow = { enabled: true, size: 512 };
		`);
		defer built.free();
		// The renderer device and its allocator pages are shared by the GPU suite.
		// Reserve process-owned pages after this test's scene allocations so a new
		// permanent page cannot be misreported as this lifecycle's host-memory leak.
		device::reserve_point_shadow_pages(renderer);
		renderer.capture()!!.free();
		usz large = renderer.pass.shadow_manager.atlas.bytes();
		test::@check(renderer.pass.shadow_manager.atlas.statics.image == null,
			"a scene with no static caster allocates no atlas cache");

		three::RunResult resized = run.run(`three.lights.shadow.size = 256`);
		defer resized.free();
		renderer.capture()!!.free();
		usz small = renderer.pass.shadow_manager.atlas.bytes();
		test::@check(small < large, "a resize replaces the atlas allocation: %d then %d", large, small);

		three::RunResult removed = run.run(`three.lights.shadow.enabled = false; three.lights.remove(1)`);
		defer removed.free();
		renderer.capture()!!.free();
		test::@check(renderer.pass.shadow_manager.atlas.bytes() == small,
			"disable/remove retains the reusable allocation without another pass");
		test::@check(renderer.pass.point_shadows.draws == 0, "no point light records no faces");
	};
}

fn void static_point_casters_are_drawn_once_and_invalidated_by_the_light() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const s = new three.Scene();
			const wall = new three.Mesh(new three.BoxGeometry(2, 2, 2));
			s.add(wall); wall.static = true;
			three.light.intensity = 0;
			three.lights.add({ position: [3, 2, 1], range: 10, intensity: 8 });
			three.lights.shadow = { enabled: true, size: 256 };
		`);
		defer built.free();
		test::@check(built.ok, "the cached point-shadow scene built: %s", built.error);

		renderer.capture()!!.free();
		three::RunResult warm = run.run(`three.render(); return three.stats().shadowStaticDraws`);
		defer warm.free();
		test::@check(warm.ok && warm.value == `0`, "an unchanged point map records no static draws: %s", warm.value);

		three::RunResult moved = run.run(`three.lights[1].position.x += 1; three.render(); return three.stats().shadowStaticDraws`);
		defer moved.free();
		test::@check(moved.ok && moved.value != `0`, "moving the point light rebuilds its static depth: %s", moved.value);

		three::RunResult ranged = run.run(`three.render(); three.lights[1].range = 6; three.render(); return three.stats().shadowStaticDraws`);
		defer ranged.free();
		test::@check(ranged.ok && ranged.value != `0`, "changing point range rebuilds static depth: %s", ranged.value);
	};
}

fn void point_cutout_state_invalidates_the_static_cache() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const s = new three.Scene();
			globalThis.cachedPointMaterial = new three.MeshLambertMaterial({ alphaTest: .4 });
			const card = new three.Mesh(new three.PlaneGeometry(2, 2), cachedPointMaterial);
			s.add(card); card.static = true;
			three.lights.add({ position: [2, 2, 2], range: 8, intensity: 8 });
			three.lights.shadow = { enabled: true, size: 256 };
		`);
		defer built.free();
		test::@check(built.ok, "the static cutout scene built: %s", built.error);
		renderer.capture()!!.free();

		three::RunResult changed = run.run(`
			three.render();
			cachedPointMaterial.alphaTest = .6;
			cachedPointMaterial.repeat = [2, 1];
			three.render();
			return three.stats().shadowStaticDraws;
		`);
		defer changed.free();
		test::@check(changed.ok && changed.value != `0`,
			"alpha threshold and UV state rebuild cached point depth: %s", changed.value);
	};
}

fn void a_point_mover_over_cached_depth_matches_a_full_map() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const s = new three.Scene();
			three.light.intensity = 0; three.light.ambient = .03;
			const floor = new three.Mesh(new three.BoxGeometry(10, .2, 10));
			floor.position.y = -1.1; s.add(floor); floor.static = true;
			globalThis.pointMover = new three.Mesh(new three.BoxGeometry(1, 2, 1));
			s.add(pointMover);
			three.lights.add({ position: [3, 3, 2], range: 12, intensity: 24 });
			three.lights.shadow = { enabled: true, size: 256, bias: .00001 };
			three.camera.target.set(0, 0, 0); three.camera.orbit(35, 18, 10);
		`);
		defer built.free();
		test::@check(built.ok, "the mixed point-shadow scene built: %s", built.error);
		renderer.capture()!!.free();

		three::RunResult moved = run.run(`pointMover.position.x = 1.25`);
		defer moved.free();
		image::Image cached = renderer.capture()!!;
		defer cached.free();
		three::RunResult full = run.run(`floor.static = false`);
		defer full.free();
		image::Image uncached = renderer.capture()!!;
		defer uncached.free();
		test::@check(differing_bytes(&cached, &uncached) == 0,
			"a moving point caster over cached depth matches a full rebuild, %d bytes differ",
			differing_bytes(&cached, &uncached));

		three::RunResult removed = run.run(`floor.static = true; s.remove(pointMover); three.render()`);
		defer removed.free();
		image::Image cached_removed = renderer.capture()!!;
		defer cached_removed.free();
		three::RunResult removed_full = run.run(`floor.static = false`);
		defer removed_full.free();
		image::Image full_removed = renderer.capture()!!;
		defer full_removed.free();
		test::@check(differing_bytes(&cached_removed, &full_removed) == 0,
			"removing the mover leaves the same point map as a full rebuild, %d bytes differ",
			differing_bytes(&cached_removed, &full_removed));
	};
}

<*
 Per-light shadow policy: `three.lights[i].shadow` and `three.lights.shadow.maxLocal`.

 Four properties, because four different things can go wrong. A light told to
 stop casting must give its tiles back rather than keep them dark; a light with
 a size of its own must get a tile that size and leave its neighbours theirs;
 the `maxLocal` cut must keep the near lights and drop the far ones; and a
 light whose script asked for a shadow must outrank the cut it would otherwise
 have lost.
*>
fn void a_light_may_refuse_its_own_shadow() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const s = new three.Scene();
			s.add(new three.Mesh(new three.BoxGeometry(1, 1, 1)));
			three.lights.shadow = { enabled: true, size: 256, maxLocal: 8 };
			for (let i = 0; i < 3; i++) {
				three.lights.add({ position: [i * 2 - 2, 3, 0], range: 8, intensity: 6 });
			}
			three.render();
			return three.stats().shadowViews;
		`);
		defer built.free();
		test::@check(built.ok && built.value == `18`,
			"three point lights hold six views each: %s %s", built.value, built.error);

		three::RunResult off = run.run(`
			three.lights[2].shadow = false;
			three.render();
			return [three.stats().shadowViews, three.lights[2].shadow.enabled,
				three.lights[2].shadow.resident, three.lights[1].shadow.enabled].join(',');
		`);
		defer off.free();
		test::@check(off.ok && off.value == `"12,false,false,true"`,
			"a light told to stop casting releases its six views: %s %s", off.value, off.error);

		three::RunResult back = run.run(`
			three.lights[2].shadow = null;
			three.render();
			return [three.stats().shadowViews, three.lights[2].shadow.enabled].join(',');
		`);
		defer back.free();
		test::@check(back.ok && back.value == `"18,true"`,
			"and takes the registry default back when it stops saying: %s %s", back.value, back.error);
	};
}

fn void a_light_may_ask_for_a_tile_size_of_its_own() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const s = new three.Scene();
			s.add(new three.Mesh(new three.BoxGeometry(1, 1, 1)));
			three.lights.shadow = { enabled: true, size: 256, maxLocal: 8 };
			three.lights.add({ shape: 'spot', position: [-2, 3, 0], direction: [0, -1, 0],
				range: 8, intensity: 6 });
			three.lights.add({ shape: 'spot', position: [2, 3, 0], direction: [0, -1, 0],
				range: 8, intensity: 6 });
			three.lights[1].shadow = { size: 1024 };
			three.render();
			return [three.lights[1].shadow.size, three.lights[2].shadow.size].join(',');
		`);
		defer built.free();
		test::@check(built.ok && built.value == `"1024,256"`,
			"one light's size is its own and its neighbour keeps the registry's: %s %s",
			built.value, built.error);

		uint big = 0;
		uint small = 0;
		for (uint at = 0; at < renderer.pass.shadow_view_set.count; at++)
		{
			if (!renderer.pass.shadow_view_set.views[at].live) continue;
			uint i = renderer.pass.shadow_manager.light_indices[at];
			if (i == 1) big = renderer.pass.shadow_manager.tiles[at].size;
			if (i == 2) small = renderer.pass.shadow_manager.tiles[at].size;
		}
		test::@check(big == 1024 && small == 256,
			"and the atlas gives each the tile it asked for, %d and %d", big, small);
	};
}

fn void max_local_keeps_the_lights_that_light_the_shot() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const s = new three.Scene();
			s.add(new three.Mesh(new three.BoxGeometry(1, 1, 1)));
			three.camera.target.set(0, 0, 0);
			three.camera.orbit(0, 0, 6);
			// Five spots in a line away from the camera, one view each. Equal
			// power, so the rank is what each one delivers where the camera looks.
			for (let i = 0; i < 5; i++) {
				three.lights.add({ shape: 'spot', position: [0, 3, -i * 10], direction: [0, -1, 0],
					range: 60, intensity: 6 });
			}
			three.lights.shadow = { enabled: true, size: 256, maxLocal: 2 };
			three.render();
			return [three.stats().shadowViews,
				[...three.lights].slice(1).map(l => l.shadow.resident ? 1 : 0).join('')].join(',');
		`);
		defer built.free();
		test::@check(built.ok && built.value == `"2,11000"`,
			"maxLocal 2 leaves the two nearest of five equal lights holding the only two views: %s %s",
			built.value, built.error);

		three::RunResult wider = run.run(`
			three.lights.shadow.maxLocal = 4;
			three.render();
			return [three.stats().shadowViews,
				[...three.lights].slice(1).map(l => l.shadow.resident ? 1 : 0).join('')].join(',');
		`);
		defer wider.free();
		test::@check(wider.ok && wider.value == `"4,11110"`,
			"raising it admits the next nearest and still not the furthest: %s %s",
			wider.value, wider.error);

		// The rank is irradiance, so power buys back distance: the furthest
		// light of the five, at a thousand times the intensity, takes the slot.
		three::RunResult bright = run.run(`
			three.lights.shadow.maxLocal = 1;
			three.lights[5].intensity = 6000;
			three.render();
			return [...three.lights].slice(1).map(l => l.shadow.resident ? 1 : 0).join('');
		`);
		defer bright.free();
		test::@check(bright.ok && bright.value == `"00001"`,
			"a bright far light outranks the dim near ones: %s %s", bright.value, bright.error);

		// And the window is the shaders' own, so a light whose reach ends short
		// of the shot scores nothing however near it stands.
		three::RunResult reaching = run.run(`
			three.lights[5].intensity = 6;
			three.lights[1].range = 2;
			three.render();
			return [...three.lights].slice(1).map(l => l.shadow.resident ? 1 : 0).join('');
		`);
		defer reaching.free();
		test::@check(reaching.ok && reaching.value == `"01000"`,
			"a light that does not reach the shot keeps nothing: %s %s",
			reaching.value, reaching.error);

		// A light dimmed to nothing gives its tiles up the same way.
		three::RunResult dimmed = run.run(`
			three.lights[1].range = 60;
			three.lights[1].intensity = 0;
			three.render();
			return [...three.lights].slice(1).map(l => l.shadow.resident ? 1 : 0).join('');
		`);
		defer dimmed.free();
		test::@check(dimmed.ok && dimmed.value == `"01000"`,
			"and so does one turned down to black: %s %s", dimmed.value, dimmed.error);
	};
}

// The FF9 case in miniature: one disk of 350 W eleven metres up against a
// lantern of 4 W four metres up. An area light's power is scaled by 1/pi in
// `shared_area_shape`, and the rank does the same, so the two kinds compare —
// the old distance-plus-range rank kept the lantern and the yard went flat.
fn void an_area_light_and_a_lantern_rank_on_one_scale() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const s = new three.Scene();
			s.add(new three.Mesh(new three.BoxGeometry(1, 1, 1)));
			three.camera.target.set(0, 0, 0);
			three.camera.orbit(0, 0, 6);
			three.lights.add({ position: [0, 4, 0], range: 20, intensity: 4 });
			three.lights.add({ position: [0, 12, 0], shape: 'disk',
				right: [0, 0, 1], up: [1, 0, 0], width: 2, height: 2,
				range: 40, intensity: 350 });
			three.lights.shadow = { enabled: true, size: 256, maxLocal: 1 };
			three.render();
			return [three.stats().shadowViews,
				[...three.lights].slice(1).map(l => l.shadow.resident ? 1 : 0).join('')].join(',');
		`);
		defer built.free();
		test::@check(built.ok && built.value == `"1,01"`,
			"the disk that lights the shot takes the one slot from the nearer lantern: %s %s",
			built.value, built.error);

		three::RunResult dimmer = run.run(`
			three.lights[2].intensity = 3;
			three.render();
			return [...three.lights].slice(1).map(l => l.shadow.resident ? 1 : 0).join('');
		`);
		defer dimmer.free();
		test::@check(dimmer.ok && dimmer.value == `"10"`,
			"and hands it back when it is the dimmer of the two: %s %s",
			dimmer.value, dimmer.error);
	};
}

fn void an_explicit_light_shadow_outranks_the_policy() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const s = new three.Scene();
			s.add(new three.Mesh(new three.BoxGeometry(1, 1, 1)));
			three.camera.target.set(0, 0, 0);
			three.camera.orbit(0, 0, 6);
			for (let i = 0; i < 5; i++) {
				three.lights.add({ shape: 'spot', position: [0, 3, -i * 10], direction: [0, -1, 0],
					range: 6, intensity: 6 });
			}
			three.lights.shadow = { enabled: true, size: 256, maxLocal: 1 };
			three.lights[5].shadow = true;
			three.render();
			return [three.stats().shadowViews,
				[...three.lights].slice(1).map(l => l.shadow.resident ? 1 : 0).join('')].join(',');
		`);
		defer built.free();
		test::@check(built.ok && built.value == `"1,00001"`,
			"the light the script asked for keeps the one shadow the budget allows: %s %s",
			built.value, built.error);

		// And it casts with the registry default off, on its own size.
		three::RunResult alone = run.run(`
			three.lights.shadow = { enabled: false, maxLocal: 4 };
			three.lights[3].shadow = { enabled: true, size: 512 };
			three.render();
			return [three.stats().shadowViews, three.lights[3].shadow.size,
				three.lights[5].shadow.enabled, three.lights[1].shadow.enabled].join(',');
		`);
		defer alone.free();
		test::@check(alone.ok && alone.value == `"2,512,true,false"`,
			"a light says yes where the registry says nothing: %s %s", alone.value, alone.error);
	};
}

// A static box on a static plane, one point light, and the ground under the box
// has to go dark.
//
// The lookup in `shadow_view_factor_filtered` answers "lit" for every reason it
// cannot answer at all — no view, no pass, off the side of the map — so a
// binding that reads the wrong image, a comparison sampler pointed at a blank
// one, or a depth slack large enough to lift the receiver off its own caster all
// come out as a frame with no shadow in it and nothing else to say so. This
// asserts the one thing those share: the picture with local shadows on is darker
// under the caster and identical away from it.
const String LOCAL_CONTACT_SCENE = `
	const scene = new three.Scene();
	const ground = new three.Mesh(new three.PlaneGeometry(12, 12));
	ground.rotation.x = -Math.PI / 2; ground.static = true; scene.add(ground);
	const box = new three.Mesh(new three.BoxGeometry(1.2, 1.2, 1.2));
	box.position.y = 0.6; box.static = true; scene.add(box);
	three.light.intensity = 0; three.light.ambient = 0.05; three.light.world = [0, 0, 0];
	three.lights.add({ position: [2.6, 3.4, 2.6], range: 14, intensity: 22 });
	three.camera.target.set(0, 0, 0); three.camera.orbit(28, 26, 7);
`;

fn void a_local_light_darkens_the_static_ground_under_a_static_box() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(LOCAL_CONTACT_SCENE);
		defer built.free();
		test::@check(built.ok, "the local contact scene built: %s", built.error);

		three::RunResult off = run.run(`three.lights.shadow = { enabled: false, size: 512 }`);
		defer off.free();
		test::@check(off.ok, "local shadows went off: %s", off.error);
		image::Image unshadowed = renderer.capture()!!;
		defer unshadowed.free();

		three::RunResult on = run.run(`three.lights.shadow = { enabled: true, size: 512, bias: 0, intensity: 1 }`);
		defer on.free();
		test::@check(on.ok, "local shadows went on: %s", on.error);
		image::Image shadowed = renderer.capture()!!;
		defer shadowed.free();

		// The middle of the box's shadow, and a patch of the same plane the box
		// stands too far from to reach.
		uint under_before = luma_at(&unshadowed, 93, 91);
		uint under_after = luma_at(&shadowed, 93, 91);
		uint clear_before = luma_at(&unshadowed, 60, 160);
		uint clear_after = luma_at(&shadowed, 60, 160);
		test::@check(under_before > under_after + 90,
			"the ground under the box went from %d to %d", under_before, under_after);
		test::@check(clear_before == clear_after,
			"and the ground away from it did not move: %d to %d", clear_before, clear_after);

		// The shadow is a patch and not a rim: a lookup that only darkens the few
		// texels where the box meets the plane has lost the shadow just as surely.
		uint darkened = 0;
		for (uint y = 60; y < 110; y++)
		{
			for (uint x = 70; x < 140; x++)
			{
				if (luma_at(&unshadowed, x, y) > luma_at(&shadowed, x, y) + 90) darkened++;
			}
		}
		test::@check(darkened > 150, "the shadow covers %d pixels of plane", darkened);
	};
}

<*
 An area shadow edge is continuous, not four moving slabs.

 Dividing the shadowed picture by the unshadowed one removes the emitter's
 falloff and leaves its visibility. The old four-corner kernel can produce only
 three interior steps; bilinear comparison resolves the edge between texels.
*>
fn void an_area_shadow_has_a_continuous_edge() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const scene = new three.Scene(); three.scene = scene;
			three.light.intensity = 0; three.light.ambient = 0; three.light.world = [0, 0, 0];
			three.lights.shadow = { enabled: false, size: 1024, bias: 0, intensity: 1 };
			const ground = new three.Mesh(new three.PlaneGeometry(14, 14),
				new three.MeshLambertMaterial({ color: 0x909090 }));
			ground.rotation.x = -Math.PI / 2; ground.static = true; scene.add(ground);
			const blocker = new three.Mesh(new three.BoxGeometry(5, 1.5, 1.5),
				new three.MeshLambertMaterial());
			blocker.position.set(0, 1.25, 0); blocker.static = true; scene.add(blocker);
			three.lights.add({ shape: 'square', position: [0, 8, 0], range: 20,
				right: [1, 0, 0], up: [0, 0, -1], width: 6, height: 6,
				color: 0xffffff, intensity: 800 });
			three.camera.lookAt(0, 0, 0); three.camera.orbit(0, 58, 13);
		`);
		defer built.free();
		test::@check(built.ok, "the wide area-shadow scene built: %s", built.error);

		image::Image unshadowed = renderer.capture()!!;
		defer unshadowed.free();
		three::RunResult enabled = run.run(`three.lights.shadow.enabled = true`);
		defer enabled.free();
		test::@check(enabled.ok, "area shadows went on: %s", enabled.error);
		image::Image shadowed = renderer.capture()!!;
		defer shadowed.free();

		bool[25] visibility = {};
		for (uint y = 45; y < 145; y++)
		{
			for (uint x = 30; x < 210; x++)
			{
				uint before = luma_at(&unshadowed, x, y);
				if (before < 30) continue;
				uint after = luma_at(&shadowed, x, y);
				uint bin = math::min(24u, (after * 24u + before / 2u) / before);
				visibility[bin] = true;
			}
		}
		uint interior = 0;
		for (uint bin = 1; bin < 24; bin++) if (visibility[bin]) interior++;
		test::@check(interior >= 7,
			"the area shadow edge resolves only %d interior visibility levels", interior);
	};
}

<*
 An explicit `three.light.shadow.focus` sphere locks the sun shadow box tightly
 regardless of camera movement, survives unrelated shadow setting writes, and
 clears cleanly with `null`.
*>
fn void explicit_shadow_focus_locks_extent_and_survives_camera_turns() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const scene = new three.Scene(); three.scene = scene;
			const ground = new three.Mesh(new three.PlaneGeometry(40, 40),
				new three.MeshLambertMaterial({ color: 0x909090 }));
			ground.rotation.x = -Math.PI / 2; scene.add(ground);
			const box = new three.Mesh(new three.BoxGeometry(1, 2, 1), new three.MeshLambertMaterial());
			box.position.set(0, 1, 0); scene.add(box);
			three.light.set([0.4, 0.85, 0.3], 0.2);
			three.light.shadow = { enabled: true, size: 1024, focus: { center: [0, 0, 0], radius: 3 } };
			three.camera.lookAt(0, 0, 0); three.camera.orbit(0, 45, 18);
		`);
		defer built.free();
		test::@check(built.ok, "focus scene built: %s", built.error);

		renderer.capture()!!.free();
		float extent_a = renderer.pass.shadows.fit_extent;
		test::@check(math::abs(extent_a - 6.0f) < 0.05f,
			"explicit focus radius 3 gives ~6.0 extent, got %f", extent_a);

		// Turning the camera and changing bias must keep the focus sphere intact.
		three::RunResult moved = run.run(`
			three.camera.orbit(110, 30, 22);
			three.light.shadow.bias = 0.001;
			return three.light.shadow.focus;
		`);
		defer moved.free();
		test::@check(moved.ok, "camera turn + bias ran: %s", moved.error);
		test::@check(moved.value.contains(`"radius":3`), "focus persisted across shadow.bias write: %s", moved.value);

		renderer.capture()!!.free();
		float extent_b = renderer.pass.shadows.fit_extent;
		test::@check(math::abs(extent_b - extent_a) < 1e-4f,
			"explicit focus extent held across camera orbit: %f vs %f", extent_b, extent_a);

		three::RunResult cleared = run.run(`three.light.shadow.focus = null; return String(three.light.shadow.focus);`);
		defer cleared.free();
		test::@check(cleared.ok && cleared.value == `"null"`, "focus cleared cleanly: %s", cleared.value);
	};
}

<*
 `three.light.shadow.minCasterTexels` skips rigid buckets whose scaled bounding
 radius falls below the threshold while still drawing larger casters.
*>
fn void min_caster_texels_culls_tiny_rigid_casters() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const scene = new three.Scene(); three.scene = scene;
			const ground = new three.Mesh(new three.PlaneGeometry(20, 20),
				new three.MeshLambertMaterial({ color: 0x909090, castShadow: false }));
			ground.rotation.x = -Math.PI / 2; scene.add(ground);
			const big = new three.Mesh(new three.BoxGeometry(2, 2, 2), new three.MeshLambertMaterial());
			big.position.set(0, 1, 0); scene.add(big);
			const tiny = new three.Mesh(new three.BoxGeometry(0.02, 0.02, 0.02), new three.MeshLambertMaterial());
			tiny.position.set(2, 0.01, 0); scene.add(tiny);
			three.light.set([0.3, 0.9, 0.3], 0.2);
			three.light.shadow = { enabled: true, size: 512, focus: { center: [0, 0, 0], radius: 8 } };
			three.camera.lookAt(0, 0, 0); three.camera.orbit(0, 45, 14);
		`);
		defer built.free();
		test::@check(built.ok, "size cull scene built: %s", built.error);

		renderer.capture()!!.free();
		uint draws_all = renderer.pass.shadows.draws;
		test::@check(draws_all == 2, "both big and tiny boxes draw without threshold, got %d", draws_all);

		three::RunResult culled = run.run(`three.light.shadow.minCasterTexels = 2.0;`);
		defer culled.free();
		test::@check(culled.ok, "minCasterTexels set: %s", culled.error);

		renderer.capture()!!.free();
		uint draws_filtered = renderer.pass.shadows.draws;
		test::@check(draws_filtered == 1, "tiny sub-texel box skipped, leaving 1 caster draw, got %d", draws_filtered);
	};
}

<*
 Preferring 16-bit depth (`prefer_d16`) allocates a D16 shadow atlas when
 supported, halving shadow memory while still darkening shadowed ground.
*>
fn void d16_shadow_profile_halves_atlas_memory() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		renderer.pass.shadow_manager.atlas.prefer_d16 = true;
		three::RunResult built = run.run(`
			const scene = new three.Scene(); three.scene = scene;
			const ground = new three.Mesh(new three.PlaneGeometry(12, 12),
				new three.MeshLambertMaterial({ color: 0x909090, castShadow: false }));
			ground.rotation.x = -Math.PI / 2; scene.add(ground);
			const post = new three.Mesh(new three.BoxGeometry(2, 3, 2), new three.MeshLambertMaterial());
			post.position.set(0, 1.5, 0); scene.add(post);
			three.light.set([0.4, 0.85, 0.3], 0.15);
			three.light.shadow = { enabled: true, size: 1024, focus: { center: [0, 0, 0], radius: 6 } };
			three.camera.lookAt(0, 0, 0); three.camera.orbit(0, 50, 10);
		`);
		defer built.free();
		test::@check(built.ok, "d16 scene built: %s", built.error);

		image::Image shadowed = renderer.capture()!!;
		defer shadowed.free();

		test::@check(renderer.pass.shadow_manager.atlas.bytes_per_texel() == 2,
			"shadow atlas picked 16-bit depth (2 bytes/texel), got %d",
			renderer.pass.shadow_manager.atlas.bytes_per_texel());
		test::@check(renderer.pass.shadow_manager.atlas.bytes() <= 3 * 1024 * 1024,
			"1024x1024 D16 shadow atlas stayed <= 3 MB, got %d", renderer.pass.shadow_manager.atlas.bytes());

		// Also verify the shadow actually darkened the ground next to the post.
		three::RunResult off = run.run(`three.light.shadow.enabled = false;`);
		defer off.free();
		image::Image unshadowed = renderer.capture()!!;
		defer unshadowed.free();
		uint darkened = 0;
		for (uint y = 0; y < shadowed.height; y++)
		{
			for (uint x = 0; x < shadowed.width; x++)
			{
				if (luma_at(&unshadowed, x, y) > luma_at(&shadowed, x, y) + 20) darkened++;
			}
		}
		test::@check(darkened > 200, "D16 shadow map darkened ground (%d pixels)", darkened);
	};
}

<*
 Moving a static group on consecutive frames debounces into single-pass FULL
 (avoiding static-cache copy churn while panning) and re-engages COMBINED once
 the group holds still.
*>
fn void pan_debounce_switches_to_full_while_static_group_moves_then_recaches() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const scene = new three.Scene(); three.scene = scene;
			globalThis.worldRoot = new three.Group();
			scene.add(worldRoot);
			const house = new three.Mesh(new three.BoxGeometry(2, 2, 2), new three.MeshLambertMaterial());
			house.position.set(0, 1, 0); house.static = true; worldRoot.add(house);
			globalThis.mover = new three.Mesh(new three.BoxGeometry(0.6, 1.2, 0.6), new three.MeshLambertMaterial());
			mover.position.set(2, 0.6, 0); worldRoot.add(mover);
			three.light.set([0.3, 0.9, 0.3], 0.2);
			three.light.shadow = { enabled: true, size: 512, focus: { center: [0, 0, 0], radius: 6 } };
			three.camera.lookAt(0, 0, 0); three.camera.orbit(0, 45, 12);
		`);
		defer built.free();
		test::@check(built.ok, "debounce scene built: %s", built.error);

		// Frame 1: builds COMBINED static cache.
		renderer.capture()!!.free();
		test::@check(renderer.pass.shadow_manager.plan == three::SHADOW_PLAN_COMBINED,
			"initial frame uses COMBINED plan");

		// Two consecutive panning frames trigger debounce -> single-pass FULL (0 copied texels).
		run.run(`worldRoot.position.x = 0.2;`).free();
		renderer.capture()!!.free();
		run.run(`worldRoot.position.x = 0.4;`).free();
		renderer.capture()!!.free();
		test::@check(renderer.pass.shadow_manager.plan == three::SHADOW_PLAN_FULL,
			"consecutive pan frames debounced to FULL, got plan %d", renderer.pass.shadow_manager.plan);
		test::@check(renderer.pass.shadow_manager.copied_texels == 0,
			"debounced FULL frame skipped static copy");

		// Holding still re-engages COMBINED and caches static casters again.
		run.run(`mover.position.z = 0.3;`).free();
		renderer.capture()!!.free();
		test::@check(renderer.pass.shadow_manager.plan == three::SHADOW_PLAN_COMBINED,
			"settled frame re-engaged COMBINED, got plan %d", renderer.pass.shadow_manager.plan);
		renderer.capture()!!.free();
		test::@check(renderer.pass.shadows.static_draws == 0,
			"settled frame reused static shadow cache (0 static draws), got %d",
			renderer.pass.shadows.static_draws);
	};
}

<*
 The optional whole-scene far sun cascade (`three.light.shadow.far`) keeps
 distant objects shadowed outside the near focus box, caches its static map
 independently while the near focus moves, and round-trips through JS cleanly.
*>
fn void far_sun_cascade_shadows_distant_objects_and_keeps_static_cache() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const scene = new three.Scene(); three.scene = scene;
			const ground = new three.Mesh(new three.PlaneGeometry(120, 120),
				new three.MeshLambertMaterial({ color: 0xb0b0b0, castShadow: false }));
			ground.rotation.x = -Math.PI / 2;
			ground.static = true;
			scene.add(ground);

			// Near tower at origin and far tower 35 m away (outside radius=8 near box).
			const towerGeo = new three.BoxGeometry(4, 10, 4);
			const mat = new three.MeshLambertMaterial({ color: 0xc0c0c0 });
			const nearTower = new three.Mesh(towerGeo, mat);
			nearTower.position.set(0, 5, 0);
			nearTower.static = true;
			scene.add(nearTower);

			const farTower = new three.Mesh(towerGeo, mat);
			farTower.position.set(35, 5, 0);
			farTower.static = true;
			scene.add(farTower);

			// Light from +X/+Y casts shadow toward -X (onto x = 28..33 beside farTower).
			three.light.set([0.7, 0.7, 0.0], 0.1);
			three.light.shadow = {
				enabled: true,
				size: 512,
				focus: { center: [0, 0, 0], radius: 8, stable: true },
				far: false,
			};
			// Look straight down at the ground next to farTower where its shadow lands.
			three.camera.lookAt(30, 0, 0);
			three.camera.orbit(0, 65, 14);
		`);
		defer built.free();
		test::@check(built.ok, "far cascade scene built: %s", built.error);

		// Without `far`, farTower is outside the radius-8 focus box at origin -> unshadowed.
		image::Image without_far = renderer.capture()!!;
		defer without_far.free();

		// Enable whole-scene far cascade and verify JS round-trip.
		three::RunResult enabled = run.run(`
			three.light.shadow.far = { size: 512, blend: 0.15, minCasterTexels: 1.5 };
			const f = three.light.shadow.far;
			return [f.size, Math.round(f.blend * 100), f.minCasterTexels, three.light.shadow.focus.stable].join(',');
		`);
		defer enabled.free();
		test::@check(enabled.ok && enabled.value == `"512,15,1.5,true"`,
			"far shadow settings round-tripped: %s (%s)", enabled.value, enabled.error);

		image::Image with_far = renderer.capture()!!;
		defer with_far.free();

		test::@check(renderer.pass.shadows.far_live, "far sun cascade is live");
		uint darkened = 0;
		for (uint y = 0; y < with_far.height; y++)
		{
			for (uint x = 0; x < with_far.width; x++)
			{
				if (luma_at(&without_far, x, y) > luma_at(&with_far, x, y) + 25) darkened++;
			}
		}
		test::@check(darkened > 250,
			"far cascade darkened distant ground outside near box (%d pixels)", darkened);

		// Small focus shift inside stable hysteresis slack rebuilds nothing at all.
		run.run(`three.light.shadow.focus = { center: [0.4, 0, 0.2], radius: 8, stable: true };`).free();
		renderer.capture()!!.free();
		test::@check(renderer.pass.shadows.static_draws == 0,
			"stable explicit focus inside slack caused 0 static draws, got %d",
			renderer.pass.shadows.static_draws);

		// A dynamic mover slightly changing Scene.bounds (like a spinning windmill blade)
		// must not invalidate either the near or far static shadow cache.
		run.run(`
			globalThis.blade = new three.Mesh(new three.BoxGeometry(0.5, 4, 0.5), new three.MeshLambertMaterial());
			globalThis.blade.position.set(35, 11.5, 0);
			three.scene.add(globalThis.blade);
		`).free();
		renderer.capture()!!.free();
		run.run(`globalThis.blade.rotation.z = 0.6;`).free();
		renderer.capture()!!.free();
		test::@check(renderer.pass.shadows.static_draws == 0,
			"rotating dynamic blade inside bounds slack caused 0 static draws, got %d",
			renderer.pass.shadows.static_draws);

		// Large focus shift rebuilds ONLY the near cascade (part 0); far cascade (part 1) stays static_valid.
		uint far_at = renderer.pass.shadow_view_set.find({
			three::shadow_identity(renderer.pass.lighting.lights[0], 0), 1, three::ShadowViewKind.DIRECTIONAL
		});
		test::@check(far_at != three::SHADOW_VIEW_NONE, "far cascade view slot exists");
		run.run(`three.light.shadow.focus = { center: [12, 0, 0], radius: 8, stable: true };`).free();
		renderer.capture()!!.free();
		test::@check(renderer.pass.shadow_view_set.views[far_at].static_valid,
			"far cascade stayed cached when near focus moved");
		// Near focus at [12, 0, 0] with r=8 reaches neither tower cleanly or at most 1; far has 2 towers.
		// Key check: static_draws is strictly less than rebuilding both cascades (2 towers in far).
		test::@check(renderer.pass.shadows.static_draws < 2,
			"moving near focus did not re-rasterise far cascade's 2 static towers (static_draws=%d)",
			renderer.pass.shadows.static_draws);

		// Clearing `far` disables it cleanly without dropping primary shadows.
		three::RunResult off = run.run(`three.light.shadow.far = null; return String(three.light.shadow.far);`);
		defer off.free();
		test::@check(off.ok && off.value == `"null"`, "far cleared cleanly: %s", off.value);
		renderer.capture()!!.free();
		test::@check(renderer.pass.shadows.live && !renderer.pass.shadows.far_live,
			"primary sun shadow stayed live after disabling far cascade");
	};
}

<*
 Static casters outside both the camera frustum and the near focus box on frame 1
 must stay in the far cascade's cached static tile rather than baking empty.
*>
fn void far_sun_cascade_shadows_offscreen_static_casters_cached_on_frame_one() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult built = run.run(`
			const scene = new three.Scene(); three.scene = scene;
			const ground = new three.Mesh(new three.PlaneGeometry(140, 140),
				new three.MeshLambertMaterial({ color: 0xb0b0b0, castShadow: false }));
			ground.rotation.x = -Math.PI / 2;
			ground.static = true;
			scene.add(ground);

			const towerGeo = new three.BoxGeometry(4, 10, 4);
			const mat = new three.MeshLambertMaterial({ color: 0xc0c0c0 });
			const nearTower = new three.Mesh(towerGeo, mat);
			nearTower.position.set(0, 5, 0);
			nearTower.static = true;
			scene.add(nearTower);

			const farTower = new three.Mesh(towerGeo, mat);
			farTower.position.set(50, 5, 0);
			farTower.static = true;
			scene.add(farTower);

			three.light.set([0.7, 0.7, 0.0], 0.1);
			three.light.shadow = {
				enabled: true,
				size: 512,
				focus: { center: [0, 0, 0], radius: 8, stable: true },
				far: { size: 512, blend: 0.15 },
			};
			// Frame 1 looks away from farTower so it is outside both camera and near focus.
			three.camera.lookAt(-30, 0, 0);
			three.camera.orbit(0, 45, 12);
		`);
		defer built.free();
		test::@check(built.ok, "offscreen far cascade scene built: %s", built.error);

		renderer.capture()!!.free();
		uint far_at = renderer.pass.shadow_view_set.find({
			three::shadow_identity(renderer.pass.lighting.lights[0], 0), 1, three::ShadowViewKind.DIRECTIONAL
		});
		test::@check(far_at != three::SHADOW_VIEW_NONE, "far cascade view slot exists");
		test::@check(renderer.pass.shadow_view_set.views[far_at].static_valid,
			"far cascade cached static tile on frame 1");

		// Frame 2 turns to the ground beside farTower while keeping the near focus at origin.
		three::RunResult turn = run.run(`
			three.camera.lookAt(45, 0, 0);
			three.camera.orbit(0, 65, 14);
		`);
		defer turn.free();
		test::@check(turn.ok, "turned camera toward distant ground: %s", turn.error);
		image::Image with_far = renderer.capture()!!;
		defer with_far.free();
		test::@check(renderer.pass.shadow_view_set.views[far_at].static_valid,
			"far cascade stayed cached when camera turned");
		test::@check(renderer.pass.shadows.static_draws == 0,
			"turning camera reused frame 1 far cache (0 static draws), got %d",
			renderer.pass.shadows.static_draws);

		three::RunResult off = run.run(`three.light.shadow.far = null;`);
		defer off.free();
		test::@check(off.ok, "disabled far cascade: %s", off.error);
		image::Image without_far = renderer.capture()!!;
		defer without_far.free();

		uint darkened = 0;
		for (uint y = 0; y < with_far.height; y++)
		{
			for (uint x = 0; x < with_far.width; x++)
			{
				if (luma_at(&without_far, x, y) > luma_at(&with_far, x, y) + 25) darkened++;
			}
		}
		test::@check(darkened > 250,
			"frame 1 cached far cascade darkened offscreen distant tower ground (%d pixels)", darkened);
	};
}
