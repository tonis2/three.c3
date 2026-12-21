<*
 Shadow settings, directional fitting, cache keys and caster pipelines.

 ShadowManager projects every light into ordinary views and ShadowAtlas owns all
 depth images, tile rendering and static-cache copies. This file keeps the
 projection policy and the shared depth-only pipelines used by those views.
*>
module three;

import std::math;
import std::math::matrix;
import std::math::vector;
import vk;
import collision;

excuse SHADOW_FORMAT_UNSUPPORTED;

<*
 How wide the map is by default, in texels per side.

 2048 is 16 MB of D32 and is the size at which a scene the size of a village
 stops showing stair-steps on a wall's shadow. It is allocated only once a script
 turns shadows on, which is why the default can afford to be the good one rather
 than the cheap one.
*>
const uint SHADOW_DEFAULT_SIZE = 2048;

// The bounds a script's `size` is clamped into. The floor is where the picture
// stops being a shadow and starts being a stain; the ceiling is a size every
// device this targets can allocate as a depth image with room to spare.
const uint SHADOW_MIN_SIZE = 256;
const uint SHADOW_MAX_SIZE = 8192;

<*
 How far a sample is lifted off its own surface before it is projected, in
 shadow-map texels.

 This is the whole of the acne fix and it is why the default `bias` is zero. The
 classic depth bias fights acne by moving the comparison, which trades it for a
 shadow that detaches from its caster; the normal offset moves the *point being
 asked about* instead, off the surface it sits on, so the texel that recorded the
 surface stops competing with the surface itself.

 Two texels is the standard number, and it is in texels rather than world units
 on purpose — a scene ten times bigger has texels ten times wider and needs the
 offset to grow with them.
*>
const float SHADOW_NORMAL_OFFSET_TEXELS = 2.0;
const float LOCAL_SHADOW_NORMAL_OFFSET_TEXELS = 0.5;

<*
 How much bigger than it needs to be the fitted square is made, once a scene has
 static casters worth caching.

 The cache is only worth having if the fit holds still, and the fit is centred on
 what the camera can see: a camera that moves at all moves the light's box, and
 every texel in the cached map is then about the wrong part of the world.

 This is the hysteresis: fit a square slightly larger than the focus needs, then
 keep it for as long as the focus still fits inside it rather than recentring
 every frame. The camera can drift by 7.5% of the box's width in any direction
 for free, which at walking pace is measured in seconds rather than frames.

 15% is the smallest number that buys a useful window. It costs 13% of the texel
 density the camera-following fit won, and it is charged only to scenes that
 marked something static — `fit` takes it as a parameter, so a scene with nothing
 to cache is fitted exactly as it was before this constant existed.
*>
const float SHADOW_FIT_SLACK = 1.15;

<*
 How far down the view direction a fit reaches when nothing said — as a multiple
 of the camera's own orbit distance.

 The default this replaces was the camera's far plane, which is 1000 units out of
 `default_camera` and is not a number about the scene at all: a camera in a
 200-unit level can see past the end of it, so the focus box is the level again
 and the whole fit collapses. The knob existed to be set, and what it costs when
 it is not is an hour spent asking whether shadows were rendering at all.

 Five, and here is where five comes from. At the default 45-degree field of view
 a camera standing `d` away frames `2 d tan(22.5) = 0.83 d` of the world, so a
 reach of `5 d` is about six frame-heights of ground down the view direction —
 the subject, and enough behind it that the fit does not end in a visible line
 across the floor. It is also, within ten per cent, the number the one level that
 ever set this by hand arrived at: 70 units at an orbit distance of 13.

 A guess with one measurement behind it, which is why `distance` is still the
 knob rather than being removed. What it buys is that a scene which never touches
 it gets a fit around what the camera is looking at instead of a fit around
 everything that exists.
*>
const float SHADOW_DEFAULT_REACH = 5.0;

<*
 How far the focus box should reach this frame: what a script set, or a number
 derived from where the camera is standing.

 The derivation is deliberately not clamped to the far plane here —
 `Camera.view_sphere` already takes the smaller of the two, and doing it in one
 place keeps "reach past the far plane" meaning the far plane rather than two
 different things in two files.

 @param orbit_distance : `The camera's own distance from its target, in world units.`
 @return `The world-space reach for Camera.view_sphere. Never zero for a camera that is anywhere.`
*>
fn float ShadowMap.reach(&self, float orbit_distance)
{
	if (self.distance > 0.0f) return self.distance;
	return orbit_distance * SHADOW_DEFAULT_REACH;
}

<*
 What `record_shadow` does with the map this frame.

 Three shapes, and which one a frame is in follows entirely from what the draw
 list holds — see `MeshPass.plan_shadow`, the only thing that assigns this.

 - `FULL` clears the map, draws every caster into it, and samples it. Any frame
 with nothing marked static is this, and so is a frame whose second image could
 not be allocated.
 - `STATIC` is the win. Every caster is static, so the map is a picture of a
 world that is not moving: it is drawn once into an image of its own and then
 sampled directly, frame after frame, with no pass recorded at all — no clear,
 no draws, no barriers, not even a copy.
 - `COMBINED` is a village with somebody walking through it. The static image is
 copied into the live one and the movers are drawn over the top, so the
 buildings are rasterised when they change and never because a character took a
 step.
*>
const uint SHADOW_PLAN_FULL     = 0;
const uint SHADOW_PLAN_STATIC   = 1;
const uint SHADOW_PLAN_COMBINED = 2;

// Which copies of each bucket a shadow pass draws — see `Bucket.static_first`
// for the layout these index into, and `MeshPass.record_casters` for the loop.
const uint CASTERS_ALL     = 0;
const uint CASTERS_STATIC  = 1;
const uint CASTERS_DYNAMIC = 2;
const uint CASTERS_VISIBLE = 3;

// Every casting light is reduced to one or more ordinary atlas views. Keeping
// the distinction here, instead of in the image owner, makes allocation,
// invalidation and rendering identical for all light shapes.
enum ShadowViewKind : char
{
	DIRECTIONAL,
	POINT,
	SPOT,
	AREA,
}

const uint SHADOW_VIEW_NONE = uint::max;
const uint SHADOW_MAX_VIEWS = 64;

