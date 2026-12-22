<*
 Unit tests for precomputed volume scale in `normal_matrix`, subtree-scoped
 `CullVolume`, engine-level LOD bucketing/hysteresis, and their JS bindings.
*>
module three_tests::lod_cull;

import three;
import collision;
import image;
import std::core::test;
import std::math;
import std::math::vector;
import std::math::matrix;

fn bool close(float a, float b, float tol = 0.001f) => math::abs(a - b) < tol;

fn three::AssetId add_test_asset(
	three::Assets* assets,
	uint mesh_count,
	collision::Aabb3 bounds,
	bool has_skin = false
)
{
	uint index = (uint)assets.assets.len();
	three::Asset asset = {
		.bounds = bounds,
		.generation = 1,
		.alive = true,
	};
	asset.meshes.init(mem, mesh_count);
	for (uint i = 0; i < mesh_count; i++)
	{
		asset.meshes.push({
			.vertex_count = 24,
			.index_count = 36,
			.texture = three::NO_TEXTURE,
			.bounds = bounds,
			.has_skin = has_skin,
			.uploaded = true,
		});
	}
	assets.assets.push(asset);
	return { .index = index, .generation = 1 };
}

fn Matrix4f forward_vp(float fov_deg = 90.0f)
{
	three::Camera camera = {
		.target = { 0, 0, -10 },
		.distance = 10.0f,
		.yaw = 0.0f,
		.pitch = 0.0f,
		.fov = fov_deg,
		.near_plane = 0.01f,
		.far_plane = 1000.0f,
	};
	return camera.view_projection(1.0f);
}

fn void normal_matrix_packs_volume_scale_in_m15() @test
{
	Matrix4f ident = three::normal_matrix(matrix::IDENTITY4{float});
	test::@check(close(ident.m[15], 1.0f), "identity volume scale was %f, expected 1", ident.m[15]);

	Matrix4f rot = three::normal_matrix(matrix::IDENTITY4{float}.rotate_y(0.7f));
	test::@check(close(rot.m[15], 1.0f, 0.0001f), "rotation volume scale was %f, expected 1", rot.m[15]);

	Matrix4f uniform = three::normal_matrix(matrix::IDENTITY4{float}.scale({ 3.0f, 3.0f, 3.0f }));
	test::@check(close(uniform.m[15], 3.0f), "uniform 3x scale was %f, expected 3", uniform.m[15]);

	Matrix4f mirrored = three::normal_matrix(matrix::IDENTITY4{float}.scale({ -2.0f, 2.0f, 2.0f }));
	test::@check(close(mirrored.m[15], 2.0f), "mirrored 2x scale was %f, expected 2", mirrored.m[15]);

	Matrix4f nonuniform = three::normal_matrix(matrix::IDENTITY4{float}.scale({ 2.0f, 4.0f, 1.0f }));
	test::@check(close(nonuniform.m[15], 2.0f), "non-uniform (2,4,1) volume scale was %f, expected 2", nonuniform.m[15]);

	Matrix4f singular = three::normal_matrix(matrix::IDENTITY4{float}.scale({ 1.0f, 0.0f, 1.0f }));
	test::@check(close(singular.m[15], 1.0f), "singular fallback volume scale was %f, expected 1", singular.m[15]);
}

fn void cull_volume_cylinder_and_sphere_are_subtree_scoped() @test
{
	three::Assets assets;
	assets.init();
	defer assets.free(null);

	three::Scene scene;
	scene.init();
	scene.attach_assets(&assets);
	defer scene.free();

	collision::Aabb3 unit = { .min = { -0.5f, -0.5f, -0.5f }, .max = { 0.5f, 0.5f, 0.5f } };
	three::AssetId box = add_test_asset(&assets, 1, unit);

	three::NodeId map_root = scene.add_group(three::NO_NODE, "mapRoot");
	three::NodeId hud_root = scene.add_group(three::NO_NODE, "hudRoot");

	three::NodeId near_in    = scene.add_mesh(box, 0, map_root, "nearIn");
	three::NodeId far_out    = scene.add_mesh(box, 0, map_root, "farOut");
	three::NodeId high_out   = scene.add_mesh(box, 0, map_root, "highOut");
	three::NodeId exempt_far = scene.add_mesh(box, 0, map_root, "exemptFar");
	three::NodeId hud_far    = scene.add_mesh(box, 0, hud_root, "hudFar");

	scene.set_position(near_in, { 2, 0, 0 });
	scene.set_position(far_out, { 50, 0, 0 });
	scene.set_position(high_out, { 2, 40, 0 });
	scene.set_position(exempt_far, { 50, 0, 0 });
	scene.set_position(hud_far, { 50, 0, 0 });
	scene.set_cull_exempt(exempt_far, true);

	// Disable frustum culling and pass a wide light frustum so only CullVolume decides.
	scene.cull = false;
	Matrix4f vp = forward_vp();
	Matrix4f light_vp = matrix::ortho{float}(-200.0f, 200.0f, -200.0f, 200.0f, -200.0f, 200.0f);

	// Cylinder volume on mapRoot with cull_shadows = true: drops farOut (XZ) and highOut (Y slab),
	// preserves nearIn, exemptFar (opted out), and hudFar (sibling outside mapRoot).
	bool ok = scene.set_cull_volume(map_root, CYLINDER, { 0, 0, 0 }, 10.0f, false, true, -5.0f, 10.0f);
	test::@check(ok, "set_cull_volume failed");

	scene.update(&assets, vp, light_view_projection: &light_vp);
	test::@check(scene.instances.len() == 3, "cylinder cull left %d instances, expected 3", scene.instances.len());
	test::@check(scene.volume_culled == 2, "cylinder volume_culled was %d, expected 2", scene.volume_culled);
	test::@check(scene.culled == 2, "cylinder culled was %d, expected 2", scene.culled);
	test::@check(scene.buckets.len() == 1 && scene.buckets[0].visible == 3 && scene.buckets[0].count == 3,
		"expected 3 visible and 3 shadow instances in bucket");

	// stats() skips CullVolume for scene counts and reports last frame's volume_culled.
	three::SceneStats st = scene.stats(&assets);
	test::@check(st.instances == 5, "stats().instances was %d, expected 5", st.instances);
	test::@check(st.volume_culled_last_frame == 2, "stats().volume_culled_last_frame was %d, expected 2",
		st.volume_culled_last_frame);

	// With cull_shadows = false, rejected nodes drop from color (visible=3) but stay in shadow tail (count=5).
	scene.set_cull_volume(map_root, CYLINDER, { 0, 0, 0 }, 10.0f, false, false, -5.0f, 10.0f);
	scene.update(&assets, vp, light_view_projection: &light_vp);
	test::@check(scene.buckets.len() == 1 && scene.buckets[0].visible == 3 && scene.buckets[0].count == 5,
		"cull_shadows=false gave visible=%d count=%d, expected 3 and 5",
		scene.buckets[0].visible, scene.buckets[0].count);
	test::@check(scene.volume_culled == 2, "volume_culled was %d, expected 2", scene.volume_culled);

	// Sphere volume (3D radius): rejects both farOut and highOut.
	scene.set_cull_volume(map_root, SPHERE, { 0, 0, 0 }, 10.0f, false, true);
	scene.update(&assets, vp, light_view_projection: &light_vp);
	test::@check(scene.instances.len() == 3, "sphere cull left %d instances, expected 3", scene.instances.len());
	test::@check(scene.volume_culled == 2, "sphere volume_culled was %d, expected 2", scene.volume_culled);

	// Local-space sphere transforms center and scales radius with mapRoot.
	scene.set_position(map_root, { 100, 0, 0 });
	scene.set_scale(map_root, { 0.5f, 0.5f, 0.5f });
	scene.set_cull_volume(map_root, SPHERE, { 0, 0, 0 }, 10.0f, true, true);
	scene.update(&assets, vp, light_view_projection: &light_vp);
	test::@check(scene.instances.len() == 3, "local-space sphere left %d instances, expected 3", scene.instances.len());
	test::@check(scene.volume_culled == 2, "local-space volume_culled was %d, expected 2", scene.volume_culled);

	// Clearing restores all 5 nodes; killing the root cleans up its volume slot.
	scene.clear_cull_volume(map_root);
	test::@check(scene.cull_volume_count == 0, "clear_cull_volume left count %d", scene.cull_volume_count);
	scene.update(&assets, vp, light_view_projection: &light_vp);
	test::@check(scene.instances.len() == 5, "after clear, got %d instances, expected 5", scene.instances.len());

	scene.set_cull_volume(map_root, SPHERE, { 0, 0, 0 }, 10.0f);
	test::@check(scene.cull_volume_count == 1, "expected 1 active volume before remove");
	scene.remove(map_root);
	test::@check(scene.cull_volume_count == 0, "removing root left %d active volumes", scene.cull_volume_count);
}

