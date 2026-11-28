<*
 Forward+ lighting regressions.

 `c3c test --trust=full --test-filter three_tests::cluster`
*>
module three_tests::cluster;

import three;
import three_tests::device;
import image;
import vk;
import std::core::test;
import std::core::string;

const uint W = 160;
const uint H = 120;

fn void scene(three::Renderer* renderer)
{
	three::AssetId plane = renderer.pass.assets.primitive(&renderer.gpu, three::plane_shape(12, 9))!!;
	renderer.pass.scene.add_mesh(plane, 0);
	renderer.pass.camera.target = { 0, 0, 0 };
	renderer.pass.camera.distance = 7;
	renderer.pass.camera.yaw = 0;
	renderer.pass.camera.pitch = 0;
	renderer.pass.lighting = { .count = 1, .next_light_id = 2, .ambient = 0,
		.lights = { [0] = { .direction = { 0, 0, 1, 0 }, .color = { 0, 0, 0, 0 },
			.meta = { 1, 0xffffffff, 0, 0 } } } };
}

fn void points(three::Renderer* renderer, uint count, bool overlap)
{
	for (uint i = 0; i < count; i++)
	{
		float x = overlap ? 0.0f : ((float)(i % 7) - 3.0f) * 0.7f;
		float y = overlap ? 0.0f : ((float)((i / 7) % 5) - 2.0f) * 0.55f;
		renderer.pass.lighting.lights[i + 1] = {
			.direction = { x, y, 2.0f + (float)(i % 3) * 0.15f, overlap ? 20.0f : 4.5f },
			.color = { 0.018f, 0.014f, 0.011f, 1 },
			.meta = { i + 2, 0xffffffff, 1, 0 },
		};
	}
	renderer.pass.lighting.count = count + 1;
	renderer.pass.lighting.next_light_id = count + 2;
}

fn uint max_rgb_difference(image::Image* a, image::Image* b)
{
	uint largest = 0;
	sz bpp = a.bytes_per_pixel();
	for (sz p = 0; p < a.pixels.len; p += bpp)
	{
		for (sz c = 0; c < 3; c++)
		{
			uint av = (uint)(char)a.pixels[p + c];
			uint bv = (uint)(char)b.pixels[p + c];
			uint difference = av > bv ? av - bv : bv - av;
			if (difference > largest) largest = difference;
		}
	}
	return largest;
}

fn uint max_rgb(image::Image* a)
{
	uint largest = 0;
	sz bpp = a.bytes_per_pixel();
	for (sz p = 0; p < a.pixels.len; p += bpp)
	{
		for (sz c = 0; c < 3; c++) largest = max(largest, (uint)(char)a.pixels[p + c]);
	}
	return largest;
}

fn sz differing_rgb(image::Image* a, image::Image* b)
{
	sz changed = 0;
	sz bpp = a.bytes_per_pixel();
	for (sz p = 0; p < a.pixels.len; p += bpp)
	{
		if (a.pixels[p] != b.pixels[p] || a.pixels[p + 1] != b.pixels[p + 1]
			|| a.pixels[p + 2] != b.pixels[p + 2]) changed++;
	}
	return changed;
}

fn long rgb_sum(image::Image* shot)
{
	long sum = 0;
	sz bpp = shot.bytes_per_pixel();
	for (sz p = 0; p < shot.pixels.len; p += bpp)
	{
		sum += (long)(char)shot.pixels[p];
		sum += (long)(char)shot.pixels[p + 1];
		sum += (long)(char)shot.pixels[p + 2];
	}
	return sum;
}

<*
 A small caster still makes a measurable contact shadow at both ends of a local
 light's useful depth range. The far case uses a LayeredMaterial because its
 generated shading body has a separate copy of the shared lighting template.

 Bias zero exercises the automatic projection-aware offset. Comparing the same
 frame with sampling disabled isolates the shadow from inverse-square
 attenuation and tone mapping.
*>
fn void local_bias_keeps_near_and_far_contact_shadows_in_both_material_templates() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();

	three::RunResult built = runtime.run(`
		const scene = new three.Scene();
		globalThis.contactPlain = new three.MeshLambertMaterial({ color: 0xb8b8b8 });
		globalThis.contactLayered = new three.LayeredMaterial({
			layers: [{ name: 'soil', tint: [0.72, 0.72, 0.72], opacity: 0.35 }]
		});
		globalThis.contactGround = new three.Mesh(new three.PlaneGeometry(18, 18), contactPlain);
		contactGround.rotation.x = -Math.PI / 2; scene.add(contactGround);
		globalThis.contactCaster = new three.Mesh(new three.BoxGeometry(0.7, 0.7, 0.7),
			new three.MeshLambertMaterial({ color: 0x909090 }));
		contactCaster.position.set(0, 0.35, 0); scene.add(contactCaster);
		three.light.intensity = 0; three.light.ambient = 0;
		globalThis.contactLamp = three.lights.add({ shape: 'spot', position: [2, 3, 1],
			direction: [-2, -3, -1], range: 30, innerAngle: 0.75, outerAngle: 1.05,
			intensity: 80 });
		globalThis.contactPoint = three.lights.add({ position: [6, 12, 3], range: 30, intensity: 0 });
		globalThis.contactArea = three.lights.add({ shape: 'rectangle', position: [4, 8, 2],
			right: [1, 0, 0], up: [0, 0, -1], width: 0.75, height: 0.75,
			range: 30, intensity: 0 });
		three.lights.shadow = { enabled: true, size: 512, bias: 0, intensity: 1 };
		three.camera.target.set(0, 0, 0); three.camera.orbit(28, 24, 8);
	`);
	defer built.free();
	test::@check(built.ok, "the local contact-shadow scene built: %s", built.error);

	String[4] setup = {
		`contactGround.material=contactPlain;contactPoint.intensity=0;contactArea.intensity=0;contactLamp.intensity=80`,
		`contactGround.material=contactLayered;contactPoint.intensity=0;contactArea.intensity=0;
		 three.lights.remove(contactLamp);contactLamp=three.lights.add({shape:'spot',position:[6,12,3],
		 direction:[-6,-12,-3],range:30,innerAngle:0.75,outerAngle:1.05,intensity:1280})`,
		`contactGround.material=contactPlain;contactLamp.intensity=0;contactArea.intensity=0;contactPoint.intensity=1280`,
		`contactGround.material=contactPlain;contactLamp.intensity=0;contactPoint.intensity=0;contactArea.intensity=700`,
	};
	String[4] distance = { "near spot", "far spot", "far point", "area" };
	for (uint i = 0; i < 4; i++)
	{
		three::RunResult placed = runtime.run(setup[i]);
		defer placed.free();
		test::@check(placed.ok, "the %s contact-shadow case was placed: %s", distance[i], placed.error);
		image::Image shadowed = renderer.capture()!!;
		defer shadowed.free();
		three::RunResult off = runtime.run(`three.lights.shadow.enabled=false`);
		defer off.free();
		test::@check(off.ok, "local shadows were disabled: %s", off.error);
		image::Image open = renderer.capture()!!;
		defer open.free();
		long darkening = rgb_sum(&open) - rgb_sum(&shadowed);
		sz changed = differing_rgb(&open, &shadowed);
		test::@check(changed > 20,
			"the %s local shadow changes receiver pixels, got %d", distance[i], changed);
		test::@check(darkening > 600,
			"the %s local contact shadow measurably darkens the receiver, got %d", distance[i], darkening);
		three::RunResult on = runtime.run(`three.lights.shadow.enabled=true;contactCaster.visible=false`);
		defer on.free();
		test::@check(on.ok, "local shadows were restored: %s", on.error);
		image::Image bare_shadowed = renderer.capture()!!;
		defer bare_shadowed.free();
		three::RunResult bare_off = runtime.run(`three.lights.shadow.enabled=false`);
		defer bare_off.free();
		test::@check(bare_off.ok, "the bare receiver's shadows were disabled: %s", bare_off.error);
		image::Image bare_open = renderer.capture()!!;
		defer bare_open.free();
		test::@check(max_rgb_difference(&bare_shadowed, &bare_open) <= 1,
			"the %s bare receiver does not self-shadow (largest channel error %d)",
			distance[i], max_rgb_difference(&bare_shadowed, &bare_open));
		three::RunResult restore = runtime.run(`three.lights.shadow.enabled=true;contactCaster.visible=true`);
		defer restore.free();
		test::@check(restore.ok, "the contact caster was restored: %s", restore.error);
	}
}

