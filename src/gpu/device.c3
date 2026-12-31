<*
 Instance, physical device selection, logical device, queues, allocator.

 ## Scalar block layout on this machine

 Measured on an Apple M5 against the KosmicKrisp vulkan.c3l bundles:

 scalarBlockLayout    true
 bufferDeviceAddress  true
 dynamicRendering     true
 pushDescriptor       true       <- no descriptor pools anywhere
 fillModeNonSolid     false      <- wireframes are line-list index buffers
 maxPushConstantsSize 256        <- budget stays 128, the portable minimum

 So `-force-glsl-scalar-layout` is legal here and the `float4`-never-`float3` tax
 does not apply. It is still queried rather than assumed
 (`Gpu.limits.scalar_block_layout`) and printed by `Gpu.report`: versions differ,
 a checkout without the bundled driver runs on whatever ICD the loader discovers,
 and a driver that gained `fillModeNonSolid` would still have to be asked.
 Nothing in this project may read any of these at compile time.

 ## KosmicKrisp only — MoltenVK is not supported

 The driver is the one vulkan.c3l bundles: KosmicKrisp, a conformant Vulkan 1.3
 implementation on Metal. Nothing here is written against the portability subset,
 so a portability implementation is turned away rather than partly accommodated,
 in two places that cost nothing:

 - `create_instance` does not enable `VK_KHR_portability_enumeration`, so the
 loader never enumerates their physical devices;
 - `select_device` skips any device advertising `VK_KHR_portability_subset`, and
 says so through `PORTABILITY_DRIVER_ONLY` when that leaves nothing.

 On macOS a checkout without the bundled driver needs an installed KosmicKrisp;
 an installed MoltenVK is not a fallback.

 ## Validation goes to the script, not to stdout

 A message printed to a terminal is invisible to the agent that caused it, and
 the agent is the only caller that can act on it — so validation errors are
 routed into the thrown JS exception.

 The messenger below is this project's rather than `vk::setupDebugMessenger`, for
 three reasons that one cannot give: it carries a `pUserData`, so the callback
 can reach somewhere other than stdout; it drops VERBOSE, which the vendored one
 subscribes to only in order to print it; and it keeps `pMessageIdName`, which is
 the difference between a message an agent can look up and one it can only read.

 The sink is single-threaded, and that is an assumption rather than a guarantee.
 The spec allows the driver to call the messenger on any thread. Here every
 Vulkan call is made from the one thread that owns the loop (`main.c3`,
 `mcp/server.c3`), so the callback arrives on that thread too and the sink is not
 locked. A future worker thread submitting work would have to bring a lock.
*>
module three;

import std::io;
import std::collections::list;
import vk;

excuse
	NO_BUFFER_DEVICE_ADDRESS, NO_DYNAMIC_RENDERING, NO_PUSH_DESCRIPTOR, NO_SHADER_DRAW_PARAMETERS, NO_SUITABLE_GPU,
	PORTABILITY_DRIVER_ONLY;

<*
 What the selected device actually reports. Nothing optional is assumed: the
 bundled driver and an installed one are different builds, and neither promises
 the other's optional features.
*>
struct GpuLimits
{
	bool scalar_block_layout;
	bool buffer_device_address;
	bool dynamic_rendering;
	bool push_descriptor;
	// `VK_KHR_cooperative_matrix`: the shader-side matrix tiles a workgroup
	// computes together. Optional - the extension is only requested of a
	// device that has it - so anything built on it must ask first.
	bool cooperative_matrix;
	// `VK_EXT_fragment_density_map` with plain (non-subsampled) attachments, the
	// only kind this renderer draws into. Optional, and asked for only by XR.
	bool fragment_density_map;
	vk::Extent2D fragment_density_texel_min;
	vk::Extent2D fragment_density_texel_max;
	// One draw for both eyes through a view mask. Core since 1.1 and enabled
	// with the rest of `v11`; the pipelines that use it also need two views.
	bool multiview;
	// The driver's pipeline cache cannot be trusted with a multiview pipeline,
	// so those are built without it (`GraphicsPipeline.build`). KosmicKrisp
	// lowers a vertex shader for its view mask but leaves the mask out of the
	// vertex stage's cache key (`kk_hash_graphics_state`, Mesa main as of
	// 2026-11): a pipeline cached for one view hands its vertex shader to a
	// two-view one, and the second eye draws nothing.
	bool multiview_cache_broken;
	// The sample counts a rendering with both a colour and a depth attachment may
	// use: what MSAA can ask for.
	vk::SampleCountFlags msaa_counts;
	// `gl_BaseInstance` in a shader with no vertex input — how the UI's one
	// instanced draw tells six vertices which drawing they belong to. A
	// `VkPhysicalDeviceVulkan11Features` member, and `v11` is handed to
	// `deviceCreateInfo` unchanged, so it is enabled exactly where it is
	// supported. Read here so a device that cannot do it fails by name.
	bool shader_draw_parameters;
	bool fill_mode_non_solid;
	// Core Vulkan 1.0 indirect features enabled when the physical device supports them.
	bool multi_draw_indirect;
	bool draw_indirect_first_instance;
	uint max_draw_indirect_count;
	uint max_push_constants_size;
	// What bounds `MATERIAL_TEXTURE_LIMIT`, read so the sum in its header can be
	// checked against a real device rather than only against the spec's mandatory
	// minimum of 16 for the two per-stage numbers and 32 for the push one. A
	// combined image sampler spends one of each per-stage limit at once, so the
	// smaller of the two is the answer for a material.
	uint max_per_stage_samplers;
	uint max_per_stage_sampled_images;
	uint max_push_descriptors;
	<*
	 Whether this device can hold one array of every texture in the scene: a
	 runtime-sized descriptor array, partially bound, written after the set is
	 bound and indexed by a value that differs between lanes.

