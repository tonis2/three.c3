<*
 A mesh's own TANGENT stream, and the normal map being read in the frame it was
 baked in.

	`c3c test --trust=full --test-noleak --test-filter three_tests::tangents`

 `test/fixtures/tangents.glb` is three unit planes facing +z, all wearing the same
 normal map — a flat tilt of 45 degrees toward +x in tangent space — with
 `u` running along +x. They differ only in the tangent they carry:

 - `float` has TANGENT as float32, `(+1, 0, 0, +1)`: the direction `u` increases
   in, which is what glTF says the map's red channel is measured along.
 - `bytes` has the same attribute stored as normalized signed bytes under
   `KHR_mesh_quantization`, and pointing the other way, `(-127, 0, 0, +127)`.
 - `bare` has no TANGENT at all, so its map is read in the frame the fragment stage
   rebuilds from derivatives — which has to come out where the baked one does.

 So with a light 45 degrees off the normal toward +x, the mapped normal of the
 first lands on the light and the second lands 90 degrees from it. That is the
 whole measurement: bright against dark, with nothing to compare to but the other
 plane. It fails if the stream is not read, if the bytes are read as the bits of a
 float, if the sign is dropped on the way, or if the shader never looks at it.
*>
module three_tests::tangents;

import three;
import three_tests::device;
import vk;
import image;
import gltf;
import std::core::test;
import std::io::file;
import std::math;

const uint W = 120;
const uint H = 90;
const String FIXTURE = "test/fixtures/tangents.glb";

// Where the three planes' centres land in a 120x90 frame, looking at them straight
// on from five metres: `float` on the left, `bare` between, `bytes` on the right.
const uint LEFT   = 38;
const uint MIDDLE = 62;
const uint RIGHT  = 86;
const uint ROW    = 45;

macro @with_js(; @body(three::JsRuntime* run, three::Renderer* renderer))
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();

	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();

	@body(&runtime, renderer);
}

// The red channel at one pixel of the frame. The planes are white and the light is
// white, so any of the three would do.
fn uint pixel(three::Renderer* renderer, uint x, uint y)
{
	image::Image shot = renderer.capture()!!;
	defer shot.free();
	sz bpp = shot.bytes_per_pixel();
	return shot.pixels[((sz)y * (sz)shot.width + (sz)x) * bpp];
}

<*
 Both encodings come off the file as tangents, and neither is dropped.

 Read off the loader and the uploaded mesh rather than the picture, so this is the
 half that says the stream arrived and the picture below says what it did there.

 The width is checked on what the loader hands to the upload, not on the device
 buffer: a buffer's size is the driver's memory requirement, and a driver that
 rounds small buffers up (KosmicKrisp makes 64 bytes 256) would make four float4s
 and four packed bytes look the same.
*>
fn void the_loader_reads_a_tangent_at_either_width() @test
{
	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();

	// Placed, which is what puts the meshes on the device: a loaded file is read
	// lazily and a mesh nothing draws has no stream to look at.
	renderer.pass.load(&renderer.gpu, FIXTURE)!!;
	three::AssetId id   = renderer.pass.assets.load(&renderer.gpu, FIXTURE)!!;
	three::Asset* asset = renderer.pass.assets.slot(id);
	test::@check(asset.meshes.len() == 3, "the fixture has three planes, got %d", asset.meshes.len());

	// `float` as stored, `bytes` scaled back from (-127, 0, 0, 127), `bare` none.
	float[<4>][3] expected = { { 1, 0, 0, 1 }, { -1, 0, 0, 1 }, { 0, 0, 0, 0 } };
	foreach (i, &mesh : asset.meshes)
	{
		// Index 2 is the plane with none.
		test::@check(mesh.has_tangents == (i != 2), "mesh %d: has_tangents is %s", i, mesh.has_tangents);

		three::GeometryBuilder geometry;
		geometry.init();
		defer geometry.free();
		gltf::Primitive primitive = asset.stream.gltf.meshes[mesh.gltf_mesh].primitives[mesh.gltf_primitive];
		test::@check(three::read_primitive_streams(&asset.stream, primitive, &geometry), "mesh %d has positions", i);

		if (!mesh.has_tangents)
		{
			test::@check(geometry.tangents.len() == 0, "mesh %d read %d tangents from no stream", i, geometry.tangents.len());
			continue;
		}
		test::@check(geometry.tangents.len() == 4, "mesh %d: one float4 a corner, got %d", i, geometry.tangents.len());
		foreach (t : geometry.tangents)
		{
			test::@check((t - expected[i]).length() < 1e-6, "mesh %d: tangent %s, not %s", i, t, expected[i]);
		}
		test::@check(mesh.tangents.size >= 4 * 16, "and the device holds them all: %d bytes", mesh.tangents.size);
	}
}

