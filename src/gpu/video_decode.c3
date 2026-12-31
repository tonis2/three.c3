<*
 Hardware H.264 decoding via `VK_KHR_video_decode_h264`, reusing `image::mp4`
 for container demuxing and `image::h264` for SPS/PPS/slice-header/POC/DPB
 parsing without CPU macroblock reconstruction.
*>
module three;

import vk;
import image;
import image::mp4;
import image::h264;
import std::math;
import std::core::mem;
import std::core::mem::alloc;

alias MemAllocator = std::core::mem::alloc::Allocator;

excuse VIDEO_UNSUPPORTED, VIDEO_DECODE_FAILED;

const char[16] H264_ZIGZAG4 @local = {
	0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15,
};

const char[64] H264_ZIGZAG8 @local = {
	 0,  1,  8, 16,  9,  2,  3, 10,
	17, 24, 32, 25, 18, 11,  4,  5,
	12, 19, 26, 33, 40, 48, 41, 34,
	27, 20, 13,  6,  7, 14, 21, 28,
	35, 42, 49, 56, 57, 50, 43, 36,
	29, 22, 15, 23, 30, 37, 44, 51,
	58, 59, 52, 45, 38, 31, 39, 46,
	53, 60, 61, 54, 47, 55, 62, 63,
};

const uint MAX_VK_DPB_SLOTS @local = 17;

struct CachedNv12 @local
{
	sz sample_idx;
	uint width;
	uint height;
	uint crop_l;
	uint crop_r;
	uint crop_t;
	uint crop_b;
	bool full_range;
	uint matrix;
	char[] y;
	char[] uv;
}

<*
 Hardware H.264 MP4 decoder backed by a Vulkan Video decode queue.
 Call `open` once and release with `close`.
*>
struct VideoDecoder
{
	Gpu* gpu;
	uint width;
	uint height;
	usz frames;
	float fps;

	MemAllocator allocator;
	mp4::Video mp4;
	h264::Decoder hdr;
	uint profile_idc;
	uint coded_w;
	uint coded_h;
	uint aligned_w;
	uint aligned_h;
	uint dpb_slots;
	bool distinct_mode;
	ulong min_bs_size_align;
	ulong min_bs_offset_align;

	vk::VideoSessionKHR session;
	vk::VideoSessionParametersKHR params;
	vk::DeviceMemory[] session_mem;
	vk::Image dpb_image;
	vk::DeviceMemory dpb_mem;
	vk::ImageView dpb_view;
	vk::Image dst_image;
	vk::DeviceMemory dst_mem;
	vk::ImageView dst_view;

	vk::Buffer bs_buf;
	vk::DeviceMemory bs_mem;
	void* bs_mapped;
	usz bs_cap;

	vk::Buffer read_buf;
	vk::DeviceMemory read_mem;
	void* read_mapped;
	usz read_size;

	vk::CommandPool video_pool;
	vk::CommandBuffer video_cmd;
	vk::Fence video_fence;

	vk::CommandPool xfer_pool;
	vk::CommandBuffer xfer_cmd;
	vk::Fence xfer_fence;

	bool needs_reset;
	bool dpb_ready;
	uint param_seq;
	bool[32] sps_uploaded;
	bool[256] pps_uploaded;
	int[MAX_VK_DPB_SLOTS] slot_pic_id;
	sz last_decoded;
	usz[] sample_to_display;
	CachedNv12[MAX_VK_DPB_SLOTS] cache;
}

fn ulong align_up_u64(ulong val, ulong align) @local
{
	if (align <= 1) return val;
	return (val + align - 1) / align * align;
}

fn int clip_byte(int v) @inline @local => v < 0 ? 0 : (v > 255 ? 255 : v);

fn vk::StdVideoH264LevelIdc map_h264_level(uint level_idc) @local
{
	switch (level_idc)
	{
		case 10: return STD_VIDEO_H264_LEVEL_IDC_1_0;
		case 11: return STD_VIDEO_H264_LEVEL_IDC_1_1;
		case 12: return STD_VIDEO_H264_LEVEL_IDC_1_2;
		case 13: return STD_VIDEO_H264_LEVEL_IDC_1_3;
		case 20: return STD_VIDEO_H264_LEVEL_IDC_2_0;
		case 21: return STD_VIDEO_H264_LEVEL_IDC_2_1;
		case 22: return STD_VIDEO_H264_LEVEL_IDC_2_2;
		case 30: return STD_VIDEO_H264_LEVEL_IDC_3_0;
		case 31: return STD_VIDEO_H264_LEVEL_IDC_3_1;
		case 32: return STD_VIDEO_H264_LEVEL_IDC_3_2;
		case 40: return STD_VIDEO_H264_LEVEL_IDC_4_0;
		case 41: return STD_VIDEO_H264_LEVEL_IDC_4_1;
		case 42: return STD_VIDEO_H264_LEVEL_IDC_4_2;
		case 50: return STD_VIDEO_H264_LEVEL_IDC_5_0;
		case 51: return STD_VIDEO_H264_LEVEL_IDC_5_1;
		case 52: return STD_VIDEO_H264_LEVEL_IDC_5_2;
		case 60: return STD_VIDEO_H264_LEVEL_IDC_6_0;
		case 61: return STD_VIDEO_H264_LEVEL_IDC_6_1;
		case 62: return STD_VIDEO_H264_LEVEL_IDC_6_2;
		default: return STD_VIDEO_H264_LEVEL_IDC_INVALID;
	}
}

fn uint find_mem_type(vk::PhysicalDevice pdevice, uint type_bits, vk::MemoryPropertyFlags req) @local
{
	vk::PhysicalDeviceMemoryProperties props;
	vk::getPhysicalDeviceMemoryProperties(pdevice, &props);
	for (uint i = 0; i < props.memoryTypeCount; i++)
	{
		if ((type_bits & (1u << i)) != 0 && (props.memoryTypes[i].propertyFlags & req) == req) return i;
	}
	return uint::max;
}

fn vk::DeviceMemory? alloc_mem(Gpu* gpu, vk::MemoryRequirements reqs, vk::MemoryPropertyFlags props) @local
{
	uint idx = find_mem_type(gpu.pdevice, reqs.memoryTypeBits, props);
	if (idx == uint::max) return VIDEO_UNSUPPORTED~;
	vk::MemoryAllocateInfo info = {
		.sType = STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
		.allocationSize = reqs.size,
		.memoryTypeIndex = idx,
	};
	vk::DeviceMemory mem_h;
	vk::allocateMemory(gpu.handle, &info, null, &mem_h)!;
	return mem_h;
}

fn void init_profile(uint profile_idc, vk::VideoDecodeH264ProfileInfoKHR* h264_p, vk::VideoProfileInfoKHR* prof) @local
{
	*h264_p = {
		.s_type = STRUCTURE_TYPE_VIDEO_DECODE_H264_PROFILE_INFO_KHR,
		.std_profile_idc = (vk::StdVideoH264ProfileIdc)profile_idc,
		.picture_layout = VIDEO_DECODE_H264_PICTURE_LAYOUT_PROGRESSIVE_KHR,
	};
	*prof = {
		.sType = STRUCTURE_TYPE_VIDEO_PROFILE_INFO_KHR,
		.pNext = h264_p,
		.videoCodecOperation = VIDEO_CODEC_OPERATION_DECODE_H264_BIT_KHR,
		.chromaSubsampling = VIDEO_CHROMA_SUBSAMPLING_420_BIT_KHR,
		.lumaBitDepth = VIDEO_COMPONENT_BIT_DEPTH_8_BIT_KHR,
		.chromaBitDepth = VIDEO_COMPONENT_BIT_DEPTH_8_BIT_KHR,
	};
}

