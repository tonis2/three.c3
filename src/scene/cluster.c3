<*
 Spatial meshlet/cluster builder for GPU compute sub-object culling.

 Reorders a mesh's triangle index stream by 30-bit Morton code on triangle centroids
 and partitions consecutive 64-triangle runs into `MeshCluster` records holding a
 conservative local bounding sphere and normal cone. Small meshes (fewer than
 `MESH_CLUSTER_MIN_TRIS` triangles) skip clustering completely.
*>
module three;

import std::math;
import std::math::vector;
import std::sort;
import collision;

const uint MESH_CLUSTER_TRIS = 64;
const uint MESH_CLUSTER_MIN_TRIS = 192;

<*
 One 64-triangle spatial cluster of a mesh, walked by `abi.c3` into GPU culling shaders.
 48 bytes, 16-byte aligned.
*>
struct MeshCluster
{
	// Local bounding sphere: xyz center, w radius.
	float[4] sphere;
	// Conservative outward normal cone: xyz unit axis, w cutoff = sin(half_angle) (>= 1.0 disables backface cull).
	float[4] cone;
	// Start index and index count (<= 3 * MESH_CLUSTER_TRIS) in the mesh's cluster-ordered index stream.
	uint first_index;
	uint index_count;
	uint _pad0;
	uint _pad1;
}

$assert MeshCluster::size == 48 : "MeshCluster moved off its pinned 48-byte layout";

struct TriKey @local
{
	uint code;
	uint tri;
}

fn uint expand_bits_10(uint v) @local @inline
{
	v = (v | (v << 16)) & 0x030000ffu;
	v = (v | (v << 8)) & 0x0300f00fu;
	v = (v | (v << 4)) & 0x030c30c3u;
	v = (v | (v << 2)) & 0x09249249u;
	return v;
}

fn uint morton3d_10(uint x, uint y, uint z) @local @inline
{
	return expand_bits_10(x) | (expand_bits_10(y) << 1) | (expand_bits_10(z) << 2);
}

<*
 Computes a tight conservative local bounding sphere `{ cx, cy, cz, r }` around `positions`
 using Ritter's algorithm seeded from 7 extreme axis/diagonal pairs, taking the tightest
 enclosing sphere among the Ritter, AABB-center, and centroid candidates.

 @param positions : "Mesh-local vertex positions"
 @return "Conservative bounding sphere `{ cx, cy, cz, r }` enclosing all positions"
