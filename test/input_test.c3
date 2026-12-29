<*
 The keyboard: the table, the edges, and what a handler is allowed to do.

	`c3c test --trust=full --test-noleak --test-filter three_tests::input`

 **No window.** `InputTracker.step` takes what is held and answers with what
 changed, so every check below says what the keyboard did rather than what the
 machine happened to be doing — which is the same seam `controls_test.c3` uses
 and it is here for the same reason.

 The first half is the table and the difference; the second is what a script can
 see of them. They are worth separating: a wrong edge and a wrong binding fail
 identically from JavaScript, and only one of them is a bug in the diff.
*>
module three_tests::input;

import three;
import three_tests::device;
import c3w;
import vk;
import image;
import std::core::test;
import std::time;

macro @with_js(; @body(three::JsRuntime* run, three::MeshPass* pass))
{
	three::MeshPass pass;
	pass.assets.init();
	pass.init_scenes();
	pass.camera = three::default_camera();
	defer pass.free_scenes();
	defer pass.assets.free(null);

	three::JsRuntime runtime;
	runtime.open(&pass)!!;
	defer runtime.close();

	@body(&runtime, &pass);
}

<*
 A runtime with a headless device, for the one check that needs a raycast to
 answer with something.

 `js_test.c3` has the same macro for the same reason: headless here means no
 window, not no GPU, and the whole point of the check below is that a pixel in
 the window becomes a pixel in the *image* and then an object.
*>
macro @with_gpu_js(; @body(three::JsRuntime* run, three::Renderer* renderer))
{
	three::Renderer* renderer = device::borrow(200, 150);
	defer device::release();

	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();

	@body(&runtime, renderer);
}

macro @ok(three::JsRuntime* run, String source)
{
	three::RunResult result = run.run(source);
	defer result.free();
	test::@check(result.ok, "the setup script succeeded: %s", result.error);
}

macro String @answer(three::JsRuntime* run, String source)
{
	three::RunResult result = run.run(source);
	defer result.free();
	test::@check(result.ok, "the reading script succeeded: %s", result.error);
	return result.value.copy(mem);
}

// One frame of keyboard: these names held, this text typed. The latch only —
// what the window's event queue adds is `sub_frame` below.
fn three::InputState frame(three::InputTracker* tracker, String[] held, String text = "")
{
	return tracker.step({ .down = named(held) }, text);
}

fn three::KeyBits named(String[] names)
{
	three::KeyBits bits;
	foreach (String name : names)
	{
		test::@check(bits.add(name), "the fixture names a real key: '%s'", name);
	}
	return bits;
}

// A frame in which these keys were pressed and let go again before anything
// looked: nothing is held at the end of it, and the queue is the only witness.
fn three::InputState sub_frame(three::InputTracker* tracker, String[] tapped)
{
	three::KeyBits fired = named(tapped);
	return tracker.step({ .fired_down = fired, .fired_up = fired });
}

// ============================================================================
// The table
// ============================================================================

<*
 Every name resolves, and to the key it says.

 A table this long is written by hand once and read by everything afterwards. A
 row whose name is misspelled is a key that cannot be bound, and nothing else in
 the suite would ever mention it.
*>
fn void every_name_in_the_table_resolves() @test
{
	foreach (three::KeyName row : three::KEY_NAMES)
	{
		three::KeyName? found = three::find_key(row.name);
		if (catch err = found)
		{
			test::@check(false, "'%s' is in the table and cannot be found", row.name);
			continue;
		}
		test::@check(found.key == row.key, "'%s' resolves to its own key", row.name);
	}
}

<*
 No name appears twice.

 A duplicate is invisible: `find_key` takes the first, the second is dead, and
 the only symptom is a key that binds to something else. One was introduced by a
 careless reflow of this very table while it was being written, which is why
 there is a check rather than a careful reading.
*>
fn void no_two_names_are_the_same() @test
{
	usz count = three::KEY_NAMES.len;
	for (usz i = 0; i < count; i++)
	{
		for (usz j = i + 1; j < count; j++)
		{
			test::@check(
				three::KEY_NAMES[i].name != three::KEY_NAMES[j].name,
				"'%s' appears twice, at %d and %d",
				three::KEY_NAMES[i].name, i, j
			);
		}
	}
}

fn void names_are_case_insensitive() @test
{
	three::KeyName? upper = three::find_key("W");
	three::KeyName? mixed = three::find_key("Space");
	if (catch err = upper) { test::@check(false, "'W' is 'w'"); return; }
	if (catch err = mixed) { test::@check(false, "'Space' is 'space'"); return; }
	test::@check(upper.key == c3w::EventKey.W, "'W' is the w key");
	test::@check(mixed.key == c3w::EventKey.SPACE, "'Space' is the space bar");
}

<*
 A name nobody has is a fault, not a key that is never down.

 The whole argument for throwing is here: the two are indistinguishable from
 JavaScript, and one of them is a typo the script will never find.
*>
fn void an_unknown_name_is_a_fault() @test
{
	three::KeyName? missing = three::find_key("banana");
	if (try row = missing) test::@check(false, "there is no banana key, but one was found");

	// A name that starts with a real one is not that key. Names are compared
	// whole; matching a prefix would make `three.onKeyDown('spacebar', ...)`
	// bind the space bar, which is right by luck and wrong in general.
	three::KeyName? longer = three::find_key("spacex");
	if (try row = longer) test::@check(false, "'spacex' is not the space bar");

	test::@check(true, "neither name is a key");
}

<*
 The mouse is deliberately not in this table.

 `c3w` carries the buttons in the same latch and naming them would be two rows.
 They are absent because AppKit swallows the mouse-up that ends a title-bar drag
 — `controls.c3` documents it — so a script polling one would be told the button
 is held for the rest of the session. `Controls` has a release gate for that and
 a script would have nothing.
*>
fn void the_table_has_no_mouse_buttons() @test
{
	foreach (three::KeyName row : three::KEY_NAMES)
	{
		bool mouse = row.key == c3w::EventKey.LEFT_MOUSE
			|| row.key == c3w::EventKey.RIGHT_MOUSE
			|| row.key == c3w::EventKey.MIDDLE_MOUSE;
		test::@check(!mouse, "'%s' is a mouse button and should not be nameable", row.name);
	}
}

// ============================================================================
// The difference between two frames
// ============================================================================

<*
 Holding a key is not pressing it again.

 This is the entire reason there are two questions rather than one. A jump bound
 to the level state fires every frame the space bar is down, which is sixty
 jumps a second and reads as the game being broken rather than as the binding
 being wrong.
*>
fn void a_held_key_is_pressed_once() @test
{
	three::InputTracker tracker;

	three::InputState first = frame(&tracker, { "space" });
	three::KeyName space = three::find_key("space")!!;

	test::@check(first.is_down(space), "it is down on the first frame");
	test::@check(first.went_down(space), "and that frame is the edge");

	three::InputState second = frame(&tracker, { "space" });
	test::@check(second.is_down(space), "it is still down");
	test::@check(!second.went_down(space), "and the edge does not repeat");
}

fn void letting_go_is_an_edge_too() @test
{
	three::InputTracker tracker;
	three::KeyName w = three::find_key("w")!!;

	frame(&tracker, { "w" });
	three::InputState let_go = frame(&tracker, {});

	test::@check(!let_go.is_down(w), "it is no longer held");
	test::@check(let_go.went_up(w), "and the release is the edge");
	test::@check(!let_go.went_down(w), "which is not the press");

	three::InputState after = frame(&tracker, {});
	test::@check(!after.went_up(w), "and it does not repeat either");
}

<*
 `'shift'` means either shift, and the sided names mean one.

 The browser reports both as `Shift` and an agent will write that; a script that
 genuinely cares which hand is on the key can say so.
*>
fn void shift_means_either_shift() @test
{
	three::InputTracker tracker;
	three::InputState state = frame(&tracker, { "shiftright" });

	test::@check(state.is_down(three::find_key("shift")!!), "either shift is down");
	test::@check(state.is_down(three::find_key("shiftright")!!), "the right one specifically");
	test::@check(!state.is_down(three::find_key("shiftleft")!!), "and not the left one");
}

fn void keys_are_independent() @test
{
	three::InputTracker tracker;
	three::InputState state = frame(&tracker, { "w", "a" });

	test::@check(state.is_down(three::find_key("w")!!), "w is down");
	test::@check(state.is_down(three::find_key("a")!!), "a is down");
	test::@check(!state.is_down(three::find_key("s")!!), "s is not");
	test::@check(!state.is_down(three::find_key("d")!!), "nor is d");
}

// ============================================================================
// What a script can see
// ============================================================================

fn void a_script_can_ask_what_is_held() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::InputTracker tracker;
		run.tick(0, frame(&tracker, { "w" }));

		String answer = @answer(run, `return [three.input.isDown('w'), three.input.isDown('s')];`);
		defer answer.free(mem);
		test::@check(answer == "[true,false]", "w is held and s is not, got '%s'", answer);
	};
}

<*
 An edge lasts exactly one frame from JavaScript too.

 Asserted through the binding as well as through the tracker, because the two
 could disagree: the runtime keeps its own copy of the frame's input, and a copy
 taken at the wrong moment would report the previous frame's edges forever.
*>
fn void an_edge_lasts_exactly_one_frame_from_a_script() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::InputTracker tracker;

		run.tick(0, frame(&tracker, { "space" }));
		String first = @answer(run, `return three.input.pressed('space');`);
		defer first.free(mem);
		test::@check(first == "true", "the press is visible, got '%s'", first);

		run.tick(16, frame(&tracker, { "space" }));
		String second = @answer(run, `return [three.input.pressed('space'), three.input.isDown('space')];`);
		defer second.free(mem);
		test::@check(second == "[false,true]", "held, not pressed again, got '%s'", second);
	};
}

fn void the_typed_text_reaches_the_script() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::InputTracker tracker;
		run.tick(0, frame(&tracker, { "h" }, "hé"));

		String typed = @answer(run, "return three.input.text;");
		defer typed.free(mem);
		test::@check(typed == `"hé"`, "the text came through as typed, got %s", typed);

		run.tick(16, frame(&tracker, {}));
		String empty = @answer(run, "return three.input.text;");
		defer empty.free(mem);
		test::@check(empty == `""`, "and a frame with no typing is empty, got %s", empty);
	};
}

<*
 The text is copied, not borrowed.

 `Window.text` hands back a view into a buffer the window clears on its very
 next `poll` — so a borrowed string would answer with whatever has been typed
 since, and the same question would have a different answer depending on when it
 was asked. The buffer below is rewritten between the tick and the read for
 exactly that reason: it is what the window does.
