<*
 `three.texture(path)`: a PNG or JPEG off disk, and the material that wears it.

	`c3c test --trust=full --test-noleak --test-filter three_tests::texture`

 The fixtures are written by `test/fixtures/make_texture_files.py`, checked in
 beside them so that what the binaries hold is readable. Two of them are load-
 bearing in a way their names do not say:

 - `checker.png` holds **the same picture as the image embedded in
   `textured.glb`**, which is what makes `a_loose_file_and_a_gltf_image_are_one_upload`
   a test of the content hash rather than of two unrelated files happening to
   both load. The generator imports `make_textured.py` rather than copying it, so
   they cannot drift apart into a test that passes by asserting nothing.
 - `mislabelled.png` is `green.jpg` byte for byte. So "the format came from the
   bytes" is not asserted by the load succeeding — a PNG decoder could in
   principle fail in a way that looked like success — it is asserted by the two
   files landing in the *same texture slot*, which can only happen if both
   decoded to identical pixels.

 The render checks assert on pixels, for `three_tests::asset`'s reason: a
 material that is wired up wrong renders a perfectly valid frame and reports no
 error at all. The colours are chosen so no two of them can be confused —
 magenta and near-black for the checker, and a green with almost no red or blue
 in it for the override.
*>
module three_tests::texture;

import three;
import three_tests::device;
import vk;
import image;
import std::core::test;
import std::io;
import std::io::file;
import ktx::container;
import ktx::basis;
import std::math;
import std::math::vector;

const String CHECKER = "test/fixtures/checker.png";
const String GREEN = "test/fixtures/green.jpg";
const String MISLABELLED = "test/fixtures/mislabelled.png";
const String NOT_AN_IMAGE = "test/fixtures/not_an_image.png";
const String DEEP = "test/fixtures/deep.png";
const String OBLONG_BC7 = "test/fixtures/oblong_bc7.ktx2";
const String TEXTURED_BC7 = "test/fixtures/textured_bc7.glb";

<*
 The glTF whose two embedded images hold the checkerboard `checker.png` holds.
*>
const String TEXTURED = "test/fixtures/textured.glb";

const uint W = 200;
const uint H = 150;

<*
 The same, with a JavaScript runtime over it — for the checks that exercise the
 verb a script actually calls rather than the function underneath it.
*>
macro @with_js_gpu(; @body(three::JsRuntime* run))
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();

	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();

	@body(&runtime);
}

macro @with_pass(; @body(three::Renderer* renderer))
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();

	@body(renderer);
}

<*
 How many pixels are recognisably one colour, by a test that cannot be satisfied
 by any of the others on screen.

 Deliberately loose on brightness and tight on hue. The shader multiplies by the
 light term and by `PRIMITIVE_COLOR`, so the value that arrives is not the value
 in the file — but nothing in these fixtures turns magenta into green on the way.

 This used to say the looseness was also for "sampled as sRGB into a linear
 target", which was a description of the gamma defect written as though it were
 a fact of life. It is not one any more; `three_tests::color` asserts the round
 trip exactly, and this suite stays loose only because it is about hue.
*>
fn uint count_magenta(image::Image* shot)
{
	uint found = 0;
	for (sz i = 0; i < shot.pixels.len; i += 4)
	{
		if (shot.pixels[i] > 80 && shot.pixels[i + 2] > 80 && shot.pixels[i + 1] < 40) found++;
	}
	return found;
}

fn uint count_green(image::Image* shot)
{
	uint found = 0;
	for (sz i = 0; i < shot.pixels.len; i += 4)
	{
		if (shot.pixels[i + 1] > 60 && shot.pixels[i] < 40 && shot.pixels[i + 2] < 40) found++;
	}
	return found;
}

<*
 How many times the colour changes along the middle row of the frame.

 The measure `material.repeat` is asserted with, and it is chosen to be robust
 where a pixel count is not: it does not care how much of the frame the surface
 covers, how the sampler filtered the edges, or how bright the light was. What it
 counts is how many tile boundaries crossed the row, which is exactly what a
 repeat multiplies.

 The threshold is on the sum of the channel differences rather than on any one
 channel, so it registers a magenta-to-black edge and would register a
 green-to-blue one too.
*>
fn uint row_transitions(image::Image* shot)
{
	sz bpp = shot.bytes_per_pixel();
	sz row = (sz)(shot.height / 2) * (sz)shot.width * bpp;
	uint changes = 0;
	for (sz x = 1; x < (sz)shot.width; x++)
	{
		sz a = row + (x - 1) * bpp;
		sz b = row + x * bpp;
		int delta = math::abs((int)shot.pixels[a] - (int)shot.pixels[b])
			+ math::abs((int)shot.pixels[a + 1] - (int)shot.pixels[b + 1])
			+ math::abs((int)shot.pixels[a + 2] - (int)shot.pixels[b + 2]);
		if (delta > 60) changes++;
	}
	return changes;
}

<*
 How many pixels differ between two frames of the same size.

 Used where the claim is "the picture changed" rather than "this pixel changed",
 which is the honest form of it for anything that slides: a single sample can
 land on the same colour after a shift and say nothing.
*>
fn uint pixels_that_differ(image::Image* a, image::Image* b)
{
	if (a.pixels.len != b.pixels.len) return 0;
	uint moved = 0;
	for (sz i = 0; i < a.pixels.len; i += 4)
	{
		int delta = math::abs((int)a.pixels[i] - (int)b.pixels[i])
			+ math::abs((int)a.pixels[i + 1] - (int)b.pixels[i + 1])
			+ math::abs((int)a.pixels[i + 2] - (int)b.pixels[i + 2]);
		if (delta > 60) moved++;
	}
	return moved;
}

fn char[3] centre_of(image::Image* shot)
{
	sz bpp = shot.bytes_per_pixel();
	sz at = ((sz)(shot.height / 2) * (sz)shot.width + (sz)(shot.width / 2)) * bpp;
	return { shot.pixels[at], shot.pixels[at + 1], shot.pixels[at + 2] };
}

fn uint count_dark(image::Image* shot)
{
	uint found = 0;
	for (sz i = 0; i < shot.pixels.len; i += 4)
	{
		if (shot.pixels[i] < 20 && shot.pixels[i + 1] < 20 && shot.pixels[i + 2] < 20) found++;
	}
	return found;
}

// ============================================================================
// Reading a file
// ============================================================================

<*
 The fixtures exist. Everything below is meaningless without them, and a missing
 file should say so once rather than as eleven confusing failures.
*>
fn void the_fixtures_are_there() @test
{
	String[6] fixtures = { CHECKER, GREEN, MISLABELLED, NOT_AN_IMAGE, DEEP, TEXTURED };
	foreach (path : fixtures)
	{
		test::@check(
			file::is_file(path), "%s is missing — regenerate with test/fixtures/make_texture_files.py", path
		);
	}
}

<*
 A PNG becomes a texture with the extents the file declares.

 The extents are checked rather than only the success, because a decoder that
 lost a dimension still returns an image and still uploads: `three.texture` hands
 `width` and `height` back for a script to size a plane by, and a texture that
 loaded at the wrong size is exactly the thing worth being able to see.
*>
fn void a_png_file_becomes_a_texture() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;
		int index = assets.load_texture_file(&renderer.gpu, CHECKER)!!;

		test::@check(index >= 0, "the checkerboard did not load");
		test::@check(assets.texture_count() == 1, "%d textures resident after one load", assets.texture_count());

		three::Texture* uploaded = assets.texture_at(index);
		test::@check(uploaded.width == 8 && uploaded.height == 8,
			"the 8x8 checkerboard uploaded as %dx%d", uploaded.width, uploaded.height);
	};
}

<*
 A JPEG does too, which is the other half of what `image.c3l` decodes.

 Separate from the PNG check rather than a loop over both, because the two go
 through different decoders and a failure that named neither would be a failure
 worth bisecting by hand.
*>
fn void a_jpeg_file_becomes_a_texture() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;
		int index = assets.load_texture_file(&renderer.gpu, GREEN)!!;

		test::@check(index >= 0, "the JPEG did not load");
		three::Texture* uploaded = assets.texture_at(index);
		test::@check(uploaded.width == 32 && uploaded.height == 32,
			"the 32x32 JPEG uploaded as %dx%d", uploaded.width, uploaded.height);
	};
}

<*
 A JPEG named `.png` loads as a JPEG.

 **Asserted by the slot, not by the success.** `mislabelled.png` is `green.jpg`
 byte for byte, so if the name had chosen the decoder this would either have
 failed outright or — the case worth guarding — produced *something* that was not
 the same picture. Landing in the same texture slot means the decoded RGBA was
 identical, which only the right decoder produces.
*>
fn void the_format_is_read_from_the_bytes_not_the_name() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;
		int honest = assets.load_texture_file(&renderer.gpu, GREEN)!!;
		int renamed = assets.load_texture_file(&renderer.gpu, MISLABELLED)!!;

		test::@check(renamed == honest,
			"the same JPEG under two names became textures %d and %d", honest, renamed);
		test::@check(assets.texture_count() == 1,
			"%d textures resident — the renamed copy was decoded as something else", assets.texture_count());
	};
}

<*
 Something that is not an image is refused by name.

 Three refusals and three different things to do about them, which is why they
 are three faults and not one: check the path, convert the file, re-export it at
 eight bits. A single "could not load" would cost the agent all of that.
*>
fn void a_file_that_is_not_an_image_says_which_it_is() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;

		int? refused = assets.load_texture_file(&renderer.gpu, NOT_AN_IMAGE);
		if (catch err = refused)
		{
			test::@check(err == three::TEXTURE_FORMAT_UNKNOWN, "text under a .png name reported %s", err);
		}
		else
		{
			test::@check(false, "a text file loaded as a texture");
		}

		int? missing = assets.load_texture_file(&renderer.gpu, "test/fixtures/nothing_here.png");
		if (catch err = missing)
		{
			test::@check(err == three::TEXTURE_UNREADABLE, "a missing file reported %s", err);
		}
		else
		{
			test::@check(false, "a file that is not there loaded as a texture");
		}

		test::@check(assets.texture_count() == 0,
			"%d textures resident after two refusals", assets.texture_count());
	};
}

<*
 A 16-bit PNG is refused rather than rendered from the wrong bytes.

 It decodes — `image.c3l` handles 16-bit fine — and `Image.to_rgba` is the thing
 that cannot narrow it: it indexes as though the source were 8-bit, so what
 reaches the device is not a darker version of the picture, it is a different
 picture assembled from half of each channel. Garbled pixels read as a decoder
 bug; a named refusal reads as what it is.
*>
fn void a_sixteen_bit_png_is_refused_rather_than_garbled() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;

		int? refused = assets.load_texture_file(&renderer.gpu, DEEP);
		if (catch err = refused)
		{
			test::@check(err == three::TEXTURE_BIT_DEPTH, "a 16-bit PNG reported %s", err);
		}
		else
		{
			test::@check(false, "a 16-bit PNG uploaded; to_rgba cannot narrow one, so those are the wrong bytes");
		}
	};
}

