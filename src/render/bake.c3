<*
 Running a material's own shader somewhere the exporter can read the answer.

 `scene/export.c3` writes geometry and loses shading: a `ShaderMaterial` is a
 shader program and glTF describes surfaces, so every mesh drawn under one
 exports with the base colour its geometry happened to carry. For a scene whose
 whole character is thirteen bodies that is a correct file in a single grey.

 The fix is not a writer change. It is running the body somewhere the writer can
 read the pixels, which is what this file is: one offscreen target, one draw per
 `(mesh, material)`, and a readback.

 ## Rasterised in uv space, not from a camera

 The mesh is drawn with its **uv as its clip position** — `shaders/mesh.shady`
 under `MATERIAL_BAKE` — so a texel of the target is a point of the surface and the
 fragment stage receives the world position, normal and uv that point really has.
 Not a photograph of the object and not an approximation: the same function on a
 grid.

 What that needs is a mesh whose uvs do not overlap, which is a property of the
 *layout* rather than of the shader. A generated primitive and a terrain field
 both have one; a mesh that packs its uvs into islands has one with seams in it
 — see the dilation note at the bottom.

 What it cannot do is a body that reads `s.position` on a shape drawn in a
 hundred places: the answer differs per copy and one image cannot hold a hundred.
 `Exporter.world_space_body` is where that is decided, and the rule there is that
 a bake never splits a batch.

 ## Unlit, and why that is a constant rather than a second shader

 `standard(s, ...)` applies the frame's lighting, so a naive bake puts the sun
 and the shadows into the base colour and a glTF viewer lights the result a
 second time. Every function that adds light is therefore guarded on
 `MATERIAL_BAKE`: `lambert` is the identity, the highlight is zero, `shadow_factor`
 is 1, and `standard` answers with the albedo it was handed.

 The agent's body is unchanged and never sees the define, so this is one template
 and not a second copy of a 44 000-byte shader to keep in step. The vertex body
 still runs first, deliberately — a body that computes its own uv is common
 enough that baking against coordinates the frame never used would be the first
 thing to go wrong.

 ## `discard` comes back as a shape

 The target is cleared to transparent and the material is written `MASK`, so a
 body that discards its leaf shape out of a quad exports as the leaf rather than
 as the quad. That is a visible win independent of colour and is why the bake
 writes four channels rather than three.

 ## Seams

 A uv layout of islands leaves the texels between them unwritten, and a viewer
 does not sample only the texels a triangle covered: bilinear filtering reaches a
 texel past every edge, and each mip level reaches twice as far again. Cleared to
 transparent and read as opaque, that is *black*, and it arrives as a dark rind
 around every island that widens with distance.

 `dilate` is the answer, and it is one sweep forward and one back rather than a
 flood: every unwritten texel takes the colour of approximately the nearest
 written one, so there is no black anywhere left to filter in. **The alpha is not
 dilated**, which is the half that matters — it stays 0, so a body that discards
 still cuts its shape out and only the colour under the cut is filled.

 One bake is one queue idle. `@single_time_command` submits and waits, which is
 the right trade for a verb a script calls once at the end of a run and the wrong
 one per frame — the same call `Texture.read_pixels` makes, for the same reason.
*>
module three;

import std::collections::list;
import std::math::vector;
import std::math::matrix;
import vk;

// There is no device, so there is nothing to run the body on. The one way a bake
// can be refused before a single material is looked at — `scene.export` itself
// needs no GPU, and this is the part of it that does.
excuse BAKE_NEEDS_A_DEVICE, BAKE_UNSUPPORTED_MESH, BAKE_PIPELINE_FAILED;

// The frame images a bake has none of, each bound to the white 1x1.
const FrameBinding[*] BAKE_WHITE_BINDINGS = { SHADOW, POINT_SHADOW, SHADOW_ATLAS, LTC_LUT, LIGHTMAP, ENVIRONMENT };

// Colour-only single-sample render target description shared by every `BAKE_STATE` pipeline.
const Target BAKE_TARGET_DESC = {
	.views = 1,
	.samples = SAMPLE_COUNT_1_BIT,
	.color_format = TARGET_COLOR_FORMAT,
	.depth_format = FORMAT_UNDEFINED,
};