fn bool format_supported(Gpu* gpu, vk::VideoProfileInfoKHR* profile, vk::ImageUsageFlags usage, vk::Format want) @local
{
	vk::VideoProfileListInfoKHR list = {
		.sType = STRUCTURE_TYPE_VIDEO_PROFILE_LIST_INFO_KHR,
		.profileCount = 1,
		.pProfiles = profile,
	};
	vk::PhysicalDeviceVideoFormatInfoKHR info = {
		.sType = STRUCTURE_TYPE_PHYSICAL_DEVICE_VIDEO_FORMAT_INFO_KHR,
		.pNext = &list,
		.imageUsage = usage,
	};
	uint count = 0;
	if (catch vk::getPhysicalDeviceVideoFormatPropertiesKHR(gpu.pdevice, &info, &count, null)) return false;
	if (count == 0) return false;
	@pool()
	{
		vk::VideoFormatPropertiesKHR[] props = alloc::new_array(tmem, vk::VideoFormatPropertiesKHR, (sz)count);
		foreach (&p : props) p.sType = STRUCTURE_TYPE_VIDEO_FORMAT_PROPERTIES_KHR;
		if (catch vk::getPhysicalDeviceVideoFormatPropertiesKHR(gpu.pdevice, &info, &count, props.ptr)) return false;
		foreach (p : props[:count])
		{
			if (p.format == want) return true;
		}
	};
	return false;
}

fn void fill_scaling_lists(
	bool[8] present, bool[8] use_default, char[16][6]* s4, char[64][2]* s8,
	vk::StdVideoH264ScalingLists* out
) @local
{
	*out = {};
	ushort pmask;
	ushort dmask;
	for (uint i = 0; i < 6; i++)
	{
		if (present[i]) pmask |= (ushort)(1u << i);
		if (use_default[i]) dmask |= (ushort)(1u << i);
		for (uint j = 0; j < 16; j++)
		{
			out.scaling_list_4x4[i][j] = (*s4)[i][H264_ZIGZAG4[j]];
		}
	}
	for (uint i = 0; i < 2; i++)
	{
		if (present[6 + i]) pmask |= (ushort)(1u << (6 + i));
		if (use_default[6 + i]) dmask |= (ushort)(1u << (6 + i));
		for (uint j = 0; j < 64; j++)
		{
			out.scaling_list_8x8[i][j] = (*s8)[i][H264_ZIGZAG8[j]];
		}
	}
	out.scaling_list_present_mask = pmask;
	out.use_default_scaling_matrix_mask = dmask;
}

fn void fill_std_sps(h264::Sps* sps, vk::StdVideoH264ScalingLists* sl, vk::StdVideoH264SequenceParameterSet* out) @local
{
	fill_scaling_lists(sps.seq_scaling_list_present, sps.seq_use_default, &sps.scaling4, &sps.scaling8, sl);
	bool cropped = (sps.crop_left | sps.crop_right | sps.crop_top | sps.crop_bottom) != 0;
	*out = {
		.flags = {
			.constraint_set0_flag = ((sps.constraint_flags >> 7) & 1) != 0,
			.constraint_set1_flag = ((sps.constraint_flags >> 6) & 1) != 0,
			.constraint_set2_flag = ((sps.constraint_flags >> 5) & 1) != 0,
			.constraint_set3_flag = ((sps.constraint_flags >> 4) & 1) != 0,
			.constraint_set4_flag = ((sps.constraint_flags >> 3) & 1) != 0,
			.constraint_set5_flag = ((sps.constraint_flags >> 2) & 1) != 0,
			.direct_8x8_inference_flag = sps.direct_8x8_inference,
			.mb_adaptive_frame_field_flag = false,
			.frame_mbs_only_flag = true,
			.delta_pic_order_always_zero_flag = sps.delta_pic_order_always_zero,
			.separate_colour_plane_flag = false,
			.gaps_in_frame_num_value_allowed_flag = sps.gaps_in_frame_num_allowed,
			.qpprime_y_zero_transform_bypass_flag = false,
			.frame_cropping_flag = cropped,
			.seq_scaling_matrix_present_flag = sps.seq_scaling_matrix_present,
			.vui_parameters_present_flag = false,
		},
		.profile_idc = (vk::StdVideoH264ProfileIdc)sps.profile_idc,
		.level_idc = map_h264_level(sps.level_idc),
		.chroma_format_idc = STD_VIDEO_H264_CHROMA_FORMAT_IDC_420,
		.seq_parameter_set_id = (char)sps.id,
		.bit_depth_luma_minus8 = 0,
		.bit_depth_chroma_minus8 = 0,
		.log2_max_frame_num_minus4 = (char)(sps.log2_max_frame_num - 4),
		.pic_order_cnt_type = (vk::StdVideoH264PocType)sps.poc_type,
		.offset_for_non_ref_pic = sps.offset_for_non_ref_pic,
		.offset_for_top_to_bottom_field = sps.offset_for_top_to_bottom_field,
		.log2_max_pic_order_cnt_lsb_minus4 = sps.poc_type == 0 ? (char)(sps.log2_max_poc_lsb - 4) : 0,
		.num_ref_frames_in_pic_order_cnt_cycle = (char)sps.num_ref_frames_in_poc_cycle,
		.max_num_ref_frames = (char)sps.max_num_ref_frames,
		.pic_width_in_mbs_minus1 = sps.width_mbs - 1,
		.pic_height_in_map_units_minus1 = sps.height_mbs - 1,
		.frame_crop_left_offset = sps.crop_left / 2,
		.frame_crop_right_offset = sps.crop_right / 2,
		.frame_crop_top_offset = sps.crop_top / 2,
		.frame_crop_bottom_offset = sps.crop_bottom / 2,
		.p_offset_for_ref_frame = (sps.poc_type == 1 && sps.num_ref_frames_in_poc_cycle > 0) ? &sps.offset_for_ref_frame[0] : null,
		.p_scaling_lists = sps.seq_scaling_matrix_present ? sl : null,
		.p_sequence_parameter_set_vui = null,
	};
}

fn void fill_std_pps(h264::Pps* pps, vk::StdVideoH264ScalingLists* sl, vk::StdVideoH264PictureParameterSet* out) @local
{
	fill_scaling_lists(pps.pic_scaling_list_present, pps.pic_use_default, &pps.scaling4, &pps.scaling8, sl);
	*out = {
		.flags = {
			.transform_8x8_mode_flag = pps.transform_8x8,
			.redundant_pic_cnt_present_flag = pps.redundant_pic_cnt,
			.constrained_intra_pred_flag = pps.constrained_intra,
			.deblocking_filter_control_present_flag = pps.deblocking_control,
			.weighted_pred_flag = pps.weighted_pred,
			.bottom_field_pic_order_in_frame_present_flag = pps.bottom_field_pic_order,
			.entropy_coding_mode_flag = pps.cabac,
			.pic_scaling_matrix_present_flag = pps.pic_scaling_matrix_present,
		},
		.seq_parameter_set_id = (char)pps.sps_id,
		.pic_parameter_set_id = (char)pps.id,
		.num_ref_idx_l0_default_active_minus1 = (char)(pps.num_ref_idx_l0_default - 1),
		.num_ref_idx_l1_default_active_minus1 = (char)(pps.num_ref_idx_l1_default - 1),
		.weighted_bipred_idc = (vk::StdVideoH264WeightedBipredIdc)pps.weighted_bipred_idc,
		.pic_init_qp_minus26 = (ichar)(pps.init_qp - 26),
		.pic_init_qs_minus26 = (ichar)(pps.init_qs - 26),
		.chroma_qp_index_offset = (ichar)pps.cb_qp_offset,
		.second_chroma_qp_index_offset = (ichar)pps.cr_qp_offset,
		.p_scaling_lists = pps.pic_scaling_matrix_present ? sl : null,
	};
}