// ============================================================================
// Sharing
// ============================================================================

<*
 **The headline.** A file on disk and the identical image inside a `.glb` are one
 upload.

 This is what `load_texture_file` going through `claim_texture` buys, and it is
 the reason that refactor happened rather than the loader uploading for itself.
 The hash is over the decoded RGBA, so where the bytes came from — an embedded
 bufferView or a path — is not supposed to be visible at all. Two texture slots
 here would mean a game that ships a texture both loose and inside a model pays
 twice for it, silently, and `stats().textures` would say two while the picture
 stayed identical.

 The glTF is loaded first on purpose. The other order works too and is a weaker
 test: `textured.glb` holds *two* images with identical bytes, so it exercises
 the hash on its own and could pass while the loose file made a third slot.
*>
fn void a_loose_file_and_a_gltf_image_are_one_upload() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;

		renderer.pass.load(&renderer.gpu, TEXTURED)!!;
		test::@check(assets.texture_count() == 1,
			"the fixture's two identical images uploaded as %d textures", assets.texture_count());

		int loose = assets.load_texture_file(&renderer.gpu, CHECKER)!!;
		test::@check(assets.texture_count() == 1,
			"the same picture off disk made a second slot: %d textures", assets.texture_count());
		test::@check(assets.texture_refs(loose) > 1,
			"the loose load did not join the existing slot — it holds %d references", assets.texture_refs(loose));
	};
}

<*
 The same file twice is one upload and two references.

 Two references rather than one because each caller releases separately: a script
 holding two handles to one picture and disposing one must not take the image
 out from under the other.
*>
fn void the_same_file_twice_is_one_upload_and_two_references() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;

		int first = assets.load_texture_file(&renderer.gpu, CHECKER)!!;
		int second = assets.load_texture_file(&renderer.gpu, CHECKER)!!;

		test::@check(first == second, "the same file loaded as textures %d and %d", first, second);
		test::@check(assets.texture_count() == 1, "%d textures resident", assets.texture_count());
		test::@check(assets.texture_refs(first) == 2,
			"two loads left %d references, so one dispose would free an image the other still holds",
			assets.texture_refs(first)
		);

		assets.release_texture(&renderer.gpu, first);
		test::@check(assets.texture_alive(first), "releasing one of two references freed the image");
		assets.release_texture(&renderer.gpu, second);
		test::@check(!assets.texture_alive(first), "releasing the last reference left the slot alive");
		test::@check(assets.texture_count() == 0, "%d textures resident after both releases", assets.texture_count());
	};
}

// ============================================================================
// Wearing it
// ============================================================================

<*
 A material's map reaches the screen.

 A plane rather than the built-in triangle, because the triangle carries no uvs
 and `mesh.shady` reads the uv stream only under `FLAG_HAS_UVS` — so this would pass on a
 renderer that ignored the map entirely and drew the base colour, which is white.
 The checkerboard is the fixture that cannot be faked: a lost texture is flat
 white, and broken uvs are one flat sample. Neither puts magenta next to
 near-black.
*>
fn void a_material_map_reaches_the_screen() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;
		three::Scene* scene = renderer.pass.scene;

		int texture = assets.load_texture_file(&renderer.gpu, CHECKER)!!;
		uint material = renderer.pass.create_texture_material(texture)!!;

		three::AssetId plane = assets.primitive(&renderer.gpu, three::plane_shape(2, 2))!!;
		three::NodeId node = scene.add_mesh(plane, 0);
		scene.set_material(node, material);
		renderer.pass.frame_camera();

		image::Image shot = renderer.capture()!!;
		defer shot.free();

		uint magenta = count_magenta(&shot);
		uint dark = count_dark(&shot);
		test::@check(magenta > 100, "only %d magenta pixels — the material's map is not being sampled", magenta);
		test::@check(dark > 100, "only %d dark pixels — the checker is not there, so the uvs are wrong", dark);
	};
}

<*
 The material's map wins over the image the mesh brought.

 `textured.glb`'s first quad carries the checkerboard on its own `GpuMesh`, so
 this draws a mesh that already has a texture and asserts that the material's
 replaces it. The other way round — the file quietly overruling a map a script
 asked for — is the failure worth catching, and it looks exactly like the
 assignment having done nothing.

 Asserted in both directions: the green has to arrive *and* the magenta has to
 go. Checking only for green would pass on a renderer that drew both quads and
 happened to put green somewhere.
*>
fn void a_material_map_wins_over_the_image_the_mesh_brought() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;
		three::Scene* scene = renderer.pass.scene;

		three::AssetId textured = assets.load(&renderer.gpu, TEXTURED)!!;
		three::NodeId node = scene.add_mesh(textured, 0);
		renderer.pass.frame_camera();

		image::Image before = renderer.capture()!!;
		defer before.free();
		test::@check(count_magenta(&before) > 100,
			"the fixture's own checkerboard is not on screen (%d magenta pixels), so this test proves nothing",
			count_magenta(&before)
		);

		int green = assets.load_texture_file(&renderer.gpu, GREEN)!!;
		uint material = renderer.pass.create_texture_material(green)!!;
		scene.set_material(node, material);

		image::Image after = renderer.capture()!!;
		defer after.free();

		test::@check(count_green(&after) > 100,
			"only %d green pixels — the material's map did not replace the mesh's own", count_green(&after));
		test::@check(count_magenta(&after) == 0,
			"%d magenta pixels remain — the mesh's own texture is still being sampled", count_magenta(&after));
	};
}

<*
 A material holds a reference to its map for as long as it names it.

 The reference the *script* holds and the one the *material* holds are different
 references, which is what makes `texture.dispose()` safe to call as soon as a
 script is done referring to a texture rather than something to be timed against
 the materials using it.
*>
fn void a_material_holds_a_reference_to_its_map() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;

		int texture = assets.load_texture_file(&renderer.gpu, CHECKER)!!;
		test::@check(assets.texture_refs(texture) == 1, "a fresh load holds %d references", assets.texture_refs(texture));

		uint material = renderer.pass.create_texture_material(texture)!!;
		test::@check(assets.texture_refs(texture) == 2,
			"a material naming the texture left %d references", assets.texture_refs(texture));

		// The script letting go of its handle. The material still draws with it.
		assets.release_texture(&renderer.gpu, texture);
		test::@check(assets.texture_alive(texture),
			"disposing the script's handle freed an image a material is still drawing with");
		test::@check(renderer.pass.material(material).texture == texture,
			"the material stopped naming its map");
	};
}

<*
 Re-pointing a map moves the reference rather than adding one.

 The count going up and never coming down is the leak this catches, and it has no
 other symptom: the picture is right, the material is right, and the texture
 table grows by one dead image per assignment for the life of the process.
*>
fn void re_pointing_a_map_moves_the_reference() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;

		int checker = assets.load_texture_file(&renderer.gpu, CHECKER)!!;
		int green = assets.load_texture_file(&renderer.gpu, GREEN)!!;
		uint material = renderer.pass.create_texture_material(checker)!!;

		test::@check(assets.texture_refs(checker) == 2, "%d references before the move", assets.texture_refs(checker));

		renderer.pass.set_material_map(&renderer.gpu, material, green)!!;
		test::@check(assets.texture_refs(checker) == 1,
			"the old map still holds %d references after the material stopped naming it",
			assets.texture_refs(checker)
		);
		test::@check(assets.texture_refs(green) == 2,
			"the new map holds %d references", assets.texture_refs(green));

		// Clearing it puts the material back on whatever the mesh carries, and
		// gives the last material-held reference back.
		renderer.pass.set_material_map(&renderer.gpu, material, three::NO_TEXTURE)!!;
		test::@check(assets.texture_refs(green) == 1,
			"clearing the map left %d references on it", assets.texture_refs(green));
		test::@check(renderer.pass.material(material).texture == three::NO_TEXTURE,
			"the material still names a map after it was cleared");
	};
}

<*
 The last reference going takes the image with it, even from a material.

 `MeshPass.free` releases what its materials hold before `Assets.free` walks the
 table, so a material's reference is a real one and not a formality — and the
 leak tracker is what proves it, since a count left standing here is invisible in
 every other test.
*>
fn void the_shared_slot_survives_the_scripts_handle() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;

		int texture = assets.load_texture_file(&renderer.gpu, CHECKER)!!;
		uint material = renderer.pass.create_texture_material(texture)!!;
		assets.release_texture(&renderer.gpu, texture);

		three::AssetId plane = assets.primitive(&renderer.gpu, three::plane_shape(2, 2))!!;
		three::NodeId node = renderer.pass.scene.add_mesh(plane, 0);
		renderer.pass.scene.set_material(node, material);
		renderer.pass.frame_camera();

		image::Image shot = renderer.capture()!!;
		defer shot.free();

		test::@check(count_magenta(&shot) > 100,
			"only %d magenta pixels — the image went when the script's handle did", count_magenta(&shot));
	};
}

// ============================================================================
// What a material will not accept
// ============================================================================

<*
 The built-in materials refuse a map.

 `DEFAULT_MATERIAL` is what every node draws with until it is given something
 else, so a map on it would texture the whole scene through a handle that reads
 like it names one material. `LINE_MATERIAL` is refused because a debug line
 carries no uvs, and offering a setting that silently does nothing is worse than
 not offering it.
*>
fn void the_built_in_materials_refuse_a_map() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;
		int texture = assets.load_texture_file(&renderer.gpu, CHECKER)!!;

		uint[3] built_in = { three::DEFAULT_MATERIAL, three::LINE_MATERIAL, three::LINE_MATERIAL_DEPTH };
		foreach (index : built_in)
		{
			if (catch err = renderer.pass.set_material_map(&renderer.gpu, index, texture))
			{
				test::@check(err == three::MATERIAL_UNKNOWN, "material %d refused a map with %s", index, err);
			}
			else
			{
				test::@check(false, "built-in material %d accepted a map that every node shares", index);
			}
		}

		test::@check(assets.texture_refs(texture) == 1,
			"a refused assignment left %d references — it retained before it refused",
			assets.texture_refs(texture)
		);
	};
}

<*
 A texture that is not there cannot be given to a material.

 **The index used is a disposed one, not an out-of-range one**, and that is the
 whole difference between this test and a weaker version of it. An index past the
 end of the table is refused by every function that touches it almost by
 accident. A *disposed* index is in range, names a slot that is really there, and
 differs from a live one only by a flag — so it is the one that gets through, and
 it is the one a script actually produces: dispose, then assign.

 The last check is the one with teeth. A refusal that retained on its way out
 would leave a reference standing on a dead slot, which nothing observes until
 `free_textures` hands that slot to the next upload — and the new occupant then
 starts one reference too high and is never freed. That is a leak whose symptom
 appears an arbitrary number of loads later, attached to the wrong image.

 **That last check is guarded twice, and this test only catches losing both.**
 `set_material_map` validates before it retains, and `retain_texture` refuses a
 dead slot on its own; either one alone is enough, so deleting just one leaves
 this passing. Verified by injection rather than assumed — it is worth knowing
 that this is a belt-and-braces check and not a single-point one, so that nobody
 deletes the "redundant" guard on the strength of the suite staying green.