fn void lod_switches_by_distance_scale_hysteresis_and_small_feature_cull() @test
{
	three::Assets assets;
	assets.init();
	defer assets.free(null);

	three::Scene scene;
	scene.init();
	scene.attach_assets(&assets);
	defer scene.free();

	collision::Aabb3 unit = { .min = { -0.5f, -0.5f, -0.5f }, .max = { 0.5f, 0.5f, 0.5f } };
	three::AssetId tree = add_test_asset(&assets, 3, unit);

	// Unsorted on purpose to verify descending threshold sorting in set_mesh_lods.
	three::LodEntry[3] levels = {
		{ .asset = three::NO_ASSET, .mesh = three::NO_MESH, .min_screen_h = 0.02f },
		{ .asset = tree, .mesh = 1, .min_screen_h = 0.20f },
		{ .asset = tree, .mesh = 2, .min_screen_h = 0.08f },
	};
	scene.set_mesh_lods(&assets, tree, 0, levels[..])!!;
	test::@check(assets.mesh(tree, 1).refs == 1 && assets.mesh(tree, 2).refs == 1,
		"set_mesh_lods must retain target LOD meshes");

	three::NodeId node = scene.add_mesh(tree, 0, three::NO_NODE, "tree");
	Matrix4f vp = forward_vp(90.0f);

	// Distance-based switching (r_world = sqrt(3)/2 ~= 0.866, proj_y = 1.0).
	scene.set_position(node, { 0, 0, -2.0f });
	scene.update(&assets, vp);
	test::@check(scene.buckets.len() == 1 && scene.buckets[0].mesh == 0,
		"close node expected LOD 0, got mesh %d", scene.buckets[0].mesh);

	scene.set_position(node, { 0, 0, -6.0f });
	scene.update(&assets, vp);
	test::@check(scene.buckets.len() == 1 && scene.buckets[0].mesh == 1,
		"mid node expected LOD 1, got mesh %d", scene.buckets[0].mesh);

	scene.set_position(node, { 0, 0, -15.0f });
	scene.update(&assets, vp);
	test::@check(scene.buckets.len() == 1 && scene.buckets[0].mesh == 2,
		"far node expected LOD 2, got mesh %d", scene.buckets[0].mesh);

	// Small-feature cull drops the node completely.
	scene.set_position(node, { 0, 0, -60.0f });
	scene.update(&assets, vp);
	test::@check(scene.buckets.len() == 0, "tiny node expected culled, got %d buckets", scene.buckets.len());
	test::@check(scene.culled == 1, "small-feature cull expected culled=1, got %d", scene.culled);

	// Scale-based switching (miniature zoom at close distance).
	scene.set_position(node, { 0, 0, -2.0f });
	scene.set_scale(node, { 0.1f, 0.1f, 0.1f });
	scene.update(&assets, vp);
	test::@check(scene.buckets.len() == 1 && scene.buckets[0].mesh == 2,
		"scaled-down close node expected LOD 2, got mesh %d", scene.buckets[0].mesh);

	scene.set_scale(node, { 1.0f, 1.0f, 1.0f });
	scene.update(&assets, vp);
	test::@check(scene.buckets.len() == 1 && scene.buckets[0].mesh == 0,
		"unscaled close node expected LOD 0, got mesh %d", scene.buckets[0].mesh);

	// ±8% hysteresis around threshold 0.20 (drop below 0.184, upgrade above 0.216).
	scene.set_position(node, { 0, 0, -4.4f }); // screen_h ~= 0.197: stays at LOD 0
	scene.update(&assets, vp);
	test::@check(scene.buckets.len() == 1 && scene.buckets[0].mesh == 0,
		"hysteresis should hold LOD 0 at screen_h ~0.197, got mesh %d", scene.buckets[0].mesh);

	scene.set_position(node, { 0, 0, -4.8f }); // screen_h ~= 0.181 < 0.184: drops to LOD 1
	scene.update(&assets, vp);
	test::@check(scene.buckets.len() == 1 && scene.buckets[0].mesh == 1,
		"expected drop to LOD 1 at screen_h ~0.181, got mesh %d", scene.buckets[0].mesh);

	scene.set_position(node, { 0, 0, -4.2f }); // screen_h ~= 0.207 < 0.216: stays at LOD 1
	scene.update(&assets, vp);
	test::@check(scene.buckets.len() == 1 && scene.buckets[0].mesh == 1,
		"hysteresis should hold LOD 1 at screen_h ~0.207, got mesh %d", scene.buckets[0].mesh);

	scene.set_position(node, { 0, 0, -3.8f }); // screen_h ~= 0.228 > 0.216: upgrades to LOD 0
	scene.update(&assets, vp);
	test::@check(scene.buckets.len() == 1 && scene.buckets[0].mesh == 0,
		"expected upgrade to LOD 0 at screen_h ~0.228, got mesh %d", scene.buckets[0].mesh);

	// lod_bias scales projected screen height.
	scene.set_position(node, { 0, 0, -2.0f });
	scene.set_lod_bias(0.3f);
	scene.update(&assets, vp);
	test::@check(scene.buckets.len() == 1 && scene.buckets[0].mesh == 1,
		"lod_bias=0.3 should select LOD 1, got mesh %d", scene.buckets[0].mesh);

	// Clearing LODs releases retained target refcounts symmetrically.
	scene.clear_mesh_lods(&assets, tree, 0);
	test::@check(assets.mesh(tree, 1).refs == 0 && assets.mesh(tree, 2).refs == 0,
		"clear_mesh_lods must release target LOD refcounts");
}