fn image::Image nv12_to_image(CachedNv12* f, MemAllocator allocator) @local
{
	uint w = f.width - f.crop_l - f.crop_r;
	uint h = f.height - f.crop_t - f.crop_b;
	char[] out = alloc::new_array(allocator, char, (sz)(usz)w * (sz)h * 3);
	bool bt709 = f.matrix == 1;
	int ky;
	int vr;
	int ug;
	int vg;
	int ub;
	if (f.full_range)
	{
		ky = 65536;
		vr = bt709 ? 103206 : 91881;
		ug = bt709 ? 12276 : 22554;
		vg = bt709 ? 30679 : 46802;
		ub = bt709 ? 121609 : 116130;
	}
	else
	{
		ky = 76309;
		vr = bt709 ? 117489 : 104597;
		ug = bt709 ? 13975 : 25675;
		vg = bt709 ? 34925 : 53279;
		ub = bt709 ? 138438 : 132201;
	}
	int y_base = f.full_range ? 0 : 16;
	usz cw = f.width / 2;
	usz at;
	for (uint j = 0; j < h; j++)
	{
		usz sy = (usz)(j + f.crop_t);
		for (uint i = 0; i < w; i++)
		{
			usz sx = (usz)(i + f.crop_l);
			int yv = ((int)f.y[sy * f.width + sx] - y_base) * ky + 32768;
			usz c = ((sy >> 1) * cw + (sx >> 1)) * 2;
			int u = (int)f.uv[c] - 128;
			int v = (int)f.uv[c + 1] - 128;
			out[at++] = (char)clip_byte((yv + vr * v) >> 16);
			out[at++] = (char)clip_byte((yv - ug * u - vg * v) >> 16);
			out[at++] = (char)clip_byte((yv + ub * u) >> 16);
		}
	}
	return { .width = w, .height = h, .bit_depth = 8, .format = RGB, .pixels = out, .allocator = allocator };
}

fn void? VideoDecoder.create_bs_buffer(&self, usz cap)
{
	if (self.bs_buf != null) vk::destroyBuffer(self.gpu.handle, self.bs_buf, null);
	if (self.bs_mem != null) vk::freeMemory(self.gpu.handle, self.bs_mem, null);
	self.bs_buf = (vk::Buffer)null;
	self.bs_mem = (vk::DeviceMemory)null;
	self.bs_mapped = null;
	self.bs_cap = 0;

	vk::VideoDecodeH264ProfileInfoKHR h264_p;
	vk::VideoProfileInfoKHR prof;
	init_profile(self.profile_idc, &h264_p, &prof);
	vk::VideoProfileListInfoKHR list = {
		.sType = STRUCTURE_TYPE_VIDEO_PROFILE_LIST_INFO_KHR,
		.profileCount = 1,
		.pProfiles = &prof,
	};
	vk::BufferCreateInfo info = {
		.sType = STRUCTURE_TYPE_BUFFER_CREATE_INFO,
		.pNext = &list,
		.size = (vk::DeviceSize)cap,
		.usage = BUFFER_USAGE_VIDEO_DECODE_SRC_BIT_KHR,
		.sharingMode = SHARING_MODE_EXCLUSIVE,
	};
	vk::createBuffer(self.gpu.handle, &info, null, &self.bs_buf)!;
	vk::MemoryRequirements reqs;
	vk::getBufferMemoryRequirements(self.gpu.handle, self.bs_buf, &reqs);
	self.bs_mem = alloc_mem(self.gpu, reqs, MEMORY_PROPERTY_HOST_VISIBLE_BIT | MEMORY_PROPERTY_HOST_COHERENT_BIT)!;
	vk::bindBufferMemory(self.gpu.handle, self.bs_buf, self.bs_mem, 0)!;
	vk::mapMemory(self.gpu.handle, self.bs_mem, 0, (vk::DeviceSize)cap, (vk::MemoryMapFlags)0, &self.bs_mapped)!;
	self.bs_cap = cap;
}

fn void? VideoDecoder.create_nv12_image(
	&self, vk::VideoProfileListInfoKHR* list, uint w, uint h, uint layers,
	vk::ImageUsageFlags usage, bool shared_qf, vk::ImageViewType view_type,
	vk::Image* out_img, vk::DeviceMemory* out_mem, vk::ImageView* out_view
)
{
	uint[2] qfs = { self.gpu.video_decode.index, self.gpu.graphics.index };
	bool concurrent = shared_qf && qfs[0] != qfs[1];
	vk::ImageCreateInfo info = {
		.sType = STRUCTURE_TYPE_IMAGE_CREATE_INFO,
		.pNext = list,
		.imageType = IMAGE_TYPE_2D,
		.format = FORMAT_G8_B8R8_2PLANE_420_UNORM,
		.extent = { .width = w, .height = h, .depth = 1 },
		.mipLevels = 1,
		.arrayLayers = layers,
		.samples = SAMPLE_COUNT_1_BIT,
		.tiling = IMAGE_TILING_OPTIMAL,
		.usage = usage,
		.sharingMode = concurrent ? SHARING_MODE_CONCURRENT : SHARING_MODE_EXCLUSIVE,
		.queueFamilyIndexCount = concurrent ? 2 : 0,
		.pQueueFamilyIndices = concurrent ? &qfs[0] : null,
		.initialLayout = IMAGE_LAYOUT_UNDEFINED,
	};
	vk::createImage(self.gpu.handle, &info, null, out_img)!;
	vk::MemoryRequirements reqs;
	vk::getImageMemoryRequirements(self.gpu.handle, *out_img, &reqs);
	*out_mem = alloc_mem(self.gpu, reqs, MEMORY_PROPERTY_DEVICE_LOCAL_BIT)!;
	vk::bindImageMemory(self.gpu.handle, *out_img, *out_mem, 0)!;
	vk::ImageViewCreateInfo view_info = {
		.sType = STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
		.image = *out_img,
		.viewType = view_type,
		.format = FORMAT_G8_B8R8_2PLANE_420_UNORM,
		.subresourceRange = {
			.aspectMask = IMAGE_ASPECT_COLOR_BIT,
			.baseMipLevel = 0,
			.levelCount = 1,
			.baseArrayLayer = 0,
			.layerCount = layers,
		},
	};
	vk::createImageView(self.gpu.handle, &view_info, null, out_view)!;
}

fn void? VideoDecoder.upload_params(&self, bool create, int only_sps, int only_pps) => @pool()
{
	vk::StdVideoH264ScalingLists[] sps_sls = alloc::new_array(tmem, vk::StdVideoH264ScalingLists, 32);
	vk::StdVideoH264SequenceParameterSet[] std_spss = alloc::new_array(tmem, vk::StdVideoH264SequenceParameterSet, 32);
	uint sps_count;
	for (uint i = 0; i < 32; i++)
	{
		if (only_sps >= 0 && (int)i != only_sps) continue;
		if (!self.hdr.sps[i].valid || (!create && self.sps_uploaded[i])) continue;
		fill_std_sps(&self.hdr.sps[i], &sps_sls[sps_count], &std_spss[sps_count]);
		sps_count++;
	}

	vk::StdVideoH264ScalingLists[] pps_sls = alloc::new_array(tmem, vk::StdVideoH264ScalingLists, 256);
	vk::StdVideoH264PictureParameterSet[] std_ppss = alloc::new_array(tmem, vk::StdVideoH264PictureParameterSet, 256);
	uint pps_count;
	for (uint i = 0; i < 256; i++)
	{
		if (only_pps >= 0 && (int)i != only_pps) continue;
		if (!self.hdr.pps[i].valid || (!create && self.pps_uploaded[i])) continue;
		fill_std_pps(&self.hdr.pps[i], &pps_sls[pps_count], &std_ppss[pps_count]);
		pps_count++;
	}

	vk::VideoDecodeH264SessionParametersAddInfoKHR add_info = {
		.s_type = STRUCTURE_TYPE_VIDEO_DECODE_H264_SESSION_PARAMETERS_ADD_INFO_KHR,
		.std_sps_count = sps_count,
		.p_std_spss = sps_count > 0 ? std_spss.ptr : null,
		.std_pps_count = pps_count,
		.p_std_ppss = pps_count > 0 ? std_ppss.ptr : null,
	};

	if (create)
	{
		vk::VideoDecodeH264SessionParametersCreateInfoKHR h264_params = {
			.s_type = STRUCTURE_TYPE_VIDEO_DECODE_H264_SESSION_PARAMETERS_CREATE_INFO_KHR,
			.max_std_sps_count = 32,
			.max_std_pps_count = 256,
			.p_parameters_add_info = (sps_count > 0 || pps_count > 0) ? &add_info : null,
		};
		vk::VideoSessionParametersCreateInfoKHR info = {
			.sType = STRUCTURE_TYPE_VIDEO_SESSION_PARAMETERS_CREATE_INFO_KHR,
			.pNext = &h264_params,
			.videoSession = self.session,
		};
		vk::createVideoSessionParametersKHR(self.gpu.handle, &info, null, &self.params)!;
	}
	else if (sps_count > 0 || pps_count > 0)
	{
		self.param_seq++;
		vk::VideoSessionParametersUpdateInfoKHR info = {
			.sType = STRUCTURE_TYPE_VIDEO_SESSION_PARAMETERS_UPDATE_INFO_KHR,
			.pNext = &add_info,
			.updateSequenceCount = self.param_seq,
		};
		vk::updateVideoSessionParametersKHR(self.gpu.handle, self.params, &info)!;
	}

	for (uint i = 0; i < sps_count; i++) self.sps_uploaded[(uint)std_spss[i].seq_parameter_set_id] = true;
	for (uint i = 0; i < pps_count; i++) self.pps_uploaded[(uint)std_ppss[i].pic_parameter_set_id] = true;
}