*>
fn void a_texture_that_is_not_there_is_refused() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;

		// **The keeper is loaded first, and that order is the test.** A freed slot
		// goes on `free_textures` and the next upload takes it — so loading the
		// keeper *after* disposing would hand it the very index under test, and
		// `dead` would name a live texture again. Written the other way round
		// first, and this is what caught it: the second refusal passed, because
		// there was nothing left to refuse.
		int keeper = assets.load_texture_file(&renderer.gpu, GREEN)!!;
		int dead = assets.load_texture_file(&renderer.gpu, CHECKER)!!;
		assets.release_texture(&renderer.gpu, dead);
		test::@check(!assets.texture_alive(dead), "the fixture for this test is supposed to be a disposed slot");

		if (catch err = renderer.pass.create_texture_material(dead))
		{
			test::@check(err == three::MATERIAL_TEXTURE_UNKNOWN, "a disposed index reported %s", err);
		}
		else
		{
			test::@check(false, "a material was built over a texture that had been disposed");
		}

		uint material = renderer.pass.create_texture_material(keeper)!!;

		if (catch err = renderer.pass.set_material_map(&renderer.gpu, material, dead))
		{
			test::@check(err == three::MATERIAL_TEXTURE_UNKNOWN, "assigning a disposed index reported %s", err);
		}
		else
		{
			test::@check(false, "a material accepted a map that had been disposed");
		}

		test::@check(renderer.pass.material(material).texture == keeper,
			"a refused assignment changed the map anyway");

		// Read off the slot rather than through `texture_refs`, which answers zero
		// for anything not alive and would report success either way. The raw
		// count is the only place a retain on a dead slot is visible.
		test::@check(assets.textures[dead].refs == 0,
			"the disposed slot came out of two refusals holding %d references",
			assets.textures[dead].refs
		);
	};
}

<*
 A material with no map is a side and nothing else, and that is a use.

 It is the cheapest skydome: a sphere seen from inside shows only its back faces,
 and before this the only way to ask for `BackSide` was to compile a
 `ShaderMaterial` for it. Nothing else in the tree covers "the built-in pipeline,
 with a side" because until now it could not be asked for.
*>
fn void a_material_with_no_map_still_carries_a_side() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		uint material = renderer.pass.create_texture_material(three::NO_TEXTURE, three::SIDE_BACK)!!;

		three::Material* built = renderer.pass.material(material);
		test::@check(built != null, "a material with no map was not built");
		test::@check(built.texture == three::NO_TEXTURE, "it came out naming texture %d", built.texture);
		test::@check(built.cull == CULL_MODE_FRONT_BIT,
			"BackSide has to cull the front faces, which is what makes a skydome visible from inside");
	};
}

<*
 The default material has no texture of its own, with images in the table.

 This exists for one line in `MeshPass.init`. `Material.texture` is an `int` and
 C3 zero-fills what a designated initializer leaves out, so a forgotten
 `.texture = NO_TEXTURE` there does not render untextured — it renders **texture
 zero**, whatever the first image any asset happened to upload was, on every node
 in the scene that was never given a material.

 Nothing else catches it. Every other check here builds a material on purpose and
 hands it a texture on purpose, so they all pass with the field zeroed. The shape
 of this test is what makes it work: an image in the table that the geometry has
 no business wearing, and a plane drawn with the material a script never chose.
*>
fn void the_default_material_wears_no_texture_of_its_own() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;

		// Texture 0, and nothing names it. A forgotten `NO_TEXTURE` puts it on
		// the plane below.
		int index = assets.load_texture_file(&renderer.gpu, CHECKER)!!;
		test::@check(index == 0, "the checkerboard took slot %d, so this test is not about slot zero", index);

		three::AssetId plane = assets.primitive(&renderer.gpu, three::plane_shape(2, 2))!!;
		three::NodeId node = renderer.pass.scene.add_mesh(plane, 0);
		test::@check(renderer.pass.scene.node(node).material == three::DEFAULT_MATERIAL,
			"a new node is supposed to start on the default material");
		renderer.pass.frame_camera();

		image::Image shot = renderer.capture()!!;
		defer shot.free();

		test::@check(count_magenta(&shot) == 0,
			"%d magenta pixels on a plane nobody gave a texture — the default material is wearing texture 0",
			count_magenta(&shot)
		);
	};
}

<*
 A hull wears its map.

 This test used to assert the opposite, and the sentence it carried — "a
 `ConvexGeometry` has no natural parameterisation, so the material is set, correct
 and invisible" — was the sharp edge `plan.md` §2 recorded. `scene/convex.c3` now
 gives every face its own planar projection, so a hull is texturable and the check
 is that the image actually arrives.

 Both halves of the old test are kept, because they still separate the two
 failures worth separating: nothing on screen at all is a geometry bug, and no
 magenta on screen is a uv one.

 The map is checked for *presence* rather than for placement. Where a particular
 checker square lands on a particular facet is `three_tests::convex`'s business —
 `the_hull_is_projected_face_by_face` pins the projection exactly, in numbers,
 with no renderer involved — and asserting it again through a picture would be a
 second, weaker copy of that.

 **The no-uv path is still reachable and is still not an error**: a glTF mesh with
 no `TEXCOORD_0` uploads with `has_uvs` false and draws its base colour, which is
 what `mesh.shady`'s branch is for. Nothing in the parametric or hull API can
 produce one any more.
*>
fn void a_hull_wears_its_map() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;
		three::Scene* scene = renderer.pass.scene;

		int texture = assets.load_texture_file(&renderer.gpu, CHECKER)!!;
		uint material = renderer.pass.create_texture_material(texture)!!;

		Vec3[8] corners = {
			{ -1, -1, -1 }, { 1, -1, -1 }, { 1, 1, -1 }, { -1, 1, -1 },
			{ -1, -1, 1 }, { 1, -1, 1 }, { 1, 1, 1 }, { -1, 1, 1 },
		};
		three::AssetId hull = assets.convex(&renderer.gpu, corners[..])!!;
		test::@check(assets.mesh(hull, 0).has_uvs, "the hull uploaded with no uv stream");

		three::NodeId node = scene.add_mesh(hull, 0);
		scene.set_material(node, material);
		renderer.pass.frame_camera();

		image::Image shot = renderer.capture()!!;
		defer shot.free();

		uint drawn = 0;
		for (sz i = 0; i < shot.pixels.len; i += 4)
		{
			if (shot.pixels[i] > 30 || shot.pixels[i + 1] > 30 || shot.pixels[i + 2] > 30) drawn++;
		}
		test::@check(drawn > 100, "the hull drew %d lit pixels — this is a geometry failure, not a uv one", drawn);
		test::@check(count_magenta(&shot) > 0,
			"the checkerboard is nowhere on the hull: %d magenta pixels", count_magenta(&shot));
	};
}

// ============================================================================
// Reading pixels back
//
// Textures were write-only: pixels went to the device and could not come back.
// Two costs, and they looked unrelated. `examples/village` needed each generated
// texture's average colour to bake into its glTF export, and with no readback
// the choice was a second copy of all eleven generators — which drifts from the
// real ones silently — or accumulating the mean inside the loop that wrote them,
// which only works for a script that owns both sides. And a texture nothing can
// read is a texture nothing can test: every check above goes the long way round,
// through a rendered frame, because there was no shorter one.
// ============================================================================

<*
 A `DataTexture` reads back as the array it was built from, byte for byte.

 The claim worth making exactly rather than approximately, because it pins the
 whole chain at once: the upload copies, the image is `R8G8B8A8_SRGB`,
 `vkCmdCopyImageToBuffer` converts nothing, and the layout goes back where the
 descriptor expects it. Any of those being wrong shows up here as a number.

 Deliberately not a flat colour — a gradient with all four channels moving, so a
 channel swizzle, a row-stride mistake or a half-copied image cannot pass. A
 solid fill would survive all three.
*>
fn void a_data_texture_reads_back_as_the_bytes_it_was_given() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const w = 16, h = 12;
			const px = new Uint8Array(w * h * 4);
			for (let y = 0; y < h; y++) {
				for (let x = 0; x < w; x++) {
					const i = (y * w + x) * 4;
					px[i] = x * 16;
					px[i + 1] = y * 20;
					px[i + 2] = (x + y) * 8;
					px[i + 3] = 255;
				}
			}
			const tex = new three.DataTexture(px, w, h);
			const back = tex.read();

			let same = 0;
			for (let i = 0; i < px.length; i++) if (px[i] === back[i]) same++;
			return { len: back.length, want: px.length, same, first: [back[0], back[1], back[2], back[3]] };
		`);
		defer result.free();
		test::@check(result.ok, "the script succeeded: %s", result.error);
		test::@check(result.value.contains(`"len":768`), "16x12x4 is 768 bytes: %s", result.value);
		test::@check(result.value.contains(`"same":768`),
			"every byte should come back as it went in: %s", result.value);
	};
}

<*
 A texture from a file reads back too, which is the half a script cannot fake.

 A generated texture can always be regenerated; a `.png` cannot, and that is the
 case the village had no answer to. `checker.png` is magenta and near-black, so
 the assertion is on what the file actually contains rather than on a length.
*>
fn void a_texture_from_a_file_reads_back_its_own_pixels() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const tex = three.texture("test/fixtures/checker.png");
			const px = tex.read();
			let magenta = 0, dark = 0;
			for (let i = 0; i < px.length; i += 4) {
				if (px[i] > 200 && px[i + 2] > 200 && px[i + 1] < 60) magenta++;
				else if (px[i] < 60 && px[i + 1] < 60 && px[i + 2] < 60) dark++;
			}
			return { len: px.length, magenta, dark, w: tex.width, h: tex.height };
		`);
		defer result.free();
		test::@check(result.ok, "the script succeeded: %s", result.error);
		test::@check(!result.value.contains(`"magenta":0`),
			"the checkerboard's magenta should be in the bytes that came back: %s", result.value);
		test::@check(!result.value.contains(`"dark":0`),
			"and its dark squares: %s", result.value);
	};
}

<*
 Reading a texture leaves it in the layout the descriptor expects, proved by the
 validation layer rather than by a picture.

 **A picture does not catch this**, and that was established by trying it. The
 first version of this check read the texture and then rendered again, asserting
 the checkerboard was still on screen. Deleting the return-leg barrier from
 `Texture.read_pixels` left that check green: this driver samples an image in
 `TRANSFER_SRC_OPTIMAL` and produces the same frame, so the bug is invisible to
 every pixel assertion available. It is still undefined behaviour, and a driver
 that took the spec literally would produce garbage or nothing.

 That is the same situation `render/pass.c3` records about pushing 64 bytes into
 a 60-byte range — "pixel-identical either way on this driver, so no test here
 catches it and only the validation layer does" — and it has the same answer. So this
 arms the sink, does the read, draws, and requires the layer to have said
 nothing.

 Skipped when the Khronos layer is not installed, like the eleven other checks
 that need it, because a machine with no Vulkan SDK must still run the suite —
 and a check that silently passes without executing is `plan.md` §11's
 unexercised regression test.
