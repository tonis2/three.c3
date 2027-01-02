<*
 Material layers: `CUSTOM_materials_layers` from a file, and the shading body a
 stack generates.

	`c3c test --trust=full --test-noleak --test-filter three_tests::layers`

 The fixture is `test/fixtures/layered.glb`, written by `make_layered.py` and
 checked in beside it so that what the binary holds is readable. Three of its
 pieces are load-bearing in a way their names do not say, and each has a check
 here that fails when it is removed:

 - **The three masked layers all read one image**, differing only in channel, so
   `hoist_shared_mask` has something to hoist. Without the hoist the file still
   renders correctly and spends four sampler bindings where it needs one — which
   is invisible until a fifth layer is refused for a budget that was never really
   full.
 - **`weathered` masks itself with the image `terrain` uses as its base colour**,
   so image 0 is decoded once as sRGB and once as linear. That is the only thing
   in the suite that fails when `ImageMemo.space` is deleted, and it fails as two
   slots collapsing into one rather than as an error.
 - **One layer's mask is `VERTEX_COLOR`**, reading a channel of a COLOR_0 the mesh
   carries. Both halves have to survive the import — the source and the channel —
   and a loader that dropped either leaves a layer with no mask, which covers
   everything and reads as the blend modes being broken. The two meshes that carry
   the attribute store it at two different widths, because the reader has a branch
   per width and only one of them is what an exporter writes.

 The JS half is asserted on the *generated source* rather than on pixels, which is
 the opposite of `three_tests::texture`'s rule and is deliberate: a layer stack's
 output is one lerp chain and a wrong blend mode produces a perfectly plausible
 picture, while the text says in one line which mode was emitted. The stack is
 compiled as well — `createMaterial` runs the compiler on it — so "it generates" and "it
 is valid shady" are both covered without a frame being rendered.
*>
module three_tests::layers;

import three;
import three_tests::device;
import vk;
import image;
import image::png;
import gltf;
import std::core::test;
import std::io::file;
import std::math;

const String FIXTURE = "test/fixtures/layered.glb";

const uint W = 200;
const uint H = 150;

macro @with_js_gpu(; @body(three::JsRuntime* run))
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();

	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();

	@body(&runtime);
}

<*
 Run one script and hand back what it returned, failing the test if it threw.

 The scripts below are long enough that a bare `run` plus two checks at every call
 site would be most of the file. `what` names the check in the failure so a red
 line says which script broke rather than only which assertion.
*>
macro String? script(three::JsRuntime* run, String what, String source)
{
	three::RunResult result = run.run(source);
	defer result.free();
	if (!result.ok)
	{
		test::@check(false, "%s: %s", what, result.error);
		return "";
	}
	return result.value.copy(mem);
}

<*
 How many pixels are close to a colour — `js_test`'s `count_near`, which is in
 another module and is the same three subtractions.

 The tolerance is wide for the same reason it is there: what is asserted is which
 value reached the shader, not what the encode did to its last few bits.
*>
fn uint near(image::Image* shot, int r, int g, int b, int tolerance = 24)
{
	uint found = 0;
	for (sz i = 0; i < shot.pixels.len; i += 4)
	{
		int dr = (int)shot.pixels[i] - r;
		int dg = (int)shot.pixels[i + 1] - g;
		int db = (int)shot.pixels[i + 2] - b;
		if (math::abs(dr) <= tolerance && math::abs(dg) <= tolerance && math::abs(db) <= tolerance) found++;
	}
	return found;
}

// How many times `needle` occurs in `haystack`. `String.contains` answers whether
// a line was emitted; the checks below need to know that it was emitted *once*.
fn uint count_of(String haystack, String needle)
{
	uint found = 0;
	for (sz i = 0; i + needle.len <= haystack.len; i++)
	{
		if (haystack[i:needle.len] == needle) found++;
	}
	return found;
}

// ============================================================================
// The importer
// ============================================================================

<*
 A file authored with the extension arrives as a stack, and one without it does
 not arrive as an empty stack.

 The two answers have to be different. `null` means the material never carried the
 extension and `[]` would mean it carried one with nothing in it — and a script
 deciding whether to build a `LayeredMaterial` at all reads exactly this.
