<*
 Built-in live video recorder, gated behind `--record [path]` and toggled with F9.

 Captures the finished frame right next to the swapchain blit at native window
 resolution (rounded to even H.264 dimensions, blitting only if the source
 size differs), `vkCmdCopyImageToBuffer` copies it into a double-buffered
 host-cached staging buffer, and the frame loop reads slot N only after slot
 N's fence has already signalled. A worker thread pipes raw RGBA frames to
 `ffmpeg` so encoding never stalls rendering.
*>
module three;

import std::io;
import std::io::file;
import std::os::process;
import std::thread;
import std::time;
import std::core::mem::allocators;
import libc;
import vk;
import c3w;

const uint RECORD_FPS = 60;
const long RECORD_FRAME_NS = 1_000_000_000 / RECORD_FPS;
const usz RECORD_QUEUE_SLOTS = 3;
// Caps duplicate frames emitted after a long pause or debugger stop.
const uint RECORD_MAX_REPEAT = 12;

excuse RECORDER_START_FAILED;

<* One queued RGBA frame waiting to be written to `ffmpeg`. *>
struct RecordFrame
{
	char[] pixels; // allocated with &allocators::LIBC_ALLOCATOR
	uint repeat;
}

<* Fixed-rate capture and frame-duplication state for one recording take. *>
struct RecordPacer
{
	bool started;
	long start_ns;
	long next_capture_ns;
	ulong frames_emitted;
}

<*
 Whether this frame's input asked to start or stop recording — F9.

 Edge on F9 so holding it toggles once. Read before `JsRuntime.tick` folds
 synthetic keys in so a script cannot trigger recording.

 @param input : "Current frame's raw window input"
 @return "true on the frame F9 is pressed"
*>
fn bool wants_record(InputState input)
{
	return input.pressed.has(c3w::EventKey.F9);
}

<*
 Output frame size for `src`: keeps native resolution, rounded down to even
 dimensions for H.264 `nv12`/`yuv420p`.

 @param src : "Source image extent in pixels"
 @return "Even output extent, or {0, 0} when src is empty"
*>
fn vk::Extent2D record_extent_for(vk::Extent2D src)
{
	if (src.width == 0 || src.height == 0) return { 0, 0 };

	uint w = src.width & ~1u;
	uint h = src.height & ~1u;
	if (w < 2) w = 2;
	if (h < 2) h = 2;
	return { w, h };
}

fn bool ext_matches(String a, String b) @local
{
	if (a.len != b.len) return false;
	for (usz i = 0; i < a.len; i++)
	{
		char c = a[i];
		if (c >= 'A' && c <= 'Z') c += 32;
		if (c != b[i]) return false;
	}
	return true;
}

fn bool is_video_ext(String ext) @local
{
	return ext_matches(ext, ".mp4") || ext_matches(ext, ".mkv")
		|| ext_matches(ext, ".webm") || ext_matches(ext, ".mov");
}

fn void split_video_ext(String path, String* stem, String* ext) @local
{
	usz slash = 0;
	bool has_slash = false;
	for (usz i = 0; i < path.len; i++)
	{
		if (path[i] == '/' || path[i] == '\\')
		{
			slash = i;
			has_slash = true;
		}
	}
	usz start = has_slash ? slash + 1 : 0;
	usz dot = path.len;
	for (usz i = path.len; i > start; i--)
	{
		if (path[i - 1] == '.')
		{
			dot = i - 1;
			break;
		}
	}
	if (dot < path.len && is_video_ext(path[dot..]))
	{
		*stem = path[:dot];
		*ext = path[dot..];
		return;
	}
	*stem = path;
	*ext = ".mp4";
}

<*
 Resolves the output path for recording take `take` (1-based).

 Empty `requested` picks the first unused `recording-%03d.mp4` starting at `take`.
 A path containing `%[0-9]*d` formats via `frame_path`. Any other path uses its
 stem and video extension (default `.mp4`), appending `-%03d` from take 2 on.

 @param [&inout] allocator : "Allocator owning the returned path"
 @param requested : "Path or pattern passed to --record, or empty for default"
 @param take : "1-based take counter"
 @param [out] next_take : "Optional next take counter to store after this one"
 @require take >= 1 : "Take numbers start at 1"
 @return "Allocated output path"
