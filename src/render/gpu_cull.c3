<*
 GPU compute culling pass (`shaders/cull_clusters.shady` and `shaders/cull_instances.shady`).

 Runs during `MeshPass.prepare` before the render pass opens:
 - Large opaque single-instance meshes (`cluster_count >= 4`, no custom vertex body)
   cull 64-triangle spatial clusters against stereo frustums, `CullVolume`, stereo
   normal cones (FrontSide), and the uploaded 128x64 software occlusion Hi-Z pyramid,
   compacting surviving indices into a per-slot uint32 index buffer.
 - Instanced rigid buckets using `material.cullDensity < 1` cull and compact surviving
   `Instance` records on the GPU before vertex shading.

 Both paths emit standard Vulkan 1.0 `VkDrawIndexedIndirectCommand` entries drawn with
 `vkCmdDrawIndexedIndirect` in both the colour pass and depth prepass.
*>
module three;

import std::collections::list;
import std::io;
import std::math;
import std::math::vector;
import std::math::matrix;
import vk;

const uint CULL_CLUSTER_SHORT_INDICES = 1;
const uint CULL_CLUSTER_BACKFACE      = 2;
const uint CULL_CLUSTER_SKIP_OCC      = 4;

const uint CULL_INST_SKIP_OCC         = 1;
const uint CULL_INST_TILE_DENSITY     = 2;
const uint CULL_INST_USE_DENSITY      = 4;

const uint GPU_CLUSTER_CULL_MIN       = 4;

enum GpuCullKind : char
{
	NONE,
	CLUSTERS,
	INSTANCES,
}

struct BucketCull
{
	GpuCullKind kind;
	uint indirect_index;
	uint index_offset;
	ulong instance_address;
}

struct GpuCull
{
	SkinPipeline cluster_pipeline;
	SkinPipeline instance_pipeline;
	vk::Memory[MAX_FRAMES_IN_FLIGHT] frame_buffers;
	vk::Memory[MAX_FRAMES_IN_FLIGHT] occ_buffers;
	vk::Memory[MAX_FRAMES_IN_FLIGHT] indirect_buffers;
	sz[MAX_FRAMES_IN_FLIGHT] indirect_capacity;
	vk::Memory[MAX_FRAMES_IN_FLIGHT] index_buffers;
	sz[MAX_FRAMES_IN_FLIGHT] index_capacity;
	vk::Memory[MAX_FRAMES_IN_FLIGHT] instance_buffers;
	sz[MAX_FRAMES_IN_FLIGHT] instance_capacity;
	vk::Memory[MAX_FRAMES_IN_FLIGHT] counter_buffers;
	bool[MAX_FRAMES_IN_FLIGHT] slot_dispatched;
	List{BucketCull} buckets;
	bool active;
	bool barrier_pending;
	uint clusters_culled_last;
	uint instances_culled_last;
	uint indirect_draws;
}

fn void GpuCull.init(&self)
{
	self.buckets.init(mem, INITIAL_INSTANCES);
}

fn void GpuCull.free(&self, Gpu* gpu)
{
	for (uint i = 0; i < MAX_FRAMES_IN_FLIGHT; i++)
	{
		if (self.frame_buffers[i].buffer != null) self.frame_buffers[i].free();
		if (self.occ_buffers[i].buffer != null) self.occ_buffers[i].free();
		if (self.indirect_buffers[i].buffer != null) self.indirect_buffers[i].free();
		if (self.index_buffers[i].buffer != null) self.index_buffers[i].free();
		if (self.instance_buffers[i].buffer != null) self.instance_buffers[i].free();
		if (self.counter_buffers[i].buffer != null) self.counter_buffers[i].free();
		self.indirect_capacity[i] = 0;
		self.index_capacity[i] = 0;
		self.instance_capacity[i] = 0;
	}
	if (gpu != null)
	{
		self.cluster_pipeline.free(gpu);
		self.instance_pipeline.free(gpu);
	}
	self.buckets.free();
	*self = { };
}