*>
fn void reading_a_texture_leaves_it_in_the_layout_it_was_found_in() @test
{
	three::Renderer* renderer = device::borrow(W, H, validate: true, with_pass: false);
	defer device::release();

	if (!renderer.gpu.validation) return;

	renderer.pass.init(&renderer.gpu, &renderer.target)!!;
	three::Assets* assets = &renderer.pass.assets;
	three::Scene* scene = renderer.pass.scene;

	int texture = assets.load_texture_file(&renderer.gpu, CHECKER)!!;
	uint material = renderer.pass.create_texture_material(texture)!!;

	three::AssetId plane = assets.primitive(&renderer.gpu, three::plane_shape(2, 2))!!;
	three::NodeId node = scene.add_mesh(plane, 0);
	scene.set_material(node, material);
	renderer.pass.frame_camera();

	// One frame before the read, so anything the layer objects to afterwards is
	// the read's doing and not the setup's.
	image::Image warmup = renderer.capture()!!;
	warmup.free();

	renderer.gpu.begin_capture();

	three::Texture* tex = assets.texture_at(texture);
	char[] pixels = mem::new_array(char, (sz)tex.width * tex.height * 4);
	defer free(pixels);
	tex.read_pixels(&renderer.gpu, pixels)!!;

	image::Image after = renderer.capture()!!;
	defer after.free();

	String errors = renderer.gpu.sink.errors.str_view();
	renderer.gpu.end_capture();

	test::@check(errors.len == 0,
		"reading a texture and drawing with it again produced validation errors, which means the image was left in the wrong layout: %s",
		errors
	);
	test::@check(count_magenta(&after) > 100,
		"and the texture still draws, got %d magenta pixels", count_magenta(&after));
}

<*
 A destination too small is refused with both numbers in the message.

 The one mistake this API's shape makes easy: the caller supplies the buffer, so
 the caller can supply the wrong one. Writing past it would be a heap corruption
 inside the engine's own storage, which is the worst available failure.
*>
fn void a_read_into_too_small_a_buffer_is_refused() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const tex = new three.DataTexture(new Uint8Array(16 * 16 * 4), 16, 16);
			try { tex.read(new Uint8Array(100)); return "accepted"; }
			catch (e) { return e.message; }
		`);
		defer result.free();
		test::@check(result.ok, "the script succeeded: %s", result.error);
		test::@check(result.value.contains("1024") && result.value.contains("100"),
			"the refusal should name what was needed and what was given: %s", result.value);
	};
}

<*
 A disposed texture refuses to be read rather than reading whatever took its
 slot.

 The same rule every other handle in this API follows, and the reason it matters
 here specifically: the slot is reused, so the failure without this check is not
 an error but a *different picture*, which is the kind nobody investigates.
*>
fn void a_disposed_texture_cannot_be_read() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const tex = new three.DataTexture(new Uint8Array(4), 1, 1);
			tex.dispose();
			try { tex.read(); return "accepted"; }
			catch (e) { return e.message; }
		`);
		defer result.free();
		test::@check(result.ok, "the script succeeded: %s", result.error);
		test::@check(result.value.contains("disposed"),
			"a disposed texture should refuse to be read: %s", result.value);
	};
}

// ============================================================================
// Laying a texture across a surface
//
// Nothing scaled uvs, so a surface mapped its texture exactly once and texel
// density was a function of how big the mesh was. `examples/village` covered its
// ground with 484 separate plane meshes on a six-unit grid — one draw call
// between them, and 484 nodes — purely so one 128px grass image would not
// stretch across 132 world units. Every large flat surface in every scene would
// have done the same thing.
// ============================================================================

<*
 A repeat tiles the image, asserted by counting edges in the frame.

 **Not by reading a number back**, which is what a binding that stored the value
 and never pushed it would pass. A two-colour checkerboard on one plane has a
 fixed number of colour changes across the middle row of the rendered image; ask
 for four repeats and that count goes up several-fold. Counting transitions
 rather than pixels is what makes it robust to the plane's size on screen, to
 filtering, and to the light.
*>
fn void a_repeat_tiles_the_image_across_the_surface() @test
{
	uint once;
	uint four_times;

	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;
		three::Scene* scene = renderer.pass.scene;

		int texture = assets.load_texture_file(&renderer.gpu, CHECKER)!!;
		uint material = renderer.pass.create_texture_material(texture)!!;

		three::AssetId plane = assets.primitive(&renderer.gpu, three::plane_shape(2, 2))!!;
		three::NodeId node = scene.add_mesh(plane, 0);
		scene.set_material(node, material);
		renderer.pass.frame_camera();

		image::Image plain = renderer.capture()!!;
		defer plain.free();
		once = row_transitions(&plain);

		renderer.pass.set_material_uv(material, 4, 4, 0, 0)!!;

		image::Image tiled = renderer.capture()!!;
		defer tiled.free();
		four_times = row_transitions(&tiled);
	};

	test::@check(once > 0, "the checkerboard has edges to begin with, got %d transitions", once);
	test::@check(four_times > once * 2,
		"four repeats should multiply the edges across the middle row: %d at repeat 1, %d at repeat 4",
		once, four_times
	);
}

<*
 An offset moves the image without changing how much of it there is.

 The half a repeat check cannot catch: a binding that wrote the offset into the
 scale would change the tiling, and one that dropped the offset entirely would
 change nothing. So this requires the picture to *move* and the edge count to
 stay in the same neighbourhood.
*>
fn void an_offset_slides_the_image_without_rescaling_it() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;
		three::Scene* scene = renderer.pass.scene;

		int texture = assets.load_texture_file(&renderer.gpu, CHECKER)!!;
		uint material = renderer.pass.create_texture_material(texture)!!;

		three::AssetId plane = assets.primitive(&renderer.gpu, three::plane_shape(2, 2))!!;
		three::NodeId node = scene.add_mesh(plane, 0);
		scene.set_material(node, material);
		renderer.pass.frame_camera();

		image::Image before = renderer.capture()!!;
		defer before.free();
		uint edges_before = row_transitions(&before);

		// A third of a tile rather than a half. Half is the one shift a
		// symmetric checkerboard can absorb — every square lands where an
		// identically coloured one was, and the frame comes back byte-identical
		// while the binding is working perfectly. That is what the first version
		// of this check asserted, and it failed for the fixture's reason rather
		// than the code's.
		renderer.pass.set_material_uv(material, 1, 1, 0.333, 0)!!;

		image::Image after = renderer.capture()!!;
		defer after.free();
		uint edges_after = row_transitions(&after);

		// The whole frame rather than one pixel: "the image slid" is a claim
		// about the picture, and any single sample can happen to land on the same
		// colour after a shift.
		uint moved = pixels_that_differ(&before, &after);

		test::@check(moved > 500,
			"a third of a tile of offset should move the picture, and only %d pixels changed", moved);
		test::@check(edges_after > edges_before / 2 && edges_after < edges_before * 2,
			"and should not have rescaled it: %d edges became %d", edges_before, edges_after
		);
	};
}

<*
 A material with no transform is unchanged, which is what makes the zero-means-
 unset rule safe.

 `Material.uv_transform` is a struct field, so C3 zero-fills it wherever an
 initializer omits it — and a repeat of zero maps an entire surface onto one
 texel. Every material built before this feature existed is in that state. This
 is the check that says they still draw the way they always did.
*>
fn void a_material_that_was_never_given_a_transform_is_untouched() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const tex = three.texture("test/fixtures/checker.png");
			const m = new three.MeshLambertMaterial({ map: tex });
			return { repeat: m.repeat, offset: m.offset };
		`);
		defer result.free();
		test::@check(result.ok, "the script succeeded: %s", result.error);
		test::@check(result.value.contains(`"repeat":[1,1]`),
			"an untouched material repeats once, not zero times: %s", result.value);
		test::@check(result.value.contains(`"offset":[0,0]`),
			"and starts at the corner: %s", result.value);
	};
}

<*
 A repeat of zero is refused rather than collapsing the surface.

 It is never what anyone means, and it is exactly what an unset field looks
 like — so accepting it would make the two indistinguishable at the one place
 where telling them apart matters.
*>
fn void a_repeat_of_zero_is_refused() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const m = new three.MeshLambertMaterial({});
			try { m.repeat = [0, 1]; return "accepted"; }
			catch (e) { return e.message; }
		`);
		defer result.free();
		test::@check(result.ok, "the script succeeded: %s", result.error);
		test::@check(result.value.contains("cannot be zero"),
			"a zero repeat should be refused and say why: %s", result.value);
	};
}

// ============================================================================
// The mip chain
//
// Before this there was one level and `maxLod` was zero, so every sample came
// from the full-resolution image however few pixels the surface covered. That
// is invisible in a screenshot of a scene viewed head-on, which is how it
// lasted: the symptom is a floor that shimmers as the camera moves, and a still
// frame has no motion in it to show.
// ============================================================================

<*
 An image of any size and any colour, uploaded, for the checks that care about
 the extents rather than the picture.

 A generated image rather than a fixture because the interesting sizes here are
 the awkward ones — a long thin rectangle, a single pixel — and checking in a
 PNG for each would put the arithmetic this tests in a file nobody reads.
*>
fn int upload_solid(
	three::Renderer* renderer,
	uint width,
	uint height,
	char r,
	char g,
	char b,
	three::ColorSpace space = three::ColorSpace.SRGB,
	bool mips = true
)
{
	char[] pixels = mem::new_array(char, (usz)width * height * 4);
	defer free(pixels);
	for (usz i = 0; i < pixels.len; i += 4)
	{
		pixels[i] = r;
		pixels[i + 1] = g;
		pixels[i + 2] = b;
		pixels[i + 3] = 255;
	}

	image::Image made = {
		.width = width,
		.height = height,
		.bit_depth = 8,
		.format = image::PixelFormat.RGBA,
		// No allocator, as `solid_texture` in `three_tests::unload` does: with
		// none, `Image.free` frees nothing, which is what makes it safe to hand
		// over storage this function owns and frees itself.
		.pixels = pixels,
	};
	return renderer.pass.assets.claim_texture(&renderer.gpu, made, space, mips)!!;
}

<*
 A texture arrives with a full chain, counted from its longest side.

 Asserted on the level count rather than on a rendered frame, because there is no
 frame that distinguishes four levels from three: the sampler picks a level from
 the derivative and a test would have to place the camera at the exact distance
 where the missing one would have been chosen. The count is the thing the
 sampler's `maxLod` was built from, so it is the thing worth pinning.

 8x8 is four levels and 32x32 is six — `1 + floor(log2(side))`, which is Vulkan's
 own rule and not this file's.

 The chain is asserted unconditionally and not behind `can_generate_mips`,
 because the two features it needs are **required** of `R8G8B8A8_SRGB` and
 `R8G8B8A8_UNORM` in optimal tiling: blit source, blit destination and linear
 filtering are all in the mandatory format table. The runtime check exists for
 the compressed formats KTX2 brings, where it is a real question and the answer
 is no — a BC7 image carries its own levels and is never blitted, which is why
 `levels_for` short-circuits for a block family before it asks.