*>
fn void the_typed_text_is_copied_and_not_borrowed() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::InputTracker tracker;

		DString window_buffer;
		window_buffer.init(mem, 32);
		defer window_buffer.free();
		window_buffer.append_string("hello");

		run.tick(0, frame(&tracker, {}, window_buffer.str_view()));

		// The window moves on to the next frame.
		window_buffer.clear();
		window_buffer.append_string("later");

		String seen = @answer(run, "return three.input.text;");
		defer seen.free(mem);
		test::@check(seen == `"hello"`, "the frame's own text, got %s", seen);
	};
}

fn void asking_about_a_key_that_does_not_exist_throws() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::RunResult result = run.run("return three.input.isDown('banana');");
		defer result.free();

		test::@check(!result.ok, "it did not quietly answer false");
		test::@check(result.error.contains("no key called"), "and says so: '%s'", result.error);
		test::@check(result.error.contains("three.input.keys()"), "and where to look");
	};
}

// ============================================================================
// Handlers
// ============================================================================

fn void a_key_handler_fires_on_the_edge() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, "globalThis.n = 0; three.onKeyDown('space', () => { globalThis.n++; });");

		three::InputTracker tracker;
		run.tick(0, frame(&tracker, { "space" }));
		run.tick(16, frame(&tracker, { "space" }));
		run.tick(32, frame(&tracker, {}));
		run.tick(48, frame(&tracker, { "space" }));

		String n = @answer(run, "return globalThis.n;");
		defer n.free(mem);
		test::@check(n == "2", "two presses, two calls, got '%s'", n);
	};
}

fn void a_handler_is_told_which_key_it_was() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, `
			globalThis.seen = [];
			const push = (key) => { globalThis.seen.push(key); };
			three.onKeyDown('w', push);
			three.onKeyDown('a', push);
		`);

		three::InputTracker tracker;
		run.tick(0, frame(&tracker, { "a", "w" }));

		String seen = @answer(run, "return globalThis.seen.sort();");
		defer seen.free(mem);
		test::@check(seen == `["a","w"]`, "one function, both keys, got '%s'", seen);
	};
}

fn void onkeyup_fires_on_the_other_edge() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, `
			globalThis.log = [];
			three.onKeyDown('e', () => { globalThis.log.push('down'); });
			three.onKeyUp('e', () => { globalThis.log.push('up'); });
		`);

		three::InputTracker tracker;

		// Read after each frame rather than once at the end. Reading only at the
		// end asserts the *order* of the two, which an implementation that fires
		// both handlers on the press satisfies exactly — an injection that did
		// that walked straight through this check until it was split in two.
		run.tick(0, frame(&tracker, { "e" }));
		String pressed = @answer(run, "return globalThis.log;");
		defer pressed.free(mem);
		test::@check(pressed == `["down"]`, "the press edge alone, got '%s'", pressed);

		run.tick(16, frame(&tracker, {}));
		String released = @answer(run, "return globalThis.log;");
		defer released.free(mem);
		test::@check(released == `["down","up"]`, "and the release adds the other, got '%s'", released);
	};
}

fn void binding_again_replaces_and_null_unbinds() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, `
			globalThis.a = 0;
			globalThis.b = 0;
			three.onKeyDown('q', () => { globalThis.a++; });
			three.onKeyDown('q', () => { globalThis.b++; });
		`);

		three::InputTracker tracker;
		run.tick(0, frame(&tracker, { "q" }));

		String counts = @answer(run, "return [globalThis.a, globalThis.b];");
		defer counts.free(mem);
		test::@check(counts == "[0,1]", "only the second is bound, got '%s'", counts);

		@ok(run, "three.onKeyDown('q', null);");
		run.tick(16, frame(&tracker, {}));
		run.tick(32, frame(&tracker, { "q" }));

		String after = @answer(run, "return globalThis.b;");
		defer after.free(mem);
		test::@check(after == "1", "and null unbinds it, got '%s'", after);
	};
}

<*
 A handler runs with no animation callback at all.

 Binding a key is a complete thing to want. If it needed `setAnimationLoop` to
 be running as well, the dependency would be invisible — the binding would
 simply never fire — and it is exactly the sort of thing a script would work
 around by registering an empty callback.
*>
fn void a_handler_runs_with_no_animation_callback() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, "globalThis.n = 0; three.onKeyDown('r', () => { globalThis.n++; });");

		three::InputTracker tracker;
		test::@check(run.tick(0, frame(&tracker, { "r" })), "the tick did something");

		String n = @answer(run, "return globalThis.n;");
		defer n.free(mem);
		test::@check(n == "1", "the handler ran, got '%s'", n);
	};
}

<*
 Keys are dispatched before the animation callback.

 A handler that moves something and a callback that draws the consequence in the
 same frame is what a person expects. The other order shows every keypress one
 frame late, which is not a bug anybody reports — it is a control scheme that
 feels slightly wrong.
*>
fn void handlers_run_before_the_animation_callback() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, `
			globalThis.order = [];
			three.onKeyDown('t', () => { globalThis.order.push('key'); });
			three.setAnimationLoop(() => { globalThis.order.push('frame'); });
		`);

		three::InputTracker tracker;
		run.tick(0, frame(&tracker, { "t" }));

		String order = @answer(run, "return globalThis.order;");
		defer order.free(mem);
		test::@check(order == `["key","frame"]`, "keys first, got '%s'", order);
	};
}

fn void an_unknown_key_throws_at_registration() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::RunResult result = run.run("three.onKeyDown('banana', () => {});");
		defer result.free();

		test::@check(!result.ok, "the registration failed");
		test::@check(result.error.contains("no key called"), "and says so: '%s'", result.error);
	};
}

fn void an_async_handler_is_refused_at_registration() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::RunResult result = run.run("three.onKeyDown('space', async () => {});");
		defer result.free();

		test::@check(!result.ok, "the registration failed");
		test::@check(result.error.contains("synchronous"), "and says what is wrong: '%s'", result.error);
	};
}

fn void a_throwing_handler_is_stopped_and_names_its_key() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, `
			globalThis.n = 0;
			three.onKeyDown('y', () => { globalThis.n++; throw new Error('the wheels came off'); });
		`);

		three::InputTracker tracker;
		run.tick(0, frame(&tracker, { "y" }));
		run.tick(16, frame(&tracker, {}));
		run.tick(32, frame(&tracker, { "y" }));

		three::RunResult result = run.run("return globalThis.n;");
		defer result.free();

		test::@check(result.value == "1", "it ran once and was stopped, got '%s'", result.value);
		test::@check(result.ok, "the run that reports it is not itself a failure");
		test::@check(
			result.frame_error.contains("'y' key handler") && result.frame_error.contains("the wheels came off"),
			"and the reason names the key and the throw: '%s'",
			result.frame_error
		);
	};
}

fn void a_handler_that_returns_a_promise_is_stopped() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, "three.onKeyDown('u', () => Promise.resolve(1));");

		three::InputTracker tracker;
		run.tick(0, frame(&tracker, { "u" }));

		three::RunResult result = run.run("return 1;");
		defer result.free();
		test::@check(
			result.frame_error.contains("promise"),
			"and says what it did: '%s'",
			result.frame_error
		);
	};
}

<*
 One wedged handler does not take the animation callback with it.

 They share the frame's budget, so once it is spent every later call in that
 frame would be interrupted on its first instruction — and stopped for good, for
 a failure that belongs to somebody else. The rest of the frame is skipped
 instead, and the next one is clean because the handler that spent it is gone.
*>
fn void a_wedged_handler_does_not_stop_the_animation_callback() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, `
			globalThis.frames = 0;
			three.onKeyDown('i', () => { while (true) {} });
			three.setAnimationLoop(() => { globalThis.frames++; });
		`);

		three::InputTracker tracker;
		run.tick(0, frame(&tracker, { "i" }));
		run.tick(16, frame(&tracker, {}));
		run.tick(32, frame(&tracker, {}));

		three::RunResult result = run.run("return globalThis.frames;");
		defer result.free();

		test::@check(result.frame_running, "the animation callback survived");
		test::@check(result.value == "2", "and ran on every frame after the wedge, got '%s'", result.value);
		test::@check(
			result.frame_error.contains("100 ms"),
			"while the handler was stopped by the frame budget: '%s'",
			result.frame_error
		);
	};
}

<*
 Two things failing in one frame produce two reasons.

 A frame now has more than one thing that can fail in it, and the first failure
 is usually the one that explains the rest. Keeping only the last would report
 the consequence and throw away the cause.
*>
fn void every_failure_in_a_frame_is_reported() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, `
			three.onKeyDown('p', () => { throw new Error('the key failed'); });
			three.setAnimationLoop(() => { throw new Error('the frame failed'); });
		`);

		three::InputTracker tracker;
		run.tick(0, frame(&tracker, { "p" }));

		three::RunResult result = run.run("return 1;");
		defer result.free();

		test::@check(result.frame_error.contains("the key failed"), "the handler's reason: '%s'", result.frame_error);
		test::@check(result.frame_error.contains("the frame failed"), "and the callback's: '%s'", result.frame_error);
	};
}

<*
 What a handler logged goes where a frame's log goes.

 It is inside the frame, so it belongs to the frame — anything else would mean
 two answers to "where did that line come from" depending on which callback
 wrote it.
*>
fn void what_a_handler_logged_arrives_with_the_next_run() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, `three.onKeyDown('o', (key) => { console.log('pressed ' + key); });`);

		three::InputTracker tracker;
		run.tick(0, frame(&tracker, { "o" }));

		three::RunResult result = run.run(`console.log("the script");`);
		defer result.free();
		test::@check(
			result.log == "[animation loop]\npressed o\n[script]\nthe script\n",
			"under the frame's own markers, got '%s'",
			result.log
		);
	};
}

<*
 Running out of handler slots is a sentence, not a silent drop.

 A script that binds in a loop is the only way to reach this, and the useful
 answer is the one that says what happened rather than a thirty-third key that
 quietly does nothing.
*>
fn void too_many_handlers_is_a_message() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::RunResult result = run.run(`
			const keys = three.input.keys();
			for (let i = 0; i < 40; i++) three.onKeyDown(keys[i], () => {});
		`);
		defer result.free();

		test::@check(!result.ok, "it did not silently drop the extras");
		test::@check(result.error.contains("all taken"), "and says so: '%s'", result.error);
		test::@check(result.error.contains("null"), "and how to make room: '%s'", result.error);
	};
}