	 All five features together, because four of them alone build nothing.
	 `TextureTable` is the only reader and the old per-material push descriptors
	 stay the path when this is false.
	*>
	bool bindless;
	// What an update-after-bind set may hold, per stage and per set. A combined
	// image sampler spends one of each pair, so `TextureTable` takes the smallest
	// of the four.
	uint max_update_after_bind_sampled_images;
	uint max_update_after_bind_samplers;
	uint max_set_update_after_bind_sampled_images;
	uint max_set_update_after_bind_samplers;
	// Nanoseconds per timestamp tick. Meaningless unless `timestamps` is true — a
	// device that cannot write a timestamp may report anything here.
	float timestamp_period;
	// Both halves, because `gpu/timing.c3` needs both. The queue has to be able to
	// write a timestamp at all (`timestampComputeAndGraphics`), and the host has
	// to be able to recycle the query without a command buffer (`hostQueryReset`)
	// — resetting from the host is what lets the reset sit beside the fence wait
	// instead of inside the recording, where it would have to be ordered against a
	// submission that has not happened yet.
	bool timestamps;
	// Fragment shader invocation counts for the scene pass — `pipelineStatisticsQuery`,
	// a core feature handed to `deviceCreateInfo` unchanged, plus `hostQueryReset`
	// for the same reason `timestamps` needs it.
	bool pipeline_statistics;
	// What the *device* reports, not what `create_instance` asked for. The
	// instance's `apiVersion` is a ceiling; this is the answer, and it decides
	// whether a 1.4 core feature struct may be chained into `deviceCreateInfo` at
	// all — handing one to a 1.3 device is invalid usage rather than a struct it
	// politely walks past.
	uint api_version;
	// `dynamicRenderingLocalRead`, core in 1.4: reading an attachment written
	// earlier in the same `cmdBeginRendering` block, at the same pixel. Enabled
	// wherever it is offered and used by nothing yet — it is what would fuse the
	// pointwise post passes, at no image and no barrier.
	bool dynamic_rendering_local_read;
	// What a compute dispatch is bounded by, for `three.compute.limits`: where a
	// binding may start inside a buffer, how much of one it may cover, the
	// workgroup's shared memory and thread count, the subgroup width a
	// reduction can lean on, and the largest single allocation.
	ulong min_storage_buffer_offset_alignment;
	uint max_storage_buffer_range;
	uint max_compute_shared_memory;
	uint max_compute_workgroup_invocations;
	uint subgroup_size;
	// Whether a compute pipeline may be asked for a subgroup size, and the
	// sizes it may ask for (Vulkan 1.3's subgroup size control).
	bool subgroup_size_control;
	uint min_subgroup_size;
	uint max_subgroup_size;
	ulong max_memory_allocation_size;
	// What a storage image may be, for `gpu/storage_image.c3` and the compute
	// post passes. Read off the same core features struct handed to
	// `deviceCreateInfo` unchanged, so each is enabled exactly where it is
	// reported. The formats outside shady's core thirteen (`rg16f`,
	// `r11f_g11f_b10f`, ...) need the first; an `image2d<float4>`, whose format
	// the host picks, needs the next two for whichever of reading and writing it
	// does; a fragment shader that stores to one needs the fourth.
	bool storage_image_extended_formats;
	bool storage_image_read_without_format;
	bool storage_image_write_without_format;
	bool fragment_stores_and_atomics;
	// Four is the spec's floor, and four is what a portable pass may count on -
	// a post pass's output and its own images are all spent from this.
	uint max_per_stage_storage_images;
	uint[3] max_compute_workgroup_size;
	uint max_image_dimension_2d;
	// `VK_KHR_video_decode_h264` hardware H.264 decode queue available on this device.
	bool video_decode_h264;
	uint vendor_id;
	// True for tile-based GPUs (Adreno, Mali, PowerVR, Apple TBDR) where tile
	// traffic, transient MSAA resolves, and LRZ matter more than desktop heuristics.
	bool is_tiler;
	char[256] device_name;
}

<*
 The Vulkan version the instance asks for.

 `apiVersion` is a ceiling, not a demand, and the natural reading is the opposite
 one. It declares the highest version this code is written against; a device
 reporting less still works and simply may not be handed 1.4 core entry points,
 which is what `GpuLimits.api_version` is read for. Raising this does not narrow
 what `select_device` accepts.

 The one loader that would refuse is a Vulkan 1.0 one — implementations at 1.1
 and above must not return `ERROR_INCOMPATIBLE_DRIVER` for *any* `apiVersion` —
 and it is detected the way the spec says to: `vkEnumerateInstanceVersion` is
 simply absent from a 1.0 loader. Asking and taking the lower of the two costs
 one call at startup.
*>
fn bool is_tiler_vendor(uint vendor_id) @local
{
	// Qualcomm Adreno, ARM Mali, Imagination PowerVR, Apple TBDR, Broadcom VideoCore.
	switch (vendor_id)
	{
		case 0x5143: // Qualcomm
		case 0x13B5: // ARM
		case 0x1010: // ImgTec / PowerVR
		case 0x106B: // Apple
		case 0x14E4: // Broadcom
			return true;
		default:
			return false;
	}
}

fn uint wanted_api_version()
{
	const uint V1_0 = vk::@makeApiVersion(0, 1, 0, 0);
	const uint V1_4 = vk::@makeApiVersion(0, 1, 4, 0);

	if (vk::vkEnumerateInstanceVersion == null) return V1_0;

	uint loader;
	if (catch vk::enumerateInstanceVersion(&loader)) return V1_0;
	return loader < V1_4 ? loader : V1_4;
}

// The layer that produces the messages, and the instance extension that carries
// them. Named once because `create_instance` asks whether the first is installed
// and `Gpu.init` asks whether the second was enabled.
const ZString VALIDATION_LAYER      = "VK_LAYER_KHRONOS_validation";
const ZString DEBUG_UTILS_EXTENSION = "VK_EXT_debug_utils";

// Spelled out because vulkan.c3l declares the severity bits in a `constdef`,
// whose members are only visible unqualified inside module vk. Every other use
// here is inferred from a builder's parameter type; this one is a comparison and
// has nothing to infer from.
const uint SEVERITY_ERROR @local = (uint)vk::DebugUtilsMessageSeverityFlagBitsEXT
	.DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT;

<*
 What the debug messenger heard, kept apart by severity.

 Two buffers rather than one tagged buffer because the two are answered with
 differently: an ERROR becomes the exception the script gets back, a WARNING
 becomes a line in its log. One buffer would mean the runtime parsing its own
 text back out to tell them apart.

 Null and unallocated when validation is off. The messenger that fills this does
 not exist then, and every `DString` call used here is null-safe.
*>
struct ValidationSink
{
	DString errors;
	DString warnings;
	// Armed for the length of one script run and nothing else. Off means print.
	bool capturing;
}

struct Gpu
{
	vk::Instance instance;
	vk::DebugUtilsMessengerEXT debug;
	// Externally owned: created from the window, freed by whoever made it. Null in
	// headless mode, and every path here has to cope with that.
	vk::SurfaceKHR surface;
	vk::PhysicalDevice pdevice;
	vk::Device handle;
	vk::DeviceQueue graphics;
	vk::DeviceQueue video_decode;
	vk::MemoryAllocator allocator;
	GpuLimits limits;
	// Whether validation is *running*, not whether it was asked for. A machine
	// with no Khronos layer installed sets this false even under `--debug`, and
	// `js/runtime.c3` reads it to decide whether there is a sink worth arming.
	bool validation;
	ValidationSink sink;
	// GPU objects given back but not yet destroyable — see `gpu/retire.c3`. Lives
	// on the device rather than on whatever owns the objects, because the frames
	// in flight are a property of the device and two owners retiring into two
	// queues would each have to be swept from the frame loop separately.
	DeletionQueue deletions;
	// The driver's own `VkPipelineCache`, warmed off disk — `gpu/driver_cache.c3`.
	// On the device for the same reason the queue is, and a stronger one: its
	// validity *is* the device's `pipelineCacheUUID`.
	DriverCache driver_cache;
	// Every uploaded texture, at the slot `Assets` gave it. Empty and unbuilt on a
	// device without descriptor indexing — see `TextureTable`.
	TextureTable texture_table;
}