<*
 The file's tangent decides which way the map tilts the surface.

 Bright on the left, where `u`'s own direction is the tangent; dark on the right,
 where the quantized tangent points the other way. The pixels are read at the
 centre of each plane.
*>
fn void the_file_tangent_decides_which_way_the_map_tilts() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult result = run.run(
			`const scene = new three.Scene();
			three.light.set([0.7071, 0, 0.7071], 0);
			const asset = three.load('test/fixtures/tangents.glb');
			scene.add(asset.instantiate('t', { materials: true }));
			three.camera.lookAt(0, 0, 0);
			three.camera.orbit(0, 0, 5);
			return 'built';`
		);
		defer result.free();
		test::@check(result.ok, "the scene was built: %s", result.error);

		uint along    = pixel(renderer, LEFT, ROW);
		uint against  = pixel(renderer, RIGHT, ROW);
		test::@check(
			along > 200,
			"the map tilts toward the light along the file's tangent, got %d",
			along
		);
		test::@check(
			against < 40,
			"and away from it along the quantized one that points the other way, got %d",
			against
		);
	};
}

<*
 A mesh with no tangent is mapped in the frame the fragment stage builds, and that
 frame agrees with the baked one.

 The middle plane carries none. Its map tilts toward +u as the left one's does, so
 it has to be as bright as it — and it was not, before the frame's cross products
 were ordered for a framebuffer whose y grows downward: both axes came out
 negated and it was as dark as the plane tangent'd the wrong way.
*>
fn void the_derived_frame_tilts_toward_u_like_the_baked_one() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult result = run.run(
			`const scene = new three.Scene();
			three.light.set([0.7071, 0, 0.7071], 0);
			const asset = three.load('test/fixtures/tangents.glb');
			scene.add(asset.instantiate('t', { materials: true }));
			three.camera.lookAt(0, 0, 0);
			three.camera.orbit(0, 0, 5);
			return 'built';`
		);
		defer result.free();
		test::@check(result.ok, "the scene was built: %s", result.error);

		uint baked   = pixel(renderer, LEFT, ROW);
		uint derived = pixel(renderer, MIDDLE, ROW);
		test::@check(baked > 200, "the baked frame is lit along +u, got %d", baked);
		test::@check(derived > 200, "and so is the derived one, got %d", derived);
	};
}

<*
 The same for green, on a mesh of each uv convention.

 A map tilted toward +y in tangent space has to light a surface toward +y when the
 surface's bitangent points up. On a glTF plane v runs down the image, so the
 bitangent is the direction v decreases in; on a generated plane v runs up and it
 is the direction v increases in. Both are read off the fragment stage's frame,
 and a sign slip in either puts the bump on the wrong side of every pebble.