// ============================================================================
// The pointer — where the cursor is
// ============================================================================

// A cursor reading, in the units the window reports: window-relative, in
// points, counted from the bottom-left. `WindowView.cursor` is the thing under
// test, so nothing here does any of the conversion itself.
macro three::Cursor @cursor(three::WindowView view, float x, float y, bool down = false)
{
	return view.cursor({ x, y }, down);
}

<*
 A window whose picture is the same size as the image it shows.

 The uninteresting case, and the one every other check below is a departure
 from: one point is one pixel, and the only thing that happens is the flip.
*>
fn void the_centre_of_the_window_is_the_centre_of_the_image() @test
{
	three::WindowView view = { .width = 800, .height = 600, .scale = 1, .image_width = 800, .image_height = 600 };
	three::Cursor at = @cursor(view, 400, 300);

	test::@check(at.inside, "the middle of the window is in it");
	test::@check(at.x == 400, "and in the middle of the image across, got %f", at.x);
	test::@check(at.y == 300, "and down, got %f", at.y);
}

<*
 The flip, which is the whole reason a cursor cannot be handed to `pick` as it
 arrives.

 `c3w`'s contract is Cocoa's — y grows upward from the bottom-left, and the
 Linux backends convert to it — while `screen_ray` counts rows from the top,
 the way the image is stored. A cursor a fifth of the way up the window is four
 fifths of the way down the picture, and the unflipped answer would be 120.
*>
fn void the_cursor_is_flipped_because_the_window_counts_up() @test
{
	three::WindowView view = { .width = 800, .height = 600, .scale = 1, .image_width = 800, .image_height = 600 };
	three::Cursor at = @cursor(view, 100, 120);

	test::@check(at.x == 100, "across is untouched, got %f", at.x);
	test::@check(at.y == 480, "and 120 up from the bottom is row 480, got %f", at.y);
}

<*
 A retina window maps by fraction, not by the backing scale.

 The tempting version multiplies the pointer by `scale()` — which is what
 `drive_camera` does, correctly, for a *delta* — and it is wrong here by exactly
 the scale: the centre of this window would come back as 800, off the right edge
 of an 800-pixel image. The picture is the target stretched onto the swapchain,
 so the only thing that survives the trip is the fraction.
*>
fn void a_retina_window_maps_by_fraction_and_not_by_the_backing_scale() @test
{
	// An 800x600-point window on a 2x display, showing an 800x600 image.
	three::WindowView view = { .width = 1600, .height = 1200, .scale = 2, .image_width = 800, .image_height = 600 };
	three::Cursor at = @cursor(view, 400, 300);

	test::@check(at.inside, "the middle of the window is in it");
	test::@check(at.x == 400, "and the middle of the image, not twice it, got %f", at.x);
	test::@check(at.y == 300, "in both directions, got %f", at.y);
}

<*
 A window dragged to a different size than the image still lands on it.

 `--width`/`--height` fix the offscreen target and a resize drag moves only the
 swapchain, so the two disagree for the whole rest of the session. This is the
 case that makes the mapping a fraction rather than an identity.
*>
fn void a_resized_window_still_maps_onto_the_image() @test
{
	three::WindowView view = { .width = 1600, .height = 1200, .scale = 1, .image_width = 800, .image_height = 600 };
	three::Cursor at = @cursor(view, 400, 300);

	test::@check(at.x == 200, "a quarter across the window is a quarter across the image, got %f", at.x);
	test::@check(at.y == 450, "and a quarter up is three quarters down, got %f", at.y);
}

<*
 The window answers where the cursor is even when it is somewhere else.

 `mouse_pos` is window-relative and unclamped, so a cursor on the desktop
 reports a negative column or one past the edge. Nothing downstream would notice
 — `pick` would happily raycast through a pixel that does not exist — so it is
 caught at the conversion, which is the only place that knows how big the window
 is.
*>
fn void a_cursor_off_the_window_is_not_inside() @test
{
	three::WindowView view = { .width = 800, .height = 600, .scale = 1, .image_width = 800, .image_height = 600 };

	test::@check(!@cursor(view, -1, 300).inside, "to the left");
	test::@check(!@cursor(view, 800, 300).inside, "past the right edge, which is exclusive");
	test::@check(!@cursor(view, 400, -1).inside, "below");
	test::@check(!@cursor(view, 400, 600).inside, "and above");
	test::@check(@cursor(view, 0, 0).inside, "while the bottom-left corner itself is in");
}

<*
 A minimised window divides by nothing.

 The extent goes to zero while a window is minimised and the scale is zero
 before the first frame. Both reach this function on an ordinary frame, and the
 answer wanted is "the cursor is nowhere" rather than an infinity that
 propagates into a raycast.
*>
fn void a_window_with_no_size_answers_nothing() @test
{
	three::WindowView none = { .width = 0, .height = 0, .scale = 1, .image_width = 800, .image_height = 600 };
	three::Cursor at = @cursor(none, 400, 300, true);
	test::@check(!at.inside && at.x == 0 && at.y == 0, "a zero extent is nowhere, got %f, %f", at.x, at.y);

	three::WindowView unscaled = { .width = 800, .height = 600, .scale = 0, .image_width = 800, .image_height = 600 };
	test::@check(!@cursor(unscaled, 400, 300).inside, "and so is a zero scale");
}

// ============================================================================
// The pointer — what a click is
// ============================================================================

// One reading of the cursor, already in image pixels, so these checks say what
// the mouse did rather than where a hypothetical window was.
macro three::MouseState @moved(three::MouseTracker* tracker, float x, float y, bool down, double at_ms, bool inside = true)
{
	three::Cursor cursor = { .inside = inside, .down = down, .x = x, .y = y };
	return tracker.step(cursor, at_ms);
}

fn void a_press_and_a_release_in_one_place_is_a_click() @test
{
	three::MouseTracker mouse;

	test::@check(!@moved(&mouse, 100, 100, true, 0).clicked, "the press alone is not one");
	three::MouseState up = @moved(&mouse, 100, 100, false, 50);
	test::@check(up.clicked, "the release completes it");
	test::@check(up.x == 100 && up.y == 100, "where it happened, got %f, %f", up.x, up.y);
}

<*
 A click lasts one frame, like every other edge here.

 A `clicked` that stayed true would be read once per frame by an animation
 callback and would pick something new sixty times a second — the same failure
 `a_held_key_is_pressed_once` guards the keyboard against.
*>
fn void a_click_is_reported_for_exactly_one_frame() @test
{
	three::MouseTracker mouse;

	@moved(&mouse, 100, 100, true, 0);
	test::@check(@moved(&mouse, 100, 100, false, 50).clicked, "the frame it finished on");
	test::@check(!@moved(&mouse, 100, 100, false, 100).clicked, "and not the next");
	test::@check(!@moved(&mouse, 100, 100, false, 150).clicked, "or the one after that");
}

<*
 A drag is not a click, which is the whole reason the slop exists: the left
 button orbits the camera, so every drag ends in a release over the scene.
*>
fn void a_press_that_travels_is_a_drag() @test
{
	three::MouseTracker mouse;

	@moved(&mouse, 100, 100, true, 0);
	@moved(&mouse, 300, 100, true, 50);
	test::@check(!@moved(&mouse, 300, 100, false, 60).clicked, "an orbit does not select anything");
}

<*
 A press held in one place is not a click either.

 Half a second is longer than any click and shorter than any deliberate hold,
 and the direction of the mistake is chosen: a click that has to be repeated is
 better than an object picked without being asked for, because the second one
 changes the scene and the person has to work out what it changed.
*>
fn void a_press_that_is_held_is_not_a_click() @test
{
	three::MouseTracker mouse;

	@moved(&mouse, 100, 100, true, 0);
	test::@check(!@moved(&mouse, 100, 100, false, 800).clicked, "a hold is not a click");
	test::@check(@moved(&mouse, 100, 100, true, 900).clicked == false, "and the next press is only a press");
	test::@check(@moved(&mouse, 100, 100, false, 950).clicked, "which does click when it is let go in time");
}

<*
 A press that started somewhere else is not a click that ends here.

 The window reports a cursor position whether or not the cursor is over it, so
 a press on the desktop and a release over the scene arrives as a perfectly
 ordinary pair of edges. `inside` at the press is what tells them apart.
*>
fn void a_press_that_starts_outside_is_not_a_click() @test
{
	three::MouseTracker mouse;

	@moved(&mouse, 100, 100, true, 0, inside: false);
	test::@check(!@moved(&mouse, 100, 100, false, 50).clicked, "a press from off the window is not aimed at it");
}

fn void a_release_outside_the_window_is_not_a_click() @test
{
	three::MouseTracker mouse;

	@moved(&mouse, 100, 100, true, 0);
	test::@check(!@moved(&mouse, 100, 100, false, 50, inside: false).clicked, "and neither is a release off it");
}

<*
 The stuck latch, and why there is no release gate here.

 AppKit swallows the mouse-up that ends a title-bar drag, so the button reads as
 held for the rest of the session — the bug `controls.c3` documents and waits a
 button-free frame for. Nothing waits here, because a click needs a press *edge*
 and a latch that never falls produces none: the failure is no clicks rather
 than a click a frame, and it heals on its own.
*>
fn void a_stuck_button_never_clicks_and_heals_at_the_next_one() @test
{
	three::MouseTracker mouse;

	// A drag by the title bar: pressed, moved away, and the release never comes.
	@moved(&mouse, 100, 100, true, 0);
	test::@check(!@moved(&mouse, 700, 500, true, 100).clicked, "the drag itself clicks nothing");
	test::@check(!@moved(&mouse, 700, 500, true, 200).clicked, "and the stuck frames after it click nothing");
	test::@check(!@moved(&mouse, 400, 300, true, 1000).clicked, "however far the cursor is moved");

	// The user's next real click. Its press is invisible — the latch was already
	// set — and its release is what finally clears it.
	test::@check(!@moved(&mouse, 400, 300, false, 1010).clicked, "the first real click after is swallowed");

	// And the one after that is an ordinary click.
	@moved(&mouse, 400, 300, true, 2000);
	test::@check(@moved(&mouse, 400, 300, false, 2010).clicked, "the one after it works");
}

// ============================================================================
// The pointer, from a script
// ============================================================================

// One frame of mouse and nothing else held.
fn three::InputState pointer_frame(
	three::InputTracker* tracker, float x, float y, bool down, double at_ms, bool inside = true,
	bool right = false, bool middle = false, float scroll = 0, float scroll_x = 0
)
{
	three::Cursor cursor = {
		.inside = inside, .down = down, .x = x, .y = y,
		.right = right, .middle = middle, .scroll = scroll, .scroll_x = scroll_x,
	};
	return tracker.step({}, "", cursor, at_ms);
}

