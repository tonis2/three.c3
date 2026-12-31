<*
 ABI and end-to-end tests for `three::VideoDecoder` (`VK_KHR_video_decode_h264`).

     c3c test --test-noleak --test-filter video_decode
*>
module three_tests::video_decode;

import three;
import three_tests::device;
import vk;
import image;
import image::mp4;
import std::io;
import std::io::path;
import std::os::process;

fn void encode_clip(String path, uint w, uint h, uint frames, String[] extra)
{
	@pool()
	{
		String src = string::tformat("testsrc2=size=%dx%d:rate=24", w, h);
		String fstr = string::tformat("%d", frames);
		String[32] cmd;
		usz n;
		cmd[n++] = "ffmpeg";
		cmd[n++] = "-y";
		cmd[n++] = "-nostdin";
		cmd[n++] = "-v";
		cmd[n++] = "error";
		cmd[n++] = "-f";
		cmd[n++] = "lavfi";
		cmd[n++] = "-i";
		cmd[n++] = src;
		cmd[n++] = "-frames:v";
		cmd[n++] = fstr;
		cmd[n++] = "-c:v";
		cmd[n++] = "libx264";
		foreach (a : extra) cmd[n++] = a;
		cmd[n++] = "-pix_fmt";
		cmd[n++] = "yuv420p";
		cmd[n++] = path;
		CInt code = process::run(cmd[:n], options: INHERIT_ENV | NO_WINDOW, in: process::CAPTURE, out: process::CAPTURE, err: process::INHERIT)!!;
		test::@check(code == 0, "ffmpeg encode failed for %s", path);
	};
}

fn void compare_clip(three::Gpu* gpu, String name, String path, usz frames, usz[] seeks = {})
{
	three::VideoDecoder vk_dec;
	if (catch err = vk_dec.open(gpu, path))
	{
		if (err == three::VIDEO_UNSUPPORTED && name == "baseline")
		{
			io::printfn("skipping %s (below device minCodedExtent or unsupported)", name);
			return;
		}
		test::@check(false, "%s vk_dec.open failed: %s", name, err);
		return;
	}
	defer vk_dec.close();

	mp4::Video cpu = mp4::open(path)!!;
	defer cpu.close();
	test::eq(vk_dec.width, cpu.width);
	test::eq(vk_dec.height, cpu.height);
	test::eq(vk_dec.frames, cpu.frames);

	for (usz k = 0; k < frames; k++)
	{
		image::Image got = vk_dec.frame(k)!!;
		defer got.free();
		image::Image want = cpu.frame(k)!!;
		defer want.free();
		test::@check(got.pixels.len == want.pixels.len, "%s frame %d pixel len mismatch", name, k);
		usz bad = 0;
		for (usz i = 0; i < got.pixels.len; i++)
		{
			if (got.pixels[i] != want.pixels[i])
			{
				if (bad == 0)
				{
					io::printfn("%s frame %d (distinct=%s) first diff at byte %d: got %d want %d (val_errs=%d)",
						name, k, vk_dec.distinct_mode, i, got.pixels[i], want.pixels[i], gpu.sink.errors.len());
					if (gpu.sink.errors.len() > 0) io::printfn("%s", gpu.sink.errors.str_view());
				}
				bad++;
			}
		}
		test::@check(bad == 0, "%s frame %d: %d RGB bytes differ", name, k, bad);
	}
	foreach (k : seeks)
	{
		image::Image got = vk_dec.frame(k)!!;
		defer got.free();
		image::Image want = cpu.frame(k)!!;
		defer want.free();
		test::@check(got.pixels == want.pixels, "%s seek frame %d differs", name, k);
	}
}

fn void video_h264_abi_sizes() @test
{
	test::eq(vk::StdVideoH264ScalingLists::size, 484);
	test::eq(vk::StdVideoH264SequenceParameterSet::size, 88);
	test::eq(vk::StdVideoH264PictureParameterSet::size, 24);
	test::eq(vk::StdVideoDecodeH264PictureInfo::size, 20);
	test::eq(vk::StdVideoDecodeH264ReferenceInfo::size, 16);
	test::eq(vk::StdVideoH264SequenceParameterSetVui::size, 40);
	test::eq(vk::StdVideoH264HrdParameters::size, 308);
	test::eq(vk::VideoDecodeH264ProfileInfoKHR::size, 24);
	test::eq(vk::VideoDecodeH264CapabilitiesKHR::size, 32);
	test::eq(vk::VideoDecodeH264SessionParametersAddInfoKHR::size, 48);
	test::eq(vk::VideoDecodeH264SessionParametersCreateInfoKHR::size, 32);
	test::eq(vk::VideoDecodeH264PictureInfoKHR::size, 40);
	test::eq(vk::VideoDecodeH264DpbSlotInfoKHR::size, 24);
}

fn void vulkan_video_decode_matches_cpu() @test
{
	three::Renderer* renderer = device::borrow(validate: true, with_pass: false);
	defer device::release();
	three::Gpu* gpu = &renderer.gpu;
	if (!gpu.limits.video_decode_h264)
	{
		io::printn("skipping vulkan_video_decode_matches_cpu (no VK_KHR_video_decode_h264 queue)");
		return;
	}
	gpu.begin_capture();
	defer gpu.end_capture();

	const String DIR = "build/test_vk_video";
	(void)path::rmtree((Path)DIR);
	(void)path::mkdir(DIR, true);
	defer (void)path::rmtree((Path)DIR);

	compare_clip(gpu, "baseline", "lib/image.c3l/test/baseline_96x64.mp4", 12);

	String main_b = DIR +++ "/main_b.mp4";
	String[*] main_args = { "-profile:v", "main", "-bf", "3", "-x264-params", "b-pyramid=normal" };
	encode_clip(main_b, 128, 96, 24, &main_args);
	compare_clip(gpu, "main_b", main_b, 24);

	String high_b = DIR +++ "/high_b.mp4";
	String[*] high_args = { "-profile:v", "high", "-bf", "3", "-x264-params", "b-pyramid=normal:8x8dct=1" };
	encode_clip(high_b, 128, 96, 24, &high_args);
	compare_clip(gpu, "high_b", high_b, 24);

	String high_sl = DIR +++ "/high_sl.mp4";
	String[*] sl_args = { "-profile:v", "high", "-bf", "3", "-x264-params", "cqm=jvt:8x8dct=1" };
	encode_clip(high_sl, 128, 96, 24, &sl_args);
	compare_clip(gpu, "high_sl", high_sl, 24);

	String high_crop = DIR +++ "/high_crop.mp4";
	String[*] crop_args = { "-profile:v", "high", "-bf", "3", "-g", "10", "-x264-params", "b-pyramid=normal:8x8dct=1:weightp=2:weightb=1" };
	encode_clip(high_crop, 130, 98, 24, &crop_args);
	usz[*] seeks = { 0, 23, 7, 15, 2, 19 };
	compare_clip(gpu, "high_crop", high_crop, 24, &seeks);

	test::@check(gpu.sink.errors.len() == 0, "Vulkan validation errors: %s", gpu.sink.errors.str_view());
}
