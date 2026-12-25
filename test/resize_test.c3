<*
 The window walked through a spread of sizes, minimised and restored, rendering
 the whole way — swapchain recreation under real presentation.

 Opt-in: THREE_TEST_WINDOW_RESIZE=1 c3c test --trust=full --test-filter three_tests::resize

 The environment switch keeps ordinary test runs headless. This exercises the
 window library and renderer together, including presentation on every resize
 rather than only after the requested size stops changing.

 **It was the one test that opens a real window.** Everything else in the
 suite runs headless, and the bugs this exists for — the blit's destination
 rect, a swapchain image destroyed while a presentation still refers to it —
 are only reachable through `Renderer.frame`, which needs a surface. Both
 headless frame paths wait on their own fence after submitting, so neither can
 ever see them. This was `--stress-resize` on the CLI until the CLI stopped
 carrying dev probes.

 The sizes are deliberately awkward — a near-square, a very wide one, a very
 tall one, one small enough to be mostly title bar — because both bugs hide at
 comfortable aspect ratios.

 The frames are vsynced, so the walk costs a few real seconds. That is the
 price of presentation actually happening, which is the thing under test.

 With the Khronos layer installed the walk runs validated and the sink's errors
 are asserted empty — the old probe's "run it validated; the pass condition is
 that nothing is printed", made checkable. The suite asks for the layer itself
 rather than inheriting the answer from a build flag, so this needs nothing of
 the command line. Without the layer the extent checks still run and the
 validation half says it was skipped, the way `gpu_test.c3` does.
*>
module three_tests::resize;

import three;
import vk;
import c3w;
import std::core::test;
import std::io;
import std::os::env;

const uint W = 640;
const uint H = 400;

fn void the_swapchain_survives_awkward_sizes_minimise_and_restore() @test
{
	String? enabled = env::get_var(mem, "THREE_TEST_WINDOW_RESIZE");
	if (catch enabled) return;
	defer enabled.free(mem);
	if (enabled != "1") return;
	c3w::Window? opened = c3w::new(
		params: { .x = 0, .y = 0, .width = (int)W, .height = (int)H },
		name: "three.c3 resize test"
	);
	if (catch opened)
	{
		// No window server — an SSH session, a CI runner. Nothing here can run
		// without one, and saying so loudly beats a green test that checked
		// nothing.
		io::printn("  (skipped: no window could be opened)");
		return;
	}
	c3w::Window window = opened;
	defer window.free();

	vk::Instance instance = three::create_instance(true, headless: false)!!;
	defer instance.free();

	vk::SurfaceKHR surface = (vk::SurfaceKHR)window.create_vk_surface(
		instance,
		(c3w::VkGetInstanceProcAddrFn)vk::getInstanceProcAddr
	)!!;
	defer surface.free(instance);

	three::Renderer* renderer = mem::new(three::Renderer);
	defer free(renderer);
	renderer.init(instance, surface, W, H, validate: true)!!;
	defer renderer.free();

	renderer.pass.init(&renderer.gpu, &renderer.target)!!;
	renderer.pass.load_triangle(&renderer.gpu)!!;

	// Captured rather than printed, so the walk's cleanliness is an assertion
	// and not a thing to eyeball in the runner's output. A no-op without the
	// layer, like every capture.
	renderer.gpu.begin_capture();

	int[2][*] sizes = {
		{ 900, 500 }, { 1600, 1000 }, { 320, 240 }, { 1440, 200 }, { 240, 900 }, { 1024, 768 },
	};

	// Checked, not assumed: a `set_size` that silently did nothing would leave
	// every frame below rendering at one extent, and "no validation errors"
	// would still hold. The test would pass by never testing anything.
	uint changes = 0;
	vk::Extent2D previous = renderer.viewer.extent;

	foreach (size : sizes)
	{
		window.set_size(size[0], size[1]);
		pump(renderer, &window, 20);

		vk::Extent2D now = renderer.viewer.extent;
		if (now.width != previous.width || now.height != previous.height) changes++;
		previous = now;
	}

	test::@check(changes > 0, "no requested size ever changed the surface — set_size did nothing");

	// A new size on every iteration must not starve presentation. In particular,
	// Wayland learns the requested extent before the swapchain is rebuilt.
	uint presented = 0;
	for (int i = 0; i < 12; i++)
	{
		window.set_size(700 + i * 12, 450 + i * 8);
		window.poll();
		three::want_surface(renderer, &window);
		if (renderer.frame()!!) presented++;
	}
	test::@check(presented >= 6, "live resizing starved presentation: only %d of 12 frames", presented);

	$if env::LINUX:
		check_wayland_corner_drag(renderer, &window);
	$endif

	// Minimised, the surface reports a zero extent and there is nothing to
	// build a swapchain for. The frame path has to notice and skip rather than
	// spin on an acquire that keeps failing.
	//
	// `set_minimized(false)` restores on macOS, X11 and Win32 but is a no-op on
	// Wayland, where xdg-shell has no un-minimise request — so on Wayland the
	// frames after this are the minimised case running twice, which is a
	// weaker check rather than a broken one.
	window.set_minimized(true);
	pump(renderer, &window, 30);
	window.set_minimized(false);
	pump(renderer, &window, 30);

	if (renderer.gpu.validation)
	{
		// Read before `end_capture`, which is the sink's own rule. Errors fail
		// the walk; warnings are advice and are surfaced without failing it,
		// because a driver's idea of advice changes between versions and this
		// test is about the swapchain, not the driver's mood.
		String errors = renderer.gpu.sink.errors.str_view();
		String warnings = renderer.gpu.sink.warnings.str_view();
		test::@check(errors.len == 0, "the walk produced validation errors: %s", errors);
		if (warnings.len > 0) io::printfn("  (validation warnings during the walk: %s)", warnings);
		renderer.gpu.end_capture();
	}
	else
	{
		io::printn("  (validation half skipped: no layer in this build or on this machine)");
	}
}