// ============================================================================
// The queue behind the latch
// ============================================================================

<*
 A press and a release inside one frame is seen, which the latch alone cannot do.

 Measured before it was fixed: `osascript`'s `keystroke` presses and releases in
 the same instant, and it produced the typed text and **no edge at all** — the
 flag was set and cleared between two samples. A person cannot type that fast,
 but synthetic input can, a key repeat that lands badly can, and any frame that
 runs long can.

 Both edges are reported in the one frame, because both happened in it.
*>
fn void a_key_tapped_inside_one_frame_is_still_seen() @test
{
	three::InputTracker tracker;
	three::KeyName space = three::find_key("space")!!;

	three::InputState state = sub_frame(&tracker, { "space" });

	test::@check(state.went_down(space), "the press is not lost");
	test::@check(state.went_up(space), "and neither is the release");
	test::@check(!state.is_down(space), "while nothing is held, which is also true");
}

<*
 And it is over: the frame after a tap reports nothing.
*>
fn void a_tap_does_not_repeat_on_the_next_frame() @test
{
	three::InputTracker tracker;
	three::KeyName space = three::find_key("space")!!;

	sub_frame(&tracker, { "space" });
	three::InputState after = frame(&tracker, {});

	test::@check(!after.went_down(space), "the press was this frame's, not every frame's");
	test::@check(!after.went_up(space), "and so was the release");
}

<*
 A window that reports no queue at all keeps exactly the edges it had.

 The two sources are or-ed rather than one replacing the other for this: three
 of `c3w`'s five backends fill the log today, and a host on one that does not
 must not silently lose every edge it used to have.
*>
fn void the_latch_alone_still_reports_edges() @test
{
	three::InputTracker tracker;
	three::KeyName w = three::find_key("w")!!;

	test::@check(frame(&tracker, { "w" }).went_down(w), "down, from the difference alone");
	test::@check(!frame(&tracker, { "w" }).went_down(w), "and once, from the difference alone");
	test::@check(frame(&tracker, {}).went_up(w), "up, from the difference alone");
}

<*
 A held key does not report a press every frame just because the queue said so
 once.
*>
fn void the_queue_does_not_re_press_a_held_key() @test
{
	three::InputTracker tracker;
	three::KeyName w = three::find_key("w")!!;

	three::KeyBits held = named({ "w" });

	// The frame it went down: both sources agree.
	three::InputState first = tracker.step({ .down = held, .fired_down = held });
	test::@check(first.went_down(w), "pressed on the frame it arrived");

	// Still held, and no new event.
	three::InputState second = tracker.step({ .down = held });
	test::@check(!second.went_down(w), "and not again while it is simply held");
	test::@check(second.is_down(w), "though it is still down, which is the other question");
}

<*
 The window's own queue becomes the frame's edges.

 Everything above this hands `InputTracker.step` a `FrameKeys` directly, which
 is the right way to say what the keyboard *did* and says nothing about the one
 function that reads `c3w`. This is the translation: an event list in, two
 bitsets out, and the direction of each event is the whole of it.

 The map is left empty on purpose — a key tapped inside one frame is not held at
 the end of it, and the latch is genuinely blank. That is the case the queue
 exists for.
*>
fn void the_window_queue_becomes_the_frames_edges() @test
{
	c3w::KeyState latch;
	c3w::Event[3] log = {
		{ .type = c3w::EventType.KEY_PRESSED, .key = c3w::EventKey.W },
		{ .type = c3w::EventType.KEY_RELEASED, .key = c3w::EventKey.W },
		// A button in the same queue, which is not a key and must not become one.
		{ .type = c3w::EventType.MOUSE_PRESSED, .key = c3w::EventKey.LEFT_MOUSE },
	};

	three::FrameKeys keys = three::read_events(latch, log[..]);

	test::@check(keys.fired_down.has(c3w::EventKey.W), "a press event is a press");
	test::@check(keys.fired_up.has(c3w::EventKey.W), "a release event is a release");
	test::@check(!keys.down.has(c3w::EventKey.W), "an event does not latch the key it named");
	test::@check(
		!keys.fired_down.has(c3w::EventKey.LEFT_MOUSE),
		"and a mouse button in the queue does not become a keyboard edge"
	);
}

<*
 A latched key is level state and not an edge, however the queue is read.
*>
fn void the_latch_and_the_queue_answer_different_questions() @test
{
	c3w::KeyState latch;
	latch.set(c3w::EventKey.A, true);
	latch.set(c3w::EventKey.B, false);

	three::FrameKeys keys = three::read_events(latch);

	test::@check(keys.down.has(c3w::EventKey.A), "what the map says is held, is held");
	test::@check(!keys.down.has(c3w::EventKey.B), "and what it says is not, is not");
	test::@check(!keys.fired_down.has(c3w::EventKey.A), "with no queue there are no events");
}

<*
 A tap of a two-key name answers for the name.

 `'shift'` means either shift, and the queue carries whichever one the hardware
 sent. The row-based lookup has to work the same on this path as on the latch's.
*>
fn void a_tapped_chord_key_answers_for_its_name() @test
{
	three::InputTracker tracker;
	three::KeyName shift = three::find_key("shift")!!;

	three::InputState state = sub_frame(&tracker, { "shiftright" });
	test::@check(state.went_down(shift), "the right shift is a shift");
	test::@check(state.went_up(shift), "coming and going");
}

fn void a_script_can_ask_where_the_pointer_is() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::InputTracker tracker;
		run.tick(0, pointer_frame(&tracker, 120, 90, true, 0));

		String where = @answer(run, `
			const p = three.input.pointer;
			return [p.x, p.y, p.inside, p.down, p.clicked];
		`);
		defer where.free(mem);
		test::@check(where == "[120,90,true,true,false]", "all five, got '%s'", where);
	};
}

<*
 The pointer is taken whether or not anything is registered to read it.

 `tick` returns early when there is no callback and no handler, and the input
 has to have been taken before that return — otherwise `three.input.pointer`
 from an ordinary `run_script` would answer about whatever frame last happened
 to have a handler on it.
*>
fn void the_pointer_arrives_with_nothing_registered() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::InputTracker tracker;
		bool ran = run.tick(0, pointer_frame(&tracker, 33, 44, false, 0));

		test::@check(!ran, "nothing was registered, so nothing ran");

		String x = @answer(run, "return three.input.pointer.x;");
		defer x.free(mem);
		test::@check(x == "33", "and the pointer arrived anyway, got '%s'", x);
	};
}

fn void a_click_handler_fires_once_and_says_where() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, `
			globalThis.clicks = [];
			three.onClick((hit, x, y) => { globalThis.clicks.push(x + ',' + y); });
		`);

		three::InputTracker tracker;
		run.tick(0, pointer_frame(&tracker, 200, 150, true, 0));
		run.tick(16, pointer_frame(&tracker, 200, 150, true, 16));
		run.tick(32, pointer_frame(&tracker, 200, 150, false, 32));
		run.tick(48, pointer_frame(&tracker, 200, 150, false, 48));

		String clicks = @answer(run, "return globalThis.clicks;");
		defer clicks.free(mem);
		test::@check(clicks == `["200,150"]`, "once, at the pixel it happened on, got '%s'", clicks);
	};
}

<*
 The handler is told what is under the cursor, and with no device that is
 nothing.

 A miss and a context with no GPU answer the same `null`, which is the truth in
 both cases: there is nothing under the cursor. The alternative — throwing the
 way `scene.pick` does — would make a click handler written for a window fail
 every frame under `--headless` for a mistake nobody made.
*>
fn void a_click_with_no_device_is_told_null() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, `
			globalThis.seen = 'not called';
			three.onClick((hit) => { globalThis.seen = hit === null ? 'null' : typeof hit; });
		`);

		three::InputTracker tracker;
		run.tick(0, pointer_frame(&tracker, 10, 10, true, 0));
		run.tick(16, pointer_frame(&tracker, 10, 10, false, 16));

		String seen = @answer(run, "return globalThis.seen;");
		defer seen.free(mem);
		test::@check(seen == `"null"`, "a hit that is nothing is null, got '%s'", seen);
	};
}

fn void binding_a_click_again_replaces_and_null_unbinds() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, `
			globalThis.seen = [];
			three.onClick(() => { globalThis.seen.push('first'); });
			three.onClick(() => { globalThis.seen.push('second'); });
		`);

		three::InputTracker tracker;
		run.tick(0, pointer_frame(&tracker, 10, 10, true, 0));
		run.tick(16, pointer_frame(&tracker, 10, 10, false, 16));

		@ok(run, "three.onClick(null);");
		run.tick(32, pointer_frame(&tracker, 10, 10, true, 32));
		run.tick(48, pointer_frame(&tracker, 10, 10, false, 48));

		String seen = @answer(run, "return globalThis.seen;");
		defer seen.free(mem);
		test::@check(seen == `["second"]`, "one handler, replaced then removed, got '%s'", seen);
	};
}

fn void a_click_handler_alone_is_enough_to_tick() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, "three.onClick(() => {});");

		three::InputTracker tracker;
		test::@check(
			run.tick(0, pointer_frame(&tracker, 10, 10, false, 0)),
			"a click handler with no animation callback still makes a frame"
		);
	};
}

<*
 The click runs before the animation callback, for the reason the keys do: a
 handler that moves something and a callback that draws the consequence in the
 same frame is the order a person expects.
*>
fn void the_click_runs_before_the_animation_callback() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, `
			globalThis.order = [];
			three.onClick(() => { globalThis.order.push('click'); });
			three.setAnimationLoop(() => { globalThis.order.push('frame'); });
		`);

		three::InputTracker tracker;
		run.tick(0, pointer_frame(&tracker, 10, 10, true, 0));
		run.tick(16, pointer_frame(&tracker, 10, 10, false, 16));

		String order = @answer(run, "return globalThis.order;");
		defer order.free(mem);
		test::@check(order == `["frame","click","frame"]`, "the click is inside its own frame, got '%s'", order);
	};
}

