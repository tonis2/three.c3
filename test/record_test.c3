<*
 Built-in `--record` video recorder and F9 toggle key (`src/app/record.c3`).
*>
module three_tests::record;

import three;
import three_tests::device;
import vk;
import c3w;
import std::core::test;
import std::io::file;
import std::thread;

fn void f9_toggles_recording_on_press_only() @test
{
	three::InputState f9_press;
	f9_press.pressed.set(c3w::EventKey.F9);
	f9_press.down.set(c3w::EventKey.F9);
	test::@check(three::wants_record(f9_press), "F9 press should toggle recording");

	three::InputState f9_held;
	f9_held.down.set(c3w::EventKey.F9);
	test::@check(!three::wants_record(f9_held), "holding F9 must not toggle again");

	three::InputState super_r;
	super_r.pressed.set(c3w::EventKey.R);
	super_r.down.set(c3w::EventKey.R);
	super_r.down.set(c3w::EventKey.LEFT_SUPER);
	test::@check(!three::wants_record(super_r), "Super+R must not toggle recording");

	three::InputState shift_r;
	shift_r.pressed.set(c3w::EventKey.R);
	shift_r.down.set(c3w::EventKey.LEFT_SHIFT);
	test::@check(!three::wants_record(shift_r), "Shift+R must not toggle recording");

	three::InputState bare_r;
	bare_r.pressed.set(c3w::EventKey.R);
	bare_r.down.set(c3w::EventKey.R);
	test::@check(!three::wants_record(bare_r), "bare R must not toggle recording");

	three::InputState idle;
	test::@check(!three::wants_record(idle), "idle frame must not toggle recording");
}

fn void parse_args_handles_record_flag_with_and_without_path() @test
{
	String[*] bare_args = { "three", "--record" };
	three::Options bare = three::parse_args(&bare_args)!!;
	test::@check(bare.record, "--record should enable recording");
	test::eq(bare.record_path, "");
	test::@check(!bare.headless, "--record should keep windowed mode");

	String[*] named_args = { "three", "--record", "demo.mp4" };
	three::Options named = three::parse_args(&named_args)!!;
	test::@check(named.record, "--record demo.mp4 should enable recording");
	test::eq(named.record_path, "demo.mp4");
	test::@check(!named.headless, "--record demo.mp4 should keep windowed mode");

	String[*] before_flag_args = { "three", "--record", "--script", "main.js" };
	three::Options before_flag = three::parse_args(&before_flag_args)!!;
	test::@check(before_flag.record, "--record before another flag should enable recording");
	test::eq(before_flag.record_path, "");
	test::eq(before_flag.scripts().len, 1);
	test::eq(before_flag.scripts()[0], "main.js");

	String[*] off_args = { "three", "--script", "main.js" };
	three::Options off = three::parse_args(&off_args)!!;
	test::@check(!off.record, "recording must stay off without --record");
	test::@check(!off.headless, "default run should remain windowed");
}

fn void record_extent_keeps_native_size_and_rounds_to_even() @test
{
	vk::Extent2D uhd = three::record_extent_for({ 3840, 2160 });
	test::eq(uhd.width, 3840u);
	test::eq(uhd.height, 2160u);

	vk::Extent2D qhd = three::record_extent_for({ 2560, 1440 });
	test::eq(qhd.width, 2560u);
	test::eq(qhd.height, 1440u);

	vk::Extent2D fhd = three::record_extent_for({ 1920, 1080 });
	test::eq(fhd.width, 1920u);
	test::eq(fhd.height, 1080u);

	vk::Extent2D hd = three::record_extent_for({ 1280, 720 });
	test::eq(hd.width, 1280u);
	test::eq(hd.height, 720u);

	vk::Extent2D odd = three::record_extent_for({ 1281, 721 });
	test::eq(odd.width, 1280u);
	test::eq(odd.height, 720u);

	vk::Extent2D tiny = three::record_extent_for({ 1, 1 });
	test::eq(tiny.width, 2u);
	test::eq(tiny.height, 2u);

	vk::Extent2D empty = three::record_extent_for({ 0, 720 });
	test::eq(empty.width, 0u);
	test::eq(empty.height, 0u);
}