<*
 What `scene.export(path, { bake: true })` bakes at, in texels a side. Square,
 because a uv square is what is being rasterised.

 A number and not a derivation, and the honest account is that one scene is not
 enough to derive one. A texel here is a fixed fraction of a *surface*, not of the
 world, so the same number is generous on a plank and coarse on a landscape:
 across a 560 m terrain 512 is a metre a texel, and across a two-metre rock it is
 four millimetres.

 So it is picked for the case there are hundreds of, which is the prop. On the
 scene this feature was written against — 2909 copies, 309 of them written as
 nodes of their own — the three sizes measured:

 256     14 MB     5 s
 512     22 MB    10 s
 1024    44 MB    28 s

 against 9.4 MB and no shading at all. A terrain that wants more says so with a
 number; a scene of three hundred props that wants a smaller file says so the same
 way.
*>
const uint BAKE_SIZE_DEFAULT = 512;
// Under this a bake is not a texture, and over it a single PNG of noise is tens
// of megabytes. Both are refused at the JS boundary by name.
const uint BAKE_SIZE_MIN     = 16;
const uint BAKE_SIZE_MAX     = 4096;

<*
 What one material is asked to bake: which mesh, and the placement to bake it at.

 The placement is here rather than assumed to be the identity because a body that
 reads `s.normal` is the ordinary case, and a normal is rotated by the instance
 — so a mesh baked at identity and drawn rotated is lit as though it were lying
 down. `Exporter.bake_key` decides *which* placement, and whether one answer
 serves every copy.
*>
struct BakeRequest
{
	AssetId asset;
	uint mesh;
	uint material;
	Matrix4f model;
	Matrix4f normal;
	// Which row of the material's table this copy selected. Clamped in the shader
	// against the rows the material declared, exactly as a frame's is.
	uint variant;
}

// One material's bake pipeline, or the fact that it has none. Remembered either
// way: a body that could not be assembled must not be compiled once per
// mesh that draws it.
struct BakedPipeline @local
{
	uint material;
	MeshPipeline* pipeline;
}

<*
 The target, the buffers and the pipelines one export's bakes share.

 Opened once per export and freed with it. Everything in here is sized by the
 bake resolution and by nothing about the scene, so a scene of one material and a
 scene of fifty allocate the same memory and differ only in draws.
*>
struct MaterialBaker
{
	MeshPass* pass;
	Gpu* gpu;
	Target target;
	uint size;
	// The three buffers a draw reads through `MeshPush`. One each rather than one
	// per frame in flight, because a bake waits for its own submission before the
	// next one is recorded — there is no frame in flight to race with.
	vk::Memory frame;
	vk::Memory instance;
	vk::Memory draw;
	// A spilled material's uniform table, grown to whichever material wanted the
	// most. Zero bytes until one spills, which is every scene until a material
	// declares more uniforms than the push block holds.
	vk::Memory table;
	sz table_capacity;
	vk::Memory readback;
	// `dilate`'s working distances, one per texel. Allocated with the target
	// because it is sized by the same number and reused by every bake.
	uint[] spread;
	List{BakedPipeline} pipelines;
	bool ready;
}

<*
 Opens a baker at `size` texels a side, or fails.

 Fails rather than degrading when there is no device: `scene.export` works with
 no GPU at all — it reads a mesh out of the file it came from or tessellates it
 again — and a bake is the one part of it that cannot. The caller writes the file
 without one and says so in the report.

 @param size : `Texels a side. BAKE_SIZE_MIN..BAKE_SIZE_MAX, checked at the JS boundary.`
 @require size >= BAKE_SIZE_MIN && size <= BAKE_SIZE_MAX
*>
fn MaterialBaker? MeshPass.open_baker(&self, uint size)
{
	Gpu* gpu = self.assets.gpu;
	if (gpu == null) return BAKE_NEEDS_A_DEVICE~;

	MaterialBaker baker = { .pass = self, .gpu = gpu, .size = size };
	defer catch baker.free();
	baker.target.init(gpu, size, size)!;
	baker.frame = gpu.create_dynamic(FrameBlock::size)!;
	baker.instance = gpu.create_dynamic(Instance::size)!;
	baker.draw = gpu.create_dynamic(DrawRecord::size)!;
	baker.readback = baker.target.create_readback(gpu)!;
	baker.spread = mem::new_array(uint, (sz)size * (sz)size);
	baker.pipelines.init(mem, 8);
	baker.ready = true;
	return baker;
}