<*
 `three.lights[i].shadow`, packed into the light's own free `meta.w`.

 Low sixteen bits an explicit tile size, the next two whether the light
 overrides `three.lights.shadow.enabled`. Zero is "take the default", which is
 what every light added or imported carries — so the per-light settings travel
 with the registry through a scene switch and cost no second array to keep in
 step with it. Bit 18 is `light.baked` and is the one bit of `meta.w` a shader reads.
*>
const uint LIGHT_SHADOW_DEFAULT = 0;
const uint LIGHT_SHADOW_ON      = 1;
const uint LIGHT_SHADOW_OFF     = 2;

fn uint light_shadow_mode(Light light) @inline => (light.meta[3] >> 16) & 3;
fn uint light_shadow_size(Light light) @inline => light.meta[3] & 0xffff;
fn uint light_shadow_pack(uint mode, uint size) @inline => ((mode & 3) << 16) | (size & 0xffff);

// `light.baked` — this light's direct diffuse is in the lightmap, so a
// lightmapped receiver skips it. Bit 18 of the same field, above the shadow
// mode, and the one bit of `meta.w` a shader reads.
const uint LIGHT_BAKED = 1u << 18;
// Packed into `FrameSun.meta.w` (never on `Lighting.lights[0]`) when a second
// whole-scene far cascade lives at `shadow_views[sun.meta.y + 1]`.
const uint SUN_SHADOW_FAR = 1u << 19;
const uint SUN_SHADOW_FAR_BLEND_SHIFT = 20;
const float SHADOW_DEFAULT_FAR_BLEND = 0.12f;
const float SHADOW_MAX_FAR_BLEND = 0.45f;
fn bool light_is_baked(Light light) @inline => (light.meta[3] & LIGHT_BAKED) != 0;

struct ShadowViewKey
{
	// Stable light identity, never its position in the packed lighting array.
	uint light;
	// Cascade or cube face. Zero for spot and representative area views.
	uint part;
	ShadowViewKind kind;
}

fn bool ShadowViewKey.equals(ShadowViewKey a, ShadowViewKey b) @inline =>
	a.light == b.light && a.part == b.part && a.kind == b.kind;

// CPU and shader-visible description of one atlas tile. `atlas` is scale.xy
// and offset.zw. Area lights deliberately use a representative perspective
// view: this is stable and useful, but is not exact extended-source visibility.
struct ShadowView
{
	ShadowViewKey key;
	Matrix4f view_projection;
	float[4] atlas;
	// z is a world-space normal offset when nonnegative. A negative value asks
	// the shader for that many projection-sized receiver texels instead.
	float[4] params; // texel, bias, normal offset/texels, intensity
	uint size;
	uint static_revision;
	uint signature;
	bool static_valid;
	// The live atlas may be reused when a combined update is deferred.
	bool live_valid;
	// Whether that complete live tile includes a dynamic overlay. When the last
	// caster leaves this view, one cache copy is needed to erase its old depth.
	bool live_dynamic;
	// The rigid dynamic casters composited into the live tile. Deformed casters
	// stay on the per-frame path because their vertex data lives outside Instance.
	ulong dynamic_signature;
	bool dynamic_valid;
	bool live;
	bool wanted;
}

// Device-addressed tail written for active views. Kept free of CPU cache keys:
// shaders index it through Light.meta.y and need only projection and sampling.
struct ShadowGpuView
{
	Matrix4f view_projection;
	float[4] atlas;
	float[4] params;
	// xy..zw is the current dynamic caster footprint in tile-local UV. Zero when
	// the view has no dynamic overlay.
	float[4] dynamic_rect;
	// Receiver-plane constants, filled by `shadow_gpu_view`. See it for what the
	// twelve floats are and what the shader does with them.
	float[4] plane_x;
	float[4] plane_y;
	float[4] plane_z;
}

<*
 One packed view, with the receiver-plane constants derived from its projection.

 The shadow filter needs the receiver plane's slope in ndc, which is the ndc
 Jacobian's cofactor applied to the normal. Write `A` for the projection's
 upper-left 3x3 and `c` for its w row; the Jacobian is `(A - ndc c^T)/w`, and a
 rank-one update of an inverse turns its cofactor into
 `cof(A)n * (1 - ndc.v) + v * (ndc . cof(A)n)`, over `w^2`, with `v = A^-T c`.
 Both are frame constants, so twelve floats here replace three cross products and
 a Jacobian per light per pixel.

 Rows of `cof(A)` go in the xyz of the three, `v` in their w. Doubles here
 because a cofactor is a difference of products; a singular `A` writes zeros,
 which the shader's grazing-angle guard reads as no slope.
*>
fn ShadowGpuView shadow_gpu_view(Matrix4f projection, float[4] atlas, float[4] params)
{
	// The shader indexes `vp[row][col]`, and the matrix is column-major.
	double[3][3] a;
	double[3] c;
	for (uint col = 0; col < 3; col++)
	{
		for (uint row = 0; row < 3; row++) a[row][col] = (double)projection.m[col * 4 + row];
		c[col] = (double)projection.m[col * 4 + 3];
	}
	double[3][3] cofactor;
	for (uint row = 0; row < 3; row++)
	{
		for (uint col = 0; col < 3; col++)
		{
			uint r0 = (row + 1) % 3;
			uint r1 = (row + 2) % 3;
			uint c0 = (col + 1) % 3;
			uint c1 = (col + 2) % 3;
			cofactor[row][col] = a[r0][c0] * a[r1][c1] - a[r0][c1] * a[r1][c0];
		}
	}
	double determinant = a[0][0] * cofactor[0][0] + a[0][1] * cofactor[0][1] + a[0][2] * cofactor[0][2];
	ShadowGpuView packed = { .view_projection = projection, .atlas = atlas, .params = params };
	if (math::abs(determinant) < 1e-30) return packed;
	double inverse = 1.0 / determinant;
	packed.plane_x = plane_row(cofactor[0], c, inverse);
	packed.plane_y = plane_row(cofactor[1], c, inverse);
	packed.plane_z = plane_row(cofactor[2], c, inverse);
	return packed;
}

// One row of `cof(A)`, with that row of `A^-T c` in w.
fn float[4] plane_row(double[3] cofactor, double[3] w_row, double inverse) @local
{
	double v = cofactor[0] * w_row[0] + cofactor[1] * w_row[1] + cofactor[2] * w_row[2];
	return { (float)cofactor[0], (float)cofactor[1], (float)cofactor[2], (float)(v * inverse) };
}