*>
fn String resolve_record_path(alloc::Allocator allocator, String requested, uint take, uint* next_take = null)
{
	@pool()
	{
		if (requested.len == 0)
		{
			uint n = take;
			String candidate = string::tformat("recording-%03d.mp4", n);
			while (file::exists(candidate))
			{
				n++;
				candidate = string::tformat("recording-%03d.mp4", n);
			}
			if (next_take != null) *next_take = n + 1;
			return candidate.copy(allocator);
		}

		String formatted = frame_path(requested, take);
		if (formatted != requested)
		{
			if (next_take != null) *next_take = take + 1;
			return formatted.copy(allocator);
		}

		String stem;
		String ext;
		split_video_ext(requested, &stem, &ext);
		if (next_take != null) *next_take = take + 1;
		if (take == 1) return string::format(allocator, "%s%s", stem, ext);
		return string::format(allocator, "%s-%03d%s", stem, take, ext);
	};
}

<*
 Whether a frame arriving at `now_ns` should be captured for the target 60 fps stream.

 Quarter-period lead tolerance keeps 60 Hz vsync jitter 1:1 while skipping excess
 frames on 120/144 Hz monitors before the GPU blit and copy.

 @param now_ns : "Monotonic timestamp in nanoseconds"
 @return "true if this frame should be copied to staging"
*>
fn bool RecordPacer.should_capture(&self, long now_ns)
{
	if (!self.started) return true;
	return now_ns + RECORD_FRAME_NS / 4 >= self.next_capture_ns;
}

<*
 Advances the capture schedule after a frame capture is submitted to the GPU.

 @param now_ns : "Same timestamp passed to should_capture"
*>
fn void RecordPacer.mark_captured(&self, long now_ns)
{
	if (!self.started)
	{
		self.started = true;
		self.start_ns = now_ns;
		self.next_capture_ns = now_ns + RECORD_FRAME_NS;
		return;
	}
	long next = self.next_capture_ns + RECORD_FRAME_NS;
	self.next_capture_ns = next > now_ns ? next : now_ns + RECORD_FRAME_NS;
}

<*
 Number of video frames to emit for a capture timestamped `captured_ns`.

 Returns 0 when an earlier frame already filled that 60 fps slot, and caps
 repeats after long stalls while keeping the timeline anchored.

 @param captured_ns : "Timestamp recorded when the GPU capture was submitted"
 @return "Frame count to write (0..RECORD_MAX_REPEAT)"
*>
fn uint RecordPacer.repeats_for(&self, long captured_ns)
{
	ulong want = 1;
	if (captured_ns > self.start_ns)
	{
		want = (ulong)((captured_ns - self.start_ns + RECORD_FRAME_NS / 2) / RECORD_FRAME_NS) + 1;
	}
	if (want <= self.frames_emitted) return 0;

	ulong delta = want - self.frames_emitted;
	self.frames_emitted += delta;
	return delta > RECORD_MAX_REPEAT ? RECORD_MAX_REPEAT : (uint)delta;
}

<*
 Async GPU-to-ffmpeg recorder. Must not move while `active` is true because
 the writer thread holds a pointer to it.
*>
struct Recorder
{
	bool active;
	bool vaapi_checked;
	bool vaapi_ok;
	bool using_vaapi;
	uint next_take; // 0 resolves to 1

	String active_path; // owned by `mem`
	vk::Extent2D extent;
	sz frame_bytes;
	Clock clock;
	RecordPacer pacer;

	GpuImage blit_img;
	vk::Memory[MAX_FRAMES_IN_FLIGHT] staging;
	bool[MAX_FRAMES_IN_FLIGHT] slot_pending;
	long[MAX_FRAMES_IN_FLIGHT] slot_captured_ns;
	ulong[MAX_FRAMES_IN_FLIGHT] slot_seq;
	ulong next_seq;
	long pending_capture_ns;

	process::Process proc;
	bool proc_open;
	Mutex mu;
	ConditionVariable cv;
	bool sync_init;
	Thread writer;
	bool writer_running;
	bool stopping;
	bool write_failed;
	RecordFrame[RECORD_QUEUE_SLOTS] queue;
	usz queue_head;
	usz queue_tail;
	usz queue_count;
	ulong frames_written;
	ulong dropped_frames;
}