fn void a_throwing_click_handler_is_stopped() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, `
			globalThis.n = 0;
			three.onClick(() => { globalThis.n++; throw new Error('the wheels came off'); });
		`);

		three::InputTracker tracker;
		run.tick(0, pointer_frame(&tracker, 10, 10, true, 0));
		run.tick(16, pointer_frame(&tracker, 10, 10, false, 16));
		run.tick(32, pointer_frame(&tracker, 10, 10, true, 32));
		run.tick(48, pointer_frame(&tracker, 10, 10, false, 48));

		three::RunResult result = run.run("return globalThis.n;");
		defer result.free();

		test::@check(result.value == "1", "it ran once and was stopped, got '%s'", result.value);
		test::@check(result.ok, "the run that reports it is not itself a failure");
		test::@check(
			result.frame_error.contains("click handler") && result.frame_error.contains("the wheels came off"),
			"and the reason says what threw: '%s'",
			result.frame_error
		);
	};
}

fn void a_click_handler_that_returns_a_promise_is_stopped() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, "three.onClick(() => Promise.resolve(1));");

		three::InputTracker tracker;
		run.tick(0, pointer_frame(&tracker, 10, 10, true, 0));
		run.tick(16, pointer_frame(&tracker, 10, 10, false, 16));

		three::RunResult result = run.run("return 1;");
		defer result.free();
		test::@check(result.frame_error.contains("promise"), "and says what it did: '%s'", result.frame_error);
	};
}

fn void an_async_click_handler_is_refused_at_registration() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::RunResult result = run.run("three.onClick(async () => {});");
		defer result.free();

		test::@check(!result.ok, "an async click handler is refused where it was written");
		test::@check(result.error.contains("synchronous"), "and says why: '%s'", result.error);
	};
}

<*
 The whole of T3, end to end: a click becomes the object a script is holding.

 Everything above this is a piece — the fraction, the flip, the edge, the
 dispatch — and each is checked where it can be checked exactly. This is the
 one that says the pieces are joined the right way round, and it is the only
 check here that needs a device, because a raycast with nothing uploaded can
 only ever answer `null`.

 The box is at the origin and the camera is aimed at it, so the centre of the
 image is the one pixel whose answer is not in doubt. `hit.object === box` is
 the assertion that matters: the host answers with a node index, and turning
 that back into the object the script built is `asIntersection` going through
 the live scene — the branch a deviceless click can never reach.
*>
fn void a_click_picks_the_object_under_it() @test
{
	@with_gpu_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		@ok(run, `
			const scene = new three.Scene();
			globalThis.box = new three.Mesh(new three.BoxGeometry(1, 1, 1));
			globalThis.box.name = 'the box';
			scene.add(globalThis.box);
			three.camera.frameAll();

			globalThis.seen = 'not called';
			three.onClick((hit) => {
				globalThis.seen = hit === null
					? 'nothing'
					: (hit.object === globalThis.box ? 'the object itself' : 'a stranger: ' + hit.name);
			});
		`);

		// The centre of the image, which is where `frameAll` has just put the
		// box. The pixel is the *image's*, which is what a click arrives as.
		float x = (float)renderer.target.extent.width / 2.0f;
		float y = (float)renderer.target.extent.height / 2.0f;

		three::InputTracker tracker;
		run.tick(0, pointer_frame(&tracker, x, y, true, 0));
		run.tick(16, pointer_frame(&tracker, x, y, false, 16));

		String seen = @answer(run, "return globalThis.seen;");
		defer seen.free(mem);
		test::@check(seen == `"the object itself"`, "the click found the box, got '%s'", seen);
	};
}

<*
 What the hover asks agrees with what the click answers.

 `MeshPass.hits` is one line and the line is a composition — a screen ray joined
 to a raycast — which is exactly where a swapped argument or a missing flip
 lives.

 **The fixture is a wide bar and the probe is off-centre on purpose.** A cube at
 the origin probed through the middle of the image is symmetric in both axes, so
 it answers the same for `(x, y)` and for `(y, x)` and would pass with the two
 arguments swapped — the trap this document has now fallen into three times. A
 bar four units wide and half a unit tall, probed near the right-hand edge of a
 landscape image, answers differently: swap the arguments and the row asked
 about is off the bottom of a picture that is not that tall.
*>
fn void the_hover_agrees_with_the_click() @test
{
	@with_gpu_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		@ok(run, `
			const scene = new three.Scene();
			scene.add(new three.Mesh(new three.BoxGeometry(4, 0.5, 1)));
			three.camera.orbit(0, 0);
			three.camera.frameAll();
		`);

		float w = (float)renderer.target.extent.width;
		float h = (float)renderer.target.extent.height;
		uint pixels_w = renderer.target.extent.width;
		uint pixels_h = renderer.target.extent.height;

		test::@check(
			renderer.pass.hits(w / 2.0f, h / 2.0f, pixels_w, pixels_h),
			"the middle of the image has the bar under it"
		);
		test::@check(
			renderer.pass.hits(w * 0.7f, h / 2.0f, pixels_w, pixels_h),
			"and so does a point along it, which the middle alone cannot tell you"
		);
		test::@check(
			!renderer.pass.hits(w / 2.0f, h * 0.05f, pixels_w, pixels_h),
			"while the same distance above it has nothing"
		);
		test::@check(
			!renderer.pass.hits(0, 0, pixels_w, pixels_h),
			"and neither has the corner, which is where the click found nothing"
		);
	};
}

<*
 And a click on empty space finds nothing rather than the nearest thing.

 The corner of the image with a single box at the centre: `null` is the whole
 answer, and a picker that answered with the box anyway would pass every check
 above this one.
*>
fn void a_click_on_nothing_is_a_miss() @test
{
	@with_gpu_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		@ok(run, `
			const scene = new three.Scene();
			scene.add(new three.Mesh(new three.BoxGeometry(1, 1, 1)));
			three.camera.frameAll();

			globalThis.seen = 'not called';
			three.onClick((hit) => { globalThis.seen = hit === null ? 'nothing' : hit.name; });
		`);

		three::InputTracker tracker;
		run.tick(0, pointer_frame(&tracker, 0, 0, true, 0));
		run.tick(16, pointer_frame(&tracker, 0, 0, false, 16));

		String seen = @answer(run, "return globalThis.seen;");
		defer seen.free(mem);
		test::@check(seen == `"nothing"`, "the corner found nothing, got '%s'", seen);
	};
}

// ============================================================================
// Keys a script holds down
//
// A headless boot has no keyboard, so a scene whose whole subject is input was
// untestable. `examples/village` binds seven keys to a character and had to hand
// its internals to `globalThis.village` for the walking and the collision to be
// exercised at all — a scene leaking its own state in order to be testable,
// which is the smell rather than the fix. The sweep that became possible found a
// 13% collision failure rate that no amount of playing it by hand had surfaced.
// ============================================================================

<*
 A key a script presses is down, and stays down until it is released.

 The held-not-fired half, which is the whole design: a walk is one press, sixty
 frames and one release. An API where each frame needed its own call would be one
 where a forgotten frame looks like the character stuttering.
*>
fn void a_key_a_script_presses_stays_down() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::RunResult held = run.run(`three.input.press('w'); return 1;`);
		defer held.free();
		test::@check(held.ok, "the press succeeded: %s", held.error);

		run.tick(16.0);
		three::RunResult first = run.run(`
			return { down: three.input.isDown('w'), pressed: three.input.pressed('w') };
		`);
		defer first.free();
		test::@check(first.value.contains(`"down":true`), "it is down on the first frame: %s", first.value);
		test::@check(first.value.contains(`"pressed":true`), "and that frame is its edge: %s", first.value);

		run.tick(32.0);
		three::RunResult second = run.run(`
			return { down: three.input.isDown('w'), pressed: three.input.pressed('w') };
		`);
		defer second.free();
		test::@check(second.value.contains(`"down":true`),
			"it is still down a frame later, without being pressed again: %s", second.value);
		test::@check(second.value.contains(`"pressed":false`),
			"and holding a key is not a second press: %s", second.value);

		run.run(`three.input.release('w'); return 1;`).free();
		run.tick(48.0);
		three::RunResult after = run.run(`
			return { down: three.input.isDown('w'), released: three.input.released('w') };
		`);
		defer after.free();
		test::@check(after.value.contains(`"down":false`), "released, it is up: %s", after.value);
		test::@check(after.value.contains(`"released":true`), "on the frame it went up: %s", after.value);
	};
}

<*
 A handler bound with `onKeyDown` fires for a key a script pressed.

 The claim that matters for testability: there is **one** keyboard, not a second
 path that reports edges without running handlers. A game's input is only
 regression-testable if the thing under test — the handler, the callback, the
 character — cannot tell a scripted key from a real one.
*>
fn void a_handler_fires_for_a_key_a_script_pressed() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::RunResult built = run.run(`
			globalThis.fired = 0;
			three.onKeyDown('space', () => { globalThis.fired++; });
			three.input.press('space');
			return 1;
		`);
		defer built.free();
		test::@check(built.ok, "the setup succeeded: %s", built.error);

		run.tick(16.0);
		run.tick(32.0);
		run.tick(48.0);

		three::RunResult count = run.run("return globalThis.fired;");
		defer count.free();
		test::@check(count.value == "1",
			"the handler should have fired exactly once for one press held across three frames, got %s",
			count.value
		);
	};
}

<*
 A press and a release between two frames is still both edges.

 The case a held set alone would lose: the key is down and up again before
 anything samples it, so the difference against the previous frame sees nothing.
 `fired_down` and `fired_up` are what carry it, and they exist for exactly the
 reason the window's own event queue is unioned into a real frame rather than
 replacing the latch.
*>
fn void a_press_and_release_inside_one_frame_is_both_edges() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		run.run(`three.input.press('a'); three.input.release('a'); return 1;`).free();
		run.tick(16.0);

		three::RunResult state = run.run(`
			return {
				down: three.input.isDown('a'),
				pressed: three.input.pressed('a'),
				released: three.input.released('a'),
			};
		`);
		defer state.free();
		test::@check(state.value.contains(`"pressed":true`),
			"the press happened and has to be reported: %s", state.value);
		test::@check(state.value.contains(`"released":true`),
			"and so did the release: %s", state.value);
		test::@check(state.value.contains(`"down":false`),
			"and it is not still held: %s", state.value);
	};
}

<*
 `releaseAll` lets go of everything, and the releases are still edges.

 What a test calls between cases. Leaking a held key into the next case is the
 failure this prevents, and it is the kind that makes an unrelated check fail
 later for a reason nobody would look for here.