struct ShadowBudget
{
	// Limits are resources, not a magic number of lights. A point light consumes
	// six views and six tiles, exactly as the allocator and renderer do.
	uint max_views;
	usz max_texels;
	usz max_bytes;
	uint max_updates;
	usz max_update_texels;
}

const ShadowBudget DEFAULT_SHADOW_BUDGET = {
	.max_views = SHADOW_MAX_VIEWS,
	.max_texels = 8192 * 8192,
	.max_bytes = 256 * 1024 * 1024,
	.max_updates = 64,
	.max_update_texels = 32 * 1024 * 1024,
};

struct ShadowViewSet
{
	ShadowView[SHADOW_MAX_VIEWS] views;
	uint count;
	uint active;
	usz texels;
	usz bytes;
	ShadowBudget budget;
}

fn void ShadowViewSet.reset(&self)
{
	for (uint i = 0; i < self.count; i++)
	{
		self.views[i].live = false;
		self.views[i].wanted = false;
	}
	self.active = 0;
	self.texels = 0;
	self.bytes = 0;
	if (self.budget.max_views == 0) self.budget = DEFAULT_SHADOW_BUDGET;
}

// Admission is deliberately expressed in views, texels and device bytes. It
// therefore makes the cost difference between a spot and a six-face point
// light explicit and remains correct when depth formats change size.
fn uint ShadowViewSet.admit(&self, ShadowViewKey key, uint size, usz bytes_per_texel = 4)
{
	usz texels = (usz)size * (usz)size;
	usz bytes = texels * bytes_per_texel;
	if (self.active >= self.budget.max_views) return SHADOW_VIEW_NONE;
	if (self.texels + texels > self.budget.max_texels) return SHADOW_VIEW_NONE;
	if (self.bytes + bytes > self.budget.max_bytes) return SHADOW_VIEW_NONE;
	uint at = self.find(key);
	if (at == SHADOW_VIEW_NONE)
	{
		// Recycle only a view that was not selected this frame. Cache identity is
		// the stable key, so packed light reordering never aliases another light.
		if (self.count < SHADOW_MAX_VIEWS)
		{
			at = self.count++;
		}
		else
		{
			for (uint i = 0; i < self.count; i++) if (!self.views[i].wanted) { at = i; break; }
			if (at == SHADOW_VIEW_NONE) return SHADOW_VIEW_NONE;
		}
		self.views[at] = { .key = key, .view_projection = matrix::IDENTITY4{float} };
	}
	else if (self.views[at].size != size)
	{
		// Resolution changes retain the identity but never the stored depths.
		self.views[at].static_valid = false;
		self.views[at].live_valid = false;
	}
	self.views[at].size = size;
	self.views[at].live = true;
	self.views[at].wanted = true;
	self.active++;
	self.texels += texels;
	self.bytes += bytes;
	return at;
}

// Call for every candidate before admission. This two-phase mark stops an
// early high-priority light recycling the cached slot of a later candidate.
fn void ShadowViewSet.want_light(&self, uint stable_light, ShadowViewKind kind, uint count = 0)
{
	uint parts = count > 0 ? count : shadow_view_parts(kind);
	for (uint part = 0; part < parts; part++)
	{
		uint at = self.find({ .light = stable_light, .part = part, .kind = kind });
		if (at != SHADOW_VIEW_NONE) self.views[at].wanted = true;
	}
}

fn uint shadow_view_parts(ShadowViewKind kind) @inline => kind == ShadowViewKind.POINT ? 6 : 1;

// A light is admitted atomically: a point light never receives three useful
// faces and three missing ones merely because the budget ended halfway through.
fn uint ShadowViewSet.admit_light(&self, uint stable_light, ShadowViewKind kind, uint size,
	usz bytes_per_texel = 4)
{
	uint parts = shadow_view_parts(kind);
	usz texels = (usz)size * (usz)size * parts;
	usz bytes = texels * bytes_per_texel;
	if (self.active + parts > self.budget.max_views || self.texels + texels > self.budget.max_texels
		|| self.bytes + bytes > self.budget.max_bytes) return SHADOW_VIEW_NONE;
	uint first = SHADOW_VIEW_NONE;
	for (uint part = 0; part < parts; part++)
	{
		uint at = self.admit({ .light = stable_light, .part = part, .kind = kind }, size, bytes_per_texel);
		if (first == SHADOW_VIEW_NONE) first = at;
	}
	return first;
}

fn uint ShadowViewSet.find(&self, ShadowViewKey key)
{
	for (uint i = 0; i < self.count; i++) if (self.views[i].key.equals(key)) return i;
	return SHADOW_VIEW_NONE;
}

fn void ShadowView.invalidate(&self, uint signature, uint revision)
{
	if (self.signature == signature && self.static_revision == revision) return;
	self.signature = signature;
	self.static_revision = revision;
	self.static_valid = false;
	self.live_valid = false;
	self.dynamic_valid = false;
}

<*
 The five numbers a script set, apart from everything that answers them.

 Split out of `ShadowMap` because they belong to a scene and the device objects
 do not: a `Scene` keeps a copy of these — see `SceneLook` — so that activating
 it again brings its shadows back, while the image, the pipeline and the cached
 half stay with the renderer and are reused by whichever scene is on screen.
*>
struct ShadowSettings
{
	// Off until something turns it on, and off is not merely "intensity zero": no
	// image is allocated, no shader is compiled and the pass records nothing, so a
	// project that never asks for shadows pays for none of this.
	bool enabled;

	<*
	 How far down the view direction the map is fitted, in world units. 0 derives
	 one — see `reach` and `SHADOW_DEFAULT_REACH`.

	 The texel-density knob, and it is needed rather than optional: the default far
	 plane is 1000 units, so a camera in a 200-unit level can see past the end of
	 it and the focus box is the level again. Set this to the distance shadows are
	 wanted at — for a village looked at from 80 units away, 120 spends every texel
	 on what is in shot.

	 Setting it explicitly still beats the derived number and always will: the
	 scene knows how far away its shadows are worth having in a way the orbit
	 distance can only approximate.
	*>
	float distance;
	// Texels per side, already clamped. What the image is *actually* at is
	// `created` — the two differ between a script writing this and the next frame
	// reaching `ensure`.
	uint size;
	// Added to the depth comparison, in the light's ndc depth units. Zero by
	// default; `SHADOW_NORMAL_OFFSET_TEXELS` has the argument for why.
	float bias;
	// How dark a shadow is: 1 removes the whole direct term and leaves the ambient
	// floor, 0 is no shadow at all. Doubles as the shader's "is there a shadow
	// pass this frame" flag — see `params`.
	float intensity;