fn void MaterialBaker.free(&self)
{
	foreach (built : self.pipelines)
	{
		if (built.pipeline != null) self.pass.pipelines.release(self.gpu, built.pipeline);
	}
	self.pipelines.free();
	if (self.frame.buffer != null) self.frame.free();
	if (self.instance.buffer != null) self.instance.free();
	if (self.draw.buffer != null) self.draw.free();
	if (self.table.buffer != null) self.table.free();
	if (self.readback.buffer != null) self.readback.free();
	if (self.spread.len > 0) mem::free(self.spread);
	self.target.free(self.gpu);
	*self = { };
}

// How many bytes one bake fills.
fn sz MaterialBaker.bytes(&self) => (sz)self.size * (sz)self.size * 4;

<*
 The bake pipeline for one material, compiled on first use.

 The same `PipelineCache` the frame uses, keyed on the assembled source — so two
 `ShaderMaterial`s written with identical bodies share one bake pipeline, and a
 material's bake and its frame pipeline are two entries over two different
 sources rather than one that has to be told which it is.

 A body that will not assemble or will not compile answers null and is remembered
 as null. That is not a failure of the export: it is a material whose shading the
 file cannot carry, which is exactly what `ExportReport.shaded` has always
 counted.

 @return `The pipeline, or null for a material that cannot be baked.`
*>
fn MeshPipeline* MaterialBaker.pipeline_for(&self, uint index)
{
	foreach (known : self.pipelines)
	{
		if (known.material == index) return known.pipeline;
	}

	MeshPipeline* built = null;
	Material* material  = self.pass.material(index);
	if (material != null && material.scripted())
	{
		@pool()
		{
			// The material row's own def compiled with `bake: true` - a module of
			// its own, because uv-space placement and an unlit surface are the
			// bake's interface. A body already accepted by `create_material`
			// passes validation; a refusal leaves the bake unbuilt rather than
			// compiling around it.
			if (@ok(validate_material(material.fragment, material.declared_uniforms, material.declared_textures, material.vertex)))
			{
				Target bake_target = BAKE_TARGET_DESC;
				MeshPipeline*? made = self.pass.pipelines.acquire(
					self.gpu,
					&bake_target,
					BAKE_STATE,
					ShaderPass.MESH_MATERIAL,
					body: material.fragment,
					uniforms: material.declared_uniforms,
					textures: material.declared_textures,
					vertex: material.vertex,
					bake: true
				);
				if (try made) built = made;
			}
		};
	}

	self.pipelines.push({ .material = index, .pipeline = built });
	return built;
}

<*
 Opens a colour-only dynamic render pass for UV-space baking with an unflipped viewport.
*>
fn void begin_bake_render(vk::CommandBuffer cmd, vk::Image image, vk::ImageView view, vk::Extent2D extent) @local
{
	vk::cmdPipelineBarrier2(cmd, &&vk::dependencyInfo().setImageMemoryBarriers({ color_attachment_barrier(image) }));

	vk::RenderingAttachmentInfo color_attachment = vk::renderingAttachmentInfo()
		.setImageView(view)
		.setImageLayout(IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL)
		.setLoadOp(ATTACHMENT_LOAD_OP_CLEAR)
		.setStoreOp(ATTACHMENT_STORE_OP_STORE)
		.setClearValue({ .color = { .float32 = { 0, 0, 0, 0 } } });

	vk::RenderingInfo rendering = vk::renderingInfo()
		.setRenderArea({ .offset = { 0, 0 }, .extent = extent })
		.setLayerCount(1)
		.setColorAttachments({ color_attachment });

	vk::cmdBeginRendering(cmd, &rendering);
	// Unflipped: uv (0,0) maps to NDC (-1,-1), the top-left texel of the image.
	set_full_viewport(cmd, extent, false);
}

<*
 Binds pipeline, descriptors, push constants and draws one mesh copy into the active bake pass.
