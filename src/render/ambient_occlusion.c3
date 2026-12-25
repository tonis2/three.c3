module three;

import std::io;
import std::math;
import std::math::matrix;
import vk;

const float AO_DEFAULT_RADIUS = 1.0f;
const float AO_DEFAULT_INTENSITY = 1.0f;
const float AO_DEFAULT_BIAS = 0.02f;

struct AmbientOcclusionSettings
{
	bool enabled;
	float radius;
	float intensity;
	float bias;
}

const AmbientOcclusionSettings DEFAULT_AMBIENT_OCCLUSION = {
	.enabled = false,
	.radius = AO_DEFAULT_RADIUS,
	.intensity = AO_DEFAULT_INTENSITY,
	.bias = AO_DEFAULT_BIAS,
};

<*
 The ambient occlusion pass's push block: `shaders/ambient_occlusion.shady`'s
 whole view of the frame, one view at a time.
*>
struct AoPush
{
	Matrix4f inverse_view_projection;
	// The view's rectangle in full-resolution pixels: x, y, width, height.
	float[4] view_rect;
	// x intensity, y radius, z bias.
	float[4] settings;
	// xy the full-resolution target's size, zw the half-resolution images'.
	float[4] target;
}

const PushFieldLayout[*] AO_PUSH_FIELDS = {
	{ "inverse_view_projection", 0, 64 },
	{ "view_rect", 64, 16 },
	{ "settings", 80, 16 },
	{ "target", 96, 16 },
};

$assert AoPush::size == 112 : "AoPush no longer matches shaders/ambient_occlusion.shady";

<* Axis of one separable ambient occlusion bilateral blur pass. *>
enum AoBlurAxis : char
{
	HORIZONTAL,
	VERTICAL,
}

<* Push block for `shaders/ambient_occlusion_blur.shady`. *>
struct AoBlurPush
{
	Matrix4f inverse_view_projection;
	float[4] view_rect;
	// xy step axis in half-res texels, z world-space radius, w unused.
	float[4] direction;
	// xy full-resolution target size, zw half-resolution image size.
	float[4] target;
}

const PushFieldLayout[*] AO_BLUR_PUSH_FIELDS = {
	{ "inverse_view_projection", 0, 64 },
	{ "view_rect", 64, 16 },
	{ "direction", 80, 16 },
	{ "target", 96, 16 },
};

$assert AoBlurPush::size == 112 : "AoBlurPush no longer matches shaders/ambient_occlusion_blur.shady";

// How much of the sky each pixel sees; the mesh shader reads it filtered.
const vk::Format AO_FORMAT = FORMAT_R8_UNORM;

<*
 Screen-space ambient occlusion in two passes at half the target's size: the
 visible geometry depth-only into `depth`, then `ambient_occlusion.shady` over it
 into `result`. The mesh shader reads `result` once per pixel, late, so the
 occlusion is no weight on the lighting loop.

 Both images have a layer per view of the target. A multiview target draws the
 depth of both eyes in one pass and then works out each eye's layer on its own;
 the mesh shader reads `result` as an array either way. `extent` is one view's.
*>
struct AmbientOcclusion
{
	inline AmbientOcclusionSettings settings;
	LayeredImage depth;
	LayeredImage result;
	LayeredImage scratch;
	// 2D view of layer 0 when `views == 1` (`result.whole.view` is a 2D array view).
	vk::ImageView result_2d_view;
	vk::Sampler sampler;
	vk::Sampler linear;
	vk::Format format;
	vk::Extent2D extent;
	vk::Extent2D result_extent;
	uint views;
	MeshPipeline pipeline;
	MeshPipeline blur_pipeline;
	// The depth programs with a view mask, for a multiview target. A one-view
	// target draws with the shadow map's own.
	MeshPipeline eyes_pipeline;
	MeshPipeline eyes_rigid_pipeline;
	MeshPipeline eyes_cutout_pipeline;
	MeshPipeline eyes_rigid_cutout_pipeline;
	bool live;
}

fn void AmbientOcclusion.apply(&self, AmbientOcclusionSettings settings)
{
	self.settings = settings;
	self.live = false;
}

<*
 The pipelines and samplers once, the two images whenever the target's size or
 view count changes.

 @param extent : "One view's size, full resolution"
 @param cutouts : "Whether the scene has alpha-tested casters a multiview depth pass needs a pipeline for"