<*
 Open an H.264 MP4 file for hardware decode on `gpu`.

 @param [&inout] gpu : "Initialized GPU with `gpu.limits.video_decode_h264 == true`"
 @param [in] path : "Filesystem path to the MP4 file"
 @param [&inout] allocator : "Allocator for CPU-side metadata and GOP cache"

 @return? VIDEO_UNSUPPORTED, VIDEO_DECODE_FAILED, mp4::open!, h264::Decoder.configure!
*>
fn void? VideoDecoder.open(&self, Gpu* gpu, String path, MemAllocator allocator = mem)
{
	*self = { .allocator = allocator, .gpu = gpu, .last_decoded = -1, .needs_reset = true };
	foreach (&c : self.cache) c.sample_idx = -1;
	defer catch self.close();

	if (gpu == null || !gpu.limits.video_decode_h264) return VIDEO_UNSUPPORTED~;

	self.mp4 = mp4::open(path, allocator)!;
	if (self.mp4.rotation != 0) return VIDEO_UNSUPPORTED~;

	self.hdr.init(allocator);
	self.hdr.configure(self.mp4.avcc())!;

	h264::Sps* sps;
	for (uint i = 0; i < 32; i++)
	{
		if (self.hdr.sps[i].valid)
		{
			sps = &self.hdr.sps[i];
			break;
		}
	}
	if (sps == null) return VIDEO_UNSUPPORTED~;
	if (sps.profile_idc != 66 && sps.profile_idc != 77 && sps.profile_idc != 100) return VIDEO_UNSUPPORTED~;
	self.profile_idc = sps.profile_idc;

	vk::VideoDecodeH264ProfileInfoKHR h264_p;
	vk::VideoProfileInfoKHR prof;
	init_profile(self.profile_idc, &h264_p, &prof);

	vk::VideoDecodeH264CapabilitiesKHR h264_caps = {
		.s_type = STRUCTURE_TYPE_VIDEO_DECODE_H264_CAPABILITIES_KHR,
	};
	vk::VideoDecodeCapabilitiesKHR dec_caps = {
		.sType = STRUCTURE_TYPE_VIDEO_DECODE_CAPABILITIES_KHR,
		.pNext = &h264_caps,
	};
	vk::VideoCapabilitiesKHR caps = {
		.sType = STRUCTURE_TYPE_VIDEO_CAPABILITIES_KHR,
		.pNext = &dec_caps,
	};
	vk::getPhysicalDeviceVideoCapabilitiesKHR(gpu.pdevice, &prof, &caps) ?? VIDEO_UNSUPPORTED~!;

	self.coded_w = sps.width_mbs * 16;
	self.coded_h = sps.height_mbs * 16;
	if (self.coded_w < caps.minCodedExtent.width || self.coded_h < caps.minCodedExtent.height
		|| self.coded_w > caps.maxCodedExtent.width || self.coded_h > caps.maxCodedExtent.height)
	{
		return VIDEO_UNSUPPORTED~;
	}
	vk::StdVideoH264LevelIdc lvl = map_h264_level(sps.level_idc);
	if (lvl == STD_VIDEO_H264_LEVEL_IDC_INVALID || (uint)lvl > (uint)h264_caps.max_level_idc)
	{
		return VIDEO_UNSUPPORTED~;
	}
	uint gran_w = caps.pictureAccessGranularity.width > 0 ? caps.pictureAccessGranularity.width : 1;
	uint gran_h = caps.pictureAccessGranularity.height > 0 ? caps.pictureAccessGranularity.height : 1;
	self.aligned_w = (uint)align_up_u64(self.coded_w, gran_w);
	self.aligned_h = (uint)align_up_u64(self.coded_h, gran_h);
	self.min_bs_size_align = math::max(1ul, (ulong)caps.minBitstreamBufferSizeAlignment);
	self.min_bs_offset_align = math::max(1ul, (ulong)caps.minBitstreamBufferOffsetAlignment);

	if (((uint)dec_caps.flags & (uint)vk::VideoDecodeCapabilityFlagBitsKHR.VIDEO_DECODE_CAPABILITY_DPB_AND_OUTPUT_DISTINCT_BIT_KHR) != 0
		&& format_supported(gpu, &prof, IMAGE_USAGE_VIDEO_DECODE_DPB_BIT_KHR, FORMAT_G8_B8R8_2PLANE_420_UNORM)
		&& format_supported(gpu, &prof, IMAGE_USAGE_VIDEO_DECODE_DST_BIT_KHR | IMAGE_USAGE_TRANSFER_SRC_BIT, FORMAT_G8_B8R8_2PLANE_420_UNORM))
	{
		self.distinct_mode = true;
	}
	else if (((uint)dec_caps.flags & (uint)vk::VideoDecodeCapabilityFlagBitsKHR.VIDEO_DECODE_CAPABILITY_DPB_AND_OUTPUT_COINCIDE_BIT_KHR) != 0
		&& format_supported(gpu, &prof, IMAGE_USAGE_VIDEO_DECODE_DPB_BIT_KHR | IMAGE_USAGE_VIDEO_DECODE_DST_BIT_KHR | IMAGE_USAGE_TRANSFER_SRC_BIT, FORMAT_G8_B8R8_2PLANE_420_UNORM))
	{
		self.distinct_mode = false;
	}
	else
	{
		return VIDEO_UNSUPPORTED~;
	}

	self.dpb_slots = math::min(caps.maxDpbSlots, MAX_VK_DPB_SLOTS);
	uint max_active = math::min(caps.maxActiveReferencePictures, 16u);
	if (self.dpb_slots < sps.max_num_ref_frames + 1 || max_active < sps.max_num_ref_frames)
	{
		return VIDEO_UNSUPPORTED~;
	}

	vk::ExtensionProperties std_ver = {
		.specVersion = vk::STD_VULKAN_VIDEO_CODEC_H264_DECODE_SPEC_VERSION,
	};
	String std_name = vk::STD_VULKAN_VIDEO_CODEC_H264_DECODE_EXTENSION_NAME.str_view();
	std_ver.extensionName[:std_name.len] = std_name[..];

	vk::VideoSessionCreateInfoKHR sess_info = {
		.sType = STRUCTURE_TYPE_VIDEO_SESSION_CREATE_INFO_KHR,
		.queueFamilyIndex = gpu.video_decode.index,
		.pVideoProfile = &prof,
		.pictureFormat = FORMAT_G8_B8R8_2PLANE_420_UNORM,
		.maxCodedExtent = { .width = self.aligned_w, .height = self.aligned_h },
		.referencePictureFormat = FORMAT_G8_B8R8_2PLANE_420_UNORM,
		.maxDpbSlots = self.dpb_slots,
		.maxActiveReferencePictures = max_active,
		.pStdHeaderVersion = &std_ver,
	};
	vk::createVideoSessionKHR(gpu.handle, &sess_info, null, &self.session)!;

	uint mem_count = 0;
	vk::getVideoSessionMemoryRequirementsKHR(gpu.handle, self.session, &mem_count, null)!;
	if (mem_count > 0)
	{
		self.session_mem = alloc::new_array(allocator, vk::DeviceMemory, (sz)mem_count);
		@pool()
		{
			vk::VideoSessionMemoryRequirementsKHR[] reqs = alloc::new_array(tmem, vk::VideoSessionMemoryRequirementsKHR, (sz)mem_count);
			vk::BindVideoSessionMemoryInfoKHR[] binds = alloc::new_array(tmem, vk::BindVideoSessionMemoryInfoKHR, (sz)mem_count);
			foreach (&r : reqs) r.sType = STRUCTURE_TYPE_VIDEO_SESSION_MEMORY_REQUIREMENTS_KHR;
			vk::getVideoSessionMemoryRequirementsKHR(gpu.handle, self.session, &mem_count, reqs.ptr)!;
			for (uint i = 0; i < mem_count; i++)
			{
				self.session_mem[i] = alloc_mem(gpu, reqs[i].memoryRequirements, MEMORY_PROPERTY_DEVICE_LOCAL_BIT)!;
				binds[i] = {
					.sType = STRUCTURE_TYPE_BIND_VIDEO_SESSION_MEMORY_INFO_KHR,
					.memoryBindIndex = reqs[i].memoryBindIndex,
					.memory = self.session_mem[i],
					.memoryOffset = 0,
					.memorySize = reqs[i].memoryRequirements.size,
				};
			}
			vk::bindVideoSessionMemoryKHR(gpu.handle, self.session, mem_count, binds.ptr)!;
		};
	}

	self.upload_params(true, -1, -1)!;

	vk::VideoProfileListInfoKHR list = {
		.sType = STRUCTURE_TYPE_VIDEO_PROFILE_LIST_INFO_KHR,
		.profileCount = 1,
		.pProfiles = &prof,
	};
	vk::ImageUsageFlags dpb_usage = self.distinct_mode
		? IMAGE_USAGE_VIDEO_DECODE_DPB_BIT_KHR
		: (IMAGE_USAGE_VIDEO_DECODE_DPB_BIT_KHR | IMAGE_USAGE_VIDEO_DECODE_DST_BIT_KHR | IMAGE_USAGE_TRANSFER_SRC_BIT);
	self.create_nv12_image(&list, self.aligned_w, self.aligned_h, self.dpb_slots, dpb_usage,
		!self.distinct_mode, IMAGE_VIEW_TYPE_2D_ARRAY, &self.dpb_image, &self.dpb_mem, &self.dpb_view)!;
	if (self.distinct_mode)
	{
		self.create_nv12_image(&list, self.aligned_w, self.aligned_h, 1,
			IMAGE_USAGE_VIDEO_DECODE_DST_BIT_KHR | IMAGE_USAGE_TRANSFER_SRC_BIT,
			true, IMAGE_VIEW_TYPE_2D, &self.dst_image, &self.dst_mem, &self.dst_view)!;
	}

	self.read_size = (usz)self.coded_w * (usz)self.coded_h * 3 / 2;
	vk::BufferCreateInfo rb_info = {
		.sType = STRUCTURE_TYPE_BUFFER_CREATE_INFO,
		.size = (vk::DeviceSize)self.read_size,
		.usage = BUFFER_USAGE_TRANSFER_DST_BIT,
		.sharingMode = SHARING_MODE_EXCLUSIVE,
	};
	vk::createBuffer(gpu.handle, &rb_info, null, &self.read_buf)!;
	vk::MemoryRequirements rb_reqs;
	vk::getBufferMemoryRequirements(gpu.handle, self.read_buf, &rb_reqs);
	self.read_mem = alloc_mem(gpu, rb_reqs, MEMORY_PROPERTY_HOST_VISIBLE_BIT | MEMORY_PROPERTY_HOST_COHERENT_BIT)!;
	vk::bindBufferMemory(gpu.handle, self.read_buf, self.read_mem, 0)!;
	vk::mapMemory(gpu.handle, self.read_mem, 0, (vk::DeviceSize)self.read_size, (vk::MemoryMapFlags)0, &self.read_mapped)!;

	usz init_bs = math::max((usz)65536, (usz)align_up_u64((ulong)self.mp4.sample.len + 4096, self.min_bs_size_align));
	self.create_bs_buffer(init_bs)!;

	self.video_pool = gpu.handle.createCommandPool(queue: gpu.video_decode.index)!;
	vk::CommandBufferAllocateInfo valloc = {
		.sType = STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
		.commandPool = self.video_pool,
		.level = COMMAND_BUFFER_LEVEL_PRIMARY,
		.commandBufferCount = 1,
	};
	vk::allocateCommandBuffers(gpu.handle, &valloc, &self.video_cmd)!;
	vk::FenceCreateInfo fi = { .sType = STRUCTURE_TYPE_FENCE_CREATE_INFO };
	vk::createFence(gpu.handle, &fi, null, &self.video_fence)!;

	self.xfer_pool = gpu.handle.createCommandPool(queue: gpu.graphics.index)!;
	vk::CommandBufferAllocateInfo xalloc = {
		.sType = STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
		.commandPool = self.xfer_pool,
		.level = COMMAND_BUFFER_LEVEL_PRIMARY,
		.commandBufferCount = 1,
	};
	vk::allocateCommandBuffers(gpu.handle, &xalloc, &self.xfer_cmd)!;
	vk::createFence(gpu.handle, &fi, null, &self.xfer_fence)!;

	self.width = self.mp4.width;
	self.height = self.mp4.height;
	self.frames = self.mp4.frames;
	self.fps = self.mp4.fps;

	self.sample_to_display = alloc::new_array(allocator, usz, (sz)self.frames);
	for (usz k = 0; k < self.frames; k++)
	{
		self.sample_to_display[self.mp4.display_sample(k)] = k;
	}
}