fn void compute_to_indirect_barrier(vk::CommandBuffer cmd) @local
{
	vk::MemoryBarrier2 barrier = {
		.sType = STRUCTURE_TYPE_MEMORY_BARRIER_2,
		.srcStageMask = PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
		.srcAccessMask = ACCESS_2_SHADER_STORAGE_WRITE_BIT,
		.dstStageMask = PIPELINE_STAGE_2_DRAW_INDIRECT_BIT
			| PIPELINE_STAGE_2_INDEX_INPUT_BIT
			| PIPELINE_STAGE_2_VERTEX_SHADER_BIT,
		.dstAccessMask = ACCESS_2_INDIRECT_COMMAND_READ_BIT
			| ACCESS_2_INDEX_READ_BIT
			| ACCESS_2_SHADER_STORAGE_READ_BIT,
	};
	vk::cmdPipelineBarrier2(cmd, &&vk::dependencyInfo().setMemoryBarriers({ barrier }));
}

fn void? grow_indirect_buffer(Gpu* gpu, vk::Memory* buffer, sz* capacity, sz needed) @local
{
	if (*capacity >= needed) return;
	sz grown = *capacity > 0 ? *capacity : INITIAL_INSTANCES;
	while (grown < needed) grown *= 2;
	vk::Memory made = gpu.create_indirect_dynamic(grown * vk::DrawIndexedIndirectCommand::size)!;
	if (buffer.buffer != null) buffer.free();
	*buffer = made;
	*capacity = grown;
}

fn void? grow_index_buffer(Gpu* gpu, vk::Memory* buffer, sz* capacity, sz needed) @local
{
	if (*capacity >= needed) return;
	sz grown = *capacity > 0 ? *capacity : 4096;
	while (grown < needed) grown *= 2;
	vk::Memory made = gpu.create_index_storage(grown * uint::size)!;
	if (buffer.buffer != null) buffer.free();
	*buffer = made;
	*capacity = grown;
}

fn void pack_frustum_planes(Matrix4f vp, Vec4[6]* dst) @local
{
	Frustum f = frustum_of(vp);
	for (uint i = 0; i < 6; i++)
	{
		(*dst)[i] = { f.planes[i].normal.x, f.planes[i].normal.y, f.planes[i].normal.z, f.planes[i].distance };
	}
}

<*
 Plans and dispatches GPU compute cluster and instance culling for this frame slot.
 Must be called in `MeshPass.prepare` after `build_draw_records` and before any render pass opens.