*>
fn void? AmbientOcclusion.ensure(&self, Gpu* gpu, vk::Extent2D extent, uint views = 1, bool cutouts = false)
{
	if (self.pipeline.handle == null)
	{
		@pool()
		{
			ShaderModule mod = compile_shader(ShaderPass.AMBIENT_OCCLUSION)!;
			defer mod.free();
			if (!mod.ok)
			{
				io::eprintn(mod.diagnostic);
				return SHADER_COMPILE_FAILED~;
			}
			self.pipeline.init_post(gpu, &mod, AO_FORMAT, AO_PUSH_FIELDS[..])!;
		};
	}
	if (self.blur_pipeline.handle == null)
	{
		@pool()
		{
			ShaderModule mod = compile_shader(ShaderPass.AMBIENT_OCCLUSION_BLUR)!;
			defer mod.free();
			if (!mod.ok)
			{
				io::eprintn(mod.diagnostic);
				return SHADER_COMPILE_FAILED~;
			}
			self.blur_pipeline.init_post(gpu, &mod, AO_FORMAT, AO_BLUR_PUSH_FIELDS[..])!;
		};
	}
	if (self.sampler == null) self.sampler = gpu.clamp_sampler(FILTER_NEAREST)!;
	if (self.linear == null) self.linear = gpu.clamp_sampler(FILTER_LINEAR)!;

	if (self.format == FORMAT_UNDEFINED)
	{
		vk::FormatFeatureFlags wanted = FORMAT_FEATURE_DEPTH_STENCIL_ATTACHMENT_BIT | FORMAT_FEATURE_SAMPLED_IMAGE_BIT;
		vk::Format picked = vk::findDepthFormat(features: wanted, device: gpu.pdevice);
		if (!gpu.has_format_features(picked, wanted)) return SHADOW_FORMAT_UNSUPPORTED~;
		self.format = picked;
	}

	if (views > 1)
	{
		uint mask = (1u << views) - 1;
		if (self.eyes_pipeline.handle == null)
		{
			build_depth_pipeline(gpu, &self.eyes_pipeline, self.format, view_mask: mask,
				rigid_pipeline: &self.eyes_rigid_pipeline)!;
		}
		if (cutouts && self.eyes_cutout_pipeline.handle == null)
		{
			build_depth_pipeline(gpu, &self.eyes_cutout_pipeline, self.format, cutout: true, view_mask: mask,
				rigid_pipeline: &self.eyes_rigid_cutout_pipeline)!;
		}
	}

	if (self.depth.exists() && self.views == views && self.extent.width == extent.width
		&& self.extent.height == extent.height) return;
	if (self.depth.exists()) self.destroy_image(gpu);

	vk::Extent2D half = { (extent.width + 1) / 2, (extent.height + 1) / 2 };
	self.depth = gpu.create_layered_image(self.format, half, views,
		IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | IMAGE_USAGE_SAMPLED_BIT, IMAGE_ASPECT_DEPTH_BIT)!;
	defer catch self.depth.destroy(gpu);
	// An array view even of one layer: the mesh shader samples it as one.
	self.result = gpu.create_layered_image(AO_FORMAT, half, views,
		IMAGE_USAGE_COLOR_ATTACHMENT_BIT | IMAGE_USAGE_SAMPLED_BIT, array: true)!;
	defer catch self.result.destroy(gpu);
	self.scratch = gpu.create_layered_image(AO_FORMAT, half, views,
		IMAGE_USAGE_COLOR_ATTACHMENT_BIT | IMAGE_USAGE_SAMPLED_BIT)!;
	defer catch self.scratch.destroy(gpu);
	if (views == 1)
	{
		self.result_2d_view = gpu.create_layer_view(self.result.whole.image, AO_FORMAT, IMAGE_ASPECT_COLOR_BIT, 0, 1)!;
	}
	self.extent = extent;
	self.result_extent = half;
	self.views = views;
}

fn void AmbientOcclusion.begin(&self, vk::CommandBuffer cmd)
{
	vk::cmdPipelineBarrier2(cmd, &&vk::dependencyInfo().setImageMemoryBarriers({ depth_open_barrier(self.depth.whole.image, true) }));
	uint mask = self.views > 1 ? (1u << self.views) - 1 : 0;
	begin_depth_rendering(cmd, self.depth.whole.view, self.result_extent, view_mask: mask);
}

<*
 Points the depth pass at one view's half-size rectangle. Fractional, so the
 half-size grid lines up with the full one exactly.

 @param rect : "The view's rectangle in full-resolution pixels"
*>
fn void AmbientOcclusion.depth_view(&self, vk::CommandBuffer cmd, vk::Rect2D rect)
{
	float x = (float)rect.offset.x * 0.5f;
	float y = (float)rect.offset.y * 0.5f;
	float width = (float)rect.extent.width * 0.5f;
	float height = (float)rect.extent.height * 0.5f;
	vk::cmdSetViewport(cmd, 0, 1, (vk::Viewport[]) { {
		.x = x, .y = y + height, .width = width, .height = -height, .minDepth = 0.0, .maxDepth = 1.0 } });
	vk::cmdSetScissor(cmd, 0, 1, (vk::Rect2D[]) { half_rect(rect) });
}

