<*
 Stereo-safe conservative software occlusion buffer (128x64 + 7-level max-depth Hi-Z pyramid).

 Rasterizes explicitly marked solid occluders (boxes or low-poly meshes) on the CPU without
 flushing tile depth out of mobile GPU GMEM. Triangles are rasterized at pixel centers storing
 the farthest depth across each covered pixel (watertight across shared edges), and queried
 with a 1-pixel expanded footprint comparing an AABB's nearest depth against the max occluder
 depth in every active view.
*>
module three;

import std::math;
import std::math::vector;
import std::math::matrix;
import collision;

const uint OCC_WIDTH = 128;
const uint OCC_HEIGHT = 64;
const uint OCC_MIP_LEVELS = 7;
const uint OCC_TOTAL_TEXELS = 10922;
const uint OCC_MIN_MIP_TEXELS = OCC_TOTAL_TEXELS - OCC_WIDTH * OCC_HEIGHT;
const uint OCC_MAX_VIEWS = 2;
const uint OCC_MAX_MESH_TRIS = 256;

const uint[OCC_MIP_LEVELS] OCC_MIP_OFFSETS = { 0, 8192, 10240, 10752, 10880, 10912, 10920 };
const uint[OCC_MIP_LEVELS] OCC_MIP_WIDTHS  = { 128, 64, 32, 16, 8, 4, 2 };
const uint[OCC_MIP_LEVELS] OCC_MIP_HEIGHTS = { 64, 32, 16, 8, 4, 2, 1 };

<* What geometry a node contributes to the software occlusion buffer. *>
enum OccluderKind : char
{
	NONE,
	BOX,
	MESH,
}

<*
 Heap-allocated conservative occlusion pyramids for up to two views (mono or stereo VR).
 Allocated lazily on the first frame a scene has active occluders.
*>
struct OcclusionBuffer
{
	uint view_count;
	Matrix4f[OCC_MAX_VIEWS] view_projections;
	float[OCC_MAX_VIEWS * OCC_TOTAL_TEXELS] pyramid;
	// Mips 1..6 of a parallel min-depth Hi-Z pyramid (mip 0 is shared with `pyramid`),
	// used by `may_box_be_occluded` to skip GPU cluster culling on unoccluded buckets.
	float[OCC_MAX_VIEWS * OCC_MIN_MIP_TEXELS] min_pyramid;
	uint rasterized_occluders;
	uint rasterized_tris;
}

<*
 Clears the base level of each active view and records the frame's view-projection matrices.

 @param views : "One view-projection for mono, or two for stereo VR"
 @require views.len >= 1 && views.len <= OCC_MAX_VIEWS : "Occlusion buffer supports 1 or 2 views"
*>
fn void OcclusionBuffer.begin(&self, Matrix4f[] views)
{
	self.view_count = (uint)views.len;
	self.rasterized_occluders = 0;
	self.rasterized_tris = 0;
	for (uint v = 0; v < self.view_count; v++)
	{
		self.view_projections[v] = views[v];
		float* base = &self.pyramid[(sz)v * OCC_TOTAL_TEXELS];
		for (uint i = 0; i < OCC_WIDTH * OCC_HEIGHT; i++) base[i] = 1.0f;
	}
}

<*
 Downsamples the base 128x64 depth buffer into 7-level max-depth and min-depth Hi-Z pyramids
 for every active view.