*>
fn void a_layered_material_reaches_the_script_and_a_plain_one_does_not() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the stack imports", `
			const asset = three.load("test/fixtures/layered.glb");
			const stack = asset.mesh("terrain").layers;
			return ({
				meshes: asset.meshes,
				plain: asset.mesh("plain").layers,
				count: stack.layers.length,
				names: stack.layers.map(l => l.name),
				blends: stack.layers.map(l => l.blend),
			});
		`)!!;
		defer answer.free(mem);

		test::@check(answer.contains(`"plain":null`), "a material with no extension has no stack: %s", answer);
		test::@check(answer.contains(`"count":5`), "every layer crosses, disabled ones included: %s", answer);
		test::@check(
			answer.contains(`["rock","moss","snow","off","painted"]`),
			"in the file's own order, with the file's own names: %s",
			answer
		);
		// The ordinals are `gltf.c3l`'s and the names are the prelude's, so this is
		// the one check that the two ends of that translation agree.
		test::@check(
			answer.contains(`["mix","multiply","screen","add","overlay"]`),
			"and each blend mode is named from its ordinal: %s",
			answer
		);
	};
}

<*
 Every layer masked by one image reads one sampler, not one each.

 The hoist. Three layers name texture 1 and differ only in `channel`, which is the
 arrangement the extension's channel field exists for — so the stack carries the
 mask and the layers carry `null`. A file that got this wrong would render
 identically and spend three bindings of the eight a material has.
*>
fn void one_mask_read_by_three_layers_is_one_texture() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the mask hoists", `
			const stack = three.load("test/fixtures/layered.glb").mesh("terrain").layers;
			return ({
				shared: stack.mask !== null,
				space: stack.mask.colorSpace,
				own: stack.layers.map(l => l.maskTexture === null),
				channels: stack.layers.map(l => l.mask),
				sources: stack.layers.map(l => l.maskSource),
				inverted: stack.layers.map(l => l.invert),
			});
		`)!!;
		defer answer.free(mem);

		test::@check(answer.contains(`"shared":true`), "the stack carries the shared mask: %s", answer);
		// A mask is a weight rather than a colour. Through an sRGB view every one
		// of them is read through a transfer function it was never encoded with.
		test::@check(
			answer.contains(`"space":"srgb-linear"`),
			"and it was uploaded linear, because its channels are numbers: %s",
			answer
		);
		test::@check(
			answer.contains(`"own":[true,true,true,true,true]`),
			"so no layer holds a mask of its own: %s",
			answer
		);
		test::@check(
			answer.contains(`"channels":["r","g","b","a","g"]`),
			"each layer keeps the channel it read: %s",
			answer
		);
		// The channel and the source are two fields, so the last layer's `g` is the
		// green of the mesh's colour attribute and the second layer's is the green
		// of the shared image. A translation that folded them into one would have to
		// pick, and the picture is wrong either way it picks.
		test::@check(
			answer.contains(`"sources":["texture","texture","texture","texture","vertexColor"]`),
			"and where it read it from: %s",
			answer
		);
		test::@check(answer.contains(`"inverted":[false,false,true,false,false]`), "and its invert: %s", answer);
	};
}

<*
 One glTF image read as a colour and as a mask is two texture slots.

 **The check that fails when `ImageMemo.space` is deleted**, and it fails silently
 in the worst way: the memo answers the mask with the sRGB slot, the picture is
 right, nothing errors, and every weight in the stack is wrong by the sRGB
 transfer curve. `claim_texture` already treated the colourspace as part of a
 texture's identity; the memo standing in front of it did not.

 `weathered` exists in the fixture for this and nothing else — the two readings
 have to come from different primitives, because the memo is per file.
*>
fn void one_image_used_as_a_colour_and_as_a_mask_is_two_uploads() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the colourspaces split", `
			const asset = three.load("test/fixtures/layered.glb");
			// terrain's base colour is image 0, read sRGB. weathered masks itself
			// with the same image, read linear.
			const terrain = asset.mesh("terrain").layers;
			const weathered = asset.mesh("weathered").layers;
			return ({
				maskSpace: weathered.mask.colorSpace,
				maskSize: [weathered.mask.width, weathered.mask.height],
				// The stack's own mask is texture 1 and weathered's is image 0, so
				// two different slots is the answer either way; what this asserts is
				// that the *linear* one exists at all.
				sharedIsOther: terrain.mask.width !== weathered.mask.width
					|| terrain.mask.colorSpace === weathered.mask.colorSpace,
				layer: weathered.layers[0].blend,
			});
		`)!!;
		defer answer.free(mem);

		test::@check(
			answer.contains(`"maskSpace":"srgb-linear"`),
			"the same image read as a mask comes back linear: %s",
			answer
		);
		test::@check(answer.contains(`"maskSize":[8,8]`), "and it is the image it named: %s", answer);
		test::@check(answer.contains(`"layer":"multiply"`), "with its layer intact: %s", answer);
	};
}

<*
 A layer's own alpha and its opacity are one number by the time a script sees it.

 The extension carries both — `baseColorFactor.a` is the layer material's
 transparency and `opacity` is how much of the layer is applied — and they always
 appear together. Folding them at the boundary means the generated shader has one
 multiply rather than two, and means a script reading `opacity` back gets the
 number that is actually in effect.

 0.5 and 0.6 in the fixture, because 0.3 is a value neither of them has alone: a
 loader that dropped either one would produce a plausible number.
*>
fn void a_layers_alpha_and_its_opacity_are_folded_together() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the opacities fold", `
			const stack = three.load("test/fixtures/layered.glb").mesh("terrain").layers;
			const moss = stack.layers[1];
			return ({ folded: Math.round(moss.opacity * 1000) / 1000, tint: moss.tint.map(c => Math.round(c * 100) / 100) });
		`)!!;
		defer answer.free(mem);

		test::@check(answer.contains(`"folded":0.3`), "0.5 opacity times 0.6 alpha is 0.3: %s", answer);
		test::@check(answer.contains(`"tint":[0.2,0.6,0.25]`), "and the rgb is the factor's: %s", answer);
	};
}

<*
 The importer carries the extension's PBR half and its relief, and leaves behind
 only the part nothing shades.

 The fixture writes a `metallicFactor` and a `roughnessFactor` on its first layer
 and a `heightTexture` with a `bump` on the base, and all four have somewhere to
 go now: a second blend chain for the pair and `parallax_uv` for the height.
 `subsurface` is the one thing still dropped, because it needs a light transport
 this renderer does not have and an API surface that provably changes no pixel
 costs more to discover than it is worth.

 **The layers that state nothing are the other half of this**, and the reason it
 checks two layers rather than one. glTF defaults `metallicFactor` and
 `roughnessFactor` to 1, and `gltf.c3l` cannot tell a layer that wrote them from
 one that left them out — so carried through as parsed, the moss layer would
 import as fully metallic and so would every other layer in every file. The rule
 the tint already follows is the rule here: a default is not a statement.
*>
fn void the_pbr_half_crosses_and_only_subsurface_is_left_behind() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the pbr half crosses", `
			const round = (v) => Math.round(v * 1000) / 1000;
			const stack = three.load("test/fixtures/layered.glb").mesh("terrain").layers;
			return ({
				fields: Object.keys(stack.layers[0]).sort(),
				// Rounded, because a float widened to a double prints its whole tail:
				// 0.8 arrives as 0.800000011920929.
				rockPair: [stack.layers[0].metalness, round(stack.layers[0].roughness)],
				rockStates: "metalness" in stack.layers[0],
				mossStates: "metalness" in stack.layers[1],
				base: [stack.height !== null, stack.bump.strength, round(stack.bump.distance)],
			});
		`)!!;
		defer answer.free(mem);

		test::@check(answer.contains(`"rockPair":[0.25,0.8]`), "the file's own pair crossed: %s", answer);
		test::@check(answer.contains(`"base":[true,0.5,0.1]`), "and the base's height and bump: %s", answer);
		test::@check(answer.contains(`"rockStates":true`), "the layer that wrote a pair carries it: %s", answer);
		// And the one that wrote neither carries neither, so the material's own
		// numbers reach the frame untouched where it covers.
		test::@check(answer.contains(`"mossStates":false`), "the one that wrote neither carries neither: %s", answer);
		test::@check(!answer.contains("subsurface"), "subsurface is nobody's field: %s", answer);
	};
}

// ============================================================================
// The generator
// ============================================================================

<*
 `bump.steps` marches the base height instead of stepping it once, and the march
 is what moves the mask's uv too. A layer's bump refuses the option by name.
*>
fn void a_marched_base_height_generates_the_march() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "a marched stack compiles", `
			const px = new Uint8Array(4 * 4 * 4).fill(128);
			const data = () => new three.DataTexture(px, 4, 4, { colorSpace: three.LinearSRGBColorSpace });
			const mat = new three.LayeredMaterial({
				height: data(),
				mask: data(),
				bump: { distance: 0.05, steps: 24 },
				layers: [{ tint: [1, 0, 0], mask: 'r' }],
			});
			let refused = '';
			try {
				new three.LayeredMaterial({ layers: [{ height: data(), bump: { steps: 8 } }] });
			} catch (e) { refused = e.message; }
			return mat.fragment + '|' + refused;
		`)!!;
		defer answer.free(mem);

		test::@check(
			answer.contains("float2 puv = parallax_occlusion_uv(s, s.textures.base_height_map, s.uv, ddx(s.uv), ddy(s.uv), 0.05, 24u, bh);"),
			"the base height is marched: %s",
			answer
		);
		test::@check(
			answer.contains("float2 muv = s.mesh_uv + parallax_mesh_shift(puv - s.uv);"),
			"and the mask follows the marched uv: %s",
			answer
		);
		test::@check(!answer.contains("parallax_shift("), "with no single-step solve beside it: %s", answer);
		test::@check(
			answer.contains("bump.steps is only on the material's own bump"),
			"a layer's bump refuses steps: %s",
			answer
		);
	};
}

<*
 A stack imported from a file compiles, and the body says what it did.

 The whole five-layer stack, as the file wrote it. Every assertion here is on a
 line of shady that is only there if one specific thing was carried across
 correctly.
*>
fn void an_imported_stack_generates_the_shader_it_describes() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "an imported stack compiles", `
			const stack = three.load("test/fixtures/layered.glb").mesh("terrain").layers;
			const mat = new three.LayeredMaterial(stack);
			return mat.fragment;
		`)!!;
		defer answer.free(mem);

		// One sample of the shared mask for the whole stack, read by channel — at the
		// mesh's own uv rather than the material's, and parallax-shifted in that uv,
		// because the fixture's base carries a height map and relief moves everything
		// on the surface rather than one image on it. The shift is the surface's own,
		// solved once and divided by `material.repeat` to reach the mesh's uv, rather
		// than a second solve of the same frame.
		test::@check(
			answer.contains("float2 muv = parallax_step(s.mesh_uv, parallax_mesh_shift(pshift), bh, 0.05);"),
			"the relief reaches the mesh's uv without a second solve: %s",
			answer
		);
		test::@check(answer.contains("float4 mask = s.textures.layer_mask.Sample(muv);"), "the mask is sampled once: %s", answer);
		test::@check(answer.contains("float w0 = mask.r;"), "layer 0 reads red: %s", answer);
		test::@check(answer.contains("float w2 = 1.0 - mask.b;"), "and layer 2 reads blue, inverted: %s", answer);

		// The blend mode is the choice of expression rather than a runtime compare.
		test::@check(answer.contains("c = lerp(c, b0, w0);"), "MIX is the layer itself: %s", answer);
		test::@check(answer.contains("c = lerp(c, c * b1, w1);"), "MULTIPLY is a multiply: %s", answer);
		test::@check(
			answer.contains("c = lerp(c, 1.0 - (1.0 - c) * (1.0 - b2), w2);"),
			"SCREEN is a screen: %s",
			answer
		);

		// The disabled layer emitted nothing at all — no sampler, no lerp.
		test::@check(!answer.contains("b3"), "the disabled layer is absent rather than multiplied by zero: %s", answer);

		// A normal map anywhere in the stack means one decode at the bottom.
		test::@check(answer.contains("mapped_normal(s, nt)"), "one cotangent frame for the stack: %s", answer);
		test::@check(answer.contains("+ e;"), "and the emissive is added after the light: %s", answer);

		// The base material's height map, with `bump` folded into the one number the
		// shader carries: the fixture's strength 0.5 times its distance 0.1. Sampled
		// into a local because the mask's uv is solved from the same height.
		test::@check(
			answer.contains("float bh = s.textures.base_height_map.Sample(s.uv).r;"),
			"the base height is read once: %s",
			answer
		);
		test::@check(
			answer.contains("float2 pshift = parallax_shift(s, ddx(s.uv), ddy(s.uv), 0.05);"),
			"the frame is solved once for the whole stack: %s",
			answer
		);
		test::@check(
			answer.contains("float2 puv = parallax_step(s.uv, pshift, bh, 0.05);"),
			"the base relief moves the uv: %s",
			answer
		);
		// And the base colour is rebuilt at the moved uv rather than taken from
		// `s.albedo`, which the template already sampled at the unmoved one.
		test::@check(answer.contains("float3 c = base_albedo(s, puv);"), "the base colour follows it: %s", answer);

		// The second chain, from the one layer whose file states a pair. The other
		// four state neither, and a default is not a statement — so nothing is
		// emitted for them and the material's own numbers carry through.
		test::@check(answer.contains("float rough0 = 0.8;"), "the rock's roughness crossed: %s", answer);
		test::@check(answer.contains("float metal0 = 0.25;"), "and its metalness: %s", answer);
		test::@check(!answer.contains("rough1"), "the layers that stated nothing state nothing: %s", answer);
		test::@check(
			answer.contains("s.roughness = saturate(rough);") && answer.contains("s.metalness = saturate(metal);"),
			"and the pair goes back where standard() reads it: %s",
			answer
		);
	};
}

<*
 A vertex-colour mask reads the attribute, and costs no binding to do it.

 This was a refusal until the draw buffer, and the refusal was honest: the meshes
 here carried positions, normals and uvs, and the fourth stream could not be added
 because the geometry contract was pushed per draw against the 128 bytes every
 material's uniforms were also spending. Moving the contract into a `DrawRecord`
 is what paid for it.

 Two things are checked and the second is the one that would rot: the weight comes
 from `s.vertex_mask`, and the layer declares **no sampler** for it. A mask that
 quietly took a binding would work, look right, and cost one of the eight a
 material has — which is exactly the failure `hoist_shared_mask` exists to prevent
 one field along.

 `vertex_mask` and not `vertex_color`, which is the whole of the third check: the
 two are the same varying read with two identities, and the mask one is 0 on a mesh
 that carries no COLOR_0 where the tint one is white. Generating `s.vertex_color`
 here compiles, renders and covers every unpainted mesh in the level with the
 layer.
*>
fn void a_vertex_colour_mask_reads_the_attribute() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the vertex mask generates", `
			const stack = three.load("test/fixtures/layered.glb").mesh("terrain").layers;
			const fromFile = new three.LayeredMaterial(stack);
			const byHand = new three.LayeredMaterial({
				layers: [{ tint: [1, 0, 0], maskSource: "vertexColor", invert: true }],
			});
			return ({
				file: fromFile.fragment,
				samplers: Object.keys(fromFile.textures),
				hand: byHand.fragment,
				handSamplers: Object.keys(byHand.textures),
			});
		`)!!;
		defer answer.free(mem);

		// The file's own `painted` layer, which named channel G.
		test::@check(
			answer.contains(`float w4 = s.vertex_mask.g;`),
			"the file's vertex mask reads the channel it named: %s",
			answer
		);
		test::@check(
			!answer.contains("layer4_mask"),
			"and declares no sampler to do it: %s",
			answer
		);
		// By hand, with no channel given: red, and inverted.
		test::@check(
			answer.contains(`float w0 = 1.0 - s.vertex_mask.r;`),
			"a source with no channel reads red, and invert still applies: %s",
			answer
		);
		test::@check(
			answer.contains(`"handSamplers":[]`),
			"a stack masked only by the attribute binds nothing at all: %s",
			answer
		);
	};
}

<*
 The attribute reaches the pixels, at both widths a file may store it in.

 The one check here that is not about generated text, because the thing under test
 is not the generator: it is a stream uploaded per mesh, a flag bit, a pointer in
 the draw record and a varying. Every one of those can be wrong in a way that
 still compiles, and three of them produce a plausible picture.

 Three quads, one material, `return s.vertex_color.rgb`. `terrain` stores its
 colours as normalized unsigned bytes and `weathered` as floats — the two branches
 of `read_colors` — and `plain` carries no attribute at all, so the white it comes
 back as is the default the vertex stage writes rather than anything the file said.
 A stream read at the wrong width does not produce another flat colour; it
 produces noise, or nothing.
*>
fn void the_colour_attribute_reaches_the_pixels() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "three quads render", `
			const asset = three.load("test/fixtures/layered.glb");
			const scene = new three.Scene();
			const paint = new three.ShaderMaterial({
				fragment: "fn float3 shade(Surface s) { return s.vertex_color.rgb; }",
			});
			for (const name of ["terrain", "weathered", "plain"]) {
				const mesh = new three.Mesh(asset.mesh(name));
				mesh.material = paint;
				scene.add(mesh);
			}
			three.camera.lookAt(0, 0, 0);
			three.camera.orbit(0, 0, 4);
			three.render(scene);
			return ({ drawn: three.stats().drawCalls });
		`)!!;
		defer answer.free(mem);

		image::Image shot = run.renderer.capture()!!;
		defer shot.free();

		// The target encodes on write, so a linear 0.251 arrives as 137 rather than
		// as 64. That is the same rule `s.albedo` follows and the reason COLOR_0 is
		// not decoded on the way in: glTF defines it linear.
		uint bytes = near(&shot, 0, 255, 137);
		uint floats = near(&shot, 255, 0, 0);
		uint absent = near(&shot, 255, 255, 255);

		test::@check(bytes > 200, "the byte-stored attribute is on screen, got %d pixels", bytes);
		test::@check(floats > 200, "the float-stored one too, got %d pixels", floats);
		test::@check(absent > 200, "and a mesh without one is white, got %d pixels", absent);
	};
}

<*
 The same attribute read as a weight is zero on a mesh that never carried one.

 `s.vertex_color` is white where the file painted nothing, which is the identity
 for a tint and exactly the wrong answer for a mask: a moss layer masked by red
 covers every unpainted mesh in the level completely, and that is what
 `~/Documents/FF9/evil_forest.glb` drew — the deck, the wales and the hatch frame
 all moss, because none of the three was ever painted. Blender's Colour Attribute
 node reads 0 for an attribute the mesh does not have, and `s.vertex_mask` is that
 answer.

 The three quads of `the_colour_attribute_reaches_the_pixels` again, through a body
 that returns the mask rather than the colour: the two painted meshes read the same
 as they do there, and `plain` is black where it was white. Black rather than
 absent is why the background is not: a body that returned nothing and a body that
 returned zero would otherwise be the same picture.
*>
fn void an_unpainted_mesh_reads_a_vertex_mask_as_zero() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "three quads render", `
			const asset = three.load("test/fixtures/layered.glb");
			const scene = new three.Scene();
			scene.background = 0x3366ff;
			const weights = new three.ShaderMaterial({
				fragment: "fn float3 shade(Surface s) { return s.vertex_mask.rgb; }",
			});
			for (const name of ["terrain", "weathered", "plain"]) {
				const mesh = new three.Mesh(asset.mesh(name));
				mesh.material = weights;
				scene.add(mesh);
			}
			three.camera.lookAt(0, 0, 0);
			three.camera.orbit(0, 0, 4);
			three.render(scene);
			return ({ drawn: three.stats().drawCalls });
		`)!!;
		defer answer.free(mem);

		image::Image shot = run.renderer.capture()!!;
		defer shot.free();

		uint bytes = near(&shot, 0, 255, 137);
		uint floats = near(&shot, 255, 0, 0);
		uint unpainted = near(&shot, 0, 0, 0, 8);

		test::@check(bytes > 200, "a painted mesh reads its own weights, got %d pixels", bytes);
		test::@check(floats > 200, "at either stored width, got %d pixels", floats);
		test::@check(unpainted > 200, "and a mesh with no COLOR_0 reads zero, got %d pixels", unpainted);
	};
}

<*
 A mesh whose material carries the extension is not tinted by its COLOR_0.

 glTF's rule for the attribute is a tint on the base colour, and the built-in look
 applied it to every mesh that had one. What this file paints is a layer mask —
 three weights, one per layer, whose product with the texture is a colour nobody
 chose. `terrain` is painted (0, 1, 0.251), so multiplying it in zeroes the red
 channel and draws a brown ground green.

 **The mesh is drawn with no material at all**, which is the point of the check:
 the door is a flag on the draw, off the file, rather than something a
 `LayeredMaterial` does — so a mesh whose stack has not been built yet takes it,
 and so does one whose stack has no layers left in it, which is the case
 `evil_forest.glb`'s `rock_surface` is and the reason its stone block was a
 rainbow.

 Fully ambient, so a pixel is the albedo and nothing else.
*>
fn void a_painted_mask_is_not_a_tint() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the painted quad renders", `
			const asset = three.load("test/fixtures/layered.glb");
			const scene = new three.Scene();
			scene.add(new three.Mesh(asset.mesh("terrain")));
			three.light.ambient = 1;
			three.camera.lookAt(0, 0, 0);
			three.camera.orbit(0, 0, 4);
			three.render(scene);
			return ({ drawn: three.stats().drawCalls });
		`)!!;
		defer answer.free(mem);

		image::Image shot = run.renderer.capture()!!;
		defer shot.free();

		// The fixture's `ground` image is one flat (200, 120, 60) and the material's
		// base colour factor is white, so the surface is that colour exactly.
		uint texture = near(&shot, 200, 120, 60);
		// The same albedo times the painted weights, which is what it drew before:
		// no red at all, and a quarter of the blue.
		uint painted = near(&shot, 0, 120, 30);

		test::@check(texture > 200, "the ground's own colour is on screen, got %d pixels", texture);
		test::@check(painted == 0, "and its mask is not, got %d pixels of it", painted);
	};
}

<*
 A plain material's height map crosses onto the built-in one.

 Blender's Bump node with a height map in it, on a Principled BSDF and no stack,
 exports as the extension's `base` object alone. `layers` stays null for it, so
 the height map rides on `ref.material`, linear, with the node's Strength times
 its Distance as the depth, and `{ materials: true }` builds the parallax-mapped
 `MeshLambertMaterial` from it. A stack's material leaves both empty: the stack
 carries its own.
*>
fn void a_plain_materials_height_map_crosses_onto_the_built_in_one() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the relief crosses", `
			const round = (v) => Math.round(v * 1000) / 1000;
			const asset = three.load("test/fixtures/relief_plain.glb");
			const ref = asset.mesh("wall");
			const before = three.stats();
			const info = ref.materialInfo;
			const afterInfo = three.stats();
			const stackedAsset = three.load("test/fixtures/layered.glb");
			const stackedInfo = stackedAsset.mesh("terrain").materialInfo;
			const d = ref.material;
			const built = asset.instantiate("level", { materials: true });
			let worn = null;
			built.traverse((o) => { if (o.geometry && o.name === "wall") worn = o.material; });
			const stacked = stackedAsset.mesh("terrain").material;
			return ({
				layers: ref.layers,
				infoNoUpload: afterInfo.textures === before.textures && afterInfo.uniqueMeshes === before.uniqueMeshes,
				info: [info.name, info.hasHeightMap, info.hasLayers, round(info.heightScale), stackedInfo.name, stackedInfo.hasHeightMap, stackedInfo.hasLayers],
				names: [d.name, stacked.name],
				height: [d.heightMap !== null, d.heightMap?.colorSpace === three.LinearSRGBColorSpace, round(d.heightScale)],
				worn: [worn.toJSON().type, worn.heightMap !== null, round(worn.heightScale)],
				stacked: [stacked.heightMap, stacked.heightScale],
			});
		`)!!;
		defer answer.free(mem);

		test::@check(answer.contains(`"layers":null`), "a base with no layers is not a stack: %s", answer);
		test::@check(answer.contains(`"infoNoUpload":true`), "reading materialInfo must not upload meshes or textures: %s", answer);
		test::@check(answer.contains(`"info":["relief",true,false,0.04,"ground",false,true]`), "materialInfo reports name and metadata from JSON: %s", answer);
		test::@check(answer.contains(`"names":["relief","ground"]`), "glTF material names cross on ref.material: %s", answer);
		test::@check(answer.contains(`"height":[true,true,0.04]`), "the map crosses linear, 0.5 x 0.08 deep: %s", answer);
		test::@check(
			answer.contains(`"worn":["MeshLambertMaterial",true,0.04]`),
			"and the material instantiate builds is parallax-mapped: %s",
			answer
		);
		test::@check(answer.contains(`"stacked":[null,0]`), "a stack's material leaves its relief to the stack: %s", answer);
	};
}

<*
 An instantiated tree wears the stacks the file carried.

 `{ materials: true }` built a `MeshLambertMaterial` out of `ref.material` and
 never looked at `ref.layers`, so a level authored in Blender with the extension
 arrived drawing its masks: every stack in the file had to be found through
 `asset.meshAt(o.geometry.mesh)` and put on by hand, which is a detour a script has
 to know exists before it can take it. There is deliberately no second option to
 pass — a stack is one of the file's materials.

 Three things are checked and each fails on its own. The stack reaches the mesh
 that wears it, as the class that shades one; a material with no extension still
 builds nothing, which is what keeps a plain file from compiling a body per mesh;
 and the body is the one the file describes, down to the vertex-colour mask of its
 last layer — the same source `new three.LayeredMaterial(ref.layers)` generates,
 because it is the same constructor.

 The geometry the tree's meshes carry is the fourth: it is the `MeshRef` itself
 now, so `o.geometry.layers` is the stack without the detour.
*>
fn void an_instantiated_tree_wears_the_stacks_the_file_carried() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the tree imports", `
			const asset = three.load("test/fixtures/layered.glb");
			const root = asset.instantiate("level", { materials: true });
			const kinds = {};
			const stacks = {};
			let painted = "";
			root.traverse((o) => {
				if (!o.geometry) return;
				kinds[o.name] = o.material === null ? null : o.material.toJSON().type;
				const stack = o.geometry.layers;
				stacks[o.name] = stack === null ? null : stack.layers.length;
				if (o.name === "terrain") painted = o.material.fragment;
			});
			return ({
				kinds,
				stacks,
				vertexMask: painted.includes("float w4 = s.vertex_mask.g;"),
				overlay: painted.includes("overlay"),
			});
		`)!!;
		defer answer.free(mem);

		test::@check(
			answer.contains(`"terrain":"LayeredMaterial"`) && answer.contains(`"weathered":"LayeredMaterial"`),
			"both meshes with a stack wear one: %s",
			answer
		);
		test::@check(
			answer.contains(`"plain":null`),
			"and a material with no extension still builds nothing: %s",
			answer
		);
		// Five and one, disabled layers included: the description is the file's, and
		// the generator is what drops the layer that is off.
		test::@check(
			answer.contains(`"stacks":{"terrain":5,"weathered":1,"plain":null}`),
			"the geometry a placed mesh carries reaches its own stack: %s",
			answer
		);
		test::@check(
			answer.contains(`"vertexMask":true`) && answer.contains(`"overlay":true`),
			"and the body is the one the file describes: %s",
			answer
		);
	};
}

<*
 A layer that states no colour leaves what is under it alone.

 White is what `baseColorFactor` defaults to in the file and what a script leaves
 out, so it is the *absence* of a statement about colour rather than a request for
 white paint. Emitting `lerp(c, white, w)` for it — which is what this did until
 the rule was written down — is wrong in two directions at once: a layer that only
 glows bleaches whatever is beneath it, and a layer that only adds surface detail
 does the same while looking like its mask is inverted.

 Four layers, one property each, and the assertion is on which lines exist.
*>
fn void a_layer_with_nothing_to_paint_paints_nothing() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the colourless layers generate", `
			const tex = new three.DataTexture(new Uint8Array([255, 255, 255, 255]), 1, 1);
			const one = (layer) => new three.LayeredMaterial({ layers: [layer] }).fragment;
			return ({
				glow: one({ emissive: tex }),
				bumpy: one({ normal: tex }),
				silent: one({ opacity: 0.5 }),
				tinted: one({ tint: [1, 0, 0] }),
			});
		`)!!;
		defer answer.free(mem);

		test::@check(answer.contains("e = lerp(e,"), "an emissive-only layer glows: %s", answer);
		test::@check(answer.contains("nt = lerp(nt,"), "a normal-only layer tilts the surface: %s", answer);
		// The one line none of the three may have emitted. `tinted` is the control:
		// it says something about colour, so it blends, and a rule that dropped it
		// too would pass every check above.
		test::@check(
			answer.contains("float3 b0 = float3(1.0, 0.0, 0.0);") && answer.contains("c = lerp(c, b0, w0);"),
			"a layer that states a colour still blends it: %s",
			answer
		);
		test::@check(
			count_of(answer, "c = lerp") == 1,
			"and it is the only one that does, got %d: %s",
			count_of(answer, "c = lerp"),
			answer
		);
		test::@check(
			answer.contains("nothing to apply"),
			"a layer with nothing at all says so in the source: %s",
			answer
		);
	};
}

<*
 The float literals are the shortest spelling that survives the round trip.

 A `baseColorFactor` read out of a glTF is a float widened to a double, so an
 opacity of 0.3 arrives as 0.30000001192092896 and printing it is both correct and
 unreadable. The generated body is the thing somebody reads when a stack looks
 wrong, and seventeen digits of noise per layer is what makes it unreadable.

 The device rounds to the same bits either way, which is what makes this free.
*>
fn void the_generated_numbers_are_readable() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the literals are short", `
			const stack = three.load("test/fixtures/layered.glb").mesh("terrain").layers;
			return new three.LayeredMaterial(stack).fragment;
		`)!!;
		defer answer.free(mem);

		test::@check(answer.contains("* 0.3;"), "0.5 * 0.6 prints as 0.3: %s", answer);
		test::@check(answer.contains("float3(0.2, 0.6, 0.25)"), "and a tint prints as its own numbers: %s", answer);
		test::@check(!answer.contains("0.30000001"), "rather than as a widened float: %s", answer);
	};
}

<*
 Everything the renderer cannot evaluate is refused by name.

 Each of these is a sentence somebody reads instead of spending an hour on the
 wrong file. The list keeps getting shorter, which is the point of it: a
 vertex-colour mask was refused for want of a COLOR_0 stream until the draw
 buffer, and roughness, metalness, their map and a height field were all refused
 for want of an equation until the second blend chain and `parallax_uv` arrived.
 One is left — the one whose gap is in the lighting rather than in the generator —
 and the rest of this is the ordinary mistakes.

 So the five that used to be refused are checked here too, from the other side:
 each builds a material now, and a stack that still refused one of them would fail
 this test rather than silently keep an obsolete sentence.
*>
fn void a_stack_refuses_what_this_renderer_cannot_shade() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the refusals fire", `
			const refuse = (fn) => { try { fn(); return "NOT REFUSED"; } catch (e) { return e.message; } };
			const tex = new three.DataTexture(new Uint8Array([255, 0, 0, 255]), 1, 1);
			return ({
				nowShaded: [
					{ roughness: 0.5 },
					{ metalness: 1 },
					{ metallicRoughness: tex },
					{ height: tex },
					{ height: tex, bump: { strength: 0.5, distance: 0.02 } },
				].map((l) => refuse(() => new three.LayeredMaterial({ layers: [l] }))),
				subsurface: refuse(() => new three.LayeredMaterial({ layers: [{ subsurface: 1 }] })),
				badBump: refuse(() => new three.LayeredMaterial({ layers: [{ bump: { depth: 1 } }] })),
				badFactor: refuse(() => new three.LayeredMaterial({ layers: [{ roughness: 4 }] })),
				typo: refuse(() => new three.LayeredMaterial({ layers: [{ uvscale: 4 }] })),
				blend: refuse(() => new three.LayeredMaterial({ layers: [{ blend: "burn" }] })),
				noMask: refuse(() => new three.LayeredMaterial({ layers: [{ mask: "r" }] })),
				source: refuse(() => new three.LayeredMaterial({ layers: [{ maskSource: "vertex" }] })),
				both: refuse(() => new three.LayeredMaterial({
					layers: [{ maskSource: "vertexColor", maskTexture: tex }]
				})),
			});
		`)!!;
		defer answer.free(mem);

		// The two ways of naming a weight that cannot both be meant.
		test::@check(answer.contains("'texture' or from 'vertexColor'"), "a misspelled source lists both: %s", answer);
		test::@check(answer.contains("drop whichever is not meant"), "and naming both is refused: %s", answer);
		// The one whose gap is in the lighting rather than in the generator.
		test::@check(answer.contains("light transport"), "subsurface names the gap: %s", answer);
		// The five that were refused for the same reason until there was an equation
		// for them. Every one builds now, which is what "NOT REFUSED" means here.
		test::@check(answer.contains(`"nowShaded":["NOT REFUSED","NOT REFUSED","NOT REFUSED","NOT REFUSED","NOT REFUSED"]`),
			"the pair, their map and a height field all shade now: %s", answer);
		// The ordinary mistakes, including the two the new options brought with them:
		// a bump with a misspelled field, and a factor outside 0 to 1.
		test::@check(answer.contains("it takes strength, distance"), "a bump lists its own two: %s", answer);
		test::@check(answer.contains("roughness wants a number from 0 to 1"),
			"and a factor says its range: %s", answer);
		test::@check(answer.contains("uvScale"), "a misspelled option lists the real ones: %s", answer);
		test::@check(answer.contains("softLight"), "an unknown blend lists the modes: %s", answer);
		test::@check(answer.contains("`mask` texture was given"), "a channel with no mask says so: %s", answer);
		test::@check(count_of(answer, "NOT REFUSED") == 5, "and nothing else was let through: %s", answer);
	};
}

<*
 The two budgets are refused in the caller's own vocabulary.

 The host refuses past both on its own and would say "9 textures were declared",
 which is true and is not the number the caller typed — they wrote layers. Being
 told the total without the thing that produced it is being told the answer to a
 sum you cannot see.

 `{ enabled: false }` is the way back under the sampler ceiling, so the check that
 it *is* a way back is here rather than beside the refusal: a disabled layer that
 still declared its sampler would make the advice in the message wrong.
*>
fn void the_sampler_and_uniform_budgets_are_refused_by_layer() @test
{
	// **Sized from the constant rather than spelled**, which is
	// `more_textures_than_a_material_may_have_are_refused`'s lesson: the budget
	// went from eight to twelve for the Evil Forest's terrain, and a test asserting
	// "nine" would have failed for a reason that has nothing to do with what it
	// checks. Every layer here carries only a `map`, so there is nothing for the
	// shedding order to take and the refusal is still a refusal.
	const uint LIMIT = three::MATERIAL_TEXTURE_LIMIT;

	@with_js_gpu(; three::JsRuntime* run)
	{
		@pool()
		{
			String answer = script(run, "the budgets refuse", string::tformat(`
			const tex = new three.DataTexture(new Uint8Array([255, 0, 0, 255]), 1, 1);
			const refuse = (fn) => { try { fn(); return "NOT REFUSED"; } catch (e) { return e.message; } };
			const many = (n, extra) => ({
				mask: tex,
				layers: Array.from({ length: n }, (_, i) => ({ mask: "r", map: tex, ...extra })),
			});
			// One map short of the limit, plus the shared mask, is exactly the limit.
			const full = new three.LayeredMaterial(many(%d));
			// One more layer is one sampler past it, and nothing in it can be shed.
			const over = refuse(() => new three.LayeredMaterial(many(%d)));
			// Turning one off gives its binding back.
			const off = many(%d);
			off.layers[%d].enabled = false;
			const recovered = new three.LayeredMaterial(off);
			// A float4 each, against 104 bytes: six fit and a seventh does not.
			const animated = refuse(() => new three.LayeredMaterial(many(7, { animated: true })));
			return ({ full: full.layers.length, over, recovered: recovered.layers.length, animated });
		`, LIMIT - 1, LIMIT, LIMIT, LIMIT - 1))!!;
			defer answer.free(mem);

			test::@check(
				answer.contains(string::tformat(`"full":%d`, LIMIT - 1)),
				"the limit less one layer over a shared mask is the limit: %s",
				answer
			);
			test::@check(
				answer.contains(string::tformat("needs %d samplers", LIMIT + 1)),
				"the one past it is refused with the count: %s",
				answer
			);
			test::@check(
				answer.contains(string::tformat("%d layers", LIMIT)),
				"in layers rather than only in textures: %s",
				answer
			);
			test::@check(
				answer.contains(string::tformat(`"recovered":%d`, LIMIT - 1)),
				"and a disabled layer gives its binding back: %s",
				answer
			);
			test::@check(answer.contains("room for 6"), "seven animated layers do not fit in 104 bytes: %s", answer);
			test::@check(!answer.contains("NOT REFUSED"), "both budgets refused: %s", answer);
		};
	};
}

<*
 The terrain the budget was raised for builds with every map the file wrote.

 The Evil Forest's `ground` is the shape this is: a base normal, a base height and
 the core material's own metallic-roughness under two layers carrying an albedo, a
 normal, a metallic-roughness and — on the outer one — a height. That is ten
 samplers, and it was refused outright at eight ("this stack needs 9 samplers")
 with the mesh falling back to flat dirt.

 The count is asserted as a *number* rather than against the limit, because the
 number is the thing the budget was chosen to cover: a limit that stopped covering
 it would be a decision somebody made, and this failing is how they would find out.
*>
fn void the_terrain_the_budget_was_raised_for_builds_whole() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the terrain fits", `
			const said = [];
			const was = console.warn;
			console.warn = (...a) => { said.push(a.join(" ")); };
			const tex = new three.DataTexture(new Uint8Array([255, 0, 0, 255]), 1, 1);
			const mat = new three.LayeredMaterial({
				name: "ground",
				normal: tex, height: tex, bump: { distance: 0.001 },
				metalnessRoughnessMap: tex,
				layers: [
					{ name: "dirt", map: tex, normal: tex, metallicRoughness: tex },
					{
						name: "gravel", maskSource: "vertexColor", mask: "g",
						map: tex, normal: tex, metallicRoughness: tex,
						height: tex, bump: { distance: 0.001 },
					},
				],
			});
			console.warn = was;
			return ({
				samplers: Object.keys(mat.textures).length,
				said: said.length,
				relief: mat.layers[1].toJSON().samplers.height ?? "GONE",
				base: mat.fragment.includes("base_height_map") && mat.fragment.includes("base_surface_map"),
			});
		`)!!;
		defer answer.free(mem);

		test::@check(answer.contains(`"samplers":10`), "the ground's stack is ten samplers: %s", answer);
		test::@check(answer.contains(`"said":0`), "and nothing had to be shed for it: %s", answer);
		test::@check(answer.contains(`"relief":"layer1_height"`), "the outer layer keeps its relief: %s", answer);
		test::@check(answer.contains(`"base":true`), "and the base keeps its height and its pair: %s", answer);
	};
}

<*
 A stack past the ceiling gives up maps in the stated order instead of the surface.

 **The order is the whole of the check**, because any shedding rule fits — what
 makes this one right is which maps survive. Six layers each carrying a map, a
 normal, a metallic-roughness and a height, over a base normal, a base height and a
 shared mask, is twenty-seven samplers against nineteen: eight have to go. Every
 layer's height goes first, then metallic-roughness from the bottom of the stack
 up, and the base height is still there at the end — so the top layers keep the
 pair they vary per texel while the bottom two lose it, and no layer keeps relief
 while another has lost it.
*>
fn void a_stack_over_the_budget_sheds_its_relief_rather_than_refusing() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the stack sheds", `
			const said = [];
			const was = console.warn;
			console.warn = (...a) => { said.push(a.join(" ")); };
			const tex = new three.DataTexture(new Uint8Array([255, 0, 0, 255]), 1, 1);
			const layer = (i) => ({
				name: "L" + i, mask: "r",
				map: tex, normal: tex, metallicRoughness: tex, height: tex, bump: { distance: 0.02 },
			});
			const mat = new three.LayeredMaterial({
				name: "terrain", mask: tex, normal: tex, height: tex, bump: { distance: 0.05 },
				layers: [layer(0), layer(1), layer(2), layer(3), layer(4), layer(5)],
			});
			console.warn = was;
			const names = mat.layers.map((l) => Object.keys(l.toJSON().samplers).sort().join("+"));
			return ({
				samplers: Object.keys(mat.textures).length,
				names,
				base: mat.fragment.includes("base_height_map"),
				warnings: said.length,
				said: said[0] ?? "",
			});
		`)!!;
		defer answer.free(mem);

		test::@check(answer.contains(`"samplers":19`), "the stack is shed until it fits: %s", answer);
		// Every layer lost its height; the top four kept the metallic-roughness the
		// two under them gave up.
		test::@check(
			answer.contains(`"names":["map+normal","map+normal","map+metallicRoughness+normal",`
				`"map+metallicRoughness+normal","map+metallicRoughness+normal","map+metallicRoughness+normal"]`),
			"heights first, then metallic-roughness from the bottom up: %s",
			answer
		);
		test::@check(answer.contains(`"base":true`), "and the base height is the last one out: %s", answer);
		test::@check(answer.contains(`"warnings":1`), "one warning for the whole stack: %s", answer);
		test::@check(answer.contains(`terrain`), "naming the material: %s", answer);
		test::@check(answer.contains(`L0': height`), "and every map it gave up: %s", answer);
		test::@check(answer.contains(`L1': metallicRoughness`), "including the second kind: %s", answer);
	};
}