// The half-size texels a full-resolution rectangle touches.
fn vk::Rect2D half_rect(vk::Rect2D rect) @local
{
	int x0 = rect.offset.x / 2;
	int y0 = rect.offset.y / 2;
	int x1 = (rect.offset.x + (int)rect.extent.width + 1) / 2;
	int y1 = (rect.offset.y + (int)rect.extent.height + 1) / 2;
	return { .offset = { x0, y0 }, .extent = { (uint)(x1 - x0), (uint)(y1 - y0) } };
}

<*
 Ends the depth pass and readies both images: depth to be sampled, `result` to
 be drawn by `begin_result`.
*>
fn void AmbientOcclusion.end(&self, vk::CommandBuffer cmd)
{
	vk::cmdEndRendering(cmd);
	vk::cmdPipelineBarrier2(cmd, &&vk::dependencyInfo().setImageMemoryBarriers({
		depth_sample_barrier(self.depth.whole.image), color_attachment_barrier(self.result.whole.image) }));
}

fn vk::ImageView AmbientOcclusion.result_layer_view(&self, uint layer)
{
	return self.views == 1 ? self.result_2d_view : self.result.layer_view(layer);
}

<*
 Opens one layer of `result` for `draw_view`, reading the same layer of depth.
 Every texel a view covers is drawn, and nothing reads outside the views, so
 nothing is cleared.
*>
fn void AmbientOcclusion.begin_result(&self, vk::CommandBuffer cmd, uint layer)
{
	vk::RenderingAttachmentInfo color = vk::renderingAttachmentInfo().setImageView(self.result_layer_view(layer))
		.setImageLayout(IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL)
		.setLoadOp(ATTACHMENT_LOAD_OP_DONT_CARE)
		.setStoreOp(ATTACHMENT_STORE_OP_STORE);
	vk::RenderingInfo rendering = vk::renderingInfo().setRenderArea({ .extent = self.result_extent }).setLayerCount(1)
		.setColorAttachments({ color });
	vk::cmdBeginRendering(cmd, &rendering);
	vk::cmdBindPipeline(cmd, PIPELINE_BIND_POINT_GRAPHICS, self.pipeline.handle);
	SampledBindings samplers;
	samplers.add(0, sampled_with(self.sampler, self.depth.layer_view(layer)));
	samplers.push(cmd, &self.pipeline);
}

fn void AmbientOcclusion.end_result(&self, vk::CommandBuffer cmd) => vk::cmdEndRendering(cmd);

<*
 Works out one view's occlusion into its half-size rectangle of `result`.

 @param rect : "The view's rectangle in full-resolution pixels"
*>
fn void AmbientOcclusion.draw_view(&self, vk::CommandBuffer cmd, vk::Rect2D rect, Matrix4f view_projection)
{
	set_viewport_rect(cmd, half_rect(rect), false);

	AoPush push = {
		.inverse_view_projection = invert(view_projection),
		.view_rect = rect_floats(rect),
		.settings = { self.intensity, self.radius, self.bias, 0 },
		.target = { (float)self.extent.width, (float)self.extent.height,
			(float)self.result_extent.width, (float)self.result_extent.height },
	};
	vk::cmdPushConstants(cmd, self.pipeline.layout, self.pipeline.shader.stages, 0, AoPush::size, &push);
	vk::cmdDraw(cmd, 3, 1, 0, 0);
}

<*
 Transition the bilateral blur source and destination images for `axis`.

 @param cmd : "Command buffer recording the occlusion pass"
 @param axis : "Blur pass axis (`HORIZONTAL` reads `result` into `scratch`; `VERTICAL` writes back into `result`)"
*>
fn void AmbientOcclusion.transition_blur(&self, vk::CommandBuffer cmd, AoBlurAxis axis)
{
	vk::Image src = axis == AoBlurAxis.HORIZONTAL ? self.result.whole.image : self.scratch.whole.image;
	vk::Image dst = axis == AoBlurAxis.HORIZONTAL ? self.scratch.whole.image : self.result.whole.image;
	vk::cmdPipelineBarrier2(cmd, &&vk::dependencyInfo().setImageMemoryBarriers({
		shader_read_barrier(src), color_attachment_barrier(dst) }));
}

<*
 Open one layer of the blur destination and bind its source AO and depth views.

 @param cmd : "Command buffer recording the occlusion pass"
 @param layer : "View layer index to blur"
 @param axis : "Blur pass axis selecting source and destination images"