*>
fn void the_derived_frame_tilts_toward_v_on_both_uv_conventions() @test
{
	@with_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		three::RunResult result = run.run(
			`const scene = new three.Scene();
			three.light.set([0, 0.7071, 0.7071], 0);
			const px = new Uint8Array(4 * 4 * 4);
			for (let i = 0; i < 16; i++) {
				px[i * 4] = 128; px[i * 4 + 1] = 218; px[i * 4 + 2] = 218; px[i * 4 + 3] = 255;
			}
			const tilt = new three.DataTexture(px, 4, 4, { colorSpace: three.LinearSRGBColorSpace });

			// The file's own material is shared by its three planes, so the map is
			// put on the one with no tangent and the other two are not looked at.
			const asset = three.load('test/fixtures/tangents.glb');
			const root = asset.instantiate('t', { materials: true });
			scene.add(root);
			root.getObjectByName('bare').material.normalMap = tilt;

			// A generated plane, three.js's convention, a little to one side.
			const made = new three.Mesh(new three.PlaneGeometry(1, 1), new three.MeshLambertMaterial({ normalMap: tilt }));
			made.position.set(0, -1.5, 0);
			scene.add(made);

			three.camera.lookAt(0, -0.75, 0);
			three.camera.orbit(0, 0, 6);
			return 'built';`
		);
		defer result.free();
		test::@check(result.ok, "the scene was built: %s", result.error);

		image::Image shot = renderer.capture()!!;
		defer shot.free();
		sz bpp = shot.bytes_per_pixel();
		// From six metres the row of three planes is at y = 30, the bare one
		// among them at x = 60, and the generated plane is below it at y = 60.
		uint glb  = shot.pixels[((sz)30 * (sz)shot.width + 60) * bpp];
		uint made = shot.pixels[((sz)60 * (sz)shot.width + 60) * bpp];
		test::@check(glb > 200, "a glTF plane's map tilts toward +y with its bitangent, got %d", glb);
		test::@check(made > 150, "and a generated plane's does the same, got %d", made);
	};
}

<*
 KHR_mesh_quantization streams (SHORT normalized POSITION with stride 8, ICHAR NORMAL/TANGENT,
 USHORT TEXCOORD_0) decode back to unit-range floats and dequantized AABB bounds.