	<*
	 Whether the map is fitted around what the camera can see, or around the whole
	 scene.

	 **True is the default and is what makes a village's shadows sharp**: a level
	 224 units across framed 70 at a time spends nine tenths of its texels outside
	 the picture, so the fit follows the eye and `Camera.view_sphere` is the shape
	 it follows it with.

	 False is the answer to the cost of that, and the cost is a *rebuild*: the
	 cached static map is a picture in one projection, so every time the fit moves
	 far enough to matter, every static caster is rasterised again. On the Evil
	 Forest scene that is 39 draw calls over 4,800 instances and 0.27 ms against a
	 0.10 ms steady pass — a spike that scales with the scenery, and one a script
	 dragging a turntable can provoke a few times a second. Fitted to the scene
	 instead, nothing about the camera is in the key at all: the map is rebuilt
	 when the light turns, when the scene's bounds change and when a static caster
	 does, and not otherwise.

	 What it costs is texels, and how many is arithmetic a scene can do for itself:
	 the map covers the whole level rather than `distance` units of it, so a 224-
	 unit village at 2048 is 11 cm a texel where a 40-unit fit is 2 cm. `size` is
	 the knob that buys some of that back, and `stats().shadowBytes` is what it
	 costs.

	 **Not a default anything derives.** Which of the two a scene wants depends on
	 how big the level is and on whether the camera moves, so the scene chooses.
	*>
	bool follow;

	// Explicit world-space focus sphere `{ focus_center, focus_radius }`. When `focus_radius > 0`,
	// locks the sun shadow box to that sphere instead of tracking camera view_sphere.
	Vec3 focus_center;
	float focus_radius;
	// Whether an explicit focus sphere uses `SHADOW_FIT_SLACK` hysteresis so walking
	// inside the box avoids per-frame static shadow rebuilds.
	bool focus_stable;

	// Minimum rigid caster bounding radius in shadow texels (0 disables size culling).
	float min_caster_texels;

	// Optional whole-scene far sun cascade (`far_size > 0` enables it). Stays static-cached
	// while the near cascade follows the camera or focus sphere.
	uint far_size;
	// Fraction of the near cascade's UV edge blended into the far cascade (0..0.45).
	float far_blend;
	// Minimum rigid caster bounding radius in far-cascade texels (0 disables far culling).
	float far_min_caster_texels;
}

// The settings a shadow map starts on, and the ones a fresh `Scene` carries.
const ShadowSettings DEFAULT_SHADOW = {
	.enabled = false,
	.distance = 0,
	.size = SHADOW_DEFAULT_SIZE,
	.bias = 0.0,
	.intensity = 1.0,
	.follow = true,
	.far_blend = SHADOW_DEFAULT_FAR_BLEND,
};

const uint POINT_SHADOW_MAX_SIZE = 2048;

struct PointShadowSettings
{
	bool enabled;
	uint size;
	float bias;
	float intensity;
	<*
	 How many local lights may hold shadow views at once — `three.lights.shadow.maxLocal`.

	 The rest still light the scene; they simply have no map to look into. 0 means
	 "unset" and reads as `DEFAULT_LOCAL_SHADOWS`, so a look that predates this
	 field is a look with the default rather than one with no local shadows.
	*>
	uint max_local;
}

// How many local lights keep shadows when nothing says otherwise. Four, because
// the per-pixel cost of a local shadow lookup is what a busy scene runs out of
// first and four near ones is what a frame reads as shadowed.
const uint DEFAULT_LOCAL_SHADOWS = 4;

// Zero-resolution work is opt-in. `size` is retained while disabled so toggling
// does not reinterpret the requested quality.
const PointShadowSettings DEFAULT_POINT_SHADOW = {
	.enabled = false,
	.size = 0,
	.bias = 0.0,
	.intensity = 1.0,
	.max_local = DEFAULT_LOCAL_SHADOWS,
};

// Compatibility state for the point-shadow scripting API. ShadowAtlas owns the
// shared depth storage and ShadowManager owns per-light cache validity.
struct PointShadowMap
{
	inline PointShadowSettings settings;
	uint created;
	uint static_draws;
	bool live;
	uint draws;
}

fn void PointShadowMap.apply(&self, PointShadowSettings settings)
{
	self.settings = settings;
	self.live = false;
	self.draws = 0;
	self.static_draws = 0;
}

<*
 Directional settings, fitted projection and shared caster pipelines.

 Everything in `settings` survives everything below it — a size change destroys
 and rebuilds the image and leaves `bias` and `intensity` alone, which makes the
 four properties independent at the JS boundary rather than four ways to
 invalidate one another.

 `settings` is `inline`, so `shadows.enabled` still reads the field it always
 did; what the split buys is a `Scene` being able to hold five numbers without
 holding a Vulkan image.
*>
// Compact light-space fit cache reused while the sun direction, scene depth
// range, and focus footprint remain enclosed (`stable: true`).
struct ShadowFitCache
{
	Vec3 direction;
	Vec3 eye_center;
	float eye_radius;
	float low_x;
	float low_y;
	float extent;
	float near;
	float far;
	bool valid;
}

fn Matrix4f light_view_matrix(Vec3 direction, Vec3 centre, float radius) @inline
{
	Vec3 up = { 0, 1, 0 };
	if (math::abs(direction.y) > 0.999f) up = { 0, 0, 1 };
	return matrix::look_at{float}(centre + direction * (radius * 2.0f), centre, up);
}

struct ShadowMap
{
	inline ShadowSettings settings;

	vk::Format format;
	// The size the image above really has, and 0 when there is no image. Compared
	// against `size` rather than trusted, because a script may write `size` at any
	// moment and the image can only change between frames.
	uint created;
	// Resolved tile size of the optional far whole-scene cascade (0 when off).
	uint far_created;
	// How many buckets the last static rebuild drew, reported beside `draws`.
	uint static_draws;
	// ---- the fit, as it last landed ----