*>
fn void? MeshPass.record_gpu_cull(&self, Gpu* gpu, vk::CommandBuffer cmd, uint slot)
{
	self.gpu_cull.buckets.clear();
	self.gpu_cull.active = false;
	self.gpu_cull.barrier_pending = false;
	self.gpu_cull.indirect_draws = 0;

	bool had_dispatches = self.gpu_cull.slot_dispatched[slot];
	self.gpu_cull.slot_dispatched[slot] = false;

	// Read back previous completed submission's GPU cull counters from this waited slot (zero stall).
	if (had_dispatches && self.scene != null && self.scene.cull && self.scene.gpu_culling
		&& self.gpu_cull.counter_buffers[slot].buffer != null
		&& self.gpu_cull.counter_buffers[slot].data() != null)
	{
		uint* prev = (uint*)self.gpu_cull.counter_buffers[slot].data();
		self.gpu_cull.clusters_culled_last = prev[0];
		self.gpu_cull.instances_culled_last = prev[1];
	}
	else
	{
		self.gpu_cull.clusters_culled_last = 0;
		self.gpu_cull.instances_culled_last = 0;
	}

	if (self.scene == null || !self.scene.cull || !self.scene.gpu_culling) return;
	// Non-multiview multi-camera views render the same buckets from unrelated viewpoints.
	if (!self.multiview && self.prepared_views.len() > 0) return;

	uint indirect_count = 0;
	sz total_indices = 0;
	sz total_instances = 0;
	bool any_cluster = false;
	bool any_instance = false;

	@pool()
	{
		sz[] inst_offsets = alloc::new_array(tmem, sz, self.scene.buckets.len());

		foreach (i, bucket : self.scene.buckets)
		{
			BucketCull bc = { .kind = NONE };
			uint at = i < self.draw_indices.len() ? self.draw_indices[i] : NOT_DRAWN;
			if (at != NOT_DRAWN && bucket.visible > 0 && bucket.material != LINE_MATERIAL)
			{
				GpuMesh* mesh = self.assets.mesh(bucket.asset, bucket.mesh);
				Material* material = self.material(bucket.material);
				bool is_soft = i < self.soft_offsets.len() && self.soft_offsets[i] != NOT_SOFT;
				bool is_preskinned = i < self.posed_offsets.len() && self.posed_offsets[i] != NOT_PRESKINNED;
				if (mesh != null && material != null && !mesh.has_skin && mesh.morph_targets == 0
					&& !is_soft && !is_preskinned)
				{
					if (material.blend == BlendMode.NONE && bucket.visible == 1
						&& mesh.cluster_count >= GPU_CLUSTER_CULL_MIN
						&& mesh.clusters.buffer != null && material.vertex.len == 0)
					{
						bc.kind = CLUSTERS;
						bc.indirect_index = indirect_count++;
						bc.index_offset = (uint)total_indices;
						total_indices += mesh.index_count;
						any_cluster = true;
					}
					else if (material.blend != BlendMode.ALPHA && material.cull_density() < 1.0f)
					{
						bc.kind = INSTANCES;
						bc.indirect_index = indirect_count++;
						inst_offsets[i] = total_instances;
						total_instances += bucket.visible;
						any_instance = true;
					}
				}
			}
			self.gpu_cull.buckets.push(bc);
		}

		if (indirect_count == 0) return;

		if (any_cluster && !self.gpu_cull.cluster_pipeline.ready)
		{
			ShaderModule mod = compile_shader(ShaderPass.CULL_CLUSTERS)!;
			defer mod.free();
			if (!mod.ok)
			{
				@advise("three: cluster cull shader: %s", mod.diagnostic);
				return SHADER_MISSING_ENTRY_POINT~;
			}
			self.gpu_cull.cluster_pipeline.init_cull_clusters(gpu, &mod)!;
		}
		if (any_instance && !self.gpu_cull.instance_pipeline.ready)
		{
			ShaderModule mod = compile_shader(ShaderPass.CULL_INSTANCES)!;
			defer mod.free();
			if (!mod.ok)
			{
				@advise("three: instance cull shader: %s", mod.diagnostic);
				return SHADER_MISSING_ENTRY_POINT~;
			}
			self.gpu_cull.instance_pipeline.init_cull_instances(gpu, &mod)!;
		}

		if (self.gpu_cull.frame_buffers[slot].buffer == null)
		{
			self.gpu_cull.frame_buffers[slot] = gpu.create_dynamic(CullFrame::size)!;
		}
		if (self.gpu_cull.counter_buffers[slot].buffer == null)
		{
			self.gpu_cull.counter_buffers[slot] = gpu.create_dynamic(uint::size * 2)!;
		}
		uint[2] zeroes = { 0, 0 };
		self.gpu_cull.counter_buffers[slot].upload(&zeroes, uint::size * 2);

		grow_indirect_buffer(gpu, &self.gpu_cull.indirect_buffers[slot], &self.gpu_cull.indirect_capacity[slot],
			indirect_count)!;
		if (total_indices > 0)
		{
			grow_index_buffer(gpu, &self.gpu_cull.index_buffers[slot], &self.gpu_cull.index_capacity[slot],
				total_indices)!;
		}
		if (total_instances > 0)
		{
			gpu.grow_slot_buffer(&self.gpu_cull.instance_buffers[slot], &self.gpu_cull.instance_capacity[slot],
				total_instances, INITIAL_INSTANCES, Instance::size, device_local: true)!;
			ulong base_inst = self.gpu_cull.instance_buffers[slot].address;
			foreach (i, &bc : self.gpu_cull.buckets)
			{
				if (bc.kind == INSTANCES)
				{
					bc.instance_address = base_inst + (ulong)inst_offsets[i] * Instance::size;
				}
			}
		}

		// Upload software occluder pyramid (~43 KB per view) when active this frame.
		ulong occ_addr = 0;
		uint occ_views = 0;
		OcclusionBuffer* occ = self.scene.occlusion;
		if (occ != null && occ.rasterized_occluders > 0 && occ.view_count > 0)
		{
			if (self.gpu_cull.occ_buffers[slot].buffer == null)
			{
				self.gpu_cull.occ_buffers[slot] = gpu.create_dynamic(
					(sz)OCC_MAX_VIEWS * OCC_TOTAL_TEXELS * float::size)!;
			}
			sz occ_bytes = (sz)occ.view_count * OCC_TOTAL_TEXELS * float::size;
			self.gpu_cull.occ_buffers[slot].upload(&occ.pyramid[0], occ_bytes);
			occ_addr = self.gpu_cull.occ_buffers[slot].address;
			occ_views = occ.view_count;
		}

		CullFrame cf = {
			.vp0 = self.frame_view_projection,
			.occ_pyramid = (float*)occ_addr,
			.view_count = 1,
			.occ_view_count = occ_views,
		};
		Vec3 eye0 = self.camera.eye();
		cf.eye0 = { eye0.x, eye0.y, eye0.z, 0.0f };
		pack_frustum_planes(self.frame_view_projection, &cf.planes0);

		if (self.multiview && self.prepared_views.len() >= 1)
		{
			cf.view_count = 2;
			cf.vp1 = self.prepared_views[0].view_projection;
			Vec3 eye1 = self.prepared_views[0].camera.eye();
			cf.eye1 = { eye1.x, eye1.y, eye1.z, 0.0f };
			pack_frustum_planes(cf.vp1, &cf.planes1);
		}

		if (self.scene.cull_volume_count > 0)
		{
			for (sz v = 0; v < MAX_CULL_VOLUMES; v++)
			{
				CullVolume* src = &self.scene.cull_volumes[v];
				if (src.shape == NONE) continue;
				Vec3 center = src.center;
				float radius = src.radius;
				float y_min = src.y_min;
				float y_max = src.y_max;
				if (src.local_space)
				{
					Node* root = self.scene.node(src.root);
					if (root == null) continue;
					center = transform_point(root.world, src.center);
					Vec3 col_x = { root.world.m[0], root.world.m[1], root.world.m[2] };
					Vec3 col_y = { root.world.m[4], root.world.m[5], root.world.m[6] };
					Vec3 col_z = { root.world.m[8], root.world.m[9], root.world.m[10] };
					float sx = col_x.length();
					float sy = col_y.length();
					float sz_len = col_z.length();
					float scale_r = src.shape == CYLINDER
						? math::max(sx, sz_len)
						: math::max(sx, math::max(sy, sz_len));
					radius = src.radius * scale_r;
					if (y_min > -1e29f) y_min = transform_point(root.world, { src.center.x, y_min, src.center.z }).y;
					if (y_max < 1e29f) y_max = transform_point(root.world, { src.center.x, y_max, src.center.z }).y;
					if (src.y_min <= src.y_max && y_min > y_max) @swap(y_min, y_max);
				}
				cf.vol_center[v] = { center.x, center.y, center.z, radius * radius };
				cf.vol_params[v] = { src.shape == SPHERE ? 1.0f : 2.0f, y_min, y_max, 0.0f };
			}
		}
		self.gpu_cull.frame_buffers[slot].upload(&cf, CullFrame::size);

		vk::DrawIndexedIndirectCommand* cmds = (vk::DrawIndexedIndirectCommand*)self.gpu_cull.indirect_buffers[slot].data();
		foreach (i, bucket : self.scene.buckets)
		{
			BucketCull bc = self.gpu_cull.buckets[i];
			if (bc.kind == NONE) continue;
			GpuMesh* mesh = self.assets.mesh(bucket.asset, bucket.mesh);
			if (bc.kind == CLUSTERS)
			{
				cmds[bc.indirect_index] = {
					.indexCount = 0,
					.instanceCount = 1,
					.firstIndex = bc.index_offset,
					.vertexOffset = 0,
					.firstInstance = 0,
				};
			}
			else
			{
				cmds[bc.indirect_index] = {
					.indexCount = mesh.index_count,
					.instanceCount = 0,
					.firstIndex = 0,
					.vertexOffset = 0,
					.firstInstance = 0,
				};
			}
		}

		ulong frame_addr = self.gpu_cull.frame_buffers[slot].address;
		ulong indirect_base = self.gpu_cull.indirect_buffers[slot].address;
		ulong counter_base = self.gpu_cull.counter_buffers[slot].address;

		if (any_cluster)
		{
			ulong index_base = self.gpu_cull.index_buffers[slot].address;
			vk::cmdBindPipeline(cmd, PIPELINE_BIND_POINT_COMPUTE, self.gpu_cull.cluster_pipeline.handle);
			foreach (i, bucket : self.scene.buckets)
			{
				BucketCull bc = self.gpu_cull.buckets[i];
				if (bc.kind != CLUSTERS) continue;
				GpuMesh* mesh = self.assets.mesh(bucket.asset, bucket.mesh);
				Material* material = self.material(bucket.material);
				uint flags = 0;
				if (mesh.short_indices) flags |= CULL_CLUSTER_SHORT_INDICES;
				if (material.cull == CULL_MODE_BACK_BIT && !bucket.flipped_winding) flags |= CULL_CLUSTER_BACKFACE;
				if (bucket.has_occluder) flags |= CULL_CLUSTER_SKIP_OCC;

				CullClusterPush push = {
					.frame = (CullFrame*)frame_addr,
					.clusters = (MeshCluster*)mesh.clusters.address,
					.src_indices = (uint*)mesh.indices.address,
					.dst_indices = (uint*)(index_base + (ulong)bc.index_offset * uint::size),
					.indirect_cmd = (uint*)(indirect_base + (ulong)bc.indirect_index * vk::DrawIndexedIndirectCommand::size),
					.instance = (Instance*)(self.instance_address + (ulong)bucket.first * Instance::size),
					.culled_counter = (uint*)counter_base,
					.cluster_count = mesh.cluster_count,
					.flags = flags,
					.vol_slot = (uint)bucket.cull_volume,
					.margin = material.bounds,
				};
				vk::cmdPushConstants(cmd, self.gpu_cull.cluster_pipeline.layout, SHADER_STAGE_COMPUTE_BIT, 0,
					self.gpu_cull.cluster_pipeline.shader.push_size, &push);
				vk::cmdDispatch(cmd, mesh.cluster_count, 1, 1);
			}
		}

		if (any_instance)
		{
			vk::cmdBindPipeline(cmd, PIPELINE_BIND_POINT_COMPUTE, self.gpu_cull.instance_pipeline.handle);
			foreach (i, bucket : self.scene.buckets)
			{
				BucketCull bc = self.gpu_cull.buckets[i];
				if (bc.kind != INSTANCES) continue;
				GpuMesh* mesh = self.assets.mesh(bucket.asset, bucket.mesh);
				Material* material = self.material(bucket.material);

				float[4] sphere = mesh.bounding_sphere;
				if (sphere[3] <= 0.0f)
				{
					Vec3 c = (mesh.bounds.min + mesh.bounds.max) * 0.5f;
					float r = 0.5f * (mesh.bounds.max - mesh.bounds.min).length();
					sphere = { c.x, c.y, c.z, r };
				}
				sphere[3] += material.bounds;

				uint flags = CULL_INST_USE_DENSITY;
				if (bucket.has_occluder) flags |= CULL_INST_SKIP_OCC;
				if (material.cull_density_anchored) flags |= CULL_INST_TILE_DENSITY;

				CullInstancePush push = {
					.frame = (CullFrame*)frame_addr,
					.src_instances = (Instance*)(self.instance_address + (ulong)bucket.first * Instance::size),
					.dst_instances = (Instance*)bc.instance_address,
					.indirect_cmd = (uint*)(indirect_base + (ulong)bc.indirect_index * vk::DrawIndexedIndirectCommand::size),
					.culled_counter = (uint*)(counter_base + uint::size),
					.local_sphere = sphere,
					.density_params = {
						material.cull_density(),
						material.cull_density_pos[0],
						material.cull_density_pos[2],
						0.0f,
					},
					.map_turn = {
						material.cull_density_turn[0],
						material.cull_density_turn[1],
						material.cull_density_turn[2],
						material.cull_density_pos[1],
					},
					.instance_count = bucket.visible,
					.flags = flags,
					.vol_slot = (uint)bucket.cull_volume,
				};
				vk::cmdPushConstants(cmd, self.gpu_cull.instance_pipeline.layout, SHADER_STAGE_COMPUTE_BIT, 0,
					self.gpu_cull.instance_pipeline.shader.push_size, &push);
				uint groups = (bucket.visible + 63) / 64;
				vk::cmdDispatch(cmd, groups, 1, 1);
			}
		}

		self.gpu_cull.active = true;
		self.gpu_cull.barrier_pending = true;
		self.gpu_cull.slot_dispatched[slot] = true;
		self.gpu_cull.indirect_draws = indirect_count;
	};
}

<*
 Emits the compute-to-indirect/index/vertex barrier for GPU culling right before
 the first pass that consumes its buffers (depth prepass or main scene pass), so
 shadow and AO passes can overlap with compute culling without stalling.
*>
fn void MeshPass.record_gpu_cull_barrier(&self, vk::CommandBuffer cmd)
{
	if (!self.gpu_cull.barrier_pending) return;
	compute_to_indirect_barrier(cmd);
	self.gpu_cull.barrier_pending = false;
}