*>
fn void record_bake_draw(
	vk::CommandBuffer cmd,
	MeshPass* pass,
	MeshPipeline* pipeline,
	Material* material,
	GpuMesh* mesh,
	ulong frame_address,
	ulong instance_address,
	ulong draw_address,
	ulong table_address
) @local
{
	vk::cmdBindPipeline(cmd, PIPELINE_BIND_POINT_GRAPHICS, pipeline.handle);
	pass.assets.gpu.texture_table.bind(cmd, pipeline.layout);
	vk::cmdSetCullMode(cmd, CULL_MODE_NONE);
	vk::cmdSetDepthWriteEnable(cmd, vk::FALSE);
	vk::cmdSetDepthCompareOp(cmd, COMPARE_OP_LESS_OR_EQUAL);

	SampledBindings samplers;
	vk::DescriptorImageInfo white = pass.assets.texture_at(NO_TEXTURE).descriptor();
	foreach (binding : BAKE_WHITE_BINDINGS) samplers.add_if(pipeline, binding, white);
	samplers.add_if(pipeline, FrameBinding.AMBIENT_OCCLUSION, pass.assets.white_layers_descriptor());
	vk::DescriptorImageInfo unlit = pass.shadow_manager.atlas.compare_descriptor(false, false);
	samplers.add_if(pipeline, FrameBinding.SHADOW_ATLAS_COMPARE, unlit);
	samplers.add_if(pipeline, FrameBinding.SHADOW_ATLAS_STATIC_COMPARE, unlit);
	samplers.push(cmd, pipeline);

	MeshPush push = {
		.frame = (FrameBlock*)frame_address,
		.instances = (Instance*)instance_address,
		.draw = (DrawRecord*)draw_address,
	};
	push_mesh_constants(cmd, pipeline, push, material, table_address);

	vk::cmdBindIndexBuffer(cmd, mesh.indices.buffer, 0, mesh.index_type());
	vk::cmdDrawIndexed(cmd, mesh.index_count, 1, 0, 0, 0);
}

<*
 Builds the `DrawRecord` shared by export baking and GPU-direct texture baking.
*>
fn DrawRecord bake_draw_record(MeshPass* pass, GpuMesh* mesh, Material* material) @local
{
	float[4] base_color = material.replace_base_color
		? (float[4]){ 1, 1, 1, 1 }
		: (float[4]){ mesh.base_color[0], mesh.base_color[1], mesh.base_color[2], 1 };

	uint flags = (mesh.has_normals ? FLAG_HAS_NORMALS : 0)
		| FLAG_HAS_UVS
		| (mesh.has_colors ? FLAG_HAS_COLORS : 0)
		| (mesh.has_mask_colors ? FLAG_HAS_MASK_COLORS : 0)
		| (mesh.has_tangents ? FLAG_HAS_TANGENTS : 0)
		| ((mesh.colors_are_mask || material.replace_base_color) ? FLAG_COLORS_ARE_MASK : 0)
		| (mesh.uv_v_down ? FLAG_UV_V_DOWN : 0)
		| (material.stochastic ? FLAG_STOCHASTIC : 0);

	if (!material.scripted())
	{
		if (material.textures.at(MaterialBinding.NORMAL_MAP) != NO_TEXTURE) flags |= FLAG_HAS_NORMAL_MAP;
		if (material.textures.at(MaterialBinding.METALNESS_ROUGHNESS_MAP) != NO_TEXTURE) flags |= FLAG_HAS_METALNESS_ROUGHNESS_MAP;
		if (material.textures.at(MaterialBinding.OCCLUSION_MAP) != NO_TEXTURE) flags |= FLAG_HAS_OCCLUSION_MAP;
		if (material.textures.at(MaterialBinding.EMISSIVE_MAP) != NO_TEXTURE) flags |= FLAG_HAS_EMISSIVE_MAP;
	}

	DrawRecord record = {
		.positions = (Vec3*)mesh.positions.address,
		.normals = (Vec3*)(mesh.has_normals ? mesh.normals.address : 0),
		.uvs = (Vec2*)mesh.uvs.address,
		.lightmap_uvs = (Vec2*)mesh.uvs.address,
		.colors = (Vec4*)(mesh.has_colors ? mesh.colors.address : 0),
		.mask_colors = (Vec4*)(mesh.has_mask_colors ? mesh.mask_colors.address : 0),
		.tangents = (Vec4*)(mesh.has_tangents ? mesh.tangents.address : 0),
		.joints = null,
		.weights = null,
		.palette = null,
		.posed = null,
		.base_color = base_color,
		.flags = flags,
		.skin_stride = 0,
		.uv_transform = material.uv_transform_or_identity(),
		.surface = material.surface(),
		.emissive = material.emissive_value(),
		.uv_variant_count = material.uv_variant_count,
		.uv_variants = material.uv_variants,
		.texture_index = texture_index_row(&pass.assets, material, mesh),
	};
	return record;
}