fn void VideoDecoder.clear_cache(&self)
{
	foreach (&c : self.cache) c.sample_idx = -1;
}

fn void VideoDecoder.store_cache(&self, sz sample_idx, h264::Picture* pic)
{
	usz y_len = (usz)self.coded_w * (usz)self.coded_h;
	usz uv_len = y_len / 2;
	CachedNv12* slot;
	foreach (&c : self.cache)
	{
		if (c.sample_idx == sample_idx)
		{
			slot = c;
			break;
		}
	}
	if (!slot)
	{
		foreach (&c : self.cache)
		{
			if (c.sample_idx < 0)
			{
				slot = c;
				break;
			}
		}
	}
	if (!slot) slot = &self.cache[0];
	if (slot.y.len != y_len)
	{
		if (slot.y.len > 0) alloc::free(self.allocator, slot.y);
		if (slot.uv.len > 0) alloc::free(self.allocator, slot.uv);
		slot.y = alloc::new_array(self.allocator, char, (sz)y_len);
		slot.uv = alloc::new_array(self.allocator, char, (sz)uv_len);
	}
	char* src = (char*)self.read_mapped;
	slot.y[..] = src[:y_len];
	slot.uv[..] = src[y_len:uv_len];
	slot.sample_idx = sample_idx;
	slot.width = self.coded_w;
	slot.height = self.coded_h;
	slot.crop_l = pic.crop_left;
	slot.crop_r = pic.crop_right;
	slot.crop_t = pic.crop_top;
	slot.crop_b = pic.crop_bottom;
	slot.full_range = pic.full_range;
	slot.matrix = pic.matrix;
}

fn int VideoDecoder.find_slot(&self, int pic_id)
{
	if (pic_id <= 0) return -1;
	for (uint s = 0; s < self.dpb_slots; s++)
	{
		if (self.slot_pic_id[s] == pic_id) return (int)s;
	}
	return -1;
}