*>
fn void release_all_lets_go_of_everything() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		run.run(`three.input.press('w'); three.input.press('shift'); return 1;`).free();
		run.tick(16.0);

		three::RunResult before = run.run(`
			return { w: three.input.isDown('w'), shift: three.input.isDown('shift') };
		`);
		defer before.free();
		test::@check(before.value.contains(`"w":true`) && before.value.contains(`"shift":true`),
			"both are held to begin with: %s", before.value);

		run.run("three.input.releaseAll(); return 1;").free();
		run.tick(32.0);

		three::RunResult after = run.run(`
			return {
				w: three.input.isDown('w'),
				shift: three.input.isDown('shift'),
				released: three.input.released('w'),
			};
		`);
		defer after.free();
		test::@check(after.value.contains(`"w":false`) && after.value.contains(`"shift":false`),
			"and neither is after releaseAll: %s", after.value);
		test::@check(after.value.contains(`"released":true`),
			"which is still a release edge, because that is what happened: %s", after.value);
	};
}

<*
 A key name nobody has is refused by name, the same way `isDown` refuses one.

 The press path resolves through `named_key`, so a typo says which name was
 wrong rather than silently holding nothing — which would look like the game
 ignoring the input.
*>
fn void pressing_a_key_that_does_not_exist_is_refused() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::RunResult result = run.run(`
			try { three.input.press('banana'); return "accepted"; }
			catch (e) { return e.message; }
		`);
		defer result.free();
		test::@check(result.value.contains("no key called 'banana'"),
			"a name that is not a key should say so: %s", result.value);
	};
}

// ============================================================================
// The pointer a script moves
//
// The same argument one section up, for the mouse, and it reaches further. A
// headless boot has no pointer either, so the thing a pointer is mostly for — an
// interface — could not be exercised at all: a panel's buttons, its menus and
// its drags were reachable only by a person with a window open, which is to say
// not reachable from a test.
//
// The checks below are in two halves, because there are two claims. That the
// pointer arrives at all is the first, and it is the cheap one. That it arrives
// through the HIT TEST — so a press under an open modal reaches nothing — is the
// second, and it is the one worth writing: a scripted pointer that fired through
// everything would be a global with a coordinate on it, which is what
// `three.input.pointer` already was.
// ============================================================================

// A renderer with room for cui's application widgets to lay out in, and a
// context bound to it. `ui_test.c3`'s `@with_panel` argues the size: a centred
// `ConfirmDialog` is 380 wide before its insets, and measured against a HUD's
// worth of frame it comes out clipped — the test would then be about the
// clipping.
macro @with_panel_js(; @body(three::Renderer* renderer, three::JsRuntime* run))
{
	three::Renderer* renderer = device::borrow(520, 400);
	defer device::release();

	three::JsRuntime runtime;
	runtime.open(&renderer.pass, renderer)!!;
	defer runtime.close();

	@body(renderer, &runtime);
}

// One frame, so the emit pass writes the absolute origins every hit test reads.
// `ui_test.c3` has the same three lines for the same reason.
fn void laid_out(three::Renderer* renderer)
{
	image::Image shot = renderer.capture()!!;
	shot.free();
}

<*
 A pointer a script moves is where it was put, and the movement is differenced
 for it.

 The control is the first reading: with no window and nothing scripted the
 pointer is at the origin and outside the picture, which is what makes the second
 reading mean something. An assertion that (120, 80) came back would pass just as
 well against a host that answered with whatever it was last asked about.

 `dx` and `dy` are the interesting half. They are not the difference a script
 could take for itself — the host differences the reading the frame is actually
 using, and a scripted pointer goes through the same `MouseTracker` a real one
 does rather than reporting the number it was handed.
*>
fn void a_pointer_a_script_moves_reads_back() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		run.tick(0.0);
		String bare = @answer(run, `const p = three.input.pointer; return [p.x, p.y, p.inside].join(',');`);
		defer bare.free(mem);
		test::@check(bare == `"0,0,false"`,
			"nothing scripted is a pointer nowhere, and that is the control: %s", bare);

		@ok(run, `three.input.movePointer(120, 80);`);
		run.tick(16.0);
		String placed = @answer(run, `const p = three.input.pointer; return [p.x, p.y, p.inside].join(',');`);
		defer placed.free(mem);
		test::@check(placed == `"120,80,true"`,
			"the pointer reads back where it was put: %s", placed);

		// The first frame of a session has nothing to difference against, so the
		// movement is asked for on the second.
		@ok(run, `three.input.movePointer(140, 95);`);
		run.tick(32.0);
		String moved = @answer(run, `const p = three.input.pointer; return [p.x, p.y, p.dx, p.dy].join(',');`);
		defer moved.free(mem);
		test::@check(moved == `"140,95,20,15"`,
			"the host differenced the move rather than reporting the numbers it was handed: %s", moved);
	};
}

<*
 `movePointerBy` is a movement, not a place: it reaches `dx`/`dy` for one frame.

 What a mouse look is built from, and the one a headless run could not script:
 there is no window to lock, so the only movement was a difference of placed
 positions — which needs a place to start from and reports nothing on the first
 frame. This needs neither. Two calls before one frame are one frame's movement,
 the position stays where it was, and the next frame reads still.
*>
fn void a_pointer_moved_by_a_distance_reads_as_movement() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		run.tick(0.0);
		@ok(run, `three.input.movePointerBy(5, -3); three.input.movePointerBy(2);`);
		run.tick(16.0);
		String moved = @answer(run, `const p = three.input.pointer; return [p.dx, p.dy, p.x, p.y].join(',');`);
		defer moved.free(mem);
		test::@check(moved == `"7,-3,0,0"`,
			"two moves are one frame's movement and the cursor stays put: %s", moved);

		run.tick(32.0);
		String still = @answer(run, `const p = three.input.pointer; return [p.dx, p.dy].join(',');`);
		defer still.free(mem);
		test::@check(still == `"0,0"`, "the movement was spent by the frame that read it: %s", still);

		three::RunResult bad = run.run(`three.input.movePointerBy(NaN, 1);`);
		defer bad.free();
		test::@check(!bad.ok && bad.error.contains("movePointerBy"), "a NaN distance is refused: %s", bad.error);
	};
}

<*
 A scripted pointer adds to the real mouse, and a hand on the mouse takes the
 cursor back.

 The half of the design a headless check cannot reach: every test above runs with
 no window, where the real cursor is empty and the merge has nothing to add to.
 With a window there is something on the other side of every field, and the rule
 differs per field because the fields differ in kind — the buttons are a set and
 union, the wheel is a total and adds, and the position is neither.

 So the position stands in, and what hands it back is the person. Only a real
 *movement* does it: the window reports a position every frame whether or not
 anything moved, and reading that as a claim would make a placed pointer last
 exactly one frame — which is the bug this asserts the absence of, twice, on
 either side of the frame where the hand actually moves.

 What a script is holding is not let go of by any of that. Taking the cursor back
 is not the same as taking the button back, and a drag that ended because
 somebody nudged the mouse would be the worst kind of flake.
*>
fn void a_scripted_pointer_adds_to_the_real_mouse() @test
{
	three::SyntheticPointer scripted;
	three::Cursor real = { .inside = true, .x = 10, .y = 20, .right = true, .scroll = 1.0 };

	scripted.place(100, 50);
	scripted.hold(0, true);
	scripted.turn(2.0, 0);

	three::Cursor merged = scripted.merge(real, 200, 150);
	test::@check(merged.x == 100.0 && merged.y == 50.0,
		"the placed position stands in for the window's, got (%f, %f)", merged.x, merged.y);
	test::@check(merged.down && merged.right, "the buttons are the union of both, not one or the other");
	test::@check(merged.scroll == 3.0, "the wheel is the sum of both, got %f", merged.scroll);

	// The window saying the same thing again is not the hand moving.
	merged = scripted.merge(real, 200, 150);
	test::@check(merged.x == 100.0, "a window repeating itself took the cursor back to %f", merged.x);
	// The window's own notch and nothing else: the scripted two were spent by the
	// frame that read them, because a notch turned between two frames belongs to
	// one of them and a total that survived would be a scroll that never stopped.
	test::@check(merged.scroll == 1.0, "the scripted wheel outlived its frame: %f", merged.scroll);

	// And now it is. One pixel is a person's hand and the placement is gone.
	real.x = 11;
	merged = scripted.merge(real, 200, 150);
	test::@check(merged.x == 11.0, "a real movement did not take the cursor back: %f", merged.x);
	test::@check(merged.down, "taking the cursor back also let go of the button a script was holding");

	// A placement outside the picture is outside it. The bound is what `inside`
	// means, and `inside` is what stops `MouseTracker` resolving a click.
	scripted.place(300, 50);
	merged = scripted.merge(real, 200, 150);
	test::@check(!merged.inside, "a pointer placed off the 200-wide image reported itself inside it");
}

<*
 A `draw` node's own handler hears a scripted press, in the node's coordinates.

 The claim that matters for testability, and it is `SyntheticKeys`' one moved
 across: there is ONE pointer, not a second path that reports a position without
 going through the hit test. A panel is only regression-testable if the thing
 under test — the handler, the widget, the panel — cannot tell a scripted press
 from a finger.

 The node is under a `padding` on purpose. A local position that were secretly
 the image's would agree with it at the origin and nowhere else, and a test at
 the origin is a test that cannot fail.
*>
fn void a_draw_node_hears_a_scripted_press_in_its_own_coordinates() @test
{
	@with_gpu_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		@ok(run, `
			globalThis.seen = [];
			three.ui.set({ type: 'padding', insets: [40, 30, 0, 0], child: {
				type: 'draw', width: 60, height: 40,
				ops: [{ op: 'rect', at: [0, 0], size: [60, 40], color: 0x224466 }],
				onPointer: e => { globalThis.seen.push(e); },
			}});
		`);
		laid_out(renderer);

		// Fifteen in and fifteen down from the node's own top-left corner.
		@ok(run, `three.input.movePointer(55, 45); three.input.pressButton(0);`);
		run.tick(16.0);
		@ok(run, `three.input.releaseButton(0);`);
		run.tick(32.0);

		String read = @answer(run, `
			const seen = globalThis.seen;
			const down = seen.find(e => e.phase === 'down');
			if (!down) return 'never went down: ' + seen.map(e => e.phase).join('/');
			return [down.x, down.y, down.buttons, down.button,
				seen.some(e => e.phase === 'up')].join(',');
		`);
		defer read.free(mem);
		test::@check(read == `"15,15,1,0,true"`,
			"the press came over as %s rather than the node's own (15, 15) with the left button", read);
	};
}