<*
 Static caching changes how depth is assembled, not the image. Reclassifying the
 same caster as dynamic must therefore leave every receiver pixel unchanged.
*>
fn void cached_and_dynamic_local_contact_shadows_are_identical() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();
	three::RunResult built = runtime.run(`
		const scene = new three.Scene();
		const ground = new three.Mesh(new three.PlaneGeometry(12, 12));
		ground.rotation.x = -Math.PI / 2; ground.static = true; scene.add(ground);
		globalThis.cacheContact = new three.Mesh(new three.BoxGeometry(0.8, 0.8, 0.8));
		cacheContact.position.y = 0.4; cacheContact.static = true; scene.add(cacheContact);
		three.light.intensity = 0; three.light.ambient = 0;
		three.lights.add({ shape: 'spot', position: [3, 7, 2], direction: [-3, -7, -2],
			range: 18, innerAngle: 0.7, outerAngle: 1.0, intensity: 420 });
		three.lights.shadow = { enabled: true, size: 512, bias: 0, intensity: 1 };
		three.camera.target.set(0, 0, 0); three.camera.orbit(32, 22, 7);
	`);
	defer built.free();
	test::@check(built.ok, "the cache-equivalence scene built: %s", built.error);
	renderer.capture()!!.free();
	image::Image cached = renderer.capture()!!;
	defer cached.free();
	three::RunResult dynamic = runtime.run(`cacheContact.static=false`);
	defer dynamic.free();
	test::@check(dynamic.ok, "the caster became dynamic: %s", dynamic.error);
	image::Image overlaid = renderer.capture()!!;
	defer overlaid.free();
	test::@check(differing_rgb(&cached, &overlaid) == 0,
		"cached and dynamic local contact shadows are byte-identical");
}

fn void clustered_matches_the_all_light_oracle_past_eight_and_at_edges() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	scene(renderer);
	points(renderer, 31, false);
	// A rotated view exercises clip-plane extraction rather than a world-axis
	// projected-radius shortcut. The spread reaches both screen edges and several
	// logarithmic depth slices.
	renderer.pass.camera.yaw = 37;
	renderer.pass.camera.pitch = 13;
	renderer.pass.cluster_bruteforce = true;
	image::Image reference = renderer.capture()!!;
	defer reference.free();
	renderer.pass.cluster_bruteforce = false;
	image::Image clustered = renderer.capture()!!;
	defer clustered.free();
	test::@check(max_rgb_difference(&reference, &clustered) <= 2,
		"31 clustered lights match the all-light image (largest channel error %d)",
		max_rgb_difference(&reference, &clustered));
}

<*
 Screen rows and clip-space Y run in opposite numeric directions under the
 geometry pass's negative-height viewport. Small lights above and below centre
 catch a cluster builder that mirrors them vertically. Both surface templates
 read the same cluster lists and must match the all-light oracle.
*>
fn void asymmetric_vertical_clusters_match_both_material_oracles() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();
	three::RunResult built = runtime.run(`
		const scene=new three.Scene();
		globalThis.clusterPlain=new three.MeshLambertMaterial({color:0xffffff});
		globalThis.clusterLayered=new three.LayeredMaterial({
			layers:[{name:'base',tint:[1,1,1],opacity:1}]
		});
		globalThis.clusterPlane=new three.Mesh(new three.PlaneGeometry(10,8),clusterPlain);
		scene.add(clusterPlane);
		three.light.intensity=0;three.light.ambient=0;
		three.lights.add({position:[-2.5,2.7,1],range:2.2,color:0xff3010,intensity:8});
		three.lights.add({position:[2.5,-2.7,1],range:2.2,color:0x1030ff,intensity:8});
		three.camera.target.set(0,0,0);three.camera.orbit(0,0,7);
	`);
	defer built.free();
	test::@check(built.ok, "the asymmetric cluster scene built: %s", built.error);

	String[2] materials = { "clusterPlain", "clusterLayered" };
	foreach (name : materials)
	{
		three::RunResult selected = runtime.run(
			string::tformat("clusterPlane.material=%s", name));
		defer selected.free();
		test::@check(selected.ok, "%s was selected: %s", name, selected.error);
		renderer.pass.cluster_bruteforce = true;
		image::Image reference = renderer.capture()!!;
		defer reference.free();
		renderer.pass.cluster_bruteforce = false;
		image::Image clustered = renderer.capture()!!;
		defer clustered.free();
		test::@check(max_rgb_difference(&reference, &clustered) <= 2,
			"%s oracle differs by %d", name,
			max_rgb_difference(&reference, &clustered));
	}
}

// The frame blocks the last capture drew with: the main view's, then the extras'.
fn three::FrameBlock* last_frame_blocks(three::Renderer* renderer, bool extra = false)
{
	uint slot = (renderer.frames.slot + three::MAX_FRAMES_IN_FLIGHT - 1) % three::MAX_FRAMES_IN_FLIGHT;
	three::FrameBlock* blocks = (three::FrameBlock*)renderer.pass.frame_blocks[slot].data();
	return extra ? blocks + 1 : blocks;
}

<*
 A view offset into the target bins its clusters over its own rect, so the grid
 a fragment looks up is the one its pixel fell in.
*>
fn void a_partial_viewport_is_clustered_and_matches_the_all_light_oracle() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	scene(renderer);
	points(renderer, 31, false);
	renderer.pass.camera.yaw = 29;
	renderer.pass.camera.pitch = -11;
	renderer.pass.view_rect = { 0.15, 0.1, 0.7, 0.8 };
	renderer.pass.cluster_bruteforce = true;
	image::Image reference = renderer.capture()!!;
	defer reference.free();
	renderer.pass.cluster_bruteforce = false;
	image::Image partial = renderer.capture()!!;
	defer partial.free();
	test::@check(last_frame_blocks(renderer).cluster_grid[3] > 0, "the partial view fell back to every light");
	test::@check(max_rgb_difference(&reference, &partial) <= 2,
		"a partial viewport's clusters match the all-light image (largest channel error %d)",
		max_rgb_difference(&reference, &partial));
}

<*
 A stereo pair: the main camera over the left half and a turned one over the
 right, each with clusters of its own.
*>
fn void a_stereo_pair_matches_the_all_light_oracle() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	scene(renderer);
	points(renderer, 31, false);
	renderer.pass.camera.yaw = 29;
	renderer.pass.camera.pitch = -11;
	three::Camera right = renderer.pass.camera;
	right.yaw = 41;
	renderer.pass.view_rect = { 0, 0, 0.5f, 1 };
	three::SceneView[1] views = { { .camera = right, .rect = { 0.5f, 0, 0.5f, 1 } } };
	renderer.pass.set_extra_views(views[..]);
	renderer.pass.cluster_bruteforce = true;
	image::Image reference = renderer.capture()!!;
	defer reference.free();
	renderer.pass.cluster_bruteforce = false;
	image::Image clustered = renderer.capture()!!;
	defer clustered.free();
	test::@check(last_frame_blocks(renderer).cluster_grid[3] > 0, "the left eye fell back to every light");
	test::@check(last_frame_blocks(renderer, extra: true).cluster_grid[3] > 0, "the right eye fell back to every light");
	test::@check(max_rgb_difference(&reference, &clustered) <= 2,
		"both eyes' clusters match the all-light image (largest channel error %d)",
		max_rgb_difference(&reference, &clustered));
}

fn void cluster_overflow_falls_back_instead_of_dropping_lights() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	scene(renderer);
	points(renderer, 80, true);
	renderer.pass.cluster_bruteforce = true;
	image::Image reference = renderer.capture()!!;
	defer reference.free();
	renderer.pass.cluster_bruteforce = false;
	image::Image clustered = renderer.capture()!!;
	defer clustered.free();
	test::@check(max_rgb_difference(&reference, &clustered) <= 2,
		"overflow uses the all-light fallback (largest channel error %d)",
		max_rgb_difference(&reference, &clustered));
	// The host-visible count is collected when this frame slot is reused.
	image::Image advance0 = renderer.capture()!!;
	advance0.free();
	image::Image advance1 = renderer.capture()!!;
	advance1.free();
	test::@check(renderer.pass.stats().cluster_overflow > 0, "overflow is explicit in stats");
}