*>
fn void a_texture_uploads_a_full_mip_chain() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;

		test::@check(renderer.gpu.can_generate_mips(three::rgba8(three::ColorSpace.SRGB).vk()),
			"this device reports it cannot blit RGBA8, which the Vulkan mandatory format table requires");

		int checker = assets.load_texture_file(&renderer.gpu, CHECKER)!!;
		int green = assets.load_texture_file(&renderer.gpu, GREEN)!!;

		test::@check(assets.texture_at(checker).levels == 4,
			"the 8x8 checkerboard uploaded with %d levels, not 4", assets.texture_at(checker).levels);
		test::@check(assets.texture_at(green).levels == 6,
			"the 32x32 JPEG uploaded with %d levels, not 6", assets.texture_at(green).levels);
	};
}

<*
 A rectangle counts levels from its longest side, and a single pixel has one.

 The half a square texture cannot catch. Halving both sides together stops when
 the *short* one reaches 1, so a 16x2 would get two levels instead of five and
 the last three would be a 4x1, a 2x1 and a 1x1 that never existed — an image
 whose bottom levels are undefined rather than blurred. Every UI atlas and every
 strip texture is this shape.
*>
fn void a_rectangle_counts_levels_from_its_longest_side() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;

		int strip = upload_solid(renderer, 16, 2, 200, 30, 30);
		test::@check(assets.texture_at(strip).levels == 5,
			"a 16x2 uploaded with %d levels, not the 5 its long side asks for", assets.texture_at(strip).levels);

		int dot = upload_solid(renderer, 1, 1, 255, 255, 255);
		test::@check(assets.texture_at(dot).levels == 1,
			"a 1x1 uploaded with %d levels, and there is nothing below it to make", assets.texture_at(dot).levels);
	};
}

<*
 A caller that declines the chain gets one level, and it is a different image.

 Both halves matter. `mips: false` is for pixels meant to be indexed exactly
 rather than sampled at a distance — a palette, a ramp, a noise field — where a
 blurred level approximates nothing. And a chain declined has to be part of what
 makes two uploads the same upload: sharing a slot between a caller who wanted
 one and a caller who did not would hand the second whatever the first asked for,
 silently, with the picture right either way.
*>
fn void declining_the_chain_uploads_one_level_and_a_slot_of_its_own() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;

		int sampled = upload_solid(renderer, 8, 8, 60, 120, 180);
		int indexed = upload_solid(renderer, 8, 8, 60, 120, 180, mips: false);

		test::@check(assets.texture_at(sampled).levels == 4,
			"the sampled copy has %d levels", assets.texture_at(sampled).levels);
		test::@check(assets.texture_at(indexed).levels == 1,
			"the indexed copy has %d levels, and asked for one", assets.texture_at(indexed).levels);
		test::@check(sampled != indexed,
			"the same bytes with and without a chain shared slot %d, so one of them has the other's image", sampled);
	};
}

<*
 The reported texture budget counts the chain.

 An 8x8 with four levels is 256 + 64 + 16 + 4 bytes of RGBA — not the 256 the top
 level costs. `stats().textureBytes` exists to be the number an agent watches
 while loading a level, and one that was a third short of the truth would be
 worse than none: the failure it is meant to predict is an out-of-memory, and it
 would predict it late.

 The exact total rather than a ratio, because the closed form is only right for a
 square power of two and this file is where that would be discovered.
*>
fn void the_texture_budget_counts_the_whole_chain() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;

		assets.load_texture_file(&renderer.gpu, CHECKER)!!;
		usz counted = assets.texture_bytes();
		usz expected = 256 + 64 + 16 + 4;

		test::@check(counted == expected,
			"an 8x8 with four levels is %d bytes of image and was reported as %d", expected, counted);
	};
}

// ============================================================================
// Colourspace
//
// The gap this closes: every texture uploaded as `R8G8B8A8_SRGB`, so a normal
// or roughness map — whose channels are numbers rather than colours — came back
// gamma-decoded and there was no verb that could ask for anything else.
// ============================================================================

<*
 The same bytes in two colourspaces are two images.

 **The dedup table keys on it**, which is the whole of what makes the feature
 safe. The hash is over the decoded RGBA and knows nothing about format, so
 without this a file used as a colour map in one material and as a height map in
 another would share a slot — and whichever call came second would get the
 other's format, with the picture right and only the decode wrong. That is a bug
 whose symptom is "this material looks a bit off", on a line that is correct.

 The second linear load asserts the other direction: sharing still happens when
 the request really is the same, so this is a narrower key rather than a broken
 one.
*>
fn void the_colourspace_is_part_of_a_textures_identity() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;

		int picture = assets.load_texture_file(&renderer.gpu, CHECKER)!!;
		int numbers = assets.load_texture_file(&renderer.gpu, CHECKER, three::ColorSpace.LINEAR)!!;

		test::@check(picture != numbers,
			"the same file in two colourspaces shared slot %d, so one of them is being decoded wrong", picture);
		test::@check(assets.texture_count() == 2,
			"%d textures resident for two colourspaces of one file", assets.texture_count());
		test::@check(assets.texture_at(picture).format.space == three::ColorSpace.SRGB,
			"the default load is not sRGB, so every texture that predates this argument changed meaning");
		test::@check(assets.texture_at(numbers).format.space == three::ColorSpace.LINEAR,
			"the linear load did not get a linear format");

		int again = assets.load_texture_file(&renderer.gpu, CHECKER, three::ColorSpace.LINEAR)!!;
		test::@check(again == numbers,
			"two identical linear loads made slots %d and %d — the key is now too narrow", numbers, again);
		test::@check(assets.texture_count() == 2, "%d textures resident", assets.texture_count());
	};
}

<*
 **The headline.** A linear texture is not gamma-decoded on the way in, asserted
 on the pixels.

 Not on the format field, which is what a binding that stored the enum and passed
 `FORMAT_R8G8B8A8_SRGB` to `vkCreateImage` anyway would pass. Mid grey is the
 fixture that cannot be faked: 128 through an sRGB view is 0.216 linear and
 through a UNORM one it is 0.502, so the same bytes on the same plane under the
 same light have to come back visibly brighter. Nothing else in the frame moves —
 it is one material with its map re-pointed, so the light, the camera and the
 geometry are the same objects and not merely the same values.

 A normal map is this arithmetic applied to a direction: the stored 0.5 that
 means "no tilt" arriving as 0.21 is why one loaded sRGB flattens a surface, and
 it is the same 128 as here.
*>
fn void a_linear_texture_is_not_gamma_decoded_on_the_way_in() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;
		three::Scene* scene = renderer.pass.scene;

		int as_picture = upload_solid(renderer, 4, 4, 128, 128, 128);
		int as_numbers = upload_solid(renderer, 4, 4, 128, 128, 128, three::ColorSpace.LINEAR);

		uint material = renderer.pass.create_texture_material(as_picture)!!;
		three::AssetId plane = assets.primitive(&renderer.gpu, three::plane_shape(2, 2))!!;
		three::NodeId node = scene.add_mesh(plane, 0);
		scene.set_material(node, material);
		renderer.pass.frame_camera();

		image::Image decoded = renderer.capture()!!;
		defer decoded.free();
		char[3] darker = centre_of(&decoded);

		renderer.pass.set_material_map(&renderer.gpu, material, as_numbers)!!;

		image::Image stored = renderer.capture()!!;
		defer stored.free();
		char[3] brighter = centre_of(&stored);

		test::@check(darker[0] > 5,
			"the sRGB grey came back at %d, which is not a lit surface — this test is measuring nothing", darker[0]);
		test::@check((int)brighter[0] > (int)darker[0] + 20,
			"the same grey came back at %d as sRGB and %d as linear; a linear texture that is still being "
			"gamma-decoded gives the same number twice",
			darker[0], brighter[0]
		);
	};
}

// ============================================================================
// What a script can ask for
// ============================================================================

<*
 A script names a colourspace and gets one, and the handle reports what happened.

 `levels` and `generateMipmaps` are read back off the *upload* rather than echoed
 from the request, which is what makes them worth having: a device that cannot
 filter the format gives one level whatever was asked for, and a handle that
 repeated the argument would say a chain was built on a machine where none was.
*>
fn void a_script_can_ask_for_a_linear_texture() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const picture = three.texture("test/fixtures/checker.png");
			const numbers = three.texture("test/fixtures/checker.png",
				{ colorSpace: three.LinearSRGBColorSpace });
			return [
				picture.colorSpace,
				numbers.colorSpace,
				picture.levels,
				picture.generateMipmaps,
				three.stats().textures,
			];
		`);
		defer result.free();

		test::@check(result.ok, "the script succeeded: %s", result.error);
		test::@check(result.value == `["srgb","srgb-linear",4,true,2]`,
			"an sRGB and a linear load of one 8x8 file, four levels, two textures; got %s", result.value);
	};
}

<*
 `NoColorSpace` is Three.js's other spelling of linear and is accepted as one.

 It is a separate name there because Three.js also carries float textures, where
 the two differ. Here they are one format, and refusing the spelling a script
 happened to remember would be refusing the right thing for a reason its author
 cannot see — asserted on the slot, so this is the same image and not a third.
*>
fn void the_two_spellings_of_linear_are_one_texture() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			three.texture("test/fixtures/checker.png", { colorSpace: three.LinearSRGBColorSpace });
			three.texture("test/fixtures/checker.png", { colorSpace: three.NoColorSpace });
			return three.stats().textures;
		`);
		defer result.free();

		test::@check(result.ok, "the script succeeded: %s", result.error);
		test::@check(result.value == "1",
			"the two spellings of linear made %s textures, so one of them is not linear", result.value);
	};
}

<*
 An option this does not have is refused rather than ignored.

 The opposite of what Three.js does, and deliberate: Three.js's Texture has two
 dozen settable fields and this has two. A script that writes
 `{ magFilter: THREE.NearestFilter }` and is quietly given linear filtering has
 no way at all to find that out — the symptom is a blurry sprite, which reads as
 the wrong asset having been exported rather than as an unsupported option.

 The colourspace refusal is the same argument one level down: a misspelt space
 that fell back to sRGB would be a normal map silently gamma-decoded, which is
 the exact defect this feature exists to remove.