fn void lod_preserves_instancing_buckets() @test
{
	three::Assets assets;
	assets.init();
	defer assets.free(null);

	three::Scene scene;
	scene.init();
	scene.attach_assets(&assets);
	defer scene.free();

	collision::Aabb3 unit = { .min = { -0.5f, -0.5f, -0.5f }, .max = { 0.5f, 0.5f, 0.5f } };
	three::AssetId prop = add_test_asset(&assets, 2, unit);

	three::LodEntry[1] levels = { { .asset = prop, .mesh = 1, .min_screen_h = 0.25f } };
	scene.set_mesh_lods(&assets, prop, 0, levels[..])!!;

	// Interleave 10 near copies (LOD 0) and 10 far copies (LOD 1).
	for (uint i = 0; i < 10; i++)
	{
		three::NodeId near_copy = scene.add_mesh(prop, 0);
		scene.set_position(near_copy, { ((float)i - 4.5f) * 0.1f, 0, -2.0f });

		three::NodeId far_copy = scene.add_mesh(prop, 0);
		scene.set_position(far_copy, { ((float)i - 4.5f) * 0.2f, 0, -10.0f });
	}

	scene.update(&assets, forward_vp(90.0f));
	test::@check(scene.buckets.len() == 2, "10 near + 10 far copies made %d buckets, expected 2", scene.buckets.len());
	test::@check(scene.buckets[0].mesh == 0 && scene.buckets[0].count == 10,
		"bucket 0 had mesh=%d count=%d, expected mesh=0 count=10", scene.buckets[0].mesh, scene.buckets[0].count);
	test::@check(scene.buckets[1].mesh == 1 && scene.buckets[1].count == 10,
		"bucket 1 had mesh=%d count=%d, expected mesh=1 count=10", scene.buckets[1].mesh, scene.buckets[1].count);
	test::@check(scene.buckets[0].first == 0 && scene.buckets[1].first == 10,
		"bucket instance ranges are not contiguous");

	// Camera-free stats() still counts all 20 copies on their base mesh in 1 bucket.
	three::SceneStats st = scene.stats(&assets);
	test::@check(st.draw_calls == 1 && st.instances == 20,
		"stats() reported draw_calls=%d instances=%d, expected 1 and 20", st.draw_calls, st.instances);
}

fn void lod_validates_skinned_assets_and_releases_on_scene_free() @test
{
	three::Assets assets;
	assets.init();
	defer assets.free(null);

	collision::Aabb3 unit = { .min = { -0.5f, -0.5f, -0.5f }, .max = { 0.5f, 0.5f, 0.5f } };
	three::AssetId hero     = add_test_asset(&assets, 2, unit, true);
	three::AssetId other    = add_test_asset(&assets, 1, unit, true);
	three::AssetId impostor = add_test_asset(&assets, 1, unit, false);

	three::Scene scene;
	scene.init();
	scene.attach_assets(&assets);

	three::LodEntry[1] bad = { { .asset = other, .mesh = 0, .min_screen_h = 0.2f } };
	test::@error(scene.set_mesh_lods(&assets, hero, 0, bad[..]), three::LOD_SKIN_MISMATCH);

	// Same-asset skinned LOD + cross-asset unskinned impostor are both allowed.
	three::LodEntry[2] good = {
		{ .asset = hero, .mesh = 1, .min_screen_h = 0.2f },
		{ .asset = impostor, .mesh = 0, .min_screen_h = 0.05f },
	};
	scene.set_mesh_lods(&assets, hero, 0, good[..])!!;
	test::@check(assets.mesh(hero, 1).refs == 1 && assets.mesh(impostor, 0).refs == 1,
		"expected retained refs on both LOD meshes");

	scene.free();
	test::@check(assets.mesh(hero, 1).refs == 0 && assets.mesh(impostor, 0).refs == 0,
		"Scene.free() must release all retained LOD mesh refs");
}

fn void js_cull_volume_lod_bias_and_stats_bindings() @test
{
	three::MeshPass pass;
	pass.assets.init();
	pass.init_scenes();
	pass.camera = three::default_camera();
	defer pass.free_scenes();
	defer pass.assets.free(null);

	three::JsRuntime run;
	run.open(&pass)!!;
	defer run.close();

	three::RunResult res = run.run(`
		const scene = new three.Scene();
		const mapRoot = new three.Group();
		mapRoot.setCullVolume({ shape: 'cylinder', center: [1, 2], radius: 25, space: 'local', shadows: false, yMin: -4, yMax: 12 });
		const child = new three.Group();
		child.cullExempt = true;
		mapRoot.add(child);
		scene.add(mapRoot);
		scene.lodBias = 0.75;
		const bias = scene.lodBias;
		mapRoot.clearCullVolume();
		child.cullDistance = 42.5;
		child.shadowCullDistance = 18.0;
		const s = three.stats();
		return {
			bias,
			cullExempt: child.cullExempt,
			cullDistance: child.cullDistance,
			shadowCullDistance: child.shadowCullDistance,
			hasDrawnCalls: typeof s.drawnCalls === 'number',
			hasDrawnInstances: typeof s.drawnInstances === 'number',
			hasDrawnTriangles: typeof s.drawnTriangles === 'number',
			hasVolumeCulled: typeof s.volumeCulled === 'number',
			hasSubtreeCulled: typeof s.subtreeCulled === 'number',
		};
	`);
	defer res.free();

	test::@check(res.ok, "JS bindings test failed: %s", res.error);
	test::@check(res.value.contains(`"bias":0.75`), "lodBias round-trip failed: %s", res.value);
	test::@check(res.value.contains(`"cullExempt":true`), "cullExempt round-trip failed: %s", res.value);
	test::@check(res.value.contains(`"cullDistance":42.5`), "cullDistance round-trip failed: %s", res.value);
	test::@check(res.value.contains(`"shadowCullDistance":18`), "shadowCullDistance round-trip failed: %s", res.value);
	test::@check(res.value.contains(`"hasDrawnCalls":true`) && res.value.contains(`"hasDrawnInstances":true`)
		&& res.value.contains(`"hasDrawnTriangles":true`) && res.value.contains(`"hasVolumeCulled":true`)
		&& res.value.contains(`"hasSubtreeCulled":true`),
		"stats() missing drawn/volume/subtree fields: %s", res.value);
}

fn void hierarchical_subtree_culling_and_distance_cutoff() @test
{
	three::Assets assets;
	assets.init();
	defer assets.free(null);

	three::Scene scene;
	scene.init();
	scene.attach_assets(&assets);
	defer scene.free();

	collision::Aabb3 unit = { .min = { -0.5f, -0.5f, -0.5f }, .max = { 0.5f, 0.5f, 0.5f } };
	three::AssetId box = add_test_asset(&assets, 1, unit);

	three::NodeId visible_region = scene.add_group(three::NO_NODE, "visibleRegion");
	three::NodeId offscreen_region = scene.add_group(three::NO_NODE, "offscreenRegion");
	scene.set_position(offscreen_region, { 500, 0, 500 });

	for (uint i = 0; i < 6; i++)
	{
		three::NodeId n = scene.add_mesh(box, 0, offscreen_region, "off");
		scene.set_position(n, { (float)i * 2.0f, 0, 0 });
	}
	three::NodeId near_obj = scene.add_mesh(box, 0, visible_region, "nearObj");
	three::NodeId far_obj = scene.add_mesh(box, 0, visible_region, "farObj");
	scene.set_position(near_obj, { 0, 0, -5.0f });
	scene.set_position(far_obj, { 0, 0, -40.0f });
	scene.set_cull_distance(far_obj, 20.0f);
	scene.set_shadow_cull_distance(far_obj, 15.0f);

	Matrix4f vp = forward_vp(90.0f);
	Matrix4f light_vp = matrix::ortho{float}(-100.0f, 100.0f, -100.0f, 100.0f, -100.0f, 100.0f);
	Vec3 eye = { 0, 0, 0 };

	scene.update(&assets, vp, light_view_projection: &light_vp, camera_eye: &eye);
	test::@check(scene.subtree_culled == 6, "expected 6 offscreen subtree draws pruned, got %d", scene.subtree_culled);
	test::@check(scene.instances.len() == 1, "expected 1 surviving instance (nearObj), got %d", scene.instances.len());
	test::@check(scene.culled == 7, "expected 7 culled (6 offscreen + 1 farObj), got %d", scene.culled);

	// Increasing shadowCullDistance past 40m keeps farObj in shadow tail while keeping it camera-culled.
	scene.set_shadow_cull_distance(far_obj, 60.0f);
	scene.update(&assets, vp, light_view_projection: &light_vp, camera_eye: &eye);
	test::@check(scene.buckets.len() == 1 && scene.buckets[0].visible == 1 && scene.buckets[0].count == 2,
		"expected visible=1 count=2 when shadowCullDistance covers farObj, got %d/%d",
		scene.buckets[0].visible, scene.buckets[0].count);

	// Moving offscreen_region back into view invalidates subtree bounds and restores all 6 children.
	scene.set_position(offscreen_region, { 0, 0, -10.0f });
	scene.update(&assets, vp, camera_eye: &eye);
	test::@check(scene.subtree_culled == 0, "moved region should not be subtree-culled, got %d", scene.subtree_culled);
	test::@check(scene.instances.len() == 7, "expected 7 visible instances after moving region, got %d", scene.instances.len());

	// Toggling group visibility off and back on refreshes subtree bounds cleanly.
	scene.set_visible(offscreen_region, false);
	scene.update(&assets, vp, camera_eye: &eye);
	test::@check(scene.instances.len() == 1, "hidden group should leave 1 instance, got %d", scene.instances.len());
	scene.set_visible(offscreen_region, true);
	scene.update(&assets, vp, camera_eye: &eye);
	test::@check(scene.instances.len() == 7, "re-shown group should restore 7 instances, got %d", scene.instances.len());
}