<*
 Is the Khronos validation layer installed on this machine?

 Asked rather than assumed. `vkCreateInstance` fails outright with
 ERROR_LAYER_NOT_PRESENT when handed a layer that is not there, so naming the
 layer unconditionally would mean a machine without the Vulkan SDK cannot start
 three.c3 at all. A machine that cannot run the diagnostics should still run the
 scripts.

 Not cached. It is only asked when validation was requested, it costs one
 enumeration at startup, and a `false` cached from before `vk::init()` bound the
 loader would be a lie with no expiry.

 It answers about the *machine*, and nothing else. Whether this run wants the
 layer is `--debug`, which its two callers already hold: `create_instance` gates
 the layer and the extension on `validate && validation_layer_present()`, and
 `Gpu.init` gates the messenger on the same conjunction. So a run that did not
 ask never reaches here at all — the short circuit is what makes the enumeration
 cost nothing in an ordinary run — and the two questions stay separate, which is
 what lets a test ask for validation on a build the CLI did not.
*>
fn bool validation_layer_present()
{
	vk::StringList? installed = vk::getValidationLayers();
	if (catch err = installed) return false;
	defer installed.release();
	return installed.contains(VALIDATION_LAYER.str_view());
}

<*
 What an OpenXR runtime asks of the device it composites from: extensions on
 the instance and device, and which physical device to use. Null on every run
 that is not an XR one; the XR host sets it before `Engine.open`.
*>
struct VulkanRequest
{
	ZString[] instance_extensions;
	ZString[] device_extensions;
	// Asked once the instance exists. Null keeps the usual choice.
	PickDeviceFn pick_device;
	void* pick_context;
	// Enable VK_EXT_fragment_density_map where the device has it, for foveation.
	bool fragment_density_map;
}

alias PickDeviceFn = fn vk::PhysicalDevice(void* context, vk::Instance instance);

VulkanRequest* vulkan_request;

fn void push_missing(vk::ZStringList* list, ZString[] names) @local
{
	foreach (name : names)
	{
		bool have;
		foreach (existing : *list)
		{
			if (existing.str_view() == name.str_view()) have = true;
		}
		if (!have) list.push(name);
	}
}

<*
 The instance extensions three.c3 always wants: the platform surface extension
 and `VK_KHR_surface` itself. Headless drops both — see `create_instance`. On
 Linux that is both window systems' surfaces, of which `create_instance` keeps
 the ones the driver offers.
*>
fn void push_surface_extensions(vk::ZStringList* out)
{
	out.push_all(vk::DEFAULT_EXTENSIONS);
	out.push("VK_KHR_surface");
}

<*
 Whether a device advertises an extension by name.

 The three extensions `Gpu.init` requests unconditionally are baseline and do
 not need this. Cooperative matrices are not: a driver that has never heard of
 them fails device creation rather than skipping the request.
*>
fn bool device_extension_present(vk::PhysicalDevice device, String name)
{
	uint count = 0;
	if (catch err = vk::enumerateDeviceExtensionProperties(device, null, &count, null)) return false;
	if (count == 0) return false;

	vk::ExtensionProperties[] properties = mem::new_array(vk::ExtensionProperties, count);
	defer mem::free(properties);

	if (catch err = vk::enumerateDeviceExtensionProperties(device, null, &count, properties.ptr)) return false;

	foreach (property : properties)
	{
		// The name is a fixed-size char array, so the address of its first
		// element is the string; comparing it needs a `String`, which is what
		// `str_view` is for.
		ZString advertised = (ZString)&property.extensionName[0];
		if (advertised.str_view() == name) return true;
	}
	return false;
}

<*
 Creates the Vulkan instance.

 `vk::init()` comes first and is not negotiable: every Vulkan command in these
 bindings is a runtime-loaded pointer, and calling one before the loader is bound
 is a null-pointer crash that reads like a broken driver.

 No portability implementation is asked for or accepted — see the note on
 `VK_KHR_portability_enumeration` below.

 Validation is a request, not an instruction: a layer that is not installed is
 skipped with a line on stdout rather than failing the instance.

 The driver vulkan.c3l ships is preferred over whatever the loader discovers,
 which is deterministic and so makes screenshots reproducible across machines. A
 checkout without one falls back to loader discovery, and says so.

 @param validate : `Ask for the Khronos validation layer and VK_EXT_debug_utils. Honoured only if the layer is installed. main.c3 passes three::debugging, which is --debug, and the suite passes false except where a test is checking the layer's own output.`
 @param headless : `Skip the surface extensions entirely — nothing will present.`