*>
fn void an_option_this_does_not_have_is_refused() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const said = [];
			const refuse = (f) => { try { f(); said.push("accepted"); } catch (e) { said.push(e.message); } };
			refuse(() => three.texture("test/fixtures/checker.png", { magFilter: 1 }));
			refuse(() => three.texture("test/fixtures/checker.png", { colorSpace: "linear" }));
			refuse(() => three.texture("test/fixtures/checker.png", { generateMipmaps: "yes" }));
			return said.join(" | ");
		`);
		defer result.free();

		test::@check(result.ok, "the script succeeded: %s", result.error);
		test::@check(result.value.contains("no option called 'magFilter'"),
			"an unsupported option should be named: %s", result.value);
		test::@check(result.value.contains("is not one this reads"),
			"a colourspace that is not one of the three should be refused: %s", result.value);
		test::@check(result.value.contains("generateMipmaps wants true or false"),
			"a non-boolean generateMipmaps should be refused: %s", result.value);
		test::@check(!result.value.contains("accepted"),
			"one of the three was accepted: %s", result.value);
	};
}

<*
 A DataTexture takes the same options, and declining the chain is what it is for.

 Pixels a script generated are as often a table as a picture — a palette, a ramp,
 a lookup a shader indexes exactly — and for a table both options point the same
 way: linear, because the channels are numbers, and no chain, because a blurred
 level of a lookup is not a cheaper version of it.
*>
fn void a_data_texture_takes_the_same_options() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const bytes = new Uint8Array(4 * 4 * 4).fill(128);
			const lut = new three.DataTexture(bytes, 4, 4,
				{ colorSpace: three.LinearSRGBColorSpace, generateMipmaps: false });
			const picture = new three.DataTexture(bytes, 4, 4);
			return [lut.colorSpace, lut.levels, lut.generateMipmaps, picture.levels, three.stats().textures];
		`);
		defer result.free();

		test::@check(result.ok, "the script succeeded: %s", result.error);
		test::@check(result.value == `["srgb-linear",1,false,3,2]`,
			"a linear 4x4 table with no chain and an sRGB 4x4 picture with one; got %s", result.value);
	};
}

// ============================================================================
// Normal maps
//
// What the two gaps above were in the way of. There are no tangents on any mesh
// here and nowhere to put them, so the frame is rebuilt per pixel from
// derivatives — `mapped_normal` in `shaders/material.shady` — and what has to be
// proved is that the whole path works, not that the function compiles.
// ============================================================================

<*
 **The headline for the colourspace half.** A normal map tilts the lighting, and
 a flat one does not.

 Three things are under test at once and no weaker check separates them: that a
 material can declare a sampler and be given a linear texture for it, that
 `mapped_normal` builds a usable frame from derivatives on a mesh with no
 tangents, and that the decode is right way round.

 The two maps are the same size, the same material and the same geometry — only
 the texels differ. `128,128,255` is "no tilt", so the flat map has to render as
 plain `lambert` and the tilted one has to render as something else. Asserting
 the flat map matches the *default* shading is what rules out the frame being
 built out of nothing: a `mapped_normal` that returned a constant would also make
 the two maps differ, and would fail here.
*>
fn void a_normal_map_tilts_the_lighting_and_a_flat_one_does_not() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		three::RunResult built = run.run(`
			// 2x2, linear, no chain: a normal map read exactly. The left column
			// leans hard one way and the right column the other, so the two
			// halves of the plane cannot light the same however the frame comes
			// out — as long as there is a frame at all.
			const tilted = new three.DataTexture(new Uint8Array([
				 20, 128, 255, 255,   235, 128, 255, 255,
				 20, 128, 255, 255,   235, 128, 255, 255,
			]), 2, 2, { colorSpace: three.LinearSRGBColorSpace, generateMipmaps: false });
			const flat = new three.DataTexture(new Uint8Array([
				128, 128, 255, 255,   128, 128, 255, 255,
				128, 128, 255, 255,   128, 128, 255, 255,
			]), 2, 2, { colorSpace: three.LinearSRGBColorSpace, generateMipmaps: false });

			globalThis.scene = new three.Scene();
			globalThis.bumped = new three.ShaderMaterial({
				textures: { surface_normal: flat },
				fragment: 'fn float3 shade(Surface s) {'
					+ '  float3 n = mapped_normal(s, s.textures.surface_normal.Sample(s.uv).rgb);'
					+ '  return float3(1.0, 1.0, 1.0) * lambert(s, n);'
					+ '}',
			});
			globalThis.plain = new three.ShaderMaterial({
				fragment: 'fn float3 shade(Surface s) { return float3(1.0, 1.0, 1.0) * lambert(s, s.normal); }',
			});
			globalThis.tilted = tilted;

			const quad = new three.Mesh(new three.PlaneGeometry(2, 2), globalThis.bumped);
			globalThis.scene.add(quad);
			three.camera.lookAt(0, 0, 0);
			three.camera.orbit(0.6, 0.4, 3);
			three.render(globalThis.scene);
			return "ok";
		`);
		defer built.free();
		test::@check(built.ok, "the material compiled and drew: %s", built.error);

		image::Image with_flat = run.renderer.capture()!!;
		defer with_flat.free();

		three::RunResult plain = run.run(`
			globalThis.scene.children[0].material = globalThis.plain;
			three.render(globalThis.scene);
			return "ok";
		`);
		defer plain.free();
		test::@check(plain.ok, "the plain material drew: %s", plain.error);

		image::Image without_map = run.renderer.capture()!!;
		defer without_map.free();

		three::RunResult bumped = run.run(`
			globalThis.scene.children[0].material = globalThis.bumped;
			globalThis.bumped.textures.surface_normal = globalThis.tilted;
			three.render(globalThis.scene);
			return "ok";
		`);
		defer bumped.free();
		test::@check(bumped.ok, "the tilted map drew: %s", bumped.error);

		image::Image with_tilt = run.renderer.capture()!!;
		defer with_tilt.free();

		uint flat_vs_none = pixels_that_differ(&with_flat, &without_map);
		uint tilt_vs_flat = pixels_that_differ(&with_tilt, &with_flat);

		test::@check(flat_vs_none < 100,
			"a flat normal map should light exactly like no normal map, and %d pixels differ — so the frame is "
			"not being built from the surface", flat_vs_none
		);
		test::@check(tilt_vs_flat > 500,
			"only %d pixels changed when the map was tilted, so the normal map is reaching nothing", tilt_vs_flat);
	};
}

<*
 Building a mip chain leaves no level in a layout the next thing does not expect.

 **The barriers are the whole of the mip work and no picture asserts them.** A
 level is a subresource with a layout of its own, so generating a chain moves
 each level from `TRANSFER_DST` to `TRANSFER_SRC` to be read, and every one of
 them to `SHADER_READ_ONLY` at the end. Miss the last transition on a single
 level and the image still samples correctly on this driver — the only mechanism
 core validation has for a missing barrier is noticing an image in the wrong
 layout, which is `plan.md` §13's finding, and it is also the only mechanism
 *this* has.

 So the capture is armed before the upload rather than after it, which is what
 distinguishes this from `reading_a_texture_leaves_it_in_the_layout_it_was_found_in`
 next door: that one arms the sink after a texture is already resident, so the
 chain is built outside its window and nothing it does could report a mistake in
 one.

 The rectangle is here for the extents rather than the layouts. A 16x2 chain
 reaches a level whose short side has floored at 1 while the long one is still
 halving, and a blit given a zero extent is not a small blit — it is
 `VUID-vkCmdBlitImage-dstOffset-00248` and nothing drawn.
*>
fn void building_a_mip_chain_leaves_no_level_in_the_wrong_layout() @test
{
	three::Renderer* renderer = device::borrow(W, H, validate: true, with_pass: false);
	defer device::release();

	if (!renderer.gpu.validation)
	{
		io::printn("  (skipped: no validation layer in this build or on this machine)");
		return;
	}

	renderer.pass.init(&renderer.gpu, &renderer.target)!!;
	three::Assets* assets = &renderer.pass.assets;
	three::Scene* scene = renderer.pass.scene;

	// Armed before anything is uploaded, so the chain is built inside the window.
	renderer.gpu.begin_capture();

	int checker = assets.load_texture_file(&renderer.gpu, CHECKER)!!;
	upload_solid(renderer, 16, 2, 40, 200, 40);
	upload_solid(renderer, 8, 8, 40, 40, 200, three::ColorSpace.LINEAR);

	uint material = renderer.pass.create_texture_material(checker)!!;
	three::AssetId plane = assets.primitive(&renderer.gpu, three::plane_shape(2, 2))!!;
	three::NodeId node = scene.add_mesh(plane, 0);
	scene.set_material(node, material);
	renderer.pass.frame_camera();

	image::Image shot = renderer.capture()!!;
	defer shot.free();

	String errors = renderer.gpu.sink.errors.str_view();
	renderer.gpu.end_capture();

	test::@check(errors.len == 0,
		"uploading textures with mip chains and drawing with one produced validation errors: %s", errors);
	test::@check(count_magenta(&shot) > 100,
		"and the mipped checkerboard still draws, got %d magenta pixels", count_magenta(&shot));
}

// ============================================================================
// asset.imageAt — a .glb's own pictures, as handles
// ============================================================================

<*
 A file's images are readable without a mesh having been placed.

 The gap this closes: a `.glb`'s picture reached the device as an `int` on a
 `GpuMesh` and stopped there, so `texture.read()` — the verb that exists so an
 agent can look at what it drew — had nothing to be called on for anything that
 came out of a file.

 `textured.glb` holds two glTF images whose bytes are identical, which makes
 this two assertions in one: `asset.images` counts what the *file* says, and the
 two of them still land in one slot, because the content hash does not care that
 they were numbered separately.
*>
fn void a_files_images_are_readable_before_anything_draws_them() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const kit = three.load("test/fixtures/textured.glb");
			const before = three.stats().textures;
			const a = kit.imageAt(0);
			const b = kit.imageAt(1);
			const px = a.read();
			let magenta = 0, dark = 0;
			for (let i = 0; i < px.length; i += 4) {
				if (px[i] > 200 && px[i + 2] > 200 && px[i + 1] < 60) magenta++;
				else if (px[i] < 60 && px[i + 1] < 60 && px[i + 2] < 60) dark++;
			}
			return {
				images: kit.images, before, after: three.stats().textures,
				w: a.width, h: a.height, path: a.path, magenta, dark,
				same: b.width === a.width && b.height === a.height,
			};
		`);
		defer result.free();
		test::@check(result.ok, "the script succeeded: %s", result.error);
		test::@check(result.value.contains(`"images":2`),
			"the file states two images and asset.images says so: %s", result.value);
		test::@check(result.value.contains(`"before":0`),
			"nothing was on the device before the ask: %s", result.value);
		test::@check(result.value.contains(`"after":1`),
			"two images holding one picture is one upload: %s", result.value);
		test::@check(!result.value.contains(`"magenta":0`),
			"the checkerboard's magenta came back: %s", result.value);
		test::@check(!result.value.contains(`"dark":0`),
			"and its dark squares: %s", result.value);
		test::@check(result.value.contains(`"path":null`),
			"an image inside a file has no path anyone could type: %s", result.value);
	};
}

<*
 The handle names the slot the mesh is drawing with, not a second copy of it.

 This is what makes `read()` on one of these worth anything: if `imageAt` had
 decoded its own copy, it would report the picture the *file* holds while the
 frame could be showing something else entirely — and the two would agree in
 every test that did not deliberately break the importer.

 So the mesh is placed first, and the assertion is that asking afterwards adds no
 texture. One upload, two handles, one of which a script may dispose.
*>
fn void the_handle_is_the_slot_the_mesh_draws_with() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const kit = three.load("test/fixtures/textured.glb");
			const scene = new three.Scene();
			scene.add(new three.Mesh(kit.mesh("quad_left")));
			const drawn = three.stats().textures;

			const tex = kit.imageAt(0);
			const asked = three.stats().textures;
			tex.dispose();
			return { drawn, asked, after: three.stats().textures };
		`);
		defer result.free();
		test::@check(result.ok, "the script succeeded: %s", result.error);
		test::@check(result.value.contains(`"drawn":1`),
			"placing the mesh uploaded the picture: %s", result.value);
		test::@check(result.value.contains(`"asked":1`),
			"and asking for it again is a retain, not an upload: %s", result.value);
		test::@check(result.value.contains(`"after":1`),
			"disposing the handle leaves the mesh's own reference: %s", result.value);
	};
}