<*
 The core material's other three maps have somewhere to go.

 A generated body has no built-in map slots — `MaterialBinding.NORMAL_MAP` and the three
 beside it belong to the built-in look — so an imported stack used to drop the file's
 occlusion, emissive and metallic-roughness maps on the floor and say nothing. Each
 is a sampler of the stack's own budget now, and each lands in the term it belongs
 to: the occlusion in `standard`'s fourth argument, the pair as a multiply into the
 material's own two numbers, and the emissive as a multiply into `s.emissive` —
 which is what keeps `material.emissive` and `emissiveIntensity` the way to turn a
 glow up.
*>
fn void the_base_materials_other_three_maps_reach_the_stack() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the base maps land", `
			const tex = new three.DataTexture(new Uint8Array([255, 0, 0, 255]), 1, 1);
			const mat = new three.LayeredMaterial({
				metalnessRoughnessMap: tex, aoMap: tex, emissiveMap: tex,
				layers: [{ name: "moss", maskSource: "vertexColor", mask: "r", map: tex }],
			});
			// A stack that names none of them generates exactly what it always did.
			const bare = new three.LayeredMaterial({ layers: [{ map: tex, maskSource: "vertexColor", mask: "r" }] });
			return ({
				samplers: Object.keys(mat.textures).sort(),
				ao: mat.fragment.includes("standard(s, c, n, ao)"),
				glow: mat.fragment.includes("s.emissive *= s.textures.base_emissive_map"),
				pair: mat.fragment.includes("s.roughness * bmr.x"),
				bare: bare.fragment.includes("standard(s, c, n);") && !bare.fragment.includes("bmr"),
			});
		`)!!;
		defer answer.free(mem);

		test::@check(
			answer.contains(`"samplers":["base_ao_map","base_emissive_map","base_surface_map","layer0_map"]`),
			"three samplers for the three maps: %s",
			answer
		);
		test::@check(answer.contains(`"ao":true`), "the occlusion is standard's fourth argument: %s", answer);
		test::@check(answer.contains(`"glow":true`), "the emissive multiplies the material's own: %s", answer);
		test::@check(answer.contains(`"pair":true`), "and the pair multiplies its two numbers: %s", answer);
		test::@check(answer.contains(`"bare":true`), "a stack naming none of them is unchanged: %s", answer);
	};
}

<*
 An animated layer is settable and a baked one says how to become settable.

 The whole economy of this feature is that nothing costs push bytes unless it was
 asked for, which is only tolerable if the refusal for the other case is
 actionable. "No such uniform" would be true and useless: the caller did not
 misspell anything, they asked for a value that was compiled in as a literal.
*>
fn void an_animated_layer_is_live_and_a_baked_one_says_why_not() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "animation is opt-in", `
			const tex = new three.DataTexture(new Uint8Array([255, 0, 0, 255]), 1, 1);
			const mat = new three.LayeredMaterial({
				mask: tex,
				layers: [
					{ name: "live", mask: "r", tint: [1, 0, 0], opacity: 0.5, animated: true },
					{ name: "baked", mask: "g", tint: [0, 1, 0] },
				],
			});
			mat.layers[0].opacity = 0.25;
			mat.layers[0].tint = [0.1, 0.2, 0.3];
			let baked = "NOT REFUSED";
			try { mat.layers[1].opacity = 0.5; } catch (e) { baked = e.message; }
			return ({
				opacity: mat.layers[0].opacity,
				tint: mat.layers[0].tint,
				// The baked one is a literal in the source and the live one is not.
				literal: mat.fragment.includes("float3(0.0, 1.0, 0.0)"),
				uniform: mat.fragment.includes("s.uniforms.layer0_params.rgb"),
				baked,
			});
		`)!!;
		defer answer.free(mem);

		test::@check(answer.contains(`"opacity":0.25`), "an animated opacity writes through: %s", answer);
		test::@check(answer.contains(`"tint":[0.1,0.2,0.3]`), "and so does its tint: %s", answer);
		test::@check(answer.contains(`"uniform":true`), "the live layer reads a uniform: %s", answer);
		test::@check(answer.contains(`"literal":true`), "and the baked one is a literal: %s", answer);
		test::@check(answer.contains("animated: true"), "which says how to make it live: %s", answer);
	};
}

<*
 A stack with no layers shades exactly as no stack at all.

 The property the extension is built around — the base material stays in core
 glTF, so a viewer that ignores the layers still renders correctly — surviving into
 this renderer. `s.albedo` is where the stack starts, so an empty one is the
 default look and not a black surface.
*>
fn void an_empty_stack_is_the_default_look() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "an empty stack compiles", `
			return new three.LayeredMaterial({ layers: [] }).fragment;
		`)!!;
		defer answer.free(mem);

		test::@check(answer.contains("float3 c = s.albedo;"), "it starts at the base material: %s", answer);
		test::@check(answer.contains("return standard(s, c, n);"), "and returns the built-in shading: %s", answer);
		test::@check(!answer.contains("lerp"), "with nothing mixed over it: %s", answer);
	};
}

<*
 A layer's uv scale tiles its detail without tiling the mask.

 The whole trick of a splat map, and the one thing about the uv handling that is
 not obvious: the mask describes one specific surface and must be sampled once
 across it, while the detail maps are the things that repeat. Sampling both with
 the same transform would repeat the terrain.

 That is true of `material.repeat` as well as of `uvScale`, which is why the mask
 reads `s.mesh_uv` — a terrain whose base map tiles twelve times would otherwise
 get twelve copies of its splat map.
*>
fn void a_layer_tiles_its_detail_and_not_its_mask() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the uv scale is per layer", `
			const tex = new three.DataTexture(new Uint8Array([255, 0, 0, 255]), 1, 1);
			return new three.LayeredMaterial({
				mask: tex,
				layers: [{ map: tex, mask: "r", uvScale: 8, uvOffset: [0.5, 0] }],
			}).fragment;
		`)!!;
		defer answer.free(mem);

		test::@check(
			answer.contains("s.textures.layer_mask.Sample(s.mesh_uv)"),
			"the mask is sampled at the mesh's own uv, with no `material.repeat` on it: %s",
			answer
		);
		test::@check(
			answer.contains("Sample(s.uv * float2(8.0, 8.0) + float2(0.5, 0.0))"),
			"and the detail at its own scale and offset: %s",
			answer
		);
	};
}

<*
 `uvWindow` makes a layer's scale and offset a window into a sheet.

 Without it the two are one affine map, so a layer that tiles more than once
 walks out of the band the offset put it in on the first repeat — windowing and
 tiling are the same axis. The `frac` is what separates them, and the gradients
 beside it are what stop every tile boundary picking the smallest mip.
*>
fn void a_windowed_layer_wraps_before_its_band() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "a window into a sheet", `
			const tex = new three.DataTexture(new Uint8Array([255, 0, 0, 255]), 1, 1);
			return new three.LayeredMaterial({
				layers: [{ map: tex, uvWindow: true, uvScale: 0.5, uvOffset: [0.0, 0.5] }],
			}).fragment;
		`)!!;
		defer answer.free(mem);

		test::@check(
			answer.contains("frac(s.uv) * float2(0.5, 0.5) + float2(0.0, 0.5)"),
			"the uv wraps before the band scales it: %s",
			answer
		);
		test::@check(
			answer.contains("float2 gx0 = ddx(s.uv) * float2(0.5, 0.5);"),
			"the gradients are the unwrapped ones: %s",
			answer
		);
		test::@check(
			answer.contains("SampleGrad(frac(s.uv) * float2(0.5, 0.5) + float2(0.0, 0.5), gx0, gy0)"),
			"and the tap carries them: %s",
			answer
		);
	};
}

<*
 A layer with no window samples exactly as it always did.

 The gradients cost two derivatives per layer and the flag is what buys them, so
 the stack every scene already has must not grow a pair.
*>
fn void a_layer_with_no_window_declares_no_gradients() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "no window, no gradients", `
			const tex = new three.DataTexture(new Uint8Array([255, 0, 0, 255]), 1, 1);
			return new three.LayeredMaterial({
				layers: [{ map: tex, uvScale: 4 }],
			}).fragment;
		`)!!;
		defer answer.free(mem);

		test::@check(!answer.contains("frac("), "nothing wraps: %s", answer);
		test::@check(!answer.contains("ddx("), "and nothing declares a gradient: %s", answer);
		test::@check(!answer.contains("SampleGrad"), "so the taps are plain: %s", answer);
	};
}

<*
 A multi-layer masked stack skips texture taps where a layer's weight is zero,
 computing surface gradients once outside the branches so mip selection stays intact.
*>
fn void multi_layer_masked_stack_skips_zero_weight_taps() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "multi-layer skip", `
			const tex = new three.DataTexture(new Uint8Array([255, 0, 0, 255]), 1, 1);
			return new three.LayeredMaterial({
				layers: [
					{ map: tex },
					{ map: tex, maskSource: "vertexColor", mask: "r" },
					{ map: tex, maskSource: "vertexColor", mask: "g", uvScale: 4 },
				],
			}).fragment;
		`)!!;
		defer answer.free(mem);

		test::@check(answer.contains("float2 sdx = ddx(s.uv);"), "surface gradients once: %s", answer);
		test::@check(answer.contains("float2 sdy = ddy(s.uv);"), "surface y gradient once: %s", answer);
		test::@check(!answer.contains("if (w0 > 0.001)"), "unmasked base layer is not guarded: %s", answer);
		test::@check(answer.contains("if (w1 > 0.001) {"), "first masked layer guards its tap: %s", answer);
		test::@check(answer.contains("SampleGrad(s.uv, sdx, sdy)"), "unscaled layer uses shared gradients: %s", answer);
		test::@check(answer.contains("if (w2 > 0.001) {"), "second masked layer guards its tap: %s", answer);
		test::@check(answer.contains("float2 gx2 = sdx * float2(4.0, 4.0);"), "scaled layer scales shared gradients inside guard: %s", answer);
		test::@check(answer.contains("SampleGrad(s.uv * float2(4.0, 4.0), gx2, gy2)"), "scaled layer taps with scaled gradients: %s", answer);
	};
}

<*
 `uvWindow` is a boolean and a misspelling of one is refused.
*>
fn void a_window_that_is_not_a_boolean_is_refused() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "uvWindow wants a boolean", `
			const tex = new three.DataTexture(new Uint8Array([255, 0, 0, 255]), 1, 1);
			try {
				new three.LayeredMaterial({ layers: [{ map: tex, uvWindow: "yes" }] });
				return "no error";
			} catch (e) { return String(e.message); }
		`)!!;
		defer answer.free(mem);

		test::@check(answer.contains("uvWindow"), "the refusal names the key: %s", answer);
	};
}

<*
 One frame of the parallax test: how much of the plane is red, and what the pixel
 in the middle of it is.

 Two numbers off one render because they answer two different halves. The count
 says the texture moved; the middle pixel says which way, and only the second can
 fail on a sign. **A pixel count cannot see a sign here** — the relief slides the
 picture away from the viewer whichever side the viewer is on, so turning the
 camera the other way produces the mirror image and every count in it is the same.
 The middle of the plane is where that symmetry breaks, because left and right of
 it are not the same colour.

 Rebuilt per frame rather than kept between them: `run` evaluates each script on
 its own, and the cost is three uploads of a 16-pixel image.
*>
struct ParallaxShot
{
	uint red;
	int middle_red;
	int middle_blue;
}

fn ParallaxShot parallax_shot(three::JsRuntime* run, float yaw, float distance)
{
	@pool()
	{
		String source = string::tformat(`
			// Red below u = 0.5 and blue above it, with the edge two texels wide out of
			// sixteen — sharp enough that the middle pixel is one colour or the other
			// rather than a blend of both.
			const half = new Uint8Array(16 * 4);
			for (let i = 0; i < 16; i++) half.set(i < 8 ? [255, 0, 0, 255] : [0, 0, 255, 255], i * 4);
			const split = new three.DataTexture(half, 16, 1, { generateMipmaps: false });
			// Flat white, so every texel lifts by the same half a bump distance and
			// the whole picture slides instead of warping — a slide is a thing one
			// number can measure and a warp is not.
			const height = new three.DataTexture(
				new Uint8Array([255, 255, 255, 255]), 1, 1,
				{ colorSpace: three.LinearSRGBColorSpace, generateMipmaps: false }
			);

			const scene = new three.Scene();
			const plane = new three.Mesh(new three.PlaneGeometry(2, 2));
			plane.material = new three.LayeredMaterial({
				map: split, height, bump: { distance: %f },
			});
			scene.add(plane);
			// Fully ambient, so the pixels are the map and nothing else: lambert()
			// answers 1 everywhere and a default surface has no highlight.
			three.light.ambient = 1;
			three.camera.lookAt(0, 0, 0);
			three.camera.orbit(%f, 0, 3.5);
			three.render(scene);
			return three.stats().drawCalls;
		`, distance, yaw);
		String answer = script(run, "the plane renders", source)!!;
		answer.free(mem);
	};

	image::Image shot = run.renderer.capture()!!;
	defer shot.free();

	// The camera looks at the origin and the plane is centred there, so the middle
	// pixel is the middle of the plane whatever the yaw — which is what makes it
	// the one pixel whose colour is a statement about direction.
	sz middle = ((sz)(H / 2) * (sz)W + (sz)(W / 2)) * 4;
	return {
		// 199 rather than 255: a generated shape carries `PRIMITIVE_COLOR` as its
		// base colour factor and the map multiplies into it, so a red texel lands at
		// the factor's own 0.78 rather than at white.
		.red = near(&shot, 199, 0, 0),
		.middle_red = (int)shot.pixels[middle],
		.middle_blue = (int)shot.pixels[middle + 2],
	};
}

<*
 A height map moves the texture, and which way depends on where the camera is.

 The generator can be checked by reading the source it wrote; parallax cannot,
 because `parallax_uv(...)` being emitted says nothing about whether the texture
 slides, how far, or which way. Those three live in `shaders/material.shady` and
 only a frame can see them.

 A **flat white** height map lifts every texel by the same half a bump distance,
 so the whole picture slides rather than warping. The plane is two metres across
 with its uv running 0 to 1 and the camera is 45 degrees off it, which works out
 to about a sixth of the plane — far more than the map's edge is soft.

 Three things are asserted and they fail to different bugs. Head-on nothing moves,
 because the view has no component in the surface to correct for; at a slant the
 picture is not the picture the same material draws with the relief switched off;
 and the middle of the plane shows what is on the **far** side of the boundary,
 because the ray reached the raised surface before it reached the plane the mesh
 has. That last one is the sign, and it is the only one of the three a mirrored
 offset would still pass.
*>
fn void a_height_map_moves_the_texture_under_the_view() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		ParallaxShot head_on = parallax_shot(run, 0, 1.0);
		ParallaxShot head_on_flat = parallax_shot(run, 0, 0.0);
		ParallaxShot right = parallax_shot(run, 45, 1.0);
		ParallaxShot right_flat = parallax_shot(run, 45, 0.0);
		ParallaxShot left = parallax_shot(run, -45, 1.0);

		test::@check(head_on.red > 1000 && right.red > 1000,
			"the plane is on screen, got %d and %d red pixels", head_on.red, right.red);

		// How far the picture moved, with and without the slant. Head-on is not
		// exactly nothing and should not be: only the middle of the frame is looked
		// at straight down, and a perspective camera meets the edges of the plane at
		// an angle that has something to correct for. What it is, is small.
		uint straight = head_on.red > head_on_flat.red
			? head_on.red - head_on_flat.red
			: head_on_flat.red - head_on.red;
		uint slanted = right_flat.red - right.red;
		test::@check(
			slanted > straight * 3,
			"a slant moves the texture and looking straight at it barely does, got %d against %d",
			slanted, straight
		);

		// The sign. From the +X side the texture slides towards +u, so the middle of
		// the plane shows the blue half that lives above 0.5; from -X it shows red.
		test::@check(
			right.middle_blue > right.middle_red + 60,
			"seen from one side the middle went blue, got red %d blue %d",
			right.middle_red, right.middle_blue
		);
		test::@check(
			left.middle_red > left.middle_blue + 60,
			"and from the other it went red, got red %d blue %d",
			left.middle_red, left.middle_blue
		);
	};
}

<*
 A layer's own relief and its own surface pair, in the source and in a frame.

 The two halves of what a layer can now say about its surface, each checked
 where it can actually be seen.
 The generated lines say what was emitted and in what order — the height map is
 sampled at the layer's own uv and then moves it, so the maps under it land on the
 relief rather than beside it, and the metallic-roughness map is sampled at the uv
 the height already moved. Neither of those orders is visible in a picture.

 What the picture is for is the other half: that the pair reaches `standard` at
 all. `s.roughness` and `s.metalness` are function-local copies until the two
 lines at the bottom of the body put them back, and a body that blended them and
 forgot to would compile, render, and be wrong in a way no source assertion sees.
 Metalness is the one to look at, because it is the one with a visible floor —
 `standard` scales the albedo by `1 - metalness`, so a fully metallic layer with
 no sky to reflect is very nearly black.
*>
fn void a_layer_states_its_own_surface_and_its_own_relief() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the layer generates", `
			const data = { colorSpace: three.LinearSRGBColorSpace };
			const one = new three.DataTexture(new Uint8Array([255, 255, 255, 255]), 1, 1, data);
			return new three.LayeredMaterial({
				mask: one,
				layers: [{
					map: one, mask: "r",
					metallicRoughness: one, roughness: 0.5, metalness: 0.25,
					height: one, bump: { strength: 0.5, distance: 0.04 },
				}],
			}).fragment;
		`)!!;
		defer answer.free(mem);

		// The relief first, and at the layer's own uv rather than the surface's:
		// `uvScale` tiles a layer inside the material's transform, and a height map
		// sampled outside that tiling would be relief at the wrong frequency.
		test::@check(answer.contains("float2 uv0 = s.uv;"), "the layer's uv is a variable: %s", answer);
		test::@check(
			answer.contains("uv0 = parallax_step(uv0, pshift, s.textures.layer0_height.Sample(uv0).r, 0.02);"),
			"which its height map then moves, by strength times distance: %s",
			answer
		);
		// And everything after it samples the moved one.
		test::@check(answer.contains("s.textures.layer0_map.Sample(uv0)"), "the colour follows the relief: %s", answer);
		test::@check(
			answer.contains("float2 mr0 = s.textures.layer0_surface.Sample(uv0).gb;"),
			"and so does the pair's map, packed glTF's way: %s",
			answer
		);
		// The factors multiply the map, which is glTF's own rule.
		test::@check(answer.contains("float rough0 = 0.5 * mr0.x;"), "the roughness factor times green: %s", answer);
		test::@check(answer.contains("float metal0 = 0.25 * mr0.y;"), "and the metalness times blue: %s", answer);
	};

	@with_js_gpu(; three::JsRuntime* run)
	{
		uint lit = masked_metal(run, 0.0);
		uint metal = masked_metal(run, 1.0);

		test::@check(lit > 3000, "the plane is on screen, got %d pixels of its own colour", lit);
		// The mask covers half of it, so half the base colour is gone. Well under
		// two-thirds is the assertion rather than exactly half, because the mask's
		// edge is soft and the count is of a colour rather than of an area.
		test::@check(
			metal < lit * 7 / 10,
			"a fully metallic layer took its half of the diffuse away, got %d against %d",
			metal, lit
		);
	};
}

<*
 How much of a plane still shows its own colour with a half-covering layer of the
 given metalness over it.

 The mask is the thing being weighed and the metalness is the only variable, so
 the same material at zero is the baseline — which makes this a check on the
 metalness reaching the shader rather than on the mask working, and the mask has
 its own tests.
*>
fn uint masked_metal(three::JsRuntime* run, float metalness)
{
	@pool()
	{
		String source = string::tformat(`
			const mask = new Uint8Array(16 * 4);
			for (let i = 0; i < 16; i++) mask.set(i < 8 ? [0, 0, 0, 255] : [255, 0, 0, 255], i * 4);
			const splat = new three.DataTexture(mask, 16, 1,
				{ colorSpace: three.LinearSRGBColorSpace, generateMipmaps: false });

			const scene = new three.Scene();
			const plane = new three.Mesh(new three.PlaneGeometry(2, 2));
			plane.material = new three.LayeredMaterial({
				mask: splat,
				layers: [{ mask: "r", metalness: %f }],
			});
			scene.add(plane);
			three.light.ambient = 1;
			three.camera.lookAt(0, 0, 0);
			three.camera.orbit(0, 0, 3.5);
			three.render(scene);
			return three.stats().drawCalls;
		`, metalness);
		String answer = script(run, "the masked metal renders", source)!!;
		answer.free(mem);
	};

	image::Image shot = run.renderer.capture()!!;
	defer shot.free();
	// `PRIMITIVE_COLOR` through a fully ambient frame: the plane's own grey, which
	// is what is left where the layer is not.
	return near(&shot, 199, 199, 204);
}

// ============================================================================
// The caller's own half: `vertex`, `uniforms`, `prelude` and `clone`
// ============================================================================

// Red pixels left and right of the middle of the frame. The plane tests below cut
// or move one half of a red plane, so which half is empty is the statement. The
// four columns at the middle are skipped, since the edge lands there.
struct Halves
{
	uint left;
	uint right;
}

fn Halves red_halves(image::Image* shot)
{
	Halves out;
	for (uint y = 0; y < shot.height; y++)
	{
		for (uint x = 0; x < shot.width; x++)
		{
			sz i = ((sz)y * shot.width + x) * 4;
			if (shot.pixels[i] < 200 || shot.pixels[i + 1] > 40 || shot.pixels[i + 2] > 40) continue;
			if (x + 2 < shot.width / 2) out.left++;
			if (x > shot.width / 2 + 2) out.right++;
		}
	}
	return out;
}

<*
 A 2 m plane facing the camera, drawn with the material `material` returns, over a
 blue background in a fully ambient frame. A layer tinted red covers the whole
 plane, so the plane is pure red and the uv runs 0 to 1 from left to right.
*>
fn Halves plane_halves(three::JsRuntime* run, String what, String material)
{
	@pool()
	{
		String source = string::tformat(`
			const scene = new three.Scene();
			scene.background = 0x3366ff;
			const plane = new three.Mesh(new three.PlaneGeometry(2, 2));
			plane.material = (() => { %s })();
			scene.add(plane);
			three.light.ambient = 1;
			three.camera.lookAt(0, 0, 0);
			three.camera.orbit(0, 0, 3.5);
			three.render(scene);
			return three.stats().drawCalls;
		`, material);
		String answer = script(run, what, source)!!;
		answer.free(mem);
	};

	image::Image shot = run.renderer.capture()!!;
	defer shot.free();
	return red_halves(&shot);
}

<*
 A prelude runs before the stack and can cut the surface away.

 Three frames of one plane: whole, cut at u = 0.5 by a uniform of the caller's
 own, and cut everywhere by the same uniform written after construction. The
 middle frame says the prelude reads `s.uniforms` and that a discard there keeps
 the other half drawing. The last says the uniform is live.
*>
fn void a_prelude_cuts_the_surface_before_the_stack_reads_it() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		Halves whole = plane_halves(run, "the whole plane renders", `
			return new three.LayeredMaterial({ layers: [{ tint: [1, 0, 0] }] });
		`);
		Halves cut = plane_halves(run, "the cut plane renders", `
			return new three.LayeredMaterial({
				layers: [{ tint: [1, 0, 0] }],
				uniforms: { cut: 0.5 },
				prelude: "if (s.uv.x < s.uniforms.cut) discard;",
			});
		`);
		Halves gone = plane_halves(run, "the plane cut everywhere renders", `
			const mat = new three.LayeredMaterial({
				layers: [{ tint: [1, 0, 0] }],
				uniforms: { cut: 0.5 },
				prelude: "if (s.uv.x < s.uniforms.cut) discard;",
			});
			mat.uniforms.cut = 2.0;
			return mat;
		`);

		test::@check(whole.left > 500 && whole.right > 500, "the plane covers both halves, got %d and %d", whole.left, whole.right);
		test::@check(cut.left == 0, "the prelude cut the left half away, got %d red pixels there", cut.left);
		test::@check(cut.right > 500, "and the right half still draws the stack, got %d", cut.right);
		test::@check(gone.left + gone.right == 0, "a cut past the whole uv draws nothing, got %d", gone.left + gone.right);
	};
}

<*
 The caller's uniforms and prelude are checked, and a prelude's mistake is named
 at the caller's line.

 The prelude is spliced into generated source, so without its own `#line` a
 diagnostic would name a line of `mat.fragment` the caller never wrote. The line
 after it has to name the generated line again, which is checked by reading the
 directive back against where it sits.