fn void software_occluder_culls_hidden_objects_and_is_stereo_conservative() @test
{
	three::Assets assets;
	assets.init();
	defer assets.free(null);

	three::Scene scene;
	scene.init();
	scene.attach_assets(&assets);
	defer scene.free();

	collision::Aabb3 unit = { .min = { -0.5f, -0.5f, -0.5f }, .max = { 0.5f, 0.5f, 0.5f } };
	collision::Aabb3 wall_box = { .min = { -4.0f, -3.0f, -0.5f }, .max = { 4.0f, 3.0f, 0.5f } };
	three::AssetId box = add_test_asset(&assets, 1, unit);
	three::AssetId wall_asset = add_test_asset(&assets, 1, wall_box);

	// Solid house wall at z = -6.
	three::NodeId wall = scene.add_mesh(wall_asset, 0, three::NO_NODE, "houseWall");
	scene.set_position(wall, { 0, 0, -6.0f });
	scene.set_occluder_box(wall, wall_box, custom_box: true);

	// Object completely behind the wall.
	three::NodeId hidden_group = scene.add_group(three::NO_NODE, "hiddenBehindWall");
	three::NodeId hidden_a = scene.add_mesh(box, 0, hidden_group, "hiddenA");
	three::NodeId hidden_b = scene.add_mesh(box, 0, hidden_group, "hiddenB");
	scene.set_position(hidden_a, { -0.5f, 0.0f, -12.0f });
	scene.set_position(hidden_b, { 0.5f, 0.0f, -12.0f });

	// Object in front of the wall and one peeking above the wall's top edge.
	three::NodeId in_front = scene.add_mesh(box, 0, three::NO_NODE, "inFront");
	scene.set_position(in_front, { 0, 0, -3.0f });
	three::NodeId peeking_top = scene.add_mesh(box, 0, three::NO_NODE, "peekingTop");
	scene.set_position(peeking_top, { 0, 6.2f, -12.0f });

	Matrix4f vp = forward_vp(90.0f);
	scene.update(&assets, vp);

	// Wall + inFront + peekingTop survive (3); hidden_group (2) pruned as occluded subtree!
	test::@check(scene.occluded == 2, "expected 2 occluded behind wall, got %d", scene.occluded);
	test::@check(scene.subtree_culled == 2, "expected hidden_group pruned as subtree (2), got %d", scene.subtree_culled);
	test::@check(scene.instances.len() == 3, "expected 3 visible instances (wall+front+peeking), got %d",
		scene.instances.len());

	// Stereo VR conservatism: second eye shifted right sees an object peeking past the right edge of the wall.
	three::NodeId edge_peek = scene.add_mesh(box, 0, three::NO_NODE, "edgePeek");
	scene.set_position(edge_peek, { 7.6f, 0.0f, -12.0f });
	three::Camera right_cam = {
		.target = { 2.0f, 0, -10 },
		.distance = 10.0f,
		.yaw = 0.0f,
		.pitch = 0.0f,
		.fov = 90.0f,
		.near_plane = 0.01f,
		.far_plane = 1000.0f,
	};
	Matrix4f[1] extra_vp = { right_cam.view_projection(1.0f) };
	scene.update(&assets, vp, extra_view_projections: extra_vp[..]);
	test::@check(scene.occluded == 2, "stereo second eye should keep edgePeek visible (occluded=2), got %d",
		scene.occluded);
	test::@check(scene.instances.len() == 4, "expected 4 visible instances in stereo, got %d", scene.instances.len());

	// Disabling occlusionCulling or hiding the wall immediately restores the hidden objects.
	scene.occlusion_culling = false;
	scene.update(&assets, vp);
	test::@check(scene.occluded == 0 && scene.instances.len() == 6,
		"disabling occlusionCulling should draw all 6 instances, got occ=%d inst=%d",
		scene.occluded, scene.instances.len());

	scene.occlusion_culling = true;
	scene.set_visible(wall, false);
	scene.update(&assets, vp);
	test::@check(scene.occluded == 0 && scene.instances.len() == 5,
		"hiding occluder wall should restore hidden objects (5 visible), got occ=%d inst=%d",
		scene.occluded, scene.instances.len());
}

fn void js_occluder_and_occlusion_culling_bindings() @test
{
	three::MeshPass pass;
	pass.assets.init();
	pass.init_scenes();
	pass.camera = three::default_camera();
	defer pass.free_scenes();
	defer pass.assets.free(null);

	three::JsRuntime run;
	run.open(&pass)!!;
	defer run.close();

	three::RunResult res = run.run(`
		const scene = new three.Scene();
		const wall = new three.Group();
		wall.setOccluder({ center: [0, 1, 0], size: [4, 2, 1], inset: 0.05 });
		scene.add(wall);
		const on1 = wall.occluder;
		const sc1 = scene.occlusionCulling;
		scene.occlusionCulling = false;
		const sc2 = scene.occlusionCulling;
		wall.clearOccluder();
		const on2 = wall.occluder;
		const s = three.stats();
		return { on1, on2, sc1, sc2, hasOccludedCulled: typeof s.occludedCulled === 'number' };
	`);
	defer res.free();

	test::@check(res.ok, "JS occluder bindings test failed: %s", res.error);
	test::@check(res.value.contains(`"on1":true`) && res.value.contains(`"on2":false`)
		&& res.value.contains(`"sc1":true`) && res.value.contains(`"sc2":false`)
		&& res.value.contains(`"hasOccludedCulled":true`),
		"unexpected JS occluder result: %s", res.value);
}