<*
 A scripted press under an open modal reaches nothing.

 **This is the assertion the whole verb exists for.** A position was always
 reachable — `three.input.pointer` is global and fires through an open menu,
 through a modal, through whatever was drawn on top — so a scripted pointer that
 merely carried coordinates would buy nothing a global did not. What is being
 checked is not the coordinates but the RIGHT to them, and the only way to check
 that is to put something over the panel and watch the panel go quiet.

 The control is the first press, with the dialog closed and zero-sized: the
 painting owns the frame and hears it. Without that, a test that passes because
 the scripted pointer reaches nothing at all looks exactly like a test that
 passes.

 The script's own view is checked in the same breath. `Cursor.behind_ui` is the
 other half of the arbitration — a press the interface answered for must not also
 be a press the scene is told about — and it is applied to a scripted pointer by
 the same line that applies it to a real one.
*>
fn void a_scripted_press_under_a_modal_reaches_nothing() @test
{
	@with_panel_js(; three::Renderer* renderer, three::JsRuntime* run)
	{
		@ok(run, `
			globalThis.seen = 0;
			three.ui.set({ type: 'stack', children: [
				{ type: 'draw', ops: [], onPointer: () => { globalThis.seen++; } },
				{ key: 'ask', type: 'confirmDialog', title: 'Delete', message: 'Delete it?',
				  open: false, onConfirm: () => {} },
			]});
		`);
		laid_out(renderer);

		@ok(run, `three.input.movePointer(260, 200); three.input.pressButton(0);`);
		run.tick(16.0);
		@ok(run, `three.input.releaseButton(0);`);
		run.tick(32.0);

		String control = @answer(run, "return globalThis.seen;");
		defer control.free(mem);
		test::@check(control != "0", "the painting had no pointer to lose, so nothing below means anything");

		@ok(run, `three.ui.patch('ask', { open: true }); globalThis.seen = 0;`);
		laid_out(renderer);

		@ok(run, `three.input.movePointer(260, 200); three.input.pressButton(0);`);
		run.tick(48.0);
		String behind = @answer(run, `const p = three.input.pointer; return [p.down, p.inside].join(',');`);
		defer behind.free(mem);
		@ok(run, `three.input.releaseButton(0);`);
		run.tick(64.0);
		// And a press somewhere the dialog itself is not, which is the case a
		// modal that merely sat on top rather than consuming would let through.
		@ok(run, `three.input.movePointer(40, 380); three.input.pressButton(0);`);
		run.tick(80.0);
		@ok(run, `three.input.releaseButton(0);`);
		run.tick(96.0);

		String quiet = @answer(run, "return globalThis.seen;");
		defer quiet.free(mem);
		test::@check(quiet == "0", "the painting under an open modal still took %s pointer events", quiet);
		test::@check(renderer.ui.wants_pointer, "the modal did not take the pointer either");
		test::@check(behind == `"false,false"`,
			"a press the modal answered for was also reported to the script: %s", behind);
	};
}

<*
 A scripted drag survives leaving the node, because the press captured.

 Four statements rather than one `drag(a, b)` verb, and this is what the four buy:
 the move arrives at the node it started on with a coordinate OUTSIDE the node's
 box, which is what a timeline or a curve editor needs and what a hit test alone
 would never give — without the capture the move goes to whatever is under it
 now.

 A synthesised gesture could not produce this. The capture is a fact about the
 frames between the press and the release, and a verb that invented those frames
 would be inventing the very thing under test.
*>
fn void a_scripted_drag_survives_leaving_the_node() @test
{
	@with_gpu_js(; three::JsRuntime* run, three::Renderer* renderer)
	{
		@ok(run, `
			globalThis.seen = [];
			three.ui.set({ type: 'padding', insets: [40, 30, 0, 0], child: {
				type: 'draw', width: 60, height: 40,
				ops: [{ op: 'rect', at: [0, 0], size: [60, 40], color: 0x224466 }],
				onPointer: e => { globalThis.seen.push(e); },
			}});
		`);
		laid_out(renderer);

		@ok(run, `three.input.movePointer(55, 45); three.input.pressButton(0);`);
		run.tick(16.0);
		// Dragged clean off the node, with the button still held.
		@ok(run, `three.input.movePointer(150, 100);`);
		run.tick(32.0);
		@ok(run, `three.input.releaseButton(0);`);
		run.tick(48.0);

		String read = @answer(run, `
			const seen = globalThis.seen;
			const off = seen.filter(e => e.phase === 'move').pop();
			if (!off) return 'the drag past the edge arrived as ' + seen.map(e => e.phase).join('/');
			return [off.x, off.y, off.buttons, seen.some(e => e.phase === 'up')].join(',');
		`);
		defer read.free(mem);
		test::@check(read == `"110,70,1,true"`,
			"the drag off the node came over as %s rather than (110, 70) with the button still held", read);
	};
}

<*
 `releaseAll` lets go of a held button.

 What a test calls between cases, and a leaked button is worse than a leaked key:
 a held button captures, so the next case's first press lands inside a drag
 somebody else started and the widget it was aimed at never hears about it.

 The pointer stays where it was put, which is the other half of the contract —
 letting go of a button is not moving the mouse.
*>
fn void release_all_lets_go_of_a_held_button() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, `three.input.movePointer(60, 40); three.input.pressButton(0); three.input.pressButton(2);`);
		run.tick(16.0);

		String before = @answer(run, `const p = three.input.pointer; return [p.down, p.middle].join(',');`);
		defer before.free(mem);
		test::@check(before == `"true,true"`, "both buttons are held to begin with: %s", before);

		@ok(run, "three.input.releaseAll();");
		run.tick(32.0);

		String after = @answer(run, `const p = three.input.pointer; return [p.down, p.middle, p.x, p.y].join(',');`);
		defer after.free(mem);
		test::@check(after == `"false,false,60,40"`,
			"releaseAll let go of the buttons and left the cursor where it was: %s", after);
	};
}

<*
 A button nobody has is refused by name, the way a key name nobody has is.

 The same failure it exists to prevent: a fourth button silently taken as the
 left one is a press that lands somewhere nobody aimed, and it is
 indistinguishable from every other reason a control might do the wrong thing.
*>
fn void pressing_a_button_that_does_not_exist_is_refused() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::RunResult result = run.run(`
			try { three.input.pressButton(7); return "accepted"; }
			catch (e) { return e.message; }
		`);
		defer result.free();
		test::@check(result.value.contains("0 (left), 1 (right) or 2 (middle)"),
			"a button that is not a button should say so: %s", result.value);
	};
}

// ============================================================================
// The script budget
// ============================================================================

<*
 A script can raise its own budget, and the raise applies to the run that made
 it.

 A script does not know it needs longer until it is already running, so a budget
 that only took effect next time would be useless for the case it exists for.
 This asks for more and then runs past the default 5,000 ms to prove the
 interrupt did not fire — the only assertion that distinguishes a raised budget
 from a stored number.
*>
fn void a_script_can_run_past_the_default_budget_after_raising_it() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::RunResult result = run.run(`
			three.budget = 20000;
			const started = Date.now();
			let n = 0;
			while (Date.now() - started < 5600) { n++; }
			return { ms: Date.now() - started, budget: three.budget };
		`);
		defer result.free();
		test::@check(result.ok,
			"a script that raised its budget should not be stopped at the default: %s", result.error);
		test::@check(result.value.contains(`"budget":20000`),
			"and the budget reads back as it was set: %s", result.value);
	};
}

<*
 The ceiling holds, and asking for more is clamped rather than refused.

 The budget exists so a wedged loop is a pause rather than a hang, so a limit a
 script can lift entirely is not a limit. Clamped rather than thrown because a
 caller asking for an hour means "as long as possible", and a throw would leave
 them on the default — the opposite of what they asked for.
*>
fn void the_budget_has_a_ceiling_and_asking_past_it_clamps() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::RunResult result = run.run(`
			three.budget = 60 * 60 * 1000;
			const clamped = three.budget;
			let refused = null;
			try { three.budget = 0; } catch (e) { refused = e.message; }
			return { clamped, refused, still: three.budget };
		`);
		defer result.free();
		test::@check(result.ok, "the script succeeded: %s", result.error);
		test::@check(result.value.contains(`"clamped":600000`),
			"an hour should clamp to the ten-minute ceiling: %s", result.value);
		test::@check(result.value.contains("positive number"),
			"and zero should be refused by name: %s", result.value);
		test::@check(result.value.contains(`"still":600000`),
			"leaving the budget where it was: %s", result.value);
	};
}

<*
 A raised script budget does not become a raised per-frame budget.

 The trap in making the budget settable at all. `frame_loop.c3` borrows
 `budget_ns` for the length of a frame and puts it back, so if a script's budget
 were the same stored number, raising it to five minutes would let one animation
 callback wedge the game for five minutes — turning a stutter into a hang, which
 is the exact failure the 100 ms frame budget exists to prevent. `JsRuntime` keeps
 `script_budget_ns` separately for this reason and nothing else.

 Asserted on the clock rather than on the message, for
 `an_endless_callback_is_stopped_by_the_frame_budget`'s reason: the sentence is
 what the code chose to say, and the elapsed time is the fact it is claiming.
*>
fn void a_raised_script_budget_does_not_reach_the_frame_callback() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::RunResult built = run.run(`
			three.budget = 300000;
			three.setAnimationLoop(() => { while (true) {} });
			return three.budget;
		`);
		defer built.free();
		test::@check(built.ok, "the setup succeeded: %s", built.error);
		test::@check(built.value == "300000", "the script budget really was raised, got %s", built.value);

		Clock started = clock::now();
		test::@check(run.tick(0), "the callback ran");
		long spent_ms = (long)started.to_now() / 1_000_000;

		test::@check(spent_ms < 1_000,
			"an endless callback should still be stopped by the frame's 100 ms and not by the script's raised budget: it ran %d ms",
			spent_ms
		);

		three::RunResult after = run.run("return 1;");
		defer after.free();
		test::@check(after.frame_error.contains("100 ms"),
			"and be named as the frame budget: '%s'", after.frame_error);
	};
}

// ============================================================================
// The controls, from a script (plan.md §17)
// ============================================================================

<*
 What a script writes is what the window's own control scheme reads.

 The check is on the struct rather than on the round trip, because a flag that
 reads back correctly out of a variable the loop never consults is exactly the
 failure this is meant to make impossible — and the loop consults *this* struct:
 `main.c3`'s `live` hands `&runtime.controls` to `drive_camera` rather than
 keeping one of its own.
*>
fn void a_script_can_take_the_mouse_and_give_it_back() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		test::@check(run.controls.enabled, "the mouse starts connected");

		@ok(run, "three.controls.enabled = false;");
		test::@check(!run.controls.enabled, "and a script can take it");

		@ok(run, "three.controls.enabled = true;");
		test::@check(run.controls.enabled, "and give it back");
	};
}