*>
fn void the_callers_uniforms_and_prelude_are_checked() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the caller's half is checked", `
			const tex = new three.DataTexture(new Uint8Array([255, 0, 0, 255]), 1, 1);
			const refuse = (f) => { try { f(); return "NOT REFUSED"; } catch (e) { return e.message; } };
			const animated = { mask: tex, layers: [{ mask: "r", tint: [1, 0, 0], animated: true }] };
			const mat = new three.LayeredMaterial({
				...animated,
				uniforms: { cut: 0.5, palette: [[1, 0, 0], [0, 1, 0]] },
				prelude: "float edge = s.uniforms.cut;\nif (s.uv.x < edge) discard;",
			});
			mat.uniforms.cut = 0.25;
			const lines = mat.fragment.split("\n");
			const at = lines.findIndex(l => l.startsWith("#line") && l.includes('"material"'));
			return ({
				collides: refuse(() => new three.LayeredMaterial({ ...animated, uniforms: { layer0_params: [0, 0, 0, 0] } })),
				line: refuse(() => new three.LayeredMaterial({ layers: [], prelude: "float a = 1.0;\nif (a > nope) discard;" })),
				notText: refuse(() => new three.LayeredMaterial({ layers: [], prelude: 5 })),
				cut: mat.uniforms.cut,
				generated: mat.uniforms.layer0_params,
				prelude: mat.toJSON().prelude,
				first: mat.fragment.indexOf("discard") < mat.fragment.indexOf("float3 c ="),
				restored: at > 0 && +lines[at].split(" ")[1] === at + 2,
				plain: new three.LayeredMaterial({ layers: [] }).fragment.includes("#line"),
			});
		`)!!;
		defer answer.free(mem);

		test::@check(
			answer.contains("uniform 'layer0_params' is the one layer 0 is animated through"),
			"a name the stack generates is refused by name: %s",
			answer
		);
		test::@check(answer.contains("prelude:2:"), "a prelude's error names the caller's second line: %s", answer);
		test::@check(answer.contains("`prelude` wants shady statements"), "a prelude that is not text is refused: %s", answer);
		test::@check(answer.contains(`"cut":0.25`), "the caller's uniform is live: %s", answer);
		test::@check(answer.contains(`"generated":[1,0,0,1]`), "beside the generated one: %s", answer);
		test::@check(answer.contains(`"prelude":"float edge`), "toJSON carries the prelude: %s", answer);
		test::@check(answer.contains(`"first":true`), "which runs before the stack samples: %s", answer);
		test::@check(answer.contains(`"restored":true`), "and the generated numbering resumes after it: %s", answer);
		test::@check(answer.contains(`"plain":false`), "a stack with no prelude generates what it did: %s", answer);
	};
}