<*
 Draws one mesh into the target and copies it back out.

 Split from `bake` so the whole recording can be one `!`-propagating expression
 and the caller can turn every way it fails into one `false`. Nothing here is
 recoverable: a submission that did not run leaves the readback holding the
 previous bake, which would be written into the file as this material's answer.
*>
fn void? MaterialBaker.record(&self, MeshPipeline* pipeline, Material* material, GpuMesh* mesh, ulong table_address)
{
	self.pass.shadow_manager.atlas.ensure_compare(self.gpu)!;
	self.gpu.handle.@single_time_command(queue: self.gpu.graphics ; vk::CommandBuffer cmd)
	{
		self.pass.shadow_manager.atlas.record_blank(cmd);
		begin_bake_render(cmd, self.target.color, self.target.color_view, self.target.extent);
		record_bake_draw(
			cmd, self.pass, pipeline, material, mesh,
			self.frame.address, self.instance.address, self.draw.address, table_address
		);
		vk::cmdEndRendering(cmd);
		self.target.close(cmd);
		self.target.record_readback(cmd, &self.readback);
	}!;
}

<*
 Bakes one material over one mesh.

 The pixels come back sRGB-encoded, which is what the target stores and what a
 PNG is defined to hold — there is no conversion anywhere on this path.

 @param out : `Filled with size*size*4 bytes, RGBA. Untouched when this answers false.`
 @return `False for a mesh that cannot be rasterised in uv space, a material with no bake pipeline, or a submission that did not run.`
*>
fn bool MaterialBaker.bake(&self, BakeRequest request, char[] out)
{
	if (!self.ready || out.len < self.bytes()) return false;

	GpuMesh* mesh = self.pass.assets.mesh(request.asset, request.mesh);
	// No uvs is no layout to rasterise into: `vertexMain` would place every vertex
	// at the same clip position and the bake would be one texel of one triangle.
	// Three indices is the same refusal `geometry_for` makes — a line mesh's
	// indices are pairs.
	if (mesh == null || !mesh.has_uvs || mesh.index_count < 3) return false;

	Material* material = self.pass.material(request.material);
	if (material == null) return false;

	MeshPipeline* pipeline = self.pipeline_for(request.material);
	if (pipeline == null) return false;

	// Read by almost nothing under `MATERIAL_BAKE` — the lighting, the camera and the
	// shadow fit are all behind guards — and written in full anyway, so that a
	// guard removed later fails by baking a lit surface rather than by reading
	// through a null pointer.
	Vec3 eye = self.pass.camera.eye();
	FrameBlock frame = {
		.view_projection = self.pass.frame_view_projection,
		.lighting = { self.pass.lighting.ambient, (float)self.pass.lighting.count, 0, 0 },
		.live_poses = null,
		.light_view_projection = matrix::IDENTITY4{float},
		.shadow = { 0, 0, 0, 0 },
		.debug = { 0, 0, 0, 0 },
		.camera = { eye.x, eye.y, eye.z, 0 },
		.lights = null,
	};
	self.frame.upload(&frame, FrameBlock::size);

	// White, and the alpha with it. The copy's own tint stays in the document's
	// `baseColorFactor` — see `Exporter.mesh_entry` — and the alpha channel of the
	// bake is left to mean one thing only: whether the body discarded here.
	Instance instance = {
		.model = request.model,
		.normal = request.normal,
		.color = { 1, 1, 1, 1 },
		.variant = request.variant,
		.pose = 0,
	};
	self.instance.upload(&instance, Instance::size);

	DrawRecord record = bake_draw_record(self.pass, mesh, material);
	self.draw.upload(&record, DrawRecord::size);

	ulong table_address = 0;
	if (material.table.len > 0)
	{
		if (self.table_capacity < (sz)material.table.len)
		{
			vk::Memory? grown = self.gpu.create_dynamic((sz)material.table.len);
			if (catch grown) return false;
			if (self.table.buffer != null) self.table.free();
			self.table = grown;
			self.table_capacity = (sz)material.table.len;
		}
		mem::copy(self.table.data(), material.table.ptr, material.table.len);
		table_address = self.table.address;
	}

	if (catch self.record(pipeline, material, mesh, table_address)) return false;

	// Host-coherent, and the single-time command has already waited — the same
	// reason `Texture.read_pixels` maps and copies with nothing in between.
	mem::copy(out.ptr, self.readback.data(), self.bytes());
	return true;
}