*>
fn vk::Instance? create_instance(bool validate, bool headless = false)
{
	vk::init()!;

	// Both the layer and the extension are gated on the same answer. Without the
	// layer nothing produces a validation message, so a debug messenger with
	// nothing to say is not worth an extension.
	bool validating = validate && validation_layer_present();
	if (validate && !validating)
	{
		// One failure with one cause now that the binary always carries the
		// machinery: the layer is not on this machine, and the fix is to install the
		// Vulkan SDK. Said rather than swallowed because `--debug` on a run that
		// then validates nothing is the kind of silence that gets read as "no errors".
		io::printfn("three: %s is not installed — running without validation", VALIDATION_LAYER);
	}

	vk::ZStringList extensions;
	extensions.init(mem);
	defer extensions.free();
	if (!headless) push_surface_extensions(&extensions);
	if (validating) extensions.push(DEBUG_UTILS_EXTENSION);
	if (vulkan_request != null) push_missing(&extensions, vulkan_request.instance_extensions);

	// VK_KHR_portability_enumeration is deliberately *not* requested, and its
	// instance flag deliberately not set. That flag is the spec's own switch for
	// "I accept portability implementations", and without it the loader does not
	// enumerate their physical devices at all. It is how MoltenVK is kept out.

	// Both structs are read by vkCreateInstance, so they must outlive the
	// build() call below — function scope, not the `if`.
	vk::DirectDriverLoadingInfoLUNARG driver_info;
	vk::DirectDriverLoadingListLUNARG driver_list;
	bool direct_driver = false;

	if (try icd = vk::findBundledDriver())
	{
		if (vk::supportsDirectDriverLoading())
		{
			driver_info = vk::directDriverInfo(icd);
			driver_list = vk::directDriverList(&driver_info, 1);
			extensions.push(vk::DIRECT_DRIVER_LOADING_EXTENSION_NAME);
			direct_driver = true;
			@debug_log("driver: bundled, handed to the loader directly");
		}
		else
		{
			@debug_log("driver: bundled one found, but this loader cannot be handed one");
		}
	}
	else
	{
		// The `./setup.sh driver` case, and worth a line: a missing bundled driver
		// is not an error — the loader falls back to whatever ICD it discovers —
		// so nothing else anywhere says which driver drew the picture.
		@debug_log("driver: no bundled one; using whatever the loader discovers");
	}

	// Only meaningful against drivers the loader already discovered: instance
	// extensions are enumerated before the instance exists, so a driver handed
	// over at create time is invisible to this check. A Linux driver may offer only
	// one of the X11 and Wayland surfaces, and the window needs only its own.
	if (!direct_driver)
	{
		vk::keepOfferedSurfaceExtensions(&extensions)!;
		vk::checkInstanceExtensionSupport(extensions)!;
	}

	vk::ApplicationInfo app_info = {
		.pApplicationName = "three.c3",
		.pEngineName = "three.c3",
		.applicationVersion = vk::@makeApiVersion(0, 0, 1, 0),
		.engineVersion = vk::@makeApiVersion(0, 0, 1, 0),
		.apiVersion = wanted_api_version(),
	};

	vk::InstanceCreateInfo info = vk::instanceCreateInfo().setApplicationInfo(&app_info);
	// Guarded because the list really can be empty — headless, no validation, no
	// bundled driver asks for nothing at all — and the builder takes `&names[0]`,
	// which is an out-of-bounds panic on an empty slice rather than a null count.
	if (extensions.len() > 0) info = info.setEnabledExtensionNames(extensions.array_view());

	vk::ZStringList layers;
	layers.init(mem);
	defer layers.free();
	if (validating)
	{
		layers.push(VALIDATION_LAYER);
		info = info.setEnabledLayerNames(layers.array_view());
	}

	if (direct_driver)
	{
		driver_list.pNext = info.pNext;
		info.pNext = &driver_list;
	}

	return info.build();
}

<*
 Picks a physical device.

 `vk::selectPhysicalDevice` would do this, but it dereferences the surface to
 check present support and three.c3 has to work with no surface at all. So: same
 shape, surface check skipped when there is none, and portability
 implementations turned away.

 @return ? PORTABILITY_DRIVER_ONLY : `Every device on offer was a portability implementation. Distinguished from NO_SUITABLE_GPU because the fix is a different driver, not different code.`
 @return ? NO_SUITABLE_GPU : `No device has a graphics queue, the required extensions, and present support for the surface.`
*>
fn vk::DeviceSelection? select_device(vk::Instance instance, vk::SurfaceKHR surface, vk::ZStringList extensions)
{
	vk::DeviceList devices = instance.getDevices()!;
	defer devices.free();

	// The runtime composites from one particular device; only that one will do.
	vk::PhysicalDevice wanted;
	if (vulkan_request != null && vulkan_request.pick_device != null)
	{
		wanted = vulkan_request.pick_device(vulkan_request.pick_context, instance);
	}

	vk::DeviceSelection best;
	bool found          = false;
	bool found_discrete = false;
	uint portability    = 0;

	foreach (candidate : devices)
	{
		if ((void*)wanted != null && candidate != wanted) continue;

		// A portability implementation advertises VK_KHR_portability_subset, and
		// on this platform that means MoltenVK, which three.c3 does not support.
		// 
		// Leaving VK_KHR_portability_enumeration off the instance already keeps
		// these out of the enumeration. This is the second lock: a driver handed
		// to the loader directly did not go through that filter.
		vk::StringList available = vk::getDeviceExtensions(candidate)!;
		defer available.release();
		if (available.contains("VK_KHR_portability_subset"))
		{
			portability++;
			continue;
		}

		if (extensions.len() > 0)
		{
			if (!candidate.checkExtensionSupport(extensions)!) continue;
		}

		vk::QueuePropertiesList queues = candidate.getQueueProperties()!;
		defer queues.free();

		int graphics = queues.find(
			fn (
				sz index,
				vk::QueueFamilyProperties props
			) => (uint)((vk::QueueFlagBits)props.queueFlags & QUEUE_GRAPHICS_BIT) != 0
		);
		if (graphics < 0) continue;

		if (surface != null && !surface.checkSurfaceSupport((sz)graphics, candidate)!) continue;

		vk::PhysicalDeviceProperties properties;
		vk::getPhysicalDeviceProperties(candidate, &properties);
		bool is_discrete = properties.deviceType == PHYSICAL_DEVICE_TYPE_DISCRETE_GPU;

		if (!found || (is_discrete && !found_discrete))
		{
			best = {
				.device = candidate,
				.graphics_queue_index = (uint)graphics,
				.present_queue_index = (uint)graphics,
				.transfer_queue_index = (uint)graphics,
			};
			found = true;
			found_discrete = is_discrete;
		}
	}

	if (!found) return portability > 0 ? PORTABILITY_DRIVER_ONLY~ : NO_SUITABLE_GPU~;
	return best;
}

<*
 Brings up the logical device, its queue and its allocator.

 @param surface : `Null for headless. With one, VK_KHR_swapchain is required of the device; without, it is not asked for.`
 @param validate : `Must be the same answer create_instance was given. Vulkan has no way to ask an instance what it enabled, so this is taken on trust and then checked against what is installed.`
 @return ? NO_BUFFER_DEVICE_ADDRESS : `Geometry reaches the shader through buffer device addresses; there is no vertex-input fallback to degrade to.`
 @return ? NO_DYNAMIC_RENDERING : `There is no VkRenderPass anywhere in this project, by decision.`
 @return ? NO_PUSH_DESCRIPTOR : `There are no descriptor pools and no descriptor sets here at all — the draw loop names the image and the sampler inline. Required rather than probed and worked around, for the same reason dynamic rendering is: it is baseline on every driver this targets, and a fallback path would be a second renderer nobody exercises.`
 @return ? NO_SHADER_DRAW_PARAMETERS : `The interface layer draws its whole canvas as one instanced call with no vertex input, and reads gl_BaseInstance to tell the instances apart. Required here rather than at the first UI frame, so a device that cannot do it says so by name at startup.`