*>
fn void OcclusionBuffer.build_pyramids(&self)
{
	const uint BASE_TEXELS = OCC_WIDTH * OCC_HEIGHT;
	for (uint v = 0; v < self.view_count; v++)
	{
		float* pyr = &self.pyramid[(sz)v * OCC_TOTAL_TEXELS];
		float* min_pyr = &self.min_pyramid[(sz)v * OCC_MIN_MIP_TEXELS];
		for (uint mip = 1; mip < OCC_MIP_LEVELS; mip++)
		{
			uint pw = OCC_MIP_WIDTHS[mip - 1];
			uint w = OCC_MIP_WIDTHS[mip];
			uint h = OCC_MIP_HEIGHTS[mip];
			float* src = &pyr[OCC_MIP_OFFSETS[mip - 1]];
			float* dst = &pyr[OCC_MIP_OFFSETS[mip]];
			float* min_src = mip == 1 ? pyr : &min_pyr[OCC_MIP_OFFSETS[mip - 1] - BASE_TEXELS];
			float* min_dst = &min_pyr[OCC_MIP_OFFSETS[mip] - BASE_TEXELS];
			for (uint y = 0; y < h; y++)
			{
				uint sy = y * 2;
				float* row0 = &src[(sz)sy * pw];
				float* row1 = &src[(sz)(sy + 1) * pw];
				float* out = &dst[(sz)y * w];
				float* mrow0 = &min_src[(sz)sy * pw];
				float* mrow1 = &min_src[(sz)(sy + 1) * pw];
				float* mout = &min_dst[(sz)y * w];
				for (uint x = 0; x < w; x++)
				{
					uint sx = x * 2;
					float a = math::max(row0[sx], row0[sx + 1]);
					float b = math::max(row1[sx], row1[sx + 1]);
					out[x] = math::max(a, b);
					float ma = math::min(mrow0[sx], mrow0[sx + 1]);
					float mb = math::min(mrow1[sx], mrow1[sx + 1]);
					mout[x] = math::min(ma, mb);
				}
			}
		}
	}
}

<*
 Rasterizes an oriented solid box (`local_box` transformed by `world`) into all active views.
*>
fn void OcclusionBuffer.rasterize_box(&self, collision::Aabb3 local_box, Matrix4f world)
{
	if (local_box.min.x >= local_box.max.x || local_box.min.y >= local_box.max.y
		|| local_box.min.z >= local_box.max.z)
	{
		return;
	}

	Vec3[8] corners = {
		transform_point(world, { local_box.min.x, local_box.min.y, local_box.min.z }),
		transform_point(world, { local_box.max.x, local_box.min.y, local_box.min.z }),
		transform_point(world, { local_box.max.x, local_box.max.y, local_box.min.z }),
		transform_point(world, { local_box.min.x, local_box.max.y, local_box.min.z }),
		transform_point(world, { local_box.min.x, local_box.min.y, local_box.max.z }),
		transform_point(world, { local_box.max.x, local_box.min.y, local_box.max.z }),
		transform_point(world, { local_box.max.x, local_box.max.y, local_box.max.z }),
		transform_point(world, { local_box.min.x, local_box.max.y, local_box.max.z }),
	};

	// Outward CCW triangles for an unmirrored box.
	const uint[36] BOX_TRIS = {
		4, 5, 6,  4, 6, 7, // +Z
		1, 0, 3,  1, 3, 2, // -Z
		5, 1, 2,  5, 2, 6, // +X
		0, 4, 7,  0, 7, 3, // -X
		7, 6, 2,  7, 2, 3, // +Y
		0, 1, 5,  0, 5, 4, // -Y
	};

	bool flipped = linear_determinant(world) < 0.0f;
	for (uint v = 0; v < self.view_count; v++)
	{
		float[<4>][8] clip;
		for (uint c = 0; c < 8; c++)
		{
			clip[c] = project_clip(self.view_projections[v], corners[c]);
		}
		float* depth = &self.pyramid[(sz)v * OCC_TOTAL_TEXELS];
		for (uint t = 0; t < 36; t += 3)
		{
			uint i0 = BOX_TRIS[t];
			uint i1 = flipped ? BOX_TRIS[t + 2] : BOX_TRIS[t + 1];
			uint i2 = flipped ? BOX_TRIS[t + 1] : BOX_TRIS[t + 2];
			if (rasterize_clip_tri(depth, clip[i0], clip[i1], clip[i2]) && v == 0)
			{
				self.rasterized_tris++;
			}
		}
	}
	self.rasterized_occluders++;
}

<*
 Rasterizes a low-poly mesh's CPU triangles directly into all active views.
 Skips meshes exceeding `OCC_MAX_MESH_TRIS` triangles.