*>
fn float[4] compute_bounding_sphere(Vec3[] positions)
{
	if (positions.len == 0) return { 0, 0, 0, 0 };
	if (positions.len == 1) return { positions[0].x, positions[0].y, positions[0].z, 0.0f };

	// 7 direction pairs (3 principal axes + 4 cube diagonals) for a tight initial Ritter diameter.
	Vec3[7] min_pt;
	Vec3[7] max_pt;
	float[7] min_d;
	float[7] max_d;
	Vec3 p0 = positions[0];
	float[7] d0 = {
		p0.x,
		p0.y,
		p0.z,
		p0.x + p0.y + p0.z,
		p0.x + p0.y - p0.z,
		p0.x - p0.y + p0.z,
		p0.x - p0.y - p0.z,
	};
	for (uint k = 0; k < 7; k++)
	{
		min_pt[k] = p0;
		max_pt[k] = p0;
		min_d[k] = d0[k];
		max_d[k] = d0[k];
	}
	Vec3 sum = p0;

	foreach (p : positions[1..])
	{
		sum = sum + p;
		float[7] dk = {
			p.x,
			p.y,
			p.z,
			p.x + p.y + p.z,
			p.x + p.y - p.z,
			p.x - p.y + p.z,
			p.x - p.y - p.z,
		};
		for (uint k = 0; k < 7; k++)
		{
			if (dk[k] < min_d[k])
			{
				min_d[k] = dk[k];
				min_pt[k] = p;
			}
			if (dk[k] > max_d[k])
			{
				max_d[k] = dk[k];
				max_pt[k] = p;
			}
		}
	}

	Vec3 pair_a = min_pt[0];
	Vec3 pair_b = max_pt[0];
	float best_span_sq = -1.0f;
	for (uint k = 0; k < 7; k++)
	{
		Vec3 diff = max_pt[k] - min_pt[k];
		float span_sq = diff.dot(diff);
		if (span_sq > best_span_sq)
		{
			best_span_sq = span_sq;
			pair_a = min_pt[k];
			pair_b = max_pt[k];
		}
	}

	Vec3 center = (pair_a + pair_b) * 0.5f;
	float radius = math::sqrt(math::max(0.0f, best_span_sq)) * 0.5f;
	float r_sq = radius * radius;

	// Ritter growth pass: shift center and grow radius minimally to enclose every vertex.
	foreach (p : positions)
	{
		Vec3 d = p - center;
		float d_sq = d.dot(d);
		if (d_sq > r_sq)
		{
			float dist = math::sqrt(d_sq);
			float new_r = (radius + dist) * 0.5f;
			float shift = (new_r - radius) / dist;
			center = center + d * shift;
			radius = new_r;
			r_sq = radius * radius;
		}
	}

	// Verify exact max distance across Ritter, AABB-center, and centroid so the sphere
	// is strictly conservative and never looser than the AABB sphere.
	Vec3 aabb_center = {
		(min_d[0] + max_d[0]) * 0.5f,
		(min_d[1] + max_d[1]) * 0.5f,
		(min_d[2] + max_d[2]) * 0.5f,
	};
	Vec3 mean_center = sum * (1.0f / (float)positions.len);

	float ritter_max_sq = 0.0f;
	float aabb_max_sq = 0.0f;
	float mean_max_sq = 0.0f;
	foreach (p : positions)
	{
		Vec3 dr = p - center;
		float dr_sq = dr.dot(dr);
		if (dr_sq > ritter_max_sq) ritter_max_sq = dr_sq;

		Vec3 da = p - aabb_center;
		float da_sq = da.dot(da);
		if (da_sq > aabb_max_sq) aabb_max_sq = da_sq;

		Vec3 dm = p - mean_center;
		float dm_sq = dm.dot(dm);
		if (dm_sq > mean_max_sq) mean_max_sq = dm_sq;
	}

	Vec3 best_c = center;
	float best_r_sq = ritter_max_sq;
	if (aabb_max_sq < best_r_sq)
	{
		best_c = aabb_center;
		best_r_sq = aabb_max_sq;
	}
	if (mean_max_sq < best_r_sq)
	{
		best_c = mean_center;
		best_r_sq = mean_max_sq;
	}

	float final_r = math::sqrt(best_r_sq);
	if (final_r > 0.0f) final_r += final_r * 1e-6f;
	return { best_c.x, best_c.y, best_c.z, final_r };
}

<*
 Reorders `indices` in-place by 30-bit Morton spatial order and fills `out_clusters`
 with conservative 64-triangle bounding spheres and normal cones.

 @param positions : "Mesh-local vertex positions"
 @param [inout] indices : "Triangle index stream (length must be a multiple of 3), reordered in-place"
 @param [out] out_clusters : "Allocated with `allocator` to hold the generated clusters"
 @return "Number of clusters generated (0 when mesh is below `MESH_CLUSTER_MIN_TRIS`)"