*>
fn Gpu? Gpu.init(&self, vk::Instance instance, vk::SurfaceKHR surface, bool validate = false)
{
	self.instance = instance;
	self.surface = surface;
	// Before anything below can fail. `Gpu.free` runs on a partially initialised
	// device and walks this list, and a list is only safe to walk once it owns its
	// storage.
	self.deletions.init();

	// Asked twice, because neither question is sufficient on its own.
	// 
	// The layer probe is the same one `create_instance` used, repeated rather than
	// remembered: there is no way to ask an instance which extensions it was
	// created with, so `validate` here is a *claim* about what `create_instance`
	// was told, and installing a messenger on an instance without
	// VK_EXT_debug_utils is undefined rather than an error.
	// 
	// The entry point is the second lock. It cannot be the only one — the loader
	// resolves instance-extension commands it knows about whether or not the
	// caller enabled them — but a null here is conclusive the other way.
	self.validation = validate && validation_layer_present() && vk::extensions.vkCreateDebugUtilsMessengerEXT != null;
	if (self.validation) self.install_debug_messenger()!;

	vk::ZStringList extensions;
	extensions.init(mem);
	defer extensions.free();
	if (surface != null) extensions.push("VK_KHR_swapchain");
	extensions.push("VK_KHR_dynamic_rendering");
	extensions.push("VK_KHR_push_descriptor");
	if (vulkan_request != null) push_missing(&extensions, vulkan_request.device_extensions);

	vk::DeviceSelection selection = select_device(instance, surface, extensions)!;
	self.pdevice = selection.device;
	self.graphics = { .index = selection.graphics_queue_index };

	// Nothing is added to `extensions` here. A device that advertises
	// VK_KHR_portability_subset would have to have it enabled, but no such device
	// gets this far: `select_device` turns them away.

	// Cooperative matrices are the exception to "the extensions above are
	// baseline": asked for only of the device that was chosen, and the feature
	// is chained only when the extension went in, because an unknown struct in
	// the pNext chain is invalid usage rather than a struct the driver ignores.
	bool has_cooperative_matrix = device_extension_present(selection.device, "VK_KHR_cooperative_matrix");
	if (has_cooperative_matrix) extensions.push("VK_KHR_cooperative_matrix");
	// The same terms, and only when asked: nothing but foveation draws with it.
	bool has_density_map = vulkan_request != null && vulkan_request.fragment_density_map
		&& device_extension_present(selection.device, "VK_EXT_fragment_density_map");
	if (has_density_map) extensions.push("VK_EXT_fragment_density_map");

	int video_decode_qf = -1;
	bool has_video_ext = vk::getPhysicalDeviceQueueFamilyProperties2 != null
		&& device_extension_present(selection.device, "VK_KHR_video_queue")
		&& device_extension_present(selection.device, "VK_KHR_video_decode_queue")
		&& device_extension_present(selection.device, "VK_KHR_video_decode_h264");
	if (has_video_ext)
	{
		@pool()
		{
			uint qf_count = 0;
			vk::getPhysicalDeviceQueueFamilyProperties2(self.pdevice, &qf_count, null);
			if (qf_count > 0)
			{
				vk::QueueFamilyProperties2[] qfps = alloc::new_array(tmem, vk::QueueFamilyProperties2, (sz)qf_count);
				vk::QueueFamilyVideoPropertiesKHR[] qfvs = alloc::new_array(tmem, vk::QueueFamilyVideoPropertiesKHR, (sz)qf_count);
				for (uint i = 0; i < qf_count; i++)
				{
					qfvs[i] = { .sType = STRUCTURE_TYPE_QUEUE_FAMILY_VIDEO_PROPERTIES_KHR };
					qfps[i] = { .sType = STRUCTURE_TYPE_QUEUE_FAMILY_PROPERTIES_2, .pNext = &qfvs[i] };
				}
				vk::getPhysicalDeviceQueueFamilyProperties2(self.pdevice, &qf_count, qfps.ptr);
				for (uint i = 0; i < qf_count; i++)
				{
					bool is_decode = ((uint)qfps[i].queueFamilyProperties.queueFlags & (uint)vk::QueueFlagBits.QUEUE_VIDEO_DECODE_BIT_KHR) != 0;
					bool is_h264 = ((uint)qfvs[i].videoCodecOperations & (uint)vk::VideoCodecOperationFlagBitsKHR.VIDEO_CODEC_OPERATION_DECODE_H264_BIT_KHR) != 0;
					if (is_decode && is_h264)
					{
						video_decode_qf = (int)i;
						break;
					}
				}
			}
		};
		if (video_decode_qf >= 0)
		{
			push_missing(&extensions, { "VK_KHR_video_queue", "VK_KHR_video_decode_queue", "VK_KHR_video_decode_h264" });
			self.video_decode = { .index = (uint)video_decode_qf };
		}
	}

	// Through properties2 rather than the v1 call, because that is the only way to
	// reach `maxPushDescriptors`. A device without VK_KHR_push_descriptor walks
	// past the struct it has never heard of and leaves it as it was, so the zero
	// this is initialised with *is* the answer.
	vk::PhysicalDevicePushDescriptorPropertiesKHR push_descriptor = {
		.sType = STRUCTURE_TYPE_PHYSICAL_DEVICE_PUSH_DESCRIPTOR_PROPERTIES,
	};
	// The update-after-bind counts, on the same terms: core in 1.2, and a device
	// that has never heard of the struct leaves the zeros it was initialised with
	// — which reads as "no room", which is the right answer.
	// The subgroup sizes a pipeline may ask for, core in 1.3 - which this
	// device is, since its 1.3 features are chained below unconditionally.
	vk::PhysicalDeviceVulkan13Properties v13_properties = {
		.sType = STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_PROPERTIES,
		.pNext = &push_descriptor,
	};
	vk::PhysicalDeviceVulkan12Properties v12_properties = {
		.sType = STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_PROPERTIES,
		.pNext = &v13_properties,
	};
	// The subgroup width and the largest allocation, core in 1.1.
	vk::PhysicalDeviceVulkan11Properties v11_properties = {
		.sType = STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_PROPERTIES,
		.pNext = &v12_properties,
	};
	vk::PhysicalDeviceFragmentDensityMapPropertiesEXT density_properties = {
		.sType = STRUCTURE_TYPE_PHYSICAL_DEVICE_FRAGMENT_DENSITY_MAP_PROPERTIES_EXT,
		.pNext = &v11_properties,
	};
	vk::PhysicalDeviceProperties2 properties2 = {
		.sType = STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2,
		.pNext = has_density_map ? (void*)&density_properties : (void*)&v11_properties,
	};
	vk::getPhysicalDeviceProperties2(self.pdevice, &properties2);
	vk::PhysicalDeviceProperties properties = properties2.properties;

	// The properties are read before the features, and the order is the point.
	// Unlike the push-descriptor struct above — which a device that has never
	// heard of it leaves untouched — a `VkPhysicalDeviceVulkan14Features` handed
	// to a 1.3 device is invalid usage rather than a no-op. Whether it may be
	// chained at all is a question only the properties can answer.
	bool has_1_4 = properties.apiVersion >= vk::@makeApiVersion(0, 1, 4, 0);

	// Queried, then handed to deviceCreateInfo unchanged, so exactly what the
	// device supports is what gets enabled — and what the checks below read is
	// what the device will actually have.
	vk::PhysicalDeviceVulkan14Features v14 = { .sType = STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_4_FEATURES };
	vk::PhysicalDeviceVulkan13Features v13 = {
		.sType = STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
		.pNext = has_1_4 ? (void*)&v14 : null,
	};
	vk::PhysicalDeviceVulkan12Features v12 = {
		.sType = STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
		.pNext = &v13,
	};
	// Chained between the 1.1 and 1.2 structs, and only for a device with the
	// extension: this one is not core in any version, so a driver that does
	// not know it must not be handed it.
	vk::PhysicalDeviceCooperativeMatrixFeaturesKHR coopmat = {
		.sType = STRUCTURE_TYPE_PHYSICAL_DEVICE_COOPERATIVE_MATRIX_FEATURES_KHR,
		.pNext = &v12,
	};
	vk::PhysicalDeviceVulkan11Features v11 = {
		.sType = STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES,
		.pNext = has_cooperative_matrix ? (void*)&coopmat : (void*)&v12,
	};
	vk::PhysicalDeviceFragmentDensityMapFeaturesEXT density = {
		.sType = STRUCTURE_TYPE_PHYSICAL_DEVICE_FRAGMENT_DENSITY_MAP_FEATURES_EXT,
		.pNext = &v11,
	};
	vk::PhysicalDeviceFeatures2 features = {
		.sType = STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2,
		.pNext = has_density_map ? (void*)&density : (void*)&v11,
	};
	vk::getPhysicalDeviceFeatures2(self.pdevice, &features);

	self.limits = {
		.scalar_block_layout = v12.scalarBlockLayout == vk::TRUE,
		.buffer_device_address = v12.bufferDeviceAddress == vk::TRUE,
		.dynamic_rendering = v13.dynamicRendering == vk::TRUE,
		.push_descriptor = push_descriptor.maxPushDescriptors > 0,
		.shader_draw_parameters = v11.shaderDrawParameters == vk::TRUE,
		.fill_mode_non_solid = features.features.fillModeNonSolid == vk::TRUE,
		.multi_draw_indirect = features.features.multiDrawIndirect == vk::TRUE,
		.draw_indirect_first_instance = features.features.drawIndirectFirstInstance == vk::TRUE,
		.max_draw_indirect_count = properties.limits.maxDrawIndirectCount,
		.max_push_constants_size = properties.limits.maxPushConstantsSize,
		.max_per_stage_samplers = properties.limits.maxPerStageDescriptorSamplers,
		.max_per_stage_sampled_images = properties.limits.maxPerStageDescriptorSampledImages,
		.max_push_descriptors = push_descriptor.maxPushDescriptors,
		// Read off the same struct that goes to `deviceCreateInfo`, so what is
		// reported is what the device will have. False on a device without the
		// extension, because the struct was never chained there.
		.cooperative_matrix = has_cooperative_matrix && coopmat.cooperativeMatrix == vk::TRUE,
		.fragment_density_map = has_density_map && density.fragmentDensityMap == vk::TRUE
			&& density.fragmentDensityMapNonSubsampledImages == vk::TRUE,
		.fragment_density_texel_min = density_properties.minFragmentDensityTexelSize,
		.fragment_density_texel_max = density_properties.maxFragmentDensityTexelSize,
		.multiview = v11.multiview == vk::TRUE && v11_properties.maxMultiviewViewCount >= MAX_VIEWS,
		.multiview_cache_broken = v12_properties.driverID == DRIVER_ID_MESA_KOSMICKRISP,
		.msaa_counts = properties.limits.framebufferColorSampleCounts & properties.limits.framebufferDepthSampleCounts,
		.timestamp_period = properties.limits
			.timestampPeriod, // `hostQueryReset` is read off the same `v12` handed to `deviceCreateInfo`
			// below unchanged, so it is enabled exactly when it is supported: a claim
			// about the device *and* about what was asked for, which cannot disagree.
		.timestamps = properties.limits.timestampComputeAndGraphics == vk::TRUE && v12.hostQueryReset == vk::TRUE,
		.pipeline_statistics = features.features.pipelineStatisticsQuery == vk::TRUE && v12.hostQueryReset == vk::TRUE,
		.api_version = properties
			.apiVersion, // Read off the same `v14` that goes to `deviceCreateInfo`, so — as with
			// `hostQueryReset` — this cannot disagree with what was asked for. False on
			// a 1.3 device because the struct was never chained there.
		.dynamic_rendering_local_read = has_1_4 && v14.dynamicRenderingLocalRead == vk::TRUE,
		// Read off the same `v12` that goes to `deviceCreateInfo`, so what is
		// reported here is what the device will have enabled.
		.bindless = v12.shaderSampledImageArrayNonUniformIndexing == vk::TRUE
			&& v12.descriptorBindingPartiallyBound == vk::TRUE
			&& v12.descriptorBindingSampledImageUpdateAfterBind == vk::TRUE
			&& v12.runtimeDescriptorArray == vk::TRUE
			&& v12.descriptorBindingVariableDescriptorCount == vk::TRUE,
		.max_update_after_bind_sampled_images = v12_properties.maxPerStageDescriptorUpdateAfterBindSampledImages,
		.max_update_after_bind_samplers = v12_properties.maxPerStageDescriptorUpdateAfterBindSamplers,
		.max_set_update_after_bind_sampled_images = v12_properties.maxDescriptorSetUpdateAfterBindSampledImages,
		.max_set_update_after_bind_samplers = v12_properties.maxDescriptorSetUpdateAfterBindSamplers,
		.min_storage_buffer_offset_alignment = (ulong)properties.limits.minStorageBufferOffsetAlignment,
		.max_storage_buffer_range = properties.limits.maxStorageBufferRange,
		.max_compute_shared_memory = properties.limits.maxComputeSharedMemorySize,
		.max_compute_workgroup_invocations = properties.limits.maxComputeWorkGroupInvocations,
		.subgroup_size = v11_properties.subgroupSize,
		.subgroup_size_control = v13.subgroupSizeControl == vk::TRUE
			&& (uint)(v13_properties.requiredSubgroupSizeStages & SHADER_STAGE_COMPUTE_BIT) != 0,
		.min_subgroup_size = v13_properties.minSubgroupSize,
		.max_subgroup_size = v13_properties.maxSubgroupSize,
		.max_memory_allocation_size = (ulong)v11_properties.maxMemoryAllocationSize,
		.storage_image_extended_formats = features.features.shaderStorageImageExtendedFormats == vk::TRUE,
		.storage_image_read_without_format = features.features.shaderStorageImageReadWithoutFormat == vk::TRUE,
		.storage_image_write_without_format = features.features.shaderStorageImageWriteWithoutFormat == vk::TRUE,
		.fragment_stores_and_atomics = features.features.fragmentStoresAndAtomics == vk::TRUE,
		.max_per_stage_storage_images = properties.limits.maxPerStageDescriptorStorageImages,
		.max_compute_workgroup_size = properties.limits.maxComputeWorkGroupSize,
		.max_image_dimension_2d = properties.limits.maxImageDimension2D,
		.video_decode_h264 = video_decode_qf >= 0,
		.vendor_id = properties.vendorID,
		.is_tiler = is_tiler_vendor(properties.vendorID),
		.device_name = properties.deviceName,
	};

	if (!self.limits.buffer_device_address) return NO_BUFFER_DEVICE_ADDRESS~;
	if (!self.limits.dynamic_rendering) return NO_DYNAMIC_RENDERING~;
	if (!self.limits.push_descriptor) return NO_PUSH_DESCRIPTOR~;
	if (!self.limits.shader_draw_parameters) return NO_SHADER_DRAW_PARAMETERS~;

	float[1] queue_prio = { 1.0 };
	vk::DeviceQueueCreateInfo[2] queue_infos;
	queue_infos[0] = vk::deviceQueueCreateInfo().setQueueFamilyIndex(self.graphics.index)
		.setQueuePriorities(queue_prio[..]);
	uint queue_count = 1;
	if (self.limits.video_decode_h264 && self.video_decode.index != self.graphics.index)
	{
		queue_infos[1] = vk::deviceQueueCreateInfo().setQueueFamilyIndex(self.video_decode.index)
			.setQueuePriorities(queue_prio[..]);
		queue_count = 2;
	}

	self.handle = vk::deviceCreateInfo().setQueueCreateInfos(queue_infos[:queue_count])
		.setEnabledExtensionNames(extensions.array_view())
		.setNext(&features)
		.build(self.pdevice)!;

	// Dispatch straight into the driver rather than through the loader.
	vk::loadDeviceCommands(self.handle);

	self.graphics.handle = self.handle.getQueue(self.graphics.index);
	if (self.limits.video_decode_h264)
	{
		self.video_decode.handle = self.handle.getQueue(self.video_decode.index);
	}

	// Before anything builds a pipeline, and after the device exists.
	// `properties` is the one already read above; asking the physical device a
	// second time could not give a different answer.
	self.driver_cache.open(self, &properties);

	self.allocator = {
		.device = self.handle,
		.pdevice = self.pdevice,
		.queue = self.graphics,
		.flags = MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT,
	};
	self.allocator.init()!;

	// Last, because it wants the device and the limits and nothing else. A device
	// without the features leaves it unbuilt and every pipeline layout below is
	// built without it.
	self.texture_table.init(self)!;

	return *self;
}