fn void unchanged_cluster_inputs_are_reused_per_frame_slot() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	scene(renderer);
	points(renderer, 12, false);

	// Populate both frames in flight, then revisit both slots with only values
	// consumed by fragment shading changed.
	renderer.capture()!!.free();
	renderer.capture()!!.free();
	uint populated = renderer.pass.cluster_dispatches;
	renderer.pass.lighting.lights[1].color[0] *= 2;
	renderer.pass.lighting.lights[1].meta[3] ^= 0x10000;
	renderer.capture()!!.free();
	renderer.capture()!!.free();
	test::@check(renderer.pass.cluster_dispatches == populated,
		"colour and shadow metadata reuse both slots' cluster lists");
}

fn void cluster_bounds_type_and_camera_changes_invalidate_each_slot() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	scene(renderer);
	points(renderer, 12, false);
	renderer.capture()!!.free();
	renderer.capture()!!.free();
	uint dispatches = renderer.pass.cluster_dispatches;

	renderer.pass.lighting.lights[1].direction[3] += 1;
	renderer.capture()!!.free();
	renderer.capture()!!.free();
	test::@check(renderer.pass.cluster_dispatches == dispatches + 2,
		"changed light bounds invalidate both frame slots");
	dispatches += 2;

	renderer.pass.lighting.lights[1].meta[2] = 2;
	renderer.capture()!!.free();
	renderer.capture()!!.free();
	test::@check(renderer.pass.cluster_dispatches == dispatches + 2,
		"changed light type invalidates both frame slots");
	dispatches += 2;

	renderer.pass.camera.yaw += 3;
	renderer.capture()!!.free();
	renderer.capture()!!.free();
	test::@check(renderer.pass.cluster_dispatches == dispatches + 2,
		"changed camera invalidates both frame slots");
}

fn uint centre_green(image::Image* shot)
{
	sz at = ((sz)(shot.height / 2) * shot.width + shot.width / 2) * shot.bytes_per_pixel();
	return (uint)(char)shot.pixels[at + 1];
}

fn uint centre_alpha(image::Image* shot)
{
	sz at = ((sz)(shot.height / 2) * shot.width + shot.width / 2) * shot.bytes_per_pixel();
	return (uint)(char)shot.pixels[at + 3];
}

fn void rectangle_disk_and_spot_are_not_point_fallbacks() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	scene(renderer);
	three::Light area = { .direction = { 0, 0, 2, 12 }, .color = { 0.5, 1, 0.5, 180 },
		.area_right = { 1, 0, 0, 2 }, .area_up = { 0, 1, 0, 1 },
		.meta = { 2, 0xffffffff, 2, 0 } };
	renderer.pass.lighting.lights[1] = area;
	renderer.pass.lighting.count = 2;
	image::Image rectangle = renderer.capture()!!;
	defer rectangle.free();
	renderer.pass.ambient_occlusion.apply({ .enabled = true, .radius = 1, .intensity = 1, .bias = 0.02 });
	image::Image occluded = renderer.capture()!!;
	defer occluded.free();
	test::@check(centre_green(&rectangle) == centre_green(&occluded),
		"AO does not multiply direct area illumination");
	test::@check(centre_alpha(&rectangle) == 255 && centre_alpha(&occluded) == 255,
		"area lighting and AO preserve material alpha");
	renderer.pass.ambient_occlusion.apply(three::DEFAULT_AMBIENT_OCCLUSION);
	renderer.pass.lighting.lights[1].meta[2] = 3;
	image::Image disk = renderer.capture()!!;
	defer disk.free();
	test::@check(centre_green(&rectangle) > 20 && centre_green(&disk) > 20,
		"both finite emitters illuminate the receiving face");
	test::@check(max_rgb_difference(&rectangle, &disk) > 0,
		"disk integration is not the rectangle or a point-light fallback");

	three::Light spot = { .direction = { 0, 0, 2, 10 }, .color = { 1, 1, 1, 20 },
		.area_right = { 0, 0, -1, 0.8 }, .area_up = { 0, 0, 0, 0.95 },
		.meta = { 2, 0xffffffff, 4, 0 } };
	renderer.pass.lighting.lights[1] = spot;
	image::Image aimed = renderer.capture()!!;
	defer aimed.free();
	renderer.pass.lighting.lights[1].area_right[2] = 1;
	image::Image away = renderer.capture()!!;
	defer away.free();
	test::@check(centre_green(&aimed) > centre_green(&away) + 10,
		"the spot cone direction gates illumination");
}

<*
 The combined area-light walk used by standard shading agrees with the two
 single-lobe walks exposed to custom bodies. Head-on near and far views exercise
 emitter distance across the plane; the oblique view exercises the GGX lobe at
 grazing angles.
*>
fn void combined_area_lobes_match_the_separate_helpers_across_views() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();

	three::RunResult built = runtime.run(`
		const scene = new three.Scene();
		globalThis.combined = new three.MeshLambertMaterial({
			color: 0xb07040, roughness: 0.3, metalness: 0.4, reflectance: 0.8
		});
		globalThis.separate = new three.ShaderMaterial({
			color: 0xb07040, roughness: 0.3, metalness: 0.4, reflectance: 0.8,
			fragment: "fn float3 shade(Surface s) { return s.albedo * lambert(s, s.normal) * (1.0 - s.metalness) + specular(s); }"
		});
		globalThis.areaPlane = new three.Mesh(new three.PlaneGeometry(12, 9), combined);
		scene.add(areaPlane);
		three.light.intensity = 0;
		three.light.ambient = 0;
		three.lights.add({ shape: 'rectangle', position: [0, 0, 2.5], range: 30,
			right: [1, 0, 0], up: [0, 1, 0], width: 4, height: 2,
			color: [0.7, 0.9, 1.0], intensity: 220 });
		three.camera.target.set(0, 0, 0);
	`);
	defer built.free();
	test::@check(built.ok, "the area comparison scene built: %s", built.error);

	float[3] yaw = { 0, 76, 0 };
	float[3] distance = { 3.5, 8, 20 };
	String[3] view = { "near", "grazing", "far" };
	for (uint i = 0; i < 3; i++)
	{
		renderer.pass.camera.yaw = yaw[i];
		renderer.pass.camera.pitch = 0;
		renderer.pass.camera.distance = distance[i];

		three::RunResult use_combined = runtime.run(`areaPlane.material = combined`);
		defer use_combined.free();
		test::@check(use_combined.ok, "the combined material was selected: %s", use_combined.error);
		image::Image standard = renderer.capture()!!;
		defer standard.free();

		three::RunResult use_separate = runtime.run(`areaPlane.material = separate`);
		defer use_separate.free();
		test::@check(use_separate.ok, "the separate helpers were selected: %s", use_separate.error);
		image::Image helpers = renderer.capture()!!;
		defer helpers.free();

		test::@check(
			max_rgb_difference(&standard, &helpers) <= 1,
			"the %s view differs by at most one channel level, got %d",
			view[i], max_rgb_difference(&standard, &helpers)
		);
	}
}

fn double mean_rgb_difference(image::Image* a, image::Image* b)
{
	long total = 0;
	sz bpp = a.bytes_per_pixel();
	sz channels = 0;
	for (sz p = 0; p < a.pixels.len; p += bpp)
	{
		for (sz c = 0; c < 3; c++)
		{
			int av = (int)(uint)(char)a.pixels[p + c];
			int bv = (int)(uint)(char)b.pixels[p + c];
			total += (long)(av > bv ? av - bv : bv - av);
			channels++;
		}
	}
	return channels == 0 ? 0.0 : (double)total / (double)channels;
}

<*
 The fitted area-light integration answers what the numeric one answers.

 `three.pass.area_reference` swaps the two in one build, so this is the same
 frame twice rather than two builds compared by hand — which is also how the bake
 keeps the numeric answer while the frame uses the fit.

 The tolerances are what the approximation is worth rather than what it happened
 to score: the fit is a few percent off ground truth, so a mean of a couple of
 8-bit levels over a lit plane is the right order and half a level would be
 asserting that an approximation is not one. Measured 2.7, 1.2 and 1.0 levels
 with a worst pixel of 32, at the terminator where the fit's horizon term is
 weakest. Total energy is the claim that matters for a scene — the fit must not
 change how bright the frame is — and 3% is tighter than any per-pixel number;
 the three views come out at 1.2%, 0.8% and 1.2%.

 The grazing view is here for the two failures that would not show head-on: a
 horizon artefact on the far half of the plane, and a specular streak where the
 lobe is widest.