*>
fn void AmbientOcclusion.begin_blur(&self, vk::CommandBuffer cmd, uint layer, AoBlurAxis axis)
{
	vk::ImageView src_view = axis == AoBlurAxis.HORIZONTAL
		? self.result_layer_view(layer)
		: self.scratch.layer_view(layer);
	vk::ImageView dst_view = axis == AoBlurAxis.HORIZONTAL
		? self.scratch.layer_view(layer)
		: self.result_layer_view(layer);
	vk::RenderingAttachmentInfo color = vk::renderingAttachmentInfo().setImageView(dst_view)
		.setImageLayout(IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL)
		.setLoadOp(ATTACHMENT_LOAD_OP_DONT_CARE)
		.setStoreOp(ATTACHMENT_STORE_OP_STORE);
	vk::RenderingInfo rendering = vk::renderingInfo().setRenderArea({ .extent = self.result_extent }).setLayerCount(1)
		.setColorAttachments({ color });
	vk::cmdBeginRendering(cmd, &rendering);
	vk::cmdBindPipeline(cmd, PIPELINE_BIND_POINT_GRAPHICS, self.blur_pipeline.handle);
	SampledBindings samplers;
	samplers.add(0, sampled_with(self.sampler, src_view));
	samplers.add(1, sampled_with(self.sampler, self.depth.layer_view(layer)));
	samplers.push(cmd, &self.blur_pipeline);
}

<*
 Run one separable bilateral blur pass over a view's half-resolution rectangle.

 @param cmd : "Command buffer recording the occlusion pass"
 @param rect : "The view's rectangle in full-resolution pixels"
 @param view_projection : "View-projection matrix matching the depth buffer"
 @param axis : "Blur axis (`HORIZONTAL` or `VERTICAL`)"
*>
fn void AmbientOcclusion.draw_blur_view(&self, vk::CommandBuffer cmd, vk::Rect2D rect, Matrix4f view_projection,
	AoBlurAxis axis)
{
	set_viewport_rect(cmd, half_rect(rect), false);
	float[4] dir = axis == AoBlurAxis.HORIZONTAL
		? (float[4]){ 1.0f, 0.0f, self.radius, 0.0f }
		: (float[4]){ 0.0f, 1.0f, self.radius, 0.0f };
	AoBlurPush push = {
		.inverse_view_projection = invert(view_projection),
		.view_rect = rect_floats(rect),
		.direction = dir,
		.target = { (float)self.extent.width, (float)self.extent.height,
			(float)self.result_extent.width, (float)self.result_extent.height },
	};
	vk::cmdPushConstants(cmd, self.blur_pipeline.layout, self.blur_pipeline.shader.stages, 0, AoBlurPush::size, &push);
	vk::cmdDraw(cmd, 3, 1, 0, 0);
}

// Closes `result` for the scene pass to sample.
fn void AmbientOcclusion.finish(&self, vk::CommandBuffer cmd)
{
	vk::cmdPipelineBarrier2(cmd, &&vk::dependencyInfo().setImageMemoryBarriers({ shader_read_barrier(self.result.whole.image) }));
}

fn vk::DescriptorImageInfo AmbientOcclusion.descriptor(&self) => sampled_with(self.linear, self.result.whole.view);

fn usz AmbientOcclusion.bytes(&self)
{
	usz bytes = self.depth.exists() ? (usz)self.depth.whole.memory.size : 0;
	bytes += self.result.exists() ? (usz)self.result.whole.memory.size : 0;
	return bytes + (self.scratch.exists() ? (usz)self.scratch.whole.memory.size : 0);
}

fn void AmbientOcclusion.destroy_image(&self, Gpu* gpu)
{
	if (self.result_2d_view != null) gpu.retire_memory({}, self.result_2d_view);
	self.result_2d_view = (vk::ImageView)null;
	self.depth.free(gpu);
	self.result.free(gpu);
	self.scratch.free(gpu);
	self.extent = { };
	self.result_extent = { };
}

fn void AmbientOcclusion.free(&self, Gpu* gpu)
{
	if (self.depth.exists()) self.destroy_image(gpu);
	if (self.sampler != null) gpu.retire_memory({}, sampler: self.sampler);
	if (self.linear != null) gpu.retire_memory({}, sampler: self.linear);
	if (self.pipeline.handle != null) gpu.retire_pipeline(self.pipeline);
	if (self.blur_pipeline.handle != null) gpu.retire_pipeline(self.blur_pipeline);
	if (self.eyes_pipeline.handle != null) gpu.retire_pipeline(self.eyes_pipeline);
	if (self.eyes_rigid_pipeline.handle != null) gpu.retire_pipeline(self.eyes_rigid_pipeline);
	if (self.eyes_cutout_pipeline.handle != null) gpu.retire_pipeline(self.eyes_cutout_pipeline);
	if (self.eyes_rigid_cutout_pipeline.handle != null) gpu.retire_pipeline(self.eyes_rigid_cutout_pipeline);
	*self = { };
}