fn void? VideoDecoder.decode_sample(&self, usz sample_idx, bool readback)
{
	char[] sample = self.mp4.read_sample(sample_idx)!;
	uint nal_len_size = self.hdr.nal_length_size;

	// Compute Annex-B slice size and ensure staging buffer capacity.
	usz needed = 0;
	uint slice_count = 0;
	usz at = 0;
	while (at + nal_len_size <= sample.len)
	{
		usz len = 0;
		for (uint i = 0; i < nal_len_size; i++) len = (len << 8) | sample[at + i];
		at += nal_len_size;
		if (len > sample.len - at) return VIDEO_DECODE_FAILED~;
		if (len > 0)
		{
			uint ntype = sample[at] & 0x1F;
			if (ntype == 1 || ntype == 5)
			{
				needed += 3 + len;
				slice_count++;
			}
		}
		at += len;
	}

	h264::Picture* pic = self.hdr.decode_headers(sample)!;
	if (!pic || slice_count == 0) return;

	if (!self.sps_uploaded[self.hdr.cur_sps_id] || !self.pps_uploaded[self.hdr.cur_pps_id])
	{
		self.upload_params(false, (int)self.hdr.cur_sps_id, (int)self.hdr.cur_pps_id)!;
	}

	usz aligned_bs = (usz)align_up_u64((ulong)needed, self.min_bs_size_align);
	if (aligned_bs > self.bs_cap)
	{
		self.create_bs_buffer(math::max(aligned_bs, self.bs_cap * 2))!;
	}

	@pool()
	{
		uint[] slice_offsets = alloc::new_array(tmem, uint, (sz)slice_count);
		char* dst = (char*)self.bs_mapped;
		usz out_pos = 0;
		uint si = 0;
		at = 0;
		while (at + nal_len_size <= sample.len)
		{
			usz len = 0;
			for (uint i = 0; i < nal_len_size; i++) len = (len << 8) | sample[at + i];
			at += nal_len_size;
			if (len > 0)
			{
				uint ntype = sample[at] & 0x1F;
				if (ntype == 1 || ntype == 5)
				{
					slice_offsets[si++] = (uint)out_pos;
					dst[out_pos++] = 0;
					dst[out_pos++] = 0;
					dst[out_pos++] = 1;
					dst[out_pos:len] = sample[at:len];
					out_pos += len;
				}
			}
			at += len;
		}
		if (aligned_bs > out_pos) dst[out_pos:aligned_bs - out_pos] = 0;

		if (self.hdr.cur_idr) self.slot_pic_id[..] = 0;

		vk::StdVideoDecodeH264ReferenceInfo[MAX_VK_DPB_SLOTS] ref_infos;
		vk::VideoDecodeH264DpbSlotInfoKHR[MAX_VK_DPB_SLOTS] ref_dpbs;
		vk::VideoPictureResourceInfoKHR[MAX_VK_DPB_SLOTS] ref_res;
		vk::VideoReferenceSlotInfoKHR[MAX_VK_DPB_SLOTS] ref_slots;
		vk::VideoReferenceSlotInfoKHR[MAX_VK_DPB_SLOTS + 1] begin_slots;
		bool[MAX_VK_DPB_SLOTS] used_slot;
		uint ref_count = 0;

		for (uint i = 0; i < self.hdr.active_ref_count; i++)
		{
			h264::Picture* rp = &self.hdr.pics[self.hdr.active_refs[i]];
			int slot = self.find_slot((int)rp.id);
			if (slot < 0) continue;
			used_slot[slot] = true;
			ref_infos[ref_count] = {
				.flags = { .used_for_long_term_reference = rp.long_ref },
				.frame_num = (ushort)(rp.long_ref ? rp.long_idx : rp.frame_num),
				.pic_order_cnt = { rp.poc, rp.poc },
			};
			ref_dpbs[ref_count] = {
				.s_type = STRUCTURE_TYPE_VIDEO_DECODE_H264_DPB_SLOT_INFO_KHR,
				.p_std_reference_info = &ref_infos[ref_count],
			};
			ref_res[ref_count] = {
				.sType = STRUCTURE_TYPE_VIDEO_PICTURE_RESOURCE_INFO_KHR,
				.codedExtent = { .width = self.coded_w, .height = self.coded_h },
				.baseArrayLayer = (uint)slot,
				.imageViewBinding = self.dpb_view,
			};
			ref_slots[ref_count] = {
				.sType = STRUCTURE_TYPE_VIDEO_REFERENCE_SLOT_INFO_KHR,
				.pNext = &ref_dpbs[ref_count],
				.slotIndex = slot,
				.pPictureResource = &ref_res[ref_count],
			};
			begin_slots[ref_count] = ref_slots[ref_count];
			ref_count++;
		}

		int setup_slot = -1;
		uint dst_layer = 0;
		// Always provide a setup DPB slot when maxDpbSlots > 0 (VUID-08376).
		for (uint s = 0; s < self.dpb_slots; s++)
		{
			if (!used_slot[s] && self.slot_pic_id[s] == 0)
			{
				setup_slot = (int)s;
				break;
			}
		}
		if (setup_slot < 0)
		{
			for (uint s = 0; s < self.dpb_slots; s++)
			{
				if (!used_slot[s])
				{
					setup_slot = (int)s;
					break;
				}
			}
		}
		if (setup_slot < 0) return VIDEO_DECODE_FAILED~;
		if (!self.distinct_mode) dst_layer = (uint)setup_slot;

		uint begin_count = ref_count;
		vk::StdVideoDecodeH264ReferenceInfo setup_info;
		vk::VideoDecodeH264DpbSlotInfoKHR setup_dpb;
		vk::VideoPictureResourceInfoKHR setup_res;
		vk::VideoReferenceSlotInfoKHR setup_slot_info;
		if (setup_slot >= 0)
		{
			setup_info = {
				.flags = { .used_for_long_term_reference = pic.long_ref },
				.frame_num = (ushort)(pic.long_ref ? pic.long_idx : pic.frame_num),
				.pic_order_cnt = { pic.poc, pic.poc },
			};
			setup_dpb = {
				.s_type = STRUCTURE_TYPE_VIDEO_DECODE_H264_DPB_SLOT_INFO_KHR,
				.p_std_reference_info = &setup_info,
			};
			setup_res = {
				.sType = STRUCTURE_TYPE_VIDEO_PICTURE_RESOURCE_INFO_KHR,
				.codedExtent = { .width = self.coded_w, .height = self.coded_h },
				.baseArrayLayer = (uint)setup_slot,
				.imageViewBinding = self.dpb_view,
			};
			setup_slot_info = {
				.sType = STRUCTURE_TYPE_VIDEO_REFERENCE_SLOT_INFO_KHR,
				.pNext = &setup_dpb,
				.slotIndex = setup_slot,
				.pPictureResource = &setup_res,
			};
			begin_slots[begin_count++] = {
				.sType = STRUCTURE_TYPE_VIDEO_REFERENCE_SLOT_INFO_KHR,
				.slotIndex = -1,
				.pPictureResource = &setup_res,
			};
		}

		vk::StdVideoDecodeH264PictureInfo std_pic = {
			.flags = {
				.field_pic_flag = false,
				.is_intra = self.hdr.cur_is_intra,
				.idr_pic_flag = self.hdr.cur_idr,
				.bottom_field_flag = false,
				.is_reference = self.hdr.cur_ref,
				.complementary_field_pair = false,
			},
			.seq_parameter_set_id = (char)self.hdr.cur_sps_id,
			.pic_parameter_set_id = (char)self.hdr.cur_pps_id,
			.frame_num = (ushort)pic.frame_num,
			.idr_pic_id = (ushort)self.hdr.cur_idr_pic_id,
			.pic_order_cnt = { pic.poc, pic.poc },
		};
		vk::VideoDecodeH264PictureInfoKHR h264_pic = {
			.s_type = STRUCTURE_TYPE_VIDEO_DECODE_H264_PICTURE_INFO_KHR,
			.p_std_picture_info = &std_pic,
			.slice_count = slice_count,
			.p_slice_offsets = slice_offsets.ptr,
		};
		vk::VideoPictureResourceInfoKHR dst_res = {
			.sType = STRUCTURE_TYPE_VIDEO_PICTURE_RESOURCE_INFO_KHR,
			.codedExtent = { .width = self.coded_w, .height = self.coded_h },
			.baseArrayLayer = dst_layer,
			.imageViewBinding = self.distinct_mode ? self.dst_view : self.dpb_view,
		};
		vk::VideoDecodeInfoKHR decode_info = {
			.sType = STRUCTURE_TYPE_VIDEO_DECODE_INFO_KHR,
			.pNext = &h264_pic,
			.srcBuffer = self.bs_buf,
			.srcBufferOffset = 0,
			.srcBufferRange = (vk::DeviceSize)aligned_bs,
			.dstPictureResource = dst_res,
			.pSetupReferenceSlot = setup_slot >= 0 ? &setup_slot_info : null,
			.referenceSlotCount = ref_count,
			.pReferenceSlots = ref_count > 0 ? &ref_slots[0] : null,
		};

		vk::resetCommandPool(self.gpu.handle, self.video_pool, (vk::CommandPoolResetFlags)0)!;
		vk::CommandBufferBeginInfo cbi = {
			.sType = STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
			.flags = COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
		};
		vk::beginCommandBuffer(self.video_cmd, &cbi)!;

		if (self.needs_reset)
		{
			if (!self.dpb_ready)
			{
				vk::ImageMemoryBarrier2 dpb_init = {
					.sType = STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2,
					.srcStageMask = PIPELINE_STAGE_2_NONE,
					.srcAccessMask = ACCESS_2_NONE,
					.dstStageMask = PIPELINE_STAGE_2_VIDEO_DECODE_BIT_KHR,
					.dstAccessMask = ACCESS_2_VIDEO_DECODE_READ_BIT_KHR | ACCESS_2_VIDEO_DECODE_WRITE_BIT_KHR,
					.oldLayout = IMAGE_LAYOUT_UNDEFINED,
					.newLayout = IMAGE_LAYOUT_VIDEO_DECODE_DPB_KHR,
					.srcQueueFamilyIndex = vk::QUEUE_FAMILY_IGNORED,
					.dstQueueFamilyIndex = vk::QUEUE_FAMILY_IGNORED,
					.image = self.dpb_image,
					.subresourceRange = {
						.aspectMask = IMAGE_ASPECT_COLOR_BIT,
						.levelCount = 1,
						.layerCount = self.dpb_slots,
					},
				};
				vk::DependencyInfo dep = {
					.sType = STRUCTURE_TYPE_DEPENDENCY_INFO,
					.imageMemoryBarrierCount = 1,
					.pImageMemoryBarriers = &dpb_init,
				};
				vk::cmdPipelineBarrier2(self.video_cmd, &dep);
				self.dpb_ready = true;
			}
			vk::VideoBeginCodingInfoKHR rbegin = {
				.sType = STRUCTURE_TYPE_VIDEO_BEGIN_CODING_INFO_KHR,
				.videoSession = self.session,
				.videoSessionParameters = self.params,
			};
			vk::VideoCodingControlInfoKHR rctrl = {
				.sType = STRUCTURE_TYPE_VIDEO_CODING_CONTROL_INFO_KHR,
				.flags = VIDEO_CODING_CONTROL_RESET_BIT_KHR,
			};
			vk::VideoEndCodingInfoKHR rend = {
				.sType = STRUCTURE_TYPE_VIDEO_END_CODING_INFO_KHR,
			};
			vk::cmdBeginVideoCodingKHR(self.video_cmd, &rbegin);
			vk::cmdControlVideoCodingKHR(self.video_cmd, &rctrl);
			vk::cmdEndVideoCodingKHR(self.video_cmd, &rend);
			self.needs_reset = false;
		}

		if (self.distinct_mode)
		{
			vk::ImageMemoryBarrier2 dst_bar = {
				.sType = STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2,
				.srcStageMask = PIPELINE_STAGE_2_NONE,
				.srcAccessMask = ACCESS_2_NONE,
				.dstStageMask = PIPELINE_STAGE_2_VIDEO_DECODE_BIT_KHR,
				.dstAccessMask = ACCESS_2_VIDEO_DECODE_WRITE_BIT_KHR,
				.oldLayout = IMAGE_LAYOUT_UNDEFINED,
				.newLayout = IMAGE_LAYOUT_VIDEO_DECODE_DST_KHR,
				.srcQueueFamilyIndex = vk::QUEUE_FAMILY_IGNORED,
				.dstQueueFamilyIndex = vk::QUEUE_FAMILY_IGNORED,
				.image = self.dst_image,
				.subresourceRange = {
					.aspectMask = IMAGE_ASPECT_COLOR_BIT,
					.levelCount = 1,
					.layerCount = 1,
				},
			};
			vk::DependencyInfo dep = {
				.sType = STRUCTURE_TYPE_DEPENDENCY_INFO,
				.imageMemoryBarrierCount = 1,
				.pImageMemoryBarriers = &dst_bar,
			};
			vk::cmdPipelineBarrier2(self.video_cmd, &dep);
		}

		vk::VideoBeginCodingInfoKHR begin_info = {
			.sType = STRUCTURE_TYPE_VIDEO_BEGIN_CODING_INFO_KHR,
			.videoSession = self.session,
			.videoSessionParameters = self.params,
			.referenceSlotCount = begin_count,
			.pReferenceSlots = begin_count > 0 ? &begin_slots[0] : null,
		};
		vk::VideoEndCodingInfoKHR end_info = {
			.sType = STRUCTURE_TYPE_VIDEO_END_CODING_INFO_KHR,
		};
		vk::cmdBeginVideoCodingKHR(self.video_cmd, &begin_info);
		vk::cmdDecodeVideoKHR(self.video_cmd, &decode_info);
		vk::cmdEndVideoCodingKHR(self.video_cmd, &end_info);
		vk::endCommandBuffer(self.video_cmd)!;

		vk::resetFences(self.gpu.handle, 1, &self.video_fence)!;
		vk::CommandBufferSubmitInfo csi = {
			.sType = STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO,
			.commandBuffer = self.video_cmd,
		};
		vk::SubmitInfo2 si2 = {
			.sType = STRUCTURE_TYPE_SUBMIT_INFO_2,
			.commandBufferInfoCount = 1,
			.pCommandBufferInfos = &csi,
		};
		vk::queueSubmit2(self.gpu.video_decode.handle, 1, &si2, self.video_fence)!;
		vk::waitForFences(self.gpu.handle, 1, &self.video_fence, vk::TRUE, ulong::max)!;

		// Synchronize slot tracking with the post-MMCO DPB state of `self.hdr`.
		for (uint s = 0; s < self.dpb_slots; s++)
		{
			int id = self.slot_pic_id[s];
			if (id == 0) continue;
			bool alive = false;
			foreach (&p : self.hdr.pics)
			{
				if ((int)p.id == id && (p.short_ref || p.long_ref))
				{
					alive = true;
					break;
				}
			}
			if (!alive) self.slot_pic_id[s] = 0;
		}
		if (setup_slot >= 0 && (pic.short_ref || pic.long_ref))
		{
			self.slot_pic_id[setup_slot] = (int)pic.id;
		}

		if (readback)
		{
			vk::Image target_img = self.distinct_mode ? self.dst_image : self.dpb_image;
			vk::ImageLayout old_layout = self.distinct_mode ? IMAGE_LAYOUT_VIDEO_DECODE_DST_KHR : IMAGE_LAYOUT_VIDEO_DECODE_DPB_KHR;
			vk::resetCommandPool(self.gpu.handle, self.xfer_pool, (vk::CommandPoolResetFlags)0)!;
			vk::beginCommandBuffer(self.xfer_cmd, &cbi)!;

			vk::ImageMemoryBarrier2 to_src = {
				.sType = STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2,
				.srcStageMask = PIPELINE_STAGE_2_NONE,
				.srcAccessMask = ACCESS_2_NONE,
				.dstStageMask = PIPELINE_STAGE_2_COPY_BIT,
				.dstAccessMask = ACCESS_2_TRANSFER_READ_BIT,
				.oldLayout = old_layout,
				.newLayout = IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
				.srcQueueFamilyIndex = vk::QUEUE_FAMILY_IGNORED,
				.dstQueueFamilyIndex = vk::QUEUE_FAMILY_IGNORED,
				.image = target_img,
				.subresourceRange = {
					.aspectMask = IMAGE_ASPECT_COLOR_BIT,
					.baseArrayLayer = dst_layer,
					.levelCount = 1,
					.layerCount = 1,
				},
			};
			vk::DependencyInfo dep_src = {
				.sType = STRUCTURE_TYPE_DEPENDENCY_INFO,
				.imageMemoryBarrierCount = 1,
				.pImageMemoryBarriers = &to_src,
			};
			vk::cmdPipelineBarrier2(self.xfer_cmd, &dep_src);

			vk::BufferImageCopy[2] copies = {
				{
					.bufferOffset = 0,
					.imageSubresource = {
						.aspectMask = IMAGE_ASPECT_PLANE_0_BIT,
						.baseArrayLayer = dst_layer,
						.layerCount = 1,
					},
					.imageExtent = { .width = self.coded_w, .height = self.coded_h, .depth = 1 },
				},
				{
					.bufferOffset = (vk::DeviceSize)((ulong)self.coded_w * (ulong)self.coded_h),
					.imageSubresource = {
						.aspectMask = IMAGE_ASPECT_PLANE_1_BIT,
						.baseArrayLayer = dst_layer,
						.layerCount = 1,
					},
					.imageExtent = { .width = self.coded_w / 2, .height = self.coded_h / 2, .depth = 1 },
				},
			};
			vk::cmdCopyImageToBuffer(self.xfer_cmd, target_img, IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, self.read_buf, 2, &copies[0]);

			if (!self.distinct_mode)
			{
				vk::ImageMemoryBarrier2 back = {
					.sType = STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2,
					.srcStageMask = PIPELINE_STAGE_2_COPY_BIT,
					.srcAccessMask = ACCESS_2_TRANSFER_READ_BIT,
					.dstStageMask = PIPELINE_STAGE_2_NONE,
					.dstAccessMask = ACCESS_2_NONE,
					.oldLayout = IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
					.newLayout = IMAGE_LAYOUT_VIDEO_DECODE_DPB_KHR,
					.srcQueueFamilyIndex = vk::QUEUE_FAMILY_IGNORED,
					.dstQueueFamilyIndex = vk::QUEUE_FAMILY_IGNORED,
					.image = target_img,
					.subresourceRange = {
						.aspectMask = IMAGE_ASPECT_COLOR_BIT,
						.baseArrayLayer = dst_layer,
						.levelCount = 1,
						.layerCount = 1,
					},
				};
				vk::DependencyInfo dep_back = {
					.sType = STRUCTURE_TYPE_DEPENDENCY_INFO,
					.imageMemoryBarrierCount = 1,
					.pImageMemoryBarriers = &back,
				};
				vk::cmdPipelineBarrier2(self.xfer_cmd, &dep_back);
			}
			vk::endCommandBuffer(self.xfer_cmd)!;

			vk::resetFences(self.gpu.handle, 1, &self.xfer_fence)!;
			vk::CommandBufferSubmitInfo xcsi = {
				.sType = STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO,
				.commandBuffer = self.xfer_cmd,
			};
			vk::SubmitInfo2 xsi2 = {
				.sType = STRUCTURE_TYPE_SUBMIT_INFO_2,
				.commandBufferInfoCount = 1,
				.pCommandBufferInfos = &xcsi,
			};
			vk::queueSubmit2(self.gpu.graphics.handle, 1, &xsi2, self.xfer_fence)!;
			vk::waitForFences(self.gpu.handle, 1, &self.xfer_fence, vk::TRUE, ulong::max)!;

			self.store_cache((sz)sample_idx, pic);
		}
	};
}