*>
fn void the_fitted_area_lights_match_the_numeric_integration() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();

	three::RunResult built = runtime.run(`
		const scene = new three.Scene();
		scene.add(new three.Mesh(new three.PlaneGeometry(12, 9), new three.MeshLambertMaterial({
			color: 0xb07040, roughness: 0.3, metalness: 0.4, reflectance: 0.8
		})));
		three.light.intensity = 0;
		three.light.ambient = 0;
		three.lights.add({ shape: 'rectangle', position: [-2.2, 0, 2.5], range: 30,
			right: [1, 0, 0], up: [0, 1, 0], width: 3, height: 1.6,
			color: [1.0, 0.9, 0.8], intensity: 200 });
		three.lights.add({ shape: 'disk', position: [2.4, 0.4, 2.0], range: 30,
			right: [1, 0, 0], up: [0, 1, 0], width: 2.2, height: 2.2,
			color: [0.7, 0.9, 1.0], intensity: 200 });
		three.camera.target.set(0, 0, 0);
	`);
	defer built.free();
	test::@check(built.ok, "the rectangle-and-disk scene built: %s", built.error);

	float[3] yaw = { 0, 74, 0 };
	float[3] distance = { 4.5, 8, 16 };
	String[3] view = { "near", "grazing", "far" };
	for (uint i = 0; i < 3; i++)
	{
		renderer.pass.camera.yaw = yaw[i];
		renderer.pass.camera.pitch = 0;
		renderer.pass.camera.distance = distance[i];

		renderer.pass.area_reference = false;
		image::Image fitted = renderer.capture()!!;
		defer fitted.free();
		test::@check(renderer.pass.ltc.live, "the fit is on the device");

		renderer.pass.area_reference = true;
		image::Image numeric = renderer.capture()!!;
		defer numeric.free();

		test::@check(differing_rgb(&fitted, &numeric) > 0,
			"the %s view is actually integrated two different ways", view[i]);
		double mean = mean_rgb_difference(&fitted, &numeric);
		test::@check(mean < 3.5,
			"the %s view differs by %.2f channel levels on average", view[i], mean);
		test::@check(max_rgb_difference(&fitted, &numeric) < 48,
			"and by at most %d anywhere", max_rgb_difference(&fitted, &numeric));
		long lit = rgb_sum(&numeric);
		double energy = lit == 0 ? 0.0 : (double)(rgb_sum(&fitted) - lit) / (double)lit;
		test::@check(lit > 0 && energy > -0.03 && energy < 0.03,
			"and carries %.3f of the numeric frame's energy", 1.0 + energy);
	}

	renderer.pass.area_reference = false;
}

<*
 A wide emitter close to what it lights, where the horizon runs through it.

 The test above looks at two emitters small enough in the sky that any horizon
 term is nearly right. This one is the case that separated a real clip from the
 sphere approximation that used to stand in for one: a disk wider than its own
 height above the plane, so most of the surface sees it at a grazing angle and
 the far half sees only part of it. Measured against the numeric integration the
 approximation ran 1.7x bright there and fell to zero where a wide emitter still
 has half of itself above the horizon; the clip holds the frame's energy to a
 fraction of a percent.
*>
fn void a_wide_area_light_agrees_with_the_numeric_integration_at_grazing_angles() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();

	three::RunResult built = runtime.run(`
		const scene = new three.Scene();
		scene.add(new three.Mesh(new three.PlaneGeometry(80, 60), new three.MeshLambertMaterial({
			color: 0x909090, roughness: 0.9, metalness: 0, reflectance: 0
		})));
		three.light.intensity = 0;
		three.light.ambient = 0;
		// A disk 8.8 across, 8 out from the plane: small enough in the sky at the
		// edges of the frame that the numeric integration is still a yardstick,
		// wide enough near the middle that the horizon term has to be right.
		three.lights.add({ shape: 'disk', position: [0, 0, 8], range: 200,
			right: [1, 0, 0], up: [0, 1, 0], width: 8.8, height: 8.8,
			color: [1.0, 0.95, 0.9], intensity: 4000 });
		three.camera.target.set(0, 0, 0);
	`);
	defer built.free();
	test::@check(built.ok, "the wide-emitter scene built: %s", built.error);

	float[2] yaw = { 0, 62 };
	float[2] distance = { 40, 46 };
	String[2] view = { "head-on", "grazing" };
	for (uint i = 0; i < 2; i++)
	{
		renderer.pass.camera.yaw = yaw[i];
		renderer.pass.camera.pitch = 0;
		renderer.pass.camera.distance = distance[i];

		renderer.pass.area_reference = false;
		image::Image fitted = renderer.capture()!!;
		defer fitted.free();
		test::@check(renderer.pass.ltc.live, "the fit is on the device");

		renderer.pass.area_reference = true;
		image::Image numeric = renderer.capture()!!;
		defer numeric.free();

		double mean = mean_rgb_difference(&fitted, &numeric);
		test::@check(mean < 2.0,
			"the %s view differs by %.2f channel levels on average", view[i], mean);
		long lit = rgb_sum(&numeric);
		double energy = lit == 0 ? 0.0 : (double)(rgb_sum(&fitted) - lit) / (double)lit;
		test::@check(lit > 0 && energy > -0.02 && energy < 0.02,
			"the %s view carries %.3f of the numeric frame's energy", view[i], 1.0 + energy);
	}

	renderer.pass.area_reference = false;
}

fn void a_held_light_tracks_its_stable_id_across_remove() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();
	three::RunResult result = runtime.run(`
		const first = three.lights.add({position:[1,0,0],range:4,color:0xff0000});
		const held = three.lights.add({position:[2,0,0],range:4,color:0x00ff00});
		three.lights.remove(first);
		held.intensity = 7;
		return [held.index, held.position.x, held.intensity, three.lights[1].color];
	`);
	defer result.free();
	test::@check(result.ok, "stable handle script succeeds: %s", result.error);
	test::@check(result.value == `[1,2,7,[0,1,0]]`, "held handle follows its light, got %s", result.value);
}

fn void shadow_update_budget_defers_new_work_but_keeps_valid_cache() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	device::reserve_sun_shadow_pages(renderer);
	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();
	three::RunResult built = runtime.run(`
		const scene=new three.Scene();
		const ground=new three.Mesh(new three.PlaneGeometry(12,12));
		ground.rotation.x=-Math.PI/2;ground.static=true;scene.add(ground);
		const box=new three.Mesh(new three.BoxGeometry(2,2,2));box.position.set(0,2.4,0);box.static=true;scene.add(box);
		three.light.set([0.12,1,0.12],0.2);three.camera.frameAll();three.camera.orbit(0,1,three.camera.distance*0.85);
	`);
	defer built.free();
	test::@check(built.ok, "the budget shadow scene built: %s", built.error);
	image::Image open = renderer.capture()!!;
	defer open.free();
	three::RunResult deferred = runtime.run(`three.light.shadow=true;three.shadows.budget={maxUpdates:0}`);
	defer deferred.free();
	image::Image no_update = renderer.capture()!!;
	defer no_update.free();
	test::@check(differing_rgb(&open,&no_update)==0, "an unscheduled new view shades as unshadowed");
	three::RunResult restored = runtime.run(`three.shadows.budget={maxUpdates:64}`);
	defer restored.free();
	image::Image updated = renderer.capture()!!;
	defer updated.free();
	test::@check(differing_rgb(&open,&updated)>50, "restoring update budget renders the shadow");
	three::RunResult frozen = runtime.run(`three.shadows.budget={maxUpdates:0}`);
	defer frozen.free();
	image::Image cached = renderer.capture()!!;
	defer cached.free();
	test::@check(differing_rgb(&updated,&cached)==0, "a valid cached view costs no update budget");
}