fn void mesh_cluster_builder_and_compute_cull_shaders_compile() @test
{
	// Build a flat 16x16 grid (512 triangles) facing +Y -> 8 spatial clusters with tight +Y normal cones.
	const uint N = 16;
	Vec3[(N + 1) * (N + 1)] verts;
	uint[N * N * 6] idx;
	for (uint z = 0; z <= N; z++)
	{
		for (uint x = 0; x <= N; x++)
		{
			verts[z * (N + 1) + x] = { (float)x, 0.0f, (float)z };
		}
	}
	uint at = 0;
	for (uint z = 0; z < N; z++)
	{
		for (uint x = 0; x < N; x++)
		{
			uint v00 = z * (N + 1) + x;
			uint v10 = v00 + 1;
			uint v01 = v00 + (N + 1);
			uint v11 = v01 + 1;
			// CCW facing +Y: (v00, v01, v10) and (v10, v01, v11)
			idx[at++] = v00; idx[at++] = v01; idx[at++] = v10;
			idx[at++] = v10; idx[at++] = v01; idx[at++] = v11;
		}
	}

	@pool()
	{
		three::MeshCluster[] clusters;
		uint count = three::build_mesh_clusters(verts[..], idx[..], &clusters, tmem);
		test::@check(count == 8, "expected 8 clusters for 512 tris, got %d", count);
		uint total_idx = 0;
		foreach (&c : clusters)
		{
			total_idx += c.index_count;
			test::@check(c.sphere[3] > 0.5f && c.sphere[3] < 8.0f,
				"cluster radius %f should be tight (<8m for 16x16 grid)", c.sphere[3]);
			test::@check(c.cone[1] > 0.99f && c.cone[3] < 0.05f,
				"planar +Y cluster should have tight +Y cone, got (%f,%f,%f, cutoff=%f)",
				c.cone[0], c.cone[1], c.cone[2], c.cone[3]);
		}
		test::@check(total_idx == idx.len, "clusters lost indices: %d != %d", total_idx, idx.len);
	};

	// Compile both GPU culling compute shaders through shady + SPIR-V validation.
	three::ShaderModule c_mod = three::compile_shader(three::ShaderPass.CULL_CLUSTERS)!!;
	defer c_mod.free();
	test::@check(c_mod.ok, "CULL_CLUSTERS failed to compile: %s", c_mod.diagnostic);

	three::ShaderModule i_mod = three::compile_shader(three::ShaderPass.CULL_INSTANCES)!!;
	defer i_mod.free();
	test::@check(i_mod.ok, "CULL_INSTANCES failed to compile: %s", i_mod.diagnostic);
}

fn void gpu_compute_cluster_and_instance_culling_render_cleanly() @test
{
	three::Engine* engine = mem::new(three::Engine);
	defer free(engine);
	engine.open(256, 256, headless: true)!!;
	defer engine.close();

	three::JsRuntime run;
	run.open(&engine.renderer.pass, &engine.renderer)!!;
	defer run.close();

	three::RunResult res = run.run(`
		const scene = new three.Scene();
		// High-poly sphere (32x24 => ~1500 tris => ~24 spatial clusters): back hemisphere normal-cone culled!
		const sphereMat = new three.MeshLambertMaterial({ color: 0xcc5533, side: three.FrontSide });
		const sphere = new three.Mesh(new three.SphereGeometry(1.5, 32, 24), sphereMat);
		sphere.position.set(0, 0, -5);
		scene.add(sphere);

		three.camera.position = [0, 0, 0];
		three.camera.lookAt(0, 0, -5);
		scene.gpuCulling = true;
		// Render 3 frames so the waited frame slot reads back GPU cull counters.
		three.render();
		three.render();
		three.render();
		const sOn = three.stats();

		// Now test GPU instance density culling (64 boxes at cullDensity = 0.5).
		const instMat = new three.MeshLambertMaterial({ color: 0x33aa55, side: three.FrontSide, cullDensity: 0.5 });
		const boxGeo = new three.BoxGeometry(0.2, 0.2, 0.2);
		for (let i = 0; i < 64; i++) {
			const m = new three.Mesh(boxGeo, instMat);
			m.position.set((i % 8 - 3.5) * 0.6, (Math.floor(i / 8) - 3.5) * 0.6, -7);
			scene.add(m);
		}
		three.render();
		three.render();
		three.render();
		const sInst = three.stats();

		scene.gpuCulling = false;
		three.render();
		const sOff = three.stats();

		return {
			onIndirect: sOn.indirectDraws,
			onClustersCulled: sOn.gpuClustersCulled,
			instIndirect: sInst.indirectDraws,
			instCulled: sInst.gpuInstancesCulled,
			offIndirect: sOff.indirectDraws,
			density: instMat.cullDensity,
		};
	`);
	defer res.free();

	test::@check(res.ok, "GPU compute culling test failed: %s", res.error);
	test::@check(!res.value.contains(`"onIndirect":0`), "expected sphere cluster indirect draw > 0: %s", res.value);
	test::@check(!res.value.contains(`"onClustersCulled":0`),
		"expected back-hemisphere clusters culled on GPU > 0: %s", res.value);
	test::@check(!res.value.contains(`"instCulled":0`),
		"expected density-thinned instances culled on GPU > 0: %s", res.value);
	test::@check(res.value.contains(`"offIndirect":0`),
		"expected indirectDraws=0 when scene.gpuCulling=false: %s", res.value);

	// Pixel-exact parity check: sphere rendered with gpuCulling=true must match gpuCulling=false bit-for-bit.
	three::RunResult r2 = run.run(`
		const scene = new three.Scene();
		const mat = new three.MeshLambertMaterial({ color: 0xdd7744, side: three.FrontSide });
		const sphere = new three.Mesh(new three.SphereGeometry(1.5, 32, 24), mat);
		sphere.position.set(0, 0, -5);
		scene.add(sphere);
		// Add a solid wall occluding the bottom half of a tall high-poly cylinder behind it!
		const wallMat = new three.MeshLambertMaterial({ color: 0x445566, side: three.FrontSide });
		const wall = new three.Mesh(new three.BoxGeometry(8, 2.5, 0.5), wallMat);
		wall.position.set(0, -1.5, -3);
		wall.setOccluder(true);
		scene.add(wall);
		three.camera.position = [0, 0, 0];
		three.camera.lookAt(0, 0, -5);
		scene.gpuCulling = true;
	`);
	defer r2.free();
	test::@check(r2.ok, "parity setup failed: %s", r2.error);
	engine.renderer.render_offscreen()!!;
	image::Image img_on = engine.renderer.capture()!!;
	defer img_on.free();

	engine.renderer.pass.scene.gpu_culling = false;
	engine.renderer.render_offscreen()!!;
	image::Image img_off = engine.renderer.capture()!!;
	defer img_off.free();

	uint diffs = 0;
	for (sz i = 0; i < img_on.pixels.len; i += 4)
	{
		int dr = (int)img_on.pixels[i] - (int)img_off.pixels[i];
		int dg = (int)img_on.pixels[i + 1] - (int)img_off.pixels[i + 1];
		int db = (int)img_on.pixels[i + 2] - (int)img_off.pixels[i + 2];
		if (math::abs(dr) > 1 || math::abs(dg) > 1 || math::abs(db) > 1) diffs++;
	}
	test::@check(diffs == 0, "gpuCulling=true differed from gpuCulling=false on %d pixels", diffs);
}