<*
 It reads back as a boolean, whatever shape the truth arrived in.

 `enabled = 1` is what somebody writes who has not read anything, and a property
 that answered `1` to it would be a second type for one flag. The host takes the
 truthiness and the getter answers with the boolean it stored.
*>
fn void the_mouse_flag_reads_back_as_a_boolean() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		String fresh = @answer(run, "return three.controls.enabled;");
		defer fresh.free(mem);
		test::@check(fresh == "true", "true by default, got '%s'", fresh);

		@ok(run, "three.controls.enabled = 0;");
		String zero = @answer(run, "return three.controls.enabled;");
		defer zero.free(mem);
		test::@check(zero == "false", "zero is off and reads back as false, got '%s'", zero);

		@ok(run, "three.controls.enabled = 'yes';");
		String word = @answer(run, "return three.controls.enabled;");
		defer word.free(mem);
		test::@check(word == "true", "a non-empty string is on and reads back as true, got '%s'", word);
	};
}

<*
 Taking the mouse away does not take the camera away.

 The whole point of the flag is a script driving the camera itself, so a version
 of it that also stopped `three.camera.orbit()` would turn off the thing it
 exists to enable. Stated as a test because it is the one sentence of the
 feature that a reasonable implementation could get backwards.
*>
fn void taking_the_mouse_leaves_the_camera_verbs_alone() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, "three.controls.enabled = false;");
		@ok(run, "three.camera.orbit(45, 20, 10);");

		test::@check(pass.camera.yaw == 45.0f, "yaw followed the script, got %f", pass.camera.yaw);
		test::@check(pass.camera.pitch == 20.0f, "pitch followed the script, got %f", pass.camera.pitch);
		test::@check(
			pass.camera.distance == 10.0f,
			"and so did the distance, got %f", pass.camera.distance
		);
	};
}

<*
 The mouse stays where a script put it across a scene rebuild.

 It follows the camera rather than the background. The three things `js_reset`
 puts back — background, light, shadow — are put back so that a script which
 sets one and a script which does not render the same first frame; this changes
 no pixel at all. What resetting it would change is a game that took the mouse
 for its own camera losing it at every level boundary, which is the opposite of
 what a rebuild means.
*>
fn void the_mouse_stays_taken_across_a_new_scene() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		@ok(run, "three.controls.enabled = false; new three.Scene();");
		test::@check(!run.controls.enabled, "a rebuilt scene did not hand the mouse back");

		@ok(run, "three.controls.enabled = true; new three.Scene();");
		test::@check(run.controls.enabled, "and does not take it away either");
	};
}

// ============================================================================
// The pointer — what the mouse did (plan.md §17)
// ============================================================================

<*
 The first reading of a session is a position and not a movement.

 There is nothing to difference it against, and the tempting answer — difference
 against the zero the tracker starts on — reports a jump from the top-left
 corner to wherever the cursor actually was, on the first frame, every time.
*>
fn void the_first_reading_is_not_a_movement() @test
{
	three::MouseTracker mouse;

	three::MouseState first = @moved(&mouse, 400, 300, false, 0);
	test::@check(first.x == 400 && first.y == 300, "the position is known immediately");
	test::@check(first.dx == 0 && first.dy == 0, "and the movement is zero, got %f, %f", first.dx, first.dy);
}

<*
 The movement is this frame's position minus the previous frame's.

 In image pixels, like the position, and signed the way the image is: `dy` is
 positive downward, because `WindowView.cursor` has already done the one flip
 and everything after it counts rows from the top.
*>
fn void the_movement_is_the_difference_between_two_frames() @test
{
	three::MouseTracker mouse;

	@moved(&mouse, 100, 100, false, 0);
	three::MouseState then = @moved(&mouse, 130, 90, false, 16);
	test::@check(then.dx == 30.0f, "thirty pixels right, got %f", then.dx);
	test::@check(then.dy == -10.0f, "ten up, which is negative in image rows, got %f", then.dy);

	three::MouseState still = @moved(&mouse, 130, 90, false, 32);
	test::@check(still.dx == 0 && still.dy == 0, "a hand that stopped is no movement at all");
}

<*
 A hand that has left the picture is still a hand that is moving.

 `inside` says whether the cursor is over the image, which is what a click and a
 pick need; the movement is not that question. A look that stopped turning
 because the pointer crossed the window edge would be unusable in a window
 smaller than the screen, which is every window.
*>
fn void the_movement_carries_on_outside_the_window() @test
{
	three::MouseTracker mouse;

	@moved(&mouse, 400, 300, false, 0);
	three::MouseState out = @moved(&mouse, 900, 300, false, 16, inside: false);

	test::@check(!out.inside, "the cursor has left the picture");
	test::@check(out.dx == 500.0f, "and the movement is reported anyway, got %f", out.dx);
}

<*
 A frame the window could not place the cursor on breaks the chain both ways.

 Minimising is the ordinary way to get one. Without the flag the trip to the
 origin and the trip back are two movements of most of the image, half a second
 apart, in a scene where nobody touched the mouse — and a mouse look would spin
 twice for it.
*>
fn void a_cursor_the_window_cannot_place_is_not_a_movement() @test
{
	three::MouseTracker mouse;

	@moved(&mouse, 400, 300, false, 0);

	three::MouseState lost = mouse.step({ .nowhere = true }, 16);
	test::@check(lost.dx == 0 && lost.dy == 0, "the frame that lost it reports nothing, got %f", lost.dx);

	three::MouseState found = @moved(&mouse, 100, 100, false, 32);
	test::@check(
		found.dx == 0 && found.dy == 0,
		"and neither does the first frame that finds it again, got %f, %f", found.dx, found.dy
	);

	three::MouseState after = @moved(&mouse, 110, 100, false, 48);
	test::@check(after.dx == 10.0f, "the frame after that is an ordinary movement, got %f", after.dx);
}

<*
 All three buttons come through, as latches.

 The left one has always been here; the other two reached nothing but the pan
 gesture, so a script could not tell a right-click from no click at all.
*>
fn void all_three_buttons_are_reported() @test
{
	three::MouseTracker mouse;

	three::MouseState held = mouse.step(
		{ .inside = true, .x = 10, .y = 10, .down = true, .right = true, .middle = true }, 0
	);
	test::@check(held.down, "left");
	test::@check(held.right, "right");
	test::@check(held.middle, "middle");

	three::MouseState let_go = mouse.step({ .inside = true, .x = 10, .y = 10 }, 500);
	test::@check(!let_go.down && !let_go.right && !let_go.middle, "and all three come back up");
}

<*
 The wheel belongs to the frame it turned on and to no other.

 `c3w` zeroes the accumulator at the top of every `poll`, so a frame's
 scroll is that frame's alone; a script reading it a frame late reads zero,
 which is the honest answer rather than a stale one.
*>
fn void the_wheel_is_reported_for_the_frame_it_turned_on() @test
{
	three::MouseTracker mouse;

	three::MouseState turned = mouse.step(
		{ .inside = true, .x = 10, .y = 10, .scroll = 2.5, .scroll_x = -1 }, 0
	);
	test::@check(turned.scroll == 2.5f, "the wheel, positive away from the user, got %f", turned.scroll);
	test::@check(turned.scroll_x == -1.0f, "and its horizontal half, got %f", turned.scroll_x);

	three::MouseState after = mouse.step({ .inside = true, .x = 10, .y = 10 }, 16);
	test::@check(after.scroll == 0 && after.scroll_x == 0, "and nothing on the frame after");
}

<*
 One reading of the window carries the buttons and the wheel with the position.

 `WindowView.cursor` converts the position and passes the rest through
 untouched, which is what keeps the camera's zoom and the script's `scroll`
 describing the same instant: `main.c3` reads the wheel once and hands it to
 both.
*>
fn void the_cursor_reading_carries_the_buttons_and_the_wheel() @test
{
	three::WindowView view = {
		.width = 800, .height = 600, .scale = 1, .image_width = 800, .image_height = 600
	};

	three::Cursor at = view.cursor(
		{ 400, 300 }, true, right: true, middle: true, scroll: 3, scroll_x: -2
	);
	test::@check(at.down && at.right && at.middle, "all three buttons crossed");
	test::@check(at.scroll == 3.0f && at.scroll_x == -2.0f, "and both wheel axes");
	test::@check(!at.nowhere, "a cursor over a sized window is somewhere");

	three::WindowView none = {
		.width = 0, .height = 0, .scale = 1, .image_width = 800, .image_height = 600
	};
	test::@check(
		none.cursor({ 400, 300 }, false).nowhere,
		"and a window with no extent cannot place one at all"
	);
}

<*
 A script is told what the mouse did, not only where it is.

 The whole point of differencing on this side: the two `tick`s below are the two
 frames, and the script sees the movement between them. A script differencing
 `pointer.x` itself would be comparing the moments it happened to ask, which
 straddle the frame rather than bound it.
*>
fn void a_script_can_ask_what_the_mouse_did() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::InputTracker tracker;
		run.tick(0, pointer_frame(&tracker, 100, 100, false, 0));
		run.tick(16, pointer_frame(&tracker, 130, 80, false, 16));

		String moved = @answer(run, `
			const p = three.input.pointer;
			return [p.dx, p.dy];
		`);
		defer moved.free(mem);
		test::@check(moved == "[30,-20]", "the movement between the two frames, got '%s'", moved);
	};
}

fn void a_script_can_ask_about_the_other_buttons_and_the_wheel() @test
{
	@with_js(; three::JsRuntime* run, three::MeshPass* pass)
	{
		three::InputTracker tracker;
		run.tick(0, pointer_frame(
			&tracker, 50, 50, false, 0, right: true, middle: true, scroll: 2, scroll_x: -1
		));

		String all = @answer(run, `
			const p = three.input.pointer;
			return [p.right, p.middle, p.scroll, p.scrollX];
		`);
		defer all.free(mem);
		test::@check(all == "[true,true,2,-1]", "all four, got '%s'", all);
	};
}

fn void scroll_to_notches_normalizes_precise_trackpad_points() @test
{
	test::eq_approx(three::scroll_to_notches(1.0f, false), 1.0f, delta: 1e-5);
	test::eq_approx(three::scroll_to_notches(-0.25f, false), -0.25f, delta: 1e-5);
	test::eq_approx(three::scroll_to_notches(15.0f, true), 1.0f, delta: 1e-5);
	test::eq_approx(three::scroll_to_notches(-7.5f, true), -0.5f, delta: 1e-5);
}