fn void a_deferred_combined_view_keeps_its_last_complete_depth() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();
	three::RunResult built = runtime.run(`
		const scene = new three.Scene();
		const floor = new three.Mesh(new three.PlaneGeometry(12, 12));
		floor.rotation.x = -Math.PI / 2; floor.static = true; scene.add(floor);
		const wall = new three.Mesh(new three.BoxGeometry(2, 2, 2));
		wall.position.y = 1; wall.static = true; scene.add(wall);
		globalThis.deferredMover = new three.Mesh(new three.BoxGeometry(1, 1, 1));
		scene.add(deferredMover);
		three.light.set([.2, 1, .1], .2);
		three.lights.add({ position: [3, 3, 2], range: 12, intensity: 20 });
		three.light.shadow = { enabled: true, size: 1024, follow: false, distance: 20 };
		three.lights.shadow = { enabled: true, size: 256 };
		three.camera.target.set(0, 0, 0); three.camera.orbit(35, 18, 10);
	`);
	defer built.free();
	test::@check(built.ok, "the mixed cached-shadow scene built: %s", built.error);
	renderer.capture()!!.free();
	renderer.capture()!!.free();

	three::RunResult limited = runtime.run(`
		three.light.direction = [.6, 1, .2];
		deferredMover.position.x = .5;
		three.shadows.budget = { maxUpdates: 64, maxUpdateTexels: 2097152 };
	`);
	defer limited.free();
	test::@check(limited.ok, "the sun rebuild budget was set: %s", limited.error);
	renderer.capture()!!.free();
	test::@check(renderer.pass.stats().shadow_deferred >= 1,
		"the sun rebuild defers each affected point-light face");

	uint slot = renderer.pass.shadow_manager.frame_slot;
	uint local = three::SHADOW_VIEW_NONE;
	uint point_id = renderer.pass.lighting.lights[1].meta[0];
	for (uint at = 0; at < renderer.pass.shadow_view_set.count; at++)
	{
		three::ShadowView* view = &renderer.pass.shadow_view_set.views[at];
		if (view.live && view.key.light == point_id && renderer.pass.shadow_manager.overlay[at]
			&& !renderer.pass.shadow_manager.scheduled[at])
		{
			local = renderer.pass.shadow_manager.gpu_indices[at];
			break;
		}
	}
	three::ShadowGpuView* uploaded = (three::ShadowGpuView*)renderer.pass.shadow_view_buffers[slot].data();
	test::@check(local != three::SHADOW_VIEW_NONE && uploaded[local].params[3] > 0,
		"a deferred affected local view retains its complete live shadow");
}

fn void moving_one_local_light_invalidates_only_its_six_cached_views() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();
	three::RunResult built = runtime.run(`
		const scene=new three.Scene();
		const ground=new three.Mesh(new three.PlaneGeometry(14,14));
		ground.rotation.x=-Math.PI/2;ground.static=true;scene.add(ground);
		const box=new three.Mesh(new three.BoxGeometry(2,2,2));
		box.position.set(0,1.5,0);box.static=true;scene.add(box);
		three.light.intensity=0;
		three.lights.shadow={enabled:true,size:256};
		globalThis.cacheLampA=three.lights.add({position:[-2,4,1],range:10,intensity:18});
		globalThis.cacheLampB=three.lights.add({position:[2,4,1],range:10,intensity:18});
		three.camera.frameAll();
	`);
	defer built.free();
	test::@check(built.ok, "the local-light cache scene built: %s", built.error);
	image::Image warm = renderer.capture()!!;
	warm.free();
	test::@check(renderer.pass.stats().shadow_updates == 12,
		"warming two point lights updates twelve cube faces");
	image::Image cached = renderer.capture()!!;
	cached.free();
	test::@check(renderer.pass.stats().shadow_updates == 0,
		"both unchanged local lights remain cached");
	three::RunResult moved = runtime.run(`cacheLampA.position.x=-1.5`);
	defer moved.free();
	test::@check(moved.ok, "moving one local light succeeds: %s", moved.error);
	image::Image changed = renderer.capture()!!;
	changed.free();
	test::@check(renderer.pass.stats().shadow_updates == 6,
		"moving one point light updates its six views while the other stays cached");
}

fn void dynamic_shadow_overlays_only_refresh_views_the_caster_reaches() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();
	three::RunResult built = runtime.run(`
		const scene=new three.Scene();
		const floor=new three.Mesh(new three.PlaneGeometry(16,16));
		floor.rotation.x=-Math.PI/2;floor.static=true;scene.add(floor);
		globalThis.shadowMover=new three.Mesh(new three.BoxGeometry(1,1,1));
		shadowMover.position.set(0,1,0);scene.add(shadowMover);
		three.camera.target.set(0,0,0);three.camera.orbit(35,18,12);
		three.shadows.budget={maxViews:16,maxUpdates:16};
		three.light.set([.2,1,.1],.2);
		three.light.shadow={enabled:true,size:256,follow:false,distance:24};
		three.lights.shadow={enabled:true,size:256};
		three.lights.add({position:[-4,1,0],range:10,intensity:18});
		three.lights.add({shape:'disk',position:[0,6,0],right:[1,0,0],up:[0,0,-1],
			width:2,height:2,range:12,intensity:80});
	`);
	defer built.free();
	test::@check(built.ok, "the mixed per-view shadow scene built: %s", built.error);
	renderer.capture()!!.free();
	renderer.capture()!!.free();

	three::SceneStats stats = renderer.pass.stats();
	test::@check(stats.shadow_views == 8,
		"the directional, point and area lights keep all eight resident views");
	test::@check(stats.shadow_updates == 0,
		"an unchanged rigid caster keeps every dynamic overlay cached");
	test::@check(stats.shadow_update_texels == 0,
		"cached dynamic overlays submit no raster work");

	uint point_id = renderer.pass.lighting.lights[1].meta[0];
	uint point_scheduled = 0;
	uint point_cached = 0;
	for (uint at = 0; at < renderer.pass.shadow_view_set.count; at++)
	{
		three::ShadowView* view = &renderer.pass.shadow_view_set.views[at];
		if (!view.live || view.key.kind != three::ShadowViewKind.POINT || view.key.light != point_id) continue;
		if (renderer.pass.shadow_manager.scheduled[at]) point_scheduled++;
		if (view.live_valid) point_cached++;
	}
	test::@check(point_scheduled == 0, "the reached point-light face remains cached");
	test::@check(point_cached == 6, "the other five point faces retain complete cached depth");

	three::RunResult moved = runtime.run(`shadowMover.position.x=-7`);
	defer moved.free();
	test::@check(moved.ok, "the caster moved between point faces: %s", moved.error);
	image::Image partial = renderer.capture()!!;
	defer partial.free();
	stats = renderer.pass.stats();
	test::@check(stats.shadow_updates == 4,
		"the exited point face adds one cache cleanup to three overlays");
	test::@check(stats.shadow_update_texels == 3 * 256 * 256,
		"a cache-only cleanup adds no rasterized texels");
	point_scheduled = 0;
	uint point_overlaid = 0;
	uint point_cleared = 0;
	for (uint at = 0; at < renderer.pass.shadow_view_set.count; at++)
	{
		three::ShadowView* view = &renderer.pass.shadow_view_set.views[at];
		if (!view.live || view.key.kind != three::ShadowViewKind.POINT || view.key.light != point_id) continue;
		if (renderer.pass.shadow_manager.scheduled[at]) point_scheduled++;
		if (renderer.pass.shadow_manager.overlay[at]) point_overlaid++;
		if (renderer.pass.shadow_manager.scheduled[at] && !renderer.pass.shadow_manager.overlay[at]
			&& !view.live_dynamic) point_cleared++;
	}
	test::@check(point_scheduled == 2 && point_overlaid == 1 && point_cleared == 1,
		"the entered face is overlaid and the exited face is restored from static depth");
	test::@check(renderer.pass.shadow_manager.copied_texels > 0
		&& renderer.pass.shadow_manager.copied_texels < 4 * 256 * 256,
		"the combined update restores bounded rectangles: %d texels",
		renderer.pass.shadow_manager.copied_texels);
	for (uint at = 0; at < renderer.pass.shadow_view_set.count; at++)
	{
		if (!renderer.pass.shadow_view_set.views[at].live) continue;
		renderer.pass.shadow_view_set.views[at].live_valid = false;
		renderer.pass.shadow_view_set.views[at].dynamic_valid = false;
	}
	image::Image full = renderer.capture()!!;
	defer full.free();
	test::@check(max_rgb_difference(&partial, &full) == 0,
		"bounded static-atlas copies match a forced full-tile rebuild");
}