// ============================================================================
// The debug messenger and its sink
// ============================================================================

<*
 Installs the messenger that turns validation output into something a script can
 be handed.

 WARNING and ERROR only. `vk::setupDebugMessenger` also subscribes to VERBOSE,
 which on a validating instance is a running commentary on every object created —
 thousands of lines that exist only to be printed. None of it is a defect, and a
 log an agent has to skim is a log it stops reading. INFO is left off for the
 same reason. All three message *types* are kept: a PERFORMANCE warning is advice
 worth having, and a GENERAL one is where the loader says the thing nobody else
 will.

 `pUserData` is the sink and nothing else — the callback has no use for the rest
 of `Gpu`, and a narrower pointer is a narrower lifetime to argue about. The sink
 is a field of `Gpu`, `Gpu` is a field of `Renderer`, and both are function-scope
 locals never copied or reallocated after `init`. `Gpu.free` destroys the
 messenger *before* it releases the sink, so there is no window in which the
 driver can call back into freed memory.
*>
fn void? Gpu.install_debug_messenger(&self)
{
	self.sink.errors.init(mem, 1024);
	self.sink.warnings.init(mem, 1024);

	self.debug = vk::debugUtilsMessengerCreateInfoEXT()
		.setMessageSeverity(DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT | DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT)
		.setMessageType(
			DEBUG_UTILS_MESSAGE_TYPE_GENERAL_BIT_EXT | DEBUG_UTILS_MESSAGE_TYPE_VALIDATION_BIT_EXT
				| DEBUG_UTILS_MESSAGE_TYPE_PERFORMANCE_BIT_EXT
		)/* See `validation_message` for why this cast is here and why it is not a *//* bug being papered over. */
		.setPfnUserCallback((vk::PFN_vkDebugUtilsMessengerCallbackEXT)&validation_message)
		.setUserData(&self.sink)
		.build(self.instance)!;
}