fn void resolve_record_path_numbers_takes_and_adds_extension() @test
{
	uint next = 0;

	String p1 = three::resolve_record_path(mem, "demo.mp4", 1, &next);
	defer p1.free(mem);
	test::eq(p1, "demo.mp4");
	test::eq(next, 2u);

	String p2 = three::resolve_record_path(mem, "demo.mp4", next, &next);
	defer p2.free(mem);
	test::eq(p2, "demo-002.mp4");
	test::eq(next, 3u);

	String ext1 = three::resolve_record_path(mem, "demo", 1, &next);
	defer ext1.free(mem);
	test::eq(ext1, "demo.mp4");
	test::eq(next, 2u);

	String ext2 = three::resolve_record_path(mem, "dir.v1/demo", 2, &next);
	defer ext2.free(mem);
	test::eq(ext2, "dir.v1/demo-002.mp4");
	test::eq(next, 3u);

	String pat1 = three::resolve_record_path(mem, "clip-%03d.mp4", 1, &next);
	defer pat1.free(mem);
	test::eq(pat1, "clip-001.mp4");
	test::eq(next, 2u);

	String pat2 = three::resolve_record_path(mem, "clip-%03d.mp4", 2, &next);
	defer pat2.free(mem);
	test::eq(pat2, "clip-002.mp4");
	test::eq(next, 3u);

	bool created_existing = false;
	if (!file::exists("recording-001.mp4"))
	{
		file::save("recording-001.mp4", "")!!;
		created_existing = true;
	}
	defer if (created_existing) (void)file::delete("recording-001.mp4");

	String auto_path = three::resolve_record_path(mem, "", 1, &next);
	defer auto_path.free(mem);
	test::ne(auto_path, "recording-001.mp4");
	test::@check(next >= 3u, "auto path should advance past skipped recording-001.mp4");
}

fn void record_pacer_handles_60hz_120hz_and_hitches() @test
{
	three::RecordPacer p60;
	long[5] hz60_ns = {
		0,
		15_000_000,
		34_000_000,
		49_500_000,
		67_500_000,
	};
	foreach (t : hz60_ns)
	{
		test::@check(p60.should_capture(t), "60Hz jittered frame should be captured");
		p60.mark_captured(t);
		test::eq(p60.repeats_for(t), 1u);
	}

	three::RecordPacer p120;
	uint captured = 0;
	for (long i = 0; i < 8; i++)
	{
		long t = i * (three::RECORD_FRAME_NS / 2);
		if (p120.should_capture(t))
		{
			p120.mark_captured(t);
			test::eq(p120.repeats_for(t), 1u);
			captured++;
		}
	}
	test::eq(captured, 4u);

	three::RecordPacer hitch;
	hitch.mark_captured(0);
	test::eq(hitch.repeats_for(0), 1u);
	long after_50ms = 50_000_000;
	test::@check(hitch.should_capture(after_50ms), "frame after 50ms hitch should be captured");
	hitch.mark_captured(after_50ms);
	test::eq(hitch.repeats_for(after_50ms), 3u);

	long after_1s = 1_050_000_000;
	hitch.mark_captured(after_1s);
	test::eq(hitch.repeats_for(after_1s), three::RECORD_MAX_REPEAT);
}

fn void recorder_writes_valid_mp4_from_gpu_frames() @test
{
	const String OUT_PATH = "build/test-record.mp4";
	(void)file::delete(OUT_PATH);
	defer (void)file::delete(OUT_PATH);

	three::Renderer* renderer = device::borrow(320, 240);
	defer device::release();

	three::Recorder rec;
	if (catch rec.start(renderer, OUT_PATH)) return;
	defer rec.close(renderer);

	for (uint i = 0; i < 12; i++)
	{
		uint slot = renderer.frames.slot;
		vk::Fence fence = renderer.frames.fences[slot];
		fence.wait(renderer.gpu.handle)!!;
		rec.flush_slot(slot);
		fence.reset(renderer.gpu.handle)!!;
		renderer.gpu.begin_frame();

		vk::CommandBuffer cmd = renderer.frames.buffers[slot];
		vk::resetCommandBuffer(cmd, (vk::CommandBufferResetFlags)0)!!;
		vk::beginCommandBuffer(cmd, &&vk::commandBufferBeginInfo())!!;
		renderer.record_scene(cmd, may_skip: false)!!;
		bool recorded = rec.record_slot(cmd, renderer.target.color, renderer.target.extent, slot);
		vk::endCommandBuffer(cmd)!!;

		renderer.gpu.submit(cmd, fence, (vk::Semaphore)null, (vk::Semaphore)null)!!;
		if (recorded) rec.commit_slot(slot);
		renderer.frames.slot = (slot + 1) % three::MAX_FRAMES_IN_FLIGHT;
		thread::sleep_ms(17)!!;
	}

	rec.stop(renderer);
	test::@check(renderer.recorder == null, "stop must detach renderer.recorder");
	test::@check(file::is_file(OUT_PATH), "recorder should create output mp4");
	long size = file::get_size(OUT_PATH)!!;
	test::@check(size > 0, "output mp4 should be non-empty");
	test::@check(rec.frames_written >= 10, "expected at least 10 encoded frames, got %d", rec.frames_written);
}