fn void all_dynamic_shadow_tiles_reuse_rigid_casters_and_clear_departures() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();
	three::RunResult built = runtime.run(`
		const scene=new three.Scene();
		globalThis.fullCacheFloor=new three.Mesh(new three.PlaneGeometry(16,16));
		fullCacheFloor.rotation.x=-Math.PI/2;scene.add(fullCacheFloor);
		globalThis.fullCacheMaterial=new three.ShaderMaterial({
			uniforms:{level:.2},
			fragment:'fn float3 shade(Surface s){return float3(s.uniforms.level,s.uniforms.level,s.uniforms.level);}'
		});
		globalThis.fullCacheBox=new three.Mesh(new three.BoxGeometry(1,1,1),fullCacheMaterial);
		fullCacheBox.position.set(0,1,0);scene.add(fullCacheBox);
		three.camera.target.set(0,0,0);three.camera.orbit(35,18,12);
		three.light.intensity=0;
		three.lights.shadow={enabled:true,size:256,maxLocal:1};
		three.lights.add({position:[0,4,0],range:12,intensity:20});
	`);
	defer built.free();
	test::@check(built.ok, "the all-dynamic cache scene built: %s", built.error);
	renderer.capture()!!.free();
	image::Image dim = renderer.capture()!!;
	test::@check(renderer.pass.stats().shadow_updates == 0,
		"unchanged rigid casters reuse every full-map tile");
	three::RunResult shaded = runtime.run(`fullCacheMaterial.uniforms.level=.9`);
	defer shaded.free();
	test::@check(shaded.ok, "the opaque fragment uniform changed: %s", shaded.error);
	image::Image bright = renderer.capture()!!;
	defer dim.free();
	defer bright.free();
	test::@check(renderer.pass.stats().shadow_updates == 0,
		"an opaque fragment-only uniform does not invalidate cached depth");
	test::@check(max_rgb_difference(&dim, &bright) > 0,
		"the fragment-only uniform still changes the rendered surface");

	three::RunResult moved = runtime.run(`fullCacheBox.position.x=30`);
	defer moved.free();
	test::@check(moved.ok, "the rigid caster left the scene: %s", moved.error);
	image::Image partial = renderer.capture()!!;
	defer partial.free();
	test::@check(renderer.pass.stats().shadow_updates > 0,
		"a caster leaving cached views clears their old depth");
	usz updated = 0;
	for (uint at = 0; at < renderer.pass.shadow_view_set.count; at++)
	{
		if (!renderer.pass.shadow_manager.scheduled[at]) continue;
		three::ShadowRect rect = renderer.pass.shadow_manager.update_rects[at];
		updated += (usz)rect.width * rect.height;
		renderer.pass.shadow_view_set.views[at].live_valid = false;
		renderer.pass.shadow_view_set.views[at].dynamic_valid = false;
	}
	test::@check(updated > 0 && updated < 6 * 256 * 256,
		"the departure updates bounded rectangles instead of six whole faces: %d", updated);
	image::Image full = renderer.capture()!!;
	defer full.free();
	test::@check(max_rgb_difference(&partial, &full) == 0,
		"a bounded departure update is pixel-identical to a forced full-tile render");
}

fn void mixed_shadow_cache_stays_admitted_under_a_tight_byte_budget() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();
	three::RunResult built = runtime.run(`
		const scene=new three.Scene();
		const ground=new three.Mesh(new three.PlaneGeometry(14,14));
		ground.rotation.x=-Math.PI/2;ground.static=true;scene.add(ground);
		const box=new three.Mesh(new three.BoxGeometry(2,2,2));
		box.position.set(0,1.5,0);box.static=true;scene.add(box);
		three.camera.frameAll();
		three.shadows.budget={maxBytes:8*1024*1024,maxUpdates:64};
		three.light.shadow={enabled:true,size:1024,follow:false,distance:20};
		three.lights.shadow={enabled:true,size:256};
		three.lights.add({position:[2,4,1],range:10,intensity:18});
	`);
	defer built.free();
	test::@check(built.ok, "the tight-budget mixed shadow scene built: %s", built.error);
	for (uint frame = 0; frame < 3; frame++)
	{
		image::Image shot = renderer.capture()!!;
		shot.free();
		test::@check(renderer.pass.stats().shadow_bytes <= 8 * 1024 * 1024,
			"the shadow atlas stays inside its byte budget");
	}
	three::SceneStats stats = renderer.pass.stats();
	test::@check(stats.shadow_views >= 7,
		"the sun and all six point faces remain admitted under pressure");
	test::@check(stats.shadow_static_draws == 0,
		"warmed static shadows do not thrash and redraw on the third frame");
}

fn void sixty_four_shadow_views_record_without_crossing_the_plan_array() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();
	three::RunResult built = runtime.run(`
		const scene=new three.Scene();
		const ground=new three.Mesh(new three.PlaneGeometry(16,16));
		ground.rotation.x=-Math.PI/2;ground.static=true;scene.add(ground);
		const moving=new three.Mesh(new three.BoxGeometry(1,1,1));
		moving.position.set(0,1,0);scene.add(moving);
		three.camera.frameAll();
		three.shadows.budget={maxViews:64,maxUpdates:64};
		three.light.shadow={enabled:true,size:256,follow:false,distance:20};
		three.lights.shadow={enabled:true,size:256,maxLocal:64};
		for(let i=0;i<10;i++)three.lights.add({
			position:[(i%5-2)*2,3,Math.floor(i/5)*3-1.5],range:12,intensity:8
		});
		for(let i=0;i<3;i++)three.lights.add({
			shape:'spot',position:[(i-1)*3,4,2],direction:[0,-1,-0.4],
			range:12,outerAngle:0.8,innerAngle:0.4,intensity:8
		});
	`);
	defer built.free();
	test::@check(built.ok, "the 64-view boundary scene built: %s", built.error);
	image::Image warm = renderer.capture()!!;
	warm.free();
	test::@check(renderer.pass.stats().shadow_views == 64,
		"one sun, ten point lights and three spots admit exactly 64 views");
	image::Image cached = renderer.capture()!!;
	cached.free();
	three::SceneStats stats = renderer.pass.stats();
	test::@check(stats.shadow_views == 64, "all 64 views remain live on the next frame");
	test::@check(stats.shadow_static_draws == 0,
		"the static half of every view is cached while dynamic draws continue");
}

<*
 The light loop visits the directional lights the host lists besides the sun,
 and more than three falls back to scanning every light rather than dropping one.
*>
fn void the_frame_lists_its_directional_lights() @test
{
	three::MeshPass* pass = mem::new(three::MeshPass);
	defer free(pass);

	// The sun, then point, directional, point, directional.
	uint[5] kinds = { 0, 1, 0, 1, 0 };
	pass.lighting.count = kinds.len;
	foreach (i, kind : kinds) pass.lighting.lights[i].meta[2] = kind;
	uint[4] listed = pass.directional_lights();
	test::@check(listed == (uint[4]) { 3, 2, 4, 0 }, "listed %s", listed);

	pass.lighting.count = 1;
	listed = pass.directional_lights();
	test::@check(listed == (uint[4]) { 1, 0, 0, 0 }, "the sun alone listed %s", listed);

	// Three besides the sun fill the list; a fourth sends the shader to scan them all.
	pass.lighting.count = kinds.len + 1;
	pass.lighting.lights[5].meta[2] = 0;
	listed = pass.directional_lights();
	test::@check(listed == (uint[4]) { 4, 2, 4, 5 }, "three directionals besides the sun listed %s", listed);
	pass.lighting.count = kinds.len + 2;
	pass.lighting.lights[6].meta[2] = 0;
	listed = pass.directional_lights();
	test::@check(listed[0] == 0, "four directionals listed %s instead of scanning", listed);
}