<*
 A vertex body runs under the stack.

 The plane is moved one metre right, half its width, so its left edge sits in the
 middle of the frame: the left half is empty and the right half is the stack.
*>
fn void a_vertex_body_moves_the_stack() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		Halves moved = plane_halves(run, "the moved plane renders", `
			const mat = new three.LayeredMaterial({
				layers: [{ tint: [1, 0, 0] }],
				vertex: "v.position.x += 1.0;",
				bounds: 1,
			});
			if (mat.bounds !== 1 || !mat.vertex.includes("v.position")) throw new Error("bounds or vertex lost");
			return mat;
		`);
		test::@check(moved.left == 0, "the plane left the left half, got %d red pixels there", moved.left);
		test::@check(moved.right > 500, "and draws its stack on the right, got %d", moved.right);
	};
}

// Pixels that differ by more than `tolerance` in any channel.
fn uint differing(image::Image* a, image::Image* b, int tolerance = 8)
{
	uint found = 0;
	for (sz i = 0; i + 3 < a.pixels.len && i + 3 < b.pixels.len; i += 4)
	{
		for (sz c = 0; c < 3; c++)
		{
			if (math::abs((int)a.pixels[i + c] - (int)b.pixels[i + c]) <= tolerance) continue;
			found++;
			break;
		}
	}
	return found;
}