<* Whether a recording take is currently running. *>
fn bool Recorder.is_recording(&self) => self.active;

<* Ignore SIGPIPE so a prematurely exited ffmpeg cannot terminate the process. *>
fn void ignore_record_sigpipe() @local
{
$if !env::WIN32:
	libc::signal(libc::SIGPIPE, (libc::SignalFunction)(uptr)1);
$endif
}

fn bool write_all(CFile stream, char[] bytes) @local
{
	usz offset = 0;
	while (offset < bytes.len)
	{
		usz wrote = libc::fwrite(bytes.ptr + offset, 1, bytes.len - offset, stream);
		if (wrote == 0) return false;
		offset += wrote;
	}
	return true;
}

fn int record_writer_loop(void* arg) @local
{
	Recorder* self = (Recorder*)arg;
	@pool_init(mem, 4096)
	{
		while (true)
		{
			usz idx;
			uint repeat;
			bool skip_write;

			self.mu.lock();
			while (self.queue_count == 0 && !self.stopping)
			{
				self.cv.wait(&self.mu);
			}
			if (self.queue_count == 0 && self.stopping)
			{
				self.mu.unlock();
				break;
			}
			idx = self.queue_head;
			repeat = self.queue[idx].repeat;
			skip_write = self.write_failed || self.proc.stdin_file == null;
			self.mu.unlock();

			bool ok = !skip_write;
			if (ok)
			{
				char[] pixels = self.queue[idx].pixels;
				for (uint r = 0; r < repeat; r++)
				{
					if (!write_all(self.proc.stdin_file, pixels))
					{
						ok = false;
						break;
					}
				}
			}

			self.mu.lock();
			if (!ok && !skip_write) self.write_failed = true;
			self.queue_head = (self.queue_head + 1) % RECORD_QUEUE_SLOTS;
			self.queue_count--;
			if (ok) self.frames_written += repeat;
			self.mu.unlock();
		}
	};
	return 0;
}

fn void Recorder.probe_vaapi(&self)
{
	if (self.vaapi_checked) return;
	self.vaapi_checked = true;
	self.vaapi_ok = false;
$if env::LINUX:
	String[*] cmd = {
		"ffmpeg", "-loglevel", "quiet",
		"-f", "rawvideo", "-pix_fmt", "rgba", "-s", "64x64", "-r", "60",
		"-i", "/dev/zero", "-frames:v", "1",
		"-vaapi_device", "/dev/dri/renderD128",
		"-vf", "scale=out_color_matrix=bt709,format=nv12,hwupload",
		"-c:v", "h264_vaapi", "-f", "null", "-",
	};
	CInt? code = process::run(&cmd, options: INHERIT_ENV,
		in: process::CAPTURE, out: process::CAPTURE, err: process::CAPTURE);
	if (try code && code == 0) self.vaapi_ok = true;
$endif
}

fn void Recorder.cleanup(&self, Gpu* gpu)
{
	if (self.writer_running)
	{
		if (self.sync_init)
		{
			self.mu.lock();
			self.stopping = true;
			self.cv.broadcast();
			self.mu.unlock();
		}
		(void)self.writer.join();
		self.writer_running = false;
	}
	if (self.proc_open)
	{
		(void)self.proc.join();
		self.proc.destroy();
		self.proc_open = false;
	}
	if (self.sync_init)
	{
		self.cv.destroy();
		self.mu.destroy();
		self.sync_init = false;
	}
	foreach (&slot : self.queue)
	{
		if (slot.pixels.ptr != null)
		{
			alloc::free(&allocators::LIBC_ALLOCATOR, slot.pixels.ptr);
			slot.pixels = { };
		}
		slot.repeat = 0;
	}
	if (gpu != null && gpu.handle != null)
	{
		self.blit_img.destroy(gpu);
		foreach (&buf : self.staging)
		{
			if (buf.buffer != null)
			{
				buf.free();
				*buf = { };
			}
		}
	}
	if (self.active_path.len > 0)
	{
		self.active_path.free(mem);
		self.active_path = "";
	}
	self.active = false;
	self.extent = { };
	self.frame_bytes = 0;
	self.pacer = { };
	self.slot_pending = { };
	self.slot_captured_ns = { };
	self.slot_seq = { };
	self.next_seq = 0;
	self.pending_capture_ns = 0;
	self.queue_head = 0;
	self.queue_tail = 0;
	self.queue_count = 0;
	self.stopping = false;
	self.write_failed = false;
}

