<*
 Runtime GPU texture baking — `mesh.bakeTexture()` and `material.replaceBaseColor`.

 Bakes a tiled, vertex-masked `LayeredMaterial` directly into a mipmapped GPU texture with no
 CPU readback, then verifies that rendering with `MeshLambertMaterial({ map, replaceBaseColor })`
 matches the live layered render, clamps UV edges, supports built-in materials, and validates errors.
*>
module three_tests::bake_texture;

import three;
import three_tests::device;
import image;
import std::core::test;

const uint W = 160;
const uint H = 160;

macro @with_js(; @body(three::JsRuntime* run, three::Renderer* renderer))
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();

	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();

	@body(&runtime, renderer);
}

fn uint max_channel_diff(image::Image* a, image::Image* b)
{
	if (a.width != b.width || a.height != b.height) return 255;
	uint worst = 0;
	foreach (i, byte : a.pixels)
	{
		if (i % 4 == 3) continue;
		uint delta = byte > b.pixels[i] ? (uint)(byte - b.pixels[i]) : (uint)(b.pixels[i] - byte);
		if (delta > worst) worst = delta;
	}
	return worst;
}

fn double mean_channel_diff(image::Image* a, image::Image* b)
{
	if (a.width != b.width || a.height != b.height) return 255.0;
	ulong total = 0;
	ulong count = 0;
	foreach (i, byte : a.pixels)
	{
		if (i % 4 == 3) continue;
		total += byte > b.pixels[i] ? (ulong)(byte - b.pixels[i]) : (ulong)(b.pixels[i] - byte);
		count++;
	}
	return count > 0 ? (double)total / (double)count : 0.0;
}

fn image::Image capture_frame(three::Renderer* renderer)
{
	return renderer.capture()!!;
}

fn void bake_layered_terrain_matches_live_render() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult setup = run.run(`
			const scene = new three.Scene();
			three.scene = scene;
			three.light.direction = [0.3, 1.0, 0.2];
			three.light.intensity = 1.0;
			three.light.ambient = 0.35;

			function makeTile(a, b) {
				const data = new Uint8Array(16 * 16 * 4);
				for (let y = 0; y < 16; y++) {
					for (let x = 0; x < 16; x++) {
						const c = (((x >> 2) + (y >> 2)) & 1) ? a : b;
						const i = (y * 16 + x) * 4;
						data[i] = c[0]; data[i + 1] = c[1]; data[i + 2] = c[2]; data[i + 3] = 255;
					}
				}
				return new three.DataTexture(data, 16, 16);
			}

			const grass = makeTile([64, 150, 48], [84, 175, 58]);
			const path  = makeTile([196, 140, 82], [174, 118, 66]);
			const sand  = makeTile([220, 200, 145], [202, 182, 128]);

			const segs = 8;
			const side = segs + 1;
			const heights = new Float64Array(side * side);
			const colors = new Uint8Array(side * side * 4);
			for (let j = 0; j < side; j++) {
				for (let i = 0; i < side; i++) {
					const idx = (j * side + i) * 4;
					// Left half painted with path (r), bottom-right with sand (g).
					colors[idx]     = i <= 3 ? 255 : 0;
					colors[idx + 1] = (i >= 5 && j >= 4) ? 255 : 0;
					colors[idx + 2] = 0;
					colors[idx + 3] = 0;
				}
			}
			const geom = new three.TerrainGeometry({ width: 4, depth: 4, segments: segs, heights, colors });
			const layered = new three.LayeredMaterial({
				roughness: 0.95,
				layers: [
					{ name: 'grass', map: grass },
					{ name: 'sand',  map: sand, maskSource: 'vertexColor', mask: 'g' },
					{ name: 'path',  map: path, maskSource: 'vertexColor', mask: 'r' },
				],
			});
			layered.repeat = [4, 4];

			globalThis.terrain = new three.Mesh(geom, layered);
			scene.add(terrain);

			three.camera.lookAt(0, 0, 0);
			three.camera.orbit(0, 88, 5.2);
		`);
		defer setup.free();
		test::@check(setup.ok, "setup failed: %s", setup.error);

		image::Image live_img = capture_frame(renderer);
		defer live_img.free();

		three::RunResult baked = run.run(`
			const tex = terrain.bakeTexture({ size: 256 });
			const pixels = tex.read();
			const info = [tex.width, tex.height, tex.levels, tex.colorSpace, pixels.length].join(' ');
			const flat = new three.MeshLambertMaterial({
				map: tex,
				roughness: 0.95,
				replaceBaseColor: true,
			});
			terrain.material = flat;
			const noMip = terrain.bakeTexture({ size: 64, generateMipmaps: false, material: flat });
			const nmLevels = noMip.levels;
			noMip.dispose();
			tex.dispose(); // material still holds a reference
			return info + ' | ' + nmLevels + ' | ' + flat.replaceBaseColor;
		`);
		defer baked.free();
		test::@check(baked.ok, "bake failed: %s", baked.error);
		test::@check(
			baked.value == `"256 256 9 srgb 262144 | 1 | true"`,
			"unexpected bake metadata: %s", baked.value
		);

		image::Image baked_img = capture_frame(renderer);
		defer baked_img.free();

		double mean_diff = mean_channel_diff(&live_img, &baked_img);
		test::@check(mean_diff < 3.0, "baked terrain diverged from live layered render: mean diff %.2f", mean_diff);
	};
}