<*
 The fixture's level, imported with its stacks, after `swap` has run on the
 terrain node `t`. The caller frees the image.
*>
fn image::Image level_shot(three::JsRuntime* run, String what, String swap)
{
	@pool()
	{
		String source = string::tformat(`
			const asset = three.load("test/fixtures/layered.glb");
			const scene = new three.Scene();
			scene.background = 0x3366ff;
			const root = asset.instantiate("level", { materials: true });
			scene.add(root);
			let t = null;
			root.traverse((o) => { if (o.name === "terrain") t = o; });
			%s
			three.light.ambient = 1;
			three.camera.lookAt(0, 0, 0);
			three.camera.orbit(0, 0, 4);
			three.render(scene);
			return three.stats().drawCalls;
		`, swap);
		String answer = script(run, what, source)!!;
		answer.free(mem);
	};
	return run.renderer.capture()!!;
}

<*
 A clone of an imported stack draws the same picture, with either material
 disposed.

 The game's case: it clones the material `instantiate` built and drops the
 original. Each material holds its own references to the images, so the
 original's dispose leaves the clone's images in place. The plain frame is the
 control: it shows the stack is on screen, so "the same picture" is a statement
 about the stack.
*>
fn void a_clone_of_an_imported_stack_draws_the_same_picture() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		image::Image original = level_shot(run, "the original renders", "");
		defer original.free();
		image::Image plain = level_shot(run, "the plain terrain renders", "t.material = null;");
		defer plain.free();
		image::Image cloned = level_shot(run, "the clone renders", `
			const was = t.material;
			const copy = was.clone();
			if (copy.fragment !== was.fragment) throw new Error("the clone generated another body");
			t.material = copy;
			was.dispose();
		`);
		defer cloned.free();
		image::Image kept = level_shot(run, "the original renders beside a disposed clone", `
			t.material.clone().dispose();
		`);
		defer kept.free();

		uint stack = differing(&original, &plain);
		test::@check(stack > 200, "the stack is on screen, %d pixels differ from the plain terrain", stack);
		uint drift = differing(&original, &cloned);
		test::@check(drift == 0, "the clone draws the original's picture, %d pixels differ", drift);
		uint left = differing(&original, &kept);
		test::@check(left == 0, "and disposing a clone leaves the original drawing, %d pixels differ", left);
	};
}