<*
 Decode presentation-order frame `k` on the GPU and return it as an RGB8 image.

 @param k : "Zero-based presentation-order frame index"
 @param [&inout] allocator : "Allocator owning the returned image pixels"

 @return "RGB8 image owned by `allocator`"
 @return? mp4::NO_FRAME, VIDEO_DECODE_FAILED
*>
fn image::Image? VideoDecoder.frame(&self, usz k, MemAllocator allocator = mem)
{
	if (k >= self.frames) return mp4::NO_FRAME~;
	usz target = self.mp4.display_sample(k);
	foreach (&c : self.cache)
	{
		if (c.sample_idx == (sz)target) return nv12_to_image(c, allocator);
	}

	usz start = (usz)(self.last_decoded + 1);
	usz sync = self.mp4.sync_before_sample(target);
	if (self.last_decoded < 0 || (sz)target < self.last_decoded || sync > start)
	{
		self.clear_cache();
		self.hdr.reset();
		self.slot_pic_id[..] = 0;
		self.needs_reset = true;
		start = sync;
	}

	for (usz i = start; i <= target; i++)
	{
		bool want = i == target || self.sample_to_display[i] > k;
		self.decode_sample(i, want)!;
		self.last_decoded = (sz)i;
	}
	foreach (&c : self.cache)
	{
		if (c.sample_idx == (sz)target) return nv12_to_image(c, allocator);
	}
	return VIDEO_DECODE_FAILED~;
}