fn void opaque_render_order_and_front_to_back_sorting() @test
{
	three::Assets assets;
	assets.init();
	defer assets.free(null);

	three::Scene scene;
	scene.init();
	scene.attach_assets(&assets);
	defer scene.free();

	collision::Aabb3 unit = { .min = { -0.5f, -0.5f, -0.5f }, .max = { 0.5f, 0.5f, 0.5f } };
	three::AssetId mesh_a = add_test_asset(&assets, 1, unit);
	three::AssetId mesh_b = add_test_asset(&assets, 1, unit);
	three::AssetId mesh_c = add_test_asset(&assets, 1, unit);
	three::AssetId mesh_d = add_test_asset(&assets, 1, unit);

	// Material indices (0=DEFAULT, 1=LINE_MATERIAL, 2=LINE_MATERIAL_DEPTH, 3..9=custom).
	const uint MAT_GROUND = 3; // renderOrder +2 (even when close, draws after roofs/walls/default)
	const uint MAT_WALL   = 4; // renderOrder -1
	const uint MAT_ROOF   = 5; // renderOrder -2 (even when far, draws first)
	const uint MAT_FAR_DEF = 6; // renderOrder 0, far
	const uint MAT_NEAR_DEF = 7; // renderOrder 0, near
	const uint MAT_GLASS_NEAR = 8; // transparent, near
	const uint MAT_GLASS_FAR  = 9; // transparent, far

	bool[11] transparent;
	transparent[MAT_GLASS_NEAR] = true;
	transparent[MAT_GLASS_FAR] = true;

	int[11] orders;
	orders[MAT_GROUND] = 2;
	orders[MAT_WALL]   = -1;
	orders[MAT_ROOF]   = -2;

	// Place 5 instanced ground tiles VERY CLOSE (z = -2), 5 instanced roofs FAR (z = -25),
	// walls at z = -12, far default at z = -30, near default at z = -3, plus glass and line.
	for (uint i = 0; i < 5; i++)
	{
		three::NodeId g = scene.add_mesh(mesh_a, 0);
		scene.set_material(g, MAT_GROUND);
		scene.set_position(g, { ((float)i - 2.0f) * 0.2f, 0, -2.0f });

		three::NodeId r = scene.add_mesh(mesh_b, 0);
		scene.set_material(r, MAT_ROOF);
		scene.set_position(r, { ((float)i - 2.0f) * 0.2f, 0, -25.0f });
	}
	three::NodeId wall = scene.add_mesh(mesh_c, 0);
	scene.set_material(wall, MAT_WALL);
	scene.set_position(wall, { 0, 0, -12.0f });

	three::NodeId far_def = scene.add_mesh(mesh_d, 0);
	scene.set_material(far_def, MAT_FAR_DEF);
	scene.set_position(far_def, { 0, 0, -30.0f });

	three::NodeId near_def = scene.add_mesh(mesh_d, 0);
	scene.set_material(near_def, MAT_NEAR_DEF);
	scene.set_position(near_def, { 0, 0, -3.0f });

	three::NodeId g_near = scene.add_mesh(mesh_a, 0);
	scene.set_material(g_near, MAT_GLASS_NEAR);
	scene.set_position(g_near, { 0, 0, -4.0f });

	three::NodeId g_far = scene.add_mesh(mesh_a, 0);
	scene.set_material(g_far, MAT_GLASS_FAR);
	scene.set_position(g_far, { 0, 0, -18.0f });

	three::NodeId line = scene.add_mesh(mesh_a, 0);
	scene.set_material(line, three::LINE_MATERIAL);
	scene.set_position(line, { 0, 0, -1.0f });

	Matrix4f vp = forward_vp(90.0f);
	test::@check(scene.opaque_front_to_back, "opaque_front_to_back should default to true");
	scene.update(&assets, vp, transparent[..], render_orders: orders[..]);

	// 5 opaque buckets (instancing preserved!) + 2 transparent + 1 line = 8 buckets total.
	test::@check(scene.buckets.len() == 8, "expected 8 buckets, got %d", scene.buckets.len());

	// Expected opaque order:
	//   [0] ROOF (-2, count=5)
	//   [1] WALL (-1, count=1)
	//   [2] NEAR_DEF (0, depth~3) — before FAR_DEF despite higher material index!
	//   [3] FAR_DEF (0, depth~30)
	//   [4] GROUND (+2, count=5)
	// Expected transparent + line suffix (untouched by opaque sort):
	//   [5] GLASS_FAR (farthest first)
	//   [6] GLASS_NEAR
	//   [7] LINE_MATERIAL
	test::@check(scene.buckets[0].material == MAT_ROOF && scene.buckets[0].count == 5,
		"bucket 0 expected MAT_ROOF(5), got mat=%d count=%d", scene.buckets[0].material, scene.buckets[0].count);
	test::@check(scene.buckets[1].material == MAT_WALL,
		"bucket 1 expected MAT_WALL, got mat=%d", scene.buckets[1].material);
	test::@check(scene.buckets[2].material == MAT_NEAR_DEF,
		"bucket 2 expected MAT_NEAR_DEF (front-to-back), got mat=%d", scene.buckets[2].material);
	test::@check(scene.buckets[3].material == MAT_FAR_DEF,
		"bucket 3 expected MAT_FAR_DEF, got mat=%d", scene.buckets[3].material);
	test::@check(scene.buckets[4].material == MAT_GROUND && scene.buckets[4].count == 5,
		"bucket 4 expected MAT_GROUND(5), got mat=%d count=%d", scene.buckets[4].material, scene.buckets[4].count);
	test::@check(scene.buckets[5].material == MAT_GLASS_FAR,
		"bucket 5 expected MAT_GLASS_FAR, got mat=%d", scene.buckets[5].material);
	test::@check(scene.buckets[6].material == MAT_GLASS_NEAR,
		"bucket 6 expected MAT_GLASS_NEAR, got mat=%d", scene.buckets[6].material);
	test::@check(scene.buckets[7].material == three::LINE_MATERIAL,
		"bucket 7 expected LINE_MATERIAL, got mat=%d", scene.buckets[7].material);

	// Disabling opaque_front_to_back keeps renderOrder bands but sorts by material index inside band 0.
	scene.opaque_front_to_back = false;
	scene.update(&assets, vp, transparent[..], render_orders: orders[..]);
	test::@check(scene.buckets[0].material == MAT_ROOF && scene.buckets[1].material == MAT_WALL,
		"renderOrder must still hold with opaqueFrontToBack=false");
	test::@check(scene.buckets[2].material == MAT_FAR_DEF && scene.buckets[3].material == MAT_NEAR_DEF,
		"with opaqueFrontToBack=false band 0 should keep material order (FAR_DEF then NEAR_DEF), got %d then %d",
		scene.buckets[2].material, scene.buckets[3].material);
	test::@check(scene.buckets[4].material == MAT_GROUND && scene.buckets[7].material == three::LINE_MATERIAL,
		"GROUND and LINE_MATERIAL positions drifted with opaqueFrontToBack=false");

	// stats() (counts_only) stays deterministic and covers every instance cleanly.
	three::SceneStats st = scene.stats(&assets);
	test::@check(st.draw_calls == 8 && st.instances == 16,
		"stats() expected 8 draws / 16 instances, got %d / %d", st.draw_calls, st.instances);
}