<*
 `clone({ prelude })` adds the cut to a stack, and the clone outlives its
 original.
*>
fn void a_clone_takes_a_cut_and_outlives_its_original() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		Halves cut = plane_halves(run, "the cut clone renders", `
			const mat = new three.LayeredMaterial({ layers: [{ tint: [1, 0, 0] }] });
			const cut = mat.clone({ uniforms: { cut: 0.5 }, prelude: "if (s.uv.x < s.uniforms.cut) discard;" });
			mat.dispose();
			return cut;
		`);
		test::@check(cut.left == 0, "the clone's prelude cut the left half, got %d red pixels there", cut.left);
		test::@check(cut.right > 500, "and the clone draws after its original was disposed, got %d", cut.right);
	};
}

<*
 A clone carries what was set after construction.

 `instantiate` sets the cut-out, the glow and the uv transform after it builds a
 stack, and a script swaps images and animated tints through `layers`. A clone
 built from the options alone would lose all of it. A slot that `changes` fills
 with another image keeps that image rather than the swap.
*>
fn void a_clone_carries_what_was_set_after_construction() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "the clone carries state", `
			const pixel = (r, g, b) => new three.DataTexture(new Uint8Array([r, g, b, 255]), 1, 1);
			const red = pixel(255, 0, 0);
			const green = pixel(0, 255, 0);
			const blue = pixel(0, 0, 255);
			const refuse = (f) => { try { f(); return "NOT REFUSED"; } catch (e) { return e.message; } };
			const mat = new three.LayeredMaterial({
				mask: red,
				layers: [
					{ name: "painted", map: red, mask: "r" },
					{ name: "live", mask: "g", tint: [1, 0, 0], animated: true },
				],
				uniforms: { cut: 0.5 },
				prelude: "if (s.uv.x < s.uniforms.cut) discard;",
				name: "ground",
			});
			mat.alphaTest = 0.25;
			mat.emissive = [0.5, 0, 0];
			mat.emissiveIntensity = 2;
			mat.repeat = [2, 3];
			mat.offset = [0.5, 0];
			mat.roughness = 0.5;
			mat.layers[0].map = blue;
			mat.layers[1].tint = [0, 1, 0];
			mat.uniforms.cut = 0.75;
			const copy = mat.clone();
			const refilled = mat.clone({
				layers: [
					{ name: "painted", map: green, mask: "r" },
					{ name: "live", mask: "g", tint: [1, 0, 0], animated: true },
				],
			});
			return ({
				same: copy.fragment === mat.fragment,
				name: copy.name,
				alphaTest: copy.alphaTest,
				emissive: copy.emissive,
				intensity: copy.emissiveIntensity,
				repeat: copy.repeat,
				offset: copy.offset,
				roughness: copy.roughness,
				swapped: copy.layers[0].map === blue,
				tint: copy.layers[1].tint,
				cut: copy.uniforms.cut,
				prelude: copy.prelude === mat.prelude,
				refilled: refilled.layers[0].map === green,
				refilledTint: refilled.layers[1].tint,
				unknown: refuse(() => mat.clone({ alphaTest: 0.5 })),
			});
		`)!!;
		defer answer.free(mem);

		test::@check(answer.contains(`"same":true`), "the clone generates the same body: %s", answer);
		test::@check(answer.contains(`"name":"ground"`), "under the same name: %s", answer);
		test::@check(answer.contains(`"alphaTest":0.25`), "with the cut-out: %s", answer);
		test::@check(
			answer.contains(`"emissive":[0.5,0,0]`) && answer.contains(`"intensity":2`),
			"the glow: %s",
			answer
		);
		test::@check(
			answer.contains(`"repeat":[2,3]`) && answer.contains(`"offset":[0.5,0]`),
			"the uv transform: %s",
			answer
		);
		test::@check(answer.contains(`"roughness":0.5`), "the surface numbers: %s", answer);
		test::@check(answer.contains(`"swapped":true`), "an image swapped in after construction: %s", answer);
		test::@check(answer.contains(`"tint":[0,1,0]`), "an animated tint written after construction: %s", answer);
		test::@check(answer.contains(`"cut":0.75`), "the caller's uniform as it is now: %s", answer);
		test::@check(answer.contains(`"prelude":true`), "and the prelude: %s", answer);
		test::@check(answer.contains(`"refilled":true`), "a slot the changes refilled keeps their image: %s", answer);
		test::@check(answer.contains(`"refilledTint":[0,1,0]`), "while the tint it left alone carries: %s", answer);
		test::@check(
			answer.contains("LayeredMaterial has no option called 'alphaTest'"),
			"changes are constructor options and nothing else: %s",
			answer
		);
	};
}

<*
 `instantiate({ parallax })` configures base height ray-marching and
 self-shadowing (or disables it with `false`) without colliding in the shared
 material cache, and `LayeredMaterial.bump` reads back the active base relief.
*>
fn void instantiate_parallax_option_and_bump_getter() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "instantiate parallax option and bump getter", `
			const asset = three.load("test/fixtures/layered.glb");
			const findTerrain = (root) => {
				let hit = null;
				root.traverse((o) => { if (o.name === "terrain") hit = o; });
				return hit.material;
			};
			const def = findTerrain(asset.instantiate("level", { materials: true }));
			const pom = findTerrain(asset.instantiate("level", {
				materials: true,
				parallax: { steps: 16, shadow: 0.85 },
			}));
			const off = findTerrain(asset.instantiate("level", {
				materials: true,
				parallax: false,
			}));
			const cloned = pom.clone({ bump: { ...pom.bump, steps: 8 } });
			const refuse = (fn) => { try { fn(); return ""; } catch (e) { return e.message; } };
			return JSON.stringify({
				defSteps: def.bump?.steps ?? null,
				pomMatch: pom.bump !== null
					&& pom.bump.strength === 0.5
					&& Math.abs(pom.bump.distance - 0.1) < 1e-6
					&& pom.bump.steps === 16
					&& pom.bump.shadow === 0.85,
				pomMarched: pom.fragment.includes("parallax_occlusion_uv(") && pom.fragment.includes("16u"),
				pomShadow: pom.fragment.includes("parallax_self_shadow_basis("),
				offBump: off.bump,
				offHasBaseHeight: off.fragment.includes("base_height_map"),
				clonedMatch: cloned.bump !== null
					&& cloned.bump.strength === 0.5
					&& Math.abs(cloned.bump.distance - 0.1) < 1e-6
					&& cloned.bump.steps === 8
					&& cloned.bump.shadow === 0.85,
				clonedMarched8: cloned.fragment.includes("8u"),
				badSteps: refuse(() => asset.instantiate("level", { materials: true, parallax: { steps: 0 } })),
				badShadow: refuse(() => asset.instantiate("level", { materials: true, parallax: { shadow: 2 } })),
			});
		`)!!;
		defer answer.free(mem);

		test::@check(answer.contains(`\"defSteps\":1`), "default keeps 1-step parallax: %s", answer);
		test::@check(
			answer.contains(`\"pomMatch\":true`),
			"parallax option sets bump.steps and bump.shadow: %s",
			answer
		);
		test::@check(
			answer.contains(`\"pomMarched\":true`) && answer.contains(`\"pomShadow\":true`),
			"parallax option generates marched POM and self-shadowing: %s",
			answer
		);
		test::@check(
			answer.contains(`\"offBump\":null`) && answer.contains(`\"offHasBaseHeight\":false`),
			"parallax: false removes base relief: %s",
			answer
		);
		test::@check(
			answer.contains(`\"clonedMatch\":true`) && answer.contains(`\"clonedMarched8\":true`),
			"clone({ bump: { ...mat.bump, steps } }) overrides cleanly: %s",
			answer
		);
		test::@check(
			answer.contains("parallax.steps wants a whole number from 1 to 64"),
			"invalid parallax.steps rejected: %s",
			answer
		);
		test::@check(
			answer.contains("parallax.shadow wants a number from 0 to 1"),
			"invalid parallax.shadow rejected: %s",
			answer
		);
	};
}