<*
 Reusable dynamic buffers for GPU-direct `MeshPass.bake_texture()` calls.
 Owned by `MeshPass`, lazily allocated on first bake, and freed in `MeshPass.free`.
*>
struct TextureBaker
{
	vk::Memory frame;
	vk::Memory instance;
	vk::Memory draw;
	vk::Memory table;
	sz table_capacity;
	bool ready;
}

fn void? TextureBaker.ensure(&self, Gpu* gpu)
{
	if (self.ready) return;
	defer catch self.free();
	self.frame = gpu.create_dynamic(FrameBlock::size)!;
	self.instance = gpu.create_dynamic(Instance::size)!;
	self.draw = gpu.create_dynamic(DrawRecord::size)!;
	self.ready = true;
}

fn void TextureBaker.free(&self)
{
	if (self.frame.buffer != null) self.frame.free();
	if (self.instance.buffer != null) self.instance.free();
	if (self.draw.buffer != null) self.draw.free();
	if (self.table.buffer != null) self.table.free();
	*self = { };
}

<*
 Bakes one mesh's material directly into a live GPU `Texture` with zero CPU readback.

 Rasterizes the mesh in UV space into mip 0 of a new `R8G8B8A8_SRGB` image, builds its
 mipmap chain on the GPU in the same submission, and installs it into `Assets.textures`.

 @param request : "Mesh, material and world transform to bake"
 @param size : "Output resolution in texels a side (BAKE_SIZE_MIN..BAKE_SIZE_MAX)"
 @param mips : "True to generate a full GPU mipmap chain"
 @param clamp : "True to clamp sampling to edge (avoids UV seam wrap on baked chunks)"
 @require size >= BAKE_SIZE_MIN && size <= BAKE_SIZE_MAX : "Bake size out of range"
 @return "Installed texture slot index with 1 reference owned by the caller"
 @return? BAKE_NEEDS_A_DEVICE, BAKE_UNSUPPORTED_MESH, BAKE_PIPELINE_FAILED