*>
fn void OcclusionBuffer.rasterize_mesh(&self, GpuMesh* mesh, Matrix4f world)
{
	if (mesh == null || mesh.hull_positions.len == 0 || mesh.hull_triangles.len == 0) return;
	sz tri_count = mesh.hull_triangles.len;
	if (tri_count > OCC_MAX_MESH_TRIS) return;

	bool flipped = linear_determinant(world) < 0.0f;
	for (uint v = 0; v < self.view_count; v++)
	{
		Matrix4f mvp = self.view_projections[v] * world;
		float* depth = &self.pyramid[(sz)v * OCC_TOTAL_TEXELS];
		foreach (tri : mesh.hull_triangles)
		{
			uint i0 = tri[0];
			uint i1 = tri[flipped ? 2 : 1];
			uint i2 = tri[flipped ? 1 : 2];
			if (i0 >= mesh.hull_positions.len || i1 >= mesh.hull_positions.len || i2 >= mesh.hull_positions.len) continue;
			float[<4>] c0 = project_clip(mvp, mesh.hull_positions[i0]);
			float[<4>] c1 = project_clip(mvp, mesh.hull_positions[i1]);
			float[<4>] c2 = project_clip(mvp, mesh.hull_positions[i2]);
			if (rasterize_clip_tri(depth, c0, c1, c2) && v == 0)
			{
				self.rasterized_tris++;
			}
		}
	}
	self.rasterized_occluders++;
}

<*
 Returns true only when `box` is conservatively occluded in every active view.
 Boxes straddling or behind the near plane are never reported occluded.
*>
fn bool OcclusionBuffer.is_box_occluded(&self, collision::Aabb3 box)
{
	if (self.view_count == 0 || self.rasterized_occluders == 0) return false;

	Vec3[8] corners = {
		{ box.min.x, box.min.y, box.min.z },
		{ box.max.x, box.min.y, box.min.z },
		{ box.min.x, box.max.y, box.min.z },
		{ box.max.x, box.max.y, box.min.z },
		{ box.min.x, box.min.y, box.max.z },
		{ box.max.x, box.min.y, box.max.z },
		{ box.min.x, box.max.y, box.max.z },
		{ box.max.x, box.max.y, box.max.z },
	};

	for (uint v = 0; v < self.view_count; v++)
	{
		if (!self.is_corners_occluded_in_view(v, corners[..])) return false;
	}
	return true;
}

fn bool OcclusionBuffer.is_corners_occluded_in_view(&self, uint view, Vec3[] corners)
{
	Matrix4f vp = self.view_projections[view];
	float min_x = 1e30f;
	float max_x = -1e30f;
	float min_y = 1e30f;
	float max_y = -1e30f;
	float min_z = 1.0f;

	foreach (p : corners)
	{
		float[<4>] c = project_clip(vp, p);
		// Any corner behind or on the near plane makes projection non-conservative; keep visible.
		if (c[3] <= 1e-4f || c[2] <= 0.0f) return false;
		float inv_w = 1.0f / c[3];
		float sx = (c[0] * inv_w * 0.5f + 0.5f) * (float)OCC_WIDTH;
		float sy = (c[1] * inv_w * 0.5f + 0.5f) * (float)OCC_HEIGHT;
		float sz_ndc = c[2] * inv_w;
		if (sx < min_x) min_x = sx;
		if (sx > max_x) max_x = sx;
		if (sy < min_y) min_y = sy;
		if (sy > max_y) max_y = sy;
		if (sz_ndc < min_z) min_z = sz_ndc;
	}

	if (max_x <= 0.0f || min_x >= (float)OCC_WIDTH || max_y <= 0.0f || min_y >= (float)OCC_HEIGHT)
	{
		return true;
	}

	// Expand the query footprint by 1 coarse pixel on all sides so any occludee touching a
	// partially covered occluder silhouette pixel sees background depth (1.0) and stays visible.
	int raw_x0 = (int)math::floor(min_x) - 1;
	int raw_x1 = (int)math::ceil(max_x);
	int raw_y0 = (int)math::floor(min_y) - 1;
	int raw_y1 = (int)math::ceil(max_y);
	if (raw_x0 < 0 || raw_x1 >= (int)OCC_WIDTH || raw_y0 < 0 || raw_y1 >= (int)OCC_HEIGHT)
	{
		// Only clamp when strictly inside screen; if the expanded box spills offscreen, clamp
		// safely (frustum already handles offscreen, and edge pixels must still be covered).
		raw_x0 = math::clamp(raw_x0, 0, (int)OCC_WIDTH - 1);
		raw_x1 = math::clamp(raw_x1, raw_x0, (int)OCC_WIDTH - 1);
		raw_y0 = math::clamp(raw_y0, 0, (int)OCC_HEIGHT - 1);
		raw_y1 = math::clamp(raw_y1, raw_y0, (int)OCC_HEIGHT - 1);
	}
	int x0 = raw_x0;
	int x1 = raw_x1;
	int y0 = raw_y0;
	int y1 = raw_y1;

	uint span = (uint)math::max(x1 - x0 + 1, y1 - y0 + 1);
	uint mip = 0;
	while (mip + 1 < OCC_MIP_LEVELS && span > 2)
	{
		span = (span + 1) >> 1;
		mip++;
	}

	uint mw = OCC_MIP_WIDTHS[mip];
	uint mh = OCC_MIP_HEIGHTS[mip];
	uint mx0 = (uint)x0 >> mip;
	uint mx1 = math::min((uint)x1 >> mip, mw - 1);
	uint my0 = (uint)y0 >> mip;
	uint my1 = math::min((uint)y1 >> mip, mh - 1);

	float* level = &self.pyramid[(sz)view * OCC_TOTAL_TEXELS + OCC_MIP_OFFSETS[mip]];
	float max_occ = 0.0f;
	for (uint y = my0; y <= my1; y++)
	{
		float* row = &level[(sz)y * mw];
		for (uint x = mx0; x <= mx1; x++)
		{
			if (row[x] > max_occ) max_occ = row[x];
		}
	}

	// Small depth bias prevents coplanar or touching objects from self-occluding.
	return min_z > max_occ + 1e-4f;
}