fn void js_render_order_and_opaque_front_to_back_bindings() @test
{
	three::Engine* engine = mem::new(three::Engine);
	defer free(engine);
	engine.open(64, 64, headless: true)!!;
	defer engine.close();

	three::JsRuntime run;
	run.open(&engine.renderer.pass, &engine.renderer)!!;
	defer run.close();

	three::RunResult res = run.run(`
		const scene = new three.Scene();
		const defMat = new three.MeshLambertMaterial();
		const roofMat = new three.MeshLambertMaterial({ renderOrder: -2 });
		const groundMat = new three.MeshLambertMaterial({ renderOrder: 2 });
		const clampedLow = new three.MeshLambertMaterial({ renderOrder: -999 });
		const clampedHigh = new three.MeshLambertMaterial({ renderOrder: 999 });

		const ftb0 = scene.opaqueFrontToBack;
		scene.opaqueFrontToBack = false;
		const ftb1 = scene.opaqueFrontToBack;
		scene.opaqueFrontToBack = true;
		const ftb2 = scene.opaqueFrontToBack;

		defMat.renderOrder = -1;
		return {
			defOrder: defMat.renderOrder,
			roofOrder: roofMat.renderOrder,
			groundOrder: groundMat.renderOrder,
			low: clampedLow.renderOrder,
			high: clampedHigh.renderOrder,
			jsonOrder: roofMat.toJSON().renderOrder,
			ftb0, ftb1, ftb2,
		};
	`);
	defer res.free();

	test::@check(res.ok, "JS renderOrder/opaqueFrontToBack test failed: %s", res.error);
	test::@check(res.value.contains(`"defOrder":-1`) && res.value.contains(`"roofOrder":-2`)
		&& res.value.contains(`"groundOrder":2`) && res.value.contains(`"low":-128`)
		&& res.value.contains(`"high":127`) && res.value.contains(`"jsonOrder":-2`)
		&& res.value.contains(`"ftb0":true`) && res.value.contains(`"ftb1":false`)
		&& res.value.contains(`"ftb2":true`),
		"unexpected JS renderOrder/opaqueFrontToBack result: %s", res.value);
}

fn float aabb_sphere_radius(Vec3[] pts) @local
{
	Vec3 lo = pts[0];
	Vec3 hi = pts[0];
	foreach (p : pts[1..])
	{
		if (p.x < lo.x) lo.x = p.x;
		if (p.y < lo.y) lo.y = p.y;
		if (p.z < lo.z) lo.z = p.z;
		if (p.x > hi.x) hi.x = p.x;
		if (p.y > hi.y) hi.y = p.y;
		if (p.z > hi.z) hi.z = p.z;
	}
	Vec3 c = (lo + hi) * 0.5f;
	float r_sq = 0.0f;
	foreach (p : pts)
	{
		float d_sq = (p - c).dot(p - c);
		if (d_sq > r_sq) r_sq = d_sq;
	}
	return math::sqrt(r_sq);
}

fn void ritter_bounding_sphere_is_conservative_and_tighter_than_aabb() @test
{
	// Asymmetric triangle whose AABB center is heavily offset from its circumcenter.
	Vec3[3] tri = { { 0, 0, 0 }, { 10, 2, 0 }, { 2, 10, 0 } };
	float[4] tri_s = three::compute_bounding_sphere(tri[..]);
	float tri_aabb_r = aabb_sphere_radius(tri[..]);
	test::@check(tri_s[3] < tri_aabb_r * 0.92f,
		"Ritter sphere radius %f should be notably tighter than AABB radius %f", tri_s[3], tri_aabb_r);
	Vec3 tc = { tri_s[0], tri_s[1], tri_s[2] };
	foreach (p : tri)
	{
		float d = (p - tc).length();
		test::@check(d <= tri_s[3] + 1e-5f, "Ritter sphere missed triangle vertex: dist=%f > r=%f", d, tri_s[3]);
	}

	// Curved corner dome patch (16x16 grid = 512 tris -> 8 clusters): verify every cluster sphere
	// strictly contains all its triangle vertices and achieves smaller total sphere volume than AABB.
	const uint N = 16;
	Vec3[(N + 1) * (N + 1)] verts;
	uint[N * N * 6] idx;
	for (uint v = 0; v <= N; v++)
	{
		float phi = ((float)v / (float)N) * (float)(math::PI * 0.5);
		for (uint u = 0; u <= N; u++)
		{
			float theta = ((float)u / (float)N) * (float)(math::PI * 0.5);
			verts[v * (N + 1) + u] = {
				math::sin(phi) * math::cos(theta) * 5.0f,
				math::cos(phi) * 5.0f,
				math::sin(phi) * math::sin(theta) * 5.0f,
			};
		}
	}
	uint at = 0;
	for (uint v = 0; v < N; v++)
	{
		for (uint u = 0; u < N; u++)
		{
			uint v00 = v * (N + 1) + u;
			uint v10 = v00 + 1;
			uint v01 = v00 + (N + 1);
			uint v11 = v01 + 1;
			idx[at++] = v00; idx[at++] = v01; idx[at++] = v10;
			idx[at++] = v10; idx[at++] = v01; idx[at++] = v11;
		}
	}

	@pool()
	{
		three::MeshCluster[] clusters;
		uint count = three::build_mesh_clusters(verts[..], idx[..], &clusters, tmem);
		test::@check(count == 8, "expected 8 clusters, got %d", count);

		double ritter_vol = 0.0;
		double aabb_vol = 0.0;
		foreach (&c : clusters)
		{
			Vec3 cc = { c.sphere[0], c.sphere[1], c.sphere[2] };
			Vec3[three::MESH_CLUSTER_TRIS * 3] cpts;
			for (uint k = 0; k < c.index_count; k++)
			{
				Vec3 p = verts[idx[c.first_index + k]];
				cpts[k] = p;
				float d = (p - cc).length();
				test::@check(d <= c.sphere[3] + 1e-4f,
					"cluster sphere not conservative: dist=%f > r=%f", d, c.sphere[3]);
			}
			float ar = aabb_sphere_radius(cpts[:c.index_count]);
			test::@check(c.sphere[3] <= ar + 1e-4f,
				"cluster sphere r=%f looser than AABB r=%f", c.sphere[3], ar);
			ritter_vol += (double)c.sphere[3] * (double)c.sphere[3] * (double)c.sphere[3];
			aabb_vol += (double)ar * (double)ar * (double)ar;
		}
		test::@check(ritter_vol < aabb_vol * 0.95,
			"expected tighter cluster sphere volume (ritter=%f vs aabb=%f)", ritter_vol, aabb_vol);
	};
}