*>
fn void quantized_attributes_and_bounds_decode_accurately() @test
{
	const String PATH = "/tmp/three_quantize_roundtrip.glb";
	defer (void)file::delete(PATH);

	gltf::GltfBuilder b = gltf::builder(mem);
	defer b.free();
	b.require_extension("KHR_mesh_quantization");

	// 3 vertices forming a right triangle in XY, packed with 4-byte-aligned strides.
	short[12] pos_q = {
		-32767, -16384, 0, 0,
		 32767, -16384, 0, 0,
		     0,  32767, 0, 0,
	};
	ichar[12] norm_q = {
		0, 0, 127, 0,
		0, 0, 127, 0,
		0, 0, 127, 0,
	};
	ushort[6] uv_q = {
		    0,     0,
		65535,     0,
		32768, 65535,
	};
	ichar[12] tan_q = {
		127, 0, 0, 127,
		127, 0, 0, 127,
		127, 0, 0, 127,
	};
	ushort[3] idx_q = { 0, 1, 2 };

	uint bv_pos = b.add_view(((char*)&pos_q)[:pos_q.len * short::size], target: gltf::ARRAY_BUFFER_TARGET, stride: 8);
	uint bv_nrm = b.add_view(((char*)&norm_q)[:norm_q.len], target: gltf::ARRAY_BUFFER_TARGET, stride: 4);
	uint bv_uv  = b.add_view(((char*)&uv_q)[:uv_q.len * ushort::size], target: gltf::ARRAY_BUFFER_TARGET);
	uint bv_tan = b.add_view(((char*)&tan_q)[:tan_q.len], target: gltf::ARRAY_BUFFER_TARGET);
	uint bv_idx = b.add_view(((char*)&idx_q)[:idx_q.len * ushort::size], target: gltf::ELEMENT_ARRAY_BUFFER_TARGET);

	uint acc_pos = b.add_accessor(bv_pos, gltf::DataType.SHORT, gltf::AccessorType.VEC3, 3, normalized: true);
	b.accessors[acc_pos].has_bounds = true;
	b.accessors[acc_pos].min[0] = -32767.0f;
	b.accessors[acc_pos].min[1] = -16384.0f;
	b.accessors[acc_pos].min[2] = 0.0f;
	b.accessors[acc_pos].max[0] = 32767.0f;
	b.accessors[acc_pos].max[1] = 32767.0f;
	b.accessors[acc_pos].max[2] = 0.0f;
	uint acc_nrm = b.add_accessor(bv_nrm, gltf::DataType.ICHAR, gltf::AccessorType.VEC3, 3, normalized: true);
	uint acc_uv  = b.add_accessor(bv_uv, gltf::DataType.USHORT, gltf::AccessorType.VEC2, 3, normalized: true);
	uint acc_tan = b.add_accessor(bv_tan, gltf::DataType.ICHAR, gltf::AccessorType.VEC4, 3, normalized: true);
	uint acc_idx = b.add_accessor(bv_idx, gltf::DataType.USHORT, gltf::AccessorType.SCALAR, 3);

	gltf::WriteAttribute[4] attrs = {
		{ .name = "POSITION",   .accessor = acc_pos },
		{ .name = "NORMAL",     .accessor = acc_nrm },
		{ .name = "TEXCOORD_0", .accessor = acc_uv },
		{ .name = "TANGENT",    .accessor = acc_tan },
	};
	uint m = b.add_mesh("qtri");
	b.add_primitive(m, attrs[..], indices: (int)acc_idx);
	uint node = b.add_node("qnode", mesh: (int)m);
	b.add_root(node);
	b.save_glb(PATH)!!;

	three::Renderer* renderer = device::borrow(W, H);
	defer device::release();

	three::AssetId id = renderer.pass.assets.load(&renderer.gpu, PATH)!!;
	three::Asset* asset = renderer.pass.assets.slot(id);
	test::@check(asset.meshes.len() == 1, "expected 1 quantized mesh, got %d", asset.meshes.len());

	three::GpuMesh* gm = &asset.meshes[0];
	test::@check(math::abs(gm.bounds.min.x - (-1.0f)) < 1e-4f, "min.x = %f", gm.bounds.min.x);
	test::@check(math::abs(gm.bounds.min.y - (-0.5f)) < 1e-4f, "min.y = %f", gm.bounds.min.y);
	test::@check(math::abs(gm.bounds.max.x - 1.0f) < 1e-4f, "max.x = %f", gm.bounds.max.x);
	test::@check(math::abs(gm.bounds.max.y - 1.0f) < 1e-4f, "max.y = %f", gm.bounds.max.y);

	three::GeometryBuilder geometry;
	geometry.init();
	defer geometry.free();
	gltf::Primitive primitive = asset.stream.gltf.meshes[gm.gltf_mesh].primitives[gm.gltf_primitive];
	test::@check(three::read_primitive_streams(&asset.stream, primitive, &geometry), "positions decoded");
	test::@check(geometry.positions.len() == 3, "3 positions");
	test::@check(math::abs(geometry.positions[0].x - (-1.0f)) < 1e-4f, "v0.x = %f", geometry.positions[0].x);
	test::@check(math::abs(geometry.positions[0].y - (-0.5f)) < 1e-4f, "v0.y = %f", geometry.positions[0].y);
	test::@check(math::abs(geometry.positions[2].y - 1.0f) < 1e-4f, "v2.y = %f", geometry.positions[2].y);
	test::@check(geometry.normals.len() == 3 && math::abs(geometry.normals[0].z - 1.0f) < 1e-4f, "normal.z");
	test::@check(geometry.uvs.len() == 3 && math::abs(geometry.uvs[2].x - 0.5f) < 1e-3f, "uv2.x");
	test::@check(math::abs(geometry.uvs[2].y - 1.0f) < 1e-4f, "uv2.y");
	test::@check(geometry.tangents.len() == 3 && math::abs(geometry.tangents[0].x - 1.0f) < 1e-4f, "tan.x");
}