<*
 Captures the next run's validation output instead of printing it, and drops
 whatever the last one left.

 Armed by `JsRuntime.run` for exactly the length of one script and by nothing
 else, which is what makes a captured message attributable to the script that
 caused it. Outside that window a message is printed.

 A no-op when validation is off: there is no messenger to capture from, and an
 armed flag would be a claim this cannot keep.
*>
fn void Gpu.begin_capture(&self)
{
	if (!self.validation) return;
	self.sink.errors.clear();
	self.sink.warnings.clear();
	self.sink.capturing = true;
}

<*
 Stops capturing. Read the sink before calling this, not after — a message
 arriving in between goes down the printing path and is gone.
*>
fn void Gpu.end_capture(&self)
{
	self.sink.capturing = false;
}

<*
 Every warning and error the layer produces, captured for the running script or
 printed when there is none.

 This returns `uint`, and that is not pedantry. The ABI wants a 4-byte VkBool32
 here; vulkan.c3l's own `debugCallback` returns a one-byte C3 `bool`, which
 leaves the rest of the return register holding whatever was there before. A
 non-zero read tells the loader to abort the API call being validated, so a
 validation *warning* would start failing draws.

 The cast at the install site is the other half of the same problem.
 `PFN_vkDebugUtilsMessengerCallbackEXT` in `vk/extra.c3` declares the message
 struct *by value* where Vulkan passes a pointer. That file is vendored and not
 this project's to correct, so the signature here is the right one and the
 function pointer is cast on the way in.

 @param user : `The sink, from Gpu.init. Outlives the messenger, which Gpu.free destroys first.`
 @return `Always FALSE: a messenger that aborted the call it was reporting on would turn a diagnostic into a second failure.`