*>
fn int? MeshPass.bake_texture(&self, BakeRequest request, uint size, bool mips = true, bool clamp = true)
{
	Gpu* gpu = self.assets.gpu;
	if (gpu == null) return BAKE_NEEDS_A_DEVICE~;

	self.assets.ensure_uploaded(request.asset, request.mesh);
	GpuMesh* mesh = self.assets.mesh(request.asset, request.mesh);
	if (mesh == null || !mesh.uploaded || !mesh.has_uvs || mesh.index_count < 3) return BAKE_UNSUPPORTED_MESH~;

	Material* material = self.material(request.material);
	if (material == null) return BAKE_PIPELINE_FAILED~;

	Target bake_target = BAKE_TARGET_DESC;
	MeshPipeline* pipeline = null;
	@pool()
	{
		if (material.scripted())
		{
			if (!@ok(validate_material(material.fragment, material.declared_uniforms, material.declared_textures, material.vertex)))
			{
				return BAKE_PIPELINE_FAILED~;
			}
			MeshPipeline*? made = self.pipelines.acquire(
				gpu,
				&bake_target,
				BAKE_STATE,
				ShaderPass.MESH_MATERIAL,
				body: material.fragment,
				uniforms: material.declared_uniforms,
				textures: material.declared_textures,
				vertex: material.vertex,
				bake: true
			);
			if (try made) pipeline = made;
		}
		else
		{
			MeshPipeline*? made = self.pipelines.acquire(
				gpu,
				&bake_target,
				BAKE_STATE,
				ShaderPass.MESH,
				bake: true
			);
			if (try made) pipeline = made;
		}
	};
	if (pipeline == null) return BAKE_PIPELINE_FAILED~;
	defer self.pipelines.release(gpu, pipeline);

	self.texture_baker.ensure(gpu)!;
	self.shadow_manager.atlas.ensure_compare(gpu)!;

	Vec3 eye = self.camera.eye();
	FrameBlock frame = {
		.view_projection = self.frame_view_projection,
		.lighting = { self.lighting.ambient, (float)self.lighting.count, 0, 0 },
		.live_poses = null,
		.light_view_projection = matrix::IDENTITY4{float},
		.shadow = { 0, 0, 0, 0 },
		.debug = { 0, 0, 0, 0 },
		.camera = { eye.x, eye.y, eye.z, 0 },
		.lights = null,
	};
	self.texture_baker.frame.upload(&frame, FrameBlock::size);

	Instance instance = {
		.model = request.model,
		.normal = request.normal,
		.color = { 1, 1, 1, 1 },
		.variant = request.variant,
		.pose = 0,
	};
	self.texture_baker.instance.upload(&instance, Instance::size);

	DrawRecord record = bake_draw_record(self, mesh, material);
	self.texture_baker.draw.upload(&record, DrawRecord::size);

	ulong table_address = 0;
	if (material.table.len > 0)
	{
		if (self.texture_baker.table_capacity < (sz)material.table.len)
		{
			vk::Memory grown = gpu.create_dynamic((sz)material.table.len)!;
			if (self.texture_baker.table.buffer != null) self.texture_baker.table.free();
			self.texture_baker.table = grown;
			self.texture_baker.table_capacity = (sz)material.table.len;
		}
		mem::copy(self.texture_baker.table.data(), material.table.ptr, material.table.len);
		table_address = self.texture_baker.table.address;
	}

	TextureFormat layout = rgba8(ColorSpace.SRGB);
	vk::Format format    = layout.vk();
	uint levels          = gpu.levels_for(size, size, layout, mips);

	Texture texture = {
		.width = size,
		.height = size,
		.levels = levels,
		.format = layout,
		.nearest = false,
		.clamp = clamp,
		.hash = 0,
	};
	texture.memory = gpu.create_device_image(
		format, size, size,
		IMAGE_USAGE_COLOR_ATTACHMENT_BIT | IMAGE_USAGE_TRANSFER_SRC_BIT
			| IMAGE_USAGE_TRANSFER_DST_BIT | IMAGE_USAGE_SAMPLED_BIT,
		levels
	)!;
	defer catch texture.memory.free();
	texture.image = texture.memory.image;

	vk::ImageView render_view = gpu.create_view_2d(texture.image, format, IMAGE_ASPECT_COLOR_BIT, 1)!;
	defer render_view.free(gpu.handle);

	gpu.handle.@single_time_command(queue: gpu.graphics ; vk::CommandBuffer cmd)
	{
		self.shadow_manager.atlas.record_blank(cmd);
		begin_bake_render(cmd, texture.image, render_view, { size, size });
		record_bake_draw(
			cmd, self, pipeline, material, mesh,
			self.texture_baker.frame.address,
			self.texture_baker.instance.address,
			self.texture_baker.draw.address,
			table_address
		);
		vk::cmdEndRendering(cmd);

		if (levels == 1)
		{
			vk::ImageMemoryBarrier2 to_shader = {
				...IMAGE_BARRIER,
				.image = texture.image,
				.srcStageMask = PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
				.srcAccessMask = ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
				.dstStageMask = PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT,
				.dstAccessMask = ACCESS_2_SHADER_READ_BIT,
				.oldLayout = IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
				.newLayout = IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
			};
			vk::cmdPipelineBarrier2(cmd, &&vk::dependencyInfo().setImageMemoryBarriers({ to_shader }));
		}
		else
		{
			vk::ImageMemoryBarrier2[2] prep = {
				{
					...IMAGE_BARRIER,
					.image = texture.image,
					.srcStageMask = PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
					.srcAccessMask = ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
					.dstStageMask = PIPELINE_STAGE_2_ALL_TRANSFER_BIT,
					.dstAccessMask = ACCESS_2_TRANSFER_READ_BIT,
					.oldLayout = IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
					.newLayout = IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
				},
				{
					...IMAGE_BARRIER,
					.image = texture.image,
					.srcStageMask = PIPELINE_STAGE_2_TOP_OF_PIPE_BIT,
					.srcAccessMask = (vk::AccessFlags2)0,
					.dstStageMask = PIPELINE_STAGE_2_ALL_TRANSFER_BIT,
					.dstAccessMask = ACCESS_2_TRANSFER_WRITE_BIT,
					.oldLayout = IMAGE_LAYOUT_UNDEFINED,
					.newLayout = IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
					.subresourceRange = { ...COLOR_LEVEL, .baseMipLevel = 1, .levelCount = levels - 1 },
				},
			};
			vk::cmdPipelineBarrier2(cmd, &&vk::dependencyInfo().setImageMemoryBarriers(prep[..]));
			record_generate_mips(cmd, texture.image, size, size, levels, level0_is_src: true);
		}
	}!;

	gpu.finish_texture(&texture, format, nearest: false, clamp: clamp)!;
	return self.assets.install_texture(gpu, texture);
}