fn void pump(three::Renderer* renderer, c3w::Window* window, uint frames) @private
{
	for (uint i = 0; i < frames; i++)
	{
		window.poll();
		three::want_surface(renderer, window);
		renderer.frame()!!;
	}
}

module three_tests::resize @feat(LINUX);
import three, vk, c3w, c3w::wayland, std::core::test, std::io;

fn void check_wayland_corner_drag(three::Renderer* renderer, c3w::Window* window) @private
{
	if (window.backend() != c3w::BackendType.WAYLAND) return;
	wayland::WaylandWindow* backend = (wayland::WaylandWindow*)window.platform.backend.ptr;
	if (backend.viewport == null)
	{
		io::printn("  (corner preview skipped: compositor has no wp_viewporter)");
		return;
	}

	pump(renderer, window, 3);
	vk::SwapchainKHR original = renderer.viewer.handle;
	vk::Image target = renderer.target.color;
	uint[2] flags = { 4, 3 }; // activated, resizing
	wayland::WlArray states = { .size = 8, .data = &flags };
	// Feed the same toplevel events as a border drag, without automating
	// the desktop pointer. Rendering must reuse both GPU allocations.
	for (int i = 0; i < 12; i++)
	{
		wayland::on_toplevel_configure(backend, backend.top_level, 900 + i * 8, 600 + i * 4, &states);
		window.refresh_size();
		three::want_surface(renderer, window);
		renderer.frame()!!;
		test::@check(renderer.viewer.handle == original, "corner drag rebuilt the swapchain");
		test::@check(renderer.target.color == target, "corner drag rebuilt the render target");
	}
	// A release with "you choose" dimensions still uses the last drag size.
	wayland::on_toplevel_configure(backend, backend.top_level, 0, 0, null);
	window.refresh_size();
	three::want_surface(renderer, window);
	renderer.frame()!!;
	test::@check(renderer.viewer.extent.width == (uint)(988 * backend.buffer_scale),
		"release did not apply the final width");
	test::@check(renderer.viewer.extent.height == (uint)(644 * backend.buffer_scale),
		"release did not apply the final height");
	io::printn("  (Wayland corner drag: 12 updates, no swapchain or target replacements; final size applied)");
}