<*
 Release all Vulkan video resources, device memory, caches, and the MP4 file.
 Safe to call on a partially opened decoder.
*>
fn void VideoDecoder.close(&self)
{
	if (self.gpu != null && self.gpu.handle != null)
	{
		self.gpu.wait_idle();
		if (self.video_fence != null) vk::destroyFence(self.gpu.handle, self.video_fence, null);
		if (self.video_pool != null) vk::destroyCommandPool(self.gpu.handle, self.video_pool, null);
		if (self.xfer_fence != null) vk::destroyFence(self.gpu.handle, self.xfer_fence, null);
		if (self.xfer_pool != null) vk::destroyCommandPool(self.gpu.handle, self.xfer_pool, null);
		if (self.bs_buf != null) vk::destroyBuffer(self.gpu.handle, self.bs_buf, null);
		if (self.bs_mem != null) vk::freeMemory(self.gpu.handle, self.bs_mem, null);
		if (self.read_buf != null) vk::destroyBuffer(self.gpu.handle, self.read_buf, null);
		if (self.read_mem != null) vk::freeMemory(self.gpu.handle, self.read_mem, null);
		if (self.dst_view != null) vk::destroyImageView(self.gpu.handle, self.dst_view, null);
		if (self.dst_image != null) vk::destroyImage(self.gpu.handle, self.dst_image, null);
		if (self.dst_mem != null) vk::freeMemory(self.gpu.handle, self.dst_mem, null);
		if (self.dpb_view != null) vk::destroyImageView(self.gpu.handle, self.dpb_view, null);
		if (self.dpb_image != null) vk::destroyImage(self.gpu.handle, self.dpb_image, null);
		if (self.dpb_mem != null) vk::freeMemory(self.gpu.handle, self.dpb_mem, null);
		if (self.params != null) vk::destroyVideoSessionParametersKHR(self.gpu.handle, self.params, null);
		if (self.session != null) vk::destroyVideoSessionKHR(self.gpu.handle, self.session, null);
		foreach (m : self.session_mem)
		{
			if (m != null) vk::freeMemory(self.gpu.handle, m, null);
		}
	}
	if (self.allocator != null)
	{
		if (self.session_mem.len > 0) alloc::free(self.allocator, self.session_mem);
		if (self.sample_to_display.len > 0) alloc::free(self.allocator, self.sample_to_display);
		foreach (&c : self.cache)
		{
			if (c.y.len > 0) alloc::free(self.allocator, c.y);
			if (c.uv.len > 0) alloc::free(self.allocator, c.uv);
		}
	}
	if (self.hdr.allocator != null) self.hdr.free();
	if (self.mp4.allocator != null) self.mp4.close();
	*self = { .last_decoded = -1 };
}