// Point lights alone leave every other feature out of the variant they draw with.
fn void the_frame_names_the_features_it_does_not_use() @test
{
	three::MeshPass* pass = mem::new(three::MeshPass);
	defer free(pass);

	// The sun alone needs no light loop at all.
	pass.lighting.count = 1;
	pass.lighting.lights[0].meta = { 1, three::SHADOW_VIEW_NONE, 0, 0 };
	test::@check(pass.unused_features() == three::SKIP_ALL_FEATURES,
		"the sun alone still used %x", ~pass.unused_features() & three::SKIP_ALL_FEATURES);

	// The sun and one point light: nothing but the loop's point path is in use.
	pass.lighting.count = 2;
	pass.lighting.lights[1].meta = { 2, three::SHADOW_VIEW_NONE, 1, 0 };
	uint point = three::SKIP_ALL_FEATURES & ~three::SKIP_LIGHT_LOOP;
	test::@check(pass.unused_features() == point,
		"a sun and a point light still used %x", ~pass.unused_features() & three::SKIP_ALL_FEATURES);

	// The sun's own shadow view counts as its shadow, not as a local one.
	pass.lighting.lights[0].meta[1] = 0;
	test::@check(pass.unused_features() == (point & ~three::SKIP_SUN_SHADOW),
		"the sun's shadow left %x unused", pass.unused_features());

	pass.lighting.count = 6;
	pass.lighting.lights[2].meta = { 3, three::SHADOW_VIEW_NONE, 4, 0 };
	pass.lighting.lights[3].meta = { 4, 7, 2, 0 };
	pass.lighting.lights[4].meta = { 5, three::SHADOW_VIEW_NONE, 0, 0 };
	pass.lighting.lights[5].meta = { 6, three::SHADOW_VIEW_NONE, 3, three::LIGHT_BAKED };
	uint surface = three::SKIP_ENVIRONMENT | three::SKIP_LIGHTMAPS | three::SKIP_OCCLUSION | three::SKIP_DEBUG_VIEW;
	test::@check(pass.unused_features() == surface,
		"a spot, a shadowed rectangle, a second sun and a baked disk left %x unused", pass.unused_features());

	pass.ambient_occlusion.live = true;
	test::@check(pass.unused_features() == (surface & ~three::SKIP_OCCLUSION), "occlusion did not count");

	pass.debug_view = three::DEBUG_VIEW_SHADOW;
	test::@check(pass.unused_features() == (surface & ~(three::SKIP_OCCLUSION | three::SKIP_DEBUG_VIEW)),
		"debug view did not count");
}

// A variant without the unused features draws the picture the full shader does.
fn void a_lighting_variant_draws_what_the_full_shader_draws() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	defer renderer.pass.feature_variants_disabled = false;
	scene(renderer);
	points(renderer, 12, false);
	renderer.pass.feature_variants_disabled = true;
	image::Image full = renderer.capture()!!;
	defer full.free();
	renderer.pass.feature_variants_disabled = false;
	image::Image variant = renderer.capture()!!;
	defer variant.free();
	test::@check(renderer.pass.skip_features == (three::SKIP_ALL_FEATURES & ~three::SKIP_LIGHT_LOOP),
		"the frame kept %x", renderer.pass.skip_features);
	test::@check(renderer.pass.lit_pipelines.len() > 0, "nothing drew with a variant");
	test::@check(max_rgb_difference(&full, &variant) <= 1,
		"the variant matches the full shader (largest channel error %d)", max_rgb_difference(&full, &variant));
}

// The sun alone draws with no light loop, and the picture is the full shader's.
fn void the_sun_alone_draws_without_the_light_loop() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	defer renderer.pass.feature_variants_disabled = false;
	scene(renderer);
	renderer.pass.lighting.lights[0].direction = { 0.3, 0.5, 1, 0 };
	renderer.pass.lighting.lights[0].color = { 1, 0.9, 0.8, 1 };
	renderer.pass.feature_variants_disabled = true;
	image::Image full = renderer.capture()!!;
	defer full.free();
	renderer.pass.feature_variants_disabled = false;
	image::Image variant = renderer.capture()!!;
	defer variant.free();
	test::@check(max_rgb(&variant) > 64, "the sun lit nothing (brightest channel %d)", max_rgb(&variant));
	test::@check(renderer.pass.lighting.count == 1, "the scene has %d lights", renderer.pass.lighting.count);
	test::@check((renderer.pass.skip_features & three::SKIP_LIGHT_LOOP) != 0, "the frame kept the loop");
	test::@check(max_rgb_difference(&full, &variant) <= 1,
		"the variant matches the full shader (largest channel error %d)", max_rgb_difference(&full, &variant));
}

// The feature bits the pipeline a material draws with this frame left out.
fn uint drawn_skip(three::Renderer* renderer, uint material)
{
	three::MeshPipeline* drawn = renderer.pass.draw_pipeline(material);
	three::CachedPipeline* entry = renderer.pass.pipelines.entry_for(drawn);
	return entry == null ? 0 : entry.state.skip_features;
}

<*
 Every built-in material shares one base pipeline, and the alpha test is each
 one's own: a cut-out still cuts beside a plain material that resolved first,
 with no prepass to cut it instead (the headset's passes).
*>
fn void a_cut_out_cuts_beside_a_plain_material() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	defer renderer.pass.prepass.enabled = true;
	renderer.pass.prepass.enabled = false;
	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();
	three::RunResult built = runtime.run(`
		const scene = new three.Scene();
		scene.background = 0x000000;
		const plain = new three.Mesh(new three.BoxGeometry(.1, .1, .1), new three.MeshLambertMaterial());
		plain.position.set(0, 0, -50);
		scene.add(plain);
		const px = new Uint8Array(64 * 4);
		for (let x = 0; x < 64; x++) px.set([255, 255, 255, x * 4], x * 4);
		const sheet = new three.MeshLambertMaterial({ emissive: 0xffffff, map: new three.DataTexture(px, 64, 1) });
		sheet.alphaTest = 0.5;
		scene.add(new three.Mesh(new three.PlaneGeometry(30, 30), sheet));
		three.camera.target.set(0, 0, 0);
		three.camera.orbit(0, 0, 5);
	`);
	defer built.free();
	test::@check(built.ok, "the scene built: %s", built.error);
	renderer.capture()!!.free();
	image::Image shot = renderer.capture()!!;
	defer shot.free();
	uint lit = 0;
	for (sz p = 0; p < shot.pixels.len; p += 4)
	{
		if (shot.pixels[p] > 128) lit++;
	}
	uint whole = W * H;
	test::@check(lit > whole / 3 && lit < whole * 2 / 3, "%d of %d pixels drew: the cut-out did not cut", lit, whole);
}

// The alpha test is the material's own: compiled out of the pipeline of one whose
// `alpha_test` is zero, which can never discard, and kept for one that can. A
// shader that merely contains a discard loses early depth on a tiler.
fn void only_a_material_with_an_alpha_test_keeps_its_discard() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	scene(renderer);
	image::Image first = renderer.capture()!!;
	first.free();

	three::Material* material = renderer.pass.material(0);
	float was = material.alpha_test;
	defer material.alpha_test = was;

	material.alpha_test = 0;
	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	test::@check((drawn_skip(renderer, 0) & three::SKIP_ALPHA_TEST) != 0,
		"a material with no alpha test still draws through a pipeline that holds the discard");

	material.alpha_test = 0.5f;
	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	test::@check((drawn_skip(renderer, 0) & three::SKIP_ALPHA_TEST) == 0,
		"a material with an alpha test lost its discard");
}