*>
fn uint build_mesh_clusters(Vec3[] positions, uint[] indices, MeshCluster[]* out_clusters, Allocator allocator = tmem)
{
	*out_clusters = { };
	if (positions.len == 0 || indices.len < (sz)MESH_CLUSTER_MIN_TRIS * 3 || indices.len % 3 != 0)
	{
		return 0;
	}

	sz tri_count = indices.len / 3;
	Vec3 lo = positions[0];
	Vec3 hi = positions[0];
	foreach (p : positions[1..])
	{
		if (p.x < lo.x) lo.x = p.x;
		if (p.y < lo.y) lo.y = p.y;
		if (p.z < lo.z) lo.z = p.z;
		if (p.x > hi.x) hi.x = p.x;
		if (p.y > hi.y) hi.y = p.y;
		if (p.z > hi.z) hi.z = p.z;
	}
	Vec3 extent = hi - lo;
	Vec3 inv_ext = {
		extent.x > 1e-6f ? 1023.0f / extent.x : 0.0f,
		extent.y > 1e-6f ? 1023.0f / extent.y : 0.0f,
		extent.z > 1e-6f ? 1023.0f / extent.z : 0.0f,
	};

	uint cluster_count = (uint)((tri_count + MESH_CLUSTER_TRIS - 1) / MESH_CLUSTER_TRIS);
	MeshCluster[] clusters = alloc::new_array(allocator, MeshCluster, cluster_count);

	@pool()
	{
		TriKey[] keys = alloc::new_array(tmem, TriKey, tri_count);
		uint[] sorted_idx = alloc::new_array(tmem, uint, indices.len);

		for (sz t = 0; t < tri_count; t++)
		{
			uint i0 = indices[t * 3];
			uint i1 = indices[t * 3 + 1];
			uint i2 = indices[t * 3 + 2];
			Vec3 c = (i0 < positions.len && i1 < positions.len && i2 < positions.len)
				? (positions[i0] + positions[i1] + positions[i2]) * (1.0f / 3.0f)
				: lo;
			uint qx = (uint)math::clamp((int)((c.x - lo.x) * inv_ext.x), 0, 1023);
			uint qy = (uint)math::clamp((int)((c.y - lo.y) * inv_ext.y), 0, 1023);
			uint qz = (uint)math::clamp((int)((c.z - lo.z) * inv_ext.z), 0, 1023);
			keys[t] = { .code = morton3d_10(qx, qy, qz), .tri = (uint)t };
		}

		sort::mergesort(keys, fn int (TriKey a, TriKey b)
		{
			if (a.code < b.code) return -1;
			if (a.code > b.code) return 1;
			if (a.tri < b.tri) return -1;
			if (a.tri > b.tri) return 1;
			return 0;
		});

		for (sz t = 0; t < tri_count; t++)
		{
			sz src = (sz)keys[t].tri * 3;
			sorted_idx[t * 3] = indices[src];
			sorted_idx[t * 3 + 1] = indices[src + 1];
			sorted_idx[t * 3 + 2] = indices[src + 2];
		}
		indices[..] = sorted_idx[..];

		for (uint c = 0; c < cluster_count; c++)
		{
			sz tri_start = (sz)c * MESH_CLUSTER_TRIS;
			sz tri_end = math::min(tri_start + MESH_CLUSTER_TRIS, tri_count);

			Vec3[MESH_CLUSTER_TRIS * 3] cluster_verts;
			sz vert_count = 0;
			Vec3 norm_sum = { 0, 0, 0 };
			uint valid_norms = 0;

			for (sz t = tri_start; t < tri_end; t++)
			{
				uint i0 = indices[t * 3];
				uint i1 = indices[t * 3 + 1];
				uint i2 = indices[t * 3 + 2];
				if (i0 >= positions.len || i1 >= positions.len || i2 >= positions.len) continue;
				Vec3 p0 = positions[i0];
				Vec3 p1 = positions[i1];
				Vec3 p2 = positions[i2];
				cluster_verts[vert_count++] = p0;
				cluster_verts[vert_count++] = p1;
				cluster_verts[vert_count++] = p2;
				Vec3 n = (p1 - p0).cross(p2 - p0);
				float nlen = n.length();
				if (nlen > 1e-7f)
				{
					norm_sum = norm_sum + (n * (1.0f / nlen));
					valid_norms++;
				}
			}

			float[4] sphere = compute_bounding_sphere(cluster_verts[:vert_count]);

			float[4] cone = { 0.0f, 1.0f, 0.0f, 1.0f };
			float axis_len = norm_sum.length();
			if (valid_norms > 0 && axis_len > 1e-4f)
			{
				Vec3 axis = norm_sum * (1.0f / axis_len);
				float min_dot = 1.0f;
				for (sz t = tri_start; t < tri_end; t++)
				{
					uint i0 = indices[t * 3];
					uint i1 = indices[t * 3 + 1];
					uint i2 = indices[t * 3 + 2];
					if (i0 >= positions.len || i1 >= positions.len || i2 >= positions.len) continue;
					Vec3 n = (positions[i1] - positions[i0]).cross(positions[i2] - positions[i0]);
					float nlen = n.length();
					if (nlen > 1e-7f)
					{
						float d = (n * (1.0f / nlen)).dot(axis);
						if (d < min_dot) min_dot = d;
					}
				}
				if (min_dot > 0.05f)
				{
					float sin_half = math::sqrt(math::max(0.0f, 1.0f - min_dot * min_dot));
					cone = { axis.x, axis.y, axis.z, sin_half < 0.99f ? sin_half : 1.0f };
				}
			}

			clusters[c] = {
				.sphere = sphere,
				.cone = cone,
				.first_index = (uint)(tri_start * 3),
				.index_count = (uint)((tri_end - tri_start) * 3),
			};
		}
	};

	*out_clusters = clusters;
	return cluster_count;
}