fn void height_blend_and_detail_texture_modulate_layer_weight() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "heightBlend and detailTexture shader & GPU check", `
			const baseHeight = new three.DataTexture(new Uint8Array([
				255, 255, 255, 255,
				0,   0,   0,   255,
			]), 2, 1, { colorSpace: three.LinearSRGBColorSpace });
			const detailTex = new three.DataTexture(new Uint8Array([
				200, 200, 200, 255,
				50,  50,  50,  255,
			]), 2, 1, { colorSpace: three.LinearSRGBColorSpace });
			const maskTex = new three.DataTexture(new Uint8Array([
				128, 128, 128, 255,
			]), 1, 1, { colorSpace: three.LinearSRGBColorSpace });
			const mat = new three.LayeredMaterial({
				name: "hb_test",
				height: baseHeight,
				bump: { strength: 0, distance: 0 },
				mask: maskTex,
				layers: [{
					name: "moss",
					tint: [1, 0, 0],
					mask: "r",
					heightBlend: 0.9,
					heightOffset: -0.05,
					detailTexture: detailTex,
					detailStrength: 0.4,
					detailUvScale: 2,
					detailUvOffset: [0.25, 0],
				}],
			});
			const badHb = (() => {
				try {
					new three.LayeredMaterial({ layers: [{ tint: [1, 0, 0], heightBlend: 2 }] });
					return "";
				} catch (e) { return e.message; }
			})();
			const badAttr = (() => {
				try {
					new three.LayeredMaterial({ layers: [{ tint: [1, 0, 0], maskSource: "vertexColor", maskAttribute: "COLOR_9" }] });
					return "";
				} catch (e) { return e.message; }
			})();
			const scene = new three.Scene();
			scene.ambient = 0xffffff;
			const quad = new three.Mesh(new three.PlaneGeometry(4, 2), mat);
			scene.add(quad);
			three.camera.lookAt(0, 0, 0);
			three.camera.orbit(0, 0, 3);
			three.render(scene);
			return JSON.stringify({
				hasBaseHeight: mat.fragment.includes("float hb_base = s.textures.base_height_map.Sample(s.uv).r;"),
				hasDetail: mat.fragment.includes("layer0_detail.Sample(s.uv * float2(2.0, 2.0) + float2(0.25, 0.0)).r"),
				hasBlend: mat.fragment.includes("smoothstep(0.0, 0.02, hb_m0)") && mat.fragment.includes("smoothstep(0.95, 1.0, hb_m0)"),
				jsonHb: mat.layers[0].toJSON().heightBlend,
				jsonOff: mat.layers[0].toJSON().heightOffset,
				jsonDet: mat.layers[0].toJSON().detailStrength,
				badHb,
				badAttr,
			});
		`)!!;
		defer answer.free(mem);

		test::@check(answer.contains(`\"hasBaseHeight\":true`), "expected distance-consistent hb_base sample: %s", answer);
		test::@check(answer.contains(`\"hasDetail\":true`), "expected detailTexture transform sample: %s", answer);
		test::@check(answer.contains(`\"hasBlend\":true`), "expected endpoint-clamped Mishkinis height blend: %s", answer);
		test::@check(answer.contains(`\"jsonHb\":0.9`) && answer.contains(`\"jsonOff\":-0.05`) && answer.contains(`\"jsonDet\":0.4`), "expected LayerView toJSON fields: %s", answer);
		test::@check(answer.contains("heightBlend wants a number from 0 to 1"), "expected invalid heightBlend rejected: %s", answer);
		test::@check(answer.contains("maskAttribute is 'COLOR_9'"), "expected invalid maskAttribute rejected: %s", answer);

		image::Image shot = run.renderer.capture()!!;
		defer shot.free();
		// Left half (baseHeight=1) resists the red overlay (bright neutral gray),
		// right half (baseHeight=0) accepts it (strong red > green).
		sz left_off = ((sz)(H / 2) * (sz)W + (sz)(W / 3)) * 4;
		sz right_off = ((sz)(H / 2) * (sz)W + (sz)(2 * W / 3)) * 4;
		int left_rg = (int)shot.pixels[left_off] - (int)shot.pixels[left_off + 1];
		int right_rg = (int)shot.pixels[right_off] - (int)shot.pixels[right_off + 1];
		test::@check(
			right_rg > left_rg + 40,
			"expected low base-height side (%d) to accept more red overlay than high base-height side (%d)",
			right_rg, left_rg
		);
	};
}

fn void color0_tint_and_color1_mask_coexist_on_layered_mesh() @test
{
	String in_glb = "build/test_dual_color_layers.glb";
	String out_glb = "build/test_dual_color_layers_roundtrip.glb";
	defer (void)file::delete(in_glb);
	defer (void)file::delete(out_glb);

	{
		gltf::GltfBuilder builder = gltf::builder();
		defer builder.free();

		char[4] px = { 128, 128, 128, 255 };
		image::Image img = { .width = 1, .height = 1, .bit_depth = 8, .format = image::PixelFormat.RGBA, .pixels = px[..] };
		char[] png_bytes = png::save_bytes(&img, mem)!!;
		defer mem::free(png_bytes);
		uint det_img = builder.add_image("detail", png_bytes, gltf::ImageType.IMAGE_PNG);
		uint det_tex = builder.add_texture(det_img);

		uint mat = builder.add_material("dual_mat", base_color: { 1, 1, 1, 1 });
		uint stack = builder.add_material_layers(mat, gltf::texture_ref(-1));
		gltf::WriteMaterialLayer layer = gltf::material_layer("overlay_red");
		layer.baseColorFactor = { 1, 0, 0, 1 };
		layer.mask.source = gltf::LayerMaskSource.VERTEX_COLOR;
		layer.mask.attribute = "COLOR_1";
		layer.mask.channel = gltf::LayerMaskChannel.R;
		layer.height_blend = 0.75;
		layer.height_offset = -0.05;
		layer.detailTexture = gltf::texture_ref((int)det_tex);
		layer.detail_strength = 0.4;
		builder.add_layer(stack, layer);

		Vec3[8] pos = {
			{ -1.5, -0.75, 0 }, { 0, -0.75, 0 }, { 0, 0.75, 0 }, { -1.5, 0.75, 0 },
			{ 0, -0.75, 0 },    { 1.5, -0.75, 0 }, { 1.5, 0.75, 0 }, { 0, 0.75, 0 },
		};
		Vec3[8] norm = {
			{ 0, 0, 1 }, { 0, 0, 1 }, { 0, 0, 1 }, { 0, 0, 1 },
			{ 0, 0, 1 }, { 0, 0, 1 }, { 0, 0, 1 }, { 0, 0, 1 },
		};
		Vec2[8] uv = {
			{ 0, 1 }, { 1, 1 }, { 1, 0 }, { 0, 0 },
			{ 0, 1 }, { 1, 1 }, { 1, 0 }, { 0, 0 },
		};
		Vec4[8] col0 = {
			{ 0, 1, 0, 1 }, { 0, 1, 0, 1 }, { 0, 1, 0, 1 }, { 0, 1, 0, 1 },
			{ 0, 1, 0, 1 }, { 0, 1, 0, 1 }, { 0, 1, 0, 1 }, { 0, 1, 0, 1 },
		};
		Vec4[8] col1 = {
			{ 0, 0, 0, 1 }, { 0, 0, 0, 1 }, { 0, 0, 0, 1 }, { 0, 0, 0, 1 },
			{ 1, 0, 0, 1 }, { 1, 0, 0, 1 }, { 1, 0, 0, 1 }, { 1, 0, 0, 1 },
		};
		uint[12] idx = { 0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7 };

		gltf::WriteAttribute[5] attrs = {
			{ .name = "POSITION", .accessor = builder.add_positions(pos[..]) },
			{ .name = "NORMAL", .accessor = builder.add_vec3(norm[..]) },
			{ .name = "TEXCOORD_0", .accessor = builder.add_vec2(uv[..]) },
			{ .name = "COLOR_0", .accessor = builder.add_vec4(col0[..]) },
			{ .name = "COLOR_1", .accessor = builder.add_vec4(col1[..]) },
		};
		uint mesh = builder.add_mesh("dual_quad");
		builder.add_primitive(mesh, attrs[..], (int)builder.add_indices(idx[..]), (int)mat);
		builder.add_root(builder.add_node("dual_quad", mesh: (int)mesh));
		builder.save_glb(in_glb)!!;
	}

	@with_js_gpu(; three::JsRuntime* run)
	{
		String answer = script(run, "dual COLOR_0 tint + COLOR_1 mask render and export", `
			const asset = three.load("build/test_dual_color_layers.glb");
			const scene = new three.Scene();
			scene.ambient = 0xffffff;
			const root = asset.instantiate({ materials: true });
			scene.add(root);
			three.camera.lookAt(0, 0, 0);
			three.camera.orbit(0, 0, 3);
			three.render(scene);
			scene.export("build/test_dual_color_layers_roundtrip.glb");
			return JSON.stringify({ drawn: three.stats().drawCalls });
		`)!!;
		defer answer.free(mem);

		image::Image shot = run.renderer.capture()!!;
		defer shot.free();
		sz left_off = ((sz)(H / 2) * (sz)W + (sz)(W / 3)) * 4;
		sz right_off = ((sz)(H / 2) * (sz)W + (sz)(2 * W / 3)) * 4;
		test::@check(
			shot.pixels[left_off + 1] > shot.pixels[left_off] + 60,
			"expected unmasked left quad to keep green COLOR_0 tint, got rgb=(%d,%d,%d)",
			shot.pixels[left_off], shot.pixels[left_off + 1], shot.pixels[left_off + 2]
		);
		test::@check(
			shot.pixels[right_off] > shot.pixels[right_off + 1] + 60,
			"expected COLOR_1-masked right quad to draw red overlay, got rgb=(%d,%d,%d)",
			shot.pixels[right_off], shot.pixels[right_off + 1], shot.pixels[right_off + 2]
		);
	};

	gltf::GltfStream stream = gltf::open(out_glb)!!;
	defer stream.close();
	test::@check(stream.gltf.meshes.len() >= 1, "expected exported mesh");
	gltf::Primitive prim = stream.gltf.meshes[0].primitives[0];
	test::@check(prim.attributes.has_key("COLOR_0"), "expected COLOR_0 preserved on export");
	test::@check(prim.attributes.has_key("COLOR_1"), "expected COLOR_1 preserved on export");
	sz mat_idx = prim.attributes.get("material")!!;
	gltf::Material* m = stream.gltf.materials.get_ref(mat_idx);
	test::@check(m.has_layers() && m.layers_ext.layers.len() == 1, "expected exported layer stack");
	gltf::MaterialLayer l = m.layers_ext.layers[0];
	test::@check(l.mask.source == gltf::LayerMaskSource.VERTEX_COLOR, "expected VERTEX_COLOR mask");
	test::@check(l.mask.attribute == "COLOR_1", "expected COLOR_1 mask attribute, got '%s'", l.mask.attribute);
	test::@check(math::abs(l.height_blend - 0.75f) < 1e-4f, "expected heightBlend round-trip");
	test::@check(math::abs(l.height_offset - (-0.05f)) < 1e-4f, "expected heightOffset round-trip");
	test::@check(l.detailTexture.source >= 0, "expected detailTexture round-trip");
	test::@check(math::abs(l.detail_strength - 0.4f) < 1e-4f, "expected detailStrength round-trip");
}