fn void only_a_material_that_can_reflect_keeps_specular() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	scene(renderer);
	renderer.capture()!!.free();

	three::Material* material = renderer.pass.material(0);
	float was_rough = material.one_minus_roughness;
	float was_metal = material.metalness;
	float was_refl = material.reflectance;
	defer
	{
		material.one_minus_roughness = was_rough;
		material.metalness = was_metal;
		material.reflectance = was_refl;
	}

	material.one_minus_roughness = 0.0f;
	material.metalness = 0.0f;
	material.reflectance = 0.0f;
	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	test::@check((drawn_skip(renderer, 0) & three::SKIP_SPECULAR) != 0,
		"a default matte material skips specular");

	material.one_minus_roughness = 0.5f;
	material.reflectance = 0.5f;
	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	test::@check((drawn_skip(renderer, 0) & three::SKIP_SPECULAR) == 0,
		"a glossy dielectric keeps specular");

	material.one_minus_roughness = 0.20f;
	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	test::@check((drawn_skip(renderer, 0) & three::SKIP_SPECULAR) == 0,
		"a satin dielectric (roughness 0.80) keeps specular");

	material.one_minus_roughness = 0.10f;
	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	test::@check((drawn_skip(renderer, 0) & three::SKIP_SPECULAR) != 0,
		"a matte dielectric (roughness 0.90) skips specular");

	material.one_minus_roughness = 0.05f;
	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	test::@check((drawn_skip(renderer, 0) & three::SKIP_SPECULAR) != 0,
		"a very rough dielectric skips specular");

	material.metalness = 0.5f;
	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	test::@check((drawn_skip(renderer, 0) & three::SKIP_SPECULAR) == 0,
		"a metallic material keeps specular");

	uint spec_mat = renderer.pass.create_material(
		&renderer.gpu, &renderer.target,
		"fn float3 shade(Surface s) { return specular(s); }",
		{}
	)!!;
	defer (void)renderer.pass.dispose_material(&renderer.gpu, spec_mat);
	uint matte_mat = renderer.pass.create_material(
		&renderer.gpu, &renderer.target,
		"fn float3 shade(Surface s) { return s.albedo * lambert(s, s.normal); }",
		{}
	)!!;
	defer (void)renderer.pass.dispose_material(&renderer.gpu, matte_mat);

	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	test::@check((drawn_skip(renderer, spec_mat) & three::SKIP_SPECULAR) == 0,
		"a custom fragment calling specular() keeps specular");
	test::@check((drawn_skip(renderer, matte_mat) & three::SKIP_SPECULAR) != 0,
		"a custom lambert-only fragment skips specular");
}

fn void debug_view_toggles_skip_debug_view() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	scene(renderer);
	uint was = renderer.pass.debug_view;
	defer renderer.pass.debug_view = was;

	renderer.pass.debug_view = three::DEBUG_VIEW_OFF;
	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	test::@check((drawn_skip(renderer, 0) & three::SKIP_DEBUG_VIEW) != 0,
		"normal frames compile out debug_view");

	renderer.pass.debug_view = three::DEBUG_VIEW_SHADOW;
	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	test::@check((drawn_skip(renderer, 0) & three::SKIP_DEBUG_VIEW) == 0,
		"enabling a debug view keeps debug_view live");
}

fn void built_in_materials_specialize_relief_stochastic_and_extra_maps() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	scene(renderer);

	uint mat = renderer.pass.create_texture_material(three::NO_TEXTURE)!!;
	defer (void)renderer.pass.dispose_material(&renderer.gpu, mat);

	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	uint plain = drawn_skip(renderer, mat);
	test::@check((plain & three::SKIP_RELIEF) != 0, "plain material skips relief");
	test::@check((plain & three::SKIP_STOCHASTIC) != 0, "plain material skips stochastic");
	test::@check((plain & three::SKIP_EXTRA_MAPS) != 0, "plain material skips extra maps");

	renderer.pass.set_material_stochastic(mat, true)!!;
	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	test::@check((drawn_skip(renderer, mat) & three::SKIP_STOCHASTIC) == 0,
		"stochastic material keeps stochastic sampling");

	int white = three::NO_TEXTURE;
	// Bind an uploaded 1x1 texture to NORMAL_MAP and HEIGHT_MAP slots to verify specialization.
	char[4] px = { 128, 128, 255, 255 };
	three::Texture uploaded = renderer.gpu.create_texture(px[..], 1, 1, three::ColorSpace.LINEAR, false)!!;
	int tex = renderer.pass.assets.install_texture(&renderer.gpu, uploaded);
	defer renderer.pass.assets.release_texture(&renderer.gpu, tex);

	renderer.pass.set_material_slot(&renderer.gpu, mat, three::MaterialBinding.NORMAL_MAP, tex)!!;
	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	test::@check((drawn_skip(renderer, mat) & three::SKIP_EXTRA_MAPS) == 0,
		"normal-mapped material keeps extra maps");
	test::@check((drawn_skip(renderer, mat) & three::SKIP_RELIEF) != 0,
		"normal-only material still skips relief");

	renderer.pass.set_material_slot(&renderer.gpu, mat, three::MaterialBinding.HEIGHT_MAP, tex)!!;
	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	test::@check((drawn_skip(renderer, mat) & three::SKIP_RELIEF) == 0,
		"height-mapped material keeps relief");
	(void)white;
}

fn void only_materials_with_a_base_map_or_alpha_test_keep_base_map() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();
	scene(renderer);
	renderer.capture()!!.free();

	uint mat = renderer.pass.create_texture_material(three::NO_TEXTURE)!!;
	defer (void)renderer.pass.dispose_material(&renderer.gpu, mat);

	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	test::@check((drawn_skip(renderer, mat) & three::SKIP_BASE_MAP) != 0,
		"untextured material skips base color map");
	test::@check((drawn_skip(renderer, three::DEFAULT_MATERIAL) & three::SKIP_BASE_MAP) != 0,
		"default material skips base color map when no mesh carries a texture");

	char[4] px = { 255, 128, 64, 255 };
	three::Texture uploaded = renderer.gpu.create_texture(px[..], 1, 1, three::ColorSpace.SRGB, false)!!;
	int tex = renderer.pass.assets.install_texture(&renderer.gpu, uploaded);
	defer renderer.pass.assets.release_texture(&renderer.gpu, tex);

	renderer.pass.set_material_map(&renderer.gpu, mat, tex)!!;
	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	test::@check((drawn_skip(renderer, mat) & three::SKIP_BASE_MAP) == 0,
		"material with map keeps base color map");

	renderer.pass.set_material_map(&renderer.gpu, mat, three::NO_TEXTURE)!!;
	renderer.pass.material(mat).alpha_test = 0.5f;
	renderer.pass.resolve_lit_pipelines(&renderer.gpu, &renderer.target)!!;
	test::@check((drawn_skip(renderer, mat) & three::SKIP_BASE_MAP) == 0,
		"material with alpha test keeps base color map");

	// Attach a mesh texture to the scene's existing plane mesh on DEFAULT_MATERIAL.
	three::AssetId plane = renderer.pass.assets.primitive(&renderer.gpu, three::plane_shape(2, 2))!!;
	three::GpuMesh* mesh = renderer.pass.assets.mesh(plane, 0);
	int was_mesh_tex = mesh.texture;
	mesh.texture = tex;
	defer mesh.texture = was_mesh_tex;
	renderer.pass.scene.add_mesh(plane, 0);
	renderer.capture()!!.free();
	test::@check((drawn_skip(renderer, three::DEFAULT_MATERIAL) & three::SKIP_BASE_MAP) == 0,
		"default material keeps base color map when a textured mesh draws with it");
}

fn void meshes_use_16_bit_indices_up_to_65535_vertices() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();

	three::AssetId tri = renderer.pass.assets.load_triangle(&renderer.gpu)!!;
	three::GpuMesh* tri_mesh = renderer.pass.assets.mesh(tri, 0);
	test::@check(tri_mesh != null && tri_mesh.short_indices && tri_mesh.index_type() == INDEX_TYPE_UINT16,
		"load_triangle uploads 16-bit indices");

	three::AssetId plane = renderer.pass.assets.primitive(&renderer.gpu, three::plane_shape(2, 2))!!;
	three::GpuMesh* plane_mesh = renderer.pass.assets.mesh(plane, 0);
	test::@check(plane_mesh != null && plane_mesh.short_indices && plane_mesh.index_type() == INDEX_TYPE_UINT16,
		"small primitive uploads 16-bit indices");

	three::GeometryBuilder large;
	large.init();
	defer large.free();
	for (uint i = 0; i < 65536; i++)
	{
		large.positions.push({ (float)(i & 255), (float)(i >> 8), 0 });
	}
	large.indices.push(0);
	large.indices.push(65535);
	three::AssetId big = renderer.pass.assets.upload_built(
		&renderer.gpu, "<test:large-indices>", "large", &large, lines: true
	)!!;
	three::GpuMesh* big_mesh = renderer.pass.assets.mesh(big, 0);
	test::@check(big_mesh != null && !big_mesh.short_indices && big_mesh.index_type() == INDEX_TYPE_UINT32,
		"a mesh over 65535 vertices keeps 32-bit indices");
}