	ShadowFitCache far_cache;
	// The pieces `fit` needs to answer "is the box I already have still good?".
	Vec3 fit_direction;
	Vec3 fit_eye_center;
	float fit_eye_radius;
	Matrix4f fit_view;
	float fit_low_x;
	float fit_low_y;
	float fit_extent;
	float fit_near;
	float fit_far;
	bool has_fit;

	// One pipeline for every caster in the scene — there is no material in a depth
	// pass, so there is nothing to key a second one on. Compiled the first time
	// shadows are switched on and kept until the pass is freed.
	MeshPipeline pipeline;
	MeshPipeline rigid_pipeline;
	MeshPipeline preskinned_pipeline;
	bool pipeline_ready;

	<*
	 The second one, and the only material property that reaches this pass:
	 `material.alphaTest`.

	 A cut-out caster needs a fragment stage to `discard` in and the base colour
	 map to sample, and a depth pass has neither. So there are two pipelines rather
	 than one pipeline with a sampler on it: a scene with no foliage in it declares
	 no binding, pushes no descriptor and taps no texture, and a scene with foliage
	 pays a pipeline object and a bind per bucket.

	 Built by `build_cutout_pipeline` the first frame a cut-out caster is actually
	 in the draw list, on `ensure_static`'s terms — a project that never sets
	 `alphaTest` never compiles it.
	*>
	MeshPipeline cutout_pipeline;
	MeshPipeline rigid_cutout_pipeline;
	MeshPipeline preskinned_cutout_pipeline;
	bool cutout_ready;
	// Set when the cut-out shader would not compile, so the diagnostic is one
	// sentence and not one per frame. Cut-out casters then draw as whole quads,
	// which is the picture this pass drew before the variant existed.
	bool cutout_refused;

	// ---- this frame ----

	// The light's orthographic view-projection, as `fit` last left it. Identity
	// until the first fit, which is what a frame with no shadow pass ships in the
	// frame block.
	Matrix4f light_view_projection;
	// One texel in uv, and how far along the normal a sample is nudged in world
	// units. Both derived by `fit` from the box it just fitted, so both track the
	// scene's size and the map's size without anybody setting them.
	float texel;
	float normal_offset;
	bool far_live;
	<*
	 Whether this frame has a shadow pass at all.

	 Decided in `MeshPass.prepare` and read three times after it — by
	 `Scene.update`, which builds an unculled draw list when it is set; by the
	 frame block, through `params`; and by `record_shadow`. One field rather than
	 three conditions, because the three have to agree: a draw list built as though
	 there were no shadow pass, followed by a shadow pass, is a shadow map missing
	 every caster the camera cannot see.
	*>
	bool live;
	// How many buckets the last shadow pass drew. Reported through `stats()`.
	// 
	// It counts the draws this frame *recorded*, so a village whose static map is
	// still good reports zero and one with somebody walking through it reports the
	// movers. That is the number a script wants: `shadowDraws` is what the frame
	// paid, and `shadowStaticDraws` beside it is what the rebuild cost.
	uint draws;
}

<*
 Puts a scene's shadow settings on, and forgets what the last one's fit meant.
 The fitted projection and pipelines are retained for the next scene.
*>
fn void ShadowMap.apply(&self, ShadowSettings settings)
{
	self.settings = settings;
	self.light_view_projection = matrix::IDENTITY4{float};
	self.live = false;
	self.far_live = false;
	self.draws = 0;
	self.static_draws = 0;
	self.has_fit = false;
	self.far_cache.valid = false;
}

// The settings a shadow map starts at.
fn void ShadowMap.defaults(&self) => self.apply(DEFAULT_SHADOW);

<*
 Compiles the depth-only caster pipeline on first use.
*>
fn void? ShadowMap.build_pipeline(&self, Gpu* gpu)
{
	if (self.pipeline_ready) return;

	build_depth_pipeline(gpu, &self.pipeline, self.format, dynamic_cull: true,
		rigid_pipeline: &self.rigid_pipeline, preskinned_pipeline: &self.preskinned_pipeline)!;
	self.pipeline_ready = true;
}