<*
 Returns true if any part of `box` could possibly sit behind a rasterized occluder in
 every active view. Used to avoid dispatching GPU cluster/instance occlusion work on
 buckets whose screen footprint has no occluder in front of them.
*>
fn bool OcclusionBuffer.may_box_be_occluded(&self, collision::Aabb3 box)
{
	if (self.view_count == 0 || self.rasterized_occluders == 0) return false;

	Vec3[8] corners = {
		{ box.min.x, box.min.y, box.min.z },
		{ box.max.x, box.min.y, box.min.z },
		{ box.min.x, box.max.y, box.min.z },
		{ box.max.x, box.max.y, box.min.z },
		{ box.min.x, box.min.y, box.max.z },
		{ box.max.x, box.min.y, box.max.z },
		{ box.min.x, box.max.y, box.max.z },
		{ box.max.x, box.max.y, box.max.z },
	};

	for (uint v = 0; v < self.view_count; v++)
	{
		if (!self.may_corners_be_occluded_in_view(v, corners[..])) return false;
	}
	return true;
}

fn bool OcclusionBuffer.may_corners_be_occluded_in_view(&self, uint view, Vec3[] corners)
{
	const uint BASE_TEXELS = OCC_WIDTH * OCC_HEIGHT;
	Matrix4f vp = self.view_projections[view];
	float min_x = 1e30f;
	float max_x = -1e30f;
	float min_y = 1e30f;
	float max_y = -1e30f;
	float max_z = 0.0f;

	foreach (p : corners)
	{
		float[<4>] c = project_clip(vp, p);
		// A box straddling the near plane may project across any screen cell; stay conservative.
		if (c[3] <= 1e-4f || c[2] <= 0.0f) return true;
		float inv_w = 1.0f / c[3];
		float sx = (c[0] * inv_w * 0.5f + 0.5f) * (float)OCC_WIDTH;
		float sy = (c[1] * inv_w * 0.5f + 0.5f) * (float)OCC_HEIGHT;
		float sz_ndc = c[2] * inv_w;
		if (sx < min_x) min_x = sx;
		if (sx > max_x) max_x = sx;
		if (sy < min_y) min_y = sy;
		if (sy > max_y) max_y = sy;
		if (sz_ndc > max_z) max_z = sz_ndc;
	}

	if (max_x <= 0.0f || min_x >= (float)OCC_WIDTH || max_y <= 0.0f || min_y >= (float)OCC_HEIGHT)
	{
		return true;
	}

	int x0 = math::clamp((int)math::floor(min_x) - 1, 0, (int)OCC_WIDTH - 1);
	int x1 = math::clamp((int)math::ceil(max_x), x0, (int)OCC_WIDTH - 1);
	int y0 = math::clamp((int)math::floor(min_y) - 1, 0, (int)OCC_HEIGHT - 1);
	int y1 = math::clamp((int)math::ceil(max_y), y0, (int)OCC_HEIGHT - 1);

	uint span = (uint)math::max(x1 - x0 + 1, y1 - y0 + 1);
	uint mip = 0;
	while (mip + 1 < OCC_MIP_LEVELS && span > 2)
	{
		span = (span + 1) >> 1;
		mip++;
	}

	uint mw = OCC_MIP_WIDTHS[mip];
	uint mh = OCC_MIP_HEIGHTS[mip];
	uint mx0 = (uint)x0 >> mip;
	uint mx1 = math::min((uint)x1 >> mip, mw - 1);
	uint my0 = (uint)y0 >> mip;
	uint my1 = math::min((uint)y1 >> mip, mh - 1);

	float* level = mip == 0
		? &self.pyramid[(sz)view * OCC_TOTAL_TEXELS]
		: &self.min_pyramid[(sz)view * OCC_MIN_MIP_TEXELS + (sz)(OCC_MIP_OFFSETS[mip] - BASE_TEXELS)];
	float min_occ = 1.0f;
	for (uint y = my0; y <= my1; y++)
	{
		float* row = &level[(sz)y * mw];
		for (uint x = mx0; x <= mx1; x++)
		{
			if (row[x] < min_occ) min_occ = row[x];
		}
	}

	return min_occ < max_z - 1e-4f;
}