fn void baked_texture_clamps_uv_edges() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult res = run.run(`
			const scene = new three.Scene();
			three.scene = scene;
			three.light.intensity = 0;
			three.light.ambient = 1.0;

			// Left edge bright red, right edge bright blue.
			const mat = new three.ShaderMaterial({
				fragment: 'return s.uv.x < 0.5 ? float3(1.0, 0.0, 0.0) : float3(0.0, 0.0, 1.0);',
			});
			const plane = new three.Mesh(new three.PlaneGeometry(2, 2), mat);
			scene.add(plane);

			const clamped = plane.bakeTexture({ size: 64, clamp: true });
			const repeated = plane.bakeTexture({ size: 64, clamp: false });

			// Sample strictly past u=0 (-0.1) — clamped must stay red, repeated wraps to blue.
			const probe = new three.ShaderMaterial({
				textures: { tex: clamped },
				fragment: 'return s.textures.tex.Sample(float2(-0.05, 0.5)).rgb;',
			});
			plane.material = probe;
			const cBytes = plane.bakeTexture({ size: 16, generateMipmaps: false }).read();

			probe.textures.tex = repeated;
			const rBytes = plane.bakeTexture({ size: 16, generateMipmaps: false }).read();

			clamped.dispose();
			repeated.dispose();
			return [cBytes[0], cBytes[2], rBytes[0], rBytes[2]].join(' ');
		`);
		defer res.free();
		test::@check(res.ok, "clamp test failed: %s", res.error);
		// cBytes: high red, low blue; rBytes: low red, high blue.
		test::@check(res.value == `"255 0 0 255"`, "expected clamped red and repeated blue, got %s", res.value);
	};
}

fn void bake_texture_validates_inputs() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult res = run.run(`
			const scene = new three.Scene();
			three.scene = scene;
			const mesh = new three.Mesh(new three.PlaneGeometry(1, 1));
			const errs = [];
			try { mesh.bakeTexture(); } catch (e) { errs.push(e.message.includes('scene')); }
			scene.add(mesh);
			try { mesh.bakeTexture({ size: 8 }); } catch (e) { errs.push(e.message.includes('16')); }
			try { mesh.bakeTexture({ bogus: true }); } catch (e) { errs.push(e.message.includes('bogus')); }
			// Built-in default material bakes cleanly.
			const tex = mesh.bakeTexture({ size: 32 });
			const ok = tex.width === 32 && tex.height === 32 && tex.levels === 6;
			tex.dispose();
			return errs.join(',') + ':' + ok;
		`);
		defer res.free();
		test::@check(res.ok, "validation test failed: %s", res.error);
		test::@check(res.value == `"true,true,true:true"`, "unexpected validation result: %s", res.value);
	};
}