<*
 The colourspace is asked for rather than guessed, and asking for both costs two.

 The same rule every other image in this API follows — `claim_texture`'s header
 has why a picture and a table are two different images even when the bytes
 match — stated here because `imageAt` is the one door where a caller might
 expect the importer's answer to be handed back regardless of what they asked
 for.
*>
fn void an_image_asked_for_twice_over_is_two_images() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const kit = three.load("test/fixtures/textured.glb");
			const srgb = kit.imageAt(0);
			const linear = kit.imageAt(0, { colorSpace: three.LinearSRGBColorSpace });
			return {
				textures: three.stats().textures,
				a: srgb.colorSpace, b: linear.colorSpace,
			};
		`);
		defer result.free();
		test::@check(result.ok, "the script succeeded: %s", result.error);
		test::@check(result.value.contains(`"textures":2`),
			"one picture in two spaces is two images: %s", result.value);
		test::@check(result.value.contains(`"a":"srgb"`) && result.value.contains(`"b":"srgb-linear"`),
			"and each handle reports the space it asked for: %s", result.value);
	};
}

<*
 An index outside the file is a sentence naming the count.

 `null` would have been the other answer and it is the worse one: it is already
 what an undecodable image gives, so the two failures — "there is no image 9"
 and "image 9 is a format nothing here reads" — would be indistinguishable from
 a script.
*>
fn void an_index_past_the_end_says_how_many_there_are() @test
{
	@with_js_gpu(; three::JsRuntime* run)
	{
		three::RunResult result = run.run(`
			const kit = three.load("test/fixtures/textured.glb");
			let caught = "";
			try { kit.imageAt(9); } catch (e) { caught = e.constructor.name + ": " + e.message; }
			let typed = "";
			try { kit.imageAt("0"); } catch (e) { typed = e.constructor.name; }
			return { caught, typed };
		`);
		defer result.free();
		test::@check(result.ok, "the script succeeded: %s", result.error);
		test::@check(result.value.contains("RangeError") && result.value.contains("0..1"),
			"the message names the range: %s", result.value);
		test::@check(result.value.contains(`"typed":"TypeError"`),
			"a string index is a TypeError rather than a silent coercion: %s", result.value);
	};
}

<*
 A block format's level is measured in whole blocks, not in texels.

 The arithmetic `width * height * 4` was right for as long as RGBA8 was the only
 thing a texture could be, and it is wrong for every BC family in a way that gets
 quieter as the level gets smaller: a 2x2 level of a BC7 image is one entire 4x4
 block and costs 16 bytes, not 4. Under-counting there does not fail loudly — it
 hands a copy a short source and reads whatever follows it.

 12x6 is `oblong_bc7.ktx2`'s shape, chosen so three of its four levels round up.
 No device is needed: this is arithmetic about a format, and asserting it here
 rather than through an upload is what makes a failure name the sum rather than
 the frame it corrupted.
*>
fn void a_block_level_is_measured_in_whole_blocks() @test
{
	three::TextureFormat bc7 = { three::TextureFamily.BC7, three::ColorSpace.SRGB };
	three::TextureFormat rgba = three::rgba8(three::ColorSpace.SRGB);

	test::@check(!rgba.is_block(), "RGBA8 reported itself as block compressed");
	test::@check(bc7.is_block(), "BC7 did not report itself as block compressed");

	// RGBA8 keeps answering exactly what every caller before this assumed.
	test::@check(rgba.image_size(8, 8) == 256, "8x8 RGBA8 is %d bytes, not 256", (int)rgba.image_size(8, 8));
	test::@check(rgba.image_size(1, 1) == 4, "1x1 RGBA8 is %d bytes, not 4", (int)rgba.image_size(1, 1));

	// The four levels of the 12x6 fixture: 3x2, 2x1, 1x1 and 1x1 blocks.
	test::@check(bc7.image_size(12, 6) == 96, "12x6 BC7 is %d bytes, not 96", (int)bc7.image_size(12, 6));
	test::@check(bc7.image_size(6, 3) == 32, "6x3 BC7 is %d bytes, not 32", (int)bc7.image_size(6, 3));
	test::@check(bc7.image_size(3, 1) == 16, "3x1 BC7 is %d bytes, not 16", (int)bc7.image_size(3, 1));
	test::@check(bc7.image_size(1, 1) == 16, "1x1 BC7 is %d bytes, not one whole block", (int)bc7.image_size(1, 1));

	// The level that would be 4 bytes if texels were counted instead of blocks.
	test::@check(bc7.image_size(2, 2) == 16, "2x2 BC7 is %d bytes, not one whole block", (int)bc7.image_size(2, 2));

	// BC1 is the half-rate family and the only one that is not 16 bytes a block.
	three::TextureFormat bc1 = { three::TextureFamily.BC1, three::ColorSpace.SRGB };
	test::@check(bc1.image_size(4, 4) == 8, "4x4 BC1 is %d bytes, not 8", (int)bc1.image_size(4, 4));
}

<*
 The space picks between two forms of a family, and BC5 has only one.

 A two-channel format has no sRGB encoding at all, so `LINEAR` and `SRGB` have to
 resolve to the same thing there. Answering an sRGB BC5 would be answering with a
 format that does not exist, and the failure would arrive as a device error at
 image creation rather than as anything about a normal map.
*>
fn void a_format_resolves_from_family_and_space() @test
{
	test::@check(three::rgba8(three::ColorSpace.SRGB).vk() == FORMAT_R8G8B8A8_SRGB,
		"RGBA8 sRGB did not resolve to the format every existing texture uploads as");
	test::@check(three::rgba8(three::ColorSpace.LINEAR).vk() == FORMAT_R8G8B8A8_UNORM,
		"RGBA8 linear did not resolve to UNORM");

	three::TextureFormat bc7_srgb = { three::TextureFamily.BC7, three::ColorSpace.SRGB };
	three::TextureFormat bc7_lin = { three::TextureFamily.BC7, three::ColorSpace.LINEAR };
	test::@check(bc7_srgb.vk() == FORMAT_BC7_SRGB_BLOCK, "BC7 sRGB did not resolve to the sRGB block format");
	test::@check(bc7_lin.vk() == FORMAT_BC7_UNORM_BLOCK, "BC7 linear did not resolve to the UNORM block format");
	test::@check(!bc7_srgb.equals(bc7_lin), "two colourspaces of BC7 compared equal, so they would share a slot");

	three::TextureFormat bc5_srgb = { three::TextureFamily.BC5, three::ColorSpace.SRGB };
	three::TextureFormat bc5_lin = { three::TextureFamily.BC5, three::ColorSpace.LINEAR };
	test::@check(bc5_srgb.vk() == FORMAT_BC5_UNORM_BLOCK && bc5_lin.vk() == FORMAT_BC5_UNORM_BLOCK,
		"BC5 obeyed the colourspace, and there is no sRGB BC5 to obey it with");
}

<*
 A BC7 file's own levels reach the device as blocks.

 The upload path `create_texture` cannot take: `oblong_bc7.ktx2` is 12x6 with
 four levels of 96, 32, 16 and 16 bytes, and every one of those numbers is a
 block count rather than a texel count. Read straight out of the container so
 that what is asserted is the file's bytes and not a re-encode this test did.

 The extents are the load-bearing half. 12x6 is neither square nor a power of
 two, so a width and a height swapped anywhere between the level index and the
 copy region survives every other fixture in this file and fails here.
*>
fn void a_block_compressed_file_uploads_its_own_levels() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		char[] encoded = (char[])file::load_temp(OBLONG_BC7)!!;
		container::Texture ktx = container::read(tmem, encoded)!!;
		defer ktx.free();

		test::@check(ktx.vk_format == 146, "the fixture is not BC7_SRGB but format %d", ktx.vk_format);
		test::@check(ktx.level_count() == 4, "the fixture has %d levels, not 4", ktx.level_count());

		char[][] levels = mem::new_array(char[], ktx.level_count());
		defer free(levels);
		for (uint i = 0; i < ktx.level_count(); i++) levels[i] = ktx.image(i, 0, 0)!!;

		three::TextureFormat bc7 = { three::TextureFamily.BC7, three::ColorSpace.SRGB };
		three::Texture uploaded = renderer.gpu.create_texture_levels(levels, 12, 6, bc7)!!;
		defer uploaded.free(&renderer.gpu);

		test::@check(uploaded.width == 12 && uploaded.height == 6,
			"uploaded as %dx%d, not 12x6", uploaded.width, uploaded.height);
		test::@check(uploaded.levels == 4, "uploaded %d levels, not the file's 4", uploaded.levels);
		test::@check(uploaded.format.equals(bc7), "the texture did not keep the format it was uploaded as");
		test::@check(uploaded.image != null && uploaded.view != null && uploaded.sampler != null,
			"a level array produced an incomplete texture");

		// What the file actually costs on the device, which is what §23 is for:
		// 160 bytes of blocks against the 376 the same picture costs as RGBA8.
		sz resident = 0;
		for (uint i = 0; i < uploaded.levels; i++)
		{
			resident += bc7.image_size(three::level_extent(12, i), three::level_extent(6, i));
		}
		test::@check(resident == 160, "the four levels are %d bytes, not 160", (int)resident);
	};
}

<*
 A level handed over short is refused rather than copied.

 The failure it stands for is silent: `vkCmdCopyBufferToImage` given a region
 larger than the buffer behind it reads past the end, and the validation layer
 catches it only when it happens to be running. Checked before the image exists,
 so a malformed file costs no device object either.
*>
fn void a_short_level_is_refused() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::TextureFormat bc7 = { three::TextureFamily.BC7, three::ColorSpace.SRGB };

		// 8x8 BC7 is four blocks, 64 bytes. Hand over 48 and say so.
		char[] short_level = mem::new_array(char, 48);
		defer free(short_level);
		char[][] one = { short_level };

		three::Texture? refused = renderer.gpu.create_texture_levels(one, 8, 8, bc7);
		test::@check(@catch(refused) == three::TEXTURE_LEVEL_WRONG_SIZE,
			"a 48-byte level for a 64-byte 8x8 BC7 image was not refused");

		// More levels than the extents can have is the other malformed file.
		// A 4x4 image has exactly three (4, 2, 1), so four is one too many.
		char[] block = mem::new_array(char, 16);
		defer free(block);
		char[][] too_many = { block, block, block, block };
		three::Texture? overrun = renderer.gpu.create_texture_levels(too_many, 4, 4, bc7);
		test::@check(@catch(overrun) == three::TEXTURE_TOO_MANY_LEVELS,
			"four levels for a 4x4 image, which can have three, was not refused");
	};
}

<*
 The device is asked before a block format is uploaded, and the guard agrees
 with the answer.

 What is asserted here is the *contract*, not a verdict: whether this machine
 samples BC7 is a fact about this machine, and a test that hard-coded either
 answer would be a test of the development laptop. So RGBA8 is asserted
 supported — it is in Vulkan's mandatory format table and a device failing that
 could not draw anything — and BC7 is asserted only to agree with itself: if the
 query says no, the upload must refuse rather than create an image the device
 cannot sample.

 That refusal is the safety net and not the mechanism. Choosing to decode to
 RGBA8 instead belongs where the bytes are still encoded, which is a task away;
 by the time `create_texture_levels` has the blocks, refusing is all that is
 left to do correctly.
*>
fn void a_device_is_asked_before_a_block_upload() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::TextureFormat srgb8 = three::rgba8(three::ColorSpace.SRGB);
		three::TextureFormat lin8 = three::rgba8(three::ColorSpace.LINEAR);
		test::@check(renderer.gpu.supports(srgb8) && renderer.gpu.supports(lin8),
			"this device reports it cannot sample RGBA8, which the mandatory format table requires");

		three::TextureFormat bc7 = { three::TextureFamily.BC7, three::ColorSpace.SRGB };
		bool available = renderer.gpu.supports(bc7);

		// One 4x4 block, which is a whole valid BC7 image of one level.
		char[] block = mem::new_array(char, 16);
		defer free(block);
		char[][] one = { block };
		three::Texture? made = renderer.gpu.create_texture_levels(one, 4, 4, bc7);

		if (available)
		{
			test::@check(@ok(made), "the device samples BC7 and the upload refused anyway");
			three::Texture built = made!!;
			built.free(&renderer.gpu);
		}
		else
		{
			test::@check(@catch(made) == three::TEXTURE_FORMAT_UNSUPPORTED,
				"the device cannot sample BC7 and the upload did not refuse");
		}
	};
}

<*
 A `.glb` carrying a BC7 image gets it on the device as blocks.

 The other door. `three.texture(path)` and an image inside a glTF are two
 separate load paths that have to make the same decision, and a fast path wired
 into only one of them is the bug this asserts against — a kit that loads its
 textures through its `.glb` would keep paying the decode while a script naming
 the same file by hand did not.

 `textured_bc7.glb` is `textured.glb` with image 0 replaced by
 `checker_bc7.ktx2`, so the file holds one of each: a BC7 KTX2 and the PNG it
 was encoded from. That pairing is what makes the byte count an assertion rather
 than a number — 112 for the blocks against 340 for the same 8x8 picture as
 RGBA8, in one file, at the same moment.
*>
fn void a_glb_image_can_be_block_compressed() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;
		three::AssetId id = assets.load(&renderer.gpu, TEXTURED_BC7)!!;

		int blocks = assets.load_asset_image(&renderer.gpu, id, 0)!!;
		int pixels = assets.load_asset_image(&renderer.gpu, id, 1)!!;
		test::@check(blocks >= 0 && pixels >= 0, "one of the two images did not load");

		three::Texture* bc7 = assets.texture_at(blocks);
		three::Texture* png = assets.texture_at(pixels);

		test::@check(bc7.format.family == three::TextureFamily.BC7,
			"the KTX2 inside the .glb was decoded to RGBA8 rather than kept as blocks");
		test::@check(png.format.family == three::TextureFamily.RGBA8,
			"the PNG beside it did not stay RGBA8");
		test::@check(bc7.levels == 4 && png.levels == 4,
			"the two images have %d and %d levels", bc7.levels, png.levels);

		// The same picture, both ways, in one file: 112 bytes against 340.
		test::@check(assets.texture_bytes() == 452,
			"the pair costs %d bytes, not the 112 + 340 they should",
			(int)assets.texture_bytes());
	};
}

<*
 A `KHR_texture_basisu` image reaches the device as BC7 and costs a quarter of
 what it used to.

 ETC1S is a transport format that no device samples, so this one had exactly one
 destination before: RGBA8, four bytes a texel, with the file's own mip chain
 thrown away and a new one blitted on the device. `evil_forest.glb`'s 61 images
 are what that costs at scale — 17.7 MB on disk and 373 MiB resident. So the
 assertion is on both halves of the fix at once: the *family*, which says the
 blocks were kept, and the *byte count*, which is the only thing a person
 running out of device memory can see.

 The count is exact rather than approximate, and it is compared against the
 RGBA8 the same picture would have cost so the ratio is in the test rather than
 in a comment. It is not quite four: the levels below 4x4 are one whole block
 each whichever family they are in, so a 64x64 chain lands at 5488 against
 21844.

 **Whether this device samples BC7 is a fact about this device**, which is why
 the else branch is not a skip. Hardware without it must still get the picture,
 as RGBA8 with a generated chain — the same fallback `a_device_is_asked_before_a_block_upload`
 asserts the contract of, seen from the other end.
*>
fn void a_basis_image_is_transcoded_to_blocks() @test
{
	const uint SIDE = 64;
	String path = "build/basis_chain.ktx2";

	// Four flat quadrants, for `three_tests::ktx`'s reason: every codec on this
	// path may move a texel and none of them may move a colour.
	char[] source = mem::new_array(char, (sz)SIDE * SIDE * 4);
	defer free(source);
	for (uint y = 0; y < SIDE; y++)
	{
		for (uint x = 0; x < SIDE; x++)
		{
			sz at = ((sz)y * SIDE + x) * 4;
			bool right = x >= SIDE / 2;
			bool low = y >= SIDE / 2;
			source[at + 0] = (char)(right ? 0xf0 : 0x10);
			source[at + 1] = (char)(low ? 0xf0 : 0x10);
			source[at + 2] = (char)(right == low ? 0xf0 : 0x10);
			source[at + 3] = (char)0xff;
		}
	}

	char[][1] images = { source };
	char[] blob = basis::encode(
		mem, basis::ETC1S, images[..], SIDE, SIDE, basis::TexType.D2,
		{ .quality = 90, .effort = 2, .srgb = true, .mipmaps = true }
	)!!;
	defer free(blob);
	file::save(path, blob)!!;
	defer (void)file::delete(path);

	uint chain = three::mip_levels(SIDE, SIDE);
	test::@check(basis::info(blob)!!.levels == chain,
		"the fixture carries %d levels, not the full %d — the rest of this asserts nothing",
		basis::info(blob)!!.levels, chain);

	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;
		three::TextureFormat bc7 = { three::TextureFamily.BC7, three::ColorSpace.SRGB };
		bool available = renderer.gpu.supports(bc7);

		int slot = assets.load_texture_file(&renderer.gpu, path)!!;
		test::@check(slot >= 0, "the Basis KTX2 did not load at all");
		three::Texture* uploaded = assets.texture_at(slot);

		test::@check(uploaded.width == SIDE && uploaded.height == SIDE,
			"uploaded as %dx%d", uploaded.width, uploaded.height);
		test::@check(uploaded.levels == chain,
			"the file's %d levels became %d on the device", chain, uploaded.levels);

		sz resident = 0;
		sz as_pixels = 0;
		three::TextureFormat rgba = three::rgba8(three::ColorSpace.SRGB);
		for (uint i = 0; i < chain; i++)
		{
			uint side = three::level_extent(SIDE, i);
			resident += bc7.image_size(side, side);
			as_pixels += rgba.image_size(side, side);
		}

		if (available)
		{
			test::@check(uploaded.format.equals(bc7),
				"an ETC1S image landed as %s rather than BC7 sRGB",
				three::block_family_name(uploaded.format.family));
			test::@check(assets.texture_bytes() == (usz)resident,
				"the transcoded image costs %d bytes, not the %d its blocks come to",
				(int)assets.texture_bytes(), (int)resident);
			test::@check((sz)assets.texture_bytes() * 3 < as_pixels,
				"%d bytes of blocks is not comfortably under the %d it cost as RGBA8",
				(int)assets.texture_bytes(), (int)as_pixels);

			// The space is the caller's, exactly as it is for a PNG, and it picks
			// between two formats whose blocks are identical. Getting it wrong
			// shifts every colour and nothing else, so it is asserted rather than
			// assumed — and it is a second slot, because a texture's space is part
			// of what it is.
			int linear = assets.load_texture_file(&renderer.gpu, path, three::ColorSpace.LINEAR)!!;
			test::@check(linear != slot, "two colourspaces of one file shared a slot");
			test::@check(assets.texture_at(linear).format.vk() == FORMAT_BC7_UNORM_BLOCK,
				"a linear Basis image did not land as BC7_UNORM");
			test::@check(uploaded.format.vk() == FORMAT_BC7_SRGB_BLOCK,
				"an sRGB Basis image did not land as BC7_SRGB");
		}
		else
		{
			test::@check(uploaded.format.family == three::TextureFamily.RGBA8,
				"this device cannot sample BC7 and the loader uploaded blocks anyway");
			test::@check(assets.texture_bytes() == (usz)as_pixels,
				"the RGBA8 fallback costs %d bytes, not %d",
				(int)assets.texture_bytes(), (int)as_pixels);
		}
	};
}

<*
 A compressed texture refuses a readback rather than answering with blocks.

 `read_pixels` promises `width * height * 4` bytes of pixels. A BC7 image has a
 quarter that many bytes and they are not pixels, so the copy would succeed and
 hand back a corrupt image with the tail of the destination left as it was —
 a failure that looks like a decoder bug and names nothing.
*>
fn void a_compressed_texture_refuses_a_readback() @test
{
	@with_pass(; three::Renderer* renderer)
	{
		three::Assets* assets = &renderer.pass.assets;
		int slot = assets.load_texture_file(&renderer.gpu, OBLONG_BC7)!!;
		three::Texture* texture = assets.texture_at(slot);

		test::@check(texture.format.is_block(), "the fixture did not take the block path at all");

		char[] into = mem::new_array(char, 12 * 6 * 4);
		defer free(into);
		test::@check(@catch(texture.read_pixels(&renderer.gpu, into)) == three::TEXTURE_IS_COMPRESSED,
			"a BC7 texture answered a pixel readback instead of refusing it");
	};
}