<*
 Start recording frames from `renderer` into `requested_path` (or auto-numbered
 `recording-%03d.mp4` when empty).

 @param [&inout] renderer : "Renderer whose finished frames will be captured"
 @param requested_path : "Path or `%03d` pattern from --record, or empty"
 @return? RECORDER_START_FAILED
*>
fn void? Recorder.start(&self, Renderer* renderer, String requested_path)
{
	if (self.active) return;

	vk::Extent2D src = renderer.windowed && renderer.viewer.extent.width > 0 && renderer.viewer.extent.height > 0
		? renderer.viewer.extent
		: renderer.target.extent;
	vk::Extent2D extent = record_extent_for(src);
	if (extent.width == 0 || extent.height == 0) return RECORDER_START_FAILED~;

	ignore_record_sigpipe();
	self.probe_vaapi();

	uint take = self.next_take == 0 ? 1 : self.next_take;
	uint next = take;
	self.active_path = resolve_record_path(mem, requested_path, take, &next);
	self.next_take = next;
	self.extent = extent;
	self.frame_bytes = (sz)extent.width * (sz)extent.height * 4;
	self.pacer = { };
	self.slot_pending = { };
	self.slot_captured_ns = { };
	self.slot_seq = { };
	self.next_seq = 0;
	self.pending_capture_ns = 0;
	self.queue_head = 0;
	self.queue_tail = 0;
	self.queue_count = 0;
	self.stopping = false;
	self.write_failed = false;
	self.frames_written = 0;
	self.dropped_frames = 0;
	self.using_vaapi = self.vaapi_ok;
	self.clock = clock::now();

	defer catch self.cleanup(&renderer.gpu);

	self.blit_img = renderer.gpu.create_image_2d(TARGET_COLOR_FORMAT, extent,
		IMAGE_USAGE_TRANSFER_DST_BIT | IMAGE_USAGE_TRANSFER_SRC_BIT)!;
	for (usz i = 0; i < MAX_FRAMES_IN_FLIGHT; i++)
	{
		self.staging[i] = renderer.gpu.create_readback(self.frame_bytes)!;
	}
	foreach (&slot : self.queue)
	{
		slot.pixels = alloc::alloc_array(&allocators::LIBC_ALLOCATOR, char, self.frame_bytes)[:self.frame_bytes];
		slot.repeat = 0;
	}

	self.mu.init()!;
	if (catch err = self.cv.init())
	{
		self.mu.destroy();
		return err~;
	}
	self.sync_init = true;

	@pool()
	{
		String size_str = string::tformat("%dx%d", extent.width, extent.height);
		String fps_str = string::tformat("%d", RECORD_FPS);
		if (self.vaapi_ok)
		{
			String[*] argv = {
				"ffmpeg", "-y", "-loglevel", "error",
				"-f", "rawvideo", "-pix_fmt", "rgba", "-s", size_str, "-r", fps_str, "-i", "-",
				"-vaapi_device", "/dev/dri/renderD128",
				"-vf", "scale=out_color_matrix=bt709,format=nv12,hwupload",
				"-c:v", "h264_vaapi", "-qp", "16",
				"-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709",
				"-movflags", "+faststart", self.active_path,
			};
			self.proc = process::spawn(&argv, options: INHERIT_ENV | NO_WINDOW,
				in: process::CAPTURE, out: process::INHERIT, err: process::INHERIT)!;
		}
		else
		{
			String[*] argv = {
				"ffmpeg", "-y", "-loglevel", "error",
				"-f", "rawvideo", "-pix_fmt", "rgba", "-s", size_str, "-r", fps_str, "-i", "-",
				"-vf", "scale=out_color_matrix=bt709,format=yuv420p",
				"-c:v", "libx264", "-preset", "veryfast", "-crf", "18",
				"-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709",
				"-movflags", "+faststart", self.active_path,
			};
			self.proc = process::spawn(&argv, options: INHERIT_ENV | NO_WINDOW,
				in: process::CAPTURE, out: process::INHERIT, err: process::INHERIT)!;
		}
	};
	self.proc_open = true;

	self.writer.create(&record_writer_loop, self)!;
	self.writer_running = true;

	self.active = true;
	renderer.recorder = self;
	io::printfn("three: recording -> %s (%dx%d @ %d fps, %s)",
		self.active_path, extent.width, extent.height, RECORD_FPS,
		self.using_vaapi ? "h264_vaapi" : "libx264");
}