fn float[<4>] project_clip(Matrix4f m, Vec3 p) @local @inline
{
	return {
		m.m[0] * p.x + m.m[4] * p.y + m.m[8] * p.z + m.m[12],
		m.m[1] * p.x + m.m[5] * p.y + m.m[9] * p.z + m.m[13],
		m.m[2] * p.x + m.m[6] * p.y + m.m[10] * p.z + m.m[14],
		m.m[3] * p.x + m.m[7] * p.y + m.m[11] * p.z + m.m[15],
	};
}

// Clips a triangle against Vulkan's near plane (clip.z >= 0) and rasterizes resulting triangles.
fn bool rasterize_clip_tri(float* depth, float[<4>] c0, float[<4>] c1, float[<4>] c2) @local
{
	bool in0 = c0[2] >= 0.0f && c0[3] > 1e-5f;
	bool in1 = c1[2] >= 0.0f && c1[3] > 1e-5f;
	bool in2 = c2[2] >= 0.0f && c2[3] > 1e-5f;
	if (!in0 && !in1 && !in2) return false;
	if (in0 && in1 && in2) return rasterize_screen_tri(depth, c0, c1, c2);

	float[<4>][3] src = { c0, c1, c2 };
	float[<4>][4] poly;
	uint count = 0;
	for (uint i = 0; i < 3; i++)
	{
		float[<4>] a = src[i];
		float[<4>] b = src[(i + 1) % 3];
		bool a_in = a[2] >= 0.0f;
		bool b_in = b[2] >= 0.0f;
		if (a_in && count < 4) poly[count++] = a;
		if (a_in != b_in && count < 4)
		{
			float denom = a[2] - b[2];
			float t = math::abs(denom) > 1e-7f ? math::clamp(a[2] / denom, 0.0f, 1.0f) : 0.0f;
			poly[count++] = a + (b - a) * t;
		}
	}
	if (count < 3) return false;
	for (uint i = 0; i < count; i++)
	{
		if (poly[i][3] <= 1e-5f) return false;
	}
	bool drew = rasterize_screen_tri(depth, poly[0], poly[1], poly[2]);
	if (count == 4) drew = rasterize_screen_tri(depth, poly[0], poly[2], poly[3]) || drew;
	return drew;
}