*>
fn uint validation_message(
	vk::DebugUtilsMessageSeverityFlagBitsEXT severity,
	vk::DebugUtilsMessageTypeFlagsEXT type,
	vk::DebugUtilsMessengerCallbackDataEXT* data,
	void* user
) @local
{
	ValidationSink* sink = (ValidationSink*)user;
	if (sink == null || data == null) return vk::FALSE;

	bool fatal  = (uint)severity >= SEVERITY_ERROR;
	// Both are documented as possibly-null, and a validating driver is exactly
	// where a null would arrive.
	String id   = data.pMessageIdName != null ? ((ZString)data.pMessageIdName).str_view() : "";
	String text = data.pMessage != null ? ((ZString)data.pMessage).str_view() : "";

	DString* into = fatal ? &sink.errors : &sink.warnings;
	sz mark       = into.len();

	into.append_string(fatal ? "validation ERROR" : "validation WARNING");
	// The VUID, or whatever else named this. The Khronos layer repeats it inside
	// pMessage, so this is not the only copy — but the loader's own GENERAL
	// messages carry no such prose, and it is the part an agent can look up, so it
	// goes at the front where it is findable rather than mid-sentence.
	if (id.len > 0)
	{
		into.append_char(' ');
		into.append_string(id);
	}
	into.append_string(": ");
	into.append_string(text);

	if (!sink.capturing)
	{
		// Composed in the buffer and then rewound rather than formatted twice, so
		// the line a human reads and the line a script is handed cannot drift.
		io::printn(into.str_view()[mark..]);
		into.chop(mark);
		return vk::FALSE;
	}

	// Only on the captured path: the lines stack, and a log wants them apart.
	into.append_char('\n');
	return vk::FALSE;
}

fn void Gpu.report(&self)
{
	io::printfn("device       %s", (ZString)&self.limits.device_name);
	io::printfn("  architecture         %s (vendor 0x%04x)", self.limits.is_tiler ? "tiler" : "immediate", self.limits.vendor_id);
	uint api = self.limits.api_version;
	io::printfn("  apiVersion           %d.%d.%d", (api >> 22) & 0x7F, (api >> 12) & 0x3FF, api & 0xFFF);
	io::printfn("  validation           %s", self.validation ? "on" : "off");
	io::printfn("  scalarBlockLayout    %s", self.limits.scalar_block_layout);
	io::printfn("  bufferDeviceAddress  %s", self.limits.buffer_device_address);
	io::printfn("  dynamicRendering     %s", self.limits.dynamic_rendering);
	io::printfn("  pushDescriptor       %s", self.limits.push_descriptor);
	io::printfn("  shaderDrawParameters %s", self.limits.shader_draw_parameters);
	io::printfn("  multiview            %s", self.limits.multiview);
	io::printfn("  localRead            %s", self.limits.dynamic_rendering_local_read);
	io::printfn("  fillModeNonSolid     %s", self.limits.fill_mode_non_solid);
	io::printfn("  maxPushConstantsSize %d", self.limits.max_push_constants_size);
	// The three a material's sampler budget is measured against — see
	// `MATERIAL_TEXTURE_LIMIT`. Printed beside the count this build asks for, so
	// the table answers the question rather than leaving it as a subtraction.
	io::printfn(
		"  perStageSamplers     %d (samplers) / %d (sampledImages), material wants %d",
		self.limits.max_per_stage_samplers,
		self.limits.max_per_stage_sampled_images,
		MATERIAL_BINDINGS_END
	);
	io::printfn("  maxPushDescriptors   %d", self.limits.max_push_descriptors);
	io::printfn("  timestamps           %s", self.limits.timestamps);
	io::printfn("  timestampPeriod      %f", self.limits.timestamp_period);
	io::printfn("  pipelineStatistics   %s", self.limits.pipeline_statistics);
	io::printfn("  bindless             %s", self.limits.bindless);
	io::printfn(
		"  updateAfterBind      %d/%d (sampledImages) / %d/%d (samplers), per stage / per set",
		self.limits.max_update_after_bind_sampled_images,
		self.limits.max_set_update_after_bind_sampled_images,
		self.limits.max_update_after_bind_samplers,
		self.limits.max_set_update_after_bind_samplers
	);
	io::printfn("  textureTableSize     %d", self.limits.texture_table_size());
	io::printfn("  videoDecodeH264      %s", self.limits.video_decode_h264);
	if (self.limits.fragment_density_map)
	{
		io::printfn("  fragmentDensityMap   texels %dx%d to %dx%d",
			self.limits.fragment_density_texel_min.width, self.limits.fragment_density_texel_min.height,
			self.limits.fragment_density_texel_max.width, self.limits.fragment_density_texel_max.height);
	}
}

<*
 Blocks until the device has finished everything already submitted.

 What keeps `Assets.unload_unused` from freeing a buffer a frame in flight is
 still reading. A full idle is heavy — the opposite of what
 `MAX_FRAMES_IN_FLIGHT` exists for — and is kept only where the caller is
 already stalling, such as a level transition. `gpu/retire.c3` is what a
 mid-gameplay unload uses instead.

 Answers nothing on failure: `VK_ERROR_DEVICE_LOST` here means the frame loop is
 about to fail on its own with a better sentence, and refusing to free would turn
 a lost device into a leak as well.
*>
fn void Gpu.wait_idle(&self)
{
	if (self.handle != null) self.handle.waitIdle();
}

<*
 Tears down everything this owns, in reverse. The surface and the instance are
 not ours: whoever made them frees them.
*>
fn void Gpu.free(&self)
{
	if (self.handle != null)
	{
		self.handle.waitIdle();
		// After the idle and before the allocator: every retired pipeline is
		// unreachable by definition once the device is idle, and destroying them
		// here keeps a process that exits mid-queue from leaking whatever the last
		// two frames gave back.
		self.drain_deletions();
		self.texture_table.free(self);
		// Then the driver's cache, in that order: a pipeline retired above may be
		// the only reason there is anything new to write, and reading the blob back
		// out of a cache whose device is idle is the one moment nothing can be
		// adding to it.
		self.driver_cache.save(self);
		self.driver_cache.free(self);
		self.allocator.free();
		self.handle.free();
		self.handle = (vk::Device)null;
	}
	// Owns nothing by now — `drain_deletions` emptied it — but the lists' own
	// storage is still ours to give back.
	self.deletions.pipelines.free();
	self.deletions.memory.free();
	if (self.debug != null)
	{
		self.debug.free(self.instance);
		self.debug = (vk::DebugUtilsMessengerEXT)null;
	}
	// After the messenger, never before. Until it is destroyed the driver is
	// entitled to call back into this, and the callback writes here.
	self.sink.errors.free();
	self.sink.warnings.free();
	self.sink.capturing = false;
	self.validation = false;
}