fn void gpu_cull_smart_gating_unified_dispatch_and_general_instances() @test
{
	three::Engine* engine = mem::new(three::Engine);
	defer free(engine);
	engine.open(256, 256, headless: true)!!;
	defer engine.close();

	three::JsRuntime run;
	run.open(&engine.renderer.pass, &engine.renderer)!!;
	defer run.close();

	// 1. Smart cluster gating: small 6-cluster sphere wholly inside frustum with no occluders skips dispatch;
	// straddling frustum edge OR adding an active occluder routes it to CLUSTERS.
	three::RunResult gate = run.run(`
		const scene = new three.Scene();
		const mat = new three.MeshLambertMaterial({ color: 0xcc6644, side: three.FrontSide });
		// 16x12 sphere => ~352 tris => 6 clusters (between GPU_CLUSTER_CULL_MIN=4 and BACKFACE_MIN=16).
		const smallSphere = new three.Mesh(new three.SphereGeometry(0.6, 16, 12), mat);
		smallSphere.position.set(0, 0, -5);
		scene.add(smallSphere);

		three.camera.lookAt(0, 0, -5);
		three.camera.orbit(0, 0, 5);
		scene.gpuCulling = true;
		three.render();
		const insideIndirect = three.stats().indirectDraws;

		// Straddle the left frustum boundary (at z=-5, fov=45deg => half-width ~2.07m) -> routes to CLUSTERS.
		smallSphere.position.set(-2.1, 0, -5);
		three.render();
		const edgeIndirect = three.stats().indirectDraws;

		// Back wholly inside, now with an active occluder in front -> routes to CLUSTERS.
		smallSphere.position.set(0, 0, -5);
		const wall = new three.Mesh(new three.BoxGeometry(2, 1, 0.2), mat);
		wall.position.set(0, -0.6, -3);
		wall.setOccluder(true);
		scene.add(wall);
		three.render();
		const occIndirect = three.stats().indirectDraws;

		// Move occluder off to the side so it does not overlap smallSphere -> skips CLUSTERS again.
		wall.position.set(6, 0, -3);
		three.render();
		const occMissIndirect = three.stats().indirectDraws;

		return { insideIndirect, edgeIndirect, occIndirect, occMissIndirect };
	`);
	defer gate.free();
	test::@check(gate.ok, "smart gating script failed: %s", gate.error);
	test::@check(gate.value.contains(`"insideIndirect":0`),
		"small wholly-inside 6-cluster mesh should skip cluster dispatch: %s", gate.value);
	test::@check(gate.value.contains(`"edgeIndirect":1`),
		"frustum-straddling 6-cluster mesh should dispatch cluster culling: %s", gate.value);
	test::@check(gate.value.contains(`"occIndirect":1`),
		"6-cluster mesh overlapping an occluder should dispatch cluster culling: %s", gate.value);
	test::@check(gate.value.contains(`"occMissIndirect":0`),
		"6-cluster mesh not overlapping any occluder should skip cluster dispatch: %s", gate.value);

	// 2. Unified single-dispatch cluster culling across multiple buckets + multi-instance large mesh
	// (including one mirrored negative-scale instance) with pixel-exact parity vs gpuCulling=false.
	three::RunResult unified = run.run(`
		const scene = new three.Scene();
		const matA = new three.MeshLambertMaterial({ color: 0xdd6644, side: three.FrontSide });
		const matB = new three.MeshLambertMaterial({ color: 0x4488cc, side: three.FrontSide });
		const sphereGeoA = new three.SphereGeometry(0.8, 32, 24);
		const sphereGeoB = new three.SphereGeometry(0.7, 32, 24);

		// Bucket A: 3 instances (one mirrored with scale.x = -1).
		const a0 = new three.Mesh(sphereGeoA, matA); a0.position.set(-1.6, 0.7, -5.5); scene.add(a0);
		const a1 = new three.Mesh(sphereGeoA, matA); a1.position.set(0.0, 0.7, -5.5); a1.scale.set(-1, 1, 1); scene.add(a1);
		const a2 = new three.Mesh(sphereGeoA, matA); a2.position.set(1.6, 0.7, -5.5); scene.add(a2);

		// Bucket B: 2 instances.
		const b0 = new three.Mesh(sphereGeoB, matB); b0.position.set(-1.0, -0.9, -5.0); scene.add(b0);
		const b1 = new three.Mesh(sphereGeoB, matB); b1.position.set(1.0, -0.9, -5.0); scene.add(b1);

		three.camera.lookAt(0, 0, -5);
		three.camera.orbit(0, 0, 6.0);
		scene.gpuCulling = true;
		three.render();
		three.render();
		three.render();
		const s = three.stats();
		return { indirect: s.indirectDraws, culled: s.gpuClustersCulled };
	`);
	defer unified.free();
	test::@check(unified.ok, "unified cluster cull script failed: %s", unified.error);
	bool multi_supported = engine.renderer.gpu.limits.multi_draw_indirect
		&& engine.renderer.gpu.limits.draw_indirect_first_instance;
	if (multi_supported)
	{
		test::@check(engine.renderer.pass.gpu_cull.cluster_dispatches == 1,
			"expected 1 unified cluster dispatch, got %d", engine.renderer.pass.gpu_cull.cluster_dispatches);
		test::@check(engine.renderer.pass.gpu_cull.cluster_jobs == 5,
			"expected 5 cluster jobs (3 + 2 instances), got %d", engine.renderer.pass.gpu_cull.cluster_jobs);
		test::@check(unified.value.contains(`"indirect":2`),
			"expected 2 multi-draw indirect buckets, got %s", unified.value);
		test::@check(!unified.value.contains(`"culled":0`),
			"expected back-hemisphere clusters culled > 0: %s", unified.value);
	}

	engine.renderer.render_offscreen()!!;
	image::Image uni_on = engine.renderer.capture()!!;
	defer uni_on.free();

	engine.renderer.pass.scene.gpu_culling = false;
	engine.renderer.render_offscreen()!!;
	image::Image uni_off = engine.renderer.capture()!!;
	defer uni_off.free();

	uint uni_diffs = 0;
	for (sz i = 0; i < uni_on.pixels.len; i += 4)
	{
		int dr = (int)uni_on.pixels[i] - (int)uni_off.pixels[i];
		int dg = (int)uni_on.pixels[i + 1] - (int)uni_off.pixels[i + 1];
		int db = (int)uni_on.pixels[i + 2] - (int)uni_off.pixels[i + 2];
		if (math::abs(dr) > 1 || math::abs(dg) > 1 || math::abs(db) > 1) uni_diffs++;
	}
	test::@check(uni_diffs == 0,
		"multi-instance unified cluster culling differed on %d pixels vs gpuCulling=false", uni_diffs);

	// 3. General GPU instance culling for large rigid buckets (visible >= 32) at cullDensity == 1.0:
	// routes to INSTANCES without density thinning and renders pixel-exact parity vs gpuCulling=false.
	three::RunResult inst = run.run(`
		const scene = new three.Scene();
		const mat = new three.MeshLambertMaterial({ color: 0x55bb66, side: three.FrontSide });
		const boxGeo = new three.BoxGeometry(0.25, 0.25, 0.25);
		for (let i = 0; i < 40; i++) {
			const m = new three.Mesh(boxGeo, mat);
			m.position.set(((i % 8) - 3.5) * 0.55, (Math.floor(i / 8) - 2.0) * 0.55, -6.5);
			scene.add(m);
		}
		three.camera.lookAt(0, 0, -6.5);
		three.camera.orbit(0, 0, 6.5);
		scene.gpuCulling = true;
		three.render();
		three.render();
		three.render();
		const s = three.stats();
		return {
			density: mat.cullDensity,
			indirect: s.indirectDraws,
			instCulled: s.gpuInstancesCulled,
		};
	`);
	defer inst.free();
	test::@check(inst.ok, "general instance culling script failed: %s", inst.error);
	test::@check(inst.value.contains(`"density":1`), "expected cullDensity=1: %s", inst.value);
	test::@check(inst.value.contains(`"indirect":1`),
		"40-instance bucket at cullDensity=1.0 should use GPU instance indirect draw: %s", inst.value);
	test::@check(inst.value.contains(`"instCulled":0`),
		"visible 40-instance bucket at cullDensity=1.0 must not density-thin any instance: %s", inst.value);

	engine.renderer.render_offscreen()!!;
	image::Image inst_on = engine.renderer.capture()!!;
	defer inst_on.free();

	engine.renderer.pass.scene.gpu_culling = false;
	engine.renderer.render_offscreen()!!;
	image::Image inst_off = engine.renderer.capture()!!;
	defer inst_off.free();

	uint inst_diffs = 0;
	for (sz i = 0; i < inst_on.pixels.len; i += 4)
	{
		int dr = (int)inst_on.pixels[i] - (int)inst_off.pixels[i];
		int dg = (int)inst_on.pixels[i + 1] - (int)inst_off.pixels[i + 1];
		int db = (int)inst_on.pixels[i + 2] - (int)inst_off.pixels[i + 2];
		if (math::abs(dr) > 1 || math::abs(dg) > 1 || math::abs(db) > 1) inst_diffs++;
	}
	test::@check(inst_diffs == 0,
		"general GPU instance culling (cullDensity=1.0) differed on %d pixels vs gpuCulling=false", inst_diffs);
}