<*
 Compiles the cut-out variant of the same file and builds the pipeline that
 draws `material.alphaTest` casters, once.

 Later than `build_pipeline` and for a stricter reason than "shadows may never be
 switched on": most scenes that *do* use shadows still have no cut-out in them, so
 this is a compile and a `VkPipeline` charged to the first frame in which
 something actually asks. `MeshPass.plan_shadow` is what asks, and it asks from
 the same place `ensure_static` is called from — between frames.

 ## A second module, not a second program

 The cut-out caster is its own module (`shaders/shadow_cutout.shady`, carried
 beside `shadow.shady`'s pose by `shadow_cutout_def`). Two modules rather than
 one with two programs, because reflection reports the *linked program*: a
 sampler declared anywhere in the source would land in the layout of the
 pipeline every ordinary caster shares, and a declared binding that nothing
 writes is undefined behaviour rather than an unused slot.

 @return ? SHADER_MISSING_ENTRY_POINT : `The cut-out variant would not compile. The diagnostic is printed, for build_pipeline's reason.`
*>
fn void? ShadowMap.build_cutout_pipeline(&self, Gpu* gpu)
{
	if (self.cutout_ready) return;

	build_depth_pipeline(gpu, &self.cutout_pipeline, self.format, cutout: true, dynamic_cull: true,
		rigid_pipeline: &self.rigid_cutout_pipeline, preskinned_pipeline: &self.preskinned_cutout_pipeline)!;
	self.cutout_ready = true;
}

<*
 Fits the light's orthographic box around what the scene holds, and derives the
 two numbers the lookup needs from it.

 ## The fit, in four steps

 direction    surface-to-light, normalized here because a script's is not
 eye          the scene's centre, backed off along it by the bounding radius
 light space  the scene's box re-bounded through that view
 projection   exactly that box, so no depth range is spent on nothing

 The eye is at twice the bounding radius, the smallest distance at which the
 whole scene is in front of the light for *every* direction a script can set: the
 box is within one radius of its centre, so the nearest point is one radius away
 and the near plane is positive whatever way the light is turned. Placing it at
 the scene's own edge saves nothing — an orthographic projection has no
 perspective to lose — and gives a near plane of zero the first time somebody
 points the light along the box's diagonal.

 The box is re-bounded rather than its corners transformed one at a time.
 `Aabb3.transform_matrix` is exact for an affine transform of a box, which a view
 matrix is.

 ## The focus box, and why the extent is a square that snaps

 `bounds` decides where the light stands and how deep the pass reaches; `focus`
 decides how many texels a metre gets. A village 224 units across framed 70 units
 at a time spends nine tenths of the map outside the picture, and the map's fill
 is then the largest single item in the frame.

 Three things have to be true at once, and each is why the arithmetic below is
 not simply "re-bound the focus box":

 - The extent may not change when the camera turns. An axis-aligned box in light
 space grows and shrinks as the camera orbits, which changes the world size of
 a texel every frame and makes every shadow edge boil. So the extent is a
 *square*: the diameter of the focus sphere when there is one, and otherwise
 the focus box's diagonal.

 The two are not equally good and the difference is what `Camera.view_sphere`
 exists for. A diagonal is invariant for a box that *rotates rigidly* and the
 focus box does not — it is an axis-aligned box re-bounded around an oriented
 frustum, so it grows as well as drifts, and the extent grows with it. A
 sphere has no orientation to lose, so its diameter is a function of the field
 of view, the aspect and the reach and of nothing a drag can touch. On the
 Evil Forest scene that is the difference between 20 rebuilds in 300 frames of
 a dragged turntable and a handful.
 - The origin may only move in whole texels. With a stable texel size, the
 remaining shimmer is the grid sliding under static geometry, and flooring the
 light-space origin to a multiple of the texel size removes it.
 - It may never be worse than fitting the whole scene. A camera that can see
 everything has a focus box that *is* the scene, and its diagonal is 1.7 times
 the box — so the square is capped at the scene's own light-space extent.
 - It is centred on what the focus and the scene share, not on the focus. A
 focus hanging off the scene's edge — a headset's rig standing beside the table
 it looks at — would otherwise centre the square out past that edge, and with
 the extent capped at the scene's size the far side of the scene would fall
 outside the map and lose its shadows.

 The depth range still comes from `bounds`, not from `focus`: a caster standing
 between the light and the visible region is outside the focus box and its shadow
 lands inside it.

 ## The hysteresis, and why it is a parameter

 A fit that recentres every frame is a cached shadow map thrown away every frame.
 So a scene with static casters asks for `stable` and gets two changes: the
 square is fitted `SHADOW_FIT_SLACK` larger than it needs to be, and the previous
 square is kept for as long as the focus still fits inside it. The camera then
 drifts for free and the fit steps rather than slides.

 A parameter and not the behaviour, because the slack is texel density spent in
 advance: a scene that cached nothing would be paying for a saving it is not
 collecting. Every test written against the fit itself passes `stable` false,
 which is how the two paths stay two paths.

 The kept square is dropped in one other case besides the focus leaving it: when
 the focus has shrunk to less than half of it. Otherwise a camera that zoomed out
 across a level and back again would spend the rest of the session looking at the
 coarse map it needed at the far end.

 @param light : `xyz surface-to-light in world space, w ignored. A zero direction is treated as straight up rather than producing a NaN matrix — the same value three.light refuses at the door, defended again here because this is the only place it would be silent.`
 @param bounds : `The world box of everything drawable — Scene.bounds. A unit box for an empty scene, which fits and shadows nothing. Sets the light's stand-off and the near and far planes.`
 @param focus : `The part of it worth spending texels on. A box, or — with focus_radius beside it — a sphere whose centre this is. Omitted, empty or degenerate falls back to bounds, which is what the tests that check the fit itself pass.`
 @param stable : `Whether to hold a fit that is still good rather than recentring on the focus. What a scene with static casters wants; see above for what it costs.`
 @param focus_radius : `The focus sphere's radius, or 0 for a focus that is a box. See Camera.view_sphere: a sphere is the shape a turning camera cannot resize, and it is the one MeshPass.prepare passes. Ignored once the sphere is as big as the scene, which is fitted as a box instead.`
*>
fn void ShadowMap.fit(
	&self,
	float[4] light,
	collision::Aabb3 bounds,
	collision::Aabb3 focus = { },
	bool stable = false,
	float focus_radius = 0
)
{
	Vec3 direction = { light[0], light[1], light[2] };
	float length   = direction.length();
	if (length > 1e-6f)
	{
		direction = direction * (1.0f / length);
	}
	else
	{
		direction = { 0, 1, 0 };
	}

	Vec3 centre  = bounds.center();
	float radius = bounds.extent().length();
	if (radius < 1e-4f) radius = 1.0f;

	// Straight down is the one direction `look_at` cannot use +Y for, and it is
	// also the direction a script most plausibly asks for. Any axis not parallel to
	// the light will do; +Z leaves the map's own orientation the same as the
	// world's when the light is overhead.
	Vec3 up = { 0, 1, 0 };
	if (math::abs(direction.y) > 0.999f) up = { 0, 0, 1 };

	Matrix4f view        = matrix::look_at{float}(centre + direction * (radius * 2.0f), centre, up);
	collision::Aabb3 box = bounds.transform_matrix(view);

	// Degenerate on any axis means nobody supplied one, or the camera is looking
	// away from the scene entirely. The whole box is the honest answer to both.
	Vec3 span3 = focus.size();
	bool whole_scene = span3.x <= 0.0f || span3.y <= 0.0f || span3.z <= 0.0f;
	if (whole_scene)
	{
		focus = bounds;
		focus_radius = 0;
	}

	uint texels = self.created > 0 ? self.created : self.size;

	// If a stable fit is already in hand for the same sun direction, test bounds
	// and focus against the cached light view rather than a re-centred one so a
	// dynamic object nudging `Scene.bounds` (spinning sails, rising particles)
	// does not churn the static shadow cache every frame.
	if (stable && self.has_fit && self.fit_direction == direction)
	{
		collision::Aabb3 cached_box = bounds.transform_matrix(self.fit_view);
		float cached_near = -cached_box.max.z;
		float cached_far  = -cached_box.min.z;
		if (cached_near >= self.fit_near && cached_far <= self.fit_far)
		{
			float cached_ceiling = math::max(cached_box.max.x - cached_box.min.x, cached_box.max.y - cached_box.min.y);
			bool cached_sphere = focus_radius > 1e-4f && focus_radius * 2.0f < cached_ceiling;
			collision::Aabb3 cached_lit = focus.transform_matrix(self.fit_view);
			float wanted_extent;
			if (cached_sphere)
			{
				Vec3 middle = transform_point(self.fit_view, focus.center());
				cached_lit = {
					.min = { middle.x - focus_radius, middle.y - focus_radius, cached_lit.min.z },
					.max = { middle.x + focus_radius, middle.y + focus_radius, cached_lit.max.z },
				};
				wanted_extent = focus_radius * 2.0f;
			}
			else
			{
				wanted_extent = whole_scene ? cached_ceiling : (focus.max - focus.min).length();
			}
			cached_lit.min.x = math::max(cached_lit.min.x, cached_box.min.x);
			cached_lit.min.y = math::max(cached_lit.min.y, cached_box.min.y);
			cached_lit.max.x = math::min(cached_lit.max.x, cached_box.max.x);
			cached_lit.max.y = math::min(cached_lit.max.y, cached_box.max.y);
			if (cached_lit.min.x > cached_lit.max.x || cached_lit.min.y > cached_lit.max.y) cached_lit = cached_box;
			wanted_extent *= SHADOW_FIT_SLACK;
			if (!whole_scene && wanted_extent > cached_ceiling * SHADOW_FIT_SLACK) wanted_extent = cached_ceiling * SHADOW_FIT_SLACK;
			if (cached_lit.min.x >= self.fit_low_x && cached_lit.min.y >= self.fit_low_y
				&& cached_lit.max.x <= self.fit_low_x + self.fit_extent
				&& cached_lit.max.y <= self.fit_low_y + self.fit_extent
				&& wanted_extent * 2.0f >= self.fit_extent)
			{
				float per_texel = self.fit_extent / (float)texels;
				self.light_view_projection = matrix::ortho{float}(
					self.fit_low_x, self.fit_low_x + self.fit_extent,
					self.fit_low_y, self.fit_low_y + self.fit_extent,
					self.fit_near, self.fit_far
				).mul(self.fit_view);
				self.texel = 1.0f / (float)texels;
				self.normal_offset = per_texel * SHADOW_NORMAL_OFFSET_TEXELS;
				return;
			}
		}
	}

	// The cap, and it decides which of the two focus shapes below is used as well
	// as bounding the answer: a focus at least as big as the scene *is* the scene,
	// and fitting the scene is both tighter and stiller than fitting a sphere
	// around it.
	float ceiling = math::max(box.max.x - box.min.x, box.max.y - box.min.y);
	bool sphere   = focus_radius > 1e-4f && focus_radius * 2.0f < ceiling;

	collision::Aabb3 lit = focus.transform_matrix(view);
	float extent;
	if (sphere)
	{
		Vec3 middle = transform_point(view, focus.center());
		lit = {
			.min = { middle.x - focus_radius, middle.y - focus_radius, lit.min.z },
			.max = { middle.x + focus_radius, middle.y + focus_radius, lit.max.z },
		};
		extent = focus_radius * 2.0f;
	}
	else
	{
		extent = whole_scene ? ceiling : (focus.max - focus.min).length();
	}
	lit.min.x = math::max(lit.min.x, box.min.x);
	lit.min.y = math::max(lit.min.y, box.min.y);
	lit.max.x = math::min(lit.max.x, box.max.x);
	lit.max.y = math::min(lit.max.y, box.max.y);
	if (lit.min.x > lit.max.x || lit.min.y > lit.max.y) lit = box;
	float max_extent = stable ? ceiling * SHADOW_FIT_SLACK : ceiling;
	if (stable) extent *= SHADOW_FIT_SLACK;
	if (extent > max_extent || extent <= 1e-4f) extent = max_extent;
	if (extent <= 1e-4f) extent = 1.0f;

	// A right-handed eye looks down -Z, so everything in front of it has a negative
	// z and the ortho's near and far are the *distances* — which is the sign flip
	// that turns the box's z range into them.
	float depth_pad = stable ? math::max(2.0f, radius * 0.08f) : 0.0f;
	float near = -box.max.z - depth_pad;
	float far  = -box.min.z + depth_pad;
	if (near < 0.01f) near = 0.01f;
	if (far <= near) far = near + 1.0f;

	float per_texel = extent / (float)texels;
	float low_x = (lit.min.x + lit.max.x - extent) * 0.5f;
	float low_y = (lit.min.y + lit.max.y - extent) * 0.5f;
	low_x = math::floor(low_x / per_texel) * per_texel;
	low_y = math::floor(low_y / per_texel) * per_texel;

	self.fit_direction = direction;
	self.fit_eye_center = centre;
	self.fit_eye_radius = radius;
	self.fit_view = view;
	self.fit_low_x = low_x;
	self.fit_low_y = low_y;
	self.fit_extent = extent;
	self.fit_near = near;
	self.fit_far = far;
	self.has_fit = true;

	self.light_view_projection = matrix::ortho{float}(low_x, low_x + extent, low_y, low_y + extent, near, far)
		.mul(view);

	self.texel = 1.0f / (float)texels;
	self.normal_offset = per_texel * SHADOW_NORMAL_OFFSET_TEXELS;
}

<*
 Fits the optional whole-scene far cascade using its own compact hysteresis cache
 so moving dynamic geometry does not invalidate it.
*>
fn void ShadowMap.fit_far_cascade(&self, float[4] light, collision::Aabb3 bounds, bool stable = false)
{
	ShadowMap far_fit;
	far_fit.size = self.far_size;
	far_fit.created = self.far_created > 0 ? self.far_created : self.far_size;
	if (self.far_cache.valid)
	{
		far_fit.fit_direction = self.far_cache.direction;
		far_fit.fit_eye_center = self.far_cache.eye_center;
		far_fit.fit_eye_radius = self.far_cache.eye_radius;
		far_fit.fit_view = light_view_matrix(self.far_cache.direction, self.far_cache.eye_center,
			self.far_cache.eye_radius);
		far_fit.fit_low_x = self.far_cache.low_x;
		far_fit.fit_low_y = self.far_cache.low_y;
		far_fit.fit_extent = self.far_cache.extent;
		far_fit.fit_near = self.far_cache.near;
		far_fit.fit_far = self.far_cache.far;
		far_fit.has_fit = true;
	}
	far_fit.fit(light, bounds, stable: stable);
	self.far_cache = {
		.direction = far_fit.fit_direction,
		.eye_center = far_fit.fit_eye_center,
		.eye_radius = far_fit.fit_eye_radius,
		.low_x = far_fit.fit_low_x,
		.low_y = far_fit.fit_low_y,
		.extent = far_fit.fit_extent,
		.near = far_fit.fit_near,
		.far = far_fit.fit_far,
		.valid = far_fit.has_fit,
	};
}

fn Matrix4f ShadowMap.far_projection(&self)
{
	if (!self.far_cache.valid) return matrix::IDENTITY4{float};
	Matrix4f view = light_view_matrix(self.far_cache.direction, self.far_cache.eye_center,
		self.far_cache.eye_radius);
	return matrix::ortho{float}(
		self.far_cache.low_x, self.far_cache.low_x + self.far_cache.extent,
		self.far_cache.low_y, self.far_cache.low_y + self.far_cache.extent,
		self.far_cache.near, self.far_cache.far
	).mul(view);
}

<*
 The four floats the frame block carries, as `shaders/mesh.shady` reads them.

 All zero when the pass is not live, and `w` is the one that matters: the
 shader's first line is `if (params.w <= 0.0) return 1.0`, so a frame with no
 shadow pass costs one compare per fragment and no texture taps — and the same
 line covers a script setting the intensity to zero.
*>
fn float[4] ShadowMap.params(&self)
{
	if (!self.live) return { 0, 0, 0, 0 };
	return { self.texel, self.bias, self.normal_offset, self.intensity };
}

fn float[4] ShadowMap.far_params(&self)
{
	if (!self.far_live || !self.far_cache.valid) return { 0, 0, 0, 0 };
	uint texels = self.far_created > 0 ? self.far_created : self.far_size;
	if (texels == 0) return { 0, 0, 0, 0 };
	float inv = 1.0f / (float)texels;
	float normal_offset = (self.far_cache.extent * inv) * SHADOW_NORMAL_OFFSET_TEXELS;
	return { inv, self.bias, normal_offset, self.intensity };
}

<*
 What the last fit came out as, in world units — `three.light.shadow.fit`.

 Six numbers rather than a picture. `three.debug.view = 'shadowMap'` answers "is
 anything in the map" as an inset; this answers "is the fit where the author
 thinks it is", which is the better shape for it — a number is the only one of
 the two a headless run can assert on.

 `extent` is the one to read first. It is the world width of the square the map
 covers, so `extent / size` is the world size of a texel and is what decides
 whether a shadow has an edge or a staircase. A scene that looks like it has no
 shadows and reports an extent of 400 has its texels somewhere else.
*>
struct ShadowFit
{
	// Whether a shadow pass ran on the last frame. False here and a frame with no
	// shadows in it needs no further explanation.
	bool live;
	// The centre of the fitted box, in world space.
	Vec3 centre;
	// How wide the square is, in world units. The square is `fit`'s doing — a
	// rotation cannot change it, which is what stops the edges boiling.
	float extent;
	// The light's near and far planes, in world units along its own direction.
	// These come from the whole scene's bounds and not from the focus box: a caster
	// standing between the light and the visible region has to be in range or its
	// shadow does not land.
	float near;
	float far;
	// The world size of one texel — `extent` divided by the map's real size. The
	// number that decides how a shadow edge reads.
	float texel;
}

<*
 Reads the fit back.

 The inverse is written out rather than taken. `fit_view` is a `look_at` matrix,
 so its rotation is orthonormal and its inverse is the transpose with the
 translation undone first — nine multiplies against a general 4x4 inversion that
 can fail and would have to be handled. It is also why this cannot silently
 disagree with `fit`: they are the same nine numbers read in the two orders.

 @return `A zeroed report when nothing has been fitted yet, which is a scene that has never turned shadows on.`
*>
fn ShadowFit ShadowMap.report(&self)
{
	if (!self.has_fit) return { };

	uint texels     = self.created > 0 ? self.created : self.size;
	float per_texel = texels > 0 ? self.fit_extent / (float)texels : 0.0f;

	// The centre of the fitted box in light space: the middle of the square, and
	// halfway down the depth range. A right-handed eye looks down -Z, which is the
	// sign that turns the near and far *distances* back into a coordinate.
	Vec3 middle = {
		self.fit_low_x + self.fit_extent * 0.5f,
		self.fit_low_y + self.fit_extent * 0.5f,
		-(self.fit_near + self.fit_far) * 0.5f,
	};

	float[<16>] v = self.fit_view.m;
	Vec3 d        = { middle.x - v[12], middle.y - v[13], middle.z - v[14] };
	Vec3 centre = {
		v[0] * d.x + v[1] * d.y + v[2] * d.z,
		v[4] * d.x + v[5] * d.y + v[6] * d.z,
		v[8] * d.x + v[9] * d.y + v[10] * d.z,
	};

	return {
		.live = self.live,
		.centre = centre,
		.extent = self.fit_extent,
		.near = self.fit_near,
		.far = self.fit_far,
		.texel = per_texel,
	};
}

fn void ShadowMap.free(&self, Gpu* gpu)
{
	if (self.pipeline_ready)
	{
		self.pipeline.free(gpu);
		self.rigid_pipeline.free(gpu);
		self.preskinned_pipeline.free(gpu);
	}
	self.pipeline_ready = false;
	if (self.cutout_ready)
	{
		self.cutout_pipeline.free(gpu);
		self.rigid_cutout_pipeline.free(gpu);
		self.preskinned_cutout_pipeline.free(gpu);
	}
	self.cutout_ready = false;
	self.cutout_refused = false;
}

fn Matrix4f point_shadow_matrix(Light light, uint face)
{
	Vec3[6] directions = { { 1, 0, 0 }, { -1, 0, 0 }, { 0, 1, 0 }, { 0, -1, 0 }, { 0, 0, 1 }, { 0, 0, -1 } };
	Vec3[6] ups = { { 0, -1, 0 }, { 0, -1, 0 }, { 0, 0, 1 }, { 0, 0, -1 }, { 0, -1, 0 }, { 0, -1, 0 } };
	Vec3 eye = { light.direction[0], light.direction[1], light.direction[2] };
	float far_plane = light.direction[3];
	float near_plane = math::max(far_plane * 0.001f, math::min(0.01f, far_plane * 0.5f));
	return matrix::perspective{float}(math::PI / 2.0f, 1.0f, near_plane, far_plane)
		* matrix::look_at{float}(eye, eye + directions[face], ups[face]);
}

fn void PointShadowMap.free(&self, Gpu* gpu)
{
	*self = { };
}