<*
 Copy a completed staging slot into the writer queue after its fence has signalled.

 Never stalls the render loop: if the queue is full or `ffmpeg` has stopped
 accepting input, the frame is counted as dropped.

 @param slot : "Frame slot index in 0..MAX_FRAMES_IN_FLIGHT"
 @require slot < MAX_FRAMES_IN_FLIGHT : "Frame slot out of bounds"
*>
fn void Recorder.flush_slot(&self, uint slot)
{
	if (!self.active || !self.slot_pending[slot]) return;
	self.slot_pending[slot] = false;

	uint repeat = self.pacer.repeats_for(self.slot_captured_ns[slot]);
	if (repeat == 0) return;

	self.mu.lock();
	if (self.queue_count >= RECORD_QUEUE_SLOTS || self.write_failed)
	{
		self.dropped_frames += repeat;
		self.mu.unlock();
		return;
	}
	usz dst_idx = self.queue_tail;
	self.mu.unlock();

	mem::copy(self.queue[dst_idx].pixels.ptr, self.staging[slot].data(), self.frame_bytes);
	self.queue[dst_idx].repeat = repeat;

	self.mu.lock();
	self.queue_tail = (self.queue_tail + 1) % RECORD_QUEUE_SLOTS;
	self.queue_count++;
	self.cv.signal();
	self.mu.unlock();
}

<*
 Record the GPU scale-blit and staging copy for `slot`, leaving `src` in
 `TRANSFER_SRC_OPTIMAL`.

 @param cmd : "Command buffer currently being recorded for `slot`"
 @param src : "Finished frame image in TRANSFER_SRC_OPTIMAL"
 @param src_extent : "Pixel dimensions of `src`"
 @param slot : "Frame slot index in 0..MAX_FRAMES_IN_FLIGHT"
 @require slot < MAX_FRAMES_IN_FLIGHT : "Frame slot out of bounds"
 @return "true when a copy was recorded and `commit_slot` must follow submit"
*>
fn bool Recorder.record_slot(&self, vk::CommandBuffer cmd, vk::Image src, vk::Extent2D src_extent, uint slot)
{
	if (!self.active || src == null || src_extent.width == 0 || src_extent.height == 0) return false;

	long now_ns = (long)self.clock.to_now();
	if (!self.pacer.should_capture(now_ns)) return false;
	self.pending_capture_ns = now_ns;

	vk::Image copy_src = src;
	if (src_extent.width != self.extent.width || src_extent.height != self.extent.height)
	{
		record_blit(cmd, src, src_extent, self.blit_img.image, self.extent, {
			...IMAGE_BARRIER,
			.image = self.blit_img.image,
			.srcStageMask = PIPELINE_STAGE_2_ALL_TRANSFER_BIT,
			.srcAccessMask = ACCESS_2_TRANSFER_WRITE_BIT,
			.dstStageMask = PIPELINE_STAGE_2_ALL_TRANSFER_BIT,
			.dstAccessMask = ACCESS_2_TRANSFER_READ_BIT,
			.oldLayout = IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
			.newLayout = IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
		});
		copy_src = self.blit_img.image;
	}

	vk::BufferImageCopy region = {
		.bufferOffset = 0,
		.bufferRowLength = 0,
		.bufferImageHeight = 0,
		.imageSubresource = {
			.aspectMask = IMAGE_ASPECT_COLOR_BIT,
			.mipLevel = 0,
			.baseArrayLayer = 0,
			.layerCount = 1,
		},
		.imageOffset = { 0, 0, 0 },
		.imageExtent = { self.extent.width, self.extent.height, 1 },
	};
	vk::cmdCopyImageToBuffer(cmd, copy_src, IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
		self.staging[slot].buffer, 1, &region);

	vk::MemoryBarrier2 host_read = {
		.sType = STRUCTURE_TYPE_MEMORY_BARRIER_2,
		.srcStageMask = PIPELINE_STAGE_2_COPY_BIT,
		.srcAccessMask = ACCESS_2_TRANSFER_WRITE_BIT,
		.dstStageMask = PIPELINE_STAGE_2_HOST_BIT,
		.dstAccessMask = ACCESS_2_HOST_READ_BIT,
	};
	vk::cmdPipelineBarrier2(cmd, &&vk::dependencyInfo().setMemoryBarriers({ host_read }));
	return true;
}