<*
 Spreads the baked colour into the texels no triangle covered.

 A two-pass chamfer sweep rather than a flood: forward over the image carrying
 each texel's distance to the nearest written one, then backward doing the same
 from the other side. Two linear passes fill the whole image, which is what makes
 this affordable at one bake per mesh — a repeated 3x3 spread would need a pass
 per texel of gap and is where the obvious implementation of this becomes the
 slowest thing in an export.

 The distances are approximate, in the way every chamfer transform's are, and it
 does not matter at all: what is wanted is a plausible colour where there was
 none, not the exactly nearest one.

 **Only the colour moves.** The alpha stays where the rasteriser left it, so a
 body that discards still has its shape and what this fills is the colour
 *underneath* the cut — which is exactly what stops a filtered edge from fringing
 dark.

 @require texels.len >= (sz)self.size * (sz)self.size * 4
*>
fn void MaterialBaker.dilate(&self, char[] texels)
{
	uint size = self.size;
	sz count  = (sz)size * (sz)size;
	if (self.spread.len < count) return;

	for (sz i = 0; i < count; i++)
	{
		self.spread[i] = texels[i * 4 + 3] >= 128 ? 0 : uint::max;
	}
	chamfer_dilate(texels, size, 4, 3, self.spread);
}

<*
 Two-pass chamfer sweep over a square image whose `spread` array is already
 seeded with `0` for covered texels and `uint::max` for empty ones.
 Copies the first `color_bytes` of each `texel_bytes`-wide texel without
 touching its alpha channel.
*>
fn void chamfer_dilate(char[] texels, uint size, sz texel_bytes, sz color_bytes, uint[] spread)
{
	for (uint y = 0; y < size; y++)
	{
		for (uint x = 0; x < size; x++)
		{
			chamfer_reach(texels, size, texel_bytes, color_bytes, spread, x, y, x - 1, y);
			chamfer_reach(texels, size, texel_bytes, color_bytes, spread, x, y, x, y - 1);
			chamfer_reach(texels, size, texel_bytes, color_bytes, spread, x, y, x - 1, y - 1);
			chamfer_reach(texels, size, texel_bytes, color_bytes, spread, x, y, x + 1, y - 1);
		}
	}
	for (uint y = size; y > 0; y--)
	{
		for (uint x = size; x > 0; x--)
		{
			chamfer_reach(texels, size, texel_bytes, color_bytes, spread, x - 1, y - 1, x, y - 1);
			chamfer_reach(texels, size, texel_bytes, color_bytes, spread, x - 1, y - 1, x - 1, y);
			chamfer_reach(texels, size, texel_bytes, color_bytes, spread, x - 1, y - 1, x, y);
			chamfer_reach(texels, size, texel_bytes, color_bytes, spread, x - 1, y - 1, x - 2, y);
		}
	}
}

fn void chamfer_reach(char[] texels, uint size, sz texel_bytes, sz color_bytes, uint[] spread,
	uint x, uint y, uint fx, uint fy) @local
{
	if (x >= size || y >= size || fx >= size || fy >= size) return;

	sz to   = (sz)y * (sz)size + (sz)x;
	sz from = (sz)fy * (sz)size + (sz)fx;
	if (spread[from] == uint::max) return;

	uint reached = spread[from] + 1;
	if (reached >= spread[to]) return;

	spread[to] = reached;
	sz dst = to * texel_bytes;
	sz src = from * texel_bytes;
	texels[dst : color_bytes] = texels[src : color_bytes];
}