// Watertight pixel-center rasterizer storing the farthest (maximum) depth across each covered
// pixel cell. Internal diagonals and shared wall seams have zero cracks; outer silhouettes stay
// conservative via the 1-pixel expanded query footprint in `is_corners_occluded_in_view`.
fn bool rasterize_screen_tri(float* depth, float[<4>] c0, float[<4>] c1, float[<4>] c2) @local
{
	float inv0 = 1.0f / c0[3];
	float inv1 = 1.0f / c1[3];
	float inv2 = 1.0f / c2[3];

	float x0 = (c0[0] * inv0 * 0.5f + 0.5f) * (float)OCC_WIDTH;
	float y0 = (c0[1] * inv0 * 0.5f + 0.5f) * (float)OCC_HEIGHT;
	float z0 = math::clamp(c0[2] * inv0, 0.0f, 1.0f);

	float x1 = (c1[0] * inv1 * 0.5f + 0.5f) * (float)OCC_WIDTH;
	float y1 = (c1[1] * inv1 * 0.5f + 0.5f) * (float)OCC_HEIGHT;
	float z1 = math::clamp(c1[2] * inv1, 0.0f, 1.0f);

	float x2 = (c2[0] * inv2 * 0.5f + 0.5f) * (float)OCC_WIDTH;
	float y2 = (c2[1] * inv2 * 0.5f + 0.5f) * (float)OCC_HEIGHT;
	float z2 = math::clamp(c2[2] * inv2, 0.0f, 1.0f);

	float area = (x1 - x0) * (y2 - y0) - (y1 - y0) * (x2 - x0);
	if (area <= 1e-4f) return false;

	float tri_min_x = math::min(x0, math::min(x1, x2));
	float tri_max_x = math::max(x0, math::max(x1, x2));
	float tri_min_y = math::min(y0, math::min(y1, y2));
	float tri_max_y = math::max(y0, math::max(y1, y2));

	int ix0 = math::max(0, (int)math::floor(tri_min_x));
	int ix1 = math::min((int)OCC_WIDTH - 1, (int)math::ceil(tri_max_x) - 1);
	int iy0 = math::max(0, (int)math::floor(tri_min_y));
	int iy1 = math::min((int)OCC_HEIGHT - 1, (int)math::ceil(tri_max_y) - 1);
	if (ix0 > ix1 || iy0 > iy1) return false;

	float dx01 = -(y1 - y0);
	float dy01 = x1 - x0;
	float dx12 = -(y2 - y1);
	float dy12 = x2 - x1;
	float dx20 = -(y0 - y2);
	float dy20 = x0 - x2;

	float inv_area = 1.0f / area;
	float dz_dx = ((z1 - z0) * (y2 - y0) - (z2 - z0) * (y1 - y0)) * inv_area;
	float dz_dy = ((z2 - z0) * (x1 - x0) - (z1 - z0) * (x2 - x0)) * inv_area;
	float z_pad = 0.5f * (math::abs(dz_dx) + math::abs(dz_dy));
	float z_cap = math::min(1.0f, math::max(z0, math::max(z1, z2)));

	float fx0 = (float)ix0 + 0.5f;
	float fy0 = (float)iy0 + 0.5f;
	float e01_row = (x1 - x0) * (fy0 - y0) - (y1 - y0) * (fx0 - x0);
	float e12_row = (x2 - x1) * (fy0 - y1) - (y2 - y1) * (fx0 - x1);
	float e20_row = (x0 - x2) * (fy0 - y2) - (y0 - y2) * (fx0 - x2);
	float z_row   = z0 + (fx0 - x0) * dz_dx + (fy0 - y0) * dz_dy + z_pad;

	bool wrote = false;
	for (int y = iy0; y <= iy1; y++)
	{
		float e01 = e01_row;
		float e12 = e12_row;
		float e20 = e20_row;
		float z   = z_row;
		float* row = &depth[(sz)y * OCC_WIDTH];
		for (int x = ix0; x <= ix1; x++)
		{
			if (e01 >= 0.0f && e12 >= 0.0f && e20 >= 0.0f)
			{
				float zd = math::clamp(z, 0.0f, z_cap);
				if (zd < row[x])
				{
					row[x] = zd;
					wrote = true;
				}
			}
			e01 += dx01;
			e12 += dx12;
			e20 += dx20;
			z += dz_dx;
		}
		e01_row += dy01;
		e12_row += dy12;
		e20_row += dy20;
		z_row += dz_dy;
	}
	return wrote;
}