<*
 Mark `slot` as submitted to the GPU after `gpu.submit` succeeded.

 @param slot : "Frame slot index in 0..MAX_FRAMES_IN_FLIGHT"
 @require slot < MAX_FRAMES_IN_FLIGHT : "Frame slot out of bounds"
*>
fn void Recorder.commit_slot(&self, uint slot)
{
	self.pacer.mark_captured(self.pending_capture_ns);
	self.slot_pending[slot] = true;
	self.slot_captured_ns[slot] = self.pending_capture_ns;
	self.slot_seq[slot] = ++self.next_seq;
}

<*
 Stop the active take, drain in-flight GPU slots in submission order, finalize
 the MP4, and release GPU and worker resources.

 @param [&inout] renderer : "Renderer this recorder may be attached to"
*>
fn void Recorder.stop(&self, Renderer* renderer)
{
	if (!self.active) return;
	if (renderer.recorder == self) renderer.recorder = null;
	if (renderer.gpu.handle != null) renderer.gpu.handle.waitIdle();

	// Drain pending slots in ascending submission order so the final frames stay sorted.
	for (uint step = 0; step < MAX_FRAMES_IN_FLIGHT; step++)
	{
		uint oldest = MAX_FRAMES_IN_FLIGHT;
		ulong min_seq = ulong::max;
		for (uint i = 0; i < MAX_FRAMES_IN_FLIGHT; i++)
		{
			if (self.slot_pending[i] && self.slot_seq[i] < min_seq)
			{
				min_seq = self.slot_seq[i];
				oldest = i;
			}
		}
		if (oldest == MAX_FRAMES_IN_FLIGHT) break;
		self.flush_slot(oldest);
	}

	self.active = false;
	if (self.sync_init)
	{
		self.mu.lock();
		self.stopping = true;
		self.cv.broadcast();
		self.mu.unlock();
	}
	if (self.writer_running)
	{
		(void)self.writer.join();
		self.writer_running = false;
	}

	CInt? exit_code = 0;
	if (self.proc_open)
	{
		exit_code = self.proc.join();
		self.proc.destroy();
		self.proc_open = false;
	}

	double secs = (double)self.frames_written / (double)RECORD_FPS;
	if (@ok(exit_code) && (exit_code ?? 1) == 0 && !self.write_failed)
	{
		if (self.dropped_frames > 0)
		{
			io::printfn("three: saved %s (%d frames, %.1fs, %d dropped)",
				self.active_path, self.frames_written, secs, self.dropped_frames);
		}
		else
		{
			io::printfn("three: saved %s (%d frames, %.1fs)", self.active_path, self.frames_written, secs);
		}
	}
	else if (catch err = exit_code)
	{
		io::printfn("three: recording stopped with ffmpeg error (%s)", err);
	}
	else
	{
		io::printfn("three: recording stopped with ffmpeg error (exit %d%s)",
			exit_code, self.write_failed ? ", pipe closed" : "");
	}

	self.cleanup(&renderer.gpu);
}

<* Stop and release any active recording; safe to call unconditionally via defer. *>
fn void Recorder.close(&self, Renderer* renderer)
{
	if (self.active) self.stop(renderer);
}

<*
 Start recording if idle, or stop and finalize the current take if active.
 Errors starting `ffmpeg` are logged without stopping the window loop.

 @param [&inout] renderer : "Renderer to record from"
 @param requested_path : "Path or pattern passed to --record, or empty"
*>
fn void Recorder.toggle(&self, Renderer* renderer, String requested_path)
{
	if (self.active)
	{
		self.stop(renderer);
		return;
	}
	if (catch err = self.start(renderer, requested_path))
	{
		io::printfn("three: could not start recording (%s — is ffmpeg on PATH?)", err);
	}
}